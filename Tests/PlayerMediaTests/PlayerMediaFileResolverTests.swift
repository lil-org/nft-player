import Foundation
import XCTest
import PlayerMedia

@MainActor
final class PlayerMediaFileResolverTests: XCTestCase {
    private let item = PlayerMediaDescriptor(
        collectionId: "fixture", tokenId: "0", tokenIndex: 0,
        media: .animatedImage(url: URL(string: "https://example.invalid/0.gif")!, fileExtension: "gif")
    )
    private let local = URL(fileURLWithPath: "/cache/0.gif")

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
        var result: URL?
        let started = resolver.resolve(item, policy: .download) { result = $0 }
        XCTAssertFalse(started)
        XCTAssertEqual(result, local)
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
        resolver.resolve(item, policy: .cacheOnly) { url in
            XCTAssertNil(url)
            resolved.fulfill()
        }
        await fulfillment(of: [resolved], timeout: 2)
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
        let started = resolver.resolve(item, policy: .download) { [local] url in
            XCTAssertEqual(url, local)
            resolved.fulfill()
        }
        let duplicate = resolver.resolve(item, policy: .download, recheckingDisk: true) { _ in
            XCTFail("Duplicate completion")
        }
        XCTAssertTrue(started)
        XCTAssertFalse(duplicate)
        await fulfillment(of: [resolved], timeout: 2)
        XCTAssertEqual(downloads, 1)
    }

    func testDiskRecheckDoesNotRestoreAStaleCacheEntry() async {
        let resolved = expectation(description: "Missing file confirmed")
        let resolver = PlayerMediaFileResolver(
            knownFile: { [local] _ in local },
            existingFile: { _ in nil },
            file: { _ in XCTFail("Unexpected download"); return nil }
        )
        resolver.resolve(item, policy: .cacheOnly, recheckingDisk: true) { url in
            XCTAssertNil(url)
            resolved.fulfill()
        }
        await fulfillment(of: [resolved], timeout: 2)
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
        versions.prepare(item, at: url) { version, _ in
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
            resolver.resolve(descriptor, policy: .download) { [local] in XCTAssertEqual($0, local) }
            cached = nil
            for expected in [nil, local] {
                let resolved = expectation(description: "Reacquisition completed")
                resolver.resolve(descriptor, policy: .download) { url in
                    XCTAssertEqual(url, expected)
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
            file: { _ in replacement }
        )
        resolver.resolve(item, policy: .download, discard: {
            await withCheckedContinuation {
                pending = $0
                started.fulfill()
            }
            cached = nil
        }) { url in
            XCTAssertEqual(url, replacement)
            resolved.fulfill()
        }
        await fulfillment(of: [started], timeout: 2)
        resolver.resolve(item, policy: .download) { _ in XCTFail("Selected the discarded file") }
        try XCTUnwrap(pending).resume()
        await fulfillment(of: [resolved], timeout: 2)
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
        func expectFile(_ expected: URL?) async {
            let resolved = expectation(description: "File resolution")
            resolver.resolve(item, policy: .download) { url in
                XCTAssertEqual(url, expected)
                resolved.fulfill()
            }
            await fulfillment(of: [resolved], timeout: 2)
        }
        await expectFile(local)
        await expectFile(local)
        await expectFile(nil)
        XCTAssertEqual(downloads, 2)
        resolver.finishPresentation(.presented(nil), for: item)
        await expectFile(local)
        XCTAssertEqual(downloads, 3)
    }
}
