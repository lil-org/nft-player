import CoreGraphics
import XCTest
@testable import PlayerPlayback

final class PlayerBrowserGridCoverageTests: XCTestCase {
    private let viewport = CGRect(x: 0, y: 410, width: 98, height: 380)

    private func makeGeometry() throws -> MobilePlayerBrowserVisualLayoutGeometry {
        let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
            viewportSize: viewport.size,
            displayScale: 1,
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: 30,
                uniformImageSize: CGSize(width: 1, height: 1),
                columnCount: 1
            )
        ))
        return MobilePlayerBrowserVisualLayoutGeometry(layout: layout, mirrorsHorizontally: false)
    }

    func testCorrectedItemsPrecedeVisibleItemsAndMarginsFillRemainingSlots() {
        let full = PlayerBrowserGridDetailSelection(
            corrected: [20], visible: [2, 3, 4], margin: [5], anchor: 5, limit: 3
        )
        XCTAssertEqual(full.viewport, [20, 3, 4])
        XCTAssertEqual(full.selected, full.viewport)

        let spare = PlayerBrowserGridDetailSelection(
            corrected: [20], visible: [20, 3, 3], margin: [-1, 3, 4, 6], anchor: 5, limit: 3
        )
        XCTAssertEqual(spare.viewport, [20, 3])
        XCTAssertEqual(spare.selected, [20, 3, 4])
    }

    func testRetainedMarginYieldsToNewlyVisibleItems() {
        let selection = PlayerBrowserGridDetailSelection(
            visible: [10, 11], previous: [1, 9, 10], anchor: 1, limit: 3
        )
        XCTAssertEqual(selection.viewport, [10, 11])
        XCTAssertEqual(selection.selected, [1, 10, 11])
    }

    func testPriorityResetKeepsStructuralCoverageOnBothPlanes() throws {
        for plane in [PlayerBrowserGridPlaneCoverage.Plane.source, .destination] {
            var coverage = PlayerBrowserGridPlaneCoverage(plane)
            let initial = try XCTUnwrap(coverage.extend(viewport: viewport))
            let expected = plane == .source
                ? viewport.insetBy(dx: -49, dy: -190)
                : viewport.insetBy(dx: -24.5, dy: -380)
            XCTAssertEqual(initial.coverageRect, expected)
            XCTAssertEqual(initial.visualCellRect, viewport.insetBy(dx: -24.5, dy: -95))

            let moved = viewport.offsetBy(dx: 0, dy: 90)
            XCTAssertNil(coverage.extend(viewport: moved))
            coverage.resetPriority()
            let refreshed = try XCTUnwrap(coverage.extend(viewport: moved))
            XCTAssertEqual(refreshed.coverageRect, initial.coverageRect)
            XCTAssertEqual(refreshed.visualCellRect, initial.visualCellRect.offsetBy(dx: 0, dy: 90))
            XCTAssertNil(coverage.extend(viewport: moved))
        }
    }

    func testVisualBufferSetsCellCountAndLiveViewportSetsPriority() throws {
        let geometry = try makeGeometry()
        var coverage = PlayerBrowserGridPlaneCoverage(.source)
        _ = try XCTUnwrap(coverage.extend(viewport: viewport))
        let window = coverage.window(for: viewport.offsetBy(dx: 0, dy: 90))
        let plan = window.plan(geometry: geometry, latticeMap: .identity, coveredItems: [3])
        XCTAssertEqual(plan.cellCandidates.count, 5)
        XCTAssertEqual(Set(plan.shapeCandidates.map(\.destinationItemIndex)), [2, 9])

        let limited = window.plan(
            geometry: geometry,
            latticeMap: .identity,
            coveredItems: [3],
            retainedCellCount: PlayerBrowserGridRenderBudget.maximumVisualCellCount - 1
        )
        XCTAssertEqual(limited.cellCandidates.map(\.destinationItemIndex), [6])
    }

    func testForegroundDistinguishesCurrentCellsFromBufferedAndTerminalCells() throws {
        let geometry = try makeGeometry()
        var current = PlayerBrowserGridPhantomCoverage()
        var terminal = PlayerBrowserGridPhantomCoverage()
        let foreground = try XCTUnwrap(PlayerBrowserGridForeground(
            viewport: viewport,
            terminalViewport: viewport.offsetBy(dx: 0, dy: 1_000),
            destination: geometry,
            current: &current,
            terminal: &terminal,
            refreshing: true
        ))
        XCTAssertEqual(foreground.eligibility(for: 0, cellFrame: geometry.itemFrame(at: 5)), .current)
        XCTAssertEqual(foreground.eligibility(for: 0, cellFrame: geometry.itemFrame(at: 3)), .terminal)
        XCTAssertEqual(foreground.eligibility(for: 15, cellFrame: nil), .terminal)
        XCTAssertNil(foreground.eligibility(for: 0, cellFrame: nil))
    }

    func testForegroundReusesBuffersUntilViewportShrinksSubstantially() throws {
        let geometry = try makeGeometry()
        var current = PlayerBrowserGridPhantomCoverage()
        var terminal = PlayerBrowserGridPhantomCoverage()
        func refresh(_ rect: CGRect) -> PlayerBrowserGridForeground? {
            PlayerBrowserGridForeground(
                viewport: rect,
                terminalViewport: viewport,
                destination: geometry,
                current: &current,
                terminal: &terminal,
                refreshing: true
            )
        }
        XCTAssertNotNil(refresh(viewport))
        let initialTerminal = terminal.installedRect
        XCTAssertNil(refresh(viewport.insetBy(dx: 1, dy: 1)))
        let smaller = viewport.insetBy(dx: 0, dy: 90)
        XCTAssertNotNil(refresh(smaller))
        XCTAssertEqual(current.installedRect, smaller.insetBy(dx: -24.5, dy: -50))
        XCTAssertEqual(terminal.installedRect, initialTerminal)
    }
}
