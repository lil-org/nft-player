// ∅ 2026 lil org

import AppKit
import PlayerMedia
import PlayerMediaCache
import SwiftUI
import PlayerPlayback

enum MacPlayerNavigationAnimation {
    case animated
    case immediate
}

private enum MacPlayerEdgeClickTuning {
    static let navigationWidth: CGFloat = 44
    static let highlightWidth: CGFloat = 50
    static let maximumMovement: CGFloat = 12
    static let highlightMaximumMovement: CGFloat = maximumMovement / 2
    static let highlightActivationDelay: TimeInterval = 0.3
    static let highlightTapFlashDuration: TimeInterval = 0.09
    static let highlightFadeInDuration: TimeInterval = 0.1
    static let highlightFadeOutDuration: TimeInterval = 0.34
}

private enum MacPlayerEdgeClickSide {
    case left, right

    var navigationOffset: Int {
        switch self {
        case .left:
            return -1
        case .right:
            return 1
        }
    }
}

final class MacPlayerPageController: NSPageController, NSPageControllerDelegate {

    private static let pageIdentifier = NSPageController.ObjectIdentifier("MacPlayerPage")

    private let playerModel: PlayerModel
    private let mediaCache: DownloadableMediaCache
    private weak var playerMenuDelegate: PlayerMenuDelegate?
    var isPagingInteractionAllowed: (() -> Bool)?
    var onNavigationStateChange: (() -> Void)?
    private lazy var edgeClickNavigationView: MacPlayerEdgeClickNavigationView = {
        let view = MacPlayerEdgeClickNavigationView()
        view.isInteractionBlocked = { [weak self] in
            self?.allowsPagingInteraction == false
        }
        view.canNavigate = { [weak self] side in
            self?.canNavigateFromChrome(offset: side.navigationOffset) == true
        }
        view.navigate = { [weak self] side in
            self?.navigateFromChrome(offset: side.navigationOffset, animation: .immediate) == true
        }
        return view
    }()
    private var edgeClickNavigationConstraints = [NSLayoutConstraint]()
    private var displayedWidgetInsertion = false
    private var pageWindow: PlayerPageWindow<MacPlayerPageObject>?
    private var windowInstallationTarget: MacPlayerPageObject?
    private var pageObjects: [MacPlayerPageObject] { pageWindow?.pages ?? [] }
    private var pageObjectIndices = [PlayerPagePosition: Int]()
    private let pageViewControllers = NSHashTable<MacPlayerPageViewController>.weakObjects()
    private var isSyncingSelectionFromModel = false
    private var shouldSyncSelectionAfterTransition = false
    private var shouldRebuildCollectionAfterWidgetInsertionExit = false
    private var shouldActivateContentAfterTransition = false
    private var isTransitioning = false
    private var isLiveTransitioning = false
    private var isContentActive = true
    private var transitionSourceIndex: Int?
    private var transitionDestinationIndex: Int?
    private var lastActivePrefetchDirection: PlayerMediaPrefetchDirection = .forward
    private var pendingNavigationRequest: NavigationRequest?
    private weak var liveTransitionSourceViewController: MacPlayerPageViewController?
    private var liveTransitionSourcePageObject: MacPlayerPageObject?

    init(
        playerModel: PlayerModel,
        playerMenuDelegate: PlayerMenuDelegate?,
        mediaCache: DownloadableMediaCache = .shared
    ) {
        self.playerModel = playerModel
        self.mediaCache = mediaCache
        self.playerMenuDelegate = playerMenuDelegate
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        transitionStyle = .horizontalStrip
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        syncSelectionWithModel()
        installEdgeClickNavigationOverlay()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        bringEdgeClickNavigationOverlayToFront()
        guard !isLiveTransitioning else { return }
        resizePageViewControllersToCurrentBounds()
    }

    func update(playerMenuDelegate: PlayerMenuDelegate?) {
        self.playerMenuDelegate = playerMenuDelegate
        pageViewControllers.allObjects.forEach {
            $0.updatePlayerMenuDelegate(playerMenuDelegate)
        }
        syncSelectionWithModel()
    }

    func syncSelection() {
        guard isContentActive else { return }
        syncSelectionWithModel()
    }

    func syncSelectionAfterRestart() {
        guard isContentActive, !isTransitioning else { return }
        if currentPageObject?.context.tokenIndex == playerModel.currentPage.context.tokenIndex {
            currentPageViewController?.suspendContent()
            lastActivePrefetchDirection = .forward
        }
        activateContent()
    }

    func activateContent(openingThumbnail: NSImage? = nil) {
        isContentActive = true
        syncSelectionWithModel()
        guard !isTransitioning else {
            shouldActivateContentAfterTransition = true
            return
        }
        shouldActivateContentAfterTransition = false
        renderCurrentPageViewController(mode: .active)
        if let openingThumbnail {
            currentPageViewController?.mediaContainerView?.showOpeningThumbnail(
                openingThumbnail, for: playerModel.currentToken
            )
        }
    }

    func deactivateContent() {
        guard isContentActive else { return }
        isContentActive = false
        shouldActivateContentAfterTransition = false
        pendingNavigationRequest = nil
        edgeClickNavigationView.cancelActivePressAndHighlights()
        pageViewControllers.allObjects.forEach { $0.suspendContent() }
    }

    func rebuildCollectionAfterWidgetInsertionExit() {
        guard isViewLoaded else { return }
        guard !isTransitioning else {
            shouldRebuildCollectionAfterWidgetInsertionExit = true
            return
        }
        rebuildCollectionFromModel()
    }

    func cleanup() {
        isContentActive = false
        shouldActivateContentAfterTransition = false
        pendingNavigationRequest = nil
        edgeClickNavigationView.cancelActivePressAndHighlights()
        pageViewControllers.allObjects.forEach { $0.cleanup() }
    }

    var isTransitionInFlight: Bool {
        isTransitioning
    }

    @discardableResult
    func navigateBackFromChrome(animation: MacPlayerNavigationAnimation) -> Bool {
        navigateFromChrome(offset: -1, animation: animation)
    }

    @discardableResult
    func navigateForwardFromChrome(animation: MacPlayerNavigationAnimation) -> Bool {
        navigateFromChrome(offset: 1, animation: animation)
    }

    /// Where the current page's media sits on screen, in window coordinates.
    func currentMediaFrameInWindow() -> CGRect? {
        currentPageViewController?.mediaContainerView?.displayedMediaFrameInWindow
    }

    var isCurrentPageZoomed: Bool {
        currentPageViewController?.mediaContainerView?.isZoomedIn == true
    }

    func resetCurrentPageZoom(completion: @MainActor @Sendable @escaping () -> Void) {
        guard let mediaView = currentPageViewController?.mediaContainerView else {
            completion()
            return
        }
        mediaView.resetZoomAnimated(completion: completion)
    }

    func relinquishCurrentPageNativeMagnifyGesture() {
        currentPageViewController?.mediaContainerView?.relinquishNativeMagnifyGesture()
    }

    private var currentPageViewController: MacPlayerPageViewController? {
        selectedViewController as? MacPlayerPageViewController
    }

    private var allowsPagingInteraction: Bool {
        isContentActive && (isPagingInteractionAllowed?() ?? true)
    }

    var canNavigateBackFromChrome: Bool {
        canNavigateFromChrome(offset: -1)
    }

    var canNavigateForwardFromChrome: Bool {
        canNavigateFromChrome(offset: 1)
    }

    private func installEdgeClickNavigationOverlay() {
        guard edgeClickNavigationView.superview == nil else { return }

        edgeClickNavigationView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(edgeClickNavigationView)
        edgeClickNavigationConstraints = edgeClickNavigationConstraints(for: edgeClickNavigationView)
        NSLayoutConstraint.activate(edgeClickNavigationConstraints)
    }

    private func bringEdgeClickNavigationOverlayToFront() {
        guard edgeClickNavigationView.superview === view else {
            installEdgeClickNavigationOverlay()
            return
        }
        guard view.subviews.last !== edgeClickNavigationView else { return }

        NSLayoutConstraint.deactivate(edgeClickNavigationConstraints)
        edgeClickNavigationView.removeFromSuperview()
        view.addSubview(edgeClickNavigationView)
        edgeClickNavigationConstraints = edgeClickNavigationConstraints(for: edgeClickNavigationView)
        NSLayoutConstraint.activate(edgeClickNavigationConstraints)
    }

    private func edgeClickNavigationConstraints(for overlayView: NSView) -> [NSLayoutConstraint] {
        [
            overlayView.topAnchor.constraint(equalTo: view.topAnchor),
            overlayView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            overlayView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ]
    }

    private func syncSelectionWithModel() {
        guard isViewLoaded else { return }
        guard !isTransitioning else {
            shouldSyncSelectionAfterTransition = true
            return
        }

        isSyncingSelectionFromModel = true
        defer { isSyncingSelectionFromModel = false }

        let page = playerModel.currentPage
        guard pageWindow != nil, displayedWidgetInsertion == (playerModel.widgetTokenInsertion != nil) else {
            displayCollection(page)
            return
        }

        guard currentPageObject?.matches(page) != true else { return }
        let position = page.position
        if let previous = currentPageObject {
            lastActivePrefetchDirection = position.position < previous.pagePosition.position ? .backward : .forward
        }
        pendingNavigationRequest = nil
        transitionSourceIndex = nil
        transitionDestinationIndex = nil
        if let index = pageObjectIndices[position],
           pageWindow?.needsRecentering(at: index) == false {
            withoutImplicitAnimation { selectedIndex = index }
        } else if !installPageWindow(around: position) {
            displayFallbackPage(page)
        }
    }

    private func displayCollection(_ page: PlayerPlaybackPage) {
        pendingNavigationRequest = nil
        transitionSourceIndex = nil
        transitionDestinationIndex = nil
        lastActivePrefetchDirection = .forward
        displayedWidgetInsertion = playerModel.widgetTokenInsertion != nil
        guard installPageWindow(around: page.position, reusingCurrentPages: false) else {
            displayFallbackPage(page)
            return
        }
        resizePageViewControllersToCurrentBounds()
    }

    private func displayFallbackPage(_ page: PlayerPlaybackPage) {
        install(PlayerPageWindow(singlePage: MacPlayerPageObject(
            context: page.context, pagePosition: page.position, isInsertedWidgetToken: page.isInsertedWidgetToken
        )))
        resizePageViewControllersToCurrentBounds()
    }

    private func playbackPage(for object: MacPlayerPageObject) -> PlayerPlaybackPage? {
        if object.matches(playerModel.currentPage) { return playerModel.currentPage }
        guard let page = playerModel.playback.page(at: object.pagePosition), object.matches(page) else { return nil }
        return page
    }

    func pageController(
        _ pageController: NSPageController,
        identifierFor object: Any
    ) -> NSPageController.ObjectIdentifier {
        Self.pageIdentifier
    }

    func pageController(
        _ pageController: NSPageController,
        viewControllerForIdentifier identifier: NSPageController.ObjectIdentifier
    ) -> NSViewController {
        let viewController = MacPlayerPageViewController(
            playerMenuDelegate: playerMenuDelegate,
            mediaCache: mediaCache
        )
        pageViewControllers.add(viewController)
        return viewController
    }

    func pageController(
        _ pageController: NSPageController,
        prepare viewController: NSViewController,
        with object: Any?
    ) {
        guard let viewController = viewController as? MacPlayerPageViewController,
              let pageObject = object as? MacPlayerPageObject else {
            return
        }

        if let windowInstallationTarget, pageObject !== windowInstallationTarget { return }

        if viewController === liveTransitionSourceViewController,
           pageObject != liveTransitionSourcePageObject {
            return
        }

        guard isContentActive else {
            viewController.suspendContent()
            return
        }

        viewController.resizeContent(to: view.bounds.size)
        guard let page = playbackPage(for: pageObject) else {
            viewController.cleanup()
            return
        }

        viewController.render(
            page,
            mode: renderMode(for: pageObject),
            playback: playerModel.playback,
            object: pageObject,
            direction: prefetchDirection(for: pageObject)
        )
    }

    func pageController(
        _ pageController: NSPageController,
        didTransitionTo object: Any
    ) {
        guard !isSyncingSelectionFromModel else { return }
        guard let pageObject = object as? MacPlayerPageObject else { return }
        guard isContentActive, let page = playbackPage(for: pageObject) else {
            scheduleTransitionFinish()
            return
        }

        if !isLiveTransitioning {
            renderSelectedViewController(page, mode: .active)
            resetZoomInPageViewControllers()
        }
        playerModel.display(page)
        scheduleTransitionFinish()
    }

    func pageControllerDidEndLiveTransition(_ pageController: NSPageController) {
        let sourcePageObject = liveTransitionSourcePageObject
        // AppKit may select a different controller from the one that drew the incoming page.
        let prepared = currentPageObject.flatMap { target in
            pageViewControllers.allObjects.first { ($0.representedObject as? MacPlayerPageObject) === target }
        }
        completeTransition()
        if let transitionSourceIndex, selectedIndex != transitionSourceIndex {
            lastActivePrefetchDirection = selectedIndex < transitionSourceIndex ? .backward : .forward
        }
        let didChangePage = currentPageObject != sourcePageObject
        if didChangePage, let prepared {
            currentPageViewController?.adoptPreparedMedia(from: prepared)
        }
        isLiveTransitioning = false
        liveTransitionSourceViewController = nil
        liveTransitionSourcePageObject = nil
        renderCurrentPageViewController(mode: .active)
        for page in pageViewControllers.allObjects where page !== selectedViewController {
            page.suspendContent(keepingCardDownloads: true)
        }
        if didChangePage {
            resetZoomInPageViewControllers()
        }
        finishTransition()
    }

    func pageControllerWillStartLiveTransition(_ pageController: NSPageController) {
        beginTransition()
        isLiveTransitioning = true
        transitionSourceIndex = selectedIndex
        transitionDestinationIndex = nil
        liveTransitionSourceViewController = selectedViewController as? MacPlayerPageViewController
        liveTransitionSourcePageObject = currentPageObject
    }

    private func scheduleTransitionFinish() {
        guard !isLiveTransitioning else { return }
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.finishTransition()
        }
    }

    private func finishTransition() {
        isTransitioning = false
        transitionSourceIndex = nil
        transitionDestinationIndex = nil
        resizePageViewControllersToCurrentBounds()
        if shouldRebuildCollectionAfterWidgetInsertionExit {
            shouldRebuildCollectionAfterWidgetInsertionExit = false
            shouldSyncSelectionAfterTransition = false
            rebuildCollectionFromModel()
        } else if shouldSyncSelectionAfterTransition {
            shouldSyncSelectionAfterTransition = false
            syncSelectionWithModel()
        }
        if shouldActivateContentAfterTransition, isContentActive {
            shouldActivateContentAfterTransition = false
            renderCurrentPageViewController(mode: .active)
        }
        recenterWindowIfNeeded()
        startPendingNavigationIfNeeded()
        onNavigationStateChange?()
    }

    private func beginTransition() {
        isTransitioning = true
        onNavigationStateChange?()
    }

    private func rebuildCollectionFromModel() {
        isSyncingSelectionFromModel = true
        defer { isSyncingSelectionFromModel = false }

        displayCollection(playerModel.currentPage)
    }

    private func navigateFromChrome(offset: Int, animation: MacPlayerNavigationAnimation) -> Bool {
        guard allowsPagingInteraction else { return false }

        if isTransitioning {
            guard canNavigateWithinCollection(offset: offset) else { return false }
            pendingNavigationRequest = NavigationRequest(offset: offset, animation: animation)
            return true
        }

        return startNavigation(offset: offset, animation: animation)
    }

    private func canNavigateFromChrome(offset: Int) -> Bool {
        guard allowsPagingInteraction else { return false }
        guard !isTransitioning else { return false }
        return canNavigateWithinCollection(offset: offset)
    }

    private func canNavigateWithinCollection(offset: Int) -> Bool {
        let targetIndex = selectedIndex + offset
        guard offset != 0, pageObjects.indices.contains(targetIndex) else { return false }
        let page = playerModel.currentPage
        let target = pageObjects[targetIndex].pagePosition
        guard currentPageObject?.matches(page) == true else {
            return playerModel.playback.canRender(pagePosition: target)
        }
        return target == page.destination(offset < 0 ? .back : .forward)
    }

    @discardableResult
    private func startNavigation(offset: Int, animation: MacPlayerNavigationAnimation) -> Bool {
        guard !isTransitioning, canNavigateWithinCollection(offset: offset) else { return false }

        switch animation {
        case .animated:
            return startAnimatedNavigation(offset: offset)
        case .immediate:
            return navigateImmediately(offset: offset)
        }
    }

    @discardableResult
    private func startAnimatedNavigation(offset: Int) -> Bool {
        switch offset {
        case ..<0:
            transitionSourceIndex = selectedIndex
            transitionDestinationIndex = selectedIndex + offset
            lastActivePrefetchDirection = .backward
            beginTransition()
            navigateBack(nil)
        case 1...:
            transitionSourceIndex = selectedIndex
            transitionDestinationIndex = selectedIndex + offset
            lastActivePrefetchDirection = .forward
            beginTransition()
            navigateForward(nil)
        default:
            transitionSourceIndex = nil
            transitionDestinationIndex = nil
            return false
        }

        return true
    }

    @discardableResult
    private func navigateImmediately(offset: Int) -> Bool {
        let targetIndex = selectedIndex + offset
        guard pageObjects.indices.contains(targetIndex) else { return false }

        let pageObject = pageObjects[targetIndex]
        guard let page = playbackPage(for: pageObject) else { return false }

        lastActivePrefetchDirection = targetIndex < selectedIndex ? .backward : .forward
        transitionSourceIndex = nil
        transitionDestinationIndex = nil
        isSyncingSelectionFromModel = true
        withoutImplicitAnimation {
            selectedIndex = targetIndex
        }
        isSyncingSelectionFromModel = false

        renderSelectedViewController(page, mode: .active)
        resetZoomInPageViewControllers()
        playerModel.display(page)
        recenterWindowIfNeeded()
        resizePageViewControllersToCurrentBounds()
        return true
    }

    private func renderSelectedViewController(_ page: PlayerPlaybackPage, mode: MacPlayerMediaRenderMode) {
        guard isContentActive,
              let viewController = selectedViewController as? MacPlayerPageViewController,
              let pageObject = currentPageObject else { return }
        viewController.resizeContent(to: view.bounds.size)
        viewController.render(
            page,
            mode: mode,
            playback: playerModel.playback,
            object: pageObject,
            direction: prefetchDirection(for: pageObject)
        )
    }

    private func renderCurrentPageViewController(mode: MacPlayerMediaRenderMode) {
        guard let pageObject = currentPageObject,
              let page = playbackPage(for: pageObject) else {
            return
        }
        renderSelectedViewController(page, mode: mode)
    }

    private func startPendingNavigationIfNeeded() {
        guard !isTransitioning, let request = pendingNavigationRequest else { return }
        pendingNavigationRequest = nil
        guard allowsPagingInteraction else { return }
        startNavigation(offset: request.offset, animation: request.animation)
    }

    private func resizePageViewControllersToCurrentBounds() {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        pageViewControllers.allObjects.forEach { $0.resizeContent(to: size) }
    }

    private func resetZoomInPageViewControllers() {
        pageViewControllers.allObjects.forEach { $0.resetZoomForReuse() }
    }

    @discardableResult
    private func installPageWindow(around position: PlayerPagePosition, reusingCurrentPages: Bool = true) -> Bool {
        let dataSource = playerModel.playback
        let window = dataSource.pageWindow(around: position) { position -> MacPlayerPageObject? in
            if reusingCurrentPages, let index = pageObjectIndices[position] {
                return pageObjects[index]
            }
            guard let context = dataSource.collectionTokenContext(pagePosition: position) else { return nil }
            return MacPlayerPageObject(
                context: context,
                pagePosition: position,
                isInsertedWidgetToken: dataSource.isInsertedWidgetToken(pagePosition: position)
            )
        }
        guard let window else { return false }
        install(window)
        return true
    }

    private func recenterWindowIfNeeded() {
        guard pageWindow?.needsRecentering(at: selectedIndex) == true,
              let pageObject = currentPageObject else { return }
        isSyncingSelectionFromModel = true
        defer { isSyncingSelectionFromModel = false }
        installPageWindow(around: pageObject.pagePosition)
    }

    private var currentPageObject: MacPlayerPageObject? {
        guard pageObjects.indices.contains(selectedIndex) else { return nil }
        return pageObjects[selectedIndex]
    }

    private func install(_ window: PlayerPageWindow<MacPlayerPageObject>) {
        pageWindow = window
        pageObjectIndices.removeAll(keepingCapacity: true)
        for (index, pageObject) in window.pages.enumerated() {
            pageObjectIndices[pageObject.pagePosition] = index
        }
        windowInstallationTarget = window.pages[window.centerIndex]
        defer { windowInstallationTarget = nil }
        withoutImplicitAnimation {
            arrangedObjects = window.pages
            selectedIndex = window.centerIndex
        }
    }

    private func prefetchDirection(for pageObject: MacPlayerPageObject) -> PlayerMediaPrefetchDirection {
        guard let pageIndex = pageObjectIndices[pageObject.pagePosition] else {
            return lastActivePrefetchDirection
        }

        if let transitionSourceIndex, pageIndex != transitionSourceIndex {
            return pageIndex < transitionSourceIndex ? .backward : .forward
        }

        if pageIndex == selectedIndex {
            return lastActivePrefetchDirection
        }

        return pageIndex < selectedIndex ? .backward : .forward
    }

    private func renderMode(for pageObject: MacPlayerPageObject) -> MacPlayerMediaRenderMode {
        if pageObject == currentPageObject {
            return .active
        }

        if let transitionDestinationIndex,
           pageObjects.indices.contains(transitionDestinationIndex),
           pageObjects[transitionDestinationIndex] == pageObject {
            return .transitionDestination
        }

        if isLiveTransitioning, pageObject != liveTransitionSourcePageObject {
            return .transitionDestination
        }

        return .preview
    }

    private func withoutImplicitAnimation(_ updates: () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            updates()
        }
    }

    private struct NavigationRequest {
        let offset: Int
        let animation: MacPlayerNavigationAnimation
    }

}

private final class MacPlayerEdgeClickNavigationView: NSView {

    var isInteractionBlocked: (() -> Bool)?
    var canNavigate: ((MacPlayerEdgeClickSide) -> Bool)?
    var navigate: ((MacPlayerEdgeClickSide) -> Bool)?

    private let leftHighlight = MacPlayerEdgeClickHighlightView(side: .left)
    private let rightHighlight = MacPlayerEdgeClickHighlightView(side: .right)
    private var activeSide: MacPlayerEdgeClickSide?
    private var initialLocation = CGPoint.zero
    private var didMoveEnoughToCancelHighlight = false
    private var pendingHighlightSide: MacPlayerEdgeClickSide?
    private var highlightTask: Task<Void, Never>?
    private var highlightRequestId = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        installHighlights()
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    deinit {
        highlightTask?.cancel()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if isInteractionBlocked?() == true {
            return self
        }
        guard shouldReceiveCurrentMouseDownEvent,
              navigableEdgeClickSide(at: point) != nil else {
            return nil
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractionBlocked?() != true else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard let side = navigableEdgeClickSide(at: location) else { return }

        activeSide = side
        initialLocation = location
        didMoveEnoughToCancelHighlight = false
        beginHighlight(on: side)
    }

    override func scrollWheel(with event: NSEvent) {
        guard isInteractionBlocked?() != true else { return }
        nextResponder?.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        guard isInteractionBlocked?() != true else { return }
        nextResponder?.magnify(with: event)
    }

    override func swipe(with event: NSEvent) {
        guard isInteractionBlocked?() != true else { return }
        nextResponder?.swipe(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let activeSide else { return }

        let location = convert(event.locationInWindow, from: nil)
        guard isClickStillValid(at: location, for: activeSide) else {
            cancelActivePress()
            return
        }

        if !didMoveEnoughToCancelHighlight,
           hasMovedEnoughToCancelHighlight(at: location) {
            didMoveEnoughToCancelHighlight = true
            endHighlight(on: activeSide)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let activeSide else { return }

        let location = convert(event.locationInWindow, from: nil)
        guard isClickStillValid(at: location, for: activeSide) else {
            cancelActivePress()
            return
        }

        handleClick(on: activeSide)
        clearActivePress()
    }

    func cancelActivePressAndHighlights() {
        cancelPendingHighlight()
        clearActivePress()
        highlightRequestId += 1
        leftHighlight.setHighlighted(false)
        rightHighlight.setHighlighted(false)
    }

    private var shouldReceiveCurrentMouseDownEvent: Bool {
        guard let event = window?.currentEvent ?? NSApp.currentEvent else { return false }
        return event.type == .leftMouseDown
            && (event.window ?? window)?.isKeyWindow == true
    }

    private func installHighlights() {
        [leftHighlight, rightHighlight].forEach { highlightView in
            highlightView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(highlightView)
        }

        NSLayoutConstraint.activate([
            leftHighlight.topAnchor.constraint(equalTo: topAnchor),
            leftHighlight.bottomAnchor.constraint(equalTo: bottomAnchor),
            leftHighlight.leadingAnchor.constraint(equalTo: leadingAnchor),
            leftHighlight.widthAnchor.constraint(equalToConstant: MacPlayerEdgeClickTuning.highlightWidth),

            rightHighlight.topAnchor.constraint(equalTo: topAnchor),
            rightHighlight.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightHighlight.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightHighlight.widthAnchor.constraint(equalToConstant: MacPlayerEdgeClickTuning.highlightWidth)
        ])
    }

    private func edgeClickSide(at location: CGPoint) -> MacPlayerEdgeClickSide? {
        let edgeWidth = min(MacPlayerEdgeClickTuning.navigationWidth, bounds.width / 2)
        if location.x <= edgeWidth {
            return .left
        }
        if location.x >= bounds.width - edgeWidth {
            return .right
        }
        return nil
    }

    private func navigableEdgeClickSide(at location: CGPoint) -> MacPlayerEdgeClickSide? {
        guard let side = edgeClickSide(at: location),
              canNavigate?(side) == true else {
            return nil
        }
        return side
    }

    private func isClickStillValid(at location: CGPoint, for side: MacPlayerEdgeClickSide) -> Bool {
        guard edgeClickSide(at: location) == side else { return false }

        let distance = hypot(location.x - initialLocation.x, location.y - initialLocation.y)
        return distance <= MacPlayerEdgeClickTuning.maximumMovement
    }

    private func hasMovedEnoughToCancelHighlight(at location: CGPoint) -> Bool {
        let distance = hypot(location.x - initialLocation.x, location.y - initialLocation.y)
        return distance > MacPlayerEdgeClickTuning.highlightMaximumMovement
    }

    private func beginHighlight(on side: MacPlayerEdgeClickSide) {
        cancelPendingHighlight()
        highlight(for: oppositeSide(of: side)).setHighlighted(false)
        highlight(for: side).setHighlighted(false)

        guard canNavigate?(side) == true else { return }

        pendingHighlightSide = side
        highlightRequestId += 1
        let requestId = highlightRequestId
        highlightTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    for: .seconds(MacPlayerEdgeClickTuning.highlightActivationDelay)
                )
            } catch {
                return
            }
            guard let self,
                  self.highlightRequestId == requestId,
                  self.pendingHighlightSide == side,
                  self.canNavigate?(side) == true else {
                return
            }

            self.pendingHighlightSide = nil
            self.highlightTask = nil
            self.highlight(for: side).setHighlighted(true)
        }
    }

    private func endHighlight(on side: MacPlayerEdgeClickSide) {
        cancelPendingHighlight()
        highlightRequestId += 1
        highlight(for: side).setHighlighted(false)
    }

    private func handleClick(on side: MacPlayerEdgeClickSide) {
        guard canNavigate?(side) == true else {
            endHighlight(on: side)
            return
        }

        if cancelPendingHighlight(on: side) {
            flashHighlight(on: side)
        } else {
            endHighlight(on: side)
        }

        _ = navigate?(side)
    }

    @discardableResult
    private func cancelPendingHighlight(on side: MacPlayerEdgeClickSide? = nil) -> Bool {
        guard let pendingSide = pendingHighlightSide else {
            return false
        }
        if let side, pendingSide != side {
            return false
        }

        highlightTask?.cancel()
        highlightTask = nil
        pendingHighlightSide = nil
        highlightRequestId += 1
        return true
    }

    private func flashHighlight(on side: MacPlayerEdgeClickSide) {
        highlight(for: oppositeSide(of: side)).setHighlighted(false)
        highlight(for: side).setHighlighted(true)
        highlightRequestId += 1
        let requestId = highlightRequestId

        Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    for: .seconds(MacPlayerEdgeClickTuning.highlightTapFlashDuration)
                )
            } catch {
                return
            }
            guard let self, self.highlightRequestId == requestId else { return }

            self.highlight(for: side).setHighlighted(false)
        }
    }

    private func cancelActivePress() {
        if let activeSide {
            endHighlight(on: activeSide)
        }
        clearActivePress()
    }

    private func clearActivePress() {
        activeSide = nil
        initialLocation = .zero
        didMoveEnoughToCancelHighlight = false
    }

    private func oppositeSide(of side: MacPlayerEdgeClickSide) -> MacPlayerEdgeClickSide {
        switch side {
        case .left:
            return .right
        case .right:
            return .left
        }
    }

    private func highlight(for side: MacPlayerEdgeClickSide) -> MacPlayerEdgeClickHighlightView {
        switch side {
        case .left:
            return leftHighlight
        case .right:
            return rightHighlight
        }
    }
}

private final class MacPlayerEdgeClickHighlightView: NSView {

    private let side: MacPlayerEdgeClickSide

    private var gradientLayer: CAGradientLayer {
        layer as! CAGradientLayer
    }

    init(side: MacPlayerEdgeClickSide) {
        self.side = side
        super.init(frame: .zero)
        wantsLayer = true
        layer = CAGradientLayer()
        configureGradient()
        gradientLayer.opacity = 0
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func setHighlighted(_ isHighlighted: Bool) {
        let currentOpacity = gradientLayer.presentation()?.opacity ?? gradientLayer.opacity
        gradientLayer.removeAnimation(forKey: "edgeClickHighlightOpacity")

        let targetOpacity: Float = isHighlighted ? 1 : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.opacity = targetOpacity
        CATransaction.commit()

        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = currentOpacity
        animation.toValue = targetOpacity
        animation.duration = isHighlighted
            ? MacPlayerEdgeClickTuning.highlightFadeInDuration
            : MacPlayerEdgeClickTuning.highlightFadeOutDuration
        animation.timingFunction = isHighlighted
            ? CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)
            : CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
        gradientLayer.add(animation, forKey: "edgeClickHighlightOpacity")
    }

    private func configureGradient() {
        let edgeColor = NSColor.black.withAlphaComponent(0.36).cgColor
        let midColor = NSColor.black.withAlphaComponent(0.18).cgColor
        let featherColor = NSColor.black.withAlphaComponent(0.05).cgColor
        let clearColor = NSColor.black.withAlphaComponent(0).cgColor
        gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        gradientLayer.colors = side == .left
            ? [edgeColor, midColor, featherColor, clearColor]
            : [clearColor, featherColor, midColor, edgeColor]
        gradientLayer.locations = [0, 0.34, 0.72, 1]
    }
}

nonisolated private final class MacPlayerPageObject: NSObject {
    let context: PlayerTokenContext
    let pagePosition: PlayerPagePosition
    let isInsertedWidgetToken: Bool

    init(context: PlayerTokenContext, pagePosition: PlayerPagePosition, isInsertedWidgetToken: Bool) {
        self.context = context
        self.pagePosition = pagePosition
        self.isInsertedWidgetToken = isInsertedWidgetToken
        super.init()
    }

    func matches(_ page: PlayerPlaybackPage) -> Bool {
        context == page.context && pagePosition == page.position && isInsertedWidgetToken == page.isInsertedWidgetToken
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(context)
        hasher.combine(pagePosition)
        hasher.combine(isInsertedWidgetToken)
        return hasher.finalize()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? MacPlayerPageObject else { return false }
        return context == other.context && pagePosition == other.pagePosition
            && isInsertedWidgetToken == other.isInsertedWidgetToken
    }
}

private final class MacPlayerPageViewController: NSViewController {

    private let mediaCache: DownloadableMediaCache
    private weak var playerMenuDelegate: PlayerMenuDelegate?
    private var mediaView: MacPlayerMediaContainerView?

    var mediaContainerView: MacPlayerMediaContainerView? {
        mediaView
    }

    init(playerMenuDelegate: PlayerMenuDelegate?, mediaCache: DownloadableMediaCache) {
        self.playerMenuDelegate = playerMenuDelegate
        self.mediaCache = mediaCache
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    isolated deinit {
        cleanup()
    }

    override func loadView() {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        self.view = view
    }

    func updatePlayerMenuDelegate(_ playerMenuDelegate: PlayerMenuDelegate?) {
        self.playerMenuDelegate = playerMenuDelegate
        mediaView?.updatePlayerMenuDelegate(playerMenuDelegate)
    }

    func render(
        _ page: PlayerPlaybackPage,
        mode: MacPlayerMediaRenderMode,
        playback: PlayerPlaybackSession,
        object: MacPlayerPageObject,
        direction: PlayerMediaPrefetchDirection
    ) {
        representedObject = object
        let window = mode.managesDownloadWindow
            ? playback.downloadableMediaWindow(for: page, direction: direction)
            : nil
        let adjacent: PlayerMediaDescriptor?
        switch (mode, page.token.media) {
        case (.transitionDestination, .staticImage), (.transitionDestination, .animatedImage), (.preview, .animatedImage):
            adjacent = playback.previewNeighbor(for: page, direction: direction)
        default:
            adjacent = window?.adjacentDescriptor
        }
        ensureMediaView().render(
            page.token,
            mode: mode,
            downloadableMediaWindow: window,
            adjacentDescriptor: adjacent,
            source: playback.source,
            context: page.context
        )
    }

    func cleanup() {
        representedObject = nil
        mediaView?.cleanup()
    }

    func suspendContent(keepingCardDownloads: Bool = false) {
        representedObject = nil
        mediaView?.suspendContent(keepingCardDownloads: keepingCardDownloads)
    }

    func adoptPreparedMedia(from prepared: MacPlayerPageViewController) {
        guard prepared !== self, prepared.mediaView != nil else { return }
        mediaView?.removeFromSuperview()
        prepared.mediaView?.removeFromSuperview()
        swap(&mediaView, &prepared.mediaView)
        attachMediaView()
        prepared.attachMediaView()
    }

    func resetZoomForReuse() {
        mediaView?.resetZoomForReuse()
    }

    func resizeContent(to size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        if view.frame.size != size {
            view.setFrameSize(size)
        }
        mediaView?.frame = view.bounds
        view.layoutSubtreeIfNeeded()
    }

    private func ensureMediaView() -> MacPlayerMediaContainerView {
        if let mediaView {
            return mediaView
        }

        let mediaView = MacPlayerMediaContainerView(playerMenuDelegate: playerMenuDelegate, mediaCache: mediaCache)
        self.mediaView = mediaView
        attachMediaView()
        return mediaView
    }

    private func attachMediaView() {
        guard let mediaView else { return }
        mediaView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mediaView)
        NSLayoutConstraint.activate([
            mediaView.topAnchor.constraint(equalTo: view.topAnchor),
            mediaView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mediaView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            mediaView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }
}

struct MacPlayerCompletionControls: View {
    let onViewAgain: () -> Void
    let onFinish: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            actionButton(image: Images.viewAgain, title: Strings.viewAgain, action: onViewAgain)
            actionButton(image: Images.finish, title: Strings.finish, action: onFinish)
        }
    }

    private func actionButton(image: Image, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                image
                    .font(.caption.weight(.semibold))
                    .imageScale(.small)
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(.ultraThinMaterial, in: Capsule())
        .accessibilityLabel(title)
    }
}
