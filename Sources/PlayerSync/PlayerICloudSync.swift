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

@MainActor
public final class PlayerICloudSync {

    public static let shared = PlayerICloudSync(progressStore: .shared, bookmarksStore: .shared)

    private static let localChangeSyncDelay: TimeInterval = 1.5
    private static let initialRetryDelay: TimeInterval = 5
    private static let maximumRetryDelay: TimeInterval = 60

    private static let allDomains = Set(PlayerSyncDomain.allCases)

    private let engine: PlayerCloudSyncEngine
    private(set) var polling = Polling()
    private var syncingDomains = Set<PlayerSyncDomain>()

    private let notificationCenter: NotificationCenter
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
        client: PlayerCloudRecords.Client? = nil,
        notificationCenter: NotificationCenter = .default,
        logRecordFailure: @escaping @MainActor (String) -> Void = { message in
            playerICloudSyncLogger.warning("\(message, privacy: .public)")
        },
        waitForSync: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        engine = PlayerCloudSyncEngine(
            progressStore: progressStore, bookmarksStore: bookmarksStore,
            client: client, logRecordFailure: logRecordFailure
        )
        self.notificationCenter = notificationCenter
        self.waitForSync = waitForSync
    }

    public func start() {
        guard !isStarted else { return }

        isStarted = true
        let schedule: PlayerStoreChanges.Handler = { [weak self] in self?.scheduleLocalSync(for: $0) }
        engine.progressStore.localChanges.onCommit = schedule
        engine.bookmarksStore.localChanges.onCommit = schedule
        installLifecycleObservers()
        requestRemoteRefresh()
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
                    self?.engine.resetCache()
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

        mutating func record(_ result: PlayerCloudSyncEngine.SyncResult, fullSync: Bool) {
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

    private func finishCurrentSync(_ result: PlayerCloudSyncEngine.SyncResult) {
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

    func syncDomains(_ domains: Set<PlayerSyncDomain>) async -> PlayerCloudSyncEngine.SyncResult {
        await engine.syncDomains(domains)
    }

    isolated deinit {
        lifecycleObservers.forEach(notificationCenter.removeObserver)
        localChangeTask?.cancel()
        retryTask?.cancel()
        activeRemoteRefreshTask?.cancel()
        syncTask?.cancel()
    }
}
#endif
