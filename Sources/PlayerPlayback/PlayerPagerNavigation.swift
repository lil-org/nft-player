public nonisolated struct PlayerPagePosition: Hashable, Sendable {
    public let position: Int

    public static let initial = PlayerPagePosition(position: 0)

    public init(position: Int) {
        self.position = position
    }

    public func advanced(by offset: Int) -> Self {
        Self(position: position + offset)
    }
}

public nonisolated enum PlayerPagerDirection: Int, Sendable {
    case back = -1
    case forward = 1

    public func destination(
        from source: PlayerPagePosition,
        within bounds: ClosedRange<Int>,
        canRender: (PlayerPagePosition) -> Bool
    ) -> PlayerPagePosition? {
        var current = source.position
        while true {
            let (position, overflow) = current.addingReportingOverflow(rawValue)
            guard !overflow, bounds.contains(position) else { return nil }
            let target = PlayerPagePosition(position: position)
            if canRender(target) { return target }
            current = position
        }
    }
}

public nonisolated struct PlayerPagerNavigation: Sendable {
    public enum RepeatedInput: Sendable {
        case ignore
        case queueLatest
    }

    public enum Decision: Equatable, Sendable {
        case start(PlayerPagePosition)
        case queued
        case rejected
    }

    public struct Request: Equatable, Sendable {
        public let direction: PlayerPagerDirection
        public let animated: Bool
    }

    private let repeatedInput: RepeatedInput
    private var queued: Request?
    public private(set) var isTransitioning = false

    public init(repeatedInput: RepeatedInput) {
        self.repeatedInput = repeatedInput
    }

    public mutating func request(
        _ direction: PlayerPagerDirection,
        from source: PlayerPagePosition,
        within bounds: ClosedRange<Int>,
        animated: Bool,
        canRender: (PlayerPagePosition) -> Bool
    ) -> Decision {
        if isTransitioning && repeatedInput == .ignore { return .rejected }
        guard let target = direction.destination(from: source, within: bounds, canRender: canRender) else {
            queued = nil
            return .rejected
        }
        if isTransitioning {
            queued = Request(direction: direction, animated: animated)
            return .queued
        }
        beginTransition()
        return .start(target)
    }

    public mutating func beginTransition() {
        isTransitioning = true
    }

    @discardableResult
    public mutating func finishTransition() -> Request? {
        isTransitioning = false
        defer { queued = nil }
        return queued
    }
}
