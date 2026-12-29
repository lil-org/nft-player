import Foundation
import PlayerMediaCache
import PlayerPlayback
import PlayerSync

nonisolated enum PlayerCollectionBrowsePositionResolution: Hashable, Sendable {
    case resolved(PlayerPagePosition)
    case unavailable
}

nonisolated struct PlayerTokenContext: Hashable, Sendable {
    let collectionId: String
    let tokenIndex: Int
    let tokenCount: Int
}

nonisolated extension PlayerViewingPosition {
    init?(context: PlayerTokenContext, token: GeneratedToken, hasViewedToEnd: Bool = false) {
        guard token.fullCollectionId == context.collectionId, !token.id.isEmpty else { return nil }
        self.init(
            collectionId: context.collectionId,
            collectionName: token.collectionName,
            tokenId: token.id,
            tokenIndex: context.tokenIndex,
            tokenCount: context.tokenCount,
            hasViewedToEnd: hasViewedToEnd
        )
    }
}

nonisolated struct PlayerCollectionBrowseSnapshot: Hashable, Sendable {
    let collectionId: String
    let itemCount: Int
    let initialTokenIndex: Int
    let preparedCollection: PreparedCollection?

    init(collectionId: String, itemCount: Int, initialTokenIndex: Int, preparedCollection: PreparedCollection? = nil) {
        self.collectionId = collectionId
        self.itemCount = itemCount
        self.initialTokenIndex = initialTokenIndex
        self.preparedCollection = SuggestedItemsService.preparedCollection(id: collectionId, preferring: preparedCollection)
    }

    func pagePosition(forTokenIndex tokenIndex: Int) -> PlayerPagePosition? {
        guard itemCount > 0,
              (0..<itemCount).contains(initialTokenIndex),
              (0..<itemCount).contains(tokenIndex) else {
            return nil
        }

        let (position, overflow) = tokenIndex.subtractingReportingOverflow(initialTokenIndex)
        guard !overflow else { return nil }
        return PlayerPagePosition(position: position)
    }
}

nonisolated struct PlayerCollectionBrowsePreparation: Hashable, Sendable {
    let sourcePagePosition: PlayerPagePosition
    let snapshot: PlayerCollectionBrowseSnapshot
    let focusedTokenIndex: Int
    let requiresWidgetInsertionExit: Bool
}

nonisolated enum PlaybackNavigationDirection: Sendable {
    case back, forward, restartCollection

    var pagerDirection: PlayerPagerDirection? {
        switch self {
        case .back: .back
        case .forward: .forward
        case .restartCollection: nil
        }
    }
}

nonisolated struct PlayerPlaybackConfiguration: Hashable, Identifiable, Sendable {
    var id = UUID()
    var initialItemId: String?
    var specificToken: GeneratedToken?
    var initialTokenId: String?
    var initialTokenIndex: Int?
    var continueViewingCollectionId: String?
    var widgetTokenInsertion: PlayerWidgetTokenInsertion?
    var source: CollectionCatalog.Source?
    var presentation: PlayerPresentationRequestGate.Request?

    @MainActor
    static func prepared(
        source: CollectionCatalog.Source,
        progress: PlayerViewingProgress?,
        widgetTokenInsertion: PlayerWidgetTokenInsertion? = nil,
        presentation: PlayerPresentationRequestGate.Request? = nil
    ) -> Self {
        let collectionId = source.id
        let progress = progress.flatMap { $0.collectionId == collectionId ? $0 : nil }
        let token = widgetTokenInsertion == nil
            ? PlayerTokenPrewarmer.preparedToken(for: source, initialTokenId: progress?.tokenId)
            : nil
        return Self(
            initialItemId: collectionId,
            specificToken: token,
            initialTokenId: progress?.tokenId,
            initialTokenIndex: progress?.tokenIndex,
            continueViewingCollectionId: collectionId,
            widgetTokenInsertion: widgetTokenInsertion,
            source: source,
            presentation: presentation
        )
    }
}

@MainActor
final class PlayerPlaybackSession {

    let source: CollectionCatalog.Source?
    var preparedCollection: PreparedCollection? { source?.preparedCollection }
    private var collectionBaseTokenIndex = 0
    private var latestToken: GeneratedToken?
    private var latestPagePosition: PlayerPagePosition?
    let mediaWindowBuilder: PlayerMediaWindowBuilder
    private let tracker: any PlayerViewingSessionTracking
    private let presentation: PlayerPresentationRequestGate.Request?
    private var restartGeneration: UInt = 0
    private(set) var activeWidgetTokenInsertion: PlayerWidgetTokenInsertion?
    private(set) var suppressesUnresolvedInitialProgress = false

    convenience init(collectionId: String, initialProgress: PlayerViewingProgress?) {
        self.init(config: .prepared(source: .init(id: collectionId), progress: initialProgress))
    }

    init(config: PlayerPlaybackConfiguration, tracker: (any PlayerViewingSessionTracking)? = nil) {
        presentation = config.presentation
        let widgetTokenInsertion = config.widgetTokenInsertion
        let specificInitialToken = config.specificToken
        let collectionId = widgetTokenInsertion?.collectionId
            ?? specificInitialToken?.fullCollectionId
            ?? config.initialItemId
            ?? config.source?.id
            ?? CollectionCatalog.nextShuffledCollectionId()
        source = collectionId.map { id in
            if let source = config.source, source.id == id { return source }
            return CollectionCatalog.Source(id: id)
        }
        mediaWindowBuilder = PlayerMediaWindowBuilder(source: source)
        self.tracker = tracker ?? PlayerViewingSessionTracker(
            continueViewingCollectionId: config.continueViewingCollectionId ?? collectionId
        )
        self.activeWidgetTokenInsertion = widgetTokenInsertion

        if let widgetTokenInsertion {
            suppressesUnresolvedInitialProgress = !widgetTokenInsertion.isAnchorProgressResolved
            return
        }

        guard let source else { return }
        let tokenId = specificInitialToken?.id ?? config.initialTokenId
        let tokenIndex = config.initialTokenIndex ?? specificInitialToken?.tokenIndex
        let resolution = source.restorationResolution(
            tokenId: tokenId,
            tokenIndex: tokenIndex
        )
        collectionBaseTokenIndex = resolution.tokenIndex ?? 0
        suppressesUnresolvedInitialProgress = (tokenId != nil || tokenIndex != nil)
            && !resolution.didResolveRequestedPosition
        if let specificInitialToken,
           source.context(for: specificInitialToken)?.tokenIndex == collectionBaseTokenIndex {
            latestToken = specificInitialToken
            latestPagePosition = .initial
        }
    }

    func canRender(pagePosition: PlayerPagePosition) -> Bool {
        collectionTokenContext(pagePosition: pagePosition) != nil
    }

    func destination(from page: PlayerPagePosition, direction: PlaybackNavigationDirection) -> PlayerPagePosition? {
        direction.pagerDirection?.destination(from: page, canRender: canRender(pagePosition:))
    }

    func collectionTokenContext(pagePosition: PlayerPagePosition) -> PlayerTokenContext? {
        guard let source, let index = tokenIndex(pagePosition: pagePosition),
              source.canGenerateToken(at: index) else { return nil }
        return PlayerTokenContext(collectionId: source.id, tokenIndex: index, tokenCount: source.tokenCount)
    }

    func collectionBrowseSnapshot() -> PlayerCollectionBrowseSnapshot? {
        guard !isWidgetPositionSpace,
              let context = collectionTokenContext(pagePosition: .initial) else {
            return nil
        }

        return PlayerCollectionBrowseSnapshot(
            collectionId: context.collectionId,
            itemCount: context.tokenCount,
            initialTokenIndex: context.tokenIndex,
            preparedCollection: preparedCollection
        )
    }

    func prepareCollectionBrowse(
        containing sourcePagePosition: PlayerPagePosition
    ) -> PlayerCollectionBrowsePreparation? {
        let targetPagePosition: PlayerPagePosition
        if let widgetTokenInsertion = activeWidgetTokenInsertion,
           isInsertedWidgetToken(pagePosition: sourcePagePosition) {
            targetPagePosition = widgetTokenInsertion.pagePosition(
                forTokenIndex: widgetTokenInsertion.anchorTokenIndex
            )
        } else {
            targetPagePosition = sourcePagePosition
        }

        guard let targetContext = collectionTokenContext(pagePosition: targetPagePosition) else {
            return nil
        }

        let requiresWidgetInsertionExit = isWidgetPositionSpace
        let snapshot: PlayerCollectionBrowseSnapshot
        if requiresWidgetInsertionExit {
            snapshot = PlayerCollectionBrowseSnapshot(
                collectionId: targetContext.collectionId,
                itemCount: targetContext.tokenCount,
                initialTokenIndex: targetContext.tokenIndex,
                preparedCollection: preparedCollection
            )
        } else {
            guard let currentSnapshot = collectionBrowseSnapshot() else { return nil }
            snapshot = currentSnapshot
        }

        guard snapshot.pagePosition(forTokenIndex: targetContext.tokenIndex) != nil else {
            return nil
        }

        return PlayerCollectionBrowsePreparation(
            sourcePagePosition: sourcePagePosition,
            snapshot: snapshot,
            focusedTokenIndex: targetContext.tokenIndex,
            requiresWidgetInsertionExit: requiresWidgetInsertionExit
        )
    }

    func commitCollectionBrowse(
        _ preparation: PlayerCollectionBrowsePreparation
    ) -> PlayerCollectionBrowsePositionResolution {
        guard prepareCollectionBrowse(containing: preparation.sourcePagePosition) == preparation,
              let focusedPagePosition = preparation.snapshot.pagePosition(
                forTokenIndex: preparation.focusedTokenIndex
              ) else {
            return .unavailable
        }

        if preparation.requiresWidgetInsertionExit {
            exitWidgetInsertion(anchoringAt: preparation.focusedTokenIndex)
        }

        return .resolved(focusedPagePosition)
    }

    func exitWidgetInsertion(anchoringAt index: Int) {
        guard activeWidgetTokenInsertion != nil else { return }
        cancelPendingRestart()
        activeWidgetTokenInsertion = nil
        collectionBaseTokenIndex = index
        latestToken = nil
        latestPagePosition = nil
    }

    @discardableResult
    func restart(
        ifCurrent: @escaping @MainActor () -> Bool,
        onCommit: @escaping @MainActor (PlayerPagePosition, GeneratedToken) -> Void
    ) -> Task<Void, Never> {
        cancelPendingRestart()
        let generation = restartGeneration
        return Task { [weak self, tracker, collectionId = source?.id] in
            let update = await tracker.prepareRestartUpdate(collectionId: collectionId)
            guard !Task.isCancelled, let self, restartGeneration == generation, ifCurrent(),
                  let first = token(for: pagePosition(forTokenIndex: 0)) else { return }

            exitWidgetInsertion(anchoringAt: 0)
            acknowledgeIntentionalViewingPosition()
            enqueue { await tracker.beginRestart(update: update) }
            let position = pagePosition(forTokenIndex: 0)
            latestToken = first
            latestPagePosition = position
            onCommit(position, first)
        }
    }

    func cancelPendingRestart() {
        restartGeneration &+= 1
    }

    func downloadableMediaWindow(
        pagePosition: PlayerPagePosition,
        direction: PlayerMediaPrefetchDirection
    ) -> PlayerDownloadableMediaWindow? {
        guard source?.hasMediaDescriptors == true,
              let context = collectionTokenContext(pagePosition: pagePosition) else {
            return nil
        }

        return mediaWindowBuilder.makeWindow(
            context: context,
            direction: direction,
            page: pagePosition,
            insertion: activeWidgetTokenInsertion
        )
    }

    func pagePosition(forTokenIndex tokenIndex: Int) -> PlayerPagePosition {
        if let widgetTokenInsertion = activeWidgetTokenInsertion {
            return widgetTokenInsertion.pagePosition(forTokenIndex: tokenIndex)
        }
        return PlayerPagePosition(position: tokenIndex - collectionBaseTokenIndex)
    }

    func progress(
        pagePosition: PlayerPagePosition,
        resolvedToken: GeneratedToken? = nil,
        hasViewedToEnd: Bool = false
    ) -> PlayerViewingPosition? {
        if isInsertedWidgetToken(pagePosition: pagePosition) {
            return activeWidgetTokenInsertion?.automaticAnchorProgress
        }
        guard pagePosition != .initial || !suppressesUnresolvedInitialProgress,
              let context = collectionTokenContext(pagePosition: pagePosition),
              let token = resolvedToken ?? token(for: pagePosition) else {
            return nil
        }
        return PlayerViewingPosition(context: context, token: token, hasViewedToEnd: hasViewedToEnd)
    }

    func acknowledgeIntentionalViewingPosition() {
        cancelPendingRestart()
        suppressesUnresolvedInitialProgress = false
    }

    func didPresent() {
        presentation?.didPresent()
    }

    private func enqueue(_ update: @escaping PlayerPersistenceUpdates.Operation) {
        if let presentation {
            presentation.enqueueWhenPresented(update)
        } else {
            PlayerPersistenceUpdates.enqueue(update)
        }
    }

    func prepareOpeningUpdate() -> PlayerPersistenceUpdates.Operation {
        guard !isInsertedWidgetToken(pagePosition: .initial),
              let position = progress(pagePosition: .initial) else { return {} }
        return tracker.prepareViewingUpdate(position)
    }

    @discardableResult
    func markViewed(
        pagePosition: PlayerPagePosition,
        resolvedToken: GeneratedToken? = nil,
        hasViewedToEnd: Bool = false
    ) -> PlayerViewingPosition? {
        guard let position = progress(
            pagePosition: pagePosition,
            resolvedToken: resolvedToken,
            hasViewedToEnd: hasViewedToEnd
        ) else { return nil }
        guard !isInsertedWidgetToken(pagePosition: pagePosition) else { return position }
        if pagePosition != .initial { acknowledgeIntentionalViewingPosition() }
        markViewed(position)
        return position
    }

    func markViewed(_ position: PlayerViewingPosition?) {
        guard let position else { return }
        enqueue(tracker.prepareViewingUpdate(position))
    }

    func pageLabel(pagePosition: PlayerPagePosition) -> String? {
        guard let context = collectionTokenContext(pagePosition: pagePosition) else { return nil }
        return Strings.pagePosition(current: context.tokenIndex + 1, total: context.tokenCount)
    }

    func isInsertedWidgetToken(pagePosition: PlayerPagePosition) -> Bool {
        activeWidgetTokenInsertion != nil && pagePosition == .initial
    }

    func getToken(pagePosition: PlayerPagePosition) -> GeneratedToken {
        guard let token = token(for: pagePosition) else { return .empty }
        latestToken = token
        latestPagePosition = pagePosition
        return token
    }

    private func token(for pagePosition: PlayerPagePosition) -> GeneratedToken? {
        if latestPagePosition == pagePosition, let latestToken {
            return latestToken
        }
        if isInsertedWidgetToken(pagePosition: pagePosition) {
            return activeWidgetTokenInsertion?.insertedToken
        }
        guard let tokenIndex = tokenIndex(pagePosition: pagePosition) else {
            return nil
        }
        return source?.generateToken(at: tokenIndex)
    }

    private func tokenIndex(pagePosition: PlayerPagePosition) -> Int? {
        if let widgetTokenInsertion = activeWidgetTokenInsertion {
            return widgetTokenInsertion.tokenIndex(for: pagePosition)
        }

        let (tokenIndex, overflow) = collectionBaseTokenIndex.addingReportingOverflow(
            pagePosition.position
        )
        return overflow ? nil : tokenIndex
    }

    private var isWidgetPositionSpace: Bool {
        activeWidgetTokenInsertion != nil
    }
}
