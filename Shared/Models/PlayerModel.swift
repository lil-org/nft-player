// ∅ 2026 lil org

#if os(macOS) || os(tvOS)
import Foundation
import Observation
import PlayerSync
import PlayerPlayback

@MainActor @Observable
final class PlayerModel {
    let playback: PlayerPlaybackSession
    private let bookmarkController = PlayerBookmarkController()
    private(set) var currentPage: PlayerPlaybackPage {
        didSet {
            if oldValue.bookmarkTarget != currentPage.bookmarkTarget {
                bookmarkController.updateTarget(currentPage.bookmarkTarget)
            }
        }
    }

    var currentToken: GeneratedToken { currentPage.token }
    var widgetTokenInsertion: PlayerWidgetTokenInsertion? { playback.activeWidgetTokenInsertion }
    var suppressesUnresolvedInitialProgress: Bool { playback.suppressesUnresolvedInitialProgress }

    init(playback: PlayerPlaybackSession) {
        self.playback = playback
        currentPage = playback.initialPage
        bookmarkController.updateTarget(currentPage.bookmarkTarget)
        bookmarkController.start()
    }

#if os(macOS)
    var playerWindowTitle: String {
        let collectionName = currentToken.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = currentToken.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseTitle: String
        if !collectionName.isEmpty {
            baseTitle = collectionName
        } else if !displayName.isEmpty {
            baseTitle = displayName
        } else {
            baseTitle = Strings.nftPlayer
        }

        return "\(baseTitle) \(currentPage.pageLabel)"
    }
#endif

    func display(_ page: PlayerPlaybackPage) {
        guard playback.isCurrent(page), currentPage != page else { return }
        acknowledgeIntentionalViewingPosition()
        currentPage = page
    }

    func navigate(_ direction: PlayerPagerDirection) -> Bool {
        guard let destination = currentPage.destination(direction),
              let page = playback.page(at: destination) else { return false }
        display(page)
        return true
    }

    func acknowledgeIntentionalViewingPosition() {
        playback.acknowledgeIntentionalViewingPosition()
    }

    var canBookmarkCurrentToken: Bool {
        currentPage.bookmarkTarget != nil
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
        guard !currentPage.isInsertedWidgetToken else { return nil }
        return playback.progress(for: currentPage)
    }

#if os(macOS)
    func browserPage(at tokenIndex: Int) -> PlayerPlaybackPage? {
        guard !suppressesUnresolvedInitialProgress, let position = playback.pagePosition(forTokenIndex: tokenIndex) else { return nil }
        return playback.page(at: position)
    }

    @discardableResult
    func restartCollection(
        ifCurrent shouldCommit: @escaping @MainActor () -> Bool,
        onCommit: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        playback.restart(ifCurrent: shouldCommit) { [weak self] first in
            guard let self else { return }
            currentPage = first
            onCommit()
        }
    }

    func cancelPendingCollectionRestart() {
        playback.cancelPendingRestart()
    }

    @discardableResult
    func commitWidgetExit(_ preparation: PlayerCollectionBrowsePreparation) -> Bool {
        guard widgetTokenInsertion != nil, preparation.sourcePage == currentPage,
              case let .resolved(position) = playback.commitCollectionBrowse(preparation),
              let page = playback.page(at: position) else { return false }
        currentPage = page
        return true
    }
#endif
}
#endif
