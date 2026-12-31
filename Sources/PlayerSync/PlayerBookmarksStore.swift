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
    nonisolated let localChanges = PlayerStoreChanges()
    private var storage: BookmarkStorage
    private let updatesSharedSnapshot: Bool
    private var latest = Date.distantPast
    private var pendingRepair: Records?
    private var retryRejections: Quarantine?
    private var readFailed = false

    @_spi(Testing) public init(
        userDefaults: sending UserDefaults = .standard, overflowDirectory: URL? = nil, budgetDomain: String? = nil
    ) {
        updatesSharedSnapshot = userDefaults === UserDefaults.standard
        storage = BookmarkStorage(defaults: userDefaults, overflowDirectory: overflowDirectory, budgetDomain: budgetDomain)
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
        PlayerPersistenceUpdates.bookmarks.enqueue {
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
        let merge = try reconcile(
            tree, preservingUnseen: preservingUnseen, unpublished: preservingUnseen ? [BookmarkPartitions.root] : []
        )
        return data == nil ? .ignored : merge.result
    }

    func mergeReadablePartitions(_ tree: BookmarkPartitions) throws -> PlayerSyncMergeResult {
        try reconcile(tree, preservingUnseen: true, unpublished: [BookmarkPartitions.root]).result
    }

    func partitionPlan(
        _ tree: BookmarkPartitions, forcing splits: Set<String>, preservingUnseen: Bool, unpublished: Set<String> = []
    ) throws -> BookmarkPartitions.Plan {
        try reconcile(tree, preservingUnseen: preservingUnseen, forcing: splits, unpublished: unpublished).plan
    }

    private func reconcile(
        _ tree: BookmarkPartitions, preservingUnseen: Bool, forcing splits: Set<String>? = nil, unpublished: Set<String>
    ) throws -> (result: PlayerSyncMergeResult, plan: BookmarkPartitions.Plan) {
        try Task.checkCancellation()
        let local = try load(forSync: true)
        let previous = retryRejections ?? quarantine
        let merge = try BookmarkMerge(
            local: local, previous: previous, tree: tree, preservingUnseen: preservingUnseen,
            forcing: splits, now: PlayerSyncTimestampPolicy.currentDate
        )
        if let date = merge.latestRemoteUpdate { PlayerSyncLogicalClock.observe(date, for: .bookmarks) }
        let pending = unconfirmed(in: merge.records, rejected: merge.rejected, comparedWith: tree, excluding: unpublished)
        if merge.plan.didChange || merge.rejected != quarantine || pending != pendingEdits {
            do {
                try commit(merge.records, rejected: merge.rejected, pending: pending, notify: merge.plan.didChange)
            } catch {
                retryRejections = previous.merging(merge.rejected) { existing, incoming in
                    existing.merging(incoming) { $0.union($1) }
                }
                throw error
            }
        }
        retryRejections = nil
        return (merge.result, merge.plan)
    }

    private var pendingEdits: BookmarkStorage.Pending { storage.current?.pending ?? [] }

    private func unconfirmed(
        in local: Records, rejected: Quarantine, comparedWith cloud: BookmarkPartitions, excluding unpublished: Set<String> = []
    ) -> BookmarkStorage.Pending {
        guard !unpublished.contains(BookmarkPartitions.root) else { return pendingEdits }
        return pendingEdits.filter { key in
            let collection = key.collectionId, token = key.tokenId
            let prefix = cloud.leafPrefix(collection: collection, token: token)
            guard !cloud.incompleteSplits.contains(prefix),
                  !unpublished.contains(where: { prefix.hasPrefix($0) }),
                  let remote = cloud.leaves[prefix]?[collection]?[token] else { return true }
            return rejected[collection]?[token] != nil || local[collection]?[token] != remote
        }
    }

    func confirmPublished(_ payload: Data) throws {
        guard !pendingEdits.isEmpty else { return }
        try confirmPublished(JSONDecoder().decode(Records.self, from: payload))
    }

    func confirmPublished(_ records: BookmarkPartitions.Records) throws {
        guard !pendingEdits.isEmpty else { return }
        let local = try load(forSync: true)
        let cloud = BookmarkPartitions(leaves: [BookmarkPartitions.root: records])
        let pending = unconfirmed(in: local, rejected: retryRejections ?? quarantine, comparedWith: cloud)
        guard pending != pendingEdits else { return }
        try storage.save(local, rejected: quarantine, pending: pending)
    }

    private var lastKnown: Records { pendingRepair ?? storage.current?.local ?? [:] }
    private var quarantine: Quarantine { storage.current?.rejected ?? [:] }

    private func restoredRejections(
        from before: BookmarkStorage.Contents?, to restored: BookmarkStorage.Contents
    ) -> Quarantine? {
        guard let retryRejections, let before, let revision = before.snapshot.revision,
              restored.snapshot.revision == revision else { return nil }
        var result = restored.rejected
        for (collection, tokens) in retryRejections {
            for (id, versions) in tokens {
                if let previous = before.local[collection]?[id], previous != restored.local[collection]?[id] { continue }
                let archived = restored.rejected[collection]?[id]
                result[collection, default: [:]][id] = archived?.union(versions) ?? versions
            }
        }
        return result
    }

    private func load(forSync: Bool = false) throws -> Records {
        do {
            let before = storage.current
            let (contents, migrate) = try storage.read(forSync: forSync)
            let now = PlayerSyncTimestampPolicy.currentDate
            if before?.snapshot != contents.snapshot {
                pendingRepair = nil
                retryRejections = restoredRejections(from: before, to: contents)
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
                    try storage.save(records, rejected: contents.rejected, pending: contents.pending)
                    if repair { localChanges.reportRepair([.bookmarks]) }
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

    private func commit(_ records: Records, rejected: Quarantine, pending: BookmarkStorage.Pending, notify: Bool) throws {
        try storage.save(records, rejected: rejected, pending: pending)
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

    private func applyBookmark(_ edit: PlayerBookmark, to target: Target) async -> Bool {
        let collection = target.collectionId, id = target.tokenId
        guard var records = try? load() else { return lastKnown[collection]?[id]?.isDeleted == false }
        let existing = records[collection]?[id]
        let value = edit.rebased(after: existing, at: PlayerSyncTimestampPolicy.currentDate)
        let updated = existing?.merged(with: value) ?? value
        guard updated != existing else { return !updated.isDeleted }

        records[collection, default: [:]][id] = updated
        var rejected = quarantine
        if let retry = retryRejections?[collection]?[id] {
            rejected[collection, default: [:]][id] = quarantine[collection]?[id]?.union(retry) ?? retry
        }
        rejected[collection]?[id]?.protectLocalEdit()
        do {
            try commit(records, rejected: rejected, pending: pendingEdits.union([target]), notify: true)
            if let protected = rejected[collection]?[id] {
                retryRejections?[collection, default: [:]][id] = protected
            }
        } catch {
            return existing?.isDeleted == false
        }
        await localChanges.send([.bookmarks])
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
        retryRejections = nil
        latest = .distantPast
        readFailed = false
        if updatesSharedSnapshot {
            Self.snapshot.withLock { $0 = SnapshotState(isLoaded: true) }
        }
        NotificationCenter.default.post(name: .playerBookmarksDidChange, object: nil)
    }
#endif
}
