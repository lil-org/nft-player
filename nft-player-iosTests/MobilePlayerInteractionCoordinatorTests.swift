import UIKit
@_spi(Testing) import PlayerMediaCache
import XCTest
import PlayerSync
import PlayerPlayback
@testable import nft_player_ios

nonisolated final class MobilePlayerInteractionCoordinatorTests: CollectionTokenFixtureTestCase {}

private actor PlayerInteractionTestViewingTracker:
    PlayerViewingSessionTracking {

    private(set) var viewedIndices = [Int]()
    private(set) var didRestart = false

    func prepareRestartUpdate(
        collectionId: String?
    ) async -> PlayerContinueViewingUpdate? {
        nil
    }

    func beginRestart(update: PlayerContinueViewingUpdate?) async {
        didRestart = true
    }

    func markViewed(_ progress: MobileViewingProgress) async {
        viewedIndices.append(progress.tokenIndex)
    }
}

@MainActor
private final class PlayerInteractionDismissRecorder {
    private(set) var count = 0

    func record() {
        count += 1
    }
}

@MainActor
private final class PlayerInteractionDisconnectFlushDisplay:
    MobilePlaybackSessionDisplay {
    var canRestartCollection = true

    private let onFlush: () -> Void

    init(onFlush: @escaping () -> Void) {
        self.onFlush = onFlush
    }

    func navigate(_ direction: PlaybackNavigationDirection) {}

    func getCurrentPagePosition() -> PlayerPagePosition {
        .initial
    }

    func flushPendingViewingProgress() {
        onFlush()
    }
}

@MainActor
private final class OfflineThumbnailPlanner: CollectionBrowseThumbnailWindowPlanning {
    nonisolated let imageSourcesCache = CollectionBrowseImageSourcesCache { _, _ in nil }
    private let planner = CollectionBrowseThumbnailWindowPlanner()
    private(set) var lastPlan: (request: CollectionBrowseThumbnailWindowPlanRequest, window: PlayerDownloadableMediaWindow)?

    nonisolated func makeWindow(
        for request: CollectionBrowseThumbnailWindowPlanRequest
    ) async -> PlayerDownloadableMediaWindow? {
        let window = await planner.makeWindow(for: request)
        await MainActor.run {
            guard !Task.isCancelled else { return }
            lastPlan = window.map { (request, $0) }
        }
        return window
    }
}

@MainActor
private final class PlayerInteractionTestFixture {
    let registry: MobilePlaybackSessionRegistry
    let tracker = PlayerInteractionTestViewingTracker()
    let playbackSession: MobilePlaybackSession
    let chrome: MobilePlayerChromeController
    let rootViewController: UIViewController
    let playerViewController: MobilePlayerHostingController
    let browserViewController: MobilePlayerBrowserPageViewController
    let navigationController: PlayerNavigationController
    let modeController: MobilePlayerSessionModeController
    let dismissRecorder = PlayerInteractionDismissRecorder()
    let window: UIWindow
    var interactionController: PlayerInteractionController?

    init(
        displayMode: MobilePlayerDisplayMode,
        config: MobilePlayerConfig,
        tokenProvider:
            (@MainActor (PlayerPagePosition) -> GeneratedToken)? = nil,
        externalDisplayTokenUpdater:
            (@MainActor (GeneratedToken) -> Void)? = nil,
        thumbnailPlanner: (any CollectionBrowseThumbnailWindowPlanning)? = nil,
        installDownloadableMediaWindow: @escaping @MainActor (
            PlayerDownloadableMediaWindow,
            UUID
        ) -> Void = { _, _ in }
    ) throws {
        let foregroundScene = try XCTUnwrap(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { [tracker] _ in tracker },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {},
                makeThumbnailPlanner: {
                    if let thumbnailPlanner { return thumbnailPlanner }
#if DEBUG
                    return CollectionBrowseThumbnailWindowPlanner()
#else
                    return OfflineThumbnailPlanner()
#endif
                },
                installDownloadableMediaWindow:
                    installDownloadableMediaWindow
            )
        )
        let playbackSession = registry.startSession(config: config)
        let chrome = MobilePlayerChromeController(
            playerBackgroundColor: .red,
            allowsNavigationBackSwipe: displayMode == .collectionBrowser
        )
        let rootViewController = UIViewController()
        let navigationController = PlayerNavigationController(
            rootViewController: rootViewController
        )
        let playerViewController = MobilePlayerHostingController(
            rootView: MobilePlayerView(
                playbackSession: playbackSession,
                onDismiss: {},
                chrome: chrome,
                artworkDependencyCache: JavaScriptLibraryFixtures.cache
            )
        )
        playerViewController.installNavigationTitle(chrome: chrome)
        let browserViewController = MobilePlayerBrowserPageViewController(
            playbackSession: playbackSession,
            chrome: chrome,
            tokenProvider: tokenProvider,
            externalDisplayTokenUpdater: externalDisplayTokenUpdater
        )
        let modeController = MobilePlayerSessionModeController(
            playbackSession: playbackSession,
            chrome: chrome,
            navigationController: navigationController,
            browserViewController: browserViewController,
            pagerViewController: playerViewController,
            initialMode: displayMode
        )
        browserViewController.modeController = modeController

        let viewControllers: [UIViewController]
        switch displayMode {
        case .onePerPage:
            viewControllers = [
                rootViewController,
                browserViewController,
                playerViewController,
            ]
        case .collectionBrowser:
            viewControllers = [rootViewController, browserViewController]
        }
        navigationController.setViewControllers(
            viewControllers,
            animated: false
        )

        let window = UIWindow(windowScene: foregroundScene)
        window.frame = CGRect(
            x: 0,
            y: 0,
            width: 390,
            height: 844
        )
        window.rootViewController = navigationController
        window.isHidden = false
        navigationController.view.frame = window.bounds
        navigationController.view.layoutIfNeeded()
        playerViewController.loadViewIfNeeded()
        playerViewController.view.frame = navigationController.view.bounds
        playerViewController.view.layoutIfNeeded()
        browserViewController.loadViewIfNeeded()
        browserViewController.view.frame = navigationController.view.bounds
        browserViewController.view.layoutIfNeeded()

        self.registry = registry
        self.playbackSession = playbackSession
        self.chrome = chrome
        self.rootViewController = rootViewController
        self.playerViewController = playerViewController
        self.browserViewController = browserViewController
        self.navigationController = navigationController
        self.modeController = modeController
        self.window = window
        interactionController = PlayerInteractionController(
            navigationController: navigationController,
            playerViewController: playerViewController,
            browserViewController: browserViewController,
            modeController: modeController,
            chrome: chrome,
            onDismiss: { [dismissRecorder] in
                dismissRecorder.record()
            }
        )
    }

    func tearDown() {
        playbackSession.stopAndDisconnect()
        interactionController?.invalidate()
        modeController.invalidate()
        interactionController = nil
        window.isHidden = true
        window.rootViewController = nil
    }
}

@MainActor
extension MobilePlayerInteractionCoordinatorTests {

    private func interactionCollection() throws -> SuggestedItem {
#if DEBUG
        try cachedLandscape().item
#else
        try XCTUnwrap(SuggestedItemsService.item(resourceName: "landscape_sublime"))
#endif
    }

    private func defaultFixture(
        displayMode: MobilePlayerDisplayMode,
        tokenProvider: (@MainActor (PlayerPagePosition) -> GeneratedToken)? = nil,
        externalDisplayTokenUpdater: (@MainActor (GeneratedToken) -> Void)? = nil
    ) throws -> PlayerInteractionTestFixture {
        let item = try interactionCollection()
#if DEBUG
        let config = MobilePlayerConfig(initialItemId: item.id)
#else
        let first = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 0))
        let placeholder = GeneratedToken(
            fullCollectionId: item.id, collectionName: item.name, address: item.address,
            id: first.id, tokenIndex: 0, content: .web(.html("")),
            displayName: first.displayName, displayTokenId: first.displayTokenId, url: nil
        )
        let config = MobilePlayerConfig(initialItemId: item.id, specificToken: placeholder)
#endif
        return try PlayerInteractionTestFixture(
            displayMode: displayMode,
            config: config,
            tokenProvider: tokenProvider,
            externalDisplayTokenUpdater: externalDisplayTokenUpdater
        )
    }

#if DEBUG
    private func cachedLandscape() throws -> (item: SuggestedItem, media: [DownloadableMediaDescriptor], images: [UIImage]) {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "landscape_sublime"))
        let count = CollectionCatalog.tokenCount(specificCollectionId: item.id)
        let media = try (0..<count).map { index in
            try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: item.id, tokenIndex: index))
        }
        let cache = DownloadableMediaCache.shared
        let images = media.map { _ in UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { _ in } }
        let cached = try media.flatMap { descriptor in
            let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(
                specificCollectionId: item.id, tokenIndex: descriptor.tokenIndex
            ))
            return [descriptor] + sources.descriptorsByDescendingQuality
        }
        for descriptor in cached {
            cache.installDecodedImageForTesting(images[descriptor.tokenIndex], for: descriptor)
        }
        addTeardownBlock {
            await MainActor.run {
                for descriptor in cached { cache.removeDecodedImageForTesting(for: descriptor) }
            }
        }
        return (item, media, images)
    }

    func testDefaultFixtureSeedsPagerAndGridImages() throws {
        let fixture = try defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let session = fixture.playbackSession
        let snapshot = try XCTUnwrap(session.collectionBrowseSnapshot())
        let cache = DownloadableMediaCache.shared
        XCTAssertGreaterThan(snapshot.itemCount, 0)
        for index in 0..<snapshot.itemCount {
            let position = try XCTUnwrap(snapshot.pagePosition(forTokenIndex: index))
            let primary = try XCTUnwrap(session.downloadableMediaDescriptor(pagePosition: position))
            let image = try XCTUnwrap(cache.cachedDecodedImage(for: primary))
            let sources = try XCTUnwrap(session.thumbnailPlanner.imageSourcesCache.resolveImageSources(
                snapshot: snapshot, tokenIndex: index
            ))
            for descriptor in sources.descriptorsByDescendingQuality {
                XCTAssertTrue(cache.cachedDecodedImage(for: descriptor) === image)
            }
        }
    }

    func testDeactivatingPagerKeepsUnseenPageLazyAndTransparent() throws {
        let (item, _, images) = try cachedLandscape()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            makeViewingSessionTracker: { _ in PlayerInteractionTestViewingTracker() },
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            installDownloadableMediaWindow: { _, _ in }
        ))
        let session = registry.startSession(config: MobilePlayerConfig(initialItemId: item.id))
        defer { session.stopAndDisconnect() }
        let player = HorizontalPlayerContainer(
            playbackSession: session,
            chrome: MobilePlayerChromeController(playerBackgroundColor: .red, allowsNavigationBackSwipe: false),
            webGenerativePresentationMode: .aspectFit,
            onFocusedPagePositionUpdate: { _ in }, onSettledPagePositionUpdate: { _, _ in true },
            onUnavailableNavigation: {}, onToggleChrome: {}, onZoomStateChange: { _ in }
        )
        player.loadViewIfNeeded()
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let next = try XCTUnwrap(pager.dataSource?.pageViewController(pager, viewControllerAfter: current))
        XCTAssertFalse(next.isViewLoaded)
        player.deactivatePagerForCollectionBrowser()
        XCTAssertFalse(next.isViewLoaded)
        player.activatePagerAfterModeSwitch(destination: .initial)
        next.loadViewIfNeeded()
        next.beginAppearanceTransition(true, animated: false)
        next.endAppearanceTransition()
        defer {
            next.beginAppearanceTransition(false, animated: false)
            next.endAppearanceTransition()
        }
        func artwork(in view: UIView) -> UIImageView? {
            if let image = view as? UIImageView, image.image === images[1] { return image }
            for child in view.subviews {
                if let image = artwork(in: child) { return image }
            }
            return nil
        }
        let image = try XCTUnwrap(artwork(in: next.view))
        XCTAssertEqual(image.backgroundColor, .clear)
        XCTAssertFalse(image.isOpaque)
    }

    private func unresolvedPager() async throws -> PlayerInteractionTestFixture {
        let item = try cachedLandscape().item
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage,
            config: MobilePlayerConfig(initialItemId: item.id, initialTokenId: "removed-token", initialTokenIndex: Int.max)
        )
        let ready = await waitUntil(timeout: 5) {
            fixture.chrome.pagerProvider != nil && fixture.navigationController.transitionCoordinator == nil
        }
        XCTAssertTrue(ready)
        return fixture
    }

    func testRevisitingRealPageThroughResolvedWidgetRecordsBothVisits() async throws {
        try await checkWidgetPageRevisit(missingSavedToken: false)
    }

    func testRevisitingRealPageThroughUnresolvedWidgetRecordsBothVisits() async throws {
        try await checkWidgetPageRevisit(missingSavedToken: true)
    }

    private func checkWidgetPageRevisit(missingSavedToken: Bool) async throws {
        let (item, media, _) = try cachedLandscape()
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "removed-token",
            tokenIndex: media.count, tokenCount: media.count + 1, updatedAt: .distantPast
        )
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: try XCTUnwrap(media.last).tokenId,
            progress: missingSavedToken ? saved : nil
        ))
        XCTAssertEqual(insertion.isAnchorProgressResolved, !missingSavedToken)
        XCTAssertEqual(insertion.anchorTokenIndex, 0)
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage,
            config: MobilePlayerConfig(
                initialItemId: item.id, continueViewingCollectionId: item.id, widgetTokenInsertion: insertion
            )
        )
        defer { fixture.tearDown() }

        let ready = await waitUntil(timeout: 5) {
            fixture.chrome.layoutInteractionState.pagePosition == .initial &&
                fixture.navigationController.transitionCoordinator == nil
        }
        XCTAssertTrue(ready)
        let player = try XCTUnwrap(fixture.chrome.pagerProvider as? HorizontalPlayerContainer)
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let source = try XCTUnwrap(pager.dataSource)
        let delegate = try XCTUnwrap(pager.delegate)

        func swipe(_ direction: UIPageViewController.NavigationDirection) async throws {
            let current = try XCTUnwrap(pager.viewControllers?.first)
            let destination = try XCTUnwrap(direction == .forward
                ? source.pageViewController(pager, viewControllerAfter: current)
                : source.pageViewController(pager, viewControllerBefore: current))
            delegate.pageViewController?(pager, willTransitionTo: [destination])
            let finished = await withCheckedContinuation { continuation in
                pager.setViewControllers([destination], direction: direction, animated: false) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertTrue(finished)
            delegate.pageViewController?(
                pager, didFinishAnimating: finished, previousViewControllers: [current], transitionCompleted: true
            )
        }

        func assertSettled(_ position: PlayerPagePosition, visits: [Int], line: UInt = #line) async {
            XCTAssertEqual(player.pagerCurrentPagePosition(), position, line: line)
            await PlayerPersistenceUpdates.flush()
            let beforeFlush = await fixture.tracker.viewedIndices
            XCTAssertEqual(beforeFlush, visits, line: line)
            fixture.modeController.flushPendingViewingProgress()
            fixture.modeController.flushPendingViewingProgress()
            await PlayerPersistenceUpdates.flush()
            let recorded = await fixture.tracker.viewedIndices
            XCTAssertEqual(recorded, visits, line: line)
        }

        let firstRealPage = PlayerPagePosition.initial.advanced(by: 1)
        await assertSettled(.initial, visits: [])
        try await swipe(.forward)
        await assertSettled(firstRealPage, visits: [0])
        try await swipe(.reverse)
        await assertSettled(.initial, visits: [0])
        try await swipe(.forward)
        await assertSettled(firstRealPage, visits: [0, 0])

        let pendingRestart = try XCTUnwrap(fixture.playbackSession.restartCollection())
        fixture.chrome.setPlayerContentHiddenForCardTransition(true)
        await pendingRestart.value
        await assertSettled(firstRealPage, visits: [0, 0])
        let didRestart = await fixture.tracker.didRestart
        XCTAssertFalse(didRestart)
        XCTAssertTrue(fixture.playbackSession.isInsertedWidgetToken(pagePosition: .initial))
        XCTAssertNil(fixture.playbackSession.restartCollection())
        fixture.chrome.setPlayerContentHiddenForCardTransition(false)

        let restart = try XCTUnwrap(fixture.playbackSession.restartCollection())
        await restart.value
        let restarted = await waitUntil(timeout: 5) {
            player.canRestartCollection && player.pagerCurrentPagePosition() == .initial
        }
        XCTAssertTrue(restarted)
        await assertSettled(.initial, visits: [0, 0, 0])
        try await swipe(.forward)
        await assertSettled(.initial.advanced(by: 1), visits: [0, 0, 0, 1])
    }

    func testCachedEdgeTapsReuseTheVisiblePageAndRestorePaging() async throws {
        let fixture = try await unresolvedPager()
        defer { fixture.tearDown() }
        let player = try XCTUnwrap(fixture.chrome.pagerProvider as? HorizontalPlayerContainer)
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let tap = try XCTUnwrap(player.view.gestureRecognizers?.compactMap { $0 as? PlayerEdgeTapGestureRecognizer }.first)
        let bounds = player.view.bounds
        XCTAssertGreaterThan(bounds.width, 0)

        tap.simulateTap(at: CGPoint(x: bounds.maxX - 10, y: bounds.midY))
        let moved = await waitUntil(timeout: 5) {
            player.pagerCurrentPagePosition() == .initial.advanced(by: 1) && player.canRestartCollection && tap.state == .possible
        }
        guard moved else { return XCTFail("The pager did not settle and reset after a right edge tap") }
        XCTAssertTrue(pager.viewControllers?.first === current)
        XCTAssertNotNil(pager.dataSource)
        tap.simulateTap(at: CGPoint(x: bounds.minX + 10, y: bounds.midY))
        let returned = await waitUntil(timeout: 5) {
            player.pagerCurrentPagePosition() == .initial && player.canRestartCollection
        }
        XCTAssertTrue(returned)
        XCTAssertTrue(pager.viewControllers?.first === current)
        XCTAssertNotNil(pager.dataSource)
        await PlayerPersistenceUpdates.flush()
        let viewed = await fixture.tracker.viewedIndices
        XCTAssertEqual(viewed, [1, 0])
    }

    func testCancelledSwipeDismissesPendingRestartWithoutAcceptingFallbackPage() async throws {
        let fixture = try await unresolvedPager()
        defer { fixture.tearDown() }
        let player = try XCTUnwrap(fixture.chrome.pagerProvider as? HorizontalPlayerContainer)
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let pending = try XCTUnwrap(pager.dataSource?.pageViewController(pager, viewControllerAfter: current))
        let delegate = try XCTUnwrap(pager.delegate)
        let session = fixture.playbackSession
        let fallback = session.getToken(pagePosition: .initial)
        XCTAssertNil(session.progress(pagePosition: .initial, resolvedToken: fallback))

        let restart = try XCTUnwrap(session.restartCollection())
        delegate.pageViewController?(pager, willTransitionTo: [pending])
        XCTAssertFalse(player.canRestartCollection)
        player.navigatePager(.forward)
        XCTAssertNil(session.restartCollection())
        pending.beginAppearanceTransition(true, animated: false)
        pending.endAppearanceTransition()
        current.beginAppearanceTransition(false, animated: false)
        current.endAppearanceTransition()
        player.flushPagerViewingProgress()
        current.beginAppearanceTransition(true, animated: false)
        current.endAppearanceTransition()
        pending.beginAppearanceTransition(false, animated: false)
        pending.endAppearanceTransition()
        delegate.pageViewController?(
            pager, didFinishAnimating: true, previousViewControllers: [current], transitionCompleted: false
        )
        player.flushPagerViewingProgress()
        await restart.value
        await PlayerPersistenceUpdates.flush()
        let didRestart = await fixture.tracker.didRestart
        let cancelled = await fixture.tracker.viewedIndices
        XCTAssertFalse(didRestart)
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertTrue(player.canRestartCollection)
        XCTAssertEqual(player.pagerCurrentPagePosition(), .initial)
        XCTAssertNil(session.progress(pagePosition: .initial, resolvedToken: fallback))

        session.goForward()
        let settled = await waitUntil(timeout: 5) {
            session.progress(pagePosition: .initial, resolvedToken: fallback) != nil
        }
        XCTAssertTrue(settled)
        await PlayerPersistenceUpdates.flush()
        let viewed = await fixture.tracker.viewedIndices
        XCTAssertEqual(viewed, [1])
    }

    func testCancelledBrowserPreparationKeepsFallbackPageSuppressedUntilCommit() async throws {
        let fixture = try await unresolvedPager()
        defer { fixture.tearDown() }
        let session = fixture.playbackSession
        let fallback = session.getToken(pagePosition: .initial)
        var didApply: Bool?
        fixture.modeController.switchToCollectionBrowser(targetPagePosition: nil) { didApply = $0 }
        XCTAssertNil(didApply)
        fixture.browserViewController.cancelPendingDisplayPreparation()
        XCTAssertEqual(didApply, false)
        fixture.modeController.flushPendingViewingProgress()
        await PlayerPersistenceUpdates.flush()
        let cancelled = await fixture.tracker.viewedIndices
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertNil(session.progress(pagePosition: .initial, resolvedToken: fallback))

        fixture.modeController.switchToCollectionBrowser(targetPagePosition: nil) { didApply = $0 }
        let committed = await waitUntil { didApply == true }
        XCTAssertTrue(committed)
        XCTAssertNotNil(session.progress(pagePosition: .initial, resolvedToken: fallback))
    }

    func testPagerExternalDisplayPreloadSurvivesCancelledSwipeAndRefreshesAfterBrowsing() async throws {
        let (item, media, images) = try cachedLandscape()
        guard media.count > 6, media.allSatisfy(\.isStaticImage) else {
            return XCTFail("Expected a collection of at least seven static images")
        }
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: media[1].tokenId,
            progress: .init(
                collectionId: item.id, collectionName: item.name, tokenId: media[6].tokenId,
                tokenIndex: 6, tokenCount: media.count, updatedAt: .distantPast
            )
        ))

        updateExternalDisplayToken(.empty)
        let display = ExternalDisplayViewController()
        display.loadViewIfNeeded()
        display.beginAppearanceTransition(true, animated: false)
        display.endAppearanceTransition()
        defer {
            display.beginAppearanceTransition(false, animated: false)
            display.endAppearanceTransition()
            updateExternalDisplayToken(.empty)
        }
        var window: PlayerDownloadableMediaWindow?
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage,
            config: MobilePlayerConfig(initialItemId: item.id, widgetTokenInsertion: insertion),
            installDownloadableMediaWindow: { installed, _ in window = installed }
        )
        defer { fixture.tearDown() }

        func assertDisplay(_ index: Int, preload: Int?, line: UInt = #line) async {
            let expectedURL = preload.map { media[$0].url }
            let matched = await waitUntil(timeout: 5) {
                fixture.navigationController.transitionCoordinator == nil &&
                    display.imageFallbackPreloadForTesting == expectedURL &&
                    display.view.subviews.contains { ($0 as? UIImageView)?.image === images[index] && !$0.isHidden }
            }
            XCTAssertTrue(
                matched,
                "Expected image \(index) and preload \(String(describing: expectedURL)), got \(String(describing: display.imageFallbackPreloadForTesting))",
                line: line
            )
        }

        await assertDisplay(1, preload: 6)
        fixture.playbackSession.goBack()
        await assertDisplay(5, preload: 4)

        let player = try XCTUnwrap(fixture.chrome.pagerProvider as? HorizontalPlayerContainer)
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let pending = try XCTUnwrap(pager.dataSource?.pageViewController(pager, viewControllerAfter: current))
        let delegate = try XCTUnwrap(pager.delegate)
        delegate.pageViewController?(pager, willTransitionTo: [pending])
        pending.beginAppearanceTransition(true, animated: false)
        pending.endAppearanceTransition()
        XCTAssertEqual(window?.currentDescriptor, media[1])
        XCTAssertEqual(window?.adjacentDescriptor, media[6])
        await waitForNextMainQueueTurn()
        await assertDisplay(5, preload: 4)
        pending.beginAppearanceTransition(false, animated: false)
        pending.endAppearanceTransition()
        delegate.pageViewController?(
            pager, didFinishAnimating: true, previousViewControllers: [current], transitionCompleted: false
        )
        XCTAssertEqual(window?.currentDescriptor, media[5])
        XCTAssertEqual(window?.adjacentDescriptor, media[4])
        await waitForNextMainQueueTurn()
        await assertDisplay(5, preload: 4)

        fixture.modeController.switchToCollectionBrowser(targetPagePosition: nil)
        await assertDisplay(5, preload: nil)
        XCTAssertEqual(fixture.modeController.activeMode, .collectionBrowser)
        fixture.modeController.switchToOnePerPage(targetPagePosition: nil)
        await assertDisplay(5, preload: 6)
        XCTAssertEqual(fixture.modeController.activeMode, .onePerPage)
    }
#endif

    func testBrowserTracksCardTransitionVisibilityWhenRevealedAndOnscreen() async throws {
        let fixture = try defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let browser = fixture.browserViewController
        let content = try XCTUnwrap(browser.children.first?.view)
        let moreButton = try XCTUnwrap(browser.navigationItem.rightBarButtonItem)

        XCTAssertNil(browser.view.window)
        fixture.chrome.setPlayerContentHiddenForCardTransition(true)
        fixture.navigationController.popViewController(animated: false)
        fixture.navigationController.view.layoutIfNeeded()
        XCTAssertNotNil(browser.view.window)
        XCTAssertEqual(content.alpha, 0)
        XCTAssertFalse(content.isUserInteractionEnabled)
        XCTAssertNil(moreButton.menu)

        browser.seedNavigationTitles()
        XCTAssertNil(moreButton.menu)
        fixture.chrome.setPlayerContentHiddenForCardTransition(false)
        let didReveal = await waitUntil {
            content.alpha == 1 && content.isUserInteractionEnabled && moreButton.menu != nil
        }
        XCTAssertTrue(didReveal)

        fixture.chrome.setPlayerContentHiddenForCardTransition(true)
        let didHide = await waitUntil {
            content.alpha == 0 && !content.isUserInteractionEnabled && moreButton.menu == nil
        }
        XCTAssertTrue(didHide)
    }

    func testBrowserFocusDefersTokenAndExternalDisplayUntilSettle() throws {
        let item = try interactionCollection()
        let itemCount = CollectionCatalog.tokenCount(
            specificCollectionId: item.id
        )
        let token = GeneratedToken(
            fullCollectionId: item.id,
            collectionName: item.name,
            address: item.address,
            id: "1",
            content: .web(.html("")),
            displayName: item.name,
            displayTokenId: "#1",
            url: nil
        )
        var resolvedPagePositions = [PlayerPagePosition]()
        var externalDisplayTokens = [GeneratedToken]()
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .collectionBrowser,
            config: MobilePlayerConfig(
                initialItemId: item.id,
                initialTokenIndex: 2
            ),
            tokenProvider: {
                resolvedPagePositions.append($0)
                return token
            },
            externalDisplayTokenUpdater: {
                externalDisplayTokens.append($0)
            }
        )
        defer { fixture.tearDown() }
        let contentViewController = try XCTUnwrap(
            fixture.browserViewController.children.first
                as? VerticalCollectionBrowserViewController
        )
        fixture.chrome.setPlayerNavigationTitle(
            collectionTitle: token.collectionName,
            pageLabel: ""
        )
        resolvedPagePositions.removeAll()
        externalDisplayTokens.removeAll()

        let backwardPosition = PlayerPagePosition(position: -1)
        contentViewController.onFocusedPagePosition?(backwardPosition)

        XCTAssertEqual(
            fixture.chrome.playerNavigationTitleController.title,
            MobilePlayerNavigationTitleState(
                collectionTitle: token.collectionName,
                pageLabel: Strings.pagePosition(
                    current: 2,
                    total: itemCount
                )
            )
        )
        let forwardPosition = PlayerPagePosition(position: 1)
        contentViewController.onFocusedPagePosition?(forwardPosition)
        XCTAssertEqual(
            fixture.chrome.playerNavigationTitleController.title,
            MobilePlayerNavigationTitleState(
                collectionTitle: token.collectionName,
                pageLabel: Strings.pagePosition(
                    current: 4,
                    total: itemCount
                )
            )
        )
        XCTAssertTrue(resolvedPagePositions.isEmpty)
        XCTAssertTrue(externalDisplayTokens.isEmpty)

        XCTAssertEqual(
            contentViewController.onSettledPagePosition?(
                forwardPosition,
                false
            ),
            true
        )
        XCTAssertEqual(resolvedPagePositions, [forwardPosition])
        XCTAssertEqual(externalDisplayTokens, [token])
    }

    func testDisconnectFlushDoesNotUpdateExternalDisplay() throws {
        let token = GeneratedToken(
            fullCollectionId: "collection",
            collectionName: "Collection",
            address: "",
            id: "1",
            content: .web(.html("")),
            displayName: "Collection #1",
            displayTokenId: "#1",
            url: nil
        )
        var resolvedPagePositions = [PlayerPagePosition]()
        var externalDisplayTokens = [GeneratedToken]()
        let fixture = try defaultFixture(
            displayMode: .collectionBrowser,
            tokenProvider: {
                resolvedPagePositions.append($0)
                return token
            },
            externalDisplayTokenUpdater: {
                externalDisplayTokens.append($0)
            }
        )
        defer { fixture.tearDown() }
        let contentViewController = try XCTUnwrap(
            fixture.browserViewController.children.first
                as? VerticalCollectionBrowserViewController
        )
        resolvedPagePositions.removeAll()
        externalDisplayTokens.removeAll()
        let display = PlayerInteractionDisconnectFlushDisplay {
            _ = contentViewController.onSettledPagePosition?(.initial, false)
        }
        fixture.playbackSession.attach(display: display)

        fixture.playbackSession.stopAndDisconnect()

        XCTAssertEqual(resolvedPagePositions, [.initial])
        XCTAssertTrue(externalDisplayTokens.isEmpty)
    }

    func testWidgetReconciliationPreparesPostCommitThumbnailWindow()
        async throws {
        let item = try interactionCollection()
        let tokenCount = CollectionCatalog.tokenCount(
            specificCollectionId: item.id
        )
        let anchorTokenIndex = 2
        let insertedTokenIndex = 3
        let insertion = PlayerWidgetTokenInsertion(
            insertedToken: GeneratedToken(
                fullCollectionId: item.id,
                collectionName: item.name,
                address: item.address,
                id: "widget-token",
                content: .web(.html("")),
                displayName: "Widget token",
                displayTokenId: "widget-token",
                url: nil
            ),
            insertedTokenIndex: insertedTokenIndex,
            anchorProgress: PlayerViewingPosition(
                collectionId: item.id,
                collectionName: item.name,
                tokenId: "anchor-token",
                tokenIndex: anchorTokenIndex,
                tokenCount: tokenCount,
                hasViewedToEnd: false
            ),
            isAnchorProgressResolved: true
        )
        let planner = OfflineThumbnailPlanner()
        weak var browser: VerticalCollectionBrowserViewController?
        var installations = [(request: CollectionBrowseThumbnailWindowPlanRequest, window: PlayerDownloadableMediaWindow)]()
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage,
            config: MobilePlayerConfig(
                initialItemId: item.id,
                widgetTokenInsertion: insertion
            ),
            thumbnailPlanner: planner,
            installDownloadableMediaWindow: { window, _ in
                guard browser?.hasPreparedTransition == false else { return }
                guard let plan = planner.lastPlan else { return XCTFail("Window installed without a completed plan") }
                XCTAssertEqual(window, plan.window)
                installations.append((plan.request, window))
            }
        )
        defer { fixture.tearDown() }
        let content = try XCTUnwrap(fixture.browserViewController.children.first as? VerticalCollectionBrowserViewController)
        browser = content
        XCTAssertNil(fixture.playbackSession.collectionBrowseSnapshot())
        XCTAssertNil(planner.lastPlan)

        fixture.navigationController.setViewControllers(
            [fixture.rootViewController, fixture.browserViewController],
            animated: false
        )
        fixture.navigationController.view.layoutIfNeeded()
        fixture.modeController.noteNavigationDidShow(
            fixture.browserViewController
        )
        let snapshot = try XCTUnwrap(fixture.playbackSession.collectionBrowseSnapshot())
        XCTAssertEqual(snapshot.collectionId, item.id)
        XCTAssertEqual(snapshot.initialTokenIndex, anchorTokenIndex)
        XCTAssertTrue(content.hasPreparedTransition)

        let installed = await waitUntil(timeout: 2) { !installations.isEmpty }
        guard installed else { return XCTFail("No thumbnail window installed after widget reconciliation") }
        let installation = try XCTUnwrap(installations.first)
        XCTAssertEqual(installation.request.snapshot, snapshot)
        XCTAssertEqual(installation.request.window.tokenIndex, anchorTokenIndex)
        XCTAssertEqual(installation.window.currentDescriptor.collectionId, item.id)
        XCTAssertEqual(installations.count, 1)
        XCTAssertEqual(fixture.modeController.activeMode, .collectionBrowser)
        XCTAssertEqual(
            fixture.navigationController.viewControllers,
            [fixture.rootViewController, fixture.browserViewController]
        )

#if DEBUG
        let preparations = content.thumbnailWindowMetrics.preparations
#endif
        fixture.modeController.noteNavigationDidShow(
            fixture.browserViewController
        )
        XCTAssertFalse(content.hasPreparedTransition)
#if DEBUG
        XCTAssertEqual(content.thumbnailWindowMetrics.preparations, preparations)
#endif
        await waitForNextMainQueueTurn()
        XCTAssertEqual(installations.count, 1)
    }

    private func gestureIdentifiers(in view: UIView) -> Set<ObjectIdentifier> {
        Set((view.gestureRecognizers ?? []).map(ObjectIdentifier.init))
    }

    private func waitForNextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 1,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), deadline.timeIntervalSinceNow > 0 {
            await waitForNextMainQueueTurn()
        }
        return condition()
    }

    private func makeSelection(
        hasLoadedImage: Bool
    ) -> MobilePlayerBrowserTransitionSelection {
        MobilePlayerBrowserTransitionSelection(
            selectedSnapshot: MobilePlayerBrowserItemSnapshot(
                tokenIndex: 0,
                pagePosition: .initial,
                descriptor: nil,
                fallbackImageSize: CGSize(width: 120, height: 120),
                hasLoadedImage: hasLoadedImage,
                frameInWindow: CGRect(x: 20, y: 120, width: 120, height: 120),
                snapshotView: UIView(frame: CGRect(
                    x: 0,
                    y: 0,
                    width: 120,
                    height: 120
                ))
            ),
            visibleNeighborSnapshots: []
        )
    }

    func testUninstalledControllerHasNoSideEffectsAndDeallocates() async throws {
        let fixture = try defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        weak var weakController: PlayerInteractionController?

        do {
            let controller = try XCTUnwrap(fixture.interactionController)
            weakController = controller
            XCTAssertNil(
                fixture.navigationController.canEnforceNavigationBarChromeVisibility
            )
            XCTAssertNil(fixture.chrome.onCollectionBrowserExpandRequest)
            XCTAssertNil(fixture.navigationController.cardTransitionOverlayView)
            XCTAssertNil(fixture.playerViewController.onAccessibilityEscape)
            XCTAssertNil(fixture.playerViewController.onPlayerLayout)
            XCTAssertNil(fixture.browserViewController.onAccessibilityEscape)
            XCTAssertNil(fixture.browserViewController.onPlayerLayout)

            fixture.browserViewController.setPlayerPageBackground(color: .orange)
            fixture.chrome.setPlayerBackgroundColor(.green)
            await Task.yield()
            await waitForNextMainQueueTurn()

            XCTAssertTrue(
                fixture.browserViewController.view.backgroundColor?
                    .isVisuallyEqual(to: .orange) == true
            )

            controller.invalidate()
            fixture.interactionController = nil
        }

        XCTAssertNil(weakController)
    }

    func testInstallAndInvalidateAreIdempotentAndCleanUp() throws {
        let fixture = try defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let controller = try XCTUnwrap(fixture.interactionController)
        let playerGestureIdentifiersBeforeInstall = gestureIdentifiers(
            in: fixture.playerViewController.view
        )
        let navigationBarGestureIdentifiersBeforeInstall = gestureIdentifiers(
            in: fixture.navigationController.navigationBar
        )

        controller.install()

        let installedPlayerGestures = (
            fixture.playerViewController.view.gestureRecognizers ?? []
        ).filter {
            !playerGestureIdentifiersBeforeInstall.contains(ObjectIdentifier($0))
        }
        let installedNavigationBarGestures = (
            fixture.navigationController.navigationBar.gestureRecognizers ?? []
        ).filter {
            !navigationBarGestureIdentifiersBeforeInstall.contains(
                ObjectIdentifier($0)
            )
        }
        let installedPlayerGestureIdentifiers = Set(
            installedPlayerGestures.map(ObjectIdentifier.init)
        )
        let installedNavigationBarGestureIdentifiers = Set(
            installedNavigationBarGestures.map(ObjectIdentifier.init)
        )
        let canvasView = try XCTUnwrap(
            fixture.navigationController.cardTransitionOverlayView
        )

        XCTAssertEqual(installedPlayerGestures.count, 4)
        XCTAssertEqual(installedNavigationBarGestures.count, 1)
        XCTAssertTrue(installedPlayerGestures.allSatisfy {
            $0.delegate === controller
        })
        XCTAssertTrue(installedNavigationBarGestures.allSatisfy {
            $0.delegate === controller
        })
        XCTAssertTrue(canvasView.superview === fixture.navigationController.view)
        XCTAssertNotNil(fixture.playerViewController.onAccessibilityEscape)
        XCTAssertNotNil(fixture.playerViewController.onPlayerLayout)
        XCTAssertNotNil(fixture.browserViewController.onAccessibilityEscape)
        XCTAssertNotNil(fixture.browserViewController.onPlayerLayout)

        controller.install()

        XCTAssertEqual(
            gestureIdentifiers(in: fixture.playerViewController.view)
                .subtracting(playerGestureIdentifiersBeforeInstall),
            installedPlayerGestureIdentifiers
        )
        XCTAssertEqual(
            gestureIdentifiers(in: fixture.navigationController.navigationBar)
                .subtracting(navigationBarGestureIdentifiersBeforeInstall),
            installedNavigationBarGestureIdentifiers
        )
        XCTAssertTrue(
            fixture.navigationController.cardTransitionOverlayView === canvasView
        )

        controller.invalidate()
        controller.invalidate()

        XCTAssertTrue(
            gestureIdentifiers(in: fixture.playerViewController.view)
                .isDisjoint(with: installedPlayerGestureIdentifiers)
        )
        XCTAssertTrue(
            gestureIdentifiers(in: fixture.navigationController.navigationBar)
                .isDisjoint(with: installedNavigationBarGestureIdentifiers)
        )
        XCTAssertNil(fixture.navigationController.cardTransitionOverlayView)
        XCTAssertNil(canvasView.superview)
        XCTAssertTrue(canvasView.subviews.isEmpty)
        XCTAssertNil(fixture.playerViewController.onAccessibilityEscape)
        XCTAssertNil(fixture.playerViewController.onPlayerLayout)
        XCTAssertNil(fixture.browserViewController.onAccessibilityEscape)
        XCTAssertNil(fixture.browserViewController.onPlayerLayout)
        XCTAssertNil(
            fixture.navigationController.canEnforceNavigationBarChromeVisibility
        )

    }

    func testInvalidatedFacadeDeallocates() throws {
        let fixture = try defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        weak var weakController: PlayerInteractionController?

        do {
            let controller = try XCTUnwrap(fixture.interactionController)
            controller.install()
            controller.invalidate()
            weakController = controller
            fixture.interactionController = nil
        }

        XCTAssertNil(weakController)
    }

    func testReinstallRestoresChromeStateAndObservations() async throws {
        let fixture = try defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let controller = try XCTUnwrap(fixture.interactionController)
        let didFinishInitialNavigationTransition = await waitUntil {
            fixture.navigationController.transitionCoordinator == nil
        }
        XCTAssertTrue(didFinishInitialNavigationTransition)
        controller.install()

        let installedPlayerGestures = gestureIdentifiers(
            in: fixture.playerViewController.view
        )
        let installedNavigationBarGestures = gestureIdentifiers(
            in: fixture.navigationController.navigationBar
        )
        let canvasView = try XCTUnwrap(
            fixture.navigationController.cardTransitionOverlayView
        )

        controller.invalidate()
        fixture.chrome.setPlayerBackgroundColor(.green)
        fixture.chrome.setControlsVisible(false)

        controller.install()
        controller.install()

        XCTAssertEqual(
            gestureIdentifiers(in: fixture.playerViewController.view),
            installedPlayerGestures
        )
        XCTAssertEqual(
            gestureIdentifiers(in: fixture.navigationController.navigationBar),
            installedNavigationBarGestures
        )
        XCTAssertTrue(
            fixture.navigationController.cardTransitionOverlayView === canvasView
        )
        XCTAssertTrue(canvasView.superview === fixture.navigationController.view)
        XCTAssertTrue(canvasView.backgroundColor?.isVisuallyEqual(to: .green) == true)
        XCTAssertEqual(fixture.navigationController.navigationBar.alpha, 0)
        XCTAssertEqual(
            fixture.navigationController.canEnforceNavigationBarChromeVisibility?(),
            true
        )
        XCTAssertNotNil(fixture.chrome.onCollectionBrowserExpandRequest)
        XCTAssertNotNil(fixture.playerViewController.onAccessibilityEscape)
        XCTAssertNotNil(fixture.playerViewController.onPlayerLayout)
        XCTAssertNotNil(fixture.browserViewController.onAccessibilityEscape)
        XCTAssertNotNil(fixture.browserViewController.onPlayerLayout)

        fixture.chrome.setPlayerBackgroundColor(.blue)
        fixture.chrome.setControlsVisible(true)
        let didApplyChromeChanges = await waitUntil {
            canvasView.backgroundColor?.isVisuallyEqual(to: .blue) == true
                && fixture.navigationController.navigationBar.alpha == 1
        }
        XCTAssertTrue(didApplyChromeChanges)
    }

    func testBackAndAccessibilityRoutingAndObservationTeardown() async throws {
        let fixture = try defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let layoutStateProviderID = UUID()
        fixture.chrome.setLiveLayoutInteractionStateProvider(
            id: layoutStateProviderID
        ) {
            .empty
        }
        defer {
            fixture.chrome.clearLiveLayoutInteractionStateProvider(
                id: layoutStateProviderID
            )
        }
        let controller = try XCTUnwrap(fixture.interactionController)
        controller.install()
        let canvasView = try XCTUnwrap(
            fixture.navigationController.cardTransitionOverlayView
        )

        let didFinishInitialNavigationTransition = await waitUntil {
            fixture.navigationController.transitionCoordinator == nil
        }
        XCTAssertTrue(didFinishInitialNavigationTransition)

        XCTAssertNotNil(
            fixture.playerViewController.navigationItem.leftBarButtonItem
        )
        XCTAssertNotNil(fixture.browserViewController.navigationItem.backAction)
        XCTAssertTrue(fixture.playerViewController.accessibilityPerformEscape())
        XCTAssertEqual(fixture.dismissRecorder.count, 1)

        fixture.navigationController.setViewControllers(
            [fixture.rootViewController, fixture.browserViewController],
            animated: false
        )
        controller.didShowPlayerAfterNavigationTransition()

        let didFinishBrowserNavigationTransition = await waitUntil {
            fixture.navigationController.transitionCoordinator == nil
        }
        XCTAssertTrue(didFinishBrowserNavigationTransition)

        XCTAssertTrue(fixture.browserViewController.accessibilityPerformEscape())
        XCTAssertEqual(fixture.dismissRecorder.count, 2)

        fixture.chrome.setPlayerBackgroundColor(.green)
        let didApplyBackgroundColor = await waitUntil {
            canvasView.backgroundColor?.isVisuallyEqual(to: .green) == true
        }
        XCTAssertTrue(didApplyBackgroundColor)

        controller.invalidate()
        fixture.chrome.setPlayerBackgroundColor(.blue)
        fixture.chrome.setControlsVisible(false)
        fixture.chrome.setNavigationBackSwipeAllowed(false)
        await Task.yield()
        await waitForNextMainQueueTurn()

        XCTAssertTrue(
            canvasView.backgroundColor?
                .isVisuallyEqual(to: .green) == true
        )
        XCTAssertNil(
            fixture.playerViewController.navigationItem.leftBarButtonItem
        )
        XCTAssertNil(fixture.browserViewController.navigationItem.backAction)
        XCTAssertNil(fixture.playerViewController.onAccessibilityEscape)
        XCTAssertNil(fixture.browserViewController.onAccessibilityEscape)
    }

    func testExpandFallbackZoomRejectionAndCallbackClearing() throws {
        let fixture = try defaultFixture(
            displayMode: .collectionBrowser
        )
        defer { fixture.tearDown() }
        let controller = try XCTUnwrap(fixture.interactionController)
        controller.install()
        let invalidSelection = makeSelection(hasLoadedImage: false)

        let invalidResult = fixture.chrome.requestCollectionBrowserExpand(
            invalidSelection
        )
        if case .fallbackToImmediateOpen = invalidResult {
        } else {
            XCTFail("An invalid expand selection should fall back")
        }
        XCTAssertNil(fixture.playerViewController.view.superview)
        XCTAssertFalse(fixture.chrome.isPlayerContentHiddenForCardTransition)
        XCTAssertTrue(
            fixture.navigationController.cardTransitionOverlayView?
                .subviews.isEmpty == true
        )

        fixture.chrome.setPlayerContentZoomed(true)
        let zoomedResult = fixture.chrome.requestCollectionBrowserExpand(
            makeSelection(hasLoadedImage: true)
        )
        if case .rejected = zoomedResult {
        } else {
            XCTFail("A zoomed player should reject card expansion")
        }

        controller.invalidate()

        XCTAssertNil(fixture.chrome.onCollectionBrowserExpandRequest)
        let resultAfterInvalidation = fixture.chrome
            .requestCollectionBrowserExpand(makeSelection(hasLoadedImage: true))
        if case .fallbackToImmediateOpen = resultAfterInvalidation {
        } else {
            XCTFail("Expand should restore its fallback after invalidation")
        }

        controller.install()

        XCTAssertNotNil(fixture.chrome.onCollectionBrowserExpandRequest)
        let resultAfterReinstall = fixture.chrome
            .requestCollectionBrowserExpand(makeSelection(hasLoadedImage: true))
        if case .rejected = resultAfterReinstall {
        } else {
            XCTFail("A reinstalled controller should reject expansion while zoomed")
        }
    }
}
