import Foundation
import os
import XCTest
import PlayerMedia

@MainActor
final class PlayerMediaFileResolverTests: XCTestCase {
    private let item = PlayerMediaDescriptor(
        collectionId: "fixture", tokenId: "0", tokenIndex: 0,
        media: .animatedImage(url: URL(string: "https://example.invalid/0.gif")!, fileExtension: "gif")
    )
    private let local = URL(fileURLWithPath: "/cache/0.gif")
    private var generation: UInt64 = 1
    private var windowFailure: PlayerMediaFileResolver.Failure?

    func testKnownFileIsSelectedSynchronouslyAndLeasedUntilReset() {
        weak var lease: PlayerMediaFileLease?
        let resolver = PlayerMediaFileResolver(
            knownFile: { [local] _ in local },
            existingFile: { _ in XCTFail("Unexpected disk lookup"); return nil },
            file: { _ in XCTFail("Unexpected download"); return nil },
            retainFile: { _ in
                let handle = PlayerMediaFileLease {}
                lease = handle
                return handle
            }
        )
        var result: PlayerMediaFileResolver.Outcome?
        let started = resolver.resolve(item, policy: .download) { result = $0 }
        XCTAssertFalse(started)
        XCTAssertFalse(resolver.isResolving)
        XCTAssertEqual(result, .ready(.init(url: local, generation: nil)))
        XCTAssertNotNil(lease)
        resolver.reset()
        XCTAssertNil(lease)
    }

    func testCacheOnlyMissNeverStartsADownload() async {
        let resolved = expectation(description: "Disk lookup returned no file")
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in nil },
            existingFile: { _ in nil },
            file: { _ in XCTFail("Cache-only request downloaded"); return nil }
        )
        resolver.resolve(item, policy: .cacheOnly) { outcome in
            XCTAssertEqual(outcome, .waiting)
            resolved.fulfill()
        }
        await fulfillment(of: [resolved], timeout: 2)
    }

    func testWindowMissWaitsForARealFailureAndExplicitRetryReturnsTheNewRevision() async {
        var downloads = 0
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in nil },
            generation: { _ in 4 },
            existingFile: { _ in nil },
            file: { [local] _ in downloads += 1; return local },
            windowFailure: { _ in self.windowFailure }
        )
        func check(_ policy: PlayerMediaFileResolver.Policy, _ expected: PlayerMediaFileResolver.Outcome) async {
            let finished = expectation(description: "Resolution completed")
            resolver.resolve(item, policy: policy) { outcome in
                XCTAssertEqual(outcome, expected)
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 2)
        }
        await check(.playbackWindow, .waiting)
        windowFailure = .transport
        await check(.playbackWindow, .failed(.transport))
        await check(.cacheOnly, .waiting)
        XCTAssertEqual(downloads, 0)
        await check(.download, .ready(.init(url: local, generation: 4)))
        XCTAssertEqual(downloads, 1)
    }

    func testWindowFailureWhileCheckingDiskIsDeliveredOnceAndNewFilesWin() async {
        var cached: URL?
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in cached },
            generation: { _ in 9 },
            existingFile: { _ in self.windowFailure = .unavailable; return nil },
            file: { _ in XCTFail("Unexpected download"); return nil },
            windowFailure: { _ in self.windowFailure }
        )
        let failed = expectation(description: "Failure during lookup")
        resolver.resolve(item, policy: .playbackWindow) {
            XCTAssertEqual($0, .failed(.unavailable))
            failed.fulfill()
        }
        XCTAssertFalse(resolver.resolve(item, policy: .playbackWindow) { _ in XCTFail("Duplicate lookup") })
        await fulfillment(of: [failed], timeout: 2)
        cached = local
        resolver.resolve(item, policy: .playbackWindow) { [local] in
            XCTAssertEqual($0, .ready(.init(url: local, generation: 9)))
        }
    }

    func testRepeatedRequestKeepsOnePendingDownload() async {
        let resolved = expectation(description: "Original request completed")
        var downloads = 0
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in nil },
            existingFile: { _ in nil },
            file: { [local] _ in
                downloads += 1
                return local
            }
        )
        let started = resolver.resolve(item, policy: .download) { [local] outcome in
            XCTAssertEqual(outcome, .ready(.init(url: local, generation: nil)))
            resolved.fulfill()
        }
        let duplicate = resolver.resolve(item, policy: .download, recheckingDisk: true) { _ in
            XCTFail("Duplicate completion")
        }
        XCTAssertTrue(started)
        XCTAssertFalse(duplicate)
        XCTAssertTrue(resolver.isResolving)
        await fulfillment(of: [resolved], timeout: 2)
        XCTAssertFalse(resolver.isResolving)
        XCTAssertEqual(downloads, 1)
    }

    func testDiskRecheckDoesNotRestoreAStaleCacheEntry() async {
        let resolved = expectation(description: "Missing file confirmed")
        let resolver = PlayerMediaFileResolver(
            knownFile: { [local] _ in local },
            existingFile: { _ in nil },
            file: { _ in XCTFail("Unexpected download"); return nil }
        )
        resolver.resolve(item, policy: .cacheOnly, recheckingDisk: true) { outcome in
            XCTAssertEqual(outcome, .waiting)
            resolved.fulfill()
        }
        await fulfillment(of: [resolved], timeout: 2)
    }

    func testRefreshKeepsDiskRecheckUntilTheIndexedRevisionChanges() async throws {
        let checking = expectation(description: "Disk check started")
        let cancelled = expectation(description: "Replacement superseded the check")
        var lookup: CheckedContinuation<URL?, Never>?
        let resolver = PlayerMediaFileResolver(
            knownFile: { [local] _ in local },
            generation: { _ in self.generation },
            existingFile: { _ in nil },
            file: { _ in
                let result = await withCheckedContinuation {
                    lookup = $0
                    checking.fulfill()
                }
                XCTAssertTrue(Task.isCancelled)
                cancelled.fulfill()
                return result
            }
        )
        resolver.resolve(item, policy: .download, recheckingDisk: true) { _ in XCTFail("Stale completion") }
        await fulfillment(of: [checking], timeout: 2)
        resolver.resolve(item, policy: .download) { _ in XCTFail("Accepted the stale index") }

        generation = 2
        var selected: PlayerMediaFileResolver.Outcome?
        resolver.resolve(item, policy: .download) { selected = $0 }
        XCTAssertEqual(selected, .ready(.init(url: local, generation: 2)))
        try XCTUnwrap(lookup).resume(returning: nil)
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testMissingMetadataChecksDiskBeforeAcceptingIndexedFile() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let prepared = expectation(description: "Missing file rejected")
        var lookups = 0
        let versions = PlayerMediaFileVersions(
            knownFile: { _ in url },
            existingFile: { _ in
                lookups += 1
                return nil
            }
        )
        versions.prepare(item, at: versions.revision(at: url)) { version, _ in
            XCTAssertNil(version)
            prepared.fulfill()
        }
        await fulfillment(of: [prepared], timeout: 2)
        XCTAssertEqual(lookups, 1)
        let missing = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item)
        let valid = await versions.isCurrent(missing)
        XCTAssertFalse(valid)
        let indexOnly = PlayerMediaFileVersions(knownFile: { _ in url })
        let verified = await indexOnly.isCurrent(missing)
        XCTAssertFalse(verified)
    }

    func testHTMLAndVideoCanRetryAfterFailedReacquisition() async {
        for media in [
            PlayerMediaDescriptor.Media.html(url: local, fileExtension: "html"),
            .video(url: local, fileExtension: "mp4")
        ] {
            let descriptor = PlayerMediaDescriptor(collectionId: "fixture", tokenId: "1", tokenIndex: 1, media: media)
            var cached: URL? = local
            var downloads = 0
            let resolver = PlayerMediaFileResolver(
                knownFile: { _ in cached },
                existingFile: { _ in cached },
                file: { [local] _ in
                    downloads += 1
                    return downloads == 1 ? nil : local
                }
            )
            let ready = PlayerMediaFileResolver.Outcome.ready(.init(url: local, generation: nil))
            resolver.resolve(descriptor, policy: .download) { XCTAssertEqual($0, ready) }
            cached = nil
            for expected in [.failed(.unavailable), ready] {
                let resolved = expectation(description: "Reacquisition completed")
                resolver.resolve(descriptor, policy: .download) { outcome in
                    XCTAssertEqual(outcome, expected)
                    resolved.fulfill()
                }
                await fulfillment(of: [resolved], timeout: 2)
                resolver.cancel()
            }
            XCTAssertEqual(downloads, 2)
        }
    }

    func testRefreshCannotReselectFileBeingDiscarded() async throws {
        var cached: URL? = local
        let started = expectation(description: "Discard started")
        let resolved = expectation(description: "Replacement selected")
        var pending: CheckedContinuation<Void, Never>?
        let replacement = URL(fileURLWithPath: "/cache/replacement.gif")
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in cached },
            existingFile: { _ in cached },
            file: { _ in replacement },
            discardFile: { version in
                XCTAssertEqual(version.fileURL, self.local)
                await withCheckedContinuation {
                    pending = $0
                    started.fulfill()
                }
                cached = nil
            }
        )
        let failed = PlayerMediaFileVersion(fileURL: local, descriptor: item, fileSize: 1, contentModificationDate: nil)
        resolver.resolve(item, policy: .download, discarding: failed) { outcome in
            XCTAssertEqual(outcome, .ready(.init(url: replacement, generation: nil)))
            resolved.fulfill()
        }
        await fulfillment(of: [started], timeout: 2)
        resolver.resolve(item, policy: .download) { _ in XCTFail("Selected the discarded file") }
        resolver.resolve(item, policy: .playbackWindow) { _ in XCTFail("Window update superseded the discard") }
        try XCTUnwrap(pending).resume()
        await fulfillment(of: [resolved], timeout: 2)
    }

    func testWindowFailureCannotCancelDirectRetryOrAffectNextSelection() async throws {
        let started = expectation(description: "Retry in progress")
        let cancelled = expectation(description: "Previous retry cancelled")
        var pending: CheckedContinuation<URL?, Never>?
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in nil },
            existingFile: { _ in nil },
            file: { _ in
                let result: URL? = await withCheckedContinuation {
                    pending = $0
                    started.fulfill()
                }
                XCTAssertTrue(Task.isCancelled)
                cancelled.fulfill()
                return result
            },
            windowFailure: { [item] in $0 == item ? .unavailable : nil }
        )
        resolver.resolve(item, policy: .download) { _ in XCTFail("Delivered the previous selection") }
        await fulfillment(of: [started], timeout: 2)
        let joined = resolver.resolve(item, policy: .playbackWindow) { _ in XCTFail("Interrupted the retry") }
        XCTAssertFalse(joined)
        let next = PlayerMediaDescriptor(collectionId: "fixture", tokenId: "1", tokenIndex: 1, media: item.media)
        let waiting = expectation(description: "New page awaits its transfer")
        resolver.resolve(next, policy: .playbackWindow) { outcome in
            XCTAssertEqual(outcome, .waiting)
            waiting.fulfill()
        }
        try XCTUnwrap(pending).resume(returning: local)
        await fulfillment(of: [waiting, cancelled], timeout: 2)
    }

    func testResetCancelsDownloadAndIgnoresLateResult() async throws {
        let started = expectation(description: "Download pending")
        let returned = expectation(description: "Cancelled download returned")
        var pending: CheckedContinuation<URL?, Never>?
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in nil },
            existingFile: { _ in nil },
            file: { _ in
                let url: URL? = await withCheckedContinuation { continuation in
                    pending = continuation
                    started.fulfill()
                }
                XCTAssertTrue(Task.isCancelled)
                returned.fulfill()
                return url
            }
        )
        resolver.resolve(item, policy: .download) { _ in XCTFail("Late result after reset") }
        await fulfillment(of: [started], timeout: 2)
        resolver.reset()
        try XCTUnwrap(pending).resume(returning: local)
        await fulfillment(of: [returned], timeout: 2)
    }

    func testEvictionAllowsOneReacquisitionUntilPresentation() async {
        var downloads = 0
        let resolver = PlayerMediaFileResolver(
            knownFile: { _ in nil },
            existingFile: { _ in nil },
            file: { [local] _ in
                downloads += 1
                return local
            }
        )
        func expectFile(_ expected: PlayerMediaFileResolver.Outcome) async {
            let resolved = expectation(description: "File resolution")
            resolver.resolve(item, policy: .download) { outcome in
                XCTAssertEqual(outcome, expected)
                resolved.fulfill()
            }
            await fulfillment(of: [resolved], timeout: 2)
        }
        await expectFile(.ready(.init(url: local, generation: nil)))
        await expectFile(.ready(.init(url: local, generation: nil)))
        await expectFile(.failed(.retryExhausted))
        XCTAssertEqual(downloads, 2)
        resolver.finishPresentation(.presented(nil), for: item)
        await expectFile(.ready(.init(url: local, generation: nil)))
        XCTAssertEqual(downloads, 3)
    }
}

final class PlayerMediaFileLeaseTests: XCTestCase {
    func testMultipleLeasesReleaseExactlyOnceEach() {
        let releaseCount = OSAllocatedUnfairLock(initialState: 0)
        let first = PlayerMediaFileLease {
            releaseCount.withLock { $0 += 1 }
        }
        let second = PlayerMediaFileLease {
            releaseCount.withLock { $0 += 1 }
        }

        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            first.release()
        }
        second.release()
        second.release()

        XCTAssertEqual(releaseCount.withLock { $0 }, 2)
    }

    func testLeaseReleasesOnDeinit() {
        let releaseCount = OSAllocatedUnfairLock(initialState: 0)
        var lease: PlayerMediaFileLease? = PlayerMediaFileLease {
            releaseCount.withLock { $0 += 1 }
        }

        XCTAssertNotNil(lease)
        lease = nil

        XCTAssertEqual(releaseCount.withLock { $0 }, 1)
    }
}
