import XCTest
@testable import nft_player_vision

nonisolated final class CollectionsGridVisibleRowTests: XCTestCase {
    private func row(width: CGFloat, offset: CGFloat, height: CGFloat = 360) throws -> CollectionsGridVisibleRow {
        try XCTUnwrap(CollectionsGridVisibleRow(
            gridWidth: width,
            contentOffsetY: offset,
            minimumItemWidth: 100,
            columnSpacing: 0,
            rowSpacing: 0,
            visibleItemCount: 240,
            viewportHeight: height
        ))
    }

    func testResizeAfterRestorationReportsChangeEvenWhenFirstIndexStaysZero() throws {
        let fiveColumns = try row(width: 560, offset: 0)
        let threeColumns = try row(width: 360, offset: 0)

        XCTAssertEqual(fiveColumns.firstDisplayedIndex, 0)
        XCTAssertEqual(threeColumns.firstDisplayedIndex, 0)
        XCTAssertNotEqual(fiveColumns, threeColumns)
    }

    func testScrollingWithinTheSameVisibleRowsDoesNotReportAnotherChange() throws {
        let top = try row(width: 360, offset: 1)
        XCTAssertEqual(top, try row(width: 360, offset: 119))
        XCTAssertEqual(try row(width: 360, offset: 120).firstDisplayedIndex, 3)
    }

    func testPartiallyVisibleBottomRowDoesNotConsumeAPrefetchRow() throws {
        let partial = try row(width: 360, offset: 119)
        XCTAssertEqual(partial.firstDisplayedIndex, 0)
        XCTAssertEqual(partial.nearbyIndices, Array(12..<18))
    }

    func testNegativeOffsetPrefetchesFromActualBottomEdge() throws {
        let inset = try row(width: 360, offset: -40, height: 380)
        XCTAssertEqual(inset.firstDisplayedIndex, 0)
        XCTAssertEqual(inset.nearbyIndices, Array(9..<15))
        let aboveGrid = try row(width: 360, offset: -500)
        XCTAssertEqual(aboveGrid.nearbyIndices, Array(0..<6))
    }

    func testPrefetchIsLimitedToTwoAdjacentRowsOnEachSide() throws {
        let first = try row(width: 360, offset: 0)
        XCTAssertEqual(first.nearbyIndices, Array(9..<15))
        let middle = try row(width: 360, offset: 480)
        XCTAssertEqual(middle.nearbyIndices, Array(21..<27) + (6..<12).reversed())
        let last = try row(width: 360, offset: 9240)
        XCTAssertEqual(last.nearbyIndices, Array((225..<231).reversed()))
    }

    func testTallerViewportMovesPrefetchBeyondNewlyVisibleRows() throws {
        let resized = try row(width: 360, offset: 0, height: 480)
        XCTAssertEqual(resized.nearbyIndices, Array(12..<18))
    }
}
