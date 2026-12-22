// ∅ 2026 lil org

import Foundation
import os

public nonisolated extension Notification.Name {
    static let playerBookmarksDidChange = Notification.Name("PlayerBookmarksDidChange")
}

public nonisolated struct PlayerStoredBookmarkState: Equatable, Sendable {
    public let isBookmarked: Bool
    public let isTogglePending: Bool
    public let isReady: Bool

    @_spi(Testing) public init(isBookmarked: Bool, isTogglePending: Bool, isReady: Bool) {
        self.isBookmarked = isBookmarked
        self.isTogglePending = isTogglePending
        self.isReady = isReady
    }
}

public nonisolated struct PlayerBookmarkPresentationState: Equatable, Sendable {

    public struct Target: Equatable, Hashable, Sendable {
        public let collectionId: String
        public let tokenId: String

        public init(collectionId: String, tokenId: String) {
            self.collectionId = collectionId
            self.tokenId = tokenId
        }
    }

    struct LoadRequest: Equatable, Sendable {
        let target: Target
        fileprivate let revision: UInt
    }

    struct ToggleRequest: Equatable, Sendable {
        let target: Target
        let isBookmarked: Bool
    }

    private(set) var target: Target?
    private(set) var isBookmarked = false
    private(set) var isReady = false
    private(set) var isTogglePending = false
    private var revision: UInt = 0

    var canToggle: Bool {
        target != nil && isReady && !isTogglePending
    }

    @discardableResult
    mutating func applySnapshot(
        target: Target?,
        storedState: PlayerStoredBookmarkState
    ) -> LoadRequest? {
        revision &+= 1
        self.target = target
        isBookmarked = target == nil ? false : storedState.isBookmarked
        isReady = target == nil || storedState.isReady
        isTogglePending = target != nil && storedState.isTogglePending
        return target.map { LoadRequest(target: $0, revision: revision) }
    }

    mutating func beginUpdate(isBookmarked: Bool) -> ToggleRequest? {
        guard canToggle, let target else { return nil }
        revision &+= 1
        isTogglePending = true
        return ToggleRequest(target: target, isBookmarked: isBookmarked)
    }

    @discardableResult
    mutating func applyLoadedState(
        isBookmarked: Bool?,
        for request: LoadRequest
    ) -> Bool {
        guard target == request.target, revision == request.revision else {
            return false
        }
        if let isBookmarked { self.isBookmarked = isBookmarked }
        isReady = isBookmarked != nil
        return true
    }
}

public actor PlayerBookmarksStore {
    private typealias Target = PlayerBookmarkPresentationState.Target
    private typealias Records = BookmarkPartitions.Records
    private typealias Quarantine = BookmarkMerge.Quarantine

    private nonisolated struct SnapshotState: Sendable {
        var records = Records()
        var isLoaded = false
        var pendingToggleKeys = Set<Target>()
    }

#if os(tvOS)
    static let shared = PlayerBookmarksStore(overflowDirectory: URL.cachesDirectory.appendingPathComponent("Bookmarks"))
#else
    static let shared = PlayerBookmarksStore()
#endif

    nonisolated private static let snapshot = OSAllocatedUnfairLock(
        initialState: SnapshotState()
    )
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "org.lil.nft-player", category: "Bookmarks")
    private var storage: BookmarkStorage
    private let updatesSharedSnapshot: Bool
    private var latest = Date.distantPast
    private var pendingRepair: Records?
    private var readFailed = false

    @_spi(Testing) public init(userDefaults: sending UserDefaults = .standard, overflowDirectory: URL? = nil) {
        updatesSharedSnapshot = userDefaults === UserDefaults.standard
        storage = BookmarkStorage(defaults: userDefaults, overflowDirectory: overflowDirectory)
    }

    public nonisolated static func storedBookmarkState(
        collectionId: String,
        tokenId: String
    ) -> PlayerStoredBookmarkState {
        guard !collectionId.isEmpty, !tokenId.isEmpty else {
            return PlayerStoredBookmarkState(
                isBookmarked: false,
                isTogglePending: false,
                isReady: true
            )
        }
        let key = Target(collectionId: collectionId, tokenId: tokenId)
        return snapshot.withLock { state in
            PlayerStoredBookmarkState(
                isBookmarked: state.records[collectionId]?[tokenId]?.isDeleted == false,
                isTogglePending: state.pendingToggleKeys.contains(key),
                isReady: state.isLoaded
            )
        }
    }

    @MainActor
    @discardableResult
    public static func enqueueBookmarkUpdate(
        collectionId: String,
        tokenId: String,
        isBookmarked: Bool,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) -> Bool {
        guard !collectionId.isEmpty, !tokenId.isEmpty else {
            completion?(false)
            return false
        }
        guard BookmarkPartitions.fitsSingleEntry(collectionId: collectionId, tokenId: tokenId) else { return false }
        let key = Target(collectionId: collectionId, tokenId: tokenId)
        let admission = snapshot.withLock {
            state -> (admitted: Bool, existingBookmark: PlayerBookmark?) in
            guard state.pendingToggleKeys.insert(key).inserted else {
                return (false, nil)
            }
            return (true, state.records[collectionId]?[tokenId])
        }
        guard admission.admitted else { return false }
        let edit = PlayerBookmark.edit(admission.existingBookmark, isBookmarked: isBookmarked)
        NotificationCenter.default.post(name: .playerBookmarksDidChange, object: nil)
        PlayerPersistenceUpdates.enqueue {
            let stored = await shared.applyBookmark(edit, to: key)
            snapshot.withLock { _ = $0.pendingToggleKeys.remove(key) }
            NotificationCenter.default.post(name: .playerBookmarksDidChange, object: nil)
            completion?(stored)
        }
        return true
    }

    func readBookmark(collectionId: String, tokenId: String) throws -> Bool {
        guard !collectionId.isEmpty, !tokenId.isEmpty else { return false }
        return try load()[collectionId]?[tokenId]?.isDeleted == false
    }

    @_spi(Testing) public func isBookmarked(collectionId: String, tokenId: String) -> Bool {
        (try? readBookmark(collectionId: collectionId, tokenId: tokenId))
            ?? (lastKnown[collectionId]?[tokenId]?.isDeleted == false)
    }

    func prepareForSync() throws {
        try Task.checkCancellation()
        _ = try load(forSync: true)
    }

    func cloudBookmarksData(ifDifferentFrom remote: Data?) throws -> Data? {
        let local = try load(forSync: true)
        // A missing root cannot authorize copying rejected values from staged children.
        guard let remote else { return local.isEmpty ? nil : try JSONEncoder().encode(local) }
        return try uploadPayload(local, comparing: JSONDecoder().decode(Records.self, from: remote))
    }

    func syncedBookmarksData(ifDifferentFrom remote: Data? = nil) -> Data? {
        let existing = remote.flatMap { try? JSONDecoder().decode(Records.self, from: $0) }
        return try? uploadPayload((try? load()) ?? lastKnown, comparing: existing)
    }

    private func uploadPayload(_ local: Records, comparing existing: Records?) throws -> Data? {
        let records = BookmarkMerge.upload(local, preserving: quarantine, matching: existing)
        guard !records.isEmpty, records != existing else { return nil }
        return try JSONEncoder().encode(records)
    }

    @discardableResult
    func toggleBookmark(collectionId: String, tokenId: String) async -> Bool {
        guard !collectionId.isEmpty, !tokenId.isEmpty else { return false }
        guard let records = try? load() else { return lastKnown[collectionId]?[tokenId]?.isDeleted == false }
        let existing = records[collectionId]?[tokenId]
        guard BookmarkPartitions.fitsSingleEntry(collectionId: collectionId, tokenId: tokenId) else {
            return existing?.isDeleted == false
        }
        return await applyBookmark(
            .edit(existing, isBookmarked: existing?.isDeleted != false),
            to: Target(collectionId: collectionId, tokenId: tokenId)
        )
    }

    func mergeSyncedBookmarksData(_ data: Data?) async -> PlayerSyncMergeResult {
        (try? mergeCloudBookmarksData(data)) ?? .ignored
    }

    func mergeCloudBookmarksData(_ data: Data?, preservingUnseen: Bool = false) throws -> PlayerSyncMergeResult {
        let remote = try data.map { try JSONDecoder().decode(Records.self, from: $0) }
        let tree = BookmarkPartitions(leaves: remote.map { [BookmarkPartitions.root: $0] } ?? [:])
        let merge = try reconcile(tree, preservingUnseen: preservingUnseen)
        return data == nil ? .ignored : merge.result
    }

    func mergeReadablePartitions(_ tree: BookmarkPartitions) throws -> PlayerSyncMergeResult {
        try reconcile(tree, preservingUnseen: true).result
    }

    func partitionPlan(
        _ tree: BookmarkPartitions, forcing splits: Set<String>, preservingUnseen: Bool
    ) throws -> BookmarkPartitions.Plan {
        try reconcile(tree, preservingUnseen: preservingUnseen, forcing: splits).plan
    }

    private func reconcile(
        _ tree: BookmarkPartitions, preservingUnseen: Bool, forcing splits: Set<String>? = nil
    ) throws -> (result: PlayerSyncMergeResult, plan: BookmarkPartitions.Plan) {
        try Task.checkCancellation()
        let local = try load(forSync: true)
        let merge = try BookmarkMerge(
            local: local, previous: quarantine, tree: tree, preservingUnseen: preservingUnseen,
            forcing: splits, now: PlayerSyncTimestampPolicy.currentDate
        )
        if let date = merge.latestRemoteUpdate { PlayerSyncLogicalClock.observe(date, for: .bookmarks) }
        if merge.plan.didChange || merge.rejected != quarantine {
            try commit(merge.records, rejected: merge.rejected, notify: merge.plan.didChange)
        }
        return (merge.result, merge.plan)
    }

    private var lastKnown: Records { pendingRepair ?? storage.current?.local ?? [:] }
    private var quarantine: Quarantine { storage.current?.rejected ?? [:] }

    private func load(forSync: Bool = false) throws -> Records {
        do {
            let before = storage.current
            let (contents, migrate) = try storage.read(forSync: forSync)
            let now = PlayerSyncTimestampPolicy.currentDate
            if before?.snapshot != contents.snapshot {
                pendingRepair = nil
            } else if !migrate, pendingRepair == nil, PlayerSyncTimestampPolicy.isPlausible(latest, relativeTo: now) {
                if readFailed { publish(contents.local) }
                return contents.local
            }

            let records = lastKnown.compactMapValues { tokens in
                tokens.isEmpty ? nil : tokens.mapValues { $0.normalized(at: now) }
            }
            let repair = records != contents.local
            if repair || migrate {
                do {
                    try storage.save(records, rejected: contents.rejected)
                    if repair { scheduleBookmarksSync() }
                } catch {
                    Self.logger.error("Failed to persist bookmarks: \(error.localizedDescription)")
                    if repair {
                        // Retry the same correction even if the clock advances before the next read.
                        pendingRepair = records
                        throw error
                    }
                }
            }
            pendingRepair = nil
            let replaced = before.map { $0.local != records } ?? false
            let ready = repair ? records : contents.local
            latest = observeTimestamps(in: ready)
            publish(ready, notify: replaced || repair)
            return ready
        } catch {
            if !readFailed { publish(nil) }
            throw error
        }
    }

    private func commit(_ records: Records, rejected: Quarantine, notify: Bool) throws {
        try storage.save(records, rejected: rejected)
        latest = observeTimestamps(in: records)
        publish(records, notify: notify)
    }

    private func publish(_ records: Records?, notify: Bool = false) {
        let failed = records == nil
        if updatesSharedSnapshot {
            Self.snapshot.withLock {
                if let records { $0.records = records }
                $0.isLoaded = !failed
            }
        }
        let readinessChanged = readFailed != failed && storage.current != nil
        readFailed = failed
        if notify || readinessChanged {
            NotificationCenter.default.post(name: .playerBookmarksDidChange, object: nil)
        }
    }

    private func scheduleBookmarksSync() {
        Task { @MainActor in PlayerICloudSync.shared.playerBookmarksDidChange() }
    }

    private func applyBookmark(_ edit: PlayerBookmark, to target: Target) async -> Bool {
        let collection = target.collectionId, id = target.tokenId
        guard var records = try? load() else { return lastKnown[collection]?[id]?.isDeleted == false }
        let existing = records[collection]?[id]
        let value = edit.rebased(after: existing, at: PlayerSyncTimestampPolicy.currentDate)
        let updated = existing?.merged(with: value) ?? value
        guard updated != existing else { return !updated.isDeleted }

        records[collection, default: [:]][id] = updated
        var rejected = quarantine
        rejected[collection]?[id]?.protectLocalEdit()
        do {
            try commit(records, rejected: rejected, notify: true)
        } catch {
            return existing?.isDeleted == false
        }
        await PlayerICloudSync.shared.playerBookmarksDidChange()
        return isBookmarked(collectionId: collection, tokenId: id)
    }

    private func observeTimestamps(in records: Records) -> Date {
        var latestUpdate: Date?
        var latestBookmark = Date.distantPast
        for tokens in records.values {
            for bookmark in tokens.values {
                latestUpdate = max(latestUpdate ?? bookmark.updatedAt, bookmark.updatedAt)
                latestBookmark = max(latestBookmark, bookmark.bookmarkedAt)
            }
        }
        guard let latestUpdate else { return .distantPast }
        PlayerSyncLogicalClock.observe(latestUpdate, for: .bookmarks)
        return max(latestUpdate, latestBookmark)
    }

#if SWIFT_PACKAGE
    func resetForTesting() {
        storage.clear()
        pendingRepair = nil
        latest = .distantPast
        readFailed = false
        if updatesSharedSnapshot {
            Self.snapshot.withLock { $0 = SnapshotState(isLoaded: true) }
        }
        NotificationCenter.default.post(name: .playerBookmarksDidChange, object: nil)
    }
#endif
}
