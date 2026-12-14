nonisolated struct PlayerViewingProgressRefresh: Sendable {
    struct Update: Sendable {
        let isFirstLoad: Bool
        let shouldPrewarm: Bool
    }

    private(set) var requestID = 0
    private(set) var snapshot = PlayerViewingProgressSnapshot.empty
    private(set) var hasLoaded = false
    private var shouldPrewarm = true

    mutating func request(prewarm: Bool = false) {
        shouldPrewarm = shouldPrewarm || prewarm
        requestID &+= 1
    }

    mutating func apply(_ snapshot: PlayerViewingProgressSnapshot, id: Int) -> Update? {
        guard !Task.isCancelled, id == requestID else { return nil }

        let update = Update(isFirstLoad: !hasLoaded, shouldPrewarm: shouldPrewarm)
        self.snapshot = snapshot
        hasLoaded = true
        shouldPrewarm = false
        return update
    }
}
