import PlayerPlayback
import UIKit

final class MobilePlayerBrowserPageViewController: UIViewController {

    weak var modeController: MobilePlayerSessionModeController?
    var onAccessibilityEscape: (() -> Bool)?
    var onPlayerLayout: (() -> Void)?
    var browserPanGesture: UIPanGestureRecognizer { contentViewController.browserPanGesture }

    private let playbackSession: MobilePlaybackSession
    private let chrome: MobilePlayerChromeController
    private let contentViewController: VerticalCollectionBrowserViewController
    private let displayToken: @MainActor (PlayerPlaybackPage) -> GeneratedToken?
    private var externalDisplayPosition: PlayerPagePosition?
    private var playerPageBackgroundColor = MobilePlayerBackgroundColor.defaultColor
    private lazy var moreMenu = makeMoreMenu()
    private lazy var moreBarButtonItem = Self.makeMoreBarButtonItem(menu: moreMenu)

    var currentPagePosition: PlayerPagePosition? {
        contentViewController.currentPagePosition
    }

    init(
        playbackSession: MobilePlaybackSession,
        chrome: MobilePlayerChromeController,
        tokenProvider: (@MainActor (PlayerPagePosition) -> GeneratedToken?)? = nil
    ) {
        self.playbackSession = playbackSession
        self.chrome = chrome
        if let tokenProvider {
            self.displayToken = { tokenProvider($0.position) }
        } else {
            self.displayToken = { $0.token }
        }
        self.contentViewController = VerticalCollectionBrowserViewController(
            playbackSession: playbackSession
        )
        super.init(nibName: nil, bundle: nil)

        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.backButtonTitle = playbackSession.config.initialToken.collectionName
        navigationItem.rightBarButtonItem = moreBarButtonItem

        contentViewController.onFocusedPagePosition = { [weak self] pagePosition in
            guard let self,
                  self.modeController?.activeMode == .collectionBrowser else { return }
            self.handleFocusedPagePosition(pagePosition)
        }
        contentViewController.onInitialPagePosition = { [weak self] position in
            guard let self, self.modeController?.activeMode == .collectionBrowser,
                  self.externalDisplayPosition == nil,
                  let page = self.playbackSession.page(at: position),
                  let token = self.displayToken(page) else { return }
            self.updateExternalDisplay(token, at: page.position)
        }
        contentViewController.onSettledPagePosition = { [weak self] pagePosition, hasViewedToEnd in
            guard let self,
                  self.modeController?.activeMode == .collectionBrowser else { return false }
            return self.handleSettledPagePosition(
                pagePosition: pagePosition,
                hasViewedToEnd: hasViewedToEnd
            )
        }
        contentViewController.onSelection = { [weak self] selection in
            self?.openSelection(selection) == true
        }
        contentViewController.onImmediateSelection = { [weak self] pagePosition, onFailure in
            self?.openImmediateSelection(pagePosition, onFailure: onFailure) == true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        .none
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyPlayerPageBackground()

        addChild(contentViewController)
        view.addSubview(contentViewController.view)
        contentViewController.didMove(toParent: self)
        contentViewController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            contentViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
            contentViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            contentViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        contentViewController.view.makeBackgroundTransparent()

        applyPlayerContentVisibility()
    }

    override func updateProperties() {
        super.updateProperties()
        applyPlayerContentVisibility()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyPlayerPageBackground()
        onPlayerLayout?()
    }

    private func applyPlayerContentVisibility() {
        let isHidden = chrome.isPlayerContentHiddenForCardTransition
        contentViewController.view.alpha = isHidden ? 0 : 1
        contentViewController.view.isUserInteractionEnabled = !isHidden
        moreBarButtonItem.menu = isHidden ? nil : moreMenu
    }

    override func accessibilityPerformEscape() -> Bool {
        if onAccessibilityEscape?() == true {
            return true
        }

        return super.accessibilityPerformEscape()
    }

    func setPlayerPageBackground(color: UIColor) {
        playerPageBackgroundColor = color

        guard isViewLoaded else { return }
        applyPlayerPageBackground()
    }

    func setBrowserActive(_ active: Bool) {
        contentViewController.setActive(active)
        guard active else { return }
        let pagePosition = contentViewController.currentPagePosition ?? playbackSession.startPagePosition()
        chrome.setPlayerNavigationTitle(
            collectionTitle: playbackSession.initialPage.token.collectionName,
            pageLabel: playbackSession.pageLabel(pagePosition: pagePosition) ?? ""
        )
    }

    func flushSettledPosition() {
        contentViewController.flushSettledPosition()
    }

    func recordSelection(_ page: PlayerPlaybackPage) {
        guard playbackSession.recordBrowserSelection(page, hasViewedToEnd: contentViewController.hasViewedToEnd) else { return }
        externalDisplayPosition = page.position
        contentViewController.didRecordSelection(at: page.context.tokenIndex)
    }

    func scrollToFirstItemAndPublish() {
        contentViewController.scrollToFirstItemAndPublish()
    }

    func prepareForDisplay(
        using preparation: PlayerCollectionBrowsePreparation,
        publishWhenStable: Bool,
        completion: @escaping @MainActor (
            MobilePlayerCollectionBrowserDisplayPreparationResult
        ) -> Void
    ) {
        contentViewController.prepareForDisplay(
            using: preparation,
            publishWhenStable: publishWhenStable,
            completion: completion
        )
    }

    func finalizePreparedDisplay(
        _ preparation: PlayerCollectionBrowsePreparation
    ) -> Bool {
        contentViewController.finalizePreparedDisplay(preparation)
    }

    func canCommitPreparedDisplay(
        _ preparation: PlayerCollectionBrowsePreparation
    ) -> Bool {
        contentViewController.canCommitPreparedDisplay(preparation)
    }

    func commitPreparedDisplay(
        _ preparation: PlayerCollectionBrowsePreparation
    ) {
        contentViewController.commitPreparedDisplay(preparation)
    }

    func cancelPendingDisplayPreparation() {
        contentViewController.cancelPendingDisplayPreparation()
    }

    func preparedTransitionSelection(
        for pagePosition: PlayerPagePosition
    ) -> MobilePlayerBrowserTransitionSelection? {
        contentViewController.preparedTransitionSelection(for: pagePosition)
    }

    func cancelPreparedTransition() {
        contentViewController.cancelPreparedTransition()
    }

    private func applyPlayerPageBackground() {
        view.backgroundColor = playerPageBackgroundColor
        view.isOpaque = true
    }

    private func makeMoreMenu() -> UIMenu {
        let collectionId = playbackSession.config.collectionId
        let deferredElement = UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.moreMenuElements(forCollectionId: collectionId) ?? [])
        }
        return UIMenu(title: playbackSession.config.initialToken.collectionName, children: [deferredElement])
    }

    static func makeOpeningMoreButton(for destination: CollectionOpeningDestination) -> UIBarButtonItem {
        let collectionId = destination.collectionId
        let openURL: (URL) -> Void = { UIApplication.shared.open($0) }
        let links: [UIMenuElement]
        switch destination.layout {
        case .browser:
            links = [UIDeferredMenuElement.uncached { completion in
                completion(collectionLinkElements(forCollectionId: collectionId, openURL: openURL))
            }]
        case .artwork:
            links = artistLinkMenus(forCollectionId: collectionId, openURL: openURL)
        }
        let menu = links.isEmpty ? nil : UIMenu(title: destination.title, children: links)
        return makeMoreBarButtonItem(menu: menu)
    }

    private static func makeMoreBarButtonItem(menu: UIMenu?) -> UIBarButtonItem {
        let item = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis"),
            menu: menu
        )
        item.isEnabled = menu != nil
        item.preferredMenuElementOrder = .fixed
        item.accessibilityLabel = Strings.more
        return item
    }

    private func moreMenuElements(forCollectionId collectionId: String) -> [UIMenuElement] {
        guard !chrome.isPlayerContentHiddenForCardTransition else { return [] }

        let links = Self.collectionLinkElements(forCollectionId: collectionId) { [weak self] url in
            self?.openMoreMenuURL(url)
        }
        return [contentViewController.makeGridModeMenu()] + links
    }

    private static func collectionLinkElements(
        forCollectionId collectionId: String,
        openURL: @escaping (URL) -> Void
    ) -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        if let collectionURL = CollectionCatalog.collectionWebURL(
            specificCollectionId: collectionId
        ) {
            let blockExplorerAction = UIAction(
                title: Strings.viewOnBlockExplorer
            ) { _ in
                openURL(collectionURL)
            }
            elements.append(blockExplorerAction)
        }

        elements.append(contentsOf: artistLinkMenus(forCollectionId: collectionId, openURL: openURL))
        return elements
    }

    private static func artistLinkMenus(
        forCollectionId collectionId: String,
        openURL: @escaping (URL) -> Void
    ) -> [UIMenu] {
        SuggestedItemsService.artists(forCollectionId: collectionId).compactMap { artist in
            let actions = artist.links.map { link in
                UIAction(
                    title: link.title,
                    image: Self.artistLinkImage(for: link.kind)
                ) { _ in
                    openURL(link.destination)
                }
            }

            guard !actions.isEmpty else { return nil }
            return UIMenu(options: .displayInline, children: actions)
        }
    }

    private func openMoreMenuURL(_ url: URL) {
        guard !chrome.isPlayerContentHiddenForCardTransition else { return }
        UIApplication.shared.open(url)
    }

    private static func artistLinkImage(for kind: SuggestedArtistLink.Kind) -> UIImage? {
        switch kind {
        case .website:
            UIImage(systemName: "globe")
        case .x:
            UIImage(named: "XLogo")
        case .bluesky:
            UIImage(named: "BlueskyLogo")
        }
    }

    private func handleFocusedPagePosition(_ pagePosition: PlayerPagePosition) {
        chrome.setPlayerNavigationPageLabel(
            contentViewController.pageLabel(for: pagePosition) ?? ""
        )
    }

    private func updateExternalDisplay(_ token: GeneratedToken, at position: PlayerPagePosition) {
        guard externalDisplayPosition != position else { return }
        let update: MobilePlaybackSession.ExternalDisplayUpdate =
            contentViewController.isFlushingSettledPosition ? .progressFlush : .focus
        if playbackSession.showOnExternalDisplay(token, update: update) {
            externalDisplayPosition = position
        }
    }

    private func handleSettledPagePosition(
        pagePosition: PlayerPagePosition,
        hasViewedToEnd: Bool
    ) -> Bool {
        guard let page = playbackSession.page(at: pagePosition), let token = displayToken(page) else { return false }
        chrome.setPlayerNavigationTitle(collectionTitle: page.token.collectionName, pageLabel: page.pageLabel)
        updateExternalDisplay(token, at: page.position)
        chrome.setPlayerBackgroundColor(MobilePlayerBackgroundColor.color(for: token))
        chrome.setLayoutInteractionState(
            playbackSession.layoutInteractionState(
                displayMode: .collectionBrowser,
                pagePosition: page.position,
                collectionBrowserAvailable: true
            )
        )
        return playbackSession.markViewed(page, hasViewedToEnd: hasViewedToEnd) != nil
    }

    private func openSelection(
        _ selection: MobilePlayerBrowserTransitionSelection
    ) -> Bool {
        let pagePosition = selection.selectedSnapshot.pagePosition
        guard modeController?.activeMode == .collectionBrowser,
              playbackSession.canRender(pagePosition: pagePosition) else { return false }

        switch chrome.requestCollectionBrowserExpand(selection) {
        case .started:
            Haptic.selectionChanged()
            return true
        case .busy:
            return false
        case .fallbackToImmediateOpen:
            return openImmediateSelection(pagePosition)
        case .rejected:
            return false
        }
    }

    private func openImmediateSelection(
        _ pagePosition: PlayerPagePosition,
        onFailure: @escaping () -> Void = {}
    ) -> Bool {
        guard let modeController, modeController.activeMode == .collectionBrowser else { return false }

        var requestReturned = false
        var didFailSynchronously = false
        modeController.switchToOnePerPage(targetPagePosition: pagePosition) { didSwitch in
            guard !didSwitch else { return }
            if requestReturned {
                onFailure()
            } else {
                didFailSynchronously = true
            }
        }
        requestReturned = true
        guard !didFailSynchronously else { return false }

        Haptic.selectionChanged()
        return true
    }

}
