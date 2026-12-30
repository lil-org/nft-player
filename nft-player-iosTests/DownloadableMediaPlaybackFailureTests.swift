#if DEBUG
import Foundation
import os
import UIKit
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest
@testable import nft_player_ios

@MainActor
extension DownloadableMediaCacheTests {
    func testPlaybackFailureReportsOnlySettledAttemptsAndClearsDuringDirectRetry() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = makeAnimatedDescriptor(name: "window", collectionId: "web", tokenIndex: 0)
        let owner = UUID()
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: PlayerTokenContext(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        let failures = OSAllocatedUnfairLock(initialState: [PlayerMediaFileResolver.Failure]())
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaWindowDownloadDidFail, object: nil, queue: nil
        ) { [cache = fixture.cache] note in
            XCTAssertEqual(note.object as? PlayerMediaDescriptor, item)
            MainActor.assumeIsolated {
                guard let failure = cache.windowDownloadFailure(for: item) else {
                    return XCTFail("Failure must be readable when published")
                }
                XCTAssertFalse(cache.hasForegroundWorkForTesting(for: item))
                failures.withLock { $0.append(failure) }
            }
        }
        defer { fixture.notificationCenter.removeObserver(observer) }

        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("offline download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("automatic retry") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
        XCTAssertTrue(failures.withLock { $0.isEmpty })

        let retry = await fixture.downloader.startedRequest(at: 1)
        await fixture.downloader.fail(requestID: retry.id)
        try await waitForDownloadToFinish(item, in: fixture.cache)
        XCTAssertEqual(failures.withLock { $0 }, [.transport])
        XCTAssertEqual(fixture.cache.windowDownloadFailure(for: item), .transport)

        let direct = Task { await fixture.cache.file(for: item) }
        try await waitForControlledEvent("direct retry") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
        let request = await fixture.downloader.startedRequest(at: 2)
        await fixture.downloader.fail(requestID: request.id, reason: .invalidResponse)
        let result = try await waitForControlledTaskValue(direct, event: "direct retry failure")
        XCTAssertNil(result)
        XCTAssertEqual(failures.withLock { $0 }, [.transport, .unavailable])
        XCTAssertEqual(fixture.cache.windowDownloadFailure(for: item), .unavailable)

        fixture.cache.clearActiveWindow(ownerId: owner)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
    }

    func testPlaybackFailureIgnoresCancellationAndLateLeasedTransfer() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeAnimatedDescriptor(name: "late", collectionId: "web", tokenIndex: 0)
        let owner = UUID()
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: PlayerTokenContext(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaWindowDownloadDidFail, object: nil, queue: nil
        ) { _ in XCTFail("Cancelled or obsolete work should not trigger fallback") }
        defer { fixture.notificationCenter.removeObserver(observer) }

        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("initial download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id, reason: .cancelled)
        try await waitForDownloadToFinish(item, in: fixture.cache)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))

        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("leased download") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let second = await fixture.downloader.startedRequest(at: 1)
        let lease = fixture.cache.fileLease(for: item)
        defer { lease.release() }
        fixture.cache.clearActiveWindow(ownerId: owner)
        await fixture.downloader.fail(requestID: second.id, reason: .staging)
        try await waitForDownloadToFinish(item, in: fixture.cache)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
    }
}
#endif
