import XCTest
@testable import NftPlayerSyncCore

final class PlayerPageWindowTests: XCTestCase {
    func testLargeCollectionResolvesOnlyTheWindowAroundTheRequestedPage() throws {
        var resolutions = 0
        let window = try XCTUnwrap(PlayerPageWindow(
            around: 6_000, firstTokenPosition: -1_000, lastTokenPosition: 13_996
        ) {
            resolutions += 1
            return $0
        })
        XCTAssertEqual(resolutions, 601)
        XCTAssertEqual(window.pages, Array(5_700...6_300))
        XCTAssertEqual(window.pages[window.centerIndex], 6_000)
        XCTAssertFalse(window.needsRecentering(at: window.centerIndex))
        XCTAssertTrue(window.needsRecentering(at: 75))
        XCTAssertTrue(window.needsRecentering(at: 525))
    }

    func testSmallCollectionKeepsAllRenderablePages() throws {
        let window = try XCTUnwrap(PlayerPageWindow(
            around: -20, firstTokenPosition: -50, lastTokenPosition: 949
        ) { $0.isMultiple(of: 2) ? $0 : nil })
        XCTAssertEqual(window.pages, Array(stride(from: -50, through: 948, by: 2)))
        XCTAssertEqual(window.centerIndex, 15)
        XCTAssertFalse(window.needsRecentering(at: 0))
        XCTAssertFalse(window.needsRecentering(at: 499))
    }

    func testWidgetBeforeFirstTokenIsReachableFromItsOrdinaryCopy() throws {
        let window = try XCTUnwrap(PlayerPageWindow(
            around: 1, firstTokenPosition: 1, lastTokenPosition: 10_000
        ) { $0 })
        XCTAssertEqual(window.pages.first, 0)
        XCTAssertEqual(window.centerIndex, 1)
        XCTAssertFalse(window.needsRecentering(at: 0))
        XCTAssertTrue(window.needsRecentering(at: window.pages.count - 1))
    }

    func testInsertedPageKeepsLogicalNeighborsEvenWhenItsTokenIsFarAway() throws {
        let window = try XCTUnwrap(PlayerPageWindow(
            around: 0, firstTokenPosition: -4_000, lastTokenPosition: 6_000
        ) { position in
            position == 0 ? 9_800 : 4_000 + position - (position > 0 ? 1 : 0)
        })
        XCTAssertEqual(Array(window.pages[299...301]), [3_999, 9_800, 4_000])
    }

    func testBothDirectionsCrossMultipleWindowsAndLongUnrenderableGaps() throws {
        let positions = (-3_200...2_000).filter { !(-2_100 ... -400).contains($0) && $0.isMultiple(of: 2) }
        let valid = Set(positions)
        func makeWindow(_ position: Int) throws -> PlayerPageWindow<Int> {
            try XCTUnwrap(PlayerPageWindow(
                around: position, firstTokenPosition: -3_200, lastTokenPosition: 2_000
            ) { valid.contains($0) ? $0 : nil })
        }
        for step in [-1, 1] {
            let expected = step == 1 ? positions : Array(positions.reversed())
            var window = try makeWindow(expected[0])
            var index = window.centerIndex
            for position in expected {
                guard window.pages.indices.contains(index) else {
                    return XCTFail("Navigation stopped at a window boundary")
                }
                XCTAssertEqual(window.pages[index], position)
                if window.needsRecentering(at: index) {
                    window = try makeWindow(position)
                    index = window.centerIndex
                }
                index += step
            }
            XCTAssertFalse(window.pages.indices.contains(index))
        }
    }

    func testInvalidCenterCannotSelectAnotherPage() {
        XCTAssertNil(PlayerPageWindow(around: 1, firstTokenPosition: -2, lastTokenPosition: 2) {
            $0 == 1 ? nil : $0
        })
        XCTAssertNil(PlayerPageWindow(around: 5, firstTokenPosition: -2, lastTokenPosition: 2) { $0 })
    }
}
