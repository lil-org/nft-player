import Foundation

nonisolated struct ViewingStorage {
    typealias Records = [String: PlayerViewingProgress]
    static let commitKey = "playerViewingActivity.v1"

    struct Commit: Codable {
        let current: PlayerViewingProgress?
        let continueViewing: PlayerContinueViewingState?
        let history: Data
    }

    private struct History: Codable {
        let positions: Records
        let earlierEntries: [String: Date]
        let earlierRemovals: [String: Date]
    }

    private let defaults: UserDefaults
    private let budget: PlayerDefaultsBudget
    private var saved: Data?
    private var legacy = [String: Data]()
    private var currentID: String?
    private var encodedHistory: Data?
    private var cachedSnapshot: PlayerViewingProgressSnapshot?
    private var latestTimestamp = Date.distantPast
    private var timestampsBeforeRepair = [String: Date]()
    private(set) var progress = Records()
    private(set) var continueViewing: PlayerContinueViewingState?
    private(set) var changedDomains = Set<PlayerSyncDomain>()

    init(defaults: UserDefaults, budgetDomain: String? = nil) {
        self.defaults = defaults
        budget = PlayerDefaultsBudget(domain: budgetDomain)
    }

    mutating func refresh() throws {
        let now = PlayerSyncTimestampPolicy.currentDate
        let data = defaults.data(forKey: Self.commitKey)
        if let data, data == saved, PlayerSyncTimestampPolicy.isPlausible(latestTimestamp, relativeTo: now) {
            PlayerSyncLogicalClock.observe(latestTimestamp, for: .viewingProgress)
            return
        }

        invalidate()
        if let data {
            let commit = try PropertyListDecoder().decode(Commit.self, from: data)
            let history = try JSONDecoder().decode(History.self, from: Self.unpacked(commit.history))
            progress = history.positions
            if let current = commit.current {
                currentID = current.collectionId
                progress[current.collectionId] = current
            }
            if let list = commit.continueViewing {
                continueViewing = PlayerContinueViewingState(
                    entries: list.entries, updatedAt: list.updatedAt,
                    earlierRemovals: history.earlierRemovals, earlierEntries: history.earlierEntries
                )
            }
            encodedHistory = commit.history
        } else {
            guard defaults.object(forKey: Self.commitKey) == nil else { throw CocoaError(.fileReadCorruptFile) }
            progress = try readLegacy(Records.self, for: .viewingProgress) ?? [:]
            continueViewing = try? readLegacy(PlayerContinueViewingState.self, for: .continueViewingState)
        }
        for (id, record) in progress {
            guard id == record.collectionId else { throw CocoaError(.fileReadCorruptFile) }
            let date = PlayerSyncTimestampPolicy.normalizedLocalTimestamp(record.updatedAt, relativeTo: now)
            if date != record.updatedAt {
                setProgress(record.position.recorded(at: date), for: id)
                timestampsBeforeRepair[id] = record.updatedAt
            }
            latestTimestamp = max(latestTimestamp, date)
        }
        if let state = continueViewing {
            let normalized = state.repairingTimestamps(relativeTo: now).normalized()
            setContinueViewing(normalized)
            observe(normalized)
        }
        saved = data
        PlayerSyncLogicalClock.observe(latestTimestamp, for: .viewingProgress)
    }

    private mutating func readLegacy<Value: Decodable>(_ type: Value.Type, for domain: PlayerSyncDomain) throws -> Value? {
        guard let stored = defaults.object(forKey: domain.key) else { return nil }
        guard let bytes = stored as? Data else { throw CocoaError(.fileReadCorruptFile) }
        let value = try JSONDecoder().decode(type, from: bytes)
        legacy[domain.key] = bytes
        return value
    }

    func currentVisit(matching saved: PlayerViewingProgress) -> PlayerViewingProgress? {
        let id = saved.collectionId
        guard let current = progress[id], current.position == saved.position,
              current.updatedAt == saved.updatedAt || timestampsBeforeRepair[id] == saved.updatedAt else { return nil }
        return current
    }

    mutating func setProgress(_ record: PlayerViewingProgress, for id: String) {
        guard record != progress[id] else { return }
        timestampsBeforeRepair[id] = nil
        cachedSnapshot = nil
        if currentID != id { encodedHistory = nil }
        currentID = id
        progress[id] = record
        latestTimestamp = max(latestTimestamp, record.updatedAt)
        changedDomains.insert(.viewingProgress)
    }

    mutating func setContinueViewing(_ state: PlayerContinueViewingState) {
        guard state != continueViewing else { return }
        cachedSnapshot = nil
        if state.earlierEntries != continueViewing?.earlierEntries || state.earlierRemovals != continueViewing?.earlierRemovals {
            encodedHistory = nil
        }
        continueViewing = state
        observe(state)
        changedDomains.insert(.continueViewingState)
    }

    mutating func snapshot() -> PlayerViewingProgressSnapshot {
        if let cachedSnapshot { return cachedSnapshot }
        let recent = continueViewing?.entries.compactMap { entry -> PlayerViewingProgress? in
            guard !entry.isRemoved, let position = progress[entry.collectionId],
                  !position.hasBeenViewedToEnd else { return nil }
            return position
        } ?? []
        let snapshot = PlayerViewingProgressSnapshot(
            progressByCollectionId: progress,
            percentagesByCollectionId: progress.mapValues(\.percent),
            viewedToEndCollectionIds: Set(progress.compactMap { $1.hasBeenViewedToEnd ? $0 : nil }),
            recentContinueViewingProgresses: recent
        )
        cachedSnapshot = snapshot
        return snapshot
    }

    private mutating func observe(_ state: PlayerContinueViewingState) {
        latestTimestamp = max(latestTimestamp, state.updatedAt)
        for entry in state.entries { latestTimestamp = max(latestTimestamp, entry.updatedAt) }
    }

    private func historyData() throws -> Data {
        if let encodedHistory { return encodedHistory }
        let history = History(
            positions: progress.filter { $0.key != currentID },
            earlierEntries: continueViewing?.earlierEntries ?? [:],
            earlierRemovals: continueViewing?.earlierRemovals ?? [:]
        )
        return try Self.packed(JSONEncoder().encode(history))
    }

    mutating func commit() throws {
        guard !changedDomains.isEmpty || !legacy.isEmpty else { return }
        let commit = try Commit(
            current: currentID.flatMap { progress[$0] },
            continueViewing: continueViewing.map { PlayerContinueViewingState(entries: $0.entries, updatedAt: $0.updatedAt) },
            history: historyData()
        )
        let data = try PropertyListEncoder().encode(commit)
        try budget.write(data, forKey: Self.commitKey, in: defaults)
        saved = data
        encodedHistory = commit.history
        for (key, bytes) in legacy where defaults.data(forKey: key) == bytes {
            defaults.removeObject(forKey: key)
        }
        legacy.removeAll()
        changedDomains.removeAll()
        PlayerSyncLogicalClock.observe(latestTimestamp, for: .viewingProgress)
    }

    private static let compressionHeader = Data("lzfse-v1".utf8)

    private static func packed(_ data: Data) throws -> Data {
        guard data.count >= 8 * 1024 else { return data }
        let compressed = try (data as NSData).compressed(using: .lzfse) as Data
        guard compressed.count + compressionHeader.count < data.count else { return data }
        return compressionHeader + compressed
    }

    private static func unpacked(_ data: Data) throws -> Data {
        guard data.starts(with: compressionHeader) else { return data }
        let compressed = data.dropFirst(compressionHeader.count) as NSData
        return try compressed.decompressed(using: .lzfse) as Data
    }

    func quarantine<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: Self.unpacked(data))
    }

    func saveQuarantine<Value: Encodable>(_ value: Value, forKey key: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try Self.packed(encoder.encode(value))
        guard defaults.data(forKey: key) != data else { return }
        try budget.write(data, forKey: key, in: defaults)
    }

    func removeQuarantine(forKey key: String) throws {
        guard defaults.object(forKey: key) != nil else { return }
        defaults.removeObject(forKey: key)
        guard defaults.object(forKey: key) == nil else { throw CocoaError(.fileWriteUnknown) }
    }

    mutating func invalidate() {
        self = Self(defaults: defaults, budgetDomain: budget.domain)
    }

#if SWIFT_PACKAGE
    mutating func resetForTesting() {
        defaults.removeObject(forKey: Self.commitKey)
        invalidate()
    }
#endif
}

private nonisolated extension PlayerContinueViewingState {
    func repairingTimestamps(relativeTo now: Date) -> Self {
        Self(
            entries: allEntries.map {
                PlayerContinueViewingEntry(
                    collectionId: $0.collectionId,
                    updatedAt: PlayerSyncTimestampPolicy.normalizedLocalTimestamp($0.updatedAt, relativeTo: now),
                    isRemoved: $0.isRemoved
                )
            },
            updatedAt: PlayerSyncTimestampPolicy.normalizedLocalTimestamp(updatedAt, relativeTo: now)
        )
    }
}
