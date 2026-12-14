// ∅ 2026 lil org

import Foundation
import Observation

@MainActor @Observable
final class PlayerModel {
    
    private(set) var widgetTokenInsertion: PlayerWidgetTokenInsertion?
    
    private(set) var currentToken: GeneratedToken {
        didSet {
            bookmarkController.updateTarget(currentBookmarkTarget)
        }
    }
    private(set) var isCurrentTokenInsertedWidgetToken = false
    private let bookmarkController = PlayerBookmarkController()
    private let viewingSessionTracker: PlayerViewingSessionTracker
    @ObservationIgnored private(set) var suppressesUnresolvedInitialProgress: Bool

#if os(tvOS)
    @ObservationIgnored private lazy var history = [currentToken]
    @ObservationIgnored private var currentIndex = 0
    private static let historyTrimThreshold = 23
    private static let retainedHistoryCount = 10
#elseif os(macOS)
    @ObservationIgnored private var restartRequestGeneration: UInt = 0
#endif

    enum Opening {
        case resume(fallback: PlayerViewingProgress?)
        case shuffle
    }

    static func restore(
        collectionId: String,
        opening: Opening,
        isCurrent: () -> Bool
    ) async -> PlayerModel? {
        await PlayerPersistenceUpdates.flush()
        guard isCurrent(), !Task.isCancelled else { return nil }
        let latest = await PlayerViewingProgressStore.shared.progress(collectionId: collectionId)
        guard isCurrent(), !Task.isCancelled else { return nil }
        let progress: PlayerViewingProgress?
        switch opening {
        case let .resume(fallback):
            progress = latest ?? fallback
        case .shuffle:
            progress = latest?.isComplete == false ? latest : nil
        }
        return PlayerModel(collectionId: collectionId, initialProgress: progress)
    }

    init(collectionId: String, initialProgress: PlayerViewingProgress?) {
        let source = PlayerTokenPagingDataSource(
            collectionId: collectionId,
            initialProgress: initialProgress
        )
        self.currentToken = source.getToken(pagePosition: .initial)
        self.suppressesUnresolvedInitialProgress = source.suppressesUnresolvedInitialProgress
        self.widgetTokenInsertion = nil
        self.viewingSessionTracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId
        )
        configureBookmarkState()
    }

    init(widgetTokenInsertion: PlayerWidgetTokenInsertion) {
        self.currentToken = widgetTokenInsertion.insertedToken
        self.widgetTokenInsertion = widgetTokenInsertion
        self.isCurrentTokenInsertedWidgetToken = true
        self.suppressesUnresolvedInitialProgress = !widgetTokenInsertion.isAnchorProgressResolved
        self.viewingSessionTracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: widgetTokenInsertion.collectionId
        )
        configureBookmarkState()
    }

#if os(macOS)
    var playerWindowTitle: String {
        playerWindowTitle(for: currentToken)
    }

    func playerWindowTitle(for token: GeneratedToken) -> String {
        let collectionName = token.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = token.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseTitle: String
        if !collectionName.isEmpty {
            baseTitle = collectionName
        } else if !displayName.isEmpty {
            baseTitle = displayName
        } else {
            baseTitle = Strings.nftPlayer
        }

        guard let tokenContext = CollectionCatalog.tokenContext(for: token) else {
            return baseTitle
        }

        let pagePosition = Strings.pagePosition(
            current: tokenContext.tokenIndex + 1,
            total: tokenContext.tokenCount
        )
        return "\(baseTitle) \(pagePosition)"
    }

    func showPagedToken(_ token: GeneratedToken, isInsertedWidgetToken: Bool = false) {
        let tokenChanged = currentToken != token
        guard tokenChanged || isCurrentTokenInsertedWidgetToken != isInsertedWidgetToken else { return }
        cancelPendingCollectionRestart()
        acknowledgeIntentionalViewingPosition()
        setCurrentTokenInsertedWidgetToken(isInsertedWidgetToken)
        if tokenChanged {
            currentToken = token
        }
    }
#elseif os(tvOS)
    func goBack() -> Bool {
        if currentIndex > 0 {
            currentIndex -= 1
            currentToken = history[currentIndex]
        } else {
            guard let previousToken = adjacentToken(offset: -1) else { return false }
            history.insert(previousToken, at: 0)
            currentToken = previousToken
            trimHistoryAfterCurrentIfNeeded()
        }
        acknowledgeIntentionalViewingPosition()
        return true
    }

    func goForward() -> Bool {
        if currentIndex < history.count - 1 {
            currentIndex += 1
            currentToken = history[currentIndex]
        } else {
            guard let nextToken = adjacentToken(offset: 1) else { return false }
            history.append(nextToken)
            currentIndex = history.count - 1
            currentToken = nextToken
            trimHistoryBeforeCurrentIfNeeded()
        }
        acknowledgeIntentionalViewingPosition()
        return true
    }
#endif

    func acknowledgeIntentionalViewingPosition() {
        suppressesUnresolvedInitialProgress = false
    }

    var currentContext: PlayerTokenContext? {
        CollectionCatalog.tokenContext(for: currentToken)
    }

    var isCurrentCollectionComplete: Bool {
        guard !isCurrentTokenInsertedWidgetToken, let currentContext else { return false }
        return currentContext.tokenIndex == currentContext.tokenCount - 1
    }

    var canBookmarkCurrentToken: Bool {
        Self.canBookmark(token: currentToken)
    }

    var canToggleCurrentTokenBookmark: Bool {
        canBookmarkCurrentToken && bookmarkController.canToggle
    }

    var isCurrentTokenBookmarked: Bool {
        bookmarkController.isBookmarked
    }

    func toggleCurrentTokenBookmark(
        completion: (@MainActor @Sendable (BookmarkTarget, Bool) -> Void)? = nil
    ) {
        bookmarkController.toggle(completion: completion)
    }

    func refreshCurrentTokenBookmarkState() async {
        await bookmarkController.refresh()
    }

    var currentProgress: PlayerViewingProgress? {
        guard !suppressesUnresolvedInitialProgress else { return nil }
        if isCurrentTokenInsertedWidgetToken, let widgetTokenInsertion {
            return widgetTokenInsertion.automaticAnchorProgress()
        }
        guard let context = currentContext else { return nil }
        return PlayerViewingProgress(
            collectionId: context.collectionId,
            collectionName: currentToken.collectionName,
            tokenId: currentToken.id,
            tokenIndex: context.tokenIndex,
            tokenCount: context.tokenCount,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
    }

    func markViewed(_ progress: PlayerViewingProgress) async {
        await viewingSessionTracker.markViewed(progress)
    }

#if os(macOS)
    func viewingProgress(
        collectionId: String,
        tokenIndex: Int,
        hasViewedToEnd: Bool
    ) -> PlayerViewingProgress? {
        guard !suppressesUnresolvedInitialProgress, !collectionId.isEmpty else { return nil }
        let tokenCount = Self.tokenCount(specificCollectionId: collectionId)
        guard tokenCount > 0,
              (0..<tokenCount).contains(tokenIndex),
              let identity = CollectionCatalog.tokenIdentity(
                  specificCollectionId: collectionId,
                  tokenIndex: tokenIndex
              ) else {
            return nil
        }

        return PlayerViewingProgress(
            collectionId: collectionId,
            collectionName: identity.collectionName,
            tokenId: identity.tokenId,
            tokenIndex: tokenIndex,
            tokenCount: tokenCount,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress),
            hasViewedToEnd: hasViewedToEnd
        )
    }

    func restartCollection(
        ifCurrent shouldCommit: @escaping @MainActor @Sendable () -> Bool,
        onCommit: @escaping @MainActor @Sendable () -> Void
    ) {
        guard !currentToken.fullCollectionId.isEmpty,
              let firstToken = Self.generateToken(specificCollectionId: currentToken.fullCollectionId, tokenIndex: 0) else {
            return
        }

        let collectionId = currentToken.fullCollectionId
        let startingToken = currentToken
        let requestGeneration = advanceRestartRequestGeneration()
        let viewingSessionTracker = self.viewingSessionTracker
        Task { [weak self] in
            let update = await viewingSessionTracker.prepareRestartUpdate(collectionId: collectionId)
            guard let self,
                  restartRequestGeneration == requestGeneration,
                  currentToken == startingToken,
                  shouldCommit() else {
                return
            }

            restartRequestGeneration &+= 1
            PlayerPersistenceUpdates.enqueue {
                await viewingSessionTracker.beginRestart(update: update)
            }
            acknowledgeIntentionalViewingPosition()
            clearWidgetTokenInsertion()
            currentToken = firstToken
            onCommit()
        }
    }

    func cancelPendingCollectionRestart() {
        restartRequestGeneration &+= 1
    }

    @discardableResult
    func exitWidgetTokenInsertion(selectingTokenAt tokenIndex: Int) -> Bool {
        guard let widgetTokenInsertion else { return false }
        let tokenCount = Self.tokenCount(specificCollectionId: widgetTokenInsertion.collectionId)
        guard (0..<tokenCount).contains(tokenIndex),
              let token = Self.generateToken(
                specificCollectionId: widgetTokenInsertion.collectionId,
                tokenIndex: tokenIndex
              ) else {
            return false
        }

        acknowledgeIntentionalViewingPosition()
        clearWidgetTokenInsertion()
        showPagedToken(token)
        return true
    }

    private func clearWidgetTokenInsertion() {
        widgetTokenInsertion = nil
        setCurrentTokenInsertedWidgetToken(false)
    }

    private func setCurrentTokenInsertedWidgetToken(_ isInsertedWidgetToken: Bool) {
        guard isCurrentTokenInsertedWidgetToken != isInsertedWidgetToken else { return }
        isCurrentTokenInsertedWidgetToken = isInsertedWidgetToken
    }

    @discardableResult
    private func advanceRestartRequestGeneration() -> UInt {
        restartRequestGeneration &+= 1
        return restartRequestGeneration
    }
#elseif os(tvOS)
    private func trimHistoryBeforeCurrentIfNeeded() {
        guard history.count > Self.historyTrimThreshold else { return }

        let removedCount = history.count - Self.retainedHistoryCount
        history.removeFirst(removedCount)
        currentIndex = max(currentIndex - removedCount, 0)
    }

    private func trimHistoryAfterCurrentIfNeeded() {
        guard history.count > Self.historyTrimThreshold else { return }

        history.removeLast(history.count - Self.retainedHistoryCount)
        currentIndex = min(currentIndex, history.count - 1)
    }

    private func adjacentToken(offset: Int) -> GeneratedToken? {
        if isCurrentTokenInsertedWidgetToken,
           let widgetTokenInsertion {
            guard let targetIndex = widgetTokenInsertion.tokenIndex(
                adjacentToInsertedTokenBy: offset
            ),
                  targetIndex >= 0,
                  targetIndex < widgetTokenInsertion.anchorProgress.tokenCount else {
                return nil
            }
            return Self.generateToken(specificCollectionId: widgetTokenInsertion.collectionId, tokenIndex: targetIndex)
        }

        guard let currentContext else { return nil }
        let targetIndex = currentContext.tokenIndex + offset
        guard targetIndex >= 0, targetIndex < currentContext.tokenCount else { return nil }
        return Self.generateToken(specificCollectionId: currentContext.collectionId, tokenIndex: targetIndex)
    }
#endif

    private static func tokenCount(specificCollectionId: String) -> Int {
        CollectionCatalog.tokenCount(specificCollectionId: specificCollectionId)
    }

    private static func generateToken(specificCollectionId: String, tokenIndex: Int) -> GeneratedToken? {
        CollectionCatalog.generateToken(specificCollectionId: specificCollectionId, tokenIndex: tokenIndex)
    }

    private func configureBookmarkState() {
        bookmarkController.updateTarget(currentBookmarkTarget)
        bookmarkController.start()
    }

    private static func canBookmark(token: GeneratedToken) -> Bool {
        !token.fullCollectionId.isEmpty && !token.id.isEmpty
    }

    private var currentBookmarkTarget: BookmarkTarget? {
        guard canBookmarkCurrentToken else { return nil }
        return BookmarkTarget(
            collectionId: currentToken.fullCollectionId,
            tokenId: currentToken.id
        )
    }

    typealias BookmarkTarget = PlayerBookmarkPresentationState.Target

}
