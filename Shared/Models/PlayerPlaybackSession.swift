import Foundation
import PlayerMedia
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

    var isFinalArtworkPlayable: Bool {
        itemCount > 0 && CollectionCatalog.canGenerateToken(
            specificCollectionId: collectionId, tokenIndex: itemCount - 1, preparedCollection: preparedCollection
        )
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

@MainActor
final class PlayerPlaybackSession {

    let config: PlayerPlaybackConfiguration
    var source: CollectionCatalog.Source { config.source }
    var initialToken: GeneratedToken { config.initialToken }
    var preparedCollection: PreparedCollection? { source.preparedCollection }
    private var collectionBaseTokenIndex: Int
    private(set) lazy var playableTokenBounds: ClosedRange<Int> = {
        let anchor = collectionBaseTokenIndex
        let first = source.firstPlayableTokenIndex(upTo: anchor)
        let last = ((anchor + 1)..<source.tokenCount).last(where: source.canGenerateToken(at:)) ?? anchor
        return first...last
    }()
    private var latest: (page: PlayerPagePosition, token: GeneratedToken)?
    let mediaWindowBuilder: PlayerMediaWindowBuilder
    private let tracker: any PlayerViewingSessionTracking
    private var openingPosition: PlayerViewingPosition?
    private var restartGeneration: UInt = 0
    private(set) var activeWidgetTokenInsertion: PlayerWidgetTokenInsertion?
    private(set) var suppressesUnresolvedInitialProgress: Bool

    init(config: PlayerPlaybackConfiguration, tracker: (any PlayerViewingSessionTracking)? = nil) {
        self.config = config
        collectionBaseTokenIndex = config.baseTokenIndex
        activeWidgetTokenInsertion = config.widgetTokenInsertion
        suppressesUnresolvedInitialProgress = config.suppressesUnresolvedInitialProgress
        latest = (.initial, config.initialToken)
        mediaWindowBuilder = PlayerMediaWindowBuilder(source: config.source)
        self.tracker = tracker ?? PlayerViewingSessionTracker(continueViewingCollectionId: config.collectionId)
    }

    func canRender(pagePosition: PlayerPagePosition) -> Bool {
        collectionTokenContext(pagePosition: pagePosition) != nil
    }

    var pageBounds: ClosedRange<Int> {
        let last = pagePosition(forTokenIndex: playableTokenBounds.upperBound)
        return min(startPagePosition.position, 0)...last.position
    }

    var startPagePosition: PlayerPagePosition {
        pagePosition(forTokenIndex: playableTokenBounds.lowerBound)
    }

    func destination(from page: PlayerPagePosition, direction: PlaybackNavigationDirection) -> PlayerPagePosition? {
        direction.pagerDirection?.destination(from: page, within: pageBounds, canRender: canRender(pagePosition:))
    }

    func collectionTokenContext(pagePosition: PlayerPagePosition) -> PlayerTokenContext? {
        guard let index = tokenIndex(pagePosition: pagePosition),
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

        commitBrowserFocus(
            at: preparation.focusedTokenIndex,
            fromInsertedWidget: isInsertedWidgetToken(pagePosition: preparation.sourcePagePosition)
        )
        return .resolved(focusedPagePosition)
    }

    func commitBrowserFocus(at index: Int, fromInsertedWidget: Bool) {
        let returningToAnchor = fromInsertedWidget && activeWidgetTokenInsertion?.anchorTokenIndex == index
        exitWidgetInsertion(anchoringAt: index)
        if !returningToAnchor { acknowledgeIntentionalViewingPosition() }
    }

    private func exitWidgetInsertion(anchoringAt index: Int) {
        guard activeWidgetTokenInsertion != nil else { return }
        cancelPendingRestart()
        activeWidgetTokenInsertion = nil
        collectionBaseTokenIndex = index
        latest = nil
    }

    @discardableResult
    func restart(
        ifCurrent: @escaping @MainActor () -> Bool,
        onCommit: @escaping @MainActor (PlayerPagePosition, GeneratedToken) -> Void
    ) -> Task<Void, Never> {
        cancelPendingRestart()
        let generation = restartGeneration
        return Task { [weak self, tracker, collectionId = source.id] in
            let update = await tracker.prepareRestartUpdate(collectionId: collectionId)
            guard !Task.isCancelled, let self, restartGeneration == generation, ifCurrent(),
                  let first = token(for: startPagePosition) else { return }

            let index = playableTokenBounds.lowerBound
            exitWidgetInsertion(anchoringAt: index)
            acknowledgeIntentionalViewingPosition()
            enqueue { await tracker.beginRestart(update: update, firstTokenIndex: index) }
            let position = pagePosition(forTokenIndex: index)
            latest = (position, first)
            onCommit(position, first)
        }
    }

    func cancelPendingRestart() {
        restartGeneration &+= 1
    }

    private func mediaWindowPosition(for pagePosition: PlayerPagePosition) -> PlayerMediaWindowBuilder.Position? {
        guard source.hasMediaDescriptors,
              let context = collectionTokenContext(pagePosition: pagePosition) else {
            return nil
        }
        return .init(context, page: pagePosition, insertion: activeWidgetTokenInsertion)
    }

    func downloadableMediaWindow(
        pagePosition: PlayerPagePosition,
        direction: PlayerMediaPrefetchDirection
    ) -> PlayerDownloadableMediaWindow? {
        guard let position = mediaWindowPosition(for: pagePosition) else { return nil }
        return mediaWindowBuilder.makeWindow(at: position, direction: direction)
    }

#if os(macOS)
    func previewNeighbor(
        pagePosition: PlayerPagePosition,
        direction: PlayerMediaPrefetchDirection
    ) -> PlayerMediaDescriptor? {
        guard let position = mediaWindowPosition(for: pagePosition) else { return nil }
        return mediaWindowBuilder.previewNeighbor(at: position, direction: direction)
    }
#endif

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
        guard pagePosition != .initial || !suppressesUnresolvedInitialProgress else { return nil }
        if isInsertedWidgetToken(pagePosition: pagePosition) {
            return activeWidgetTokenInsertion?.automaticAnchorProgress
        }
        guard let context = collectionTokenContext(pagePosition: pagePosition),
              let token = resolvedToken ?? token(for: pagePosition) else {
            return nil
        }
        return PlayerViewingPosition(context: context, token: token, hasViewedToEnd: hasViewedToEnd)
    }

    func acknowledgeIntentionalViewingPosition() {
        cancelPendingRestart()
        suppressesUnresolvedInitialProgress = false
        openingPosition = nil
    }

    func didPresent() {
        config.presentation?.didPresent()
    }

    private func enqueue(_ update: @escaping PlayerPersistenceUpdates.Operation) {
        if let presentation = config.presentation {
            presentation.enqueueWhenPresented(update)
        } else {
            PlayerPersistenceUpdates.viewing.enqueue(update)
        }
    }

    func prepareOpeningUpdate(historyAvailable: Bool) -> PlayerPersistenceUpdates.Operation {
        guard historyAvailable else {
            suppressesUnresolvedInitialProgress = true
            return {}
        }
        guard !isInsertedWidgetToken(pagePosition: .initial),
              let position = progress(pagePosition: .initial) else { return {} }
        openingPosition = position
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
        guard let position, position != openingPosition else { return }
        openingPosition = nil
        enqueue(tracker.prepareViewingUpdate(position))
    }

    func pageLabel(pagePosition: PlayerPagePosition) -> String? {
        guard let context = collectionTokenContext(pagePosition: pagePosition) else { return nil }
        return Strings.pagePosition(current: context.tokenIndex + 1, total: context.tokenCount)
    }

    func isInsertedWidgetToken(pagePosition: PlayerPagePosition) -> Bool {
        activeWidgetTokenInsertion != nil && pagePosition == .initial
    }

    func getToken(pagePosition: PlayerPagePosition) -> GeneratedToken? {
        guard let token = token(for: pagePosition) else { return nil }
        latest = (pagePosition, token)
        return token
    }

    private func token(for pagePosition: PlayerPagePosition) -> GeneratedToken? {
        if let latest, latest.page == pagePosition { return latest.token }
        if isInsertedWidgetToken(pagePosition: pagePosition) {
            return activeWidgetTokenInsertion?.insertedToken
        }
        guard let tokenIndex = tokenIndex(pagePosition: pagePosition) else {
            return nil
        }
        return source.generateToken(at: tokenIndex)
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
