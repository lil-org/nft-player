import PlayerSync

nonisolated protocol CollectionProgressStoring: Sendable {
    func readProgress(collectionId: String) async throws -> PlayerViewingProgress?
    func progressSnapshot() async -> PlayerViewingProgressSnapshot
    func prepareWidgetOpening(collectionId: String) async -> PlayerWidgetOpening?
    func applyOpening(_ opening: PlayerViewingOpening, position: PlayerViewingPosition) async -> PlayerViewingProgress?
    func completeOpening(_ saved: PlayerViewingProgress) async
    func makeViewingSessionTracker(for collectionId: String) -> any PlayerViewingSessionTracking
}

extension PlayerViewingProgressStore: CollectionProgressStoring {
    nonisolated func makeViewingSessionTracker(for collectionId: String) -> any PlayerViewingSessionTracking {
        PlayerViewingSessionTracker(continueViewingCollectionId: collectionId, progressStore: self)
    }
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
            if case let .widget(tokenId) = self, await source.widgetTokenIndex(for: tokenId) != nil { return true }
            await flushPersistenceUpdates()
            guard !Task.isCancelled else { return false }
            let latest = try? await store.readProgress(collectionId: source.id)
            guard let saved = progressToRestore(latest), saved.collectionId == source.id else { return false }
            return await source.restorationResolution(tokenId: saved.tokenId, tokenIndex: saved.tokenIndex).tokenIndex != nil
        }
    }

    struct Dependencies {
        let progressStore: any CollectionProgressStoring
        let flushPersistenceUpdates: @MainActor () async -> Void
        let prepareCollection: @MainActor (String, CollectionCatalog.Repair?) async throws -> PreparedCollection?
        let makeWidgetTokenInsertion: @MainActor (
            CollectionCatalog.Source, String, PlayerViewingProgress?
        ) async -> PlayerWidgetTokenInsertion?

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
        present: @escaping @MainActor (PlayerPlaybackSession) -> Void,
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
                present: { present(opening.playback) },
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

    private func makeSession(
        source: CollectionCatalog.Source, start: PlayerPlaybackConfiguration.Start, opening: PlayerViewingOpening?
    ) async throws -> (playback: PlayerPlaybackSession, persist: PlayerPersistenceUpdates.Operation)? {
        guard isCurrent else { return nil }
        let config = try await PlayerPlaybackConfiguration(source: source, start: start, presentation: request)
        guard isCurrent else { return nil }
        let store = dependencies.progressStore
        let playback = PlayerPlaybackSession(config: config, tracker: store.makeViewingSessionTracker(for: source.id))
        return (playback, playback.prepareOpeningUpdate(opening, store: store))
    }

    private func resolve(
        source: CollectionCatalog.Source,
        intent: Intent
    ) async throws -> (playback: PlayerPlaybackSession, persist: PlayerPersistenceUpdates.Operation)? {
        let collectionId = source.id
        let progressStore = dependencies.progressStore
        await dependencies.flushPersistenceUpdates()
        guard isCurrent else { return nil }
        var widgetFallback: PlayerViewingProgress?
        if case let .widget(tokenId) = intent {
            let opening = await progressStore.prepareWidgetOpening(collectionId: collectionId)
            guard isCurrent else { return nil }
            guard let opening else {
                let saved = try? await progressStore.readProgress(collectionId: collectionId)
                guard isCurrent else { return nil }
                let insertion = await dependencies.makeWidgetTokenInsertion(source, tokenId, saved)
                let start = insertion.map(PlayerPlaybackConfiguration.Start.widget)
                    ?? saved.map(PlayerPlaybackConfiguration.Start.resume) ?? .start
                return try await makeSession(source: source, start: start, opening: nil)
            }
            if let insertion = await dependencies.makeWidgetTokenInsertion(source, tokenId, opening.progress) {
                return try await makeSession(source: source, start: .widget(insertion), opening: opening)
            }
            guard isCurrent else { return nil }
            await dependencies.flushPersistenceUpdates()
            guard isCurrent else { return nil }
            widgetFallback = opening.progress
        }

        let opening: PlayerViewingOpening?
        do {
            let saved = try await progressStore.readProgress(collectionId: collectionId)
            opening = PlayerViewingOpening(collectionId: collectionId, progress: saved)
        } catch {
            opening = nil
        }
        guard isCurrent else { return nil }

        let progress = intent.progressToRestore(opening?.progress ?? widgetFallback)
        return try await makeSession(
            source: source, start: progress.map(PlayerPlaybackConfiguration.Start.resume) ?? .start, opening: opening
        )
    }
}
