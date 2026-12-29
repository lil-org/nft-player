import PlayerPlayback
import XCTest

final class PlayerPagerNavigationTests: XCTestCase {
    private func canRender(_ page: PlayerPagePosition) -> Bool {
        (-2...2).contains(page.position)
    }

    func testIgnoredInputDoesNotInterruptTheCurrentPageTurn() {
        var pager = PlayerPagerNavigation(repeatedInput: .ignore)
        XCTAssertEqual(
            pager.request(.back, from: .initial, animated: true, canRender: canRender),
            .start(.init(position: -1))
        )
        XCTAssertEqual(pager.request(.forward, from: .initial, animated: false, canRender: canRender), .rejected)
        XCTAssertTrue(pager.isTransitioning)
        XCTAssertNil(pager.finishTransition())
        XCTAssertFalse(pager.isTransitioning)
        XCTAssertEqual(
            pager.request(.forward, from: .init(position: -1), animated: false, canRender: canRender),
            .start(.initial)
        )
    }

    func testOnlyLatestDirectionIsReplayedFromTheSettledPage() throws {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        pager.beginTransition()
        XCTAssertEqual(pager.request(.back, from: .initial, animated: true, canRender: canRender), .queued)
        XCTAssertEqual(pager.request(.forward, from: .initial, animated: false, canRender: canRender), .queued)
        let queued = try XCTUnwrap(pager.finishTransition())
        XCTAssertFalse(queued.animated)
        XCTAssertEqual(
            pager.request(queued.direction, from: .init(position: 1), animated: queued.animated, canRender: canRender),
            .start(.init(position: 2))
        )
        XCTAssertNil(pager.finishTransition())
    }

    func testInvalidRequestClearsPendingTurnWithoutEndingSwipe() {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        pager.beginTransition()
        let end = PlayerPagePosition(position: 2)
        XCTAssertEqual(pager.request(.back, from: end, animated: true, canRender: canRender), .queued)
        XCTAssertEqual(pager.request(.forward, from: end, animated: true, canRender: canRender), .rejected)
        XCTAssertTrue(pager.isTransitioning)
        XCTAssertNil(pager.finishTransition())
    }

    func testQueuedTurnIsRevalidatedAfterArrivingAtLastPage() throws {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        let source = PlayerPagePosition(position: 1)
        let end = PlayerPagePosition(position: 2)
        XCTAssertEqual(pager.request(.forward, from: source, animated: true, canRender: canRender), .start(end))
        XCTAssertEqual(pager.request(.forward, from: source, animated: true, canRender: canRender), .queued)
        let queued = try XCTUnwrap(pager.finishTransition())
        XCTAssertEqual(pager.request(queued.direction, from: end, animated: queued.animated, canRender: canRender), .rejected)
        XCTAssertFalse(pager.isTransitioning)
    }

    func testOverflowNeverProducesADestination() {
        XCTAssertNil(PlayerPagerDirection.forward.destination(from: .init(position: .max)) { _ in true })
        XCTAssertNil(PlayerPagerDirection.back.destination(from: .init(position: .min)) { _ in true })
    }
}
