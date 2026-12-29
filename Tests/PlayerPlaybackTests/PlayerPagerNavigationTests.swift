import PlayerPlayback
import XCTest

final class PlayerPagerNavigationTests: XCTestCase {
    private func canRender(_ page: PlayerPagePosition) -> Bool {
        (-2...2).contains(page.position)
    }

    func testIgnoredInputDoesNotInterruptTheCurrentPageTurn() {
        var pager = PlayerPagerNavigation(repeatedInput: .ignore)
        XCTAssertEqual(
            pager.request(.back, from: .initial, within: -2...2, animated: true, canRender: canRender),
            .start(.init(position: -1))
        )
        XCTAssertEqual(pager.request(.forward, from: .initial, within: -2...2, animated: false, canRender: canRender), .rejected)
        XCTAssertTrue(pager.isTransitioning)
        XCTAssertNil(pager.finishTransition())
        XCTAssertFalse(pager.isTransitioning)
        XCTAssertEqual(
            pager.request(.forward, from: .init(position: -1), within: -2...2, animated: false, canRender: canRender),
            .start(.initial)
        )
    }

    func testOnlyLatestDirectionIsReplayedFromTheSettledPage() throws {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        pager.beginTransition()
        XCTAssertEqual(pager.request(.back, from: .initial, within: -2...2, animated: true, canRender: canRender), .queued)
        XCTAssertEqual(pager.request(.forward, from: .initial, within: -2...2, animated: false, canRender: canRender), .queued)
        let queued = try XCTUnwrap(pager.finishTransition())
        XCTAssertFalse(queued.animated)
        XCTAssertEqual(
            pager.request(queued.direction, from: .init(position: 1), within: -2...2, animated: queued.animated, canRender: canRender),
            .start(.init(position: 2))
        )
        XCTAssertNil(pager.finishTransition())
    }

    func testInvalidRequestClearsPendingTurnWithoutEndingSwipe() {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        pager.beginTransition()
        let end = PlayerPagePosition(position: 2)
        XCTAssertEqual(pager.request(.back, from: end, within: -2...2, animated: true, canRender: canRender), .queued)
        XCTAssertEqual(pager.request(.forward, from: end, within: -2...2, animated: true, canRender: canRender), .rejected)
        XCTAssertTrue(pager.isTransitioning)
        XCTAssertNil(pager.finishTransition())
    }

    func testQueuedTurnIsRevalidatedAfterArrivingAtLastPage() throws {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        let source = PlayerPagePosition(position: 1)
        let end = PlayerPagePosition(position: 2)
        XCTAssertEqual(pager.request(.forward, from: source, within: -2...2, animated: true, canRender: canRender), .start(end))
        XCTAssertEqual(pager.request(.forward, from: source, within: -2...2, animated: true, canRender: canRender), .queued)
        let queued = try XCTUnwrap(pager.finishTransition())
        XCTAssertEqual(pager.request(queued.direction, from: end, within: -2...2, animated: queued.animated, canRender: canRender), .rejected)
        XCTAssertFalse(pager.isTransitioning)
    }

    func testPagingSkipsUnavailablePositionsWithinTheCollection() {
        let bounds = -4...5
        let first = PlayerPagePosition(position: -3)
        let last = PlayerPagePosition(position: 4)
        func playable(_ page: PlayerPagePosition) -> Bool {
            XCTAssertTrue(bounds.contains(page.position))
            return page == first || page == last
        }
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        XCTAssertEqual(
            pager.request(.forward, from: first, within: bounds, animated: true, canRender: playable),
            .start(last)
        )
        XCTAssertEqual(PlayerPagerDirection.back.destination(from: last, within: bounds, canRender: playable), first)
        XCTAssertNil(PlayerPagerDirection.forward.destination(from: last, within: bounds, canRender: playable))
        XCTAssertNil(PlayerPagerDirection.back.destination(from: first, within: bounds, canRender: playable))
    }

    func testOverflowNeverProducesADestination() {
        XCTAssertNil(PlayerPagerDirection.forward.destination(from: .init(position: .max), within: 0...Int.max) { _ in true })
        XCTAssertNil(PlayerPagerDirection.back.destination(from: .init(position: .min), within: Int.min...0) { _ in true })
    }
}
