import Foundation

nonisolated extension PlayerViewingProgress {
    func merged(with other: Self?) -> Self {
        var winner = self
        if let other, other.updatedAt > updatedAt || (other.updatedAt == updatedAt && other.tieBreak > tieBreak) {
            winner = other
        }
        winner.hasViewedToEnd = hasBeenViewedToEnd || other?.hasBeenViewedToEnd == true
        return winner
    }

    private var tieBreak: (Double, Int, Int, String, String, String) {
        (fraction, tokenIndex, tokenCount, tokenId, collectionName, collectionId)
    }
}

nonisolated extension PlayerContinueViewingState {
    private static let maximumActiveEntries = 20
    private static let maximumRemovedEntries = 20

    var allEntries: [PlayerContinueViewingEntry] {
        expandedEntries.sorted { $0.precedes($1) }
    }

    private var expandedEntries: [PlayerContinueViewingEntry] {
        var result = entries
        for (id, date) in earlierEntries {
            result.append(.init(collectionId: id, updatedAt: date))
        }
        for (id, date) in earlierRemovals {
            result.append(.init(collectionId: id, updatedAt: date, isRemoved: true))
        }
        return result
    }

    func entry(for collectionId: String) -> PlayerContinueViewingEntry? {
        if let entry = entries.first(where: { $0.collectionId == collectionId }) { return entry }
        if let date = earlierEntries[collectionId] {
            return .init(collectionId: collectionId, updatedAt: date)
        }
        if let date = earlierRemovals[collectionId] {
            return .init(collectionId: collectionId, updatedAt: date, isRemoved: true)
        }
        return nil
    }

    func applying(_ entry: PlayerContinueViewingEntry) -> Self {
        guard !entry.collectionId.isEmpty else { return self }
        guard let index = entries.firstIndex(where: { $0.collectionId == entry.collectionId }),
              entries[index].isRemoved == entry.isRemoved else {
            return merged(with: Self(entries: [entry]))
        }
        guard entry.precedes(entries[index]) else { return self }
        var recent = entries
        recent.remove(at: index)
        let insertion = recent.firstIndex { entry.precedes($0) } ?? recent.endIndex
        recent.insert(entry, at: insertion)
        return Self(entries: recent, earlierRemovals: earlierRemovals, earlierEntries: earlierEntries)
    }

    func merged(with other: Self) -> Self {
        let combined = expandedEntries + other.expandedEntries
        if combined.isEmpty {
            return updatedAt >= other.updatedAt ? self : other
        }
        return Self(entries: combined).normalized()
    }

    func normalized() -> Self {
        var latest = [String: PlayerContinueViewingEntry]()
        for entry in expandedEntries where !entry.collectionId.isEmpty {
            if let prior = latest[entry.collectionId], !entry.precedes(prior) { continue }
            latest[entry.collectionId] = entry
        }
        guard !latest.isEmpty else { return Self(entries: [], updatedAt: updatedAt) }

        var active = 0
        var removed = 0
        var earlierRemovals = [String: Date]()
        var earlierEntries = [String: Date]()
        let capped = latest.values.sorted { $0.precedes($1) }.filter { entry in
            if entry.isRemoved {
                removed += 1
                if removed <= Self.maximumRemovedEntries { return true }
                earlierRemovals[entry.collectionId] = entry.updatedAt
                return false
            }
            active += 1
            if active <= Self.maximumActiveEntries { return true }
            earlierEntries[entry.collectionId] = entry.updatedAt
            return false
        }
        return Self(entries: capped, earlierRemovals: earlierRemovals, earlierEntries: earlierEntries)
    }
}

private nonisolated extension PlayerContinueViewingEntry {
    func precedes(_ other: Self) -> Bool {
        if updatedAt != other.updatedAt { return updatedAt > other.updatedAt }
        if isRemoved != other.isRemoved { return isRemoved }
        return collectionId < other.collectionId
    }
}
