import Foundation

public nonisolated struct PlayerBrowserGridRenderFrame: Sendable {
    public struct Revision: Equatable, Sendable {
        enum SettlePhase: Sendable { case resting, settling, retiring }
        enum FadePhase: Sendable { case resting, rearmed, hidden, revealing, visible }

        let planeID: UUID
        let scale: Int
        let settleProgress: Int
        let presentationProgress: Int
        // Even a subpixel pan can move a destination across the viewport edge.
        let panDeltaY: CGFloat
        let displayScale: CGFloat
        public let sourceGeometryRevision: UInt
        let settlePhase: SettlePhase
        let fadePhase: FadePhase
    }

    public enum Rearm: Sendable {
        case keepGeometry, dropUnpreparedGeometry
    }

    public let revision: Revision
    public let settleProgress: CGFloat
    public let targetAlpha: CGFloat
    public let animated: Bool
    public let rearm: Rearm?

    private static func bucket(_ value: CGFloat, step: CGFloat) -> Int? {
        guard let result = Int(exactly: (value / step).rounded()), result != .min else { return nil }
        return result
    }

    public static func accepts(scale: CGFloat, panDeltaY: CGFloat) -> Bool {
        scale > 0 && bucket(scale, step: 0.0005) != nil && bucket(panDeltaY, step: 0.5) != nil
    }

    public init?(
        planeID: UUID, scale: CGFloat, panDeltaY: CGFloat, settleProgress: CGFloat,
        presentationProgress: CGFloat, displayScale: CGFloat, sourceGeometryRevision: UInt
    ) {
        guard scale > 0, let scaleBucket = Self.bucket(scale, step: 0.0005),
              Self.bucket(panDeltaY, step: 0.5) != nil else { return nil }
        let settle = PlayerBrowserGridCrossfade.sanitizedProgress(settleProgress)
        let presentation = PlayerBrowserGridCrossfade.sanitizedProgress(presentationProgress)
        self.settleProgress = settle
        targetAlpha = PlayerBrowserGridCrossfade.incomingContentAlpha(settleProgress: presentation)
        animated = presentation == 0
        rearm = presentation > PlayerBrowserGridCrossfade.contentFadeRearmSettleProgress
            ? nil : (settle == 0 ? .dropUnpreparedGeometry : .keepGeometry)

        // Never coalesce frames on opposite sides of a fade, rearm or settle boundary.
        let settlePhase: Revision.SettlePhase
        if settle == 0 { settlePhase = .resting }
        else if settle > PlayerBrowserGridCrossfade.contentFadeEndSettleProgress { settlePhase = .retiring }
        else { settlePhase = .settling }
        let fadePhase: Revision.FadePhase
        if animated { fadePhase = .resting }
        else if rearm != nil { fadePhase = .rearmed }
        else if targetAlpha == 0 { fadePhase = .hidden }
        else if targetAlpha < 1 { fadePhase = .revealing }
        else { fadePhase = .visible }
        revision = Revision(
            planeID: planeID, scale: scaleBucket,
            settleProgress: Int((settle * 480).rounded()),
            presentationProgress: Int((presentation * 480).rounded()),
            panDeltaY: panDeltaY, displayScale: max(displayScale, 1),
            sourceGeometryRevision: sourceGeometryRevision, settlePhase: settlePhase, fadePhase: fadePhase
        )
    }

    public func requiresUpdate(after previous: Revision?, refresh: PlayerBrowserGridScheduler.Refresh) -> Bool {
        previous != revision || !refresh.isEmpty
    }
}

public nonisolated struct PlayerBrowserGridContentFade: Sendable {
    public struct Change: Sendable {
        public let alpha: CGFloat
        public let startsReveal: Bool
        let animated: Bool
    }

    public private(set) var alpha: CGFloat = 0
    public private(set) var target: CGFloat = 0
    public private(set) var isAnimating = false
    private var generation: UInt = 0

    public init() {}

    public var needsCover: Bool { alpha > 0 || isAnimating }

    @discardableResult
    public mutating func stage(_ frame: PlayerBrowserGridRenderFrame) -> Bool {
        target = frame.targetAlpha
        return !frame.animated && (alpha != target || isAnimating)
    }

    public mutating func change(to value: CGFloat, animated: Bool) -> Change? {
        target = PlayerBrowserGridCrossfade.sanitizedProgress(value)
        guard alpha != target || (!animated && isAnimating) else { return nil }
        return Change(alpha: target, startsReveal: alpha == 0 && target > 0, animated: animated)
    }

    public mutating func commit(_ change: Change) -> UInt? {
        alpha = change.alpha
        isAnimating = change.animated
        guard change.animated else { return nil }
        generation &+= 1
        return generation
    }

    public mutating func finishAnimation(_ token: UInt) {
        if token == generation { isAnimating = false }
    }

    public mutating func reset() {
        alpha = 0
        target = 0
        isAnimating = false
    }
}
