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
    nonisolated enum Intent: Sendable {
        case resume(fallback: PlayerViewingProgress? = nil)
        case shuffle
        case widget(tokenId: String)

        func progressToRestore(_ saved: PlayerViewingProgress?) -> PlayerViewingProgress? {
            switch self {
            case let .resume(fallback): saved ?? fallback
            case .shuffle: saved?.isComplete == false ? saved : nil
            case .widget: saved
            }
        }

        func canOpen(
            _ source: CollectionCatalog.Source,
            store: any CollectionProgressStoring,
            flushPersistenceUpdates: @MainActor () async -> Void
        ) async -> Bool {
            guard source.isPreparedForPlayback else { return false }
            if source.canGenerateToken(at: 0) { return true }
            if case let .widget(tokenId) = self, source.widgetTokenIndex(for: tokenId) != nil { return true }
            await flushPersistenceUpdates()
            guard !Task.isCancelled else { return false }
            let latest = await store.progress(collectionId: source.id)
            guard let saved = progressToRestore(latest), saved.collectionId == source.id else { return false }
            return source.restorationResolution(tokenId: saved.tokenId, tokenIndex: saved.tokenIndex).tokenIndex != nil
        }
    }

#if os(macOS) || os(tvOS)
    typealias Destination = PlayerModel
#else
    typealias Destination = PlayerPlaybackConfiguration
#endif

    struct Dependencies {
        let progressStore: any CollectionProgressStoring
        let flushPersistenceUpdates: @MainActor () async -> Void
        let prepareCollection: @MainActor (String, CollectionCatalog.Repair?) async throws -> PreparedCollection?
        let makeWidgetTokenInsertion: @MainActor (
            CollectionCatalog.Source, String, PlayerViewingProgress?
        ) -> PlayerWidgetTokenInsertion?

        static let live = Dependencies(
            progressStore: PlayerViewingProgressStore.shared,
            flushPersistenceUpdates: { await PlayerPersistenceUpdates.viewing.flush() },
            prepareCollection: { try await CollectionCatalog.prepareCollection(collectionId: $0, repair: $1) },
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
        replacing failed: PreparedCollection? = nil,
        present: @escaping @MainActor (Destination) -> Void,
        discard: @escaping PlayerPresentationRequestGate.PresentationOperation = {}
    ) async -> Bool {
        let retry: @MainActor (PreparedCollection?) -> Void = { [weak preparation] replacement in
            guard let preparation else { return }
            Task {
                await open(
                    collectionId: collectionId, intent: intent, preparation: preparation,
                    replacing: replacement, present: present, discard: discard
                )
            }
        }
        let repair = failed.map { copy in
            CollectionCatalog.Repair(failed: copy) {
                [store = dependencies.progressStore, flush = dependencies.flushPersistenceUpdates] source in
                await intent.canOpen(source, store: store, flushPersistenceUpdates: flush)
            }
        }
        guard !collectionId.isEmpty, let source = await preparation.prepare(
            collectionId: collectionId,
            operation: { try await dependencies.prepareCollection($0, repair) },
            isCurrent: { isCurrent },
            retry: { retry(failed) }
        ) else { return false }

        do {
            guard source.isPreparedForPlayback else { throw PlayerPlaybackConfiguration.Failure.unpreparedCollection }
            guard let opening = try await resolve(source: source, intent: intent),
                  isCurrent else { return false }
            return gate.stage(
                request,
                present: { present(opening.destination) },
                persist: opening.persist,
                discard: discard
            )
        } catch {
            guard isCurrent else { return false }
            let unplayable: PreparedCollection?
            switch error {
            case PlayerPlaybackConfiguration.Failure.unavailableToken, PlayerPlaybackConfiguration.Failure.unpreparedCollection:
                unplayable = source.preparedCollection
            default:
                unplayable = nil
            }
            preparation.fail(error) { retry(unplayable) }
            return false
        }
    }

    private func destination(
        source: CollectionCatalog.Source, start: PlayerPlaybackConfiguration.Start
    ) throws -> Destination {
        let config = try PlayerPlaybackConfiguration(source: source, start: start, presentation: request)
#if os(macOS) || os(tvOS)
        let playback = PlayerPlaybackSession(
            config: config,
            tracker: dependencies.progressStore.makeViewingSessionTracker(for: source.id)
        )
        return PlayerModel(playback: playback)
#else
        return config
#endif
    }

    private func resolve(
        source: CollectionCatalog.Source,
        intent: Intent
    ) async throws -> (destination: Destination, persist: PlayerPersistenceUpdates.Operation)? {
        let collectionId = source.id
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
                let insertion = dependencies.makeWidgetTokenInsertion(source, tokenId, saved)
                let start = insertion.map(PlayerPlaybackConfiguration.Start.widget)
                    ?? saved.map(PlayerPlaybackConfiguration.Start.resume) ?? .start
                return (try destination(source: source, start: start), {})
            }
            if let insertion = dependencies.makeWidgetTokenInsertion(source, tokenId, opening.progress) {
                let destination = try destination(source: source, start: .widget(insertion))
                return (destination, {
                    await progressStore.applyWidgetOpening(opening, anchor: insertion.automaticAnchorProgress)
                })
            }
            await dependencies.flushPersistenceUpdates()
            guard isCurrent else { return nil }
            progress = await progressStore.progress(collectionId: collectionId) ?? opening.progress
        case .resume, .shuffle:
            progress = intent.progressToRestore(await progressStore.progress(collectionId: collectionId))
        }
        guard isCurrent else { return nil }

        let destination = try destination(source: source, start: progress.map(PlayerPlaybackConfiguration.Start.resume) ?? .start)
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
