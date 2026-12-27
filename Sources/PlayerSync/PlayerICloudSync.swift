// ∅ 2026 lil org

#if os(macOS) || os(iOS) || os(visionOS) || os(tvOS)
import CloudKit
import Foundation
import os

#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS) || os(tvOS)
import UIKit

@MainActor
public final class PlayerBackgroundSyncCoordinator {
    public init() {}

    @_spi(Testing) public typealias Completion = @MainActor @Sendable () -> Void

    private var currentTask: (id: UUID, end: () -> Void)?
    private var backgroundObserver: NotificationCenter.ObservationToken?

    public func observeBackgrounding(in application: UIApplication) {
        guard backgroundObserver == nil else { return }
        backgroundObserver = NotificationCenter.default.addObserver(
            of: application,
            for: .didEnterBackground
        ) { [weak self] _ in
            self?.flush(in: application)
        }
    }

    public func flush(in application: UIApplication) {
        flush(
            beginTask: {
                application.beginBackgroundTask(withName: "PlayerICloudSyncFlush", expirationHandler: $0)
            },
            endTask: { [weak application] in application?.endBackgroundTask($0) },
            sync: { completion in
                Task {
                    await PlayerICloudSync.shared.flushPendingPersistenceAndChanges(completion: completion)
                }
            }
        )
    }

    @_spi(Testing) public func flush(
        beginTask: (@escaping Completion) -> UIBackgroundTaskIdentifier,
        endTask: @escaping (UIBackgroundTaskIdentifier) -> Void,
        sync: (@escaping Completion) -> Void
    ) {
        endCurrentTask()
        let id = UUID()
        let finish: Completion = { [weak self] in
            guard self?.currentTask?.id == id else { return }
            self?.endCurrentTask()
        }
        let task = beginTask(finish)
        if task != .invalid {
            currentTask = (id, { endTask(task) })
        }
        sync(finish)
    }

    private func endCurrentTask() {
        let task = currentTask
        currentTask = nil
        task?.end()
    }
}
#endif

private let playerICloudSyncLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "org.lil.nft-player",
    category: "PlayerICloudSync"
)

@MainActor
public final class PlayerICloudSync {

    public static let shared = PlayerICloudSync(progressStore: .shared, bookmarksStore: .shared)

    private static let containerIdentifier = "iCloud.org.lil.nft-folder"
    private static let recordType = "PlayerSyncState"
    private static let schemaVersion = 1
    private static let localChangeSyncDelay: TimeInterval = 1.5
    private static let initialRetryDelay: TimeInterval = 5
    private static let maximumRetryDelay: TimeInterval = 60

    private static let schemaVersionField = "schemaVersion"
    private static let domainField = "domain"
    private static let payloadDataField = "payloadData"
    private static let updatedAtField = "updatedAt"

    private static let allDomains = Set(PlayerSyncDomain.allCases)

    private let progressStore: PlayerViewingProgressStore
    private let bookmarksStore: PlayerBookmarksStore
    private lazy var client = Client.live()
    private let bookmarkCache = NSCache<CKRecord.ID, CKRecord>()
    private(set) var polling = Polling()
    private var syncingDomains = Set<PlayerSyncDomain>()

    private let notificationCenter: NotificationCenter
    private let logRecordFailure: @MainActor (String) -> Void
    private let waitForSync: @MainActor (TimeInterval) async throws -> Void
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var needsRefreshOnActivation = false
    private var pendingDomains = Set<PlayerSyncDomain>()
    private var localChangeTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var activeRemoteRefreshTask: Task<Void, Never>?
    private var activeRemoteRefreshGeneration: UInt64 = 0
    private var isStarted = false
    private var retryAttempt = 0
    private var flushCompletionHandlers: [@MainActor () -> Void] = []

    init(
        progressStore: PlayerViewingProgressStore,
        bookmarksStore: PlayerBookmarksStore,
        client: Client? = nil,
        notificationCenter: NotificationCenter = .default,
        logRecordFailure: @escaping @MainActor (String) -> Void = { message in
            playerICloudSyncLogger.warning("\(message, privacy: .public)")
        },
        waitForSync: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.progressStore = progressStore
        self.bookmarksStore = bookmarksStore
        bookmarkCache.totalCostLimit = 16 * 1024 * 1024
        self.notificationCenter = notificationCenter
        self.logRecordFailure = logRecordFailure
        self.waitForSync = waitForSync
        if let client { self.client = client }
    }

    public func start() {
        guard !isStarted else { return }

        isStarted = true
        installLifecycleObservers()
        requestRemoteRefresh()
    }

    func playerBookmarksDidChange() {
        scheduleLocalSync(for: [.bookmarks])
    }

    func flushPendingPersistenceAndChanges(
        completion: (@MainActor () -> Void)? = nil
    ) async {
        await PlayerPersistenceUpdates.flush()
        flushPendingChanges(completion: completion)
    }

    func flushPendingChanges(completion: (@MainActor () -> Void)? = nil) {
        if let completion {
            flushCompletionHandlers.append(completion)
        }
        guard isStarted else {
            start()
            return
        }
        startPendingSync()
    }

    func scheduleLocalSync(for domains: Set<PlayerSyncDomain>) {
        guard !domains.isEmpty, isStarted, polling.interval != nil || syncTask != nil else { return }
        pendingDomains.formUnion(domains)
        guard syncTask == nil else { return }
        localChangeTask?.cancel()
        localChangeTask = delayedSync(after: Self.localChangeSyncDelay)
    }

    private func installLifecycleObservers() {
        lifecycleObservers.append(
            notificationCenter.addObserver(
                forName: didBecomeActiveNotificationName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.needsRefreshOnActivation || self.syncingDomains != Self.allDomains {
                        self.requestRemoteRefresh()
                    }
                    self.needsRefreshOnActivation = false
                }
            }
        )
        lifecycleObservers.append(
            notificationCenter.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncTask?.cancel()
                    self?.bookmarkCache.removeAllObjects()
                    self?.requestRemoteRefresh()
                }
            }
        )
        lifecycleObservers.append(
            notificationCenter.addObserver(
                forName: willResignActiveNotificationName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.needsRefreshOnActivation = true
                    self.cancelActiveRemoteRefresh()
                }
            }
        )
    }

    private var didBecomeActiveNotificationName: Notification.Name {
#if os(iOS) || os(visionOS) || os(tvOS)
        UIApplication.didBecomeActiveNotification
#elseif os(macOS)
        NSApplication.didBecomeActiveNotification
#endif
    }

    private var willResignActiveNotificationName: Notification.Name {
#if os(iOS) || os(visionOS) || os(tvOS)
        UIApplication.willResignActiveNotification
#elseif os(macOS)
        NSApplication.willResignActiveNotification
#endif
    }

    struct Polling {
        private static let initialInterval: TimeInterval = 60
        private static let maximumInterval: TimeInterval = 300
        private(set) var interval: TimeInterval? = initialInterval
        private var hasBaseline = false

        mutating func record(_ result: SyncResult, fullSync: Bool) {
            if result.pausePolling {
                interval = nil
                hasBaseline = false
            } else if result.didChange || !result.failedDomains.isEmpty || interval == nil {
                interval = Self.initialInterval
                hasBaseline = fullSync && result.failedDomains.isEmpty
            } else if fullSync {
                if hasBaseline, let interval {
                    self.interval = min(interval * 2, Self.maximumInterval)
                }
                hasBaseline = true
            }
        }
    }

    private func requestRemoteRefresh() {
        polling = Polling()
        cancelActiveRemoteRefresh()
        pendingDomains = Self.allDomains
        startPendingSync()
    }

    private var isApplicationActive: Bool {
#if os(iOS) || os(visionOS) || os(tvOS)
        UIApplication.shared.applicationState == .active
#elseif os(macOS)
        NSApplication.shared.isActive
#endif
    }

    private func scheduleActiveRemoteRefreshIfNeeded() {
        guard activeRemoteRefreshTask == nil, let interval = polling.interval,
              isApplicationActive else { return }

        let generation = activeRemoteRefreshGeneration
        activeRemoteRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(interval))
            } catch {
                return
            }

            guard !Task.isCancelled,
                  let self,
                  activeRemoteRefreshGeneration == generation else {
                return
            }
            activeRemoteRefreshTask = nil
            guard isApplicationActive else { return }
            pendingDomains.formUnion(Self.allDomains.subtracting(syncingDomains))
            if retryTask == nil { startPendingSync() }
        }
    }

    private func cancelActiveRemoteRefresh() {
        activeRemoteRefreshGeneration &+= 1
        activeRemoteRefreshTask?.cancel()
        activeRemoteRefreshTask = nil
    }

    private func delayedSync(after delay: TimeInterval) -> Task<Void, Never> {
        Task { [weak self, waitForSync] in
            do {
                try await waitForSync(delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.startPendingSync()
        }
    }

    private func startPendingSync() {
        guard syncTask == nil else { return }

        localChangeTask?.cancel()
        localChangeTask = nil
        retryTask?.cancel()
        retryTask = nil
        let domains = pendingDomains
        pendingDomains = []

        guard !domains.isEmpty else {
            completeFlushes()
            return
        }

        syncingDomains = domains
        if domains == Self.allDomains { cancelActiveRemoteRefresh() }
        syncTask = Task { [weak self] in
            guard let self else { return }
            let result = await syncDomains(domains)
            finishCurrentSync(result)
        }
    }

    private func finishCurrentSync(_ result: SyncResult) {
        syncTask = nil
        if pendingDomains != Self.allDomains {
            let previousInterval = polling.interval
            polling.record(result, fullSync: syncingDomains == Self.allDomains)
            if previousInterval != polling.interval { cancelActiveRemoteRefresh() }
            scheduleActiveRemoteRefreshIfNeeded()
        } else if result.didChange {
            polling = Polling()
        }
        syncingDomains.removeAll()

        let hasFollowUp = !pendingDomains.isEmpty
        pendingDomains.formUnion(result.failedDomains)
        if result.failedDomains.isEmpty { retryAttempt = 0 }
        if hasFollowUp {
            startPendingSync()
        } else if !result.failedDomains.isEmpty {
            retryTask = delayedSync(after: nextRetryDelay())
        } else {
            completeFlushes()
        }
    }

    private func nextRetryDelay() -> TimeInterval {
        let multiplier = pow(2, Double(retryAttempt))
        let delay = min(Self.initialRetryDelay * multiplier, Self.maximumRetryDelay)
        retryAttempt += 1
        return delay
    }

    private func completeFlushes() {
        let handlers = flushCompletionHandlers
        flushCompletionHandlers = []
        handlers.forEach { $0() }
    }

    typealias RecordResults = [CKRecord.ID: Result<CKRecord, Error>]

    private struct BatchFailure: Error {
        let cause: Error
    }

    struct Client {
        let accountStatus: @MainActor () async throws -> CKAccountStatus
        let fetch: @MainActor ([CKRecord.ID]) async throws -> RecordResults
        let save: @MainActor ([CKRecord]) async throws -> RecordResults
        var unchanged: (@MainActor ([CKRecord]) async throws -> Set<CKRecord.ID>)?
        var metadata: (@MainActor ([CKRecord.ID]) async throws -> RecordResults)?

        @MainActor
        static func live() -> Self {
            let container = CKContainer(identifier: PlayerICloudSync.containerIdentifier)
            let database = container.privateCloudDatabase
            return Self(
                accountStatus: { try await container.accountStatus() },
                fetch: { try await database.records(for: $0) },
                save: { records in
                    try await database.modifyRecords(
                        saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false
                    ).saveResults
                },
                unchanged: { cached in
                    let versions = try await database.records(for: cached.map(\.recordID), desiredKeys: [])
                    return Set(cached.compactMap { previous in
                        guard let tag = previous.recordChangeTag,
                              case .success(let current) = versions[previous.recordID],
                              current.recordID == previous.recordID, current.recordChangeTag == tag else { return nil }
                        return previous.recordID
                    })
                },
                metadata: { try await database.records(for: $0, desiredKeys: []) }
            )
        }
    }

    struct SyncResult {
        var failedDomains = Set<PlayerSyncDomain>()
        var didChange = false
        var pausePolling = false
    }

    func syncDomains(_ domains: Set<PlayerSyncDomain>) async -> SyncResult {
        guard !domains.isEmpty else { return SyncResult() }
        var result = SyncResult()
        if domains.contains(.bookmarks) {
            do {
                try await bookmarksStore.prepareForSync()
            } catch {
                guard !Task.isCancelled else { return SyncResult() }
                result.failedDomains.insert(.bookmarks)
                logRecordFailure("Failed to load local bookmarks (\((error as NSError).code))")
            }
        }
        guard !Task.isCancelled else { return SyncResult() }
        do {
            let status = try await client.accountStatus()
            guard status == .available else {
                logUnavailableAccountStatus(status)
                let pause = status == .noAccount || status == .restricted
                return SyncResult(failedDomains: pause ? [] : domains, pausePolling: pause)
            }
        } catch {
            playerICloudSyncLogger.warning("CloudKit account check failed: \(error.localizedDescription, privacy: .public)")
            return SyncResult(failedDomains: domains)
        }

        let requested = PlayerSyncDomain.allCases.filter { domains.contains($0) && !result.failedDomains.contains($0) }
        guard !requested.isEmpty else { return result }
        let ids = requested.map(recordID(for:))
        // A completed split always has child zero, even if publication of its root failed.
        let probeID = Self.firstBookmarkChildID
        let needsProbe = requested.contains(.bookmarks) && bookmarkCache.object(forKey: probeID) == nil
        let fetched = await batchResults(needsProbe ? ids + [probeID] : ids, id: \.self, operation: client.fetch)
        guard !Task.isCancelled else { return SyncResult() }
        let discovery = needsProbe ? BookmarkDiscovery(fetched[probeID]) : .cached
        if let first = discovery.record, first.recordID == probeID { cacheBookmark(first) }

        func fail(_ domain: PlayerSyncDomain, operation: String, response: Result<CKRecord, Error>?) {
            result.failedDomains.insert(domain)
            let reason: String
            if case .failure(let error) = response {
                let cause = ((error as? BatchFailure)?.cause ?? error) as NSError
                reason = "\(cause.domain) code \(cause.code)"
            } else {
                reason = "missing result"
            }
            logRecordFailure("CloudKit \(operation) failed for \(domain.logLabel) (\(reason))")
        }

        var snapshots: [(PlayerSyncDomain, CKRecord?)] = []
        for (domain, id) in zip(requested, ids) {
            let response = fetched[id]
            switch response {
            case .success(let record):
                snapshots.append((domain, record))
            case .failure(let error) where (error as? CKError)?.code == .unknownItem:
                snapshots.append((domain, nil))
            default:
                fail(domain, operation: "fetch", response: response)
            }
        }

        var tree: BookmarkTree?
        for attempt in 0...1 {
            var uploads: [(domain: PlayerSyncDomain, record: CKRecord)] = []
            for (domain, existing) in snapshots {
                guard !Task.isCancelled else { return result }
                do {
                    if domain == .bookmarks, let root = existing, isPublishedTree(root) {
                        tree = BookmarkTree(root: root, firstChild: attempt == 0 ? discovery.record : nil)
                        continue
                    }
                    guard let merge = try await mergeRecord(existing, for: domain, discovery: discovery) else { continue }
                    if merge.didChangeLocalValue { result.didChange = true }
                    if domain == .bookmarks, let prepared = try await prepareSplit(existing, discovery: discovery) {
                        tree = prepared
                        continue
                    }
                    guard existing == nil || merge.shouldMirrorLocalValue,
                          let record = try await cloudRecord(for: domain, replacing: existing) else { continue }
                    if domain == .bookmarks,
                       let data = record[Self.payloadDataField] as? Data, data.count > Partitions.payloadLimit {
                        tree = BookmarkTree(root: record)
                    } else {
                        uploads.append((domain, record))
                    }
                } catch {
                    if !Task.isCancelled { fail(domain, operation: "prepare", response: .failure(error)) }
                }
            }
            guard !uploads.isEmpty else { break }
            result.didChange = true
            let saved = await batchResults(uploads.map(\.record), id: \.recordID, operation: client.save)
            guard !Task.isCancelled else { return result }
            snapshots.removeAll(keepingCapacity: true)
            for (domain, record) in uploads {
                let response = saved[record.recordID]
                if case .success = response { continue }
                if domain == .bookmarks, case .failure(let error) = response,
                   (error as? CKError)?.code == .limitExceeded,
                   let payload = record[Self.payloadDataField] as? Data,
                   let records = try? await Partitions.decode(payload, at: Partitions.root),
                   Partitions.canSplit(records) {
                    tree = BookmarkTree(root: record)
                } else if attempt == 0, case .failure(let error) = response,
                   let conflict = error as? CKError, conflict.code == .serverRecordChanged,
                   let server = conflict.serverRecord {
                    snapshots.append((domain, server))
                } else {
                    fail(domain, operation: attempt == 0 ? "save" : "save retry", response: response)
                }
            }
            if snapshots.isEmpty { break }
        }

        if let tree, !Task.isCancelled {
            do {
                try await syncBookmarkTree(tree, didChange: &result.didChange)
            } catch {
                if !Task.isCancelled {
                    fail(.bookmarks, operation: "partition sync", response: .failure(error))
                }
            }
        }
        return result
    }

    private func batchResults<Item>(
        _ items: [Item],
        id: (Item) -> CKRecord.ID,
        operation: @MainActor ([Item]) async throws -> RecordResults
    ) async -> RecordResults {
        guard !Task.isCancelled else { return [:] }
        var results: RecordResults
        do {
            results = try await operation(items)
        } catch {
            let ids = items.map(id)
            if let partial = (error as? CKError)?.partialErrorsByItemID {
                results = Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                    partial[id].map { (id, .failure($0)) }
                })
            } else {
                let isBatchFailure = ids.count > 1 && (error as? CKError)?.code != .limitExceeded
                let failure: Error = isBatchFailure ? BatchFailure(cause: error) : error
                results = Dictionary(uniqueKeysWithValues: ids.map { ($0, .failure(failure)) })
            }
        }

        guard !Task.isCancelled else { return [:] }
        guard items.count > 1 else { return results }
        let oversized = items.filter { item in
            guard case .failure(let error) = results[id(item)] else { return false }
            return (error as? CKError)?.code == .limitExceeded
        }
        guard !oversized.isEmpty else { return results }
        let middle = oversized.count / 2
        for half in [oversized.prefix(middle), oversized.dropFirst(middle)] where !half.isEmpty {
            let retried = await batchResults(Array(half), id: id, operation: operation)
            for item in half {
                let key = id(item)
                results[key] = retried[key]
            }
        }
        return results
    }

    private func payload(_ record: CKRecord, for domain: PlayerSyncDomain, id: CKRecord.ID, version: Int) -> Data? {
        guard record.recordType == Self.recordType,
              record.recordID == id,
              record[Self.schemaVersionField] as? Int == version,
              record[Self.domainField] as? String == domain.key,
              record[Self.updatedAtField] is Date else { return nil }
        return record[Self.payloadDataField] as? Data
    }

    private func mergeRecord(
        _ record: CKRecord?,
        for domain: PlayerSyncDomain,
        discovery: BookmarkDiscovery
    ) async throws -> PlayerSyncMergeResult? {
        let data = record.flatMap { payload($0, for: domain, id: recordID(for: domain), version: Self.schemaVersion) }
        if record != nil, data == nil {
            playerICloudSyncLogger.warning("Skipping incompatible \(domain.logLabel, privacy: .public) CloudKit record")
            return nil
        }

        switch domain {
        case .viewingProgress:
            return try await progressStore.mergeCloudProgressData(data)
        case .continueViewingState:
            return try await progressStore.mergeCloudContinueViewingStateData(data)
        case .bookmarks:
            guard let data else { return .ignored }
            do {
                let partial = discovery.mayHaveChildren || data.count > Partitions.payloadLimit
                return try await bookmarksStore.mergeCloudBookmarksData(data, preservingUnseen: partial)
            } catch is DecodingError {
                playerICloudSyncLogger.warning("Skipping undecodable bookmark record")
                return nil
            }
        }
    }

    private func cloudRecord(
        for domain: PlayerSyncDomain,
        replacing existingRecord: CKRecord?
    ) async throws -> CKRecord? {
        let remote = existingRecord?[Self.payloadDataField] as? Data
        let payload: Data?
        switch domain {
        case .viewingProgress:
            payload = try await progressStore.cloudProgressData(ifDifferentFrom: remote)
        case .continueViewingState:
            payload = try await progressStore.cloudContinueViewingStateData(ifDifferentFrom: remote)
        case .bookmarks:
            payload = try await bookmarksStore.cloudBookmarksData(ifDifferentFrom: remote)
        }
        guard let payload else { return nil }
        let record = existingRecord ?? CKRecord(
            recordType: Self.recordType,
            recordID: recordID(for: domain)
        )
        return setPayload(payload, on: record, for: domain, version: Self.schemaVersion)
    }

    private func setPayload(_ payload: Data, on record: CKRecord, for domain: PlayerSyncDomain, version: Int) -> CKRecord {
        record[Self.schemaVersionField] = NSNumber(value: version)
        record[Self.domainField] = domain.key as NSString
        record[Self.payloadDataField] = payload as NSData
        record[Self.updatedAtField] = Date() as NSDate
        return record
    }

    private func recordID(for domain: PlayerSyncDomain) -> CKRecord.ID {
        CKRecord.ID(recordName: domain.cloudKitRecordName)
    }

    private func logUnavailableAccountStatus(_ status: CKAccountStatus) {
        switch status {
        case .available:
            break
        case .couldNotDetermine:
            playerICloudSyncLogger.info("Skipping CloudKit sync because account status could not be determined")
        case .noAccount:
            playerICloudSyncLogger.info("Skipping CloudKit sync because no iCloud account is available")
        case .restricted:
            playerICloudSyncLogger.info("Skipping CloudKit sync because the iCloud account is restricted")
        case .temporarilyUnavailable:
            playerICloudSyncLogger.info("Skipping CloudKit sync because the iCloud account is temporarily unavailable")
        @unknown default:
            playerICloudSyncLogger.info("Skipping CloudKit sync because the iCloud account status is unknown")
        }
    }

    isolated deinit {
        lifecycleObservers.forEach(notificationCenter.removeObserver)
        localChangeTask?.cancel()
        retryTask?.cancel()
        activeRemoteRefreshTask?.cancel()
        syncTask?.cancel()
    }
}

private extension PlayerICloudSync {
    typealias Partitions = BookmarkPartitions
    static let firstBookmarkChildID = CKRecord.ID(recordName: Partitions.name(for: "0"))

    enum BookmarkDiscovery {
        case absent
        case cached
        case fetched(CKRecord)
        case failed(Error)

        init(_ response: Result<CKRecord, Error>?) {
            switch response {
            case .success(let child): self = .fetched(child)
            case .failure(let error) where (error as? CKError)?.code == .unknownItem: self = .absent
            case .failure(let error): self = .failed(error)
            case nil: self = .failed(Partitions.Failure.invalidPartition)
            }
        }

        var record: CKRecord? {
            if case .fetched(let child) = self { return child }
            return nil
        }

        var mayHaveChildren: Bool {
            if case .absent = self { return false }
            return true
        }
    }

    struct BookmarkTree {
        var contents = Partitions()
        var records = [String: CKRecord]()
        var uncheckedLeaves = Set<String>()
        var hasIncompleteSplit = false

        init(root: CKRecord?, firstChild: CKRecord? = nil) {
            records[Partitions.root] = root
            records["0"] = firstChild
        }
    }

    func isPublishedTree(_ root: CKRecord) -> Bool {
        payload(root, for: .bookmarks, id: recordID(for: .bookmarks), version: Partitions.schemaVersion) == Partitions.branch
    }

    func prepareSplit(_ root: CKRecord?, discovery: BookmarkDiscovery) async throws -> BookmarkTree? {
        let oversized = ((root?[Self.payloadDataField] as? Data)?.count ?? 0) > Partitions.payloadLimit
        guard oversized || discovery.mayHaveChildren else { return nil }
        let tree = BookmarkTree(root: root, firstChild: discovery.record)
        if oversized { return tree }
        if case .failed(let error) = discovery { throw error }
        return try await recoverSplit(Partitions.root, in: tree)
    }

    func recoverSplit(_ prefix: String, in tree: BookmarkTree) async throws -> BookmarkTree? {
        var recovered = tree
        do {
            try await expand([prefix], fillingMissing: false, tree: &recovered)
            return recovered
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    struct SplitRequired: Error {
        let prefix: String
    }

    func syncBookmarkTree(_ initial: BookmarkTree, didChange: inout Bool) async throws {
        var tree = initial
        var splits = Set<String>()
        var retriedConflict = false
        while true {
            do {
                return try await reconcileBookmarks(&tree, forcing: splits, didChange: &didChange)
            } catch let error as CKError where error.code == .serverRecordChanged && !retriedConflict {
                retriedConflict = true
            } catch let failure as SplitRequired {
                guard splits.insert(failure.prefix).inserted else { throw Partitions.Failure.indivisibleRecord }
            }
            let id = recordID(for: .bookmarks)
            let fetched = await batchResults([id], id: \.self, operation: client.fetch)
            guard let response = fetched[id] else { throw Partitions.Failure.invalidPartition }
            let previousRoot = tree.records[Partitions.root]
            if case .failure(let error) = response, (error as? CKError)?.code == .unknownItem,
               previousRoot?.recordChangeTag == nil {
                tree = BookmarkTree(root: previousRoot)
            } else {
                let root = try response.get()
                if !isPublishedTree(root) {
                    guard let merge = try await mergeRecord(root, for: .bookmarks, discovery: .cached) else {
                        throw Partitions.Failure.invalidPartition
                    }
                    didChange = didChange || merge.didChangeLocalValue
                }
                tree = BookmarkTree(root: root)
            }
        }
    }

    func reconcileBookmarks(
        _ tree: inout BookmarkTree, forcing splits: Set<String>, didChange: inout Bool
    ) async throws {
        let root = tree.records[Partitions.root]
        let legacy = root.flatMap { payload($0, for: .bookmarks, id: recordID(for: .bookmarks), version: Self.schemaVersion) }
        if let legacy {
            tree.contents.leaves[Partitions.root] = try await Partitions.decode(legacy, at: Partitions.root)
        }
        if tree.contents.branches.isEmpty {
            try await expand([Partitions.root], fillingMissing: root == nil || legacy != nil, tree: &tree)
        }
        while true {
            do {
                try await discoverSplits(in: &tree)
            } catch {
                let merge = try await bookmarksStore.mergeReadablePartitions(tree.contents)
                didChange = didChange || merge.didChangeLocalValue
                throw error
            }
            let plan = try await bookmarksStore.partitionPlan(
                tree.contents, forcing: splits, preservingUnseen: tree.hasIncompleteSplit
            )
            didChange = didChange || plan.didChange
            if !plan.splits.isEmpty {
                try await expand(plan.splits, fillingMissing: true, tree: &tree)
                continue
            }
            let pending = tree.contents.branches.filter { tree.records[$0]?[Self.payloadDataField] as? Data != Partitions.branch }
            if !plan.uploads.isEmpty || !pending.isEmpty { didChange = true }
            // A new intermediate node has no prior leaf through which to discover its children.
            let newParents = pending.filter { !$0.isEmpty && tree.records[$0] == nil }
            let intents = Dictionary(uniqueKeysWithValues: newParents.map { ($0, Partitions.staging) })
            try await writeBookmarks(intents, updating: &tree.records)
            try await writeBookmarks(plan.uploads, updating: &tree.records)
            // Keep each prior leaf readable until every child has been committed.
            for (_, branches) in Dictionary(grouping: pending, by: \.count).sorted(by: { $0.key > $1.key }) {
                let markers = Dictionary(uniqueKeysWithValues: branches.map { ($0, Partitions.branch) })
                try await writeBookmarks(markers, updating: &tree.records)
            }
            return
        }
    }

    func discoverSplits(in tree: inout BookmarkTree) async throws {
        // A leaf's change tag does not change when only its descendants have been saved.
        while !tree.uncheckedLeaves.isEmpty {
            let leaves = tree.uncheckedLeaves.sorted()
            tree.uncheckedLeaves.removeAll(keepingCapacity: true)
            for start in stride(from: 0, to: leaves.count, by: 128) {
                let batch = leaves[start...].prefix(128)
                let ids = batch.map { CKRecord.ID(recordName: Partitions.name(for: $0 + "0")) }
                let metadata = await batchResults(ids, id: \.self, operation: client.metadata ?? client.fetch)
                for (prefix, id) in zip(batch, ids) {
                    guard let response = metadata[id] else { throw Partitions.Failure.invalidPartition }
                    if case .failure(let error) = response, (error as? CKError)?.code == .unknownItem { continue }
                    guard try response.get().recordID == id else { throw Partitions.Failure.invalidPartition }
                    if let recovered = try await recoverSplit(prefix, in: tree) {
                        tree = recovered
                    } else {
                        tree.hasIncompleteSplit = true
                    }
                }
            }
        }
    }

    func expand(_ prefixes: Set<String>, fillingMissing: Bool, tree: inout BookmarkTree) async throws {
        var frontier = prefixes
        var writable = fillingMissing ? prefixes : []
        while !frontier.isEmpty {
            tree.contents.branches.formUnion(frontier)
            let children = try frontier.sorted().flatMap(Partitions.children)
            frontier.removeAll()
            for start in stride(from: 0, to: children.count, by: 128) {
                let batch = children[start...].prefix(128)
                let ids = batch.map { CKRecord.ID(recordName: Partitions.name(for: $0)) }
                let fetched = await fetchBookmarks(ids, firstChild: tree.records["0"])
                for (prefix, id) in zip(batch, ids) {
                    guard let response = fetched[id] else { throw Partitions.Failure.invalidPartition }
                    if case .failure(let error) = response, (error as? CKError)?.code == .unknownItem,
                       writable.contains(String(prefix.dropLast())) {
                        continue
                    }
                    let record = try response.get()
                    guard let data = payload(record, for: .bookmarks, id: id, version: Partitions.schemaVersion) else {
                        throw Partitions.Failure.invalidPartition
                    }
                    tree.records[prefix] = record
                    if data == Partitions.branch || data == Partitions.staging {
                        if data == Partitions.staging, writable.contains(String(prefix.dropLast())) { writable.insert(prefix) }
                        frontier.insert(prefix)
                    } else {
                        tree.contents.leaves[prefix] = try await Partitions.decode(data, at: prefix)
                        if Partitions.canHaveChildren(prefix) { tree.uncheckedLeaves.insert(prefix) }
                    }
                }
            }
        }
    }

    func fetchBookmarks(_ ids: [CKRecord.ID], firstChild: CKRecord?) async -> RecordResults {
        var results = RecordResults()
        if let firstChild, ids.contains(Self.firstBookmarkChildID) {
            results[Self.firstBookmarkChildID] = .success(firstChild)
        }
        let cached = ids.compactMap { results[$0] == nil ? bookmarkCache.object(forKey: $0) : nil }
        if let unchanged = client.unchanged, !cached.isEmpty,
           let matches = try? await unchanged(cached), !Task.isCancelled {
            for record in cached where matches.contains(record.recordID) {
                results[record.recordID] = .success(record)
            }
        }
        let missing = ids.filter { results[$0] == nil }
        for start in stride(from: 0, to: missing.count, by: 8) {
            let batch = Array(missing[start...].prefix(8))
            let fetched = await batchResults(batch, id: \.self, operation: client.fetch)
            for id in batch {
                results[id] = fetched[id]
                if case .success(let record) = fetched[id] { cacheBookmark(record) }
            }
        }
        return results
    }

    func cacheBookmark(_ record: CKRecord) {
        guard !Task.isCancelled, client.unchanged != nil,
              let data = record[Self.payloadDataField] as? Data else { return }
        bookmarkCache.setObject(record, forKey: record.recordID, cost: data.count)
    }

    func writeBookmarks(_ changes: [String: Data], updating versions: inout [String: CKRecord]) async throws {
        let ordered = changes.sorted { $0.key < $1.key }
        for start in stride(from: 0, to: ordered.count, by: 8) {
            let batch = ordered[start...].prefix(8)
            let records = batch.map { prefix, data in
                let id = CKRecord.ID(recordName: Partitions.name(for: prefix))
                let record = versions[prefix]?.copy() as? CKRecord ?? CKRecord(recordType: Self.recordType, recordID: id)
                return setPayload(data, on: record, for: .bookmarks, version: Partitions.schemaVersion)
            }
            let saved = await batchResults(records, id: \.recordID, operation: client.save)
            for ((prefix, data), record) in zip(batch, records) {
                guard let response = saved[record.recordID] else { throw Partitions.Failure.invalidPartition }
                if case .failure(let error) = response, (error as? CKError)?.code == .limitExceeded,
                   data != Partitions.branch, data != Partitions.staging {
                    throw SplitRequired(prefix: prefix)
                }
                let committed = try response.get()
                guard committed.recordID == record.recordID else { throw Partitions.Failure.invalidPartition }
                versions[prefix] = committed
                cacheBookmark(committed)
            }
        }
    }
}

private extension CKError {

    var serverRecord: CKRecord? {
        userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord
    }
}
#endif
