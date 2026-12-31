import PlayerPlayback
import XCTest

final class PlayerPagerNavigationTests: XCTestCase {
    private let order = PlayerPageOrder(anchorIndex: 2)

    private func target(_ direction: PlayerPagerDirection, from page: PlayerPagePosition) -> PlayerPagePosition? {
        order.destination(from: page, direction: direction, within: 0...4) { _ in true }
    }

    func testIgnoredInputDoesNotInterruptTheCurrentPageTurn() {
        var pager = PlayerPagerNavigation(repeatedInput: .ignore)
        XCTAssertEqual(
            pager.request(.back, target: target(.back, from: .initial), animated: true),
            .start(.init(position: -1))
        )
        XCTAssertEqual(pager.request(.forward, target: target(.forward, from: .initial), animated: false), .rejected)
        XCTAssertTrue(pager.isTransitioning)
        XCTAssertNil(pager.finishTransition())
        XCTAssertFalse(pager.isTransitioning)
        XCTAssertEqual(
            pager.request(.forward, target: target(.forward, from: .init(position: -1)), animated: false),
            .start(.initial)
        )
    }

    func testOnlyLatestDirectionIsReplayedFromTheSettledPage() throws {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        pager.beginTransition()
        XCTAssertEqual(pager.request(.back, target: target(.back, from: .initial), animated: true), .queued)
        XCTAssertEqual(pager.request(.forward, target: target(.forward, from: .initial), animated: false), .queued)
        let queued = try XCTUnwrap(pager.finishTransition())
        XCTAssertFalse(queued.animated)
        XCTAssertEqual(
            pager.request(queued.direction, target: target(queued.direction, from: .init(position: 1)), animated: queued.animated),
            .start(.init(position: 2))
        )
        XCTAssertNil(pager.finishTransition())
    }

    func testInvalidRequestClearsPendingTurnWithoutEndingSwipe() {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        pager.beginTransition()
        let end = PlayerPagePosition(position: 2)
        XCTAssertEqual(pager.request(.back, target: target(.back, from: end), animated: true), .queued)
        XCTAssertEqual(pager.request(.forward, target: target(.forward, from: end), animated: true), .rejected)
        XCTAssertTrue(pager.isTransitioning)
        XCTAssertNil(pager.finishTransition())
    }

    func testQueuedTurnIsRevalidatedAfterArrivingAtLastPage() throws {
        var pager = PlayerPagerNavigation(repeatedInput: .queueLatest)
        let source = PlayerPagePosition(position: 1)
        let end = PlayerPagePosition(position: 2)
        XCTAssertEqual(pager.request(.forward, target: target(.forward, from: source), animated: true), .start(end))
        XCTAssertEqual(pager.request(.forward, target: target(.forward, from: source), animated: true), .queued)
        let queued = try XCTUnwrap(pager.finishTransition())
        XCTAssertEqual(pager.request(queued.direction, target: target(queued.direction, from: end), animated: queued.animated), .rejected)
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
            pager.request(.forward, target: PlayerPagerDirection.forward.destination(
                from: first, within: bounds, canRender: playable
            ), animated: true),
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
