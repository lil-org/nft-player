public nonisolated struct PlayerViewingProgressRefresh: Sendable {
    public init() {}

    public struct Update: Sendable {
        public let isFirstLoad: Bool
        public let shouldPrewarm: Bool
    }

    public private(set) var requestID = 0
    public private(set) var snapshot = PlayerViewingProgressSnapshot.empty
    public private(set) var hasLoaded = false
    private var shouldPrewarm = true

    public mutating func request(prewarm: Bool = false) {
        shouldPrewarm = shouldPrewarm || prewarm
        requestID &+= 1
    }

    public mutating func apply(_ snapshot: PlayerViewingProgressSnapshot, id: Int) -> Update? {
        guard !Task.isCancelled, id == requestID else { return nil }

        let update = Update(isFirstLoad: !hasLoaded, shouldPrewarm: shouldPrewarm)
        self.snapshot = snapshot
        hasLoaded = true
        shouldPrewarm = false
        return update
    }
}
