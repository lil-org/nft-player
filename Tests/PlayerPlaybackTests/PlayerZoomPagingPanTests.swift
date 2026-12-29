import CoreGraphics
import XCTest
@testable import PlayerPlayback

final class PlayerZoomPagingPanTests: XCTestCase {
    func testPanMustPointOutwardAtTheMatchingEdge() {
        XCTAssertTrue(allowsPaging(x: 10, offset: 42))
        XCTAssertFalse(allowsPaging(x: -10, offset: 42))
        XCTAssertFalse(allowsPaging(x: 10, offset: 43))
        XCTAssertTrue(allowsPaging(x: -10, offset: 238))
        XCTAssertFalse(allowsPaging(x: 10, offset: 238))
        XCTAssertFalse(allowsPaging(x: -10, offset: 237))
    }

    func testPanNeedsHorizontalIntentEvenAtAnEdge() {
        XCTAssertFalse(allowsPaging(x: 0, offset: 40))
        XCTAssertFalse(allowsPaging(x: 11, y: -10, offset: 40))
        XCTAssertTrue(allowsPaging(x: 12, y: -10, offset: 40))
        XCTAssertFalse(allowsPaging(x: -11, y: 10, offset: 240))
        XCTAssertTrue(allowsPaging(x: -12, y: 10, offset: 240))
    }

    func testCenteredContentAllowsPagingInEitherDirection() {
        XCTAssertTrue(allowsPaging(x: 10, offset: -20, range: -20 ... -20))
        XCTAssertTrue(allowsPaging(x: -10, offset: -20, range: -20 ... -20))
    }

    func testPagerStaysAtRestUntilTheEdgeThenReleasesOnce() {
        var pan = PlayerZoomPagingPan(restingOffsetX: 320)
        XCTAssertEqual(pan.update(pagerOffsetX: 326, allowsPaging: false), .hold(at: 320))
        XCTAssertEqual(pan.update(pagerOffsetX: 335, allowsPaging: true), .release(at: 320))
        XCTAssertEqual(pan.update(pagerOffsetX: 342, allowsPaging: true), .unrestricted)
        XCTAssertEqual(pan.update(pagerOffsetX: 328, allowsPaging: false), .unrestricted)
    }

    func testZoomStartingMidPanUsesTheLivePagerOffset() {
        var pan = PlayerZoomPagingPan()
        XCTAssertEqual(pan.update(pagerOffsetX: 305, allowsPaging: false), .hold(at: 305))
        XCTAssertEqual(pan.update(pagerOffsetX: 301, allowsPaging: true), .release(at: 301))
        XCTAssertEqual(pan.update(pagerOffsetX: 290, allowsPaging: false), .unrestricted)
    }

    private func allowsPaging(
        x: CGFloat, y: CGFloat = 0, offset: CGFloat, range: ClosedRange<CGFloat> = 40...240
    ) -> Bool {
        PlayerZoomPagingPan.allowsPaging(
            velocity: CGPoint(x: x, y: y),
            offsetX: offset,
            offsetRange: range,
            edgeTolerance: 2,
            horizontalIntentRatio: 1.15
        )
    }
}
