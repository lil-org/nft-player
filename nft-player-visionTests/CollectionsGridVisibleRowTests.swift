import XCTest
@testable import nft_player_vision

nonisolated final class CollectionsGridVisibleRowTests: XCTestCase {
    private func row(width: CGFloat, offset: CGFloat) throws -> CollectionsGridVisibleRow {
        try XCTUnwrap(CollectionsGridVisibleRow(
            gridWidth: width,
            contentOffsetY: offset,
            minimumItemWidth: 100,
            columnSpacing: 0,
            rowSpacing: 0,
            visibleItemCount: 240
        ))
    }

    func testResizeAfterRestorationReportsChangeEvenWhenFirstIndexStaysZero() throws {
        let fiveColumns = try row(width: 560, offset: 0)
        let threeColumns = try row(width: 360, offset: 0)

        XCTAssertEqual(fiveColumns.firstDisplayedIndex, 0)
        XCTAssertEqual(threeColumns.firstDisplayedIndex, 0)
        XCTAssertNotEqual(fiveColumns, threeColumns)
    }

    func testScrollingWithinRowDoesNotReportAnotherChange() throws {
        let top = try row(width: 360, offset: 0)
        XCTAssertEqual(top, try row(width: 360, offset: 119))
        XCTAssertEqual(try row(width: 360, offset: 120).firstDisplayedIndex, 3)
    }
}
