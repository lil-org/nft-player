// ∅ 2026 lil org

#if os(macOS) || os(tvOS)
import Foundation
import Observation
import PlayerSync

@MainActor @Observable
final class PlayerModel {
    let playback: PlayerPlaybackSession
    private let bookmarkController = PlayerBookmarkController()
    private(set) var currentToken: GeneratedToken {
        didSet {
            bookmarkController.updateTarget(currentBookmarkTarget)
        }
    }
    private(set) var isCurrentTokenInsertedWidgetToken: Bool

    var widgetTokenInsertion: PlayerWidgetTokenInsertion? { playback.activeWidgetTokenInsertion }
    var suppressesUnresolvedInitialProgress: Bool { playback.suppressesUnresolvedInitialProgress }

    convenience init(collectionId: String, initialProgress: PlayerViewingProgress?) {
        self.init(playback: PlayerPlaybackSession(collectionId: collectionId, initialProgress: initialProgress))
    }

    convenience init(widgetTokenInsertion: PlayerWidgetTokenInsertion) {
        self.init(playback: PlayerPlaybackSession(
            config: .init(widgetTokenInsertion: widgetTokenInsertion)
        ))
    }

    init(playback: PlayerPlaybackSession) {
        self.playback = playback
        self.currentToken = playback.getToken(pagePosition: .initial)
        self.isCurrentTokenInsertedWidgetToken = playback.isInsertedWidgetToken(pagePosition: .initial)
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
        acknowledgeIntentionalViewingPosition()
        isCurrentTokenInsertedWidgetToken = isInsertedWidgetToken
        if tokenChanged {
            currentToken = token
        }
    }
#endif

    func navigate(_ direction: PlaybackNavigationDirection) -> Bool {
        guard let currentContext else { return false }
        let page = isCurrentTokenInsertedWidgetToken
            ? PlayerPagePosition.initial
            : playback.pagePosition(forTokenIndex: currentContext.tokenIndex)
        guard let next = playback.destination(from: page, direction: direction) else { return false }
        let token = playback.getToken(pagePosition: next)
        guard !token.fullCollectionId.isEmpty else { return false }
        acknowledgeIntentionalViewingPosition()
        isCurrentTokenInsertedWidgetToken = playback.isInsertedWidgetToken(pagePosition: next)
        currentToken = token
        return true
    }

    func acknowledgeIntentionalViewingPosition() {
        playback.acknowledgeIntentionalViewingPosition()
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
        completion: PlayerBookmarkController.ToggleCompletion? = nil
    ) {
        bookmarkController.toggle(completion: completion)
    }

    func refreshCurrentTokenBookmarkState() async {
        await bookmarkController.refresh()
    }

    var currentProgress: PlayerViewingPosition? {
        guard !suppressesUnresolvedInitialProgress, !isCurrentTokenInsertedWidgetToken,
              let context = currentContext else { return nil }
        return PlayerViewingPosition(context: context, token: currentToken)
    }

    func prepareOpeningUpdate() -> PlayerPersistenceUpdates.Operation {
        playback.prepareOpeningUpdate()
    }

    func markViewed(_ position: PlayerViewingPosition?) {
        playback.markViewed(position)
    }

#if os(macOS)
    func viewingProgress(
        collectionId: String,
        tokenIndex: Int,
        hasViewedToEnd: Bool
    ) -> PlayerViewingPosition? {
        guard !suppressesUnresolvedInitialProgress, !collectionId.isEmpty else { return nil }
        let tokenCount = CollectionCatalog.tokenCount(specificCollectionId: collectionId)
        guard tokenCount > 0,
              (0..<tokenCount).contains(tokenIndex),
              let identity = CollectionCatalog.tokenIdentity(
                  specificCollectionId: collectionId,
                  tokenIndex: tokenIndex
              ) else {
            return nil
        }

        return PlayerViewingPosition(
            collectionId: collectionId,
            collectionName: identity.collectionName,
            tokenId: identity.tokenId,
            tokenIndex: tokenIndex,
            tokenCount: tokenCount,
            hasViewedToEnd: hasViewedToEnd
        )
    }

    @discardableResult
    func restartCollection(
        ifCurrent shouldCommit: @escaping @MainActor () -> Bool,
        onCommit: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        playback.restart(ifCurrent: shouldCommit) { [weak self] _, first in
            guard let self else { return }
            isCurrentTokenInsertedWidgetToken = false
            currentToken = first
            onCommit()
        }
    }

    func cancelPendingCollectionRestart() {
        playback.cancelPendingRestart()
    }

    @discardableResult
    func exitWidgetTokenInsertion(selectingTokenAt tokenIndex: Int) -> Bool {
        guard let widgetTokenInsertion,
              let token = CollectionCatalog.generateToken(
                specificCollectionId: widgetTokenInsertion.collectionId,
                tokenIndex: tokenIndex
              ) else { return false }

        playback.exitWidgetInsertion(anchoringAt: tokenIndex)
        acknowledgeIntentionalViewingPosition()
        showPagedToken(token)
        return true
    }
#endif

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
#endif
