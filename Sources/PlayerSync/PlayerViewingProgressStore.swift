// ∅ 2026 lil org

import Foundation
import os

public nonisolated extension Notification.Name {
    static let playerViewingProgressDidChange = Notification.Name("PlayerViewingProgressDidChange")
}

nonisolated struct PlayerContinueViewingEntry: Codable, Hashable, Sendable {
    let collectionId: String
    let updatedAt: Date
    let isRemoved: Bool

    init(collectionId: String, updatedAt: Date, isRemoved: Bool = false) {
        self.collectionId = collectionId
        self.updatedAt = updatedAt
        self.isRemoved = isRemoved
    }

    enum CodingKeys: String, CodingKey {
        case collectionId
        case updatedAt
        case isRemoved
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        collectionId = try container.decode(String.self, forKey: .collectionId)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        isRemoved = try container.decodeIfPresent(Bool.self, forKey: .isRemoved) ?? false
    }
}

public nonisolated struct PlayerContinueViewingUpdate: Hashable, Sendable {
    public let collectionId: String
    public let updatedAt: Date
    let isRemoved: Bool
    let previousTimestamp: Date

    @_spi(Testing) public init(
        collectionId: String, updatedAt: Date, isRemoved: Bool, previousTimestamp: Date = .distantPast
    ) {
        self.collectionId = collectionId
        self.updatedAt = updatedAt
        self.isRemoved = isRemoved
        self.previousTimestamp = previousTimestamp
    }
}

public nonisolated struct PlayerViewingOpening: Sendable {
    public let progress: PlayerViewingProgress?
    public let update: PlayerContinueViewingUpdate

    public init(collectionId: String, progress: PlayerViewingProgress?) {
        self.progress = progress
        update = PlayerContinueViewingUpdate(
            collectionId: collectionId,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress, after: progress?.updatedAt),
            isRemoved: false
        )
    }

    @_spi(Testing) public init(progress: PlayerViewingProgress?, update: PlayerContinueViewingUpdate) {
        self.progress = progress
        self.update = update
    }
}

public typealias PlayerWidgetOpening = PlayerViewingOpening

nonisolated struct PlayerContinueViewingState: Codable, Hashable, Sendable {
    let entries: [PlayerContinueViewingEntry]
    let updatedAt: Date
    let earlierRemovals: [String: Date]
    let earlierEntries: [String: Date]

    init(
        entries: [PlayerContinueViewingEntry], updatedAt: Date? = nil,
        earlierRemovals: [String: Date] = [:], earlierEntries: [String: Date] = [:]
    ) {
        self.entries = entries
        self.updatedAt = updatedAt ?? Self.fallbackUpdatedAt(for: entries)
        self.earlierRemovals = earlierRemovals
        self.earlierEntries = earlierEntries
    }

    enum CodingKeys: String, CodingKey {
        case entries
        case updatedAt
        case earlierRemovals
        case earlierEntries
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decode([PlayerContinueViewingEntry].self, forKey: .entries)
        let decodedUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        updatedAt = decodedUpdatedAt ?? Self.fallbackUpdatedAt(for: entries)
        earlierRemovals = try container.decodeIfPresent([String: Date].self, forKey: .earlierRemovals) ?? [:]
        earlierEntries = try container.decodeIfPresent([String: Date].self, forKey: .earlierEntries) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
        try container.encode(updatedAt, forKey: .updatedAt)
        if !earlierRemovals.isEmpty {
            try container.encode(earlierRemovals, forKey: .earlierRemovals)
        }
        if !earlierEntries.isEmpty {
            try container.encode(earlierEntries, forKey: .earlierEntries)
        }
    }

    private static func fallbackUpdatedAt(for entries: [PlayerContinueViewingEntry]) -> Date {
        entries.first { !$0.isRemoved }?.updatedAt
            ?? entries.first?.updatedAt
            ?? .distantPast
    }
}

public nonisolated struct PlayerViewingPosition: Hashable, Sendable {
    public let collectionId: String
    public let collectionName: String
    public let tokenId: String
    public let tokenIndex: Int
    public let tokenCount: Int
    public let hasViewedToEnd: Bool

    public init(
        collectionId: String, collectionName: String, tokenId: String,
        tokenIndex: Int, tokenCount: Int, hasViewedToEnd: Bool = false
    ) {
        self.collectionId = collectionId
        self.collectionName = collectionName
        self.tokenId = tokenId
        self.tokenIndex = tokenIndex
        self.tokenCount = tokenCount
        self.hasViewedToEnd = hasViewedToEnd
    }

    public var isComplete: Bool {
        tokenCount > 0 && tokenIndex >= tokenCount - 1
    }

    public var hasBeenViewedToEnd: Bool {
        hasViewedToEnd || isComplete
    }

    @_spi(Testing) public func recorded(at updatedAt: Date) -> PlayerViewingProgress {
        PlayerViewingProgress(
            collectionId: collectionId,
            collectionName: collectionName,
            tokenId: tokenId,
            tokenIndex: tokenIndex,
            tokenCount: tokenCount,
            updatedAt: updatedAt,
            hasViewedToEnd: hasViewedToEnd
        )
    }
}

public nonisolated struct PlayerViewingProgress: Codable, Hashable, Sendable {
    public let collectionId: String
    public let collectionName: String
    public let tokenId: String
    public let tokenIndex: Int
    public let tokenCount: Int
    public let updatedAt: Date
    public internal(set) var hasViewedToEnd: Bool

    public init(
        collectionId: String,
        collectionName: String,
        tokenId: String,
        tokenIndex: Int,
        tokenCount: Int,
        updatedAt: Date,
        hasViewedToEnd: Bool = false
    ) {
        self.collectionId = collectionId
        self.collectionName = collectionName
        self.tokenId = tokenId
        self.tokenIndex = tokenIndex
        self.tokenCount = tokenCount
        self.updatedAt = updatedAt
        self.hasViewedToEnd = hasViewedToEnd
    }

    enum CodingKeys: String, CodingKey {
        case collectionId
        case collectionName
        case tokenId
        case tokenIndex
        case tokenCount
        case updatedAt
        case hasViewedToEnd
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        collectionId = try container.decode(String.self, forKey: .collectionId)
        collectionName = try container.decode(String.self, forKey: .collectionName)
        tokenId = try container.decode(String.self, forKey: .tokenId)
        tokenIndex = try container.decode(Int.self, forKey: .tokenIndex)
        tokenCount = try container.decode(Int.self, forKey: .tokenCount)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        hasViewedToEnd = try container.decodeIfPresent(Bool.self, forKey: .hasViewedToEnd) ?? false
    }

    public var position: PlayerViewingPosition {
        PlayerViewingPosition(
            collectionId: collectionId,
            collectionName: collectionName,
            tokenId: tokenId,
            tokenIndex: tokenIndex,
            tokenCount: tokenCount,
            hasViewedToEnd: hasViewedToEnd
        )
    }

    public var fraction: Double {
        guard tokenCount > 0 else { return 0 }
        return min(max(Double(tokenIndex + 1) / Double(tokenCount), 0), 1)
    }

    public var percent: Int {
        guard fraction > 0 else { return 0 }
        guard !isComplete else { return 100 }
        return min(max(Int((fraction * 100).rounded(.up)), 1), 99)
    }

    public var isComplete: Bool {
        position.isComplete
    }

    public var hasBeenViewedToEnd: Bool {
        position.hasBeenViewedToEnd
    }

}

public nonisolated struct PlayerViewingProgressSnapshot: Hashable, Sendable {
    private let progressByCollectionId: [String: PlayerViewingProgress]
    public let percentagesByCollectionId: [String: Int]
    public let viewedToEndCollectionIds: Set<String>
    public let recentContinueViewingProgresses: [PlayerViewingProgress]

    public static let empty = PlayerViewingProgressSnapshot(
        progressByCollectionId: [:],
        percentagesByCollectionId: [:],
        viewedToEndCollectionIds: [],
        recentContinueViewingProgresses: []
    )

    public init(
        progressByCollectionId: [String: PlayerViewingProgress],
        percentagesByCollectionId: [String: Int],
        viewedToEndCollectionIds: Set<String>,
        recentContinueViewingProgresses: [PlayerViewingProgress]
    ) {
        self.progressByCollectionId = progressByCollectionId
        self.percentagesByCollectionId = percentagesByCollectionId
        self.viewedToEndCollectionIds = viewedToEndCollectionIds
        self.recentContinueViewingProgresses = recentContinueViewingProgresses
    }

    public func progress(collectionId: String) -> PlayerViewingProgress? {
        progressByCollectionId[collectionId]
    }

    public func firstVisibleContinueViewingProgress(
        isVisibleCollection: (String) -> Bool
    ) -> PlayerViewingProgress? {
        recentContinueViewingProgresses.first { progress in
            isVisibleCollection(progress.collectionId)
        }
    }
}

public actor PlayerViewingProgressStore {
    private typealias ProgressByCollectionId = ViewingStorage.Records

    public static let shared = PlayerViewingProgressStore()
    nonisolated let localChanges = PlayerStoreChanges()

    private static let progressSyncDomain = PlayerSyncDomain.viewingProgress
    private static let continueViewingSyncDomain = PlayerSyncDomain.continueViewingState
    private static let progressLock = NSLock()
    private static let quarantinedProgressKey = "\(progressSyncDomain.key).quarantinedRemote"
    private static let quarantinedContinueViewingEntriesKey =
        "\(continueViewingSyncDomain.key).quarantinedRemoteEntries"
    private static let quarantinedContinueViewingClearKey =
        "\(continueViewingSyncDomain.key).quarantinedRemoteClear"
    private let userDefaults: UserDefaults
    private var storage: ViewingStorage
    private var lastLocalOpening: PlayerContinueViewingEntry?
    private static let logger = Logger(subsystem: "org.lil.nft-player", category: "ViewingStorage")
    private var quarantinedRemoteProgress = ProgressByCollectionId()
    private var quarantinedRemoteContinueViewingEntries = [PlayerContinueViewingEntry]()
    private var quarantinedRemoteContinueViewingClear: PlayerContinueViewingState?

    @_spi(Testing) public init(userDefaults: sending UserDefaults = .standard, budgetDomain: String? = nil) {
        let storage = ViewingStorage(defaults: userDefaults, budgetDomain: budgetDomain)
        self.userDefaults = userDefaults
        self.storage = storage
        quarantinedRemoteProgress = storage.quarantine(ProgressByCollectionId.self, forKey: Self.quarantinedProgressKey) ?? [:]
        quarantinedRemoteContinueViewingEntries = storage.quarantine(
            [PlayerContinueViewingEntry].self, forKey: Self.quarantinedContinueViewingEntriesKey
        ) ?? []
        quarantinedRemoteContinueViewingClear = storage.quarantine(
            PlayerContinueViewingState.self, forKey: Self.quarantinedContinueViewingClearKey
        )
    }

    @discardableResult
    @_spi(Testing) public func save(_ incomingProgress: PlayerViewingProgress) async -> Bool {
        await commitLocalChanges(or: false) { recordProgress(incomingProgress).changed }
    }

    @discardableResult
    private func recordProgress(_ incomingProgress: PlayerViewingProgress) -> (saved: PlayerViewingProgress, changed: Bool) {
        let existingProgress = storage.progress[incomingProgress.collectionId]
        let progress: PlayerViewingProgress
        if PlayerSyncTimestampPolicy.isPlausible(
            incomingProgress.updatedAt,
            relativeTo: PlayerSyncTimestampPolicy.currentDate
        ) {
            progress = incomingProgress
        } else {
            progress = incomingProgress.position.recorded(
                at: PlayerSyncLogicalClock.next(
                    for: .viewingProgress,
                    after: existingProgress?.updatedAt
                )
            )
        }
        let updatedProgress = progress.merged(with: existingProgress)
        guard updatedProgress != existingProgress else { return (updatedProgress, false) }
        storage.setProgress(updatedProgress, for: incomingProgress.collectionId)
        return (updatedProgress, true)
    }

    func syncedProgressData(ifDifferentFrom remote: Data? = nil) -> Data? {
        try? cloudProgressData(ifDifferentFrom: remote)
    }

    func cloudProgressData(ifDifferentFrom remote: Data?) throws -> Data? {
        let records = try access { storage.progress }
        let rejected = storage.quarantine(ProgressByCollectionId.self, forKey: Self.quarantinedProgressKey) ?? [:]
        let progress = records.merging(rejected) { _, quarantined in quarantined }
        guard !progress.isEmpty, progress != decodeProgress(from: remote) else { return nil }
        return try JSONEncoder().encode(progress)
    }

    func syncedContinueViewingStateData(ifDifferentFrom remote: Data? = nil) -> Data? {
        try? cloudContinueViewingStateData(ifDifferentFrom: remote)
    }

    func cloudContinueViewingStateData(ifDifferentFrom remote: Data?) throws -> Data? {
        let localState = try access { storage.continueViewing }
        let rejected = storage.quarantine(
            [PlayerContinueViewingEntry].self, forKey: Self.quarantinedContinueViewingEntriesKey
        ) ?? []
        let state: PlayerContinueViewingState
        if rejected.isEmpty {
            guard let localState else { return nil }
            state = localState
        } else {
            let blocked = Set(rejected.map(\.collectionId))
            let local = localState?.allEntries.filter { !blocked.contains($0.collectionId) } ?? []
            state = PlayerContinueViewingState(entries: rejected + local).normalized()
        }
        guard state != decodeContinueViewingState(from: remote) else { return nil }
        return try JSONEncoder().encode(state)
    }

    public func progressSnapshot() -> PlayerViewingProgressSnapshot {
        access(or: .empty) { storage.snapshot() }
    }

    public func progress(collectionId: String) -> PlayerViewingProgress? {
        try? readProgress(collectionId: collectionId)
    }

    public func readProgress(collectionId: String) throws -> PlayerViewingProgress? {
        try access(.read) { storage.progress[collectionId] }
    }

    func setContinueViewingCollectionId(_ collectionId: String) async {
        guard let update = prepareContinueViewingUpdate(collectionId: collectionId) else { return }
        await applyContinueViewingUpdate(update)
    }

    func removeContinueViewingCollectionId(_ collectionId: String?) async {
        guard let collectionId,
              !collectionId.isEmpty else {
            return
        }

        guard let update = prepareContinueViewingUpdate(
            collectionId: collectionId,
            isRemoved: true
        ) else { return }
        await applyContinueViewingUpdate(update)
    }

    public func prepareContinueViewingUpdate(
        collectionId: String,
        isRemoved: Bool = false
    ) -> PlayerContinueViewingUpdate? {
        access(or: nil) { makeContinueViewingUpdate(collectionId: collectionId, isRemoved: isRemoved) }
    }

    private func makeContinueViewingUpdate(collectionId: String, isRemoved: Bool) -> PlayerContinueViewingUpdate? {
        guard !collectionId.isEmpty else { return nil }
        let state = storage.continueViewing ?? PlayerContinueViewingState(entries: [])
        return PlayerContinueViewingUpdate(
            collectionId: collectionId,
            updatedAt: PlayerSyncLogicalClock.next(
                for: .continueViewingState,
                after: state.updatedAt
            ),
            isRemoved: isRemoved,
            previousTimestamp: state.entry(for: collectionId)?.updatedAt ?? .distantPast
        )
    }

    public func applyContinueViewingUpdate(_ update: PlayerContinueViewingUpdate) async {
        await commitLocalChanges(or: ()) { recordContinueViewing(update) }
    }

    func saveRestart(_ removal: PlayerContinueViewingUpdate, page: PlayerViewingProgress?) async -> Date? {
        await commitLocalChanges(or: nil) {
            if let page { recordProgress(page) }
            let now = PlayerSyncTimestampPolicy.currentDate
            var date = PlayerSyncTimestampPolicy.isPlausible(removal.updatedAt, relativeTo: now)
                ? removal.updatedAt
                : PlayerSyncTimestampPolicy.normalizedLocalTimestamp(removal.previousTimestamp, relativeTo: now)
            if let opening = lastLocalOpening, storage.continueViewing?.entry(for: removal.collectionId) == opening {
                date = max(date, opening.updatedAt)
            }
            recordContinueViewing(.init(collectionId: removal.collectionId, updatedAt: date, isRemoved: true))
            return date
        }
    }

    public func prepareWidgetOpening(collectionId: String) -> PlayerWidgetOpening? {
        access(or: nil) {
            let progress = storage.progress[collectionId]
            guard let update = makeContinueViewingUpdate(collectionId: collectionId, isRemoved: false) else { return nil }
            return PlayerWidgetOpening(progress: progress, update: update)
        }
    }

    public func applyWidgetOpening(_ opening: PlayerWidgetOpening, anchor: PlayerViewingPosition?) async {
        guard let anchor else { return }
        await applyOpening(opening, position: anchor)
    }

    @discardableResult
    public func applyOpening(
        _ opening: PlayerViewingOpening, position: PlayerViewingPosition
    ) async -> PlayerViewingProgress? {
        guard position.collectionId == opening.update.collectionId else { return nil }
        return await commitLocalChanges(or: nil) {
            guard storage.progress[position.collectionId] == opening.progress else { return nil }
            let timestamp = PlayerSyncLogicalClock.openingTimestamp(opening.update.updatedAt)
            let saved = recordProgress(position.recorded(at: timestamp)).saved
            recordContinueViewing(.init(
                collectionId: saved.collectionId, updatedAt: saved.updatedAt, isRemoved: saved.hasBeenViewedToEnd
            ))
            return saved
        }
    }

    public func completeOpening(_ saved: PlayerViewingProgress) async {
        guard !saved.hasBeenViewedToEnd else { return }
        await commitLocalChanges(or: ()) {
            guard var current = storage.currentVisit(matching: saved) else { return }
            current.hasViewedToEnd = true
            storage.setProgress(current, for: current.collectionId)
            recordContinueViewing(.init(collectionId: current.collectionId, updatedAt: current.updatedAt, isRemoved: true))
        }
    }

    func markViewed(_ progress: PlayerViewingProgress, expectedCollectionId: String?) async {
        await commitLocalChanges(or: ()) {
            let saved = recordProgress(progress).saved
            recordContinueViewing(PlayerContinueViewingUpdate(
                collectionId: expectedCollectionId ?? progress.collectionId,
                updatedAt: progress.updatedAt,
                isRemoved: expectedCollectionId != progress.collectionId || saved.hasBeenViewedToEnd
            ))
        }
    }

    enum RemoteRecord: Sendable {
        case progress(Data?)
        case continueViewing(Data?)
    }

    func mergeViewingBatch(_ records: [RemoteRecord]) -> [PlayerSyncDomain: Result<PlayerSyncMergeResult, Error>] {
        var results = [PlayerSyncDomain: Result<PlayerSyncMergeResult, Error>]()
        var changed = false
        for record in records {
            guard !Task.isCancelled else { break }
            let result = Result { try merge(record, onChange: { changed = true }) }
            switch record {
            case .progress: results[.viewingProgress] = result
            case .continueViewing: results[.continueViewingState] = result
            }
        }
        if changed { Self.publishChange() }
        return results
    }

    private func merge(_ record: RemoteRecord, onChange: () -> Void) throws -> PlayerSyncMergeResult {
        try access(onChange: onChange) {
            switch record {
            case let .progress(data):
                guard let data else {
                    try replaceQuarantinedRemoteProgress(with: [:])
                    return .ignored
                }
                guard let progress = decodeProgress(from: data),
                      progress.allSatisfy({ $0.key == $0.value.collectionId }) else { return .ignored }
                return try mergeRemoteProgress(progress)
            case let .continueViewing(data):
                return try mergeRemoteContinueViewing(data)
            }
        }
    }

    @_spi(Testing) public func mergeSyncedProgressData(_ data: Data?) async -> PlayerSyncMergeResult {
        (try? mergeCloudProgressData(data)) ?? .ignored
    }

    func mergeCloudProgressData(_ data: Data?) throws -> PlayerSyncMergeResult {
        try merge(.progress(data), onChange: Self.publishChange)
    }

    private func mergeRemoteProgress(_ decodedRemoteProgress: ProgressByCollectionId) throws -> PlayerSyncMergeResult {
        let localIDs = Set(storage.progress.keys)
        let remotePayload = filteredRemoteProgress(
            decodedRemoteProgress,
            relativeTo: PlayerSyncTimestampPolicy.currentDate,
            preserving: localIDs
        )
        try replaceQuarantinedRemoteProgress(with: remotePayload.rejectedProgress)
        observeTimestamps(in: remotePayload.progress)

        var localChanged = false
        for (id, entry) in remotePayload.progress {
            let local = storage.progress[id]
            let value = local.map { $0.merged(with: entry) } ?? entry
            if value != local {
                storage.setProgress(value, for: id)
                localChanged = true
            }
        }
        if !localIDs.isDisjoint(with: remotePayload.rejectedProgress.keys) {
            return .remoteWasPartiallyUntrusted(localChanged: localChanged)
        }
        if localChanged { return .localChanged }
        return remotePayload.progress == storage.progress ? .ignored : .remoteWasStale
    }

    func mergeSyncedContinueViewingStateData(_ data: Data?) async -> PlayerSyncMergeResult {
        (try? mergeCloudContinueViewingStateData(data)) ?? .ignored
    }

    func mergeCloudContinueViewingStateData(_ data: Data?) throws -> PlayerSyncMergeResult {
        try merge(.continueViewing(data), onChange: Self.publishChange)
    }

    private func mergeRemoteContinueViewing(_ data: Data?) throws -> PlayerSyncMergeResult {
        let remotePayload: (
            state: PlayerContinueViewingState?,
            rejectedEntries: [PlayerContinueViewingEntry],
            rejectedClear: PlayerContinueViewingState?
        )
        let localState = storage.continueViewing
        let fallbackLocalState = localState == nil
            ? continueViewingStateFromProgress(storage.progress)
            : nil
        let localReferenceState = localState ?? fallbackLocalState
        let localCollectionIds = Set(
            localReferenceState?.allEntries.map(\.collectionId) ?? []
        )
        if let data {
            guard let decodedRemoteState = decodeContinueViewingState(from: data) else { return .ignored }
            remotePayload = filteredRemoteContinueViewingState(
                decodedRemoteState,
                relativeTo: PlayerSyncTimestampPolicy.currentDate,
                preserving: localCollectionIds,
                preserveAllEntries: localState?.entries.isEmpty == true,
                preserveClear: localReferenceState != nil
            )
            try replaceQuarantinedRemoteContinueViewing(
                entries: remotePayload.rejectedEntries,
                clear: remotePayload.rejectedClear
            )
            if let remoteState = remotePayload.state {
                observeTimestamps(in: remoteState)
            }
        } else {
            try replaceQuarantinedRemoteContinueViewing(entries: [], clear: nil)
            remotePayload = (nil, [], nil)
        }
        let rejectedCollectionIds = Set(
            remotePayload.rejectedEntries.map(\.collectionId)
        )

        let mergedState: PlayerContinueViewingState
        if let localState, let remoteState = remotePayload.state {
            mergedState = localState.merged(with: remoteState)
        } else if let state = localState ?? remotePayload.state ?? fallbackLocalState {
            mergedState = state
        } else {
            return .ignored
        }
        let mergedCollectionIds = Set(mergedState.allEntries.map(\.collectionId))
        let hasQuarantinedMergedEntry = !mergedCollectionIds.isDisjoint(
            with: rejectedCollectionIds
        )

        let localChanged = mergedState != localState
        if localChanged { storage.setContinueViewing(mergedState) }
        if remotePayload.rejectedClear != nil
            || (mergedState.entries.isEmpty && !remotePayload.rejectedEntries.isEmpty) {
            return .remoteWasUntrusted(localChanged: localChanged)
        }
        if hasQuarantinedMergedEntry {
            return .remoteWasPartiallyUntrusted(localChanged: localChanged)
        }
        if localChanged { return .localChanged }
        return data == nil || remotePayload.state == localState ? .ignored : .remoteWasStale
    }

#if SWIFT_PACKAGE
    func resetForTesting() {
        storage.resetForTesting()
        lastLocalOpening = nil
        quarantinedRemoteProgress = [:]
        quarantinedRemoteContinueViewingEntries = []
        quarantinedRemoteContinueViewingClear = nil
        userDefaults.removeObject(forKey: Self.progressSyncDomain.key)
        userDefaults.removeObject(forKey: Self.continueViewingSyncDomain.key)
        userDefaults.removeObject(forKey: Self.quarantinedProgressKey)
        userDefaults.removeObject(forKey: Self.quarantinedContinueViewingEntriesKey)
        userDefaults.removeObject(forKey: Self.quarantinedContinueViewingClearKey)
        Self.publishChange()
    }
#endif

    private func decodeProgress(from data: Data?) -> ProgressByCollectionId? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(
            ProgressByCollectionId.self,
            from: data
        )
    }

    private func filteredRemoteProgress(
        _ progress: ProgressByCollectionId,
        relativeTo now: Date,
        preserving localCollectionIds: Set<String>
    ) -> (progress: ProgressByCollectionId, rejectedProgress: ProgressByCollectionId) {
        var rejectedProgress = ProgressByCollectionId()
        let filteredProgress = progress.reduce(into: ProgressByCollectionId()) { result, entry in
            let remainsQuarantined = localCollectionIds.contains(entry.key)
                && quarantinedRemoteProgress[entry.key] == entry.value
            guard !remainsQuarantined, PlayerSyncTimestampPolicy.isPlausible(
                entry.value.updatedAt,
                relativeTo: now
            ) else {
                rejectedProgress[entry.key] = entry.value
                return
            }
            result[entry.key] = entry.value
        }
        return (filteredProgress, rejectedProgress)
    }

    private func replaceQuarantinedRemoteProgress(with progress: ProgressByCollectionId) throws {
        if progress.isEmpty {
            try storage.removeQuarantine(forKey: Self.quarantinedProgressKey)
            quarantinedRemoteProgress = [:]
        } else {
            quarantinedRemoteProgress = progress
            try storage.saveQuarantine(progress, forKey: Self.quarantinedProgressKey)
        }
    }

    private enum Access {
        case read, sync, edit
    }

    private static func publishChange() {
        NotificationCenter.default.post(name: .playerViewingProgressDidChange, object: nil)
    }

    private func transaction<Result>(
        _ mode: Access, onChange: () -> Void, _ operation: () throws -> Result
    ) throws -> (Result, Set<PlayerSyncDomain>) {
        do {
            typealias Domains = Set<PlayerSyncDomain>
            let (result, changes, sync) = try Self.progressLock.withLock { () -> (Result, Domains, Domains) in
                try storage.refresh()
                let repairs = storage.changedDomains
                let value = try operation()
                let changes = storage.changedDomains
                do {
                    try storage.commit()
                } catch where mode == .read || changes.isEmpty {
                    storage.invalidate()
                    Self.logger.warning("Deferred viewing history maintenance: \(error.localizedDescription, privacy: .public)")
                    return (value, [], [])
                }
                return (value, changes, mode == .edit ? changes : repairs)
            }
            if !changes.isEmpty { onChange() }
            return (result, sync)
        } catch {
            storage.invalidate()
            Self.logger.error("Unable to access viewing history: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    private func access<Result>(or fallback: Result, _ operation: () -> Result) -> Result {
        (try? access(.read, operation)) ?? fallback
    }

    private func access<Result>(
        _ mode: Access = .sync, onChange: () -> Void = publishChange, _ operation: () throws -> Result
    ) throws -> Result {
        let (result, repairs) = try transaction(mode, onChange: onChange, operation)
        if !repairs.isEmpty { localChanges.reportRepair(repairs) }
        return result
    }

    private func commitLocalChanges<Result>(or fallback: Result, _ update: () -> Result) async -> Result {
        guard let (result, domains) = try? transaction(.edit, onChange: Self.publishChange, update) else { return fallback }
        if !domains.isEmpty { await localChanges.send(domains) }
        return result
    }

    private func recordContinueViewing(_ update: PlayerContinueViewingUpdate) {
        guard !update.collectionId.isEmpty else { return }
        let state = storage.continueViewing ?? PlayerContinueViewingState(entries: [])
        let timestamp = PlayerSyncTimestampPolicy.isPlausible(
            update.updatedAt,
            relativeTo: PlayerSyncTimestampPolicy.currentDate
        ) ? update.updatedAt : PlayerSyncLogicalClock.next(for: .continueViewingState, after: state.updatedAt)
        let entry = PlayerContinueViewingEntry(
            collectionId: update.collectionId,
            updatedAt: timestamp,
            isRemoved: update.isRemoved
        )
        let next = state.applying(entry)
        if !entry.isRemoved, next != state { lastLocalOpening = entry }
        storage.setContinueViewing(next)
    }

    private func decodeContinueViewingState(from data: Data?) -> PlayerContinueViewingState? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(PlayerContinueViewingState.self, from: data)
    }

    private func filteredRemoteContinueViewingState(
        _ state: PlayerContinueViewingState,
        relativeTo now: Date,
        preserving localCollectionIds: Set<String>,
        preserveAllEntries: Bool,
        preserveClear: Bool
    ) -> (
        state: PlayerContinueViewingState?,
        rejectedEntries: [PlayerContinueViewingEntry],
        rejectedClear: PlayerContinueViewingState?
    ) {
        let isRootTimestampPlausible = PlayerSyncTimestampPolicy.isPlausible(
            state.updatedAt,
            relativeTo: now
        )
        guard !state.entries.isEmpty || !state.earlierRemovals.isEmpty || !state.earlierEntries.isEmpty else {
            if preserveClear,
               quarantinedRemoteContinueViewingClear == state {
                return (nil, [], state)
            }
            return isRootTimestampPlausible
                ? (state, [], nil)
                : (nil, [], state)
        }

        let previouslyRejectedEntries = Set(quarantinedRemoteContinueViewingEntries)
        let entries = state.allEntries.reduce(
            into: (valid: [PlayerContinueViewingEntry](), rejected: [PlayerContinueViewingEntry]())
        ) { result, entry in
            let remainsQuarantined = previouslyRejectedEntries.contains(entry)
                && (preserveAllEntries || localCollectionIds.contains(entry.collectionId))
            if !remainsQuarantined,
               PlayerSyncTimestampPolicy.isPlausible(entry.updatedAt, relativeTo: now) {
                result.valid.append(entry)
            } else {
                result.rejected.append(entry)
            }
        }
        guard !entries.valid.isEmpty else {
            return (nil, entries.rejected, nil)
        }
        return (
            PlayerContinueViewingState(entries: entries.valid).normalized(),
            entries.rejected,
            nil
        )
    }

    private func replaceQuarantinedRemoteContinueViewing(
        entries: [PlayerContinueViewingEntry],
        clear: PlayerContinueViewingState?
    ) throws {
        if !entries.isEmpty {
            quarantinedRemoteContinueViewingEntries = entries
            try storage.saveQuarantine(entries, forKey: Self.quarantinedContinueViewingEntriesKey)
        }
        if let clear {
            quarantinedRemoteContinueViewingClear = clear
            try storage.saveQuarantine(clear, forKey: Self.quarantinedContinueViewingClearKey)
        }
        if entries.isEmpty {
            try storage.removeQuarantine(forKey: Self.quarantinedContinueViewingEntriesKey)
            quarantinedRemoteContinueViewingEntries = []
        }
        if clear == nil {
            try storage.removeQuarantine(forKey: Self.quarantinedContinueViewingClearKey)
            quarantinedRemoteContinueViewingClear = nil
        }
    }

    @discardableResult
    private func observeTimestamps(in progress: ProgressByCollectionId) -> Date {
        guard let latestTimestamp = progress.values.lazy.map(\.updatedAt).max() else { return .distantPast }
        PlayerSyncLogicalClock.observe(latestTimestamp, for: .viewingProgress)
        return latestTimestamp
    }

    @discardableResult
    private func observeTimestamps(in state: PlayerContinueViewingState) -> Date {
        let latestTimestamp = state.allEntries.reduce(state.updatedAt) {
            max($0, $1.updatedAt)
        }
        PlayerSyncLogicalClock.observe(latestTimestamp, for: .continueViewingState)
        return latestTimestamp
    }

    private func continueViewingStateFromProgress(
        _ progressByCollectionId: ProgressByCollectionId
    ) -> PlayerContinueViewingState? {
        let entries = progressByCollectionId.values
            .filter { !$0.hasBeenViewedToEnd }
            .map { progress in
                PlayerContinueViewingEntry(
                    collectionId: progress.collectionId,
                    updatedAt: progress.updatedAt
                )
            }

        let state = PlayerContinueViewingState(entries: entries).normalized()
        guard state.entries.contains(where: { !$0.isRemoved }) else {
            return nil
        }
        return state
    }
}
