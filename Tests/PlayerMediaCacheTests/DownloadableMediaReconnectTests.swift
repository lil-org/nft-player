#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaReconnectTests: MediaCacheTestCase {
    private func prepareSingleItem(in cache: DownloadableMediaCache) throws -> PlayerMediaDescriptor {
        let item = makeAnimatedDescriptor(name: "offline", collectionId: "reconnect", tokenIndex: 0)
        return try XCTUnwrap(cache.prepareWindow(
            at: .init(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            ownerId: UUID(), direction: .forward, using: PlayerMediaWindowBuilder { _, _ in item }
        )).currentDescriptor
    }

    func testRestrictedReconnectRetriesFailedPlaybackWithinTheSameBudget() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let current = try prepareSingleItem(in: fixture.cache)
        try await waitForControlledEvent("offline request") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id)
        try await waitForDownloadToFinish(current, in: fixture.cache)
        XCTAssertEqual(fixture.cache.windowDownloadFailure(for: current), .transport)

        network.updatePath(status: .satisfied, restricted: true)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: current))
        try await waitForControlledEvent("same-budget retry") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let retry = await fixture.downloader.startedRequest(at: 1)
        XCTAssertEqual(retry.sourceURL, current.url)
        XCTAssertNotEqual(retry.id, first.id)
    }

    func testReconnectBeforeFailureKeepsSharedFileAndImageDemand() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = makeDescriptor(name: "reconnect", collectionId: "pictures", tokenIndex: 0)
        let owner = UUID()
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            at: .init(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("original playback transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        let file = Task { await fixture.cache.file(for: item) }
        let image = Task { await fixture.cache.image(for: item) }
        try await waitForControlledEvent("both callers join the original transfer") {
            await fixture.downloader.waitForPriorityUpdateCount(2)
        }

        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("retry on the new connection") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let retry = await fixture.downloader.startedRequest(at: 1)
        XCTAssertEqual(retry.sourceURL, first.sourceURL)
        XCTAssertEqual(retry.priority, 1)
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 1)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 1)
        let succeeded = await fixture.downloader.succeed(requestID: retry.id, data: Data([1]))
        XCTAssertTrue(succeeded)
        try await waitForControlledEvent("retried image decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let expected = makeImage(.purple)
        let decoded = await fixture.decoder.completeNext(with: .init(image: expected))
        XCTAssertTrue(decoded)
        let fileURL = try await waitForControlledTaskValue(file, event: "retried file")
        let result = try await waitForControlledTaskValue(image, event: "retried image")
        XCTAssertEqual(fileURL, fixture.layout.location(for: item).mediaURL)
        XCTAssertTrue(result === expected)
        fixture.cache.clearActiveWindow(ownerId: owner)
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
    }

    func testDelayedReconnectSnapshotDoesNotRetryTwice() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let current = try prepareSingleItem(in: fixture.cache)
        try await waitForControlledEvent("offline transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        fixture.cache.beforeWindowAvailabilityCommitForTesting = { await gate.pause() }
        network.updatePath(status: .satisfied, restricted: false)
        try await waitForControlledEvent("reconnect snapshot") { await gate.waitUntilPaused() }

        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("retry before the snapshot commits") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let retry = await fixture.downloader.startedRequest(at: 1)
        await fixture.downloader.fail(requestID: retry.id)
        try await waitForDownloadToFinish(current, in: fixture.cache)
        await gate.resume()
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: current))
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: current))

        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: current))
        network.updatePath(status: .unsatisfied, restricted: true)
        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("next reconnect permits one new attempt") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 3)
    }

    func testNetworkChangesDoNotRedownloadCorruptImageUntilNewWindow() async throws {
        let original = makeDescriptor(name: "corrupt", collectionId: "offline", tokenIndex: 0)
        let context = PlayerMediaWindowBuilder.Position(collectionId: original.collectionId, tokenIndex: 0, tokenCount: 1)
        let network = PlayerMediaNetwork()
        network.updatePath(status: .satisfied, restricted: false)
        let fixture = try makeControlledCacheFixture(network: network)
        let owner = UUID()
        let builder = PlayerMediaWindowBuilder { _, _ in original }
        let item = try XCTUnwrap(fixture.cache.prepareWindow(
            at: context, ownerId: owner, direction: .forward, using: builder
        )).currentDescriptor
        try await waitForControlledEvent("original download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let request = await fixture.downloader.startedRequest(at: 0)
        let downloaded = await fixture.downloader.succeed(requestID: request.id, data: Data([1]))
        XCTAssertTrue(downloaded)
        try await waitForControlledEvent("original decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let completed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("corrupt image cleanup") {
            while await fixture.cache.hasForegroundWorkForTesting(for: item) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))
        for restricted in [true, false] {
            network.updatePath(status: .satisfied, restricted: restricted)
            try await fixture.cache.waitForWindowWorkForTesting()
            XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: item))
        }

        fixture.cache.prepareWindow(at: context, ownerId: owner, direction: .forward, using: builder)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: item))
    }

    func testReconnectDoesNotRetryCancelledOrNonTransportFailures() async throws {
        for failure in [DownloadableMediaDownloadFailure.cancelled, .invalidResponse, .staging] {
            let network = PlayerMediaNetwork()
            let fixture = try makeControlledCacheFixture(network: network)
            let current = try prepareSingleItem(in: fixture.cache)
            try await waitForControlledEvent("initial transfer") {
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            let first = await fixture.downloader.startedRequest(at: 0)
            network.updatePath(status: .satisfied, restricted: true)
            try await fixture.cache.waitForWindowWorkForTesting()
            await fixture.downloader.fail(requestID: first.id, reason: failure)
            try await waitForDownloadToFinish(current, in: fixture.cache)
            network.updatePath(status: .unsatisfied, restricted: true)
            network.updatePath(status: .satisfied, restricted: true)
            try await fixture.cache.waitForWindowWorkForTesting()
            XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: current))
            let snapshot = await fixture.downloader.snapshot()
            XCTAssertEqual(snapshot.startedRequestIDs, [first.id])
        }
    }

    func testNetworkHandoffResizesActiveDownloadsWithoutInterruptingPlaybackOrLeases() async throws {
        let items = (0..<100).map { makeAnimatedDescriptor(name: "handoff-\($0)", collectionId: "handoff", tokenIndex: $0) }
        let context = PlayerMediaWindowBuilder.Position(collectionId: "handoff", tokenIndex: 50, tokenCount: items.count)
        let builder = PlayerMediaWindowBuilder { _, index in items[index] }
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let owner = UUID()
        let current = items[50]
        let third = items[53]
        let fourth = items[54]
        let far = items[60]
        fixture.cache.prepareWindow(at: context, ownerId: owner, direction: .forward, using: builder)
        try await waitForControlledEvent("foreground transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let foreground = await fixture.downloader.startedRequest(at: 0)
        XCTAssertEqual(foreground.sourceURL, current.url)
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: far))

        network.updatePath(status: .satisfied, restricted: false)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: far))
        let completed = await fixture.downloader.succeed(requestID: foreground.id, data: Data([1]))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("four neighboring transfers") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        let beforeThird = await fixture.downloader.startedRequest(for: third.url)
        let beforeFourth = await fixture.downloader.startedRequest(for: fourth.url)
        let thirdID = try XCTUnwrap(beforeThird).id
        let leasedID = try XCTUnwrap(beforeFourth).id
        let lease = fixture.cache.fileLease(for: fourth)
        defer { lease.release() }

        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("over-budget transfer cancellation") {
            await fixture.downloader.waitForCancellation(of: thirdID)
        }
        try await fixture.cache.waitForWindowWorkForTesting()
        let restricted = await fixture.downloader.snapshot()
        XCTAssertTrue(restricted.activeRequestIDs.contains(leasedID))
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: far))
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: items[51]))
        XCTAssertNotNil(fixture.cache.knownLocalFileURL(for: current))

        network.updatePath(status: .satisfied, restricted: false)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: far))
        fixture.cache.clearActiveWindow(ownerId: owner)
        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: far))
    }
}
#endif
