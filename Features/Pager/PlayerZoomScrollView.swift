import PlayerPlayback
import UIKit

final class PlayerZoomScrollView: UIScrollView {
    private let resetTolerance: CGFloat
    private let edgeTolerance: CGFloat
    private let horizontalIntentRatio: CGFloat
    private var pagingPanGestureIDs = Set<ObjectIdentifier>()
    var pagingContentOffsetXRange: ClosedRange<CGFloat>?

    init(resetTolerance: CGFloat, edgeTolerance: CGFloat, horizontalIntentRatio: CGFloat) {
        self.resetTolerance = resetTolerance
        self.edgeTolerance = edgeTolerance
        self.horizontalIntentRatio = horizontalIntentRatio
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    var isZoomed: Bool {
        zoomScale > minimumZoomScale + resetTolerance
    }

    func registerPagingPanGesture(_ gesture: UIPanGestureRecognizer) {
        pagingPanGestureIDs.insert(ObjectIdentifier(gesture))
    }

    @objc func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard isZoomed else { return false }
        return gestureRecognizer === panGestureRecognizer && isPagingPanGesture(otherGestureRecognizer)
            || otherGestureRecognizer === panGestureRecognizer && isPagingPanGesture(gestureRecognizer)
    }

    private func isPagingPanGesture(_ gesture: UIGestureRecognizer) -> Bool {
        gesture is UIPanGestureRecognizer && pagingPanGestureIDs.contains(ObjectIdentifier(gesture))
    }

    fileprivate func allowsPaging(_ gesture: UIPanGestureRecognizer) -> Bool {
        PlayerZoomPagingPan.allowsPaging(
            velocity: gesture.velocity(in: self),
            offsetX: contentOffset.x,
            offsetRange: pagingContentOffsetXRange ?? horizontalOffsetRange,
            edgeTolerance: edgeTolerance,
            horizontalIntentRatio: horizontalIntentRatio
        )
    }

    private var horizontalOffsetRange: ClosedRange<CGFloat> {
        let minimum = -adjustedContentInset.left
        return minimum...max(minimum, contentSize.width - bounds.width + adjustedContentInset.right)
    }
}

@MainActor
final class PlayerZoomPagingPanHandler {
    private var pans = [ObjectIdentifier: PlayerZoomPagingPan]()

    func reset() {
        pans.removeAll()
    }

    func handle(_ gesture: UIPanGestureRecognizer, in pager: UIPageViewController, zoomView: PlayerZoomScrollView?) {
        let id = ObjectIdentifier(gesture)
        switch gesture.state {
        case .began, .changed:
            guard let zoomView, let scrollView = pagingScrollView(for: gesture, in: pager) else { return }
            let offsetX = scrollView.contentOffset.x
            if gesture.state == .began {
                pans[id] = PlayerZoomPagingPan(restingOffsetX: offsetX)
                return
            }
            let action = pans[id, default: PlayerZoomPagingPan()].update(
                pagerOffsetX: offsetX, allowsPaging: zoomView.allowsPaging(gesture)
            )
            switch action {
            case let .hold(restingOffsetX):
                scrollView.contentOffset.x = restingOffsetX
            case let .release(restingOffsetX):
                scrollView.contentOffset.x = restingOffsetX
                gesture.setTranslation(.zero, in: pager.view)
            case .unrestricted:
                break
            }
        case .ended, .cancelled, .failed:
            pans[id] = nil
        default:
            break
        }
    }

    private func pagingScrollView(for gesture: UIPanGestureRecognizer, in pager: UIPageViewController) -> UIScrollView? {
        if let scrollView = gesture.view as? UIScrollView { return scrollView }
        return pager.view.subviews.compactMap { $0 as? UIScrollView }.first { $0.panGestureRecognizer === gesture }
    }
}
