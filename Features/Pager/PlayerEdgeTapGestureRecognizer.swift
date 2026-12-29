import PlayerPlayback
import UIKit

final class PlayerEdgeTapGestureRecognizer: UIGestureRecognizer {
    enum Mode {
        case continuous, discrete
    }

    var sideProvider: ((CGPoint) -> PlayerEdgeTapSide?)?
    var canBeginEdgeTap: ((PlayerEdgeTapSide) -> Bool)?
    var onEdgePressBegan: ((PlayerEdgeTapSide) -> Void)?
    var onHighlightCancelled: ((PlayerEdgeTapSide) -> Void)?
    var onEdgePressCancelled: ((PlayerEdgeTapSide) -> Void)?
    var onEdgeTapRecognized: ((PlayerEdgeTapSide) -> Void)?

    private let mode: Mode
    private var trackedTouch: UITouch?
    private var press: PlayerEdgeTapPress?

    init(mode: Mode) {
        self.mode = mode
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard trackedTouch == nil, event.allTouches?.count == 1, let touch = touches.first, let view else {
            cancelOrFailActivePress()
            return
        }
        let location = touch.location(in: view)
        guard let side = sideProvider?(location), canBeginEdgeTap?(side) == true else {
            state = .failed
            return
        }
        trackedTouch = touch
        press = PlayerEdgeTapPress(at: location, on: side)
        onEdgePressBegan?(side)
        if mode == .continuous { state = .began }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        update(.moved, touches: touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        update(.ended, touches: touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        cancelOrFailActivePress()
    }

    override func reset() {
        let side = press?.side
        clearActivePress()
        if mode == .discrete, let side { onEdgePressCancelled?(side) }
    }

    private func update(_ phase: PlayerEdgeTapPress.Phase, touches: Set<UITouch>) {
        guard let trackedTouch, touches.contains(trackedTouch), let view, let side = press?.side else {
            if phase == .ended { cancelOrFailActivePress() }
            return
        }
        let location = trackedTouch.location(in: view)
        let currentSide = sideProvider?(location)
        guard let decision = press?.update(phase, at: location, on: currentSide) else { return }
        switch decision {
        case .track, .clearHighlight:
            if decision == .clearHighlight { onHighlightCancelled?(side) }
            if mode == .continuous { state = .changed }
        case .cancel:
            cancelOrFailActivePress()
        case .recognize:
            clearActivePress()
            onEdgeTapRecognized?(side)
            state = mode == .continuous ? .ended : .recognized
        }
    }

    private func cancelOrFailActivePress() {
        let side = press?.side
        clearActivePress()
        if let side { onEdgePressCancelled?(side) }
        state = mode == .continuous && side != nil ? .cancelled : .failed
    }

    private func clearActivePress() {
        trackedTouch = nil
        press = nil
    }
}
