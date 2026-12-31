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

    var pageLabel: String { Strings.pagePosition(current: tokenIndex + 1, total: tokenCount) }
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

    private var order: PlayerPageOrder? {
        guard initialTokenIndex >= 0, initialTokenIndex < itemCount else { return nil }
        return PlayerPageOrder(anchorIndex: initialTokenIndex)
    }

    func pagePosition(forTokenIndex tokenIndex: Int) -> PlayerPagePosition? {
        guard tokenIndex >= 0, tokenIndex < itemCount else { return nil }
        return order?.position(forTokenIndex: tokenIndex)
    }

    func pageLabel(for position: PlayerPagePosition) -> String? {
        guard let index = order?.tokenIndex(for: position), index < itemCount else { return nil }
        return PlayerTokenContext(collectionId: collectionId, tokenIndex: index, tokenCount: itemCount).pageLabel
    }
}

nonisolated struct PlayerCollectionBrowsePreparation: Hashable, Sendable {
    let sourcePage: PlayerPlaybackPage
    let snapshot: PlayerCollectionBrowseSnapshot
    let focusedTokenIndex: Int
}

nonisolated struct PlayerPlaybackPage: Hashable, Sendable {
    fileprivate let sessionID: UUID
    fileprivate let navigation: PlayerPageNavigation
    let token: GeneratedToken
    let context: PlayerTokenContext

    fileprivate init(sessionID: UUID, navigation: PlayerPageNavigation, token: GeneratedToken, tokenCount: Int) {
        self.sessionID = sessionID
        self.navigation = navigation
        self.token = token
        context = PlayerTokenContext(
            collectionId: token.fullCollectionId, tokenIndex: navigation.tokenIndex, tokenCount: tokenCount
        )
    }

    var position: PlayerPagePosition { navigation.position }
    var previousPosition: PlayerPagePosition? { navigation.previousPosition }
    var nextPosition: PlayerPagePosition? { navigation.nextPosition }
    var canGoBack: Bool { previousPosition != nil }
    var canGoForward: Bool { nextPosition != nil }
    var isInsertedWidgetToken: Bool { navigation.isInserted }
    var browserTokenIndex: Int { isInsertedWidgetToken ? navigation.order.anchorIndex : context.tokenIndex }
    var isCollectionComplete: Bool { navigation.isCollectionComplete }
    var pageLabel: String { context.pageLabel }

    var bookmarkTarget: PlayerBookmarkPresentationState.Target? {
        guard !context.collectionId.isEmpty, !token.id.isEmpty else { return nil }
        return .init(collectionId: context.collectionId, tokenId: token.id)
    }

    func destination(_ direction: PlayerPagerDirection) -> PlayerPagePosition? {
        navigation.destination(direction)
    }
}

@MainActor
final class PlayerPlaybackSession {
    let config: PlayerPlaybackConfiguration
    let initialPage: PlayerPlaybackPage
    var source: CollectionCatalog.Source { config.source }
    var initialToken: GeneratedToken { initialPage.token }
    var preparedCollection: PreparedCollection? { source.preparedCollection }
    var playableTokenBounds: ClosedRange<Int> { config.playableTokenBounds }
    var activeWidgetTokenInsertion: PlayerWidgetTokenInsertion? {
        order.insertedIndex == nil ? nil : config.widgetTokenInsertion
    }

    private var order: PlayerPageOrder
    private var latestPage: PlayerPlaybackPage?
    private let mediaWindowBuilder: PlayerMediaWindowBuilder
    private let tracker: any PlayerViewingSessionTracking
    private var openingPosition: PlayerViewingPosition?
    private var restartGeneration: UInt = 0
    private(set) var suppressesUnresolvedInitialProgress: Bool

    init(config: PlayerPlaybackConfiguration, tracker: (any PlayerViewingSessionTracking)? = nil) {
        self.config = config
        order = config.initialNavigation.order
        initialPage = PlayerPlaybackPage(
            sessionID: UUID(), navigation: config.initialNavigation,
            token: config.initialToken, tokenCount: config.source.tokenCount
        )
        suppressesUnresolvedInitialProgress = config.suppressesUnresolvedInitialProgress
        mediaWindowBuilder = PlayerMediaWindowBuilder(source: config.source)
        self.tracker = tracker ?? PlayerViewingSessionTracker(continueViewingCollectionId: config.collectionId)
    }

    var pageBounds: ClosedRange<Int>? { order.bounds(for: playableTokenBounds) }
    var startPagePosition: PlayerPagePosition? { order.position(forTokenIndex: playableTokenBounds.lowerBound) }

    func isCurrent(_ page: PlayerPlaybackPage) -> Bool {
        page.sessionID == initialPage.sessionID && page.navigation.order == order
    }

    func cachedPage(at position: PlayerPagePosition) -> PlayerPlaybackPage? {
        if position == .initial, isCurrent(initialPage) { return initialPage }
        return latestPage?.position == position ? latestPage : nil
    }

    func page(at position: PlayerPagePosition) -> PlayerPlaybackPage? {
        if let page = cachedPage(at: position) { return page }
        guard let page = makePage(at: position, in: order) else { return nil }
        latestPage = page
        return page
    }

    private func makePage(at position: PlayerPagePosition, in order: PlayerPageOrder) -> PlayerPlaybackPage? {
        guard let navigation = order.navigation(
            at: position, within: playableTokenBounds, candidates: source.playbackCandidates,
            isPlayable: source.canGenerateToken(at:)
        ), let token = source.generateToken(at: navigation.tokenIndex) else { return nil }
        return PlayerPlaybackPage(
            sessionID: initialPage.sessionID, navigation: navigation, token: token, tokenCount: source.tokenCount
        )
    }

    func getToken(pagePosition: PlayerPagePosition) -> GeneratedToken? {
        page(at: pagePosition)?.token
    }

    func canRender(pagePosition: PlayerPagePosition) -> Bool {
        collectionTokenContext(pagePosition: pagePosition) != nil
    }

    func destination(from page: PlayerPagePosition, direction: PlayerPagerDirection) -> PlayerPagePosition? {
        if let snapshot = cachedPage(at: page) { return snapshot.destination(direction) }
        return order.destination(
            from: page, direction: direction, within: playableTokenBounds,
            candidates: source.playbackCandidates, isPlayable: source.canGenerateToken(at:)
        )
    }

    func pagePosition(forTokenIndex tokenIndex: Int) -> PlayerPagePosition? {
        guard (0..<source.tokenCount).contains(tokenIndex) else { return nil }
        return order.position(forTokenIndex: tokenIndex)
    }

    func isInsertedWidgetToken(pagePosition: PlayerPagePosition) -> Bool {
        order.isInserted(pagePosition)
    }

    func collectionTokenContext(pagePosition: PlayerPagePosition) -> PlayerTokenContext? {
        if let page = cachedPage(at: pagePosition) { return page.context }
        guard let index = order.tokenIndex(for: pagePosition), source.canGenerateToken(at: index) else { return nil }
        return PlayerTokenContext(collectionId: source.id, tokenIndex: index, tokenCount: source.tokenCount)
    }

    func pageLabel(pagePosition: PlayerPagePosition) -> String? {
        collectionTokenContext(pagePosition: pagePosition)?.pageLabel
    }

    private func browseSnapshot(anchoredAt index: Int) -> PlayerCollectionBrowseSnapshot {
        PlayerCollectionBrowseSnapshot(
            collectionId: source.id, itemCount: source.tokenCount,
            initialTokenIndex: index, preparedCollection: preparedCollection
        )
    }

    func collectionBrowseSnapshot() -> PlayerCollectionBrowseSnapshot? {
        guard order.insertedIndex == nil else { return nil }
        return browseSnapshot(anchoredAt: order.anchorIndex)
    }

    func prepareCollectionBrowse(containing position: PlayerPagePosition) -> PlayerCollectionBrowsePreparation? {
        guard let page = page(at: position) else { return nil }
        return prepareCollectionBrowse(from: page)
    }

    func prepareCollectionBrowse(from page: PlayerPlaybackPage) -> PlayerCollectionBrowsePreparation? {
        guard isCurrent(page) else { return nil }
        return PlayerCollectionBrowsePreparation(
            sourcePage: page,
            snapshot: collectionBrowseSnapshot() ?? browseSnapshot(anchoredAt: page.browserTokenIndex),
            focusedTokenIndex: page.browserTokenIndex
        )
    }

    func commitCollectionBrowse(
        _ preparation: PlayerCollectionBrowsePreparation
    ) -> PlayerCollectionBrowsePositionResolution {
        let page = preparation.sourcePage
        guard prepareCollectionBrowse(from: page) == preparation,
              let position = preparation.snapshot.pagePosition(forTokenIndex: preparation.focusedTokenIndex) else {
            return .unavailable
        }
        if order.insertedIndex != nil {
            cancelPendingRestart()
            order = PlayerPageOrder(anchorIndex: preparation.focusedTokenIndex)
            latestPage = nil
        }
        if !page.isInsertedWidgetToken { acknowledgeIntentionalViewingPosition() }
        return .resolved(position)
    }

    @discardableResult
    func restart(
        ifCurrent: @escaping @MainActor () -> Bool,
        onCommit: @escaping @MainActor (PlayerPlaybackPage) -> Void
    ) -> Task<Void, Never> {
        cancelPendingRestart()
        let generation = restartGeneration
        return Task { [weak self, tracker, collectionId = source.id] in
            let update = await tracker.prepareRestartUpdate(collectionId: collectionId)
            guard !Task.isCancelled, let self, restartGeneration == generation, ifCurrent() else { return }

            let index = playableTokenBounds.lowerBound
            let restartOrder = order.insertedIndex == nil ? order : PlayerPageOrder(anchorIndex: index)
            guard let position = restartOrder.position(forTokenIndex: index),
                  let first = makePage(at: position, in: restartOrder) else { return }
            order = restartOrder
            latestPage = first
            acknowledgeIntentionalViewingPosition()
            enqueue { await tracker.beginRestart(update: update, firstTokenIndex: index) }
            onCommit(first)
        }
    }

    func cancelPendingRestart() {
        restartGeneration &+= 1
    }

    private func mediaWindowPosition(for page: PlayerPlaybackPage) -> PlayerMediaWindowBuilder.Position? {
        guard isCurrent(page), source.hasMediaDescriptors else { return nil }
        return .init(
            collectionId: page.context.collectionId, tokenCount: page.context.tokenCount,
            order: page.navigation.order, page: page.position
        )
    }

    func downloadableMediaWindow(
        for page: PlayerPlaybackPage, direction: PlayerMediaPrefetchDirection
    ) -> PlayerDownloadableMediaWindow? {
        guard let position = mediaWindowPosition(for: page) else { return nil }
        return mediaWindowBuilder.makeWindow(at: position, direction: direction)
    }

    func downloadableMediaWindow(
        pagePosition: PlayerPagePosition, direction: PlayerMediaPrefetchDirection
    ) -> PlayerDownloadableMediaWindow? {
        guard source.hasMediaDescriptors, let page = page(at: pagePosition) else { return nil }
        return downloadableMediaWindow(for: page, direction: direction)
    }

#if os(macOS)
    func pageWindow<Page>(
        around position: PlayerPagePosition, pageAt: (PlayerPagePosition) -> Page?
    ) -> PlayerPageWindow<Page>? {
        guard let pageBounds else { return nil }
        let candidates = source.playbackCandidates
        return PlayerPageWindow(around: position, within: pageBounds, advance: { page, direction in
            order.destination(from: page, direction: direction, within: playableTokenBounds, candidates: candidates) { _ in true }
        }, pageAt: pageAt)
    }

    func previewNeighbor(
        for page: PlayerPlaybackPage, direction: PlayerMediaPrefetchDirection
    ) -> PlayerMediaDescriptor? {
        guard let position = mediaWindowPosition(for: page) else { return nil }
        return mediaWindowBuilder.previewNeighbor(at: position, direction: direction)
    }
#endif

    func progress(for page: PlayerPlaybackPage, hasViewedToEnd: Bool = false) -> PlayerViewingPosition? {
        guard isCurrent(page), page.position != .initial || !suppressesUnresolvedInitialProgress else { return nil }
        if page.isInsertedWidgetToken { return activeWidgetTokenInsertion?.automaticAnchorProgress }
        return PlayerViewingPosition(context: page.context, token: page.token, hasViewedToEnd: hasViewedToEnd)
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
        guard !initialPage.isInsertedWidgetToken,
              let position = progress(for: initialPage) else { return {} }
        openingPosition = position
        return tracker.prepareViewingUpdate(position)
    }

    @discardableResult
    func markViewed(_ page: PlayerPlaybackPage, hasViewedToEnd: Bool = false) -> PlayerViewingPosition? {
        guard let position = progress(for: page, hasViewedToEnd: hasViewedToEnd) else { return nil }
        guard !page.isInsertedWidgetToken else { return position }
        if page.position != .initial { acknowledgeIntentionalViewingPosition() }
        if position != openingPosition {
            openingPosition = nil
            enqueue(tracker.prepareViewingUpdate(position))
        }
        return position
    }
}
