// ∅ 2026 lil org

import Foundation
import PlayerMediaCache
import PlayerSync
import Observation

typealias MacPlayerDisplayMode = PlayerDisplayMode

enum MacRoute: Hashable {
    case collections
    case opening(destinationId: UUID, mode: MacPlayerDisplayMode)
    case player(sessionId: UUID, mode: MacPlayerDisplayMode)

    var displayMode: MacPlayerDisplayMode? {
        switch self {
        case .collections, .opening:
            return nil
        case let .player(_, mode):
            return mode
        }
    }

    var sessionId: UUID? {
        switch self {
        case .collections, .opening:
            return nil
        case let .player(sessionId, _):
            return sessionId
        }
    }
}

enum MacRouteTransition {
    /// Slide, the way a navigation push/pop looks.
    case slide
    /// The container already animated the change itself (hero card zoom), or none is wanted.
    case none
}

final class MacPlayerSession {

    let id = UUID()
    let playerModel: PlayerModel
    let collectionId: String
    let collectionName: String
    let tokenCount: Int
    let supportsCollectionBrowser: Bool

    init(playerModel: PlayerModel) {
        self.playerModel = playerModel
        let source = playerModel.playback.source
        collectionId = source.id
        collectionName = playerModel.currentToken.collectionName
        tokenCount = source.tokenCount
        supportsCollectionBrowser = PlayerCollectionBrowserSupport.isAvailable(forCollectionId: source.id)
    }

    var initialTokenIndex: Int {
        playerModel.widgetTokenInsertion?.anchorTokenIndex
            ?? playerModel.currentContext?.tokenIndex
            ?? 0
    }

    var collectionBrowserTokenIndex: Int? {
        if playerModel.isCurrentTokenInsertedWidgetToken,
           let widgetTokenInsertion = playerModel.widgetTokenInsertion,
           widgetTokenInsertion.collectionId == collectionId,
           (0..<tokenCount).contains(widgetTokenInsertion.anchorTokenIndex) {
            return widgetTokenInsertion.anchorTokenIndex
        }

        guard let context = playerModel.currentContext,
              context.collectionId == collectionId,
              (0..<tokenCount).contains(context.tokenIndex) else {
            return nil
        }
        return context.tokenIndex
    }

}

/// Single source of truth for what the one macOS window is showing.
/// The AppKit container reconciles its view controller stack against `route`.
@MainActor
@Observable
final class MacNavigationModel {

    static let shared = MacNavigationModel()

    let collectionPreparation = CollectionPreparationState()
    let playerPresentationGate = PlayerPresentationRequestGate()

    private(set) var route: MacRoute = .collections
    private(set) var title = Strings.nftPlayer
    private(set) var canBookmarkCurrentToken = false
    private(set) var canToggleCurrentTokenBookmark = false
    private(set) var isCurrentTokenBookmarked = false
    private(set) var canGoToPreviousPage = false
    private(set) var canGoToNextPage = false
    private(set) var canUseMediaFile = false
    private(set) var canViewOnBlockExplorer = false

    private(set) var session: MacPlayerSession?
    private(set) var openingDestination: CollectionOpeningDestination?
    private(set) var routeTransition: MacRouteTransition = .none
    weak var commands: MacNavigationCommands?

    private var preloadedCollectionId: String?
    private var browserFocusTokenIndex: Int?
    private var isChromeRefreshScheduled = false

    func presentOpening(
        _ destination: CollectionOpeningDestination,
        transition: MacRouteTransition
    ) {
        releaseSession()
        openingDestination = destination
        let mode: MacPlayerDisplayMode
        switch destination.layout {
        case .browser:
            mode = .collectionBrowser
        case .artwork:
            mode = .onePerPage
        }
        setRoute(.opening(destinationId: destination.id, mode: mode), transition: transition)
    }

    func updateOpeningInitialTokenIndex(_ index: Int, collectionId: String) {
        guard let openingDestination,
              openingDestination.collectionId == collectionId else { return }
        self.openingDestination = openingDestination.withInitialTokenIndex(index)
    }

    func present(playerModel: PlayerModel, transition: MacRouteTransition = .slide) {
        openingDestination = nil
        let session = MacPlayerSession(playerModel: playerModel)
        let mode = MacPlayerDisplayMode.initialMode(
            hasWidgetTokenInsertion: playerModel.widgetTokenInsertion != nil,
            collectionBrowserAvailable: session.supportsCollectionBrowser
        )
        adopt(session: session)
        browserFocusTokenIndex = session.initialTokenIndex
        setRoute(.player(sessionId: session.id, mode: mode), transition: transition)
    }

    func showCollections(transition: MacRouteTransition = .slide) {
        guard commands?.isNavigationTransitionInFlight != true,
              route != .collections else {
            cancelPendingPlayerPreparation()
            return
        }
        cancelPendingPlayerPresentation()
        setRoute(.collections, transition: transition)
    }

    func resetToCollections() {
        cancelPendingPlayerPresentation()
        guard route != .collections else { return }
        setRoute(.collections, transition: .none)
    }

    func handleMainWindowWillClose() {
        cancelPendingPlayerPresentation()
        let commands = commands
        setRoute(.collections, transition: .none)
        commands?.prepareForWindowClose()
        DownloadableMediaCache.shared.cancelAllDownloads()
    }

    func showCollectionBrowser(transition: MacRouteTransition = .slide) {
        guard let session, session.supportsCollectionBrowser else {
            showCollections()
            return
        }
        cancelPendingPlayerPreparation()
        setRoute(.player(sessionId: session.id, mode: .collectionBrowser), transition: transition)
    }

    func showOnePerPage(transition: MacRouteTransition = .slide) {
        cancelPendingPlayerPreparation()
        guard let session else { return }
        setRoute(.player(sessionId: session.id, mode: .onePerPage), transition: transition)
    }

    func goBack() {
        if openingDestination != nil || playerPresentationGate.isAwaitingPresentation {
            cancelPendingPlayerPresentation()
            setRoute(.collections, transition: .slide)
            return
        }
        cancelPendingPlayerPreparation()
        if commands?.navigateBackWithHeroTransition() == true { return }

        switch route {
        case .collections, .opening:
            break
        case let .player(_, mode):
            if mode == .onePerPage, session?.supportsCollectionBrowser == true {
                showCollectionBrowser()
            } else {
                showCollections()
            }
        }
    }

    private func cancelPendingPlayerPreparation() {
        collectionPreparation.cancel()
        playerPresentationGate.cancelPendingPreparation()
    }

    private func cancelPendingPlayerPresentation() {
        collectionPreparation.cancel()
        playerPresentationGate.cancel()
    }

    func updateBrowserFocus(tokenIndex: Int?) {
        guard browserFocusTokenIndex != tokenIndex else { return }
        browserFocusTokenIndex = tokenIndex
        guard route.displayMode == .collectionBrowser else { return }
        scheduleChromeRefresh()
    }

    func toggleCurrentTokenBookmark() {
        session?.playerModel.toggleCurrentTokenBookmark { [weak self] _, _ in
            self?.refreshChrome()
        }
    }

    /// Re-reads the state that lives on the container (paging availability, media
    /// actions). Called once a screen is on stage, since `commands` is not observable.
    func refreshCommandState() {
        scheduleChromeRefresh()
    }

    private func setRoute(_ route: MacRoute, transition: MacRouteTransition) {
        routeTransition = transition
        if route == .collections {
            releaseSession()
            openingDestination = nil
        }
        self.route = route
        refreshChrome()
    }

    private func adopt(session: MacPlayerSession) {
        self.session = session
        preloadDependencies(for: session.playerModel.currentToken.fullCollectionId)
        observePlayerModel(session.playerModel, sessionId: session.id)
    }

    private func releaseSession() {
        browserFocusTokenIndex = nil
        preloadedCollectionId = nil
        session = nil
    }

    private func preloadDependencies(for collectionId: String) {
        guard preloadedCollectionId != collectionId else { return }
        preloadedCollectionId = collectionId
        guard TokenGenerator.needsArtworkPreparation(collectionId: collectionId) else { return }
        Task {
            try? await ArtworkContentResolver.prepareCollection(collectionId: collectionId)
        }
    }

    private func observePlayerModel(_ playerModel: PlayerModel, sessionId: UUID) {
        withObservationTracking {
            _ = playerModel.currentToken
            _ = playerModel.isCurrentTokenBookmarked
            _ = playerModel.canToggleCurrentTokenBookmark
            _ = playerModel.isCurrentTokenInsertedWidgetToken
        } onChange: { [weak self, weak playerModel] in
            Task { @MainActor in
                guard let self,
                      let playerModel,
                      self.session?.id == sessionId else {
                    return
                }
                self.preloadDependencies(for: playerModel.currentToken.fullCollectionId)
                self.refreshChrome()
                self.observePlayerModel(playerModel, sessionId: sessionId)
            }
        }
    }

    /// Coalesced, next-turn refresh. The container drives these from inside SwiftUI's
    /// own update pass (`updateNSViewController`), and publishing from there is
    /// undefined behaviour, so the mutation is pushed to the following turn.
    private func scheduleChromeRefresh() {
        guard !isChromeRefreshScheduled else { return }
        isChromeRefreshScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            self.isChromeRefreshScheduled = false
            self.refreshChrome()
        }
    }

    private func refreshChrome() {
        title = makeTitle()
        let playerModel = session?.playerModel
        let isOnePerPage = route.displayMode == .onePerPage
        canBookmarkCurrentToken = isOnePerPage && playerModel?.canBookmarkCurrentToken == true
        canToggleCurrentTokenBookmark = canBookmarkCurrentToken
            && playerModel?.canToggleCurrentTokenBookmark == true
        isCurrentTokenBookmarked = canBookmarkCurrentToken
            && playerModel?.isCurrentTokenBookmarked == true
        canGoToPreviousPage = isOnePerPage && commands?.canGoToPreviousPage == true
        canGoToNextPage = isOnePerPage && commands?.canGoToNextPage == true
        let target = commands?.mediaTarget(browserFocus: browserFocusTokenIndex)
        canUseMediaFile = target?.downloadableMediaDescriptor != nil
        canViewOnBlockExplorer = target?.url != nil
    }

    private func makeTitle() -> String {
        switch route {
        case .collections:
            return Strings.nftPlayer
        case .opening:
            return openingDestination?.title ?? Strings.nftPlayer
        case let .player(_, mode):
            guard let session else { return Strings.nftPlayer }
            switch mode {
            case .onePerPage:
                return session.playerModel.playerWindowTitle
            case .collectionBrowser:
                let baseTitle = session.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = baseTitle.isEmpty ? Strings.nftPlayer : baseTitle
                guard let browserFocusTokenIndex, session.tokenCount > 0 else { return name }
                let pagePosition = Strings.pagePosition(
                    current: browserFocusTokenIndex + 1,
                    total: session.tokenCount
                )
                return "\(name) \(pagePosition)"
            }
        }
    }

}
