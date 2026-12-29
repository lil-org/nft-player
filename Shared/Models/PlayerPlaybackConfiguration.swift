import Foundation
import PlayerSync

nonisolated struct PlayerPlaybackConfiguration: Hashable, Identifiable, Sendable {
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
    let baseTokenIndex: Int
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
    ) throws {
        guard source.isPreparedForPlayback else { throw Failure.unpreparedCollection }
        self.id = id
        self.source = source
        self.start = start
        self.presentation = presentation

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
            baseTokenIndex = insertion.anchorTokenIndex
            suppressesUnresolvedInitialProgress = !insertion.isAnchorProgressResolved
        case .start:
            initialToken = try Self.token(in: source, at: 0, tokenId: nil)
            baseTokenIndex = 0
            suppressesUnresolvedInitialProgress = false
        case let .resume(progress):
            guard progress.collectionId == source.id else { throw Failure.mismatchedCollection }
            let resolution = source.restorationResolution(tokenId: progress.tokenId, tokenIndex: progress.tokenIndex)
            guard let index = resolution.tokenIndex else { throw Failure.unavailableToken }
            initialToken = try Self.token(in: source, at: index, tokenId: progress.tokenId)
            baseTokenIndex = index
            suppressesUnresolvedInitialProgress = !resolution.didResolveRequestedPosition
        }
    }

    @MainActor
    private static func token(in source: CollectionCatalog.Source, at index: Int, tokenId: String?) throws -> GeneratedToken {
        if let token = PlayerTokenPrewarmer.preparedToken(for: source, initialTokenId: tokenId),
           token.tokenIndex == index {
            return token
        }
        guard let token = source.generateToken(at: index) else { throw Failure.unavailableToken }
        return token
    }
}
