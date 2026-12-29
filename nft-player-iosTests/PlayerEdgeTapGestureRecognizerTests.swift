import PlayerPlayback
import UIKit
import XCTest
@testable import nft_player_ios

@MainActor
private final class EdgeTouch: UITouch {
    var point = CGPoint.zero

    override func location(in view: UIView?) -> CGPoint { point }
}

@MainActor
private final class EdgeTouchEvent: UIEvent {
    let finger = EdgeTouch()
    var secondFinger: UITouch?

    override var allTouches: Set<UITouch>? {
        if let secondFinger { return [finger, secondFinger] }
        return [finger]
    }
}

extension PlayerEdgeTapGestureRecognizer {
    func simulateTap(at location: CGPoint) {
        let event = EdgeTouchEvent()
        event.finger.point = location
        touchesBegan([event.finger], with: event)
        touchesEnded([event.finger], with: event)
    }
}

nonisolated final class PlayerEdgeTapGestureRecognizerTests: XCTestCase {}

@MainActor
extension PlayerEdgeTapGestureRecognizerTests {
    private enum Action: Equatable {
        case began(PlayerEdgeTapSide)
        case clearHighlight(PlayerEdgeTapSide)
        case cancelled(PlayerEdgeTapSide)
        case recognized(PlayerEdgeTapSide)
    }

    private func exercise(
        _ mode: PlayerEdgeTapGestureRecognizer.Mode,
        _ perform: (PlayerEdgeTapGestureRecognizer, EdgeTouchEvent) -> Void
    ) -> [Action] {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let tap = PlayerEdgeTapGestureRecognizer(mode: mode)
        view.addGestureRecognizer(tap)
        defer { view.removeGestureRecognizer(tap) }
        let bounds = view.bounds
        tap.sideProvider = { point in
            switch mode {
            case .continuous: .mobile(atX: point.x, width: bounds.width)
            case .discrete: .vision(at: point, in: bounds)
            }
        }
        tap.canBeginEdgeTap = { _ in true }
        var actions = [Action]()
        tap.onEdgePressBegan = { actions.append(.began($0)) }
        tap.onHighlightCancelled = { actions.append(.clearHighlight($0)) }
        tap.onEdgePressCancelled = { actions.append(.cancelled($0)) }
        tap.onEdgeTapRecognized = { actions.append(.recognized($0)) }
        let event = EdgeTouchEvent()
        event.finger.point = CGPoint(x: 10, y: 50)
        perform(tap, event)
        return actions
    }

    func testMovementClearsHighlightOnceAndLiftRecognizesTheTrackedTouch() {
        for mode in [PlayerEdgeTapGestureRecognizer.Mode.continuous, .discrete] {
            let actions = exercise(mode) { tap, event in
                tap.touchesBegan([event.finger], with: event)
                XCTAssertEqual(tap.state, mode == .continuous ? .began : .possible)
                for y: CGFloat in [57, 60] {
                    event.finger.point.y = y
                    tap.touchesMoved([event.finger], with: event)
                    XCTAssertEqual(tap.state, mode == .continuous ? .changed : .possible)
                }
                tap.touchesEnded([event.finger], with: event)
                tap.reset()
            }
            XCTAssertEqual(actions, [.began(.left), .clearHighlight(.left), .recognized(.left)])
        }
    }

    func testSecondFingerCancelsContinuousPress() {
        let actions = exercise(.continuous) { tap, event in
            tap.touchesBegan([event.finger], with: event)
            let other = EdgeTouch()
            event.secondFinger = other
            tap.touchesBegan([other], with: event)
        }
        XCTAssertEqual(actions, [.began(.left), .cancelled(.left)])
    }

    func testCancellationAndResetEndADiscretePressOnlyOnce() {
        for cancelled in [true, false] {
            let actions = exercise(.discrete) { tap, event in
                tap.touchesBegan([event.finger], with: event)
                if cancelled { tap.touchesCancelled([event.finger], with: event) }
                tap.reset()
            }
            XCTAssertEqual(actions, [.began(.left), .cancelled(.left)])
        }
    }
}
