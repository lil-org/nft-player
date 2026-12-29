import CoreGraphics
import PlayerPlayback
import XCTest

final class PlayerBrowserGridDestinationPlanTests: XCTestCase {
    private typealias Geometry = MobilePlayerBrowserVisualLayoutGeometry

    private func geometry(
        columns: Int,
        mirrored: Bool = false,
        ratios: [CGFloat] = Array(repeating: 1, count: 12)
    ) throws -> Geometry {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: CGSize(width: 390, height: 844),
            aspectProfile: .init(heightToWidthRatios: ratios, columnCount: columns)
        ))
        return Geometry(layout: layout, mirrorsHorizontally: mirrored)
    }

    private func plan(
        from source: Geometry, sourceItem: Int,
        to destination: Geometry, destinationItem: Int,
        offsetX: CGFloat = 0, selected: [Int]
    ) throws -> PlayerBrowserGridDestinationPlan {
        let transition = try XCTUnwrap(MobilePlayerBrowserGridTransition(
            fromLayout: source.layout, toLayout: destination.layout
        ))
        let from = try XCTUnwrap(source.itemFrame(at: sourceItem))
        let to = try XCTUnwrap(destination.itemFrame(at: destinationItem))
        return PlayerBrowserGridDestinationPlan(
            source: source, destination: destination,
            latticeMap: transition.latticeMap(
                fromAnchorContentPoint: CGPoint(x: from.midX, y: from.midY),
                toAnchorContentPoint: CGPoint(x: to.midX + offsetX, y: to.midY)
            ),
            selection: .init(visible: selected, anchor: sourceItem)
        )
    }

    func testNarrowerGridClipsBothEdgesWithoutWrappingIntoAdjacentRows() throws {
        let result = try plan(
            from: geometry(columns: 5), sourceItem: 6,
            to: geometry(columns: 3), destinationItem: 0,
            selected: [0, 5, 6, 7, 8, 9, 11, 12]
        )
        XCTAssertTrue(result.usesLatticeShift)
        XCTAssertEqual(result.destinationBySource, [6: 0, 7: 1, 8: 2, 11: 3])
        XCTAssertEqual(result.sourceByDestination, [0: 6, 1: 7, 2: 8, 3: 11])
    }

    func testPinnedColumnsStayLogicalInBothDirectionsAndClipThePartialFinalRow() throws {
        for mirrored in [false, true] {
            let initial = try plan(
                from: geometry(columns: 3, mirrored: mirrored), sourceItem: 0,
                to: geometry(columns: 5, mirrored: mirrored), destinationItem: 5,
                selected: [0, 2, 3, 4, 5]
            )
            XCTAssertTrue(initial.usesLatticeShift)
            XCTAssertEqual(initial.destinationBySource, [0: 5, 2: 7, 3: 10, 4: 11])
            XCTAssertEqual(initial.selectedDestinationRange, 5..<12)

            let next = try XCTUnwrap(initial.update(for: .init(visible: [1, 4], anchor: 4)))
            XCTAssertEqual(next.plan.destinationBySource, [1: 6, 4: 11])
            XCTAssertEqual(next.plan.selectedDestinationRange, 6..<12)
            XCTAssertEqual(next.invalidatedSourceItems, [0, 2, 3, 5])
        }
    }

    func testOffPitchMappingUsesVisualSeamToleranceInBothDirections() throws {
        for mirrored in [false, true] {
            let destination = try geometry(columns: 5, mirrored: mirrored)
            let result = try plan(
                from: geometry(columns: 3, mirrored: mirrored), sourceItem: 0,
                to: destination, destinationItem: 4,
                offsetX: (mirrored ? -1 : 1) * (destination.layout.itemWidth / 2 + 0.5),
                selected: [0, 1]
            )
            XCTAssertFalse(result.usesLatticeShift)
            XCTAssertEqual(result.destinationBySource, [0: 4])
            let outside = try XCTUnwrap(result.update(for: .init(visible: [1], anchor: 1))).plan
            XCTAssertTrue(outside.destinationBySource.isEmpty)
            XCTAssertTrue(outside.sourceByDestination.isEmpty)
            XCTAssertTrue(outside.selectedDestinationRange.isEmpty)
        }
    }

    func testAlignedOriginWithMismatchedPitchUsesNearestItems() throws {
        let source = try geometry(columns: 3)
        let destination = try geometry(columns: 5)
        let transition = try XCTUnwrap(MobilePlayerBrowserGridTransition(
            fromLayout: source.layout, toLayout: destination.layout
        ))
        let from = try XCTUnwrap(source.itemFrame(at: 0))
        let to = try XCTUnwrap(destination.itemFrame(at: 0))
        let cases: [(CGFloat, CGFloat, [Int: Int])] = [
            (1, transition.rowPitchRatio, [1: 2, 3: 5]),
            (transition.columnPitchRatio, 1, [1: 1, 3: 10])
        ]
        for (columns, rows, expected) in cases {
            let result = PlayerBrowserGridDestinationPlan(
                source: source, destination: destination,
                latticeMap: .init(
                    columnPitchRatio: columns, rowPitchRatio: rows,
                    fromAnchorContentPoint: CGPoint(x: from.midX, y: from.midY),
                    toAnchorContentPoint: CGPoint(x: to.midX, y: to.midY)
                ),
                selection: .init(visible: [1, 3], anchor: 0)
            )
            XCTAssertFalse(result.usesLatticeShift)
            XCTAssertEqual(result.destinationBySource, expected)
        }
    }

    func testVariableRowsResolveCollisionsByVisibilityThenSourceIndex() throws {
        let ratios: [CGFloat] = [1, 1, 1, 2, 1, 1, 1, 1, 1, 1, 1, 1]
        let source = try geometry(columns: 3, ratios: ratios)
        let destination = try geometry(columns: 1, ratios: ratios)
        for visible in [[1, 2, 6], [6, 2, 1]] {
            let initial = PlayerBrowserGridDestinationPlan(
                source: source, destination: destination, latticeMap: .identity,
                selection: .init(visible: visible, margin: [0], anchor: 2)
            )
            XCTAssertFalse(initial.usesLatticeShift)
            XCTAssertEqual(initial.destinationBySource, [1: 0, 6: 1])
            let moved = try XCTUnwrap(initial.update(for: .init(visible: [2, 6], margin: [0, 1], anchor: 2)))
            XCTAssertEqual(moved.plan.selection.selected, initial.selection.selected)
            XCTAssertEqual(moved.plan.sourceByDestination, [0: 2, 1: 6])
            XCTAssertEqual(moved.invalidatedSourceItems, [1, 2])

            let released = try XCTUnwrap(moved.plan.update(for: .init(visible: [6], margin: [0, 1], anchor: 6)))
            XCTAssertEqual(released.plan.destinationBySource, [0: 0, 6: 1])
            XCTAssertEqual(released.invalidatedSourceItems, [0, 2])
            let restored = try XCTUnwrap(released.plan.update(for: moved.plan.selection))
            XCTAssertEqual(restored.invalidatedSourceItems, [0, 2])
            XCTAssertEqual(restored.plan.destinationBySource, moved.plan.destinationBySource)
        }
    }

    func testMovingTheViewportKeepsPinnedAssignmentsAndUpdatesPriority() throws {
        let initial = try plan(
            from: geometry(columns: 3), sourceItem: 0,
            to: geometry(columns: 5), destinationItem: 0,
            selected: [0, 1, 2]
        )
        XCTAssertNil(initial.update(for: initial.selection))
        let moved = try XCTUnwrap(initial.update(for: .init(visible: [2], margin: [0, 1], anchor: 2)))
        XCTAssertTrue(moved.invalidatedSourceItems.isEmpty)
        XCTAssertTrue(moved.plan.selection.sourceItemPrecedes(2, 0))
        XCTAssertEqual(moved.plan.destinationBySource, initial.destinationBySource)
        XCTAssertEqual(moved.plan.sourceByDestination, initial.sourceByDestination)
        XCTAssertEqual(moved.plan.selectedDestinationRange, initial.selectedDestinationRange)
    }
}
