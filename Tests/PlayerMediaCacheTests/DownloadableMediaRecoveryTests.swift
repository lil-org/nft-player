#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaRecoveryTests: MediaCacheTestCase {
    func testDiscardFailedWebMediaPreservesReplacementWithIdenticalMetadata() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeAnimatedDescriptor(name: "discard", collectionId: "web", tokenIndex: 0)
        let location = fixture.layout.location(for: item)
        let url = location.mediaURL
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        @MainActor func install(_ byte: UInt8) async throws -> PlayerMediaFileVersion {
            try Data([byte]).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_750_000_000)], ofItemAtPath: url.path
            )
            let known = await fixture.cache.existingFileURL(for: item)
            XCTAssertEqual(known, url)
            let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
            let version = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item)
            return version.withGeneration(generation)
        }

        let failed = try await install(1)
        try FileManager.default.removeItem(at: url)
        let missing = await fixture.cache.existingFileURL(for: item)
        XCTAssertNil(missing)
        let replacement = try await install(2)
        XCTAssertNotEqual(failed.generation, replacement.generation)
        XCTAssertEqual(failed.withGeneration(replacement.generation), replacement)

        await fixture.cache.discardFailedWebMedia(failed)
        await fixture.cache.discardFailedWebMedia(failed.withGeneration(nil))
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
        XCTAssertEqual(fixture.cache.fileGeneration(for: url), replacement.generation)
        await fixture.cache.discardFailedWebMedia(replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))
    }

    func testDiscardFailedWebMediaRechecksAtomicReplacementAtRemoval() async throws {
        try await checkPendingWebDiscard(.replaced)
    }

    func testCancelledWebDiscardPreservesFileAndSidecar() async throws {
        try await checkPendingWebDiscard(.cancelled)
    }

    func testLeaseAcquiredDuringWebDiscardProtectsFileAndSidecar() async throws {
        try await checkPendingWebDiscard(.leased)
    }

    private enum WebDiscardInterruption {
        case replaced, cancelled, leased
    }

    private func checkPendingWebDiscard(_ interruption: WebDiscardInterruption) async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let fixture = try makeControlledCacheFixture(beforeCorruptFileRemoval: { await gate.pause() })
        addTeardownBlock { await gate.resume() }
        let item = PlayerMediaDescriptor(
            collectionId: "web", tokenId: "0", tokenIndex: 0,
            media: .html(url: URL(string: "https://cdn.lil.org/player/test/0.html")!, fileExtension: "html")
        )
        let location = fixture.layout.location(for: item)
        let url = location.mediaURL
        let original = Data(" ".utf8)
        let replacement = Data("<html><body>Replacement</body></html>".utf8)
        let metadata = Data("sidecar".utf8)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try original.write(to: url)
        try metadata.write(to: location.metadataURL)
        let known = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(known, url)
        let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
        let failed = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item).withGeneration(generation)
        let discard = Task { await fixture.cache.discardFailedWebMedia(failed) }
        defer { discard.cancel() }
        try await waitForControlledEvent("web discard before disk removal") { await gate.waitUntilPaused() }
        var lease: PlayerMediaFileLease?
        defer { lease?.release() }
        switch interruption {
        case .replaced:
            try replacement.write(to: url, options: .atomic)
            XCTAssertEqual(fixture.cache.fileGeneration(for: url), generation)
        case .cancelled:
            discard.cancel()
        case .leased:
            lease = fixture.cache.fileLease(for: item)
        }
        await gate.resume()
        await discard.value
        XCTAssertEqual(try Data(contentsOf: url), interruption == .replaced ? replacement : original)
        XCTAssertEqual(try Data(contentsOf: location.metadataURL), metadata)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), url)
        XCTAssertEqual(fixture.cache.fileGeneration(for: url), generation)
    }

    func testLocalImageReturnsNilWithoutDownloadingWhenKnownFileDisappears() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "local-missing")
        let location = fixture.layout.location(for: descriptor)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let known = await fixture.cache.existingFileURL(for: descriptor)
        XCTAssertEqual(known, location.mediaURL)
        try FileManager.default.removeItem(at: location.mediaURL)

        let request = Task { await fixture.cache.image(for: descriptor, policy: .localOnly) }
        let image = try await waitForControlledTaskValue(request, event: "missing local image")
        XCTAssertNil(image)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        let decodes = await fixture.decoder.startedDecodeCount()
        let downloads = await fixture.downloader.snapshot()
        XCTAssertEqual(decodes, 0)
        XCTAssertTrue(downloads.startedRequestIDs.isEmpty)
    }

    func testLocalImageReturnsNilWithoutRedownloadingCorruptFile() async throws {
        let cleaned = expectation(description: "Corrupt local file cleanup finished")
        let prefetch = ControlledDownloadableMediaImageDecoder()
        let fixture = try makeControlledCacheFixture(
            prefetchDecoder: prefetch,
            afterCorruptFileRecovery: { cleaned.fulfill() }
        )
        let descriptor = makeDescriptor(name: "local-corrupt")
        let location = fixture.layout.location(for: descriptor)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: location.mediaURL)

        let request = Task { await fixture.cache.image(for: descriptor, policy: .localOnly) }
        defer { request.cancel() }
        try await waitForControlledEvent("local decode") {
            await prefetch.waitForStartedDecodeCount(1)
        }
        let completed = await prefetch.completeNext(with: .init(image: nil))
        XCTAssertTrue(completed)
        let image = try await waitForControlledTaskValue(request, event: "corrupt local image")
        XCTAssertNil(image)
        await fulfillment(of: [cleaned], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.mediaURL.path))
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        let downloads = await fixture.downloader.snapshot()
        XCTAssertTrue(downloads.startedRequestIDs.isEmpty)
    }

    func testLocalAndForegroundImageRequestsShareOneCachedDecode() async throws {
        try await assertSharedLocalImageDecode(corrupt: false)
    }

    func testOnlyForegroundRequestWaitsForReplacementAfterSharedLocalDecodeFails() async throws {
        try await assertSharedLocalImageDecode(corrupt: true)
    }

    private func assertSharedLocalImageDecode(corrupt: Bool) async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "shared-local-image")
        let location = fixture.layout.location(for: descriptor)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)

        let foreground = Task { await fixture.cache.image(for: descriptor) }
        defer { foreground.cancel() }
        try await waitForControlledEvent("foreground cached decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let local = Task { await fixture.cache.image(for: descriptor, policy: .localOnly) }
        defer { local.cancel() }
        try await waitForControlledEvent("shared cached image demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(for: descriptor, expectedCount: 2)
        }
        let expected = makeImage(.blue)
        let completed = await fixture.decoder.completeNext(with: .init(image: corrupt ? nil : expected))
        XCTAssertTrue(completed)
        let localImage = try await waitForControlledTaskValue(local, event: "local result before any replacement")
        if corrupt {
            XCTAssertNil(localImage)
            XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 1)
            try await waitForControlledEvent("foreground replacement") {
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            let request = await fixture.downloader.startedRequest(at: 0)
            XCTAssertEqual(request.sourceURL, descriptor.url)
            let downloaded = await fixture.downloader.succeed(requestID: request.id, data: Data([2]))
            XCTAssertTrue(downloaded)
            try await waitForControlledEvent("replacement decode") {
                await fixture.decoder.waitForStartedDecodeCount(2)
            }
            let replaced = await fixture.decoder.completeNext(with: .init(image: expected))
            XCTAssertTrue(replaced)
        } else {
            XCTAssertTrue(localImage === expected)
        }

        let image = try await waitForControlledTaskValue(foreground, event: "foreground image")
        XCTAssertTrue(image === expected)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        let variants = await fixture.decoder.startedDecodeVariants()
        let downloads = await fixture.downloader.snapshot()
        XCTAssertEqual(variants, corrupt ? [.full, .full] : [.full])
        XCTAssertEqual(downloads.startedRequestIDs.count, corrupt ? 1 : 0)
    }

    func testUnremovableCorruptImageCompletesWithoutDecodingTheSameFileAgain() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeDescriptor(name: "read-only")
        let location = fixture.layout.location(for: item)
        let manager = FileManager.default
        let directory = location.collectionDirectoryURL
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0]).write(to: location.mediaURL)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }

        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        try await waitForControlledEvent("original decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let failed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(failed)
        let result = try await waitForControlledTaskValue(image, event: "failure after unsuccessful cleanup")
        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([0]))
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 0)
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: item))
        let decodes = await fixture.decoder.startedDecodeCount()
        let transfers = await fixture.downloader.snapshot()
        XCTAssertEqual(decodes, 1)
        XCTAssertTrue(transfers.startedRequestIDs.isEmpty)
    }

    func testLateDecodeFailureUsesReplacementAfterEviction() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeDescriptor(name: "shared", collectionId: "decode/replacement", tokenIndex: 0)
        let url = fixture.layout.location(for: item).mediaURL

        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        try await completeQueuedDownload(for: item, in: fixture, data: Data([0]), at: 0)
        try await waitForControlledEvent("original decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
        try FileManager.default.removeItem(at: url)

        let reader = Task { await fixture.cache.file(for: item) }
        defer { reader.cancel() }
        let expected = makeImage(.blue)
        try await completeQueuedDownload(for: item, in: fixture, data: XCTUnwrap(expected.pngData()), at: 1)
        let installed = try await waitForControlledTaskValue(reader, event: "replacement installed")
        XCTAssertEqual(installed, url)
        let replacement = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
        XCTAssertNotEqual(replacement, original)

        let failed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(failed)
        try await waitForControlledEvent("replacement decode") { await fixture.decoder.waitForStartedDecodeCount(2) }
        let decoded = await fixture.decoder.completeNext(with: .init(image: expected))
        XCTAssertTrue(decoded)
        let result = try await waitForControlledTaskValue(image, event: "original request receives replacement")
        XCTAssertTrue(result === expected)
        XCTAssertEqual(fixture.cache.fileGeneration(for: url), replacement)
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: item))
        let transfers = await fixture.downloader.snapshot()
        XCTAssertEqual(transfers.startedRequestIDs.count, 2)
    }

    func testLateDecodeFailureLeavesLeasedDownloadForDistinctCollectionIntact() async throws {
        let cleaned = expectation(description: "Failed download removed")
        let fixture = try makeControlledCacheFixture(afterCorruptFileRecovery: { cleaned.fulfill() })
        let item = makeDescriptor(name: "shared", collectionId: "decode/shared", tokenIndex: 0)
        let other = makeDescriptor(name: "shared", collectionId: "decode:shared", tokenIndex: 0)
        let failedLocation = fixture.layout.location(for: item)
        let otherLocation = fixture.layout.location(for: other)
        XCTAssertNotEqual(failedLocation.key, otherLocation.key)
        XCTAssertNotEqual(failedLocation.mediaURL, otherLocation.mediaURL)
        XCTAssertNotEqual(failedLocation.metadataURL, otherLocation.metadataURL)

        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        try await completeQueuedDownload(for: item, in: fixture, data: Data([0]), at: 0)
        try await waitForControlledEvent("original decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let lease = fixture.cache.fileLease(for: other)
        defer { lease.release() }
        let reader = Task { await fixture.cache.file(for: other) }
        defer { reader.cancel() }
        let bytes = Data([1])
        try await completeQueuedDownload(for: other, in: fixture, data: bytes, at: 1)
        let installed = try await waitForControlledTaskValue(reader, event: "other collection download")
        XCTAssertEqual(installed, otherLocation.mediaURL)
        let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: otherLocation.mediaURL))
        let metadata = try Data(contentsOf: otherLocation.metadataURL)

        let failed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(failed)
        let result = try await waitForControlledTaskValue(image, event: "original decode failure")
        XCTAssertNil(result)
        await fulfillment(of: [cleaned], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedLocation.mediaPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedLocation.metadataURL.path))
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: other), otherLocation.mediaURL)
        XCTAssertEqual(fixture.cache.fileGeneration(for: otherLocation.mediaURL), generation)
        XCTAssertEqual(try Data(contentsOf: otherLocation.mediaURL), bytes)
        XCTAssertEqual(try Data(contentsOf: otherLocation.metadataURL), metadata)
    }

    func testLeaseAcquiredDuringCorruptCleanupCompletesAfterRedownload() async throws {
        try await verifyLeaseDuringCorruptCleanup(.held)
    }

    func testLeaseWithDifferentAspectRatioAcquiredDuringCorruptCleanupDefersRemoval() async throws {
        try await verifyLeaseDuringCorruptCleanup(.resized)
    }

    func testQueuedReplacementWaitsForLeaseAcquiredDuringCorruptCleanup() async throws {
        try await verifyLeaseDuringCorruptCleanup(.queued)
    }

    func testReplacementIsReadableBeforeAndAfterRejectedFileLeaseEnds() async throws {
        try await verifyLeaseDuringCorruptCleanup(.replaced)
    }

    func testFileRequestHoldingLeaseFailsWithoutBlockingImageRecovery() async throws {
        try await verifyLeaseDuringCorruptCleanup(.export)
    }

    func testLeaseReleasedBeforeCleanupReturnsStillAllowsImageRecovery() async throws {
        try await verifyLeaseDuringCorruptCleanup(.transient)
    }

    private enum CleanupLease {
        case held, resized, queued, replaced, export, transient
    }

    private func verifyLeaseDuringCorruptCleanup(_ scenario: CleanupLease) async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let retained = XCTestExpectation(description: "Failed decode retained until lease release")
        let fixture = try makeControlledCacheFixture(
            beforeCorruptFileRemoval: { await gate.pause() },
            afterRetainedDecodeFailure: { retained.fulfill() }
        )
        addTeardownBlock { await gate.resume() }
        let item = makeDescriptor(name: "corrupt-with-lease", collectionId: "lease", tokenIndex: 0)
        let resized = PlayerMediaDescriptor(
            collectionId: item.collectionId, tokenId: item.tokenId, tokenIndex: item.tokenIndex,
            media: item.media, purpose: item.purpose, aspectRatio: .init(width: 4, height: 3)
        )
        let location = fixture.layout.location(for: item)
        XCTAssertEqual(fixture.layout.cacheKey(for: resized), location.key)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        let blocker = scenario == .queued ? try await occupyDownloadSlots(in: fixture) : nil
        if blocker == nil { try Data([0]).write(to: location.mediaURL) }
        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        if blocker != nil {
            try await waitForQueuedMiss(item, in: fixture.cache)
            try Data([0]).write(to: location.mediaURL)
            let local = Task { await fixture.cache.image(for: item, policy: .localOnly) }
            addTeardownBlock { local.cancel() }
        }
        try await waitForControlledEvent("corrupt decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let failed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(failed)
        try await waitForControlledEvent("cleanup paused") { await gate.waitUntilPaused() }

        let queuedReader = blocker.map { _ in Task.immediate { @MainActor in await fixture.cache.file(for: resized) } }
        defer { queuedReader?.cancel() }
        let lease = fixture.cache.fileLease(for: scenario == .resized || scenario == .queued ? resized : item)
        defer { lease.release() }
        let expected = makeImage(.blue)
        let data = try XCTUnwrap(expected.pngData())
        switch scenario {
        case .export:
            let export = Task {
                defer { lease.release() }
                return await fixture.cache.file(for: item)
            }
            defer { export.cancel() }
            try await waitForQueuedMiss(item, in: fixture.cache)
            await gate.resume()
            let file = try await waitForControlledTaskValue(export, event: "export releases its own lease")
            XCTAssertNil(file)
        case .transient:
            let shareFile = await fixture.cache.existingFileURL(for: item)
            XCTAssertNil(shareFile)
            lease.release()
            await fixture.cache.waitForFileLeaseCountForTesting(for: item, expectedCount: 0)
            await gate.resume()
        case .held, .resized, .queued, .replaced:
            if scenario == .resized {
                let lookup = await fixture.cache.existingFileURL(for: resized)
                XCTAssertNil(lookup)
            }
            if let blocker {
                XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 1)
                XCTAssertEqual(fixture.cache.fileState(forKey: location.key), .blocked)
                try await freeDownloadSlot(blocker, in: fixture)
            }
            await gate.resume()
            await fulfillment(of: [retained], timeout: 2)
            if let queuedReader {
                let file = try await waitForControlledTaskValue(queuedReader, event: "queued reader rejects failed generation")
                XCTAssertNil(file)
            }
            XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 1)
            let premature = await fixture.downloader.startedRequest(for: item.url)
            XCTAssertNil(premature)
            XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([0]))

            for reader in [item, resized] {
                let existing = await fixture.cache.existingFileURL(for: reader)
                XCTAssertNil(existing)
                XCTAssertNil(fixture.cache.knownLocalFileURL(for: reader))
                let late = Task { await fixture.cache.file(for: reader) }
                let file = try await waitForControlledTaskValue(late, event: "file request after rejection")
                XCTAssertNil(file)
            }
            if scenario == .replaced {
                let rejected = try XCTUnwrap(fixture.cache.fileGeneration(for: location.mediaURL))
                try FileManager.default.removeItem(at: location.mediaURL)
                let download = Task { await fixture.cache.file(for: resized) }
                defer { download.cancel() }
                try await completeQueuedDownload(for: resized, in: fixture, data: data, at: 0)
                let installed = try await waitForControlledTaskValue(download, event: "replacement download")
                XCTAssertEqual(installed, location.mediaURL)
                let replacement = try XCTUnwrap(fixture.cache.fileGeneration(for: location.mediaURL))
                XCTAssertNotEqual(replacement, rejected)
                let refreshed = await fixture.cache.existingFileURL(for: item)
                XCTAssertEqual(refreshed, location.mediaURL)
                let export = Task { await fixture.cache.file(for: item) }
                let exported = try await waitForControlledTaskValue(export, event: "export before lease release")
                XCTAssertEqual(exported, location.mediaURL)
            }
            lease.release()
        }
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 0)
        if scenario != .replaced {
            let index = blocker == nil ? 0 : DownloadableMediaDownloadScheduler.maximumConcurrentDownloads
            try await completeQueuedDownload(for: item, in: fixture, data: data, at: index)
        }
        try await waitForControlledEvent("replacement decode") { await fixture.decoder.waitForStartedDecodeCount(2) }
        let decoded = await fixture.decoder.completeNext(with: .init(image: expected))
        XCTAssertTrue(decoded)
        let result = try await waitForControlledTaskValue(image, event: "replacement image")
        XCTAssertTrue(result === expected)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), data)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), location.mediaURL)
        let replacement = await fixture.cache.existingFileURL(for: resized)
        XCTAssertEqual(replacement, location.mediaURL)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 0)
    }

    func testCancelAllWhileCorruptRemovalIsPausedDoesNotRestartDownload() async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let recoveryFinished = DownloadableMediaAsyncRequest<Void>()
        let fixture = try makeControlledCacheFixture(
            beforeCorruptFileRemoval: {
                await gate.pause()
            },
            afterCorruptFileRecovery: {
                recoveryFinished.finish(())
            }
        )
        let descriptor = makeDescriptor(name: "cancel-paused-corrupt-removal")
        let location = fixture.layout.location(for: descriptor)
        let store = DownloadableMediaDiskStore(layout: fixture.layout)
        let stagedURL = try makeStagedFile(
            Data("corrupt".utf8),
            name: "cancel-paused-corrupt-removal",
            layout: fixture.layout
        )
        let finalization = await store.finalizeDownload(
            at: stagedURL,
            location: location,
            sourceURL: descriptor.url
        )
        XCTAssertTrue(finalization.succeeded)
        let existingURL = await fixture.cache.existingFileURL(
            for: descriptor
        )
        XCTAssertEqual(
            existingURL,
            location.mediaURL
        )

        let imageCompletion = DownloadableMediaAsyncRequest<Bool>()
        let imageTask = Task { @MainActor in
            let image = await fixture.cache.image(for: descriptor)
            imageCompletion.finish(image == nil)
        }
        addTeardownBlock {
            imageTask.cancel()
            await gate.resume()
        }
        try await waitForControlledEvent("cancel-paused corrupt decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let didCompleteDecode = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: nil)
        )
        XCTAssertTrue(didCompleteDecode)
        try await waitForControlledEvent("paused corrupt removal") {
            await gate.waitUntilPaused()
        }

        fixture.cache.cancelAllDownloads()
        let didFinishNil = try await waitForControlledEvent(
            "cancelled paused-corrupt image request"
        ) {
            await withTaskCancellationHandler {
                await imageCompletion.wait()
            } onCancel: {
                imageCompletion.cancel(returning: false)
            }
        }
        XCTAssertTrue(didFinishNil)

        await gate.resume()
        try await waitForControlledEvent("corrupt recovery completion") {
            await withTaskCancellationHandler {
                await recoveryFinished.wait()
            } onCancel: {
                recoveryFinished.cancel(returning: ())
            }
        }

        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertFalse(
            fixture.cache.hasForegroundFileWorkForTesting(for: descriptor)
        )
        XCTAssertFalse(
            fixture.cache.hasScheduledFileWorkForTesting(for: descriptor)
        )
        let downloaderSnapshot = await fixture.downloader.snapshot()
        XCTAssertTrue(downloaderSnapshot.startedRequestIDs.isEmpty)
    }
}
#endif
