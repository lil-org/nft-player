import Foundation

public nonisolated struct PlayerPageOrder: Hashable, Sendable {
    public let anchorIndex: Int
    public let insertedIndex: Int?

    public init(anchorIndex: Int, insertedIndex: Int? = nil) {
        self.anchorIndex = anchorIndex
        self.insertedIndex = insertedIndex
    }

    public func isInserted(_ page: PlayerPagePosition) -> Bool {
        insertedIndex != nil && page == .initial
    }

    public func tokenIndex(for page: PlayerPagePosition, offset: Int = 0) -> Int? {
        let (target, overflow) = page.position.addingReportingOverflow(offset)
        guard !overflow else { return nil }
        if target == 0, let insertedIndex { return insertedIndex >= 0 ? insertedIndex : nil }
        let displacement = insertedIndex != nil && target > 0 ? target - 1 : target
        let (index, exceedsRange) = anchorIndex.addingReportingOverflow(displacement)
        return exceedsRange || index < 0 ? nil : index
    }

    public func position(forTokenIndex index: Int) -> PlayerPagePosition? {
        guard index >= 0 else { return nil }
        let (offset, overflow) = index.subtractingReportingOverflow(anchorIndex)
        guard !overflow else { return nil }
        guard insertedIndex != nil, offset >= 0 else { return .init(position: offset) }
        let (shifted, exceedsRange) = offset.addingReportingOverflow(1)
        return exceedsRange ? nil : .init(position: shifted)
    }

    public func bounds(for playableIndices: ClosedRange<Int>) -> ClosedRange<Int>? {
        let includesWidget = insertedIndex.map { $0 >= 0 && playableIndices.contains($0) } ?? false
        guard playableIndices.upperBound >= 0,
              let first = position(forTokenIndex: max(0, playableIndices.lowerBound)) else {
            return includesWidget ? 0...0 : nil
        }
        let last = position(forTokenIndex: playableIndices.upperBound)?.position ?? Int.max
        return includesWidget ? min(0, first.position)...max(0, last) : first.position...last
    }

    func nearestCandidate(
        startingAt page: PlayerPagePosition, direction: PlayerPagerDirection,
        within playableIndices: ClosedRange<Int>, candidates: IndexSet?
    ) -> PlayerPagePosition? {
        guard !isInserted(page) else { return page }
        guard let index = tokenIndex(for: page) else { return nil }
        let start = direction == .forward ? max(index, playableIndices.lowerBound) : min(index, playableIndices.upperBound)
        let candidate: Int?
        if let candidates {
            candidate = direction == .forward
                ? candidates.integerGreaterThanOrEqualTo(start)
                : candidates.integerLessThanOrEqualTo(start)
        } else {
            candidate = start
        }
        let ordinary = candidate.flatMap { playableIndices.contains($0) ? position(forTokenIndex: $0) : nil }
        if insertedIndex != nil {
            switch direction {
            case .forward where page.position < 0 && (ordinary?.position ?? 0) >= 0,
                 .back where page.position > 0 && (ordinary?.position ?? 0) <= 0:
                return .initial
            default: break
            }
        }
        return ordinary
    }

    public func destination(
        from page: PlayerPagePosition,
        direction: PlayerPagerDirection,
        within playableIndices: ClosedRange<Int>,
        candidates: IndexSet? = nil,
        isPlayable: (Int) -> Bool
    ) -> PlayerPagePosition? {
        guard let limits = bounds(for: playableIndices) else { return nil }
        var current = page
        while true {
            let (step, overflow) = current.position.addingReportingOverflow(direction.rawValue)
            guard !overflow, limits.contains(step),
                  let next = nearestCandidate(
                    startingAt: .init(position: step), direction: direction,
                    within: playableIndices, candidates: candidates
                  ),
                  limits.contains(next.position) else { return nil }
            if let index = tokenIndex(for: next), playableIndices.contains(index),
               candidates?.contains(index) != false, isPlayable(index) { return next }
            current = next
        }
    }

    public func navigation(
        at page: PlayerPagePosition,
        within playableIndices: ClosedRange<Int>,
        candidates: IndexSet? = nil,
        isPlayable: (Int) -> Bool
    ) -> PlayerPageNavigation? {
        guard let index = tokenIndex(for: page), playableIndices.contains(index),
              candidates?.contains(index) != false, isPlayable(index) else { return nil }
        func neighbor(_ direction: PlayerPagerDirection) -> PlayerPagePosition? {
            destination(from: page, direction: direction, within: playableIndices, candidates: candidates, isPlayable: isPlayable)
        }
        return PlayerPageNavigation(
            order: self, position: page, tokenIndex: index,
            previousPosition: neighbor(.back), nextPosition: neighbor(.forward)
        )
    }
}

public nonisolated struct PlayerPageNavigation: Hashable, Sendable {
    public let order: PlayerPageOrder
    public let position: PlayerPagePosition
    public let tokenIndex: Int
    public let previousPosition: PlayerPagePosition?
    public let nextPosition: PlayerPagePosition?

    public var isInserted: Bool { order.isInserted(position) }
    public var isCollectionComplete: Bool { !isInserted && nextPosition == nil }

    public func destination(_ direction: PlayerPagerDirection) -> PlayerPagePosition? {
        switch direction {
        case .back: previousPosition
        case .forward: nextPosition
        }
    }
}
