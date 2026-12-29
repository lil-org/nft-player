import CoreGraphics
import Foundation

public nonisolated enum PlayerEdgeTapSide: Equatable, Sendable {
    case left, right

    public var navigation: PlayerPagerDirection {
        self == .left ? .back : .forward
    }

    public var opposite: Self {
        self == .left ? .right : .left
    }

    public static func mobile(atX x: CGFloat, width: CGFloat) -> Self? {
        side(atX: x, minX: 0, maxX: width, edgeWidth: min(44, width / 2))
    }

    public static func vision(at location: CGPoint, in bounds: CGRect) -> Self? {
        guard bounds.width > 0, bounds.height > 0, bounds.contains(location) else { return nil }
        return side(atX: location.x, minX: bounds.minX, maxX: bounds.maxX, edgeWidth: min(64, bounds.width / 2))
    }

    private static func side(atX x: CGFloat, minX: CGFloat, maxX: CGFloat, edgeWidth: CGFloat) -> Self? {
        if x <= minX + edgeWidth { return .left }
        if x >= maxX - edgeWidth { return .right }
        return nil
    }
}

public nonisolated struct PlayerEdgeTapPress: Sendable {
    public enum Phase: Equatable, Sendable {
        case moved, ended
    }

    public enum Decision: Equatable, Sendable {
        case track, clearHighlight, cancel, recognize
    }

    private static let maximumMovement: CGFloat = 12
    private static let highlightMaximumMovement = maximumMovement / 2

    public let side: PlayerEdgeTapSide
    private let origin: CGPoint
    private var clearedHighlight = false

    public init(at origin: CGPoint, on side: PlayerEdgeTapSide) {
        self.origin = origin
        self.side = side
    }

    public mutating func update(_ phase: Phase, at location: CGPoint, on side: PlayerEdgeTapSide?) -> Decision {
        guard side == self.side else { return .cancel }
        let distance = hypot(location.x - origin.x, location.y - origin.y)
        guard distance <= Self.maximumMovement else { return .cancel }
        if phase == .ended { return .recognize }
        if !clearedHighlight, distance > Self.highlightMaximumMovement {
            clearedHighlight = true
            return .clearHighlight
        }
        return .track
    }
}
