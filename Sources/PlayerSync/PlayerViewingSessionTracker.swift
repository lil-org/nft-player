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
    private typealias PersistenceOperation = PlayerPersistenceUpdates.Operation

    private struct Suspension: Equatable {
        let id: UUID
        let request: Request
    }

    private struct DeferredCommit {
        let request: Request
        let present: PresentationOperation
        let persist: PersistenceOperation
        let discard: PresentationOperation
    }

    public struct Request: Equatable, Sendable {
        fileprivate let id: UUID
    }

    private var pendingRequest: Request?
    private var suspension: Suspension?
    private var deferredCommit: DeferredCommit?
    private var commitDepth = 0
    private var committedPersistenceOperations = [PersistenceOperation]()

    public func begin() -> Request {
        discardDeferredCommit()
        let request = Request(id: UUID())
        pendingRequest = request
        return request
    }

    public func isPending(_ request: Request) -> Bool {
        pendingRequest == request
    }

    public func cancel() {
        pendingRequest = nil
        suspension = nil
        discardDeferredCommit()
    }

    public func resolutionForPendingRequest(
        onRequestCancelled: @escaping PresentationOperation = {}
    ) -> (@MainActor (Bool) -> Void)? {
        guard let request = pendingRequest else { return nil }
        let suspension = Suspension(id: UUID(), request: request)
        self.suspension = suspension
        return { [weak self] didComplete in
            self?.resolve(
                suspension,
                didComplete: didComplete,
                onRequestCancelled: onRequestCancelled
            )
        }
    }

    @discardableResult
    public func commit(
        _ request: Request,
        present: @escaping PresentationOperation,
        persist: @escaping PlayerPersistenceUpdates.Operation,
        discard: @escaping PresentationOperation = {}
    ) -> Bool {
        guard isPending(request) else { return false }
        if suspension?.request == request {
            guard deferredCommit?.request != request else { return false }
            deferredCommit = DeferredCommit(
                request: request,
                present: present,
                persist: persist,
                discard: discard
            )
            return true
        }
        return performCommit(request, present: present, persist: persist)
    }

    private func resolve(
        _ suspension: Suspension,
        didComplete: Bool,
        onRequestCancelled: PresentationOperation
    ) {
        guard self.suspension == suspension else { return }
        self.suspension = nil
        guard pendingRequest == suspension.request else {
            if deferredCommit?.request == suspension.request {
                discardDeferredCommit()
            }
            return
        }
        if didComplete {
            pendingRequest = nil
            let deferredCommit = deferredCommit
            self.deferredCommit = nil
            onRequestCancelled()
            deferredCommit?.discard()
            return
        }
        guard let deferredCommit,
              deferredCommit.request == suspension.request else {
            return
        }
        self.deferredCommit = nil
        _ = performCommit(
            deferredCommit.request,
            present: deferredCommit.present,
            persist: deferredCommit.persist
        )
    }

    private func discardDeferredCommit() {
        let deferredCommit = deferredCommit
        self.deferredCommit = nil
        deferredCommit?.discard()
    }

    private func performCommit(
        _ request: Request,
        present: PresentationOperation,
        persist: @escaping PersistenceOperation
    ) -> Bool {
        guard isPending(request) else { return false }
        pendingRequest = nil
        commitDepth += 1
        committedPersistenceOperations.append(persist)
        present()
        commitDepth -= 1
        if commitDepth == 0 {
            let persistenceOperations = committedPersistenceOperations
            committedPersistenceOperations.removeAll(keepingCapacity: true)
            persistenceOperations.forEach(PlayerPersistenceUpdates.enqueue)
        }
        return true
    }
}

public nonisolated protocol PlayerViewingSessionTracking: Sendable {
    func prepareRestartUpdate(collectionId: String?) async -> PlayerContinueViewingUpdate?
    func beginRestart(update: PlayerContinueViewingUpdate?) async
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

    private let progressStore: PlayerViewingProgressStore
    private let continueViewingCollectionId: String?
    private var restart: PlayerContinueViewingUpdate?
    private var removedAt: Date?

    public init(
        continueViewingCollectionId: String?,
        progressStore: PlayerViewingProgressStore = .shared
    ) {
        self.continueViewingCollectionId = continueViewingCollectionId
        self.progressStore = progressStore
    }

    public func markViewed(_ incoming: PlayerViewingProgress) async {
        var progress = incoming
        if let restart, restart.collectionId == incoming.collectionId {
            if let removedAt, incoming.updatedAt <= removedAt,
               PlayerSyncTimestampPolicy.isPlausible(removedAt, relativeTo: PlayerSyncTimestampPolicy.currentDate) {
                progress = incoming.position.recorded(
                    at: Date(timeIntervalSinceReferenceDate: removedAt.timeIntervalSinceReferenceDate.nextUp)
                )
            }
            if progress.tokenIndex == 0 {
                if removedAt == nil {
                    await saveRestart(restart, page: progress)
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

    public func beginRestart(update: PlayerContinueViewingUpdate?) async {
        restart = update
        removedAt = nil
        if let update { await saveRestart(update, page: nil) }
    }

    private func saveRestart(_ update: PlayerContinueViewingUpdate, page: PlayerViewingProgress?) async {
        let date = await progressStore.saveRestart(update, page: page)
        if restart == update { removedAt = date }
    }
}
