import PlayerPlayback
import UIKit
import XCTest
@testable import nft_player_ios

nonisolated final class CollectionBrowserScrollFocusTests: XCTestCase {}

@MainActor
extension CollectionBrowserScrollFocusTests {
    func testLeavingRetainedRowReleasesAnchorWhileFocalBiasDecays() throws {
        let scroll = MobilePlayerCollectionBrowserScrollCoordinator()
        let geometry = try XCTUnwrap(PlayerCollectionScrollFocalGeometry(
            minimumOffsetY: 0, maximumOffsetY: 400, viewportHeight: 200, viewportCenterX: 100,
            firstItemCenter: CGPoint(x: 50, y: 100), lastItemCenter: CGPoint(x: 150, y: 500),
            lastRowFocalEntryY: 450
        ))
        let bias = try XCTUnwrap(PlayerCollectionScrollFocalBias(
            referenceFocalY: 200, deltaY: 24, decayDistance: 100
        ))
        scroll.commitFocus(8, bias: bias)
        XCTAssertEqual(scroll.resolvedAnchor(candidate: 6, itemCount: 20, columnCount: 3), 8)
        XCTAssertEqual(scroll.resolvedAnchor(candidate: 9, itemCount: 20, columnCount: 3), 9)
        XCTAssertNil(scroll.forcedFocusedTokenIndex)
        XCTAssertEqual(scroll.resolvedAnchor(candidate: 6, itemCount: 20, columnCount: 3), 6)

        let halfway = CGPoint(x: 100, y: 250)
        XCTAssertEqual(scroll.adjustedFocalPoint(halfway, geometry: geometry), CGPoint(x: 100, y: 262))
        let end = CGPoint(x: 100, y: 300)
        XCTAssertEqual(scroll.adjustedFocalPoint(end, geometry: geometry), end)
        XCTAssertNil(scroll.retainedFocusFocalBias)
        XCTAssertEqual(scroll.adjustedFocalPoint(halfway, geometry: geometry), halfway)
    }

    func testExplicitReleaseClearsBiasWithoutChangingFocus() {
        let scroll = MobilePlayerCollectionBrowserScrollCoordinator()
        let bias = PlayerCollectionScrollFocalBias(referenceFocalY: 200, deltaY: 24, decayDistance: 100)
        scroll.commitFocus(8, bias: nil)
        scroll.retainFocus(7, bias: bias)
        XCTAssertEqual(scroll.focusedTokenIndex, 8)
        XCTAssertEqual(scroll.forcedFocusedTokenIndex, 7)
        XCTAssertEqual(scroll.retainedFocusFocalBias, bias)
        scroll.retainFocus(nil, bias: bias)
        XCTAssertEqual(scroll.focusedTokenIndex, 8)
        XCTAssertNil(scroll.forcedFocusedTokenIndex)
        XCTAssertNil(scroll.retainedFocusFocalBias)
    }

    func testRestoreUsesSavedGeometryOrRecomputesBiasForTheRetainedToken() {
        let scroll = MobilePlayerCollectionBrowserScrollCoordinator()
        let saved = PlayerCollectionScrollFocalBias(referenceFocalY: 200, deltaY: 24, decayDistance: 100)
        let updated = PlayerCollectionScrollFocalBias(referenceFocalY: 400, deltaY: 48, decayDistance: 200)
        scroll.commitFocus(8, bias: saved)
        _ = scroll.observeContentOffset(100)
        let snapshot = scroll.snapshot()
        scroll.commitFocus(3, bias: nil)
        scroll.restore(snapshot, exactGeometry: true, currentOffsetY: 300) { _ in
            XCTFail("Recomputed an existing bias for unchanged geometry")
            return nil
        }
        XCTAssertEqual(scroll.retainedFocusFocalBias, saved)
        XCTAssertEqual(scroll.lastScrollOffsetY, 100)

        scroll.restore(snapshot, exactGeometry: false, currentOffsetY: 300) { index in
            XCTAssertEqual(index, 8)
            return updated
        }
        XCTAssertEqual(scroll.retainedFocusFocalBias, updated)
        XCTAssertEqual(scroll.lastScrollOffsetY, 300)
        XCTAssertEqual(scroll.focusedTokenIndex, 8)
    }

    func testRestoreKeepsDecayingBiasOnlyWhenGeometryMatches() {
        let scroll = MobilePlayerCollectionBrowserScrollCoordinator()
        let bias = PlayerCollectionScrollFocalBias(referenceFocalY: 200, deltaY: 24, decayDistance: 100)
        scroll.commitFocus(8, bias: bias)
        _ = scroll.resolvedAnchor(candidate: 9, itemCount: 20, columnCount: 3)
        let snapshot = scroll.snapshot()
        for exact in [true, false] {
            scroll.restore(snapshot, exactGeometry: exact, currentOffsetY: 300) { _ in
                XCTFail("Computed a bias without a retained token")
                return nil
            }
            XCTAssertNil(scroll.forcedFocusedTokenIndex)
            XCTAssertEqual(scroll.retainedFocusFocalBias, exact ? bias : nil)
        }
    }
}
