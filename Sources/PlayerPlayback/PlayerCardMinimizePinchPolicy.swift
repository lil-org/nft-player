// ∅ 2026 lil org

import CoreGraphics
import Foundation

public nonisolated enum PlayerCardMinimizePinchPolicy: Sendable {

    public static let activationScale: CGFloat = 0.96
    public static let zoomInFailureScale: CGFloat = 1.01
    public static let fullProgressScale: CGFloat = 0.62
    public static let minimumPresentationScaleRatio: CGFloat = 0.72
    static let completionProgress: CGFloat = 0.5
    static let minimumVelocityCommitProgress: CGFloat = 0.18
    static let velocityProjectionDuration: CGFloat = 0.18
    static let fastVelocity: CGFloat = 1.1

    public static func progress(forScale scale: CGFloat) -> CGFloat {
        let progressDistance = activationScale - fullProgressScale
        guard progressDistance > 0 else { return 0 }

        return min(max((activationScale - scale) / progressDistance, 0), 1)
    }

    public static func shouldComplete(scale: CGFloat, velocity: CGFloat) -> Bool {
        let currentProgress = progress(forScale: scale)
        let projectedScale = scale + min(velocity, 0) * velocityProjectionDuration
        let projectedProgress = max(
            currentProgress,
            progress(forScale: projectedScale)
        )
        let hasEnoughProgressForVelocityCommit =
            currentProgress >= minimumVelocityCommitProgress
        return currentProgress >= completionProgress
            || (hasEnoughProgressForVelocityCommit
                && (projectedProgress >= completionProgress
                    || velocity < -fastVelocity))
    }
}

public nonisolated struct PlayerCardMagnificationSample: Sendable {

    public private(set) var scale: CGFloat
    public private(set) var velocity: CGFloat
    private var lastTimestamp: TimeInterval

    public init(magnificationDelta: CGFloat, timestamp: TimeInterval) {
        scale = 1 + magnificationDelta
        velocity = 0
        lastTimestamp = timestamp
    }

    public mutating func add(magnificationDelta: CGFloat, timestamp: TimeInterval) {
        scale += magnificationDelta
        let elapsed = timestamp - lastTimestamp
        velocity = elapsed > 0
            ? magnificationDelta / CGFloat(elapsed)
            : 0
        lastTimestamp = timestamp
    }
}
