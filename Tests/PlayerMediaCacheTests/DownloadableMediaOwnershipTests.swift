#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaOwnershipTests: MediaCacheTestCase {
    func testWrongOwnerCannotClearExclusiveWindow() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let descriptor = makeAnimatedDescriptor(
            name: "wrong-owner",
            collectionId: "exclusive-window",
            tokenIndex: 0
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("exclusive window download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id

        fixture.cache.clearActiveWindow(ownerId: UUID())

        XCTAssertTrue(
            fixture.cache.hasForegroundFileWorkForTesting(for: descriptor)
        )
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertTrue(snapshot.activeRequestIDs.contains(requestID))
    }

    func testClearingWindowKeepsOnlyLeasedDownloadProtected() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let current = makeAnimatedDescriptor(name: "current", collectionId: "window", tokenIndex: 0)
        let leased = makeAnimatedDescriptor(name: "leased", collectionId: "window", tokenIndex: 1)
        let queued = makeAnimatedDescriptor(name: "queued", collectionId: "window", tokenIndex: 2)
        let descriptors = [current, leased, queued]
        let lease = fixture.cache.fileLease(for: leased)
        defer { lease.release() }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: current,
                descriptors: descriptors,
                decodedDescriptors: [],
                adjacentDescriptor: leased
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("current and leased downloads") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let leasedRequest = await fixture.downloader.startedRequest(for: leased.url)
        let leasedID = try XCTUnwrap(leasedRequest).id
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: queued))
        let paths = Set(descriptors.flatMap { fixture.layout.diskPaths(for: $0) })
        XCTAssertEqual(fixture.cache.protectedDiskPathsForTesting(), paths)

        fixture.cache.clearActiveWindow(ownerId: ownerID)

        try await waitForControlledEvent("unleased download cancellation") {
            while await fixture.cache.hasScheduledFileWorkForTesting(for: current) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 2)
        XCTAssertEqual(snapshot.activeRequestIDs, [leasedID])
        XCTAssertEqual(
            fixture.cache.protectedDiskPathsForTesting(),
            Set(fixture.layout.diskPaths(for: leased))
        )
    }

    func testSuspendingExclusiveWindowCancelsForegroundDownload() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let descriptor = makeAnimatedDescriptor(
            name: "suspended-window",
            collectionId: "exclusive-window",
            tokenIndex: 0
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("suspended window download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id

        fixture.cache.suspendActiveWindow(ownerId: ownerID)
        try await waitForControlledEvent("suspended window cancellation") {
            await fixture.downloader.waitForCancellation(of: requestID)
        }

        XCTAssertFalse(
            fixture.cache.hasForegroundFileWorkForTesting(for: descriptor)
        )
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertFalse(snapshot.activeRequestIDs.contains(requestID))
    }

    func testNewestCooperativeWindowOwnsForegroundSelection() async throws {
        let fixture = try makeControlledCacheFixture()
        let firstOwnerID = UUID()
        let secondOwnerID = UUID()
        let collectionID = "cooperative-window"
        let firstDescriptor = makeAnimatedDescriptor(
            name: "cooperative-first",
            collectionId: collectionID,
            tokenIndex: 0
        )
        let secondDescriptor = makeAnimatedDescriptor(
            name: "cooperative-second",
            collectionId: collectionID,
            tokenIndex: 1
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: firstDescriptor,
                descriptors: [firstDescriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: firstOwnerID,
            ownership: .cooperative(.macPlayerPager)
        )
        try await waitForControlledEvent("first cooperative window") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let optionalFirstRequest = await fixture.downloader.latestStartedRequest(
            for: firstDescriptor.url
        )
        let firstRequest = try XCTUnwrap(optionalFirstRequest)

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: secondDescriptor,
                descriptors: [secondDescriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: secondOwnerID,
            ownership: .cooperative(.macCollectionBrowser)
        )
        try await waitForControlledEvent("newest cooperative window") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let demotion = try await waitForControlledEvent("old cooperative transfer demoted") {
            await fixture.downloader.waitForEffectivePriority(0, requestID: firstRequest.id, afterRevision: 0)
        }
        let optionalSecondRequest = await fixture.downloader.latestStartedRequest(
            for: secondDescriptor.url
        )
        let secondRequest = try XCTUnwrap(optionalSecondRequest)

        XCTAssertFalse(
            fixture.cache.hasForegroundFileWorkForTesting(
                for: firstDescriptor
            )
        )
        XCTAssertTrue(
            fixture.cache.hasForegroundFileWorkForTesting(
                for: secondDescriptor
            )
        )
        let transferring = await fixture.downloader.snapshot()
        XCTAssertTrue(transferring.cancelledRequestIDs.isEmpty)
        XCTAssertEqual(transferring.activeRequestIDs, [firstRequest.id, secondRequest.id])

        let didCompleteSecond = await fixture.downloader.succeed(
            requestID: secondRequest.id,
            data: Data("second".utf8)
        )
        XCTAssertTrue(didCompleteSecond)
        let revision = try XCTUnwrap(demotion).effectiveRevision
        try await waitForControlledEvent("old cooperative transfer restored") {
            _ = await fixture.downloader.waitForEffectivePriority(
                0.5, requestID: firstRequest.id, afterRevision: revision
            )
        }
        let restored = await fixture.downloader.snapshot()
        XCTAssertEqual(restored.startedRequestIDs, [firstRequest.id, secondRequest.id])
        XCTAssertEqual(restored.activeRequestIDs, [firstRequest.id])
    }
}
#endif
