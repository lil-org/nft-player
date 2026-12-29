import CoreGraphics

public nonisolated struct PlayerZoomPagingPan: Sendable {
    public enum Action: Equatable, Sendable {
        case hold(at: CGFloat)
        case release(at: CGFloat)
        case unrestricted
    }

    private let restingOffsetX: CGFloat?
    private var released = false

    public init(restingOffsetX: CGFloat? = nil) {
        self.restingOffsetX = restingOffsetX
    }

    public static func allowsPaging(
        velocity: CGPoint,
        offsetX: CGFloat,
        offsetRange: ClosedRange<CGFloat>,
        edgeTolerance: CGFloat,
        horizontalIntentRatio: CGFloat
    ) -> Bool {
        guard abs(velocity.x) > abs(velocity.y) * horizontalIntentRatio else { return false }
        return velocity.x > 0
            ? offsetX <= offsetRange.lowerBound + edgeTolerance
            : offsetX >= offsetRange.upperBound - edgeTolerance
    }

    public mutating func update(pagerOffsetX: CGFloat, allowsPaging: Bool) -> Action {
        guard !released else { return .unrestricted }
        let offsetX = restingOffsetX ?? pagerOffsetX
        guard allowsPaging else { return .hold(at: offsetX) }
        released = true
        return .release(at: offsetX)
    }
}
