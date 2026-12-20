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
final class PlayerBackgroundSyncCoordinator {
    typealias Completion = @MainActor @Sendable () -> Void

    private var currentTask: (id: UUID, end: () -> Void)?
    private var backgroundObserver: NotificationCenter.ObservationToken?

    func observeBackgrounding(in application: UIApplication) {
        guard backgroundObserver == nil else { return }
        backgroundObserver = NotificationCenter.default.addObserver(
            of: application,
            for: .didEnterBackground
        ) { [weak self] _ in
            self?.flush(in: application)
        }
    }

    func flush(in application: UIApplication) {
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

    func flush(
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
final class PlayerICloudSync {

    static let shared = PlayerICloudSync(progressStore: .shared, bookmarksStore: .shared)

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
        self.notificationCenter = notificationCenter
        self.logRecordFailure = logRecordFailure
        self.waitForSync = waitForSync
        if let client { self.client = client }
    }

    func start() {
        guard !isStarted else { return }

        isStarted = true
        installLifecycleObservers()
        Task { [bookmarksStore] in
            await bookmarksStore.prepareSharedSnapshot()
        }
        requestRemoteRefresh()
    }

    func playerProgressDidChange() {
        scheduleLocalSync(for: .viewingProgress)
    }

    func playerContinueViewingStateDidChange() {
        scheduleLocalSync(for: .continueViewingState)
    }

    func playerBookmarksDidChange() {
        scheduleLocalSync(for: .bookmarks)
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

    private func scheduleLocalSync(for domain: PlayerSyncDomain) {
        guard isStarted, polling.interval != nil || syncTask != nil else { return }
        pendingDomains.insert(domain)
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
                }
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

        let requested = PlayerSyncDomain.allCases.filter(domains.contains)
        let ids = requested.map(recordID(for:))
        let fetched = await batchResults(ids, id: \.self, operation: client.fetch)
        var result = SyncResult()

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

        var snapshots: [(domain: PlayerSyncDomain, record: CKRecord?)] = []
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

        for attempt in 0...1 {
            var candidates: [(domain: PlayerSyncDomain, record: CKRecord?)] = []
            for snapshot in snapshots {
                let merge = await mergeRecord(snapshot.record, for: snapshot.domain)
                if merge.didChangeLocalValue { result.didChange = true }
                if snapshot.record == nil || merge.shouldMirrorLocalValue { candidates.append(snapshot) }
            }
            var uploads: [(domain: PlayerSyncDomain, record: CKRecord)] = []
            for candidate in candidates {
                if let record = await cloudRecord(for: candidate.domain, replacing: candidate.record) {
                    uploads.append((candidate.domain, record))
                }
            }
            guard !uploads.isEmpty else { break }
            result.didChange = true
            let saved = await batchResults(uploads.map(\.record), id: \.recordID, operation: client.save)
            snapshots.removeAll(keepingCapacity: true)
            for (domain, record) in uploads {
                let response = saved[record.recordID]
                if case .success = response { continue }
                if attempt == 0, case .failure(let error) = response,
                   let conflict = error as? CKError, conflict.code == .serverRecordChanged,
                   let server = conflict.serverRecord {
                    snapshots.append((domain, server))
                } else {
                    fail(domain, operation: attempt == 0 ? "save" : "save retry", response: response)
                }
            }
            if snapshots.isEmpty { break }
        }

        return result
    }

    private func batchResults<Item>(
        _ items: [Item],
        id: (Item) -> CKRecord.ID,
        operation: @MainActor ([Item]) async throws -> RecordResults
    ) async -> RecordResults {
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

    private func mergeRecord(
        _ record: CKRecord?,
        for domain: PlayerSyncDomain
    ) async -> PlayerSyncMergeResult {
        let data = record?[Self.payloadDataField] as? Data
        if let record {
            guard record.recordType == Self.recordType,
                  record.recordID == recordID(for: domain),
                  record[Self.schemaVersionField] as? Int == Self.schemaVersion,
                  record[Self.domainField] as? String == domain.key,
                  record[Self.updatedAtField] is Date,
                  data != nil else {
                playerICloudSyncLogger.warning(
                    "Skipping incompatible \(domain.logLabel, privacy: .public) CloudKit record"
                )
                return .ignored
            }
        }

        switch domain {
        case .viewingProgress:
            return await progressStore.mergeSyncedProgressData(data)
        case .continueViewingState:
            return await progressStore.mergeSyncedContinueViewingStateData(data)
        case .bookmarks:
            return await bookmarksStore.mergeSyncedBookmarksData(data)
        }
    }

    private func cloudRecord(
        for domain: PlayerSyncDomain,
        replacing existingRecord: CKRecord?
    ) async -> CKRecord? {
        let remote = existingRecord?[Self.payloadDataField] as? Data
        let payload: Data?
        switch domain {
        case .viewingProgress:
            payload = await progressStore.syncedProgressData(ifDifferentFrom: remote)
        case .continueViewingState:
            payload = await progressStore.syncedContinueViewingStateData(ifDifferentFrom: remote)
        case .bookmarks:
            payload = await bookmarksStore.syncedBookmarksData(ifDifferentFrom: remote)
        }
        guard let payload else { return nil }
        let record = existingRecord ?? CKRecord(
            recordType: Self.recordType,
            recordID: recordID(for: domain)
        )
        record[Self.schemaVersionField] = NSNumber(value: Self.schemaVersion)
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

private extension CKError {

    var serverRecord: CKRecord? {
        userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord
    }
}
#endif
