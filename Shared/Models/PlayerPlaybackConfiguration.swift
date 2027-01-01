import Foundation
import PlayerCatalog
import PlayerPlayback
import PlayerSync

nonisolated struct PlayerPlaybackConfiguration: Equatable, Identifiable, Sendable {
    enum Start: Hashable, Sendable {
        case start
        case resume(PlayerViewingProgress)
        case widget(PlayerWidgetTokenInsertion)
    }

    enum Failure: LocalizedError {
        case unpreparedCollection
        case mismatchedCollection
        case unavailableToken

        var errorDescription: String? { Strings.artworkUnavailable }
    }

    let id: UUID
    let source: CollectionCatalog.Source
    let start: Start
    let presentation: PlayerPresentationRequestGate.Request?
    let initialToken: GeneratedToken
    let initialNavigation: PlayerPageNavigation
    let playableTokenBounds: ClosedRange<Int>
    let browserAspectRatioProfile: AspectRatioProfile?
    let suppressesUnresolvedInitialProgress: Bool

    var collectionId: String { source.id }

    var widgetTokenInsertion: PlayerWidgetTokenInsertion? {
        guard case let .widget(insertion) = start else { return nil }
        return insertion
    }

    @MainActor
    init(
        id: UUID = UUID(),
        source: CollectionCatalog.Source,
        start: Start = .start,
        presentation: PlayerPresentationRequestGate.Request? = nil
    ) async throws {
        guard source.isPreparedForPlayback else { throw Failure.unpreparedCollection }
        self.id = id
        self.source = source
        self.start = start
        self.presentation = presentation

        let order: PlayerPageOrder
        switch start {
        case let .widget(insertion):
            guard insertion.collectionId == source.id, insertion.insertedToken.fullCollectionId == source.id else {
                throw Failure.mismatchedCollection
            }
            guard insertion.anchorProgress.tokenCount == source.tokenCount,
                  source.generateToken(at: insertion.anchorTokenIndex)?.id == insertion.anchorProgress.tokenId,
                  source.generateToken(at: insertion.insertedTokenIndex) == insertion.insertedToken else {
                throw Failure.unavailableToken
            }
            initialToken = insertion.insertedToken
            order = insertion.order
            suppressesUnresolvedInitialProgress = !insertion.isAnchorProgressResolved
        case .start:
            initialToken = try Self.token(in: source, at: 0)
            order = PlayerPageOrder(anchorIndex: 0)
            suppressesUnresolvedInitialProgress = false
        case let .resume(progress):
            guard progress.collectionId == source.id else { throw Failure.mismatchedCollection }
            let resolution = await source.restorationResolution(tokenId: progress.tokenId, tokenIndex: progress.tokenIndex)
            guard let index = resolution.tokenIndex else { throw Failure.unavailableToken }
            initialToken = try Self.token(in: source, at: index)
            order = PlayerPageOrder(anchorIndex: index)
            suppressesUnresolvedInitialProgress = !resolution.didResolveRequestedPosition
        }

        guard let bounds = source.playableTokenBounds,
              let navigation = order.navigation(
                at: .initial, within: bounds, candidates: source.playbackCandidates,
                isPlayable: source.canGenerateToken(at:)
              ), navigation.tokenIndex == initialToken.tokenIndex else { throw Failure.unavailableToken }
        playableTokenBounds = bounds
        initialNavigation = navigation
#if os(iOS) || os(macOS)
        if PlayerCollectionBrowserSupport.isAvailable(forCollectionId: source.id) {
            browserAspectRatioProfile = await CollectionCatalog.collectionBrowseAspectRatioProfile(
                specificCollectionId: source.id, preparedCollection: source.preparedCollection
            )
        } else {
            browserAspectRatioProfile = nil
        }
#else
        browserAspectRatioProfile = nil
#endif
        try Task.checkCancellation()
    }

    @MainActor
    private static func token(in source: CollectionCatalog.Source, at index: Int) throws -> GeneratedToken {
        if let token = PlayerTokenPrewarmer.preparedToken(for: source, at: index) { return token }
        guard let token = source.generateToken(at: index) else { throw Failure.unavailableToken }
        return token
    }
}
