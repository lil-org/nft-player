// ∅ 2026 lil org

import Foundation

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

    @_spi(Testing) public init(collectionId: String, updatedAt: Date, isRemoved: Bool) {
        self.collectionId = collectionId
        self.updatedAt = updatedAt
        self.isRemoved = isRemoved
    }
}

public nonisolated struct PlayerWidgetOpening: Sendable {
    public let progress: PlayerViewingProgress?
    public let update: PlayerContinueViewingUpdate

    @_spi(Testing) public init(progress: PlayerViewingProgress?, update: PlayerContinueViewingUpdate) {
        self.progress = progress
        self.update = update
    }
}

nonisolated struct PlayerContinueViewingState: Codable, Hashable, Sendable {
    let entries: [PlayerContinueViewingEntry]
    let updatedAt: Date

    init(entries: [PlayerContinueViewingEntry], updatedAt: Date? = nil) {
        self.entries = entries
        self.updatedAt = updatedAt ?? Self.fallbackUpdatedAt(for: entries)
    }

    enum CodingKeys: String, CodingKey {
        case entries
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decode([PlayerContinueViewingEntry].self, forKey: .entries)
        let decodedUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        updatedAt = decodedUpdatedAt ?? Self.fallbackUpdatedAt(for: entries)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
        try container.encode(updatedAt, forKey: .updatedAt)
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
    private typealias ProgressByCollectionId = [String: PlayerViewingProgress]

    public static let shared = PlayerViewingProgressStore()

    private static let progressSyncDomain = PlayerSyncDomain.viewingProgress
    private static let continueViewingSyncDomain = PlayerSyncDomain.continueViewingState
    private static let progressLock = NSLock()
    private static let quarantinedProgressKey = "\(progressSyncDomain.key).quarantinedRemote"
    private static let quarantinedContinueViewingEntriesKey =
        "\(continueViewingSyncDomain.key).quarantinedRemoteEntries"
    private static let quarantinedContinueViewingClearKey =
        "\(continueViewingSyncDomain.key).quarantinedRemoteClear"
    private static let maximumActiveContinueViewingEntryCount = 20
    private static let maximumRemovedContinueViewingEntryCount = 20
    private let userDefaults: UserDefaults
    private var cachedProgress: (data: Data?, records: ProgressByCollectionId, latestTimestamp: Date)?
    private var localChanges: Set<PlayerSyncDomain>?
    private var cachedContinueViewing: (data: Data, state: PlayerContinueViewingState, latestTimestamp: Date)?
    private var quarantinedRemoteProgress = ProgressByCollectionId()
    private var quarantinedRemoteContinueViewingEntries = [PlayerContinueViewingEntry]()
    private var quarantinedRemoteContinueViewingClear: PlayerContinueViewingState?

    @_spi(Testing) public init(userDefaults: sending UserDefaults = .standard) {
        let decoder = JSONDecoder()
        let quarantinedProgress = userDefaults.data(forKey: Self.quarantinedProgressKey)
            .flatMap { try? decoder.decode(ProgressByCollectionId.self, from: $0) }
            ?? [:]
        let quarantinedEntries = userDefaults.data(
            forKey: Self.quarantinedContinueViewingEntriesKey
        )
        .flatMap { try? decoder.decode([PlayerContinueViewingEntry].self, from: $0) }
        ?? []
        let quarantinedClear = userDefaults.data(
            forKey: Self.quarantinedContinueViewingClearKey
        )
        .flatMap { try? decoder.decode(PlayerContinueViewingState.self, from: $0) }
        self.userDefaults = userDefaults
        quarantinedRemoteProgress = quarantinedProgress
        quarantinedRemoteContinueViewingEntries = quarantinedEntries
        quarantinedRemoteContinueViewingClear = quarantinedClear
    }

    @discardableResult
    @_spi(Testing) public func save(_ incomingProgress: PlayerViewingProgress) async -> Bool {
        await commitLocalChanges { recordProgress(incomingProgress).changed }
    }

    @discardableResult
    private func recordProgress(_ incomingProgress: PlayerViewingProgress) -> (saved: PlayerViewingProgress, changed: Bool) {
        var allProgress = readProgress()
        return recordProgress(incomingProgress, in: &allProgress)
    }

    private func recordProgress(
        _ incomingProgress: PlayerViewingProgress,
        in allProgress: inout ProgressByCollectionId
    ) -> (saved: PlayerViewingProgress, changed: Bool) {
        let existingProgress = allProgress[incomingProgress.collectionId]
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
        let updatedProgress = mergedProgressEntry(existingProgress, progress)
        guard updatedProgress != existingProgress else { return (updatedProgress, false) }
        allProgress[incomingProgress.collectionId] = updatedProgress
        persistProgress(allProgress)
        recordLocalChange(.viewingProgress)
        return (updatedProgress, true)
    }

    func syncedProgressData(ifDifferentFrom remote: Data? = nil) -> Data? {
        let progress = allProgressByCollectionId().merging(
            quarantinedRemoteProgress,
            uniquingKeysWith: { _, quarantined in quarantined }
        )
        guard !progress.isEmpty, progress != decodeProgress(from: remote) else { return nil }
        return encodeProgress(progress)
    }

    func syncedContinueViewingStateData(ifDifferentFrom remote: Data? = nil) -> Data? {
        let localState = continueViewingState()
        guard localState != nil || !quarantinedRemoteContinueViewingEntries.isEmpty else {
            return nil
        }
        let quarantinedCollectionIds = Set(
            quarantinedRemoteContinueViewingEntries.map(\.collectionId)
        )
        let localEntries = localState?.entries.filter {
            !quarantinedCollectionIds.contains($0.collectionId)
        } ?? []
        let state = PlayerContinueViewingState(
            entries: quarantinedRemoteContinueViewingEntries + localEntries,
            updatedAt: localState?.updatedAt
        )
        guard state != decodeContinueViewingState(from: remote) else { return nil }
        return encodeContinueViewingState(state)
    }

    public func progressSnapshot() -> PlayerViewingProgressSnapshot {
        let progressByCollectionId = allProgressByCollectionId()
        let viewedToEndCollectionIds = Set(progressByCollectionId.compactMap { collectionId, progress in
            progress.hasBeenViewedToEnd ? collectionId : nil
        })
        let recentContinueViewingProgresses = recentContinueViewingProgresses(in: progressByCollectionId)
        return PlayerViewingProgressSnapshot(
            progressByCollectionId: progressByCollectionId,
            percentagesByCollectionId: progressByCollectionId.mapValues(\.percent),
            viewedToEndCollectionIds: viewedToEndCollectionIds,
            recentContinueViewingProgresses: recentContinueViewingProgresses
        )
    }

    public func progress(collectionId: String) -> PlayerViewingProgress? {
        allProgressByCollectionId()[collectionId]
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
        guard !collectionId.isEmpty else { return nil }
        let state = continueViewingState() ?? PlayerContinueViewingState(entries: [])
        return PlayerContinueViewingUpdate(
            collectionId: collectionId,
            updatedAt: PlayerSyncLogicalClock.next(
                for: .continueViewingState,
                after: state.updatedAt
            ),
            isRemoved: isRemoved
        )
    }

    public func applyContinueViewingUpdate(_ update: PlayerContinueViewingUpdate) async {
        await commitLocalChanges { recordContinueViewing(update) }
    }

    public func prepareWidgetOpening(collectionId: String) -> PlayerWidgetOpening? {
        Self.progressLock.withLock {
            let progress = readProgress()[collectionId]
            guard let update = prepareContinueViewingUpdate(collectionId: collectionId) else { return nil }
            return PlayerWidgetOpening(progress: progress, update: update)
        }
    }

    public func applyWidgetOpening(_ opening: PlayerWidgetOpening, anchor: PlayerViewingPosition?) async {
        guard let anchor, anchor.collectionId == opening.update.collectionId else { return }
        await commitLocalChanges {
            var records = readProgress()
            guard records[anchor.collectionId] == opening.progress else { return }
            let saved = recordProgress(anchor.recorded(at: opening.update.updatedAt), in: &records).saved
            recordContinueViewing(PlayerContinueViewingUpdate(
                collectionId: saved.collectionId,
                updatedAt: saved.updatedAt,
                isRemoved: saved.hasBeenViewedToEnd
            ))
        }
    }

    func rebasedRestartContinueViewingUpdate(
        _ update: PlayerContinueViewingUpdate
    ) -> PlayerContinueViewingUpdate {
        let state = continueViewingState() ?? PlayerContinueViewingState(entries: [])
        let existingEntry = state.entries.first {
            $0.collectionId == update.collectionId
        }
        let updatedAt: Date
        if let existingEntry, existingEntry.isRemoved {
            updatedAt = max(existingEntry.updatedAt, update.updatedAt)
        } else if let existingEntry,
                  existingEntry.updatedAt >= update.updatedAt {
            updatedAt = PlayerSyncLogicalClock.next(
                for: .continueViewingState,
                after: existingEntry.updatedAt
            )
        } else if state.entries.isEmpty {
            updatedAt = max(state.updatedAt, update.updatedAt)
        } else {
            updatedAt = update.updatedAt
        }
        return PlayerContinueViewingUpdate(
            collectionId: update.collectionId,
            updatedAt: updatedAt,
            isRemoved: true
        )
    }

    @discardableResult
    func markViewed(
        _ progress: PlayerViewingProgress,
        expectedCollectionId: String?,
        restart: PlayerContinueViewingUpdate? = nil
    ) async -> PlayerContinueViewingUpdate? {
        await commitLocalChanges {
            let saved = recordProgress(progress).saved
            let removal = restart.map(rebasedRestartContinueViewingUpdate)
            if let removal, progress.collectionId != removal.collectionId || progress.tokenIndex <= 0 {
                recordContinueViewing(removal)
                return removal
            }
            let updatedAt: Date
            if let removal, removal.updatedAt >= progress.updatedAt {
                updatedAt = PlayerSyncLogicalClock.next(for: .continueViewingState, after: removal.updatedAt)
            } else {
                updatedAt = progress.updatedAt
            }
            recordContinueViewing(PlayerContinueViewingUpdate(
                collectionId: expectedCollectionId ?? progress.collectionId,
                updatedAt: updatedAt,
                isRemoved: expectedCollectionId != progress.collectionId || saved.hasBeenViewedToEnd
            ))
            return nil
        }
    }

    @_spi(Testing) public func mergeSyncedProgressData(_ data: Data?) async -> PlayerSyncMergeResult {
        guard let data else {
            replaceQuarantinedRemoteProgress(with: [:])
            return .ignored
        }
        guard let decodedRemoteProgress = decodeProgress(from: data) else { return .ignored }
        let result = Self.progressLock.withLock {
            mergeRemoteProgress(decodedRemoteProgress)
        }
        if result.didChangeLocalValue { notifyObservers() }
        return result
    }

    private func mergeRemoteProgress(_ decodedRemoteProgress: ProgressByCollectionId) -> PlayerSyncMergeResult {
        let localProgress = readProgress()
        let remotePayload = filteredRemoteProgress(
            decodedRemoteProgress,
            relativeTo: PlayerSyncTimestampPolicy.currentDate,
            preserving: Set(localProgress.keys)
        )
        replaceQuarantinedRemoteProgress(with: remotePayload.rejectedProgress)
        observeTimestamps(in: remotePayload.progress)

        let mergedProgress = mergeProgress(localProgress, with: remotePayload.progress)
        let hasQuarantinedLocalProgress = !Set(localProgress.keys).isDisjoint(
            with: remotePayload.rejectedProgress.keys
        )
        let localChanged = mergedProgress != localProgress
        if localChanged { persistProgress(mergedProgress) }
        if hasQuarantinedLocalProgress {
            return .remoteWasPartiallyUntrusted(localChanged: localChanged)
        }
        if localChanged { return .localChanged }
        return remotePayload.progress == localProgress ? .ignored : .remoteWasStale
    }

    func mergeSyncedContinueViewingStateData(_ data: Data?) async -> PlayerSyncMergeResult {
        let remotePayload: (
            state: PlayerContinueViewingState?,
            rejectedEntries: [PlayerContinueViewingEntry],
            rejectedClear: PlayerContinueViewingState?
        )
        let localState = continueViewingState()
        let fallbackLocalState = localState == nil
            ? continueViewingStateFromProgress(allProgressByCollectionId())
            : nil
        let localReferenceState = localState ?? fallbackLocalState
        let localCollectionIds = Set(
            localReferenceState?.entries.map(\.collectionId) ?? []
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
            replaceQuarantinedRemoteContinueViewing(
                entries: remotePayload.rejectedEntries,
                clear: remotePayload.rejectedClear
            )
            if let remoteState = remotePayload.state {
                observeTimestamps(in: remoteState)
            }
        } else {
            replaceQuarantinedRemoteContinueViewing(entries: [], clear: nil)
            remotePayload = (nil, [], nil)
        }
        let rejectedCollectionIds = Set(
            remotePayload.rejectedEntries.map(\.collectionId)
        )

        guard let mergedState = mergedContinueViewingState(
            localState: localState,
            remoteState: remotePayload.state
        ) else {
            let cannotPreserveLocalClear = localState?.entries.isEmpty == true
                && !remotePayload.rejectedEntries.isEmpty
            return (remotePayload.rejectedClear != nil && localState != nil)
                || cannotPreserveLocalClear
                ? .remoteWasUntrusted(localChanged: false)
                : .ignored
        }
        let mergedCollectionIds = Set(mergedState.entries.map(\.collectionId))
        let hasQuarantinedMergedEntry = !mergedCollectionIds.isDisjoint(
            with: rejectedCollectionIds
        )

        let localChanged = mergedState != localState
        if localChanged {
            persistContinueViewing(mergedState)
            notifyObservers()
        }
        if remotePayload.rejectedClear != nil
            || (mergedState.entries.isEmpty && !remotePayload.rejectedEntries.isEmpty) {
            return .remoteWasUntrusted(localChanged: localChanged)
        }
        if hasQuarantinedMergedEntry {
            return .remoteWasPartiallyUntrusted(localChanged: localChanged)
        }
        if localChanged { return .localChanged }
        return remotePayload.state == localState ? .ignored : .remoteWasStale
    }

#if SWIFT_PACKAGE
    func resetForTesting() {
        cachedProgress = nil
        cachedContinueViewing = nil
        quarantinedRemoteProgress = [:]
        quarantinedRemoteContinueViewingEntries = []
        quarantinedRemoteContinueViewingClear = nil
        userDefaults.removeObject(forKey: Self.progressSyncDomain.key)
        userDefaults.removeObject(forKey: Self.continueViewingSyncDomain.key)
        userDefaults.removeObject(forKey: Self.quarantinedProgressKey)
        userDefaults.removeObject(forKey: Self.quarantinedContinueViewingEntriesKey)
        userDefaults.removeObject(forKey: Self.quarantinedContinueViewingClearKey)
        NotificationCenter.default.post(name: .playerViewingProgressDidChange, object: nil)
    }
#endif

    private func recentContinueViewingProgresses(in progressByCollectionId: ProgressByCollectionId) -> [PlayerViewingProgress] {
        guard let state = continueViewingState() else { return [] }
        return state.entries.compactMap { entry -> PlayerViewingProgress? in
            guard !entry.isRemoved,
                  let progress = progressByCollectionId[entry.collectionId],
                  !progress.hasBeenViewedToEnd else {
                return nil
            }
            return progress
        }
    }

    private func allProgressByCollectionId() -> ProgressByCollectionId {
        Self.progressLock.withLock { readProgress() }
    }

    private func readProgress() -> ProgressByCollectionId {
        let storedData = userDefaults.data(forKey: Self.progressSyncDomain.key)
        let now = PlayerSyncTimestampPolicy.currentDate
        let records: ProgressByCollectionId
        if let cachedProgress, cachedProgress.data == storedData {
            if PlayerSyncTimestampPolicy.isPlausible(cachedProgress.latestTimestamp, relativeTo: now) {
                return cachedProgress.records
            }
            records = cachedProgress.records
        } else {
            records = decodeProgress(from: storedData) ?? [:]
        }

        let progress = normalizedLocalProgress(records, relativeTo: now)
        if progress != records {
            persistProgress(progress)
            recordLocalChange(.viewingProgress)
        } else {
            let latestTimestamp = observeTimestamps(in: progress)
            cachedProgress = (storedData, progress, latestTimestamp)
        }
        return progress
    }

    private func persistProgress(_ progress: ProgressByCollectionId) {
        guard let data = encodeProgress(progress) else { return }
        cachedProgress = (data, progress, observeTimestamps(in: progress))
        userDefaults.set(data, forKey: Self.progressSyncDomain.key)
    }

    private func decodeProgress(from data: Data?) -> ProgressByCollectionId? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(
            ProgressByCollectionId.self,
            from: data
        )
    }

    private func normalizedLocalProgress(
        _ progress: ProgressByCollectionId,
        relativeTo now: Date
    ) -> ProgressByCollectionId {
        progress.mapValues { progress in
            let updatedAt = PlayerSyncTimestampPolicy.normalizedLocalTimestamp(
                progress.updatedAt,
                relativeTo: now
            )
            guard updatedAt != progress.updatedAt else { return progress }
            return progress.position.recorded(at: updatedAt)
        }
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

    private func replaceQuarantinedRemoteProgress(
        with progress: ProgressByCollectionId
    ) {
        quarantinedRemoteProgress = progress
        guard !progress.isEmpty,
              let data = encodeProgress(progress) else {
            userDefaults.removeObject(forKey: Self.quarantinedProgressKey)
            return
        }
        userDefaults.set(data, forKey: Self.quarantinedProgressKey)
    }

    private func encodeProgress(_ progress: ProgressByCollectionId) -> Data? {
        try? JSONEncoder().encode(progress)
    }

    private func notifyObservers() {
        NotificationCenter.default.post(name: .playerViewingProgressDidChange, object: nil)
    }

    private func commitLocalChanges<Result>(_ update: () -> Result) async -> Result {
        localChanges = []
        let result = Self.progressLock.withLock(update)
        let domains = localChanges ?? []
        localChanges = nil
        guard !domains.isEmpty else { return result }
        notifyObservers()
#if os(macOS) || os(iOS) || os(visionOS) || os(tvOS)
        await PlayerICloudSync.shared.scheduleLocalSync(for: domains)
#endif
        return result
    }

    private func recordLocalChange(_ domain: PlayerSyncDomain) {
        if localChanges != nil {
            localChanges?.insert(domain)
            return
        }
        notifyObservers()
#if os(macOS) || os(iOS) || os(visionOS) || os(tvOS)
        Task { @MainActor in
            PlayerICloudSync.shared.scheduleLocalSync(for: [domain])
        }
#endif
    }

    private func continueViewingState() -> PlayerContinueViewingState? {
        guard let data = userDefaults.data(forKey: Self.continueViewingSyncDomain.key) else { return nil }
        let now = PlayerSyncTimestampPolicy.currentDate
        if let cachedContinueViewing, cachedContinueViewing.data == data,
           PlayerSyncTimestampPolicy.isPlausible(cachedContinueViewing.latestTimestamp, relativeTo: now) {
            PlayerSyncLogicalClock.observe(cachedContinueViewing.latestTimestamp, for: .continueViewingState)
            return cachedContinueViewing.state
        }
        guard let decoded = decodeContinueViewingState(from: data) else { return nil }
        let state = normalizedContinueViewingState(normalizedLocalContinueViewingState(decoded, relativeTo: now))
        if state != decoded {
            persistContinueViewing(state)
            recordLocalChange(.continueViewingState)
        } else {
            cachedContinueViewing = (data, state, observeTimestamps(in: state))
        }
        return state
    }

    private func persistContinueViewing(_ state: PlayerContinueViewingState) {
        guard let data = encodeContinueViewingState(state) else { return }
        cachedContinueViewing = (data, state, observeTimestamps(in: state))
        userDefaults.set(data, forKey: Self.continueViewingSyncDomain.key)
    }

    private func recordContinueViewing(_ update: PlayerContinueViewingUpdate) {
        guard !update.collectionId.isEmpty else { return }
        let state = continueViewingState() ?? PlayerContinueViewingState(entries: [])
        let updatedAt = PlayerSyncTimestampPolicy.isPlausible(
            update.updatedAt,
            relativeTo: PlayerSyncTimestampPolicy.currentDate
        ) ? update.updatedAt : PlayerSyncLogicalClock.next(for: .continueViewingState, after: state.updatedAt)
        guard !state.entries.isEmpty || state.updatedAt < updatedAt else { return }
        let entry = PlayerContinueViewingEntry(
            collectionId: update.collectionId,
            updatedAt: updatedAt,
            isRemoved: update.isRemoved
        )
        let updatedState = normalizedContinueViewingState(
            PlayerContinueViewingState(entries: [entry] + state.entries)
        )
        guard updatedState != state else { return }
        persistContinueViewing(updatedState)
        recordLocalChange(.continueViewingState)
    }

    private func normalizedContinueViewingState(_ state: PlayerContinueViewingState) -> PlayerContinueViewingState {
        var latestEntryByCollectionId = [String: (entry: PlayerContinueViewingEntry, order: Int)]()
        for (order, entry) in state.entries.enumerated() {
            guard !entry.collectionId.isEmpty else { continue }
            guard let existing = latestEntryByCollectionId[entry.collectionId] else {
                latestEntryByCollectionId[entry.collectionId] = (entry, order)
                continue
            }

            if entry.updatedAt > existing.entry.updatedAt
                || (entry.updatedAt == existing.entry.updatedAt && entry.isRemoved && !existing.entry.isRemoved) {
                latestEntryByCollectionId[entry.collectionId] = (entry, order)
            }
        }

        let sortedEntries = latestEntryByCollectionId.values.sorted {
            if $0.entry.updatedAt != $1.entry.updatedAt {
                return $0.entry.updatedAt > $1.entry.updatedAt
            }
            if $0.entry.isRemoved != $1.entry.isRemoved {
                return $0.entry.isRemoved && !$1.entry.isRemoved
            }
            return $0.order < $1.order
        }
        .map { $0.entry }

        if sortedEntries.isEmpty {
            return PlayerContinueViewingState(entries: [], updatedAt: state.updatedAt)
        }

        var activeEntryCount = 0
        var removedEntryCount = 0
        var cappedEntries = [PlayerContinueViewingEntry]()
        for entry in sortedEntries {
            if entry.isRemoved {
                guard removedEntryCount < Self.maximumRemovedContinueViewingEntryCount else {
                    continue
                }
                removedEntryCount += 1
            } else {
                guard activeEntryCount < Self.maximumActiveContinueViewingEntryCount else {
                    continue
                }
                activeEntryCount += 1
            }
            cappedEntries.append(entry)
        }

        return PlayerContinueViewingState(
            entries: cappedEntries
        )
    }

    private func encodeContinueViewingState(_ state: PlayerContinueViewingState) -> Data? {
        try? JSONEncoder().encode(state)
    }

    private func decodeContinueViewingState(from data: Data?) -> PlayerContinueViewingState? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(PlayerContinueViewingState.self, from: data)
    }

    private func normalizedLocalContinueViewingState(
        _ state: PlayerContinueViewingState,
        relativeTo now: Date
    ) -> PlayerContinueViewingState {
        PlayerContinueViewingState(
            entries: state.entries.map { entry in
                PlayerContinueViewingEntry(
                    collectionId: entry.collectionId,
                    updatedAt: PlayerSyncTimestampPolicy.normalizedLocalTimestamp(
                        entry.updatedAt,
                        relativeTo: now
                    ),
                    isRemoved: entry.isRemoved
                )
            },
            updatedAt: PlayerSyncTimestampPolicy.normalizedLocalTimestamp(
                state.updatedAt,
                relativeTo: now
            )
        )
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
        guard !state.entries.isEmpty else {
            if preserveClear,
               quarantinedRemoteContinueViewingClear == state {
                return (nil, [], state)
            }
            return isRootTimestampPlausible
                ? (state, [], nil)
                : (nil, [], state)
        }

        let previouslyRejectedEntries = Set(quarantinedRemoteContinueViewingEntries)
        let entries = state.entries.reduce(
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
            normalizedContinueViewingState(
                PlayerContinueViewingState(entries: entries.valid)
            ),
            entries.rejected,
            nil
        )
    }

    private func replaceQuarantinedRemoteContinueViewing(
        entries: [PlayerContinueViewingEntry],
        clear: PlayerContinueViewingState?
    ) {
        quarantinedRemoteContinueViewingEntries = entries
        quarantinedRemoteContinueViewingClear = clear

        if entries.isEmpty {
            userDefaults.removeObject(
                forKey: Self.quarantinedContinueViewingEntriesKey
            )
        } else if let data = try? JSONEncoder().encode(entries) {
            userDefaults.set(
                data,
                forKey: Self.quarantinedContinueViewingEntriesKey
            )
        }

        if let clear,
           let data = encodeContinueViewingState(clear) {
            userDefaults.set(
                data,
                forKey: Self.quarantinedContinueViewingClearKey
            )
        } else {
            userDefaults.removeObject(
                forKey: Self.quarantinedContinueViewingClearKey
            )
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
        let latestTimestamp = state.entries.reduce(state.updatedAt) {
            max($0, $1.updatedAt)
        }
        PlayerSyncLogicalClock.observe(latestTimestamp, for: .continueViewingState)
        return latestTimestamp
    }

    private func mergeProgress(
        _ localProgress: ProgressByCollectionId,
        with remoteProgress: ProgressByCollectionId
    ) -> ProgressByCollectionId {
        remoteProgress.reduce(into: localProgress) { result, entry in
            guard let localEntry = result[entry.key] else {
                result[entry.key] = entry.value
                return
            }

            result[entry.key] = mergedProgressEntry(localEntry, entry.value)
        }
    }

    private func mergedProgressEntry(
        _ existing: PlayerViewingProgress?,
        _ incoming: PlayerViewingProgress
    ) -> PlayerViewingProgress {
        var merged = existing.map { latestProgressEntry($0, incoming) } ?? incoming
        merged.hasViewedToEnd = incoming.hasBeenViewedToEnd || existing?.hasBeenViewedToEnd == true
        return merged
    }

    private func latestProgressEntry(
        _ localEntry: PlayerViewingProgress,
        _ remoteEntry: PlayerViewingProgress
    ) -> PlayerViewingProgress {
        if localEntry.updatedAt != remoteEntry.updatedAt {
            return localEntry.updatedAt > remoteEntry.updatedAt ? localEntry : remoteEntry
        }

        if localEntry.fraction != remoteEntry.fraction {
            return localEntry.fraction > remoteEntry.fraction ? localEntry : remoteEntry
        }

        if localEntry.tokenIndex != remoteEntry.tokenIndex {
            return localEntry.tokenIndex > remoteEntry.tokenIndex ? localEntry : remoteEntry
        }

        return localEntry
    }

    private func mergedContinueViewingState(
        localState: PlayerContinueViewingState?,
        remoteState: PlayerContinueViewingState?
    ) -> PlayerContinueViewingState? {
        let localEntries = localState?.entries ?? []
        let remoteEntries = remoteState?.entries ?? []
        let localClearUpdatedAt = clearUpdatedAt(for: localState)
        let remoteClearUpdatedAt = clearUpdatedAt(for: remoteState)
        let filteredRemoteEntries: [PlayerContinueViewingEntry]
        if let localClearUpdatedAt {
            filteredRemoteEntries = remoteEntries.filter { $0.updatedAt > localClearUpdatedAt }
        } else {
            filteredRemoteEntries = remoteEntries
        }

        let entries = localEntries + filteredRemoteEntries
        guard !entries.isEmpty else {
            if localState == nil, remoteState == nil {
                return continueViewingStateFromProgress(allProgressByCollectionId())
            }

            if let remoteClearUpdatedAt {
                guard let localClearUpdatedAt else {
                    return remoteState
                }
                return remoteClearUpdatedAt > localClearUpdatedAt ? remoteState : localState
            }

            if let localState,
               localClearUpdatedAt != nil,
               !remoteEntries.isEmpty {
                return normalizedContinueViewingState(localState)
            }

            return nil
        }

        return normalizedContinueViewingState(PlayerContinueViewingState(entries: entries))
    }

    private func clearUpdatedAt(for state: PlayerContinueViewingState?) -> Date? {
        guard let state,
              state.entries.isEmpty else {
            return nil
        }
        return state.updatedAt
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

        let state = normalizedContinueViewingState(PlayerContinueViewingState(entries: entries))
        guard state.entries.contains(where: { !$0.isRemoved }) else {
            return nil
        }
        return state
    }
}

public typealias MobileViewingProgress = PlayerViewingProgress
public typealias MobileViewingProgressStore = PlayerViewingProgressStore
