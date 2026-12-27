import PlayerSync

nonisolated protocol CollectionProgressStoring: Sendable {
    func progress(collectionId: String) async -> PlayerViewingProgress?
    func progressSnapshot() async -> PlayerViewingProgressSnapshot
    func prepareContinueViewingUpdate(
        collectionId: String,
        isRemoved: Bool
    ) async -> PlayerContinueViewingUpdate?
    func applyContinueViewingUpdate(_ update: PlayerContinueViewingUpdate) async
    func prepareWidgetOpening(collectionId: String) async -> PlayerWidgetOpening?
    func applyWidgetOpening(_ opening: PlayerWidgetOpening, anchor: PlayerViewingPosition?) async
#if os(macOS) || os(tvOS)
    func makeViewingSessionTracker(for collectionId: String) -> any PlayerViewingSessionTracking
#endif
}

extension PlayerViewingProgressStore: CollectionProgressStoring {
#if os(macOS) || os(tvOS)
    nonisolated func makeViewingSessionTracker(for collectionId: String) -> any PlayerViewingSessionTracking {
        PlayerViewingSessionTracker(continueViewingCollectionId: collectionId, progressStore: self)
    }
#endif
}

@MainActor
struct CollectionOpeningCoordinator {
    enum Intent {
        case resume(fallback: PlayerViewingProgress? = nil)
        case shuffle
        case widget(tokenId: String)
    }

#if os(macOS) || os(tvOS)
    typealias Destination = PlayerModel
#else
    nonisolated struct Destination: Sendable {
        let collectionId: String
        let progress: PlayerViewingProgress?
        let widgetTokenInsertion: PlayerWidgetTokenInsertion?

        @MainActor
        func preparedConfig() -> PlayerPlaybackConfiguration {
            .prepared(collectionId: collectionId, progress: progress, widgetTokenInsertion: widgetTokenInsertion)
        }
    }
#endif

    struct Dependencies {
        let progressStore: any CollectionProgressStoring
        let flushPersistenceUpdates: @MainActor () async -> Void
        let prepareCollection: @MainActor (String) async throws -> Void
        let makeWidgetTokenInsertion: @MainActor (
            String, String, PlayerViewingProgress?
        ) -> PlayerWidgetTokenInsertion?

        static let live = Dependencies(
            progressStore: PlayerViewingProgressStore.shared,
            flushPersistenceUpdates: { await PlayerPersistenceUpdates.flush() },
            prepareCollection: { try await CollectionCatalog.prepareCollection(collectionId: $0) },
            makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
        )
    }

    private let gate: PlayerPresentationRequestGate
    private let dependencies: Dependencies
    let request: PlayerPresentationRequestGate.Request

    init(gate: PlayerPresentationRequestGate, dependencies: Dependencies = .live) {
        self.gate = gate
        self.dependencies = dependencies
        request = gate.begin()
    }

    private var isCurrent: Bool {
        gate.isPending(request) && !Task.isCancelled
    }

    func shuffledCollection(
        in items: [CollectionCatalogItem]
    ) async -> (id: String, initialTokenIndex: Int?)? {
        await dependencies.flushPersistenceUpdates()
        guard isCurrent else { return nil }
        let snapshot = await dependencies.progressStore.progressSnapshot()
        guard isCurrent else { return nil }
        let unfinished = items.filter { !snapshot.viewedToEndCollectionIds.contains($0.id) }
        guard let item = (unfinished.isEmpty ? items : unfinished).randomElement() else { return nil }
        let progress = snapshot.progress(collectionId: item.id)
        return (item.id, progress?.isComplete == false ? progress?.tokenIndex : nil)
    }

    @discardableResult
    func open(
        collectionId: String,
        intent: Intent,
        preparation: CollectionPreparationState,
        present: @escaping @MainActor (Destination) -> Void,
        discard: @escaping PlayerPresentationRequestGate.PresentationOperation = {}
    ) async -> Bool {
        guard !collectionId.isEmpty, await preparation.prepare(
            collectionId: collectionId,
            operation: dependencies.prepareCollection,
            isCurrent: { isCurrent },
            retry: { [weak preparation] in
                guard let preparation else { return }
                Task {
                    await open(
                        collectionId: collectionId,
                        intent: intent,
                        preparation: preparation,
                        present: present,
                        discard: discard
                    )
                }
            }
        ) else { return false }

        guard let opening = await resolve(collectionId: collectionId, intent: intent),
              isCurrent else { return false }
        return gate.commit(
            request,
            present: { present(opening.destination) },
            persist: opening.persist,
            discard: discard
        )
    }

    private func destination(
        collectionId: String,
        progress: PlayerViewingProgress? = nil,
        widgetTokenInsertion: PlayerWidgetTokenInsertion? = nil
    ) -> Destination {
#if os(macOS) || os(tvOS)
        let playback = PlayerPlaybackSession(
            config: .prepared(collectionId: collectionId, progress: progress, widgetTokenInsertion: widgetTokenInsertion),
            tracker: dependencies.progressStore.makeViewingSessionTracker(for: collectionId)
        )
        return PlayerModel(playback: playback)
#else
        return Destination(collectionId: collectionId, progress: progress, widgetTokenInsertion: widgetTokenInsertion)
#endif
    }

    private func resolve(
        collectionId: String,
        intent: Intent
    ) async -> (destination: Destination, persist: PlayerPersistenceUpdates.Operation)? {
        let progressStore = dependencies.progressStore
        await dependencies.flushPersistenceUpdates()
        guard isCurrent else { return nil }
        let progress: PlayerViewingProgress?
        switch intent {
        case let .widget(tokenId):
            let opening = await progressStore.prepareWidgetOpening(collectionId: collectionId)
            guard isCurrent else { return nil }
            guard let opening else {
                let saved = await progressStore.progress(collectionId: collectionId)
                guard isCurrent else { return nil }
                let insertion = dependencies.makeWidgetTokenInsertion(collectionId, tokenId, saved)
                return (destination(
                    collectionId: collectionId,
                    progress: insertion == nil ? saved : nil,
                    widgetTokenInsertion: insertion
                ), {})
            }
            if let insertion = dependencies.makeWidgetTokenInsertion(collectionId, tokenId, opening.progress) {
                let destination = destination(collectionId: collectionId, widgetTokenInsertion: insertion)
                return (destination, {
                    await progressStore.applyWidgetOpening(opening, anchor: insertion.automaticAnchorProgress)
                })
            }
            await dependencies.flushPersistenceUpdates()
            guard isCurrent else { return nil }
            progress = await progressStore.progress(collectionId: collectionId) ?? opening.progress
        case let .resume(fallback):
            progress = await progressStore.progress(collectionId: collectionId) ?? fallback
        case .shuffle:
            let latest = await progressStore.progress(collectionId: collectionId)
            progress = latest?.isComplete == false ? latest : nil
        }
        guard isCurrent else { return nil }

        let destination = destination(collectionId: collectionId, progress: progress)
#if os(macOS) || os(tvOS)
        let persist = destination.prepareOpeningUpdate()
#else
        let update = await progressStore.prepareContinueViewingUpdate(
            collectionId: collectionId,
            isRemoved: false
        )
        guard isCurrent else { return nil }
        guard let update else { return (destination, {}) }
        let persist: PlayerPersistenceUpdates.Operation = {
            await progressStore.applyContinueViewingUpdate(update)
        }
#endif
        return (destination, persist)
    }
}
