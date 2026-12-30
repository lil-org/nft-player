#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaFinalizationTests: MediaCacheTestCase {
    func testRemovalDuringDownloadFinalizationFailsSharedFileAndImageRequests() async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let fixture = try makeControlledCacheFixture(
            beforeDownloadFinalizationCommit: { await gate.pause() }
        )
        addTeardownBlock { await gate.resume() }
        let descriptor = makeDescriptor(name: "removed-during-finalization")
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("file download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let imageTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("image request joins download") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("finalized".utf8)
        )
        XCTAssertTrue(didCompleteDownload)
        try await waitForControlledEvent("paused finalization") {
            await gate.waitUntilPaused()
        }

        await fixture.cache.removeCachedFileForTesting(for: descriptor)
        await gate.resume()

        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "removed file request completion"
        )
        let image = try await waitForControlledTaskValue(
            imageTask,
            event: "removed image request completion"
        )
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertNil(fileURL)
        XCTAssertNil(image)
        XCTAssertEqual(decodeCount, 0)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: descriptor))
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
    }

    func testCancellationDuringDownloadFinalizationDoesNotRestoreDemand() async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let finalizationFinished = DownloadableMediaAsyncRequest<Void>()
        let fixture = try makeControlledCacheFixture(
            beforeDownloadFinalizationCommit: {
                await gate.pause()
            }
        )
        _ = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
            queue: nil
        ) { notification in
            guard let change = notification.object
                as? DownloadableMediaCacheFileAvailabilityChange,
                  change == .becameAvailable else {
                return
            }
            finalizationFinished.finish(())
        }
        addTeardownBlock {
            await gate.resume()
        }
        let descriptor = makeDescriptor(name: "cancel-during-finalization")
        let firstTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("finalization download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let secondTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("shared finalization demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 2
            )
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("finalized".utf8)
        )
        XCTAssertTrue(didCompleteDownload)
        try await waitForControlledEvent("paused finalization") {
            await gate.waitUntilPaused()
        }

        firstTask.cancel()
        let firstImage = try await waitForControlledTaskValue(
            firstTask,
            event: "individually cancelled finalization request"
        )
        XCTAssertNil(firstImage)
        try await waitForControlledEvent("individual finalization cancellation") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 1
            )
        }

        fixture.cache.cancelAllDownloads()
        let secondImage = try await waitForControlledTaskValue(
            secondTask,
            event: "global finalization request completion"
        )
        XCTAssertNil(secondImage)
        try await waitForControlledEvent("global finalization cancellation") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }
        await gate.resume()
        try await waitForControlledEvent("finalization completion") {
            await withTaskCancellationHandler {
                await finalizationFinished.wait()
            } onCancel: {
                finalizationFinished.cancel(returning: ())
            }
        }
        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertFalse(
            fixture.cache.hasScheduledFileWorkForTesting(for: descriptor)
        )
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 0)
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs, [requestID])
    }
}
#endif
