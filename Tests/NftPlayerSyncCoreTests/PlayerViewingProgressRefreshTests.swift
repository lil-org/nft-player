import XCTest
@testable import NftPlayerSyncCore

@MainActor
final class PlayerViewingProgressRefreshTests: XCTestCase {
    private let snapshot = PlayerViewingProgressSnapshot(
        progressByCollectionId: [:],
        percentagesByCollectionId: ["collection": 50],
        viewedToEndCollectionIds: [],
        recentContinueViewingProgresses: []
    )

    func testFirstAcceptedSnapshotLoadsAndPrewarmsOnlyOnce() throws {
        var refresh = PlayerViewingProgressRefresh()
        XCTAssertFalse(refresh.hasLoaded)
        XCTAssertEqual(refresh.snapshot, .empty)

        refresh.request()
        XCTAssertNil(refresh.apply(snapshot, id: 0))
        XCTAssertFalse(refresh.hasLoaded)
        XCTAssertEqual(refresh.snapshot, .empty)

        let first = try XCTUnwrap(refresh.apply(snapshot, id: refresh.requestID))
        XCTAssertTrue(first.isFirstLoad)
        XCTAssertTrue(first.shouldPrewarm)
        XCTAssertTrue(refresh.hasLoaded)
        XCTAssertEqual(refresh.snapshot, snapshot)

        refresh.request()
        let next = try XCTUnwrap(refresh.apply(.empty, id: refresh.requestID))
        XCTAssertFalse(next.isFirstLoad)
        XCTAssertFalse(next.shouldPrewarm)
        XCTAssertTrue(refresh.hasLoaded)
        XCTAssertEqual(refresh.snapshot, .empty)
    }

    func testSupersedingRequestPreservesPrewarmUntilCurrentSnapshotIsApplied() throws {
        var refresh = PlayerViewingProgressRefresh()
        _ = refresh.apply(snapshot, id: refresh.requestID)

        refresh.request(prewarm: true)
        let staleID = refresh.requestID
        refresh.request()
        XCTAssertNil(refresh.apply(.empty, id: staleID))
        XCTAssertEqual(refresh.snapshot, snapshot)

        let current = try XCTUnwrap(refresh.apply(.empty, id: refresh.requestID))
        XCTAssertFalse(current.isFirstLoad)
        XCTAssertTrue(current.shouldPrewarm)
        XCTAssertNil(refresh.apply(snapshot, id: staleID))
        XCTAssertEqual(refresh.snapshot, .empty)

        refresh.request()
        let next = try XCTUnwrap(refresh.apply(snapshot, id: refresh.requestID))
        XCTAssertFalse(next.shouldPrewarm)
    }

    func testCancelledTaskLeavesInitialLoadAndPrewarmPending() async throws {
        var refresh = PlayerViewingProgressRefresh()
        let task = Task { @MainActor in
            refresh.apply(self.snapshot, id: refresh.requestID)
        }
        task.cancel()
        let cancelled = await task.value

        XCTAssertNil(cancelled)
        XCTAssertFalse(refresh.hasLoaded)
        XCTAssertEqual(refresh.snapshot, .empty)
        let retry = try XCTUnwrap(refresh.apply(snapshot, id: refresh.requestID))
        XCTAssertTrue(retry.isFirstLoad)
        XCTAssertTrue(retry.shouldPrewarm)
    }
}
