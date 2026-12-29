// ∅ 2026 lil org

import Foundation

@MainActor
public enum PlayerPersistenceUpdates {
    public typealias Operation = @MainActor @Sendable () async -> Void

    private struct PendingUpdate {
        let id: UUID
        let task: Task<Void, Never>
    }

    private static var pendingUpdate: PendingUpdate?

    public static func enqueue(_ operation: @escaping Operation) {
        let previousTask = pendingUpdate?.task
        let updateID = UUID()
        let task = Task { @MainActor in
            await previousTask?.value
            await operation()
            guard pendingUpdate?.id == updateID else { return }
            pendingUpdate = nil
        }
        pendingUpdate = PendingUpdate(id: updateID, task: task)
    }

    public static func flush() async {
        while let update = pendingUpdate {
            await update.task.value
            if pendingUpdate?.id == update.id {
                pendingUpdate = nil
            }
        }
    }
}

@MainActor
public final class PlayerPresentationRequestGate {

    public init() {}

    public typealias PresentationOperation = @MainActor () -> Void

    @MainActor
    public final class Request: Hashable {
        fileprivate enum Phase {
            case preparing, ready, presented, cancelled
        }

        fileprivate var phase = Phase.preparing
        private var updates = [PlayerPersistenceUpdates.Operation]()

        fileprivate init() {}

        public var isPresented: Bool { phase == .presented }

        public nonisolated static func == (lhs: Request, rhs: Request) -> Bool {
            lhs === rhs
        }

        public nonisolated func hash(into hasher: inout Hasher) {
            hasher.combine(ObjectIdentifier(self))
        }

        fileprivate func stage(_ opening: @escaping PlayerPersistenceUpdates.Operation) {
            phase = .ready
            updates.insert(opening, at: 0)
        }

        public func enqueueWhenPresented(_ update: @escaping PlayerPersistenceUpdates.Operation) {
            switch phase {
            case .preparing, .ready: updates.append(update)
            case .presented: PlayerPersistenceUpdates.enqueue(update)
            case .cancelled: break
            }
        }

        public func didPresent() {
            guard phase == .ready else { return }
            phase = .presented
            updates.forEach(PlayerPersistenceUpdates.enqueue)
            updates.removeAll()
        }

        public func cancel() {
            guard !isPresented else { return }
            phase = .cancelled
            updates.removeAll()
        }
    }

    private struct Suspension: Equatable {
        let id: UUID
        let request: Request
    }

    private struct DeferredPresentation {
        let present: PresentationOperation
        let persist: PlayerPersistenceUpdates.Operation
        let discard: PresentationOperation
    }

    private var current: Request?
    private var suspension: Suspension?
    private var deferred: DeferredPresentation?

    public func begin() -> Request {
        cancel()
        let request = Request()
        current = request
        return request
    }

    public func isPending(_ request: Request) -> Bool {
        current === request && request.phase == .preparing
    }

    public var isAwaitingPresentation: Bool {
        current?.phase == .ready
    }

    public func cancelPendingPreparation() {
        if current?.phase == .preparing { cancel() }
    }

    public func cancel() {
        current?.cancel()
        current = nil
        suspension = nil
        let discarded = deferred
        deferred = nil
        discarded?.discard()
    }

    public func resolutionForPendingRequest(
        onRequestCancelled: @escaping PresentationOperation = {}
    ) -> (@MainActor (Bool) -> Void)? {
        guard let current, isPending(current) else { return nil }
        let suspension = Suspension(id: UUID(), request: current)
        self.suspension = suspension
        return { [weak self] didComplete in
            guard let self, self.suspension == suspension, self.isPending(current) else { return }
            self.suspension = nil
            let deferred = self.deferred
            self.deferred = nil
            if didComplete {
                self.cancel()
                onRequestCancelled()
                deferred?.discard()
            } else if let deferred {
                current.stage(deferred.persist)
                deferred.present()
            }
        }
    }

    @discardableResult
    public func stage(
        _ request: Request,
        present: @escaping PresentationOperation,
        persist: @escaping PlayerPersistenceUpdates.Operation,
        discard: @escaping PresentationOperation = {}
    ) -> Bool {
        guard isPending(request), deferred == nil else { return false }
        if suspension != nil {
            deferred = DeferredPresentation(present: present, persist: persist, discard: discard)
        } else {
            request.stage(persist)
            present()
        }
        return true
    }
}

public nonisolated protocol PlayerViewingSessionTracking: Sendable {
    func prepareRestartUpdate(collectionId: String?) async -> PlayerContinueViewingUpdate?
    func beginRestart(update: PlayerContinueViewingUpdate?, firstTokenIndex: Int) async
    func markViewed(_ progress: PlayerViewingProgress) async
}

@MainActor
public extension PlayerViewingSessionTracking {
    func prepareViewingUpdate(_ position: PlayerViewingPosition) -> PlayerPersistenceUpdates.Operation {
        let progress = position.recorded(at: PlayerSyncLogicalClock.next(for: .viewingProgress))
        return { await self.markViewed(progress) }
    }

    func enqueueViewed(_ position: PlayerViewingPosition?) {
        guard let position else { return }
        PlayerPersistenceUpdates.enqueue(prepareViewingUpdate(position))
    }
}

public actor PlayerViewingSessionTracker: PlayerViewingSessionTracking {

    private struct Restart {
        let update: PlayerContinueViewingUpdate
        let firstTokenIndex: Int
        var removedAt: Date?
    }

    private let progressStore: PlayerViewingProgressStore
    private let continueViewingCollectionId: String?
    private var restart: Restart?

    public init(
        continueViewingCollectionId: String?,
        progressStore: PlayerViewingProgressStore = .shared
    ) {
        self.continueViewingCollectionId = continueViewingCollectionId
        self.progressStore = progressStore
    }

    public func markViewed(_ incoming: PlayerViewingProgress) async {
        var progress = incoming
        if let restart, restart.update.collectionId == incoming.collectionId {
            if let removedAt = restart.removedAt, incoming.updatedAt <= removedAt,
               PlayerSyncTimestampPolicy.isPlausible(removedAt, relativeTo: PlayerSyncTimestampPolicy.currentDate) {
                progress = incoming.position.recorded(
                    at: Date(timeIntervalSinceReferenceDate: removedAt.timeIntervalSinceReferenceDate.nextUp)
                )
            }
            if progress.tokenIndex == restart.firstTokenIndex {
                if restart.removedAt == nil {
                    await saveRestart(restart.update, page: progress)
                } else {
                    await progressStore.save(progress)
                }
                return
            }
        }
        restart = nil
        await progressStore.markViewed(progress, expectedCollectionId: continueViewingCollectionId)
    }

    public func prepareRestartUpdate(collectionId: String?) async -> PlayerContinueViewingUpdate? {
        guard let collectionId, !collectionId.isEmpty else { return nil }
        await PlayerPersistenceUpdates.flush()
        return await progressStore.prepareContinueViewingUpdate(
            collectionId: collectionId,
            isRemoved: true
        ) ?? PlayerContinueViewingUpdate(
            collectionId: collectionId,
            updatedAt: PlayerSyncLogicalClock.next(for: .continueViewingState),
            isRemoved: true
        )
    }

    public func beginRestart(update: PlayerContinueViewingUpdate?, firstTokenIndex: Int = 0) async {
        restart = update.map { Restart(update: $0, firstTokenIndex: firstTokenIndex) }
        if let update { await saveRestart(update, page: nil) }
    }

    private func saveRestart(_ update: PlayerContinueViewingUpdate, page: PlayerViewingProgress?) async {
        let date = await progressStore.saveRestart(update, page: page)
        if restart?.update == update { restart?.removedAt = date }
    }
}
