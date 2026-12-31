import Foundation
@testable import PlayerPlayback
import XCTest

final class PlayerPageOrderTests: XCTestCase {
    func testAllShortOrdersMatchAnExplicitListOfPlayablePages() throws {
        for count in 1...6 {
            for mask in 1..<(1 << count) {
                let playable = (0..<count).filter { (mask & (1 << $0)) != 0 }
                let bounds = try XCTUnwrap(playable.first)...XCTUnwrap(playable.last)
                for anchor in playable {
                    for insertion in [nil] + playable.map(Optional.some) {
                        let order = PlayerPageOrder(anchorIndex: anchor, insertedIndex: insertion)
                        var indices = Array(0..<count)
                        if let insertion { indices.insert(insertion, at: anchor) }
                        let pages = indices.enumerated().compactMap { offset, index -> PlayerPagePosition? in
                            playable.contains(index) ? .init(position: offset - anchor) : nil
                        }
                        XCTAssertEqual(order.bounds(for: bounds)?.lowerBound, pages.first?.position)
                        XCTAssertEqual(order.bounds(for: bounds)?.upperBound, pages.last?.position)
                        for (offset, index) in indices.enumerated() {
                            let page = PlayerPagePosition(position: offset - anchor)
                            let isInserted = insertion != nil && offset == anchor
                            XCTAssertEqual(order.tokenIndex(for: page), index)
                            XCTAssertEqual(order.tokenIndex(for: .initial, offset: page.position), index)
                            if !isInserted { XCTAssertEqual(order.position(forTokenIndex: index), page) }
                            let navigation = order.navigation(at: page, within: bounds, isPlayable: playable.contains)
                            let indexed = order.navigation(at: page, within: bounds, candidates: IndexSet(playable)) { _ in true }
                            XCTAssertEqual(indexed, navigation)
                            guard let i = pages.firstIndex(of: page) else {
                                XCTAssertNil(navigation)
                                continue
                            }
                            let current = try XCTUnwrap(navigation)
                            XCTAssertEqual(current.isInserted, isInserted)
                            XCTAssertEqual(current.tokenIndex, index)
                            XCTAssertEqual(current.destination(.back), i > 0 ? pages[i - 1] : nil)
                            XCTAssertEqual(current.destination(.forward), i + 1 < pages.count ? pages[i + 1] : nil)
                            XCTAssertEqual(current.isCollectionComplete, page == pages.last && !isInserted)
                        }
                    }
                }
            }
        }
    }

    func testNavigationJumpsAcrossGapsAndStillValidatesEachCandidate() throws {
        let order = PlayerPageOrder(anchorIndex: 500_000)
        let candidates = IndexSet([0, 500_000, 700_000, 999_999])
        var probes = [Int]()
        let page = try XCTUnwrap(order.navigation(at: .initial, within: 0...999_999, candidates: candidates) { index in
            probes.append(index)
            return index != 700_000
        })
        XCTAssertEqual(page.previousPosition?.position, -500_000)
        XCTAssertEqual(page.nextPosition?.position, 499_999)
        XCTAssertEqual(probes, [500_000, 0, 700_000, 999_999])
    }

    func testDisjointWidgetAndOrdinaryRangeAreOneCandidateStepApart() throws {
        let indices = 499_999...500_001
        let all = IndexSet(integersIn: 0..<1_000_000)
        for direction in [PlayerPagerDirection.forward, .back] {
            let forward = direction == .forward
            let reverse: PlayerPagerDirection = forward ? .back : .forward
            let order = PlayerPageOrder(anchorIndex: forward ? 0 : 999_999, insertedIndex: 500_000)
            let boundary = forward ? indices.lowerBound : indices.upperBound
            let edge = try XCTUnwrap(order.position(forTokenIndex: boundary))
            let copy = try XCTUnwrap(order.position(forTokenIndex: 500_000))
            for candidates in [nil, all] {
                XCTAssertEqual(order.nearestCandidate(
                    startingAt: .initial.advanced(by: direction.rawValue), direction: direction,
                    within: indices, candidates: candidates
                ), edge)
                XCTAssertEqual(order.nearestCandidate(
                    startingAt: edge.advanced(by: reverse.rawValue), direction: reverse,
                    within: indices, candidates: candidates
                ), .initial)
                var probes = [Int]()
                XCTAssertEqual(order.destination(from: .initial, direction: direction, within: indices, candidates: candidates) {
                    probes.append($0)
                    return $0 != boundary
                }, copy)
                XCTAssertEqual(probes, [boundary, 500_000])
                XCTAssertEqual(order.destination(from: copy, direction: reverse, within: indices, candidates: candidates) {
                    $0 != boundary
                }, .initial)
            }
            var sparse = all
            sparse.remove(boundary)
            XCTAssertEqual(order.destination(from: .initial, direction: direction, within: indices, candidates: sparse) { _ in true }, copy)
            XCTAssertEqual(order.destination(from: copy, direction: reverse, within: indices, candidates: sparse) { _ in true }, .initial)
        }
    }

    func testIndexedPageWindowDoesNotVisitUnavailableRows() throws {
        let order = PlayerPageOrder(anchorIndex: 500_000, insertedIndex: 999_999)
        let candidates = IndexSet([0, 500_000, 999_999])
        let indices = 0...999_999
        var probes = 0
        let bounds = try XCTUnwrap(order.bounds(for: indices))
        let window = try XCTUnwrap(PlayerPageWindow(around: .initial, within: bounds, advance: {
            order.destination(from: $0, direction: $1, within: indices, candidates: candidates) { _ in true }
        }) { position in
            probes += 1
            return order.tokenIndex(for: position)
        })
        XCTAssertEqual(window.pages, [0, 999_999, 500_000, 999_999])
        XCTAssertEqual(window.centerIndex, 1)
        XCTAssertEqual(probes, 4)
    }

    func testNavigationSkipsAnOutOfRangeWidgetInBothDirections() throws {
        let indices = 3...4
        for insertedIndex in [1, 7] {
            let order = PlayerPageOrder(anchorIndex: 4, insertedIndex: insertedIndex)
            let before = try XCTUnwrap(order.position(forTokenIndex: 3))
            let after = try XCTUnwrap(order.position(forTokenIndex: 4))
            let isPlayable: (Int) -> Bool = { index in
                XCTAssertTrue(indices.contains(index), "Probed token \(index) outside \(indices)")
                return true
            }
            XCTAssertNil(order.navigation(at: .initial, within: indices, isPlayable: isPlayable))
            let first = try XCTUnwrap(order.navigation(at: before, within: indices, isPlayable: isPlayable))
            let last = try XCTUnwrap(order.navigation(at: after, within: indices, isPlayable: isPlayable))
            XCTAssertNil(first.previousPosition)
            XCTAssertEqual(first.nextPosition, after)
            XCTAssertEqual(last.previousPosition, before)
            XCTAssertNil(last.nextPosition)

            let only = try XCTUnwrap(order.navigation(at: after, within: 4...4) { index in
                XCTAssertEqual(index, 4)
                return true
            })
            XCTAssertNil(only.previousPosition)
            XCTAssertNil(only.nextPosition)
        }
    }

    func testUninsertedWindowStartingAboveAnchorExcludesEarlierPages() throws {
        let order = PlayerPageOrder(anchorIndex: 2)
        let indices = 5...7
        let isPlayable: (Int) -> Bool = { index in
            XCTAssertTrue(indices.contains(index), "Probed token \(index) outside \(indices)")
            return index != 6
        }
        XCTAssertEqual(order.bounds(for: indices), 3...5)
        let first = try XCTUnwrap(order.navigation(at: .init(position: 3), within: indices, isPlayable: isPlayable))
        let last = try XCTUnwrap(order.navigation(at: .init(position: 5), within: indices, isPlayable: isPlayable))
        XCTAssertNil(first.previousPosition)
        XCTAssertEqual(first.nextPosition, last.position)
        XCTAssertEqual(last.previousPosition, first.position)
        XCTAssertNil(last.nextPosition)
        XCTAssertEqual(order.bounds(for: 7...7), 5...5)
    }

    func testWidgetAtZeroPreservesNavigationUpToTheLastRepresentablePage() throws {
        let order = PlayerPageOrder(anchorIndex: 0, insertedIndex: 0)
        let last = PlayerPagePosition(position: Int.max)
        for upper in [Int.max - 1, Int.max] {
            let indices = 0...upper
            XCTAssertEqual(order.bounds(for: indices), 0...Int.max)
            XCTAssertEqual(order.destination(from: .initial, direction: .forward, within: indices) { _ in true },
                           .init(position: 1))
            let end = try XCTUnwrap(order.navigation(at: last, within: indices) { _ in true })
            XCTAssertEqual(end.tokenIndex, Int.max - 1)
            XCTAssertEqual(end.previousPosition, .init(position: Int.max - 1))
            XCTAssertNil(end.nextPosition)
        }
        XCTAssertEqual(order.position(forTokenIndex: Int.max - 1), last)
        XCTAssertNil(order.position(forTokenIndex: Int.max))
        XCTAssertNil(order.bounds(for: Int.max...Int.max))
        XCTAssertNil(order.destination(from: .initial, direction: .forward, within: Int.max...Int.max) { _ in true })
    }

    func testExtremeTokenCanStillAppearAsAWidgetOrAtANonzeroAnchor() throws {
        let indices = Int.max...Int.max
        let widget = PlayerPageOrder(anchorIndex: 0, insertedIndex: Int.max)
        XCTAssertEqual(widget.bounds(for: indices), 0...0)
        let only = try XCTUnwrap(widget.navigation(at: .initial, within: indices) { _ in true })
        XCTAssertEqual(only.tokenIndex, Int.max)
        XCTAssertNil(only.previousPosition)
        XCTAssertNil(only.nextPosition)

        let shifted = PlayerPageOrder(anchorIndex: 1, insertedIndex: 0)
        XCTAssertEqual(shifted.position(forTokenIndex: Int.max)?.position, Int.max)
        XCTAssertEqual(shifted.tokenIndex(for: .init(position: Int.max)), Int.max)
        let plain = PlayerPageOrder(anchorIndex: 0)
        XCTAssertEqual(plain.position(forTokenIndex: Int.max)?.position, Int.max)
        XCTAssertNil(PlayerPageOrder(anchorIndex: Int.min).position(forTokenIndex: 0))
    }

    func testDuplicateWidgetAnchorRetainsBothPagesAndRejectsOverflow() throws {
        let order = PlayerPageOrder(anchorIndex: 9, insertedIndex: 9)
        XCTAssertEqual(order.tokenIndex(for: .initial), 9)
        XCTAssertEqual(order.position(forTokenIndex: 9), .init(position: 1))
        XCTAssertNil(order.tokenIndex(for: .init(position: .max)))
        XCTAssertNil(order.tokenIndex(for: .init(position: .max), offset: 1))
        XCTAssertNil(order.tokenIndex(for: .init(position: .min), offset: -1))
        XCTAssertNil(order.tokenIndex(for: .init(position: -10)))
        XCTAssertNil(order.destination(from: .init(position: .max), direction: .forward, within: 9...9) { _ in true })
        XCTAssertNil(order.destination(from: .init(position: .min), direction: .back, within: 9...9) { _ in true })
        let inserted = try XCTUnwrap(order.navigation(at: .initial, within: 9...9) { $0 == 9 })
        XCTAssertFalse(inserted.isCollectionComplete)
        XCTAssertEqual(inserted.nextPosition, order.position(forTokenIndex: 9))
        let real = try XCTUnwrap(order.navigation(at: .init(position: 1), within: 9...9) { $0 == 9 })
        XCTAssertTrue(real.isCollectionComplete)
        XCTAssertEqual(real.previousPosition, .initial)
    }
}
