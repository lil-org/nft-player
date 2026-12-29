import CoreGraphics
import PlayerPlayback
import XCTest

final class PlayerEdgeTapTests: XCTestCase {
    func testOppositeEdgesNavigateInOppositeDirections() {
        XCTAssertEqual(PlayerEdgeTapSide.left.navigation, .back)
        XCTAssertEqual(PlayerEdgeTapSide.right.navigation, .forward)
        XCTAssertEqual(PlayerEdgeTapSide.left.opposite, .right)
        XCTAssertEqual(PlayerEdgeTapSide.right.opposite, .left)
    }

    func testMobileUsesHorizontalPositionOnlyAndAllowsTouchesBeyondTheEdges() {
        XCTAssertEqual(PlayerEdgeTapSide.mobile(atX: -1, width: 320), .left)
        XCTAssertEqual(PlayerEdgeTapSide.mobile(atX: 44, width: 320), .left)
        XCTAssertNil(PlayerEdgeTapSide.mobile(atX: 45, width: 320))
        XCTAssertNil(PlayerEdgeTapSide.mobile(atX: 275, width: 320))
        XCTAssertEqual(PlayerEdgeTapSide.mobile(atX: 276, width: 320), .right)
        XCTAssertEqual(PlayerEdgeTapSide.mobile(atX: 321, width: 320), .right)
    }

    func testVisionRequiresAHitInsideTheOffsetBounds() {
        let bounds = CGRect(x: 20, y: 30, width: 320, height: 80)
        func side(_ x: CGFloat, _ y: CGFloat) -> PlayerEdgeTapSide? {
            PlayerEdgeTapSide.vision(at: CGPoint(x: x, y: y), in: bounds)
        }
        XCTAssertNil(side(19, 50))
        XCTAssertNil(side(21, 29))
        XCTAssertEqual(side(84, 50), .left)
        XCTAssertNil(side(85, 50))
        XCTAssertNil(side(275, 50))
        XCTAssertEqual(side(276, 50), .right)
        XCTAssertNil(side(300, 111))
        XCTAssertNil(side(341, 50))
        XCTAssertNil(PlayerEdgeTapSide.vision(at: .zero, in: .zero))
    }

    func testNarrowViewsGiveTheMidpointToTheLeftEdge() {
        let bounds = CGRect(x: 10, y: 0, width: 60, height: 50)
        XCTAssertEqual(PlayerEdgeTapSide.mobile(atX: 30, width: 60), .left)
        XCTAssertEqual(PlayerEdgeTapSide.mobile(atX: 31, width: 60), .right)
        XCTAssertEqual(PlayerEdgeTapSide.vision(at: CGPoint(x: 40, y: 10), in: bounds), .left)
        XCTAssertEqual(PlayerEdgeTapSide.vision(at: CGPoint(x: 41, y: 10), in: bounds), .right)
    }

    func testMovementCancelsHighlightOnlyOnceAndStillAllowsATapAtTheLimit() {
        var press = PlayerEdgeTapPress(at: CGPoint(x: 10, y: 20), on: .left)
        XCTAssertEqual(press.update(.moved, at: CGPoint(x: 10, y: 26), on: .left), .track)
        XCTAssertEqual(press.update(.moved, at: CGPoint(x: 15, y: 25), on: .left), .clearHighlight)
        XCTAssertEqual(press.update(.moved, at: CGPoint(x: 10, y: 20), on: .left), .track)
        XCTAssertEqual(press.update(.moved, at: CGPoint(x: 10, y: 28), on: .left), .track)
        XCTAssertEqual(press.update(.ended, at: CGPoint(x: 22, y: 20), on: .left), .recognize)
    }

    func testMoveAndLiftBothRejectLeavingTheSideOrMovingTooFar() {
        for phase in [PlayerEdgeTapPress.Phase.moved, .ended] {
            var outside = PlayerEdgeTapPress(at: .zero, on: .right)
            var crossed = PlayerEdgeTapPress(at: .zero, on: .right)
            var diagonal = PlayerEdgeTapPress(at: .zero, on: .right)
            XCTAssertEqual(outside.update(phase, at: .zero, on: nil), .cancel)
            XCTAssertEqual(crossed.update(phase, at: .zero, on: .left), .cancel)
            XCTAssertEqual(diagonal.update(phase, at: CGPoint(x: 9, y: 9), on: .right), .cancel)
        }
    }
}
