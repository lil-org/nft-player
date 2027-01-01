import UIKit
import WebKit
import PlayerCatalog
import PlayerMedia
@_spi(Testing) import PlayerMediaCache
import XCTest
@_spi(Testing) import PlayerSync
import PlayerPlayback
@testable import nft_player_ios

nonisolated final class MobilePlayerInteractionCoordinatorTests: CollectionTokenFixtureTestCase {}

private actor PlayerInteractionTestViewingTracker:
    PlayerViewingSessionTracking {

    private(set) var viewed = [PlayerViewingProgress]()
    var viewedIndices: [Int] { viewed.map(\.tokenIndex) }
    private(set) var didRestart = false

    func prepareRestartUpdate(
        collectionId: String?
    ) async -> PlayerContinueViewingUpdate? {
        nil
    }

    func beginRestart(update: PlayerContinueViewingUpdate?, firstTokenIndex: Int) async {
        didRestart = true
    }

    func markViewed(_ progress: PlayerViewingProgress) async {
        viewed.append(progress)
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
        displayMode: PlayerDisplayMode,
        config: PlayerPlaybackConfiguration,
        playbackOverride: PlayerPlaybackSession? = nil,
        windowSize: CGSize = CGSize(width: 390, height: 844),
        registry sharedRegistry: MobilePlaybackSessionRegistry? = nil,
        viewingTracker: (any PlayerViewingSessionTracking)? = nil,
        tokenProvider:
            (@MainActor (PlayerPagePosition) -> GeneratedToken?)? = nil,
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
        let registry = sharedRegistry ?? MobilePlaybackSessionRegistry(
            dependencies: .init(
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
                installDownloadableMediaWindow: installDownloadableMediaWindow,
                renderExternalDisplay: { item, replay in
                    if let externalDisplayTokenUpdater {
                        if let item { externalDisplayTokenUpdater(item.token) }
                    } else {
                        ExternalDisplayViewController.show(item, replay: replay)
                    }
                }
            )
        )
        let tracker = self.tracker
        let playback = playbackOverride ?? PlayerPlaybackSession(config: config, tracker: viewingTracker ?? tracker)
        let playbackSession = registry.startSession(playback: playback)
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
            tokenProvider: tokenProvider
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
        window.frame = CGRect(origin: .zero, size: windowSize)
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
        try prepareCollectionFixture("fidenza").item
#endif
    }

    private func defaultFixture(
        displayMode: PlayerDisplayMode,
        tokenProvider: (@MainActor (PlayerPagePosition) -> GeneratedToken?)? = nil,
        externalDisplayTokenUpdater: (@MainActor (GeneratedToken) -> Void)? = nil
    ) async throws -> PlayerInteractionTestFixture {
        let item = try interactionCollection()
        return try PlayerInteractionTestFixture(
            displayMode: displayMode,
            config: await .fixture(collectionId: item.id),
            tokenProvider: tokenProvider,
            externalDisplayTokenUpdater: externalDisplayTokenUpdater
        )
    }

#if DEBUG
    private func cachedLandscape() throws -> (item: SuggestedItem, media: [PlayerMediaDescriptor], images: [UIImage]) {
        let item = try prepareCollectionFixture("landscape_sublime").item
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

    func testDefaultFixtureSeedsPagerAndGridImages() async throws {
        let fixture = try await defaultFixture(displayMode: .onePerPage)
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

    func testDeactivatingPagerKeepsUnseenPageLazyAndTransparent() async throws {
        let (item, _, images) = try cachedLandscape()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            installDownloadableMediaWindow: { _, _ in }
        ))
        let session = registry.startSession(
            playback: .init(config: try await .fixture(collectionId: item.id), tracker: PlayerInteractionTestViewingTracker())
        )
        defer { session.stopAndDisconnect() }
        let player = HorizontalPlayerContainer(
            playbackSession: session,
            chrome: MobilePlayerChromeController(playerBackgroundColor: .red, allowsNavigationBackSwipe: false),
            webGenerativePresentationMode: .aspectFit,
            onFocusedPageUpdate: { _ in }, onSettledPageUpdate: { _, _ in true },
            onUnavailableNavigation: {}, onToggleChrome: {}, onZoomStateChange: { _ in }
        )
        player.loadViewIfNeeded()
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let next = try XCTUnwrap(pager.dataSource?.pageViewController(pager, viewControllerAfter: current))
        XCTAssertFalse(next.isViewLoaded)
        player.deactivatePagerForCollectionBrowser()
        XCTAssertFalse(next.isViewLoaded)
        player.activatePagerAfterModeSwitch(destination: session.initialPage)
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
        let source = CollectionCatalog.Source(id: item.id)
        let removed = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "removed-token",
            tokenIndex: source.tokenCount, tokenCount: source.tokenCount + 1, updatedAt: .distantPast
        )
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage,
            config: await PlayerPlaybackConfiguration(source: source, start: .resume(removed))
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
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: try XCTUnwrap(media.last).tokenId,
            progress: missingSavedToken ? saved : nil
        )
        let insertion = try XCTUnwrap(candidate)
        XCTAssertEqual(insertion.isAnchorProgressResolved, !missingSavedToken)
        XCTAssertEqual(insertion.anchorTokenIndex, 0)
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage,
            config: await PlayerPlaybackConfiguration(source: .init(id: item.id), start: .widget(insertion))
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
        let fallback = try XCTUnwrap(session.page(at: .initial))
        XCTAssertNil(session.progress(for: fallback))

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
        XCTAssertNil(session.progress(for: fallback))

        session.goForward()
        let settled = await waitUntil(timeout: 5) {
            session.progress(for: fallback) != nil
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
        let fallback = try XCTUnwrap(session.page(at: .initial))
        var didApply: Bool?
        fixture.modeController.switchToCollectionBrowser(targetPagePosition: nil) { didApply = $0 }
        XCTAssertNil(didApply)
        fixture.browserViewController.cancelPendingDisplayPreparation()
        XCTAssertEqual(didApply, false)
        fixture.modeController.flushPendingViewingProgress()
        await PlayerPersistenceUpdates.flush()
        let cancelled = await fixture.tracker.viewedIndices
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertNil(session.progress(for: fallback))

        fixture.modeController.switchToCollectionBrowser(targetPagePosition: nil) { didApply = $0 }
        let committed = await waitUntil { didApply == true }
        XCTAssertTrue(committed)
        XCTAssertNotNil(session.progress(for: fallback))
    }

    func testViewAgainSavesTheOnlyPlayablePageAfterProgressChangesElsewhere() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let data = Data(#"{"version":2,"count":3,"firstId":"0","urlSuffix":["0.png",null,null]}"#.utf8)
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let config = try await PlayerPlaybackConfiguration(source: .init(id: item.id, preparedCollection: collection))
        let descriptor = try XCTUnwrap(config.initialToken.downloadableMediaDescriptor)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { _ in }
        DownloadableMediaCache.shared.installDecodedImageForTesting(image, for: descriptor)
        defer { DownloadableMediaCache.shared.removeDecodedImageForTesting(for: descriptor) }

        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        let store = PlayerViewingProgressStore(userDefaults: defaults)
        addTeardownBlock {
            await PlayerPersistenceUpdates.flush()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage, config: config,
            viewingTracker: PlayerViewingSessionTracker(continueViewingCollectionId: item.id, progressStore: store),
            thumbnailPlanner: OfflineThumbnailPlanner()
        )
        defer { fixture.tearDown() }
        let session = fixture.playbackSession
        let ready = await waitUntil(timeout: 5) {
            fixture.chrome.layoutInteractionState.pagePosition == .initial && fixture.modeController.canRestartCollection
        }
        XCTAssertTrue(ready)
        XCTAssertNil(session.destination(from: .initial, direction: .forward))
        await PlayerPersistenceUpdates.flush()
        let initial = await store.progressSnapshot()
        XCTAssertEqual(initial.recentContinueViewingProgresses.map(\.tokenIndex), [0])
        await store.save(PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "1", tokenIndex: 1,
            tokenCount: 3, updatedAt: Date()
        ))
        let synced = await store.progressSnapshot()
        XCTAssertEqual(synced.recentContinueViewingProgresses.map(\.tokenIndex), [1])

        let restart = try XCTUnwrap(session.restartCollection())
        await restart.value
        let settled = await waitUntil(timeout: 5) { fixture.modeController.canRestartCollection }
        XCTAssertTrue(settled)
        await PlayerPersistenceUpdates.flush()
        let replay = await store.progressSnapshot()
        XCTAssertEqual(replay.progress(collectionId: item.id)?.tokenIndex, 0)
        XCTAssertTrue(replay.recentContinueViewingProgresses.isEmpty)
    }

    func testViewAgainReloadsExternalArtworkOnlyForTheCommittingSession() async throws {
        let prepared = try prepareCollectionFixture("hypertype")
        let item = prepared.item
        let first = try XCTUnwrap(prepared.tokens.items.first)
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": 2, "ids": [first.id, "missing"],
            "hash": [try XCTUnwrap(first.hash), NSNull()] as [Any]
        ])
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let config = try await PlayerPlaybackConfiguration(source: .init(id: item.id, preparedCollection: collection))
        updateExternalDisplayToken(.empty)
        let display = try ExternalDisplayIntegrationFixture(token: config.initialToken, size: CGSize(width: 360, height: 480))
        defer { display.close() }
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage, config: config, thumbnailPlanner: OfflineThumbnailPlanner()
        )
        defer { fixture.tearDown() }
        let session = fixture.playbackSession
        XCTAssertNil(session.destination(from: .initial, direction: .forward))
        func waitForDocument(_ count: Int) async throws -> String {
            let ready = await waitUntil(timeout: 15) {
                fixture.chrome.layoutInteractionState.pagePosition == .initial && fixture.modeController.canRestartCollection
                    && display.probe.documents.count >= count && !display.webView.isLoading
            }
            display.assertNoFallback()
            XCTAssertTrue(ready, """
                Expected document \(count), received \(display.probe.documents.count), loading \(display.webView.isLoading)
                Page \(String(describing: fixture.chrome.layoutInteractionState.pagePosition)), restart enabled \(fixture.modeController.canRestartCollection)
                """)
            XCTAssertEqual(display.probe.documents.count, count)
            XCTAssertEqual(display.probe.documents.last?["tokenId"] as? String, first.id)
            return try XCTUnwrap(display.probe.documents.last?["generation"] as? String)
        }
        let original = try await waitForDocument(1)

        let cancelled = try XCTUnwrap(session.restartCollection())
        cancelled.cancel()
        await cancelled.value
        let other = fixture.registry.startSession(playback: .init(config: config, tracker: fixture.tracker))
        defer { other.stopAndDisconnect() }
        let otherDisplay = PlayerInteractionDisconnectFlushDisplay(onFlush: {})
        other.attach(display: otherDisplay)
        let unrelated = try XCTUnwrap(other.restartCollection())
        await unrelated.value
        let unchanged = try await display.snapshot()
        XCTAssertEqual(unchanged["generation"] as? String, original)

        let restart = try XCTUnwrap(session.restartCollection())
        await restart.value
        let next = try await waitForDocument(2)
        XCTAssertNotEqual(next, original)
        let replayed = try await display.snapshot()
        XCTAssertEqual(replayed["tokenId"] as? String, first.id)
        XCTAssertEqual(replayed["generation"] as? String, next)
        fixture.modeController.flushPendingViewingProgress()
        await PlayerPersistenceUpdates.flush()
        let visits = await fixture.tracker.viewedIndices
        XCTAssertEqual(visits, [0, 0])
    }

    func testProgressFlushBeforeFirstBrowserLayoutDoesNotConsumeDisplayFocus() async throws {
        let item = try cachedLandscape().item
        let tracker = PlayerInteractionTestViewingTracker()
        var outputs = [GeneratedToken]()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            installDownloadableMediaWindow: { _, _ in },
            renderExternalDisplay: { item, _ in
                if let item { outputs.append(item.token) }
            }
        ))
        let session = registry.startSession(
            playback: .init(config: try await .fixture(collectionId: item.id, index: 1), tracker: tracker)
        )
        let chrome = MobilePlayerChromeController(playerBackgroundColor: .black, allowsNavigationBackSwipe: true)
        let browser = MobilePlayerBrowserPageViewController(playbackSession: session, chrome: chrome)
        let navigation = PlayerNavigationController(rootViewController: UIViewController())
        let mode = MobilePlayerSessionModeController(
            playbackSession: session, chrome: chrome, navigationController: navigation,
            browserViewController: browser, pagerViewController: UIViewController(), initialMode: .collectionBrowser
        )
        browser.modeController = mode
        defer {
            session.stopAndDisconnect()
            mode.invalidate()
        }
        browser.view.frame = .zero
        browser.view.layoutIfNeeded()
        browser.setBrowserActive(true)
        browser.flushSettledPosition()
        await PlayerPersistenceUpdates.flush()
        let beforeLayout = await tracker.viewedIndices
        XCTAssertEqual(beforeLayout, [1])
        XCTAssertTrue(outputs.isEmpty)

        browser.view.frame = CGRect(x: 0, y: 0, width: 390, height: 450)
        browser.view.layoutIfNeeded()
        let content = try XCTUnwrap(browser.children.first as? VerticalCollectionBrowserViewController)
        content.view.layoutIfNeeded()
        content.settleCurrentPosition()
        await PlayerPersistenceUpdates.flush()
        let afterLayout = await tracker.viewedIndices
        XCTAssertEqual(afterLayout, beforeLayout)
        XCTAssertEqual(outputs, [session.config.initialToken])
    }

    func testBrowserPanDefersToBothBackGesturesAcrossPagerRoundTrip() async throws {
        let fixture = try await defaultFixture(displayMode: .collectionBrowser, externalDisplayTokenUpdater: { _ in })
        defer { fixture.tearDown() }
        let controller = try XCTUnwrap(fixture.interactionController)
        let navigation = fixture.navigationController
        let browser = fixture.browserViewController
        let grid = try XCTUnwrap(browser.children.first?.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let unrelated = UIScrollView()
        browser.view.addSubview(unrelated)
        browser.setBrowserActive(true)
        controller.install()

        func checkPriority(on top: UIViewController) async throws {
            let settled = await waitUntil(timeout: 5) {
                navigation.topViewController === top && navigation.transitionCoordinator == nil
            }
            guard settled else { return XCTFail("Navigation did not settle on \(top)") }
            controller.didShowPlayerAfterNavigationTransition()
            XCTAssertEqual(navigation.isNavigationBackBlockedForTesting, top === fixture.playerViewController)
            guard top === browser else { return }
            let edge = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
            let content = try XCTUnwrap(navigation.interactiveContentPopGestureRecognizer)
            for back in [edge, content] {
                XCTAssertTrue(navigation.requiresFailureForTesting(grid.panGestureRecognizer, of: back))
                XCTAssertFalse(navigation.requiresFailureForTesting(unrelated.panGestureRecognizer, of: back))
            }
        }

        try await checkPriority(on: browser)
        navigation.pushViewController(fixture.playerViewController, animated: false)
        try await checkPriority(on: fixture.playerViewController)
        XCTAssertTrue(navigation.popViewController(animated: false) === fixture.playerViewController)
        try await checkPriority(on: browser)
    }

    func testBrowserResizeAfterPagerRoundTripCannotTakeExternalDisplay() async throws {
        let item = try cachedLandscape().item
        var outputs = [GeneratedToken]()
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage, config: await .fixture(collectionId: item.id),
            windowSize: CGSize(width: 390, height: 450),
            externalDisplayTokenUpdater: { outputs.append($0) }
        )
        defer { fixture.tearDown() }
        let mode = fixture.modeController
        func resize(width: CGFloat, height: CGFloat) {
            fixture.window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            fixture.navigationController.view.frame = fixture.window.bounds
            fixture.navigationController.view.layoutIfNeeded()
            fixture.browserViewController.view.frame = fixture.window.bounds
            fixture.browserViewController.view.layoutIfNeeded()
        }
        let ready = await waitUntil(timeout: 5) {
            mode.canRestartCollection && fixture.chrome.layoutInteractionState.pagePosition == .initial && !outputs.isEmpty
        }
        guard ready else { return XCTFail("The initial page did not settle") }
        for target in [PlayerDisplayMode.collectionBrowser, .onePerPage, .collectionBrowser] {
            var completed: Bool?
            if target == .collectionBrowser {
                mode.switchToCollectionBrowser(targetPagePosition: nil) { completed = $0 }
            } else {
                mode.switchToOnePerPage(targetPagePosition: .initial) { completed = $0 }
            }
            let settled = await waitUntil(timeout: 5) { completed != nil && mode.canRestartCollection }
            guard settled, completed == true else { return XCTFail("Could not switch to \(target)") }
            XCTAssertEqual(mode.activeMode, target)
            await waitForNextMainQueueTurn()
        }
        XCTAssertEqual(fixture.browserViewController.currentPagePosition, .initial)
        await PlayerPersistenceUpdates.flush()
        let beforeResize = await fixture.tracker.viewed.last
        XCTAssertEqual(beforeResize?.hasBeenViewedToEnd, false)
        let other = fixture.registry.startSession(
            playback: .init(config: try await .fixture(collectionId: item.id, index: 4), tracker: fixture.tracker)
        )
        other.showOnExternalDisplay(other.config.initialToken)
        XCTAssertEqual(outputs.last, other.config.initialToken)
        outputs.removeAll()

        resize(width: 325, height: 950)
        await PlayerPersistenceUpdates.flush()
        let afterResize = await fixture.tracker.viewed.last
        XCTAssertEqual(afterResize?.tokenIndex, 0)
        XCTAssertEqual(afterResize?.hasBeenViewedToEnd, true)
        XCTAssertTrue(outputs.isEmpty)
        other.stopAndDisconnect()
        XCTAssertEqual(outputs, [fixture.playbackSession.config.initialToken])
    }

    func testTwoWindowsKeepExternalArtworkAndPreloadAcrossBothCloseOrders() async throws {
        let (item, media, images) = try cachedLandscape()
        let source = CollectionCatalog.Source(id: item.id)
        let removed = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "removed-token",
            tokenIndex: media.count, tokenCount: media.count + 1, updatedAt: .distantPast
        )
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

        func assertDisplay(_ index: Int, preload: Int?, line: UInt = #line) async {
            let matched = await waitUntil(timeout: 5) {
                display.imageFallbackPreloadForTesting == preload.map { media[$0].url } &&
                    display.view.subviews.contains { ($0 as? UIImageView)?.image === images[index] && !$0.isHidden }
            }
            XCTAssertTrue(matched, "Expected external artwork \(index)", line: line)
        }

        for closeOwner in [true, false] {
            let browser = try PlayerInteractionTestFixture(
                displayMode: .collectionBrowser, config: await .init(source: source, start: .resume(removed))
            )
            defer { browser.tearDown() }
            browser.browserViewController.setBrowserActive(true)
            await assertDisplay(0, preload: nil)
            let pager = try PlayerInteractionTestFixture(
                displayMode: .onePerPage, config: await .fixture(collectionId: item.id, index: 2),
                registry: browser.registry
            )
            defer { pager.tearDown() }
            await assertDisplay(2, preload: 3)
            browser.modeController.flushPendingViewingProgress()
            await assertDisplay(2, preload: 3)

            let preparation = try XCTUnwrap(browser.playbackSession.prepareCollectionBrowse(containing: .init(position: 4)))
            let prepared = expectation(description: "Browser moved without settling")
            browser.browserViewController.prepareForDisplay(using: preparation, publishWhenStable: false) { result in
                XCTAssertEqual(result, .prepared)
                prepared.fulfill()
            }
            await fulfillment(of: [prepared], timeout: 2)
            browser.modeController.flushPendingViewingProgress()
            await assertDisplay(2, preload: 3)

            if closeOwner {
                pager.playbackSession.stopAndDisconnect()
                await assertDisplay(4, preload: nil)
            } else {
                browser.playbackSession.stopAndDisconnect()
                await assertDisplay(2, preload: 3)
            }
        }
    }

    func testPagerExternalDisplayPreloadSurvivesCancelledSwipeAndRefreshesAfterBrowsing() async throws {
        let (item, media, images) = try cachedLandscape()
        guard media.count > 6, media.allSatisfy(\.isStaticImage) else {
            return XCTFail("Expected a collection of at least seven static images")
        }
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: media[1].tokenId,
            progress: .init(
                collectionId: item.id, collectionName: item.name, tokenId: media[6].tokenId,
                tokenIndex: 6, tokenCount: media.count, updatedAt: .distantPast
            )
        )
        let insertion = try XCTUnwrap(candidate)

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
            config: await PlayerPlaybackConfiguration(source: .init(id: item.id), start: .widget(insertion)),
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

        let previous = try XCTUnwrap(pager.dataSource?.pageViewController(pager, viewControllerBefore: current))
        delegate.pageViewController?(pager, willTransitionTo: [previous])
        previous.beginAppearanceTransition(true, animated: false)
        previous.endAppearanceTransition()
        XCTAssertTrue(pager.dataSource?.pageViewController(pager, viewControllerAfter: previous) === current)
        await assertDisplay(5, preload: 4)
        previous.beginAppearanceTransition(false, animated: false)
        previous.endAppearanceTransition()
        delegate.pageViewController?(
            pager, didFinishAnimating: true, previousViewControllers: [current], transitionCompleted: false
        )
        XCTAssertEqual(window?.currentDescriptor, media[5])
        XCTAssertEqual(window?.adjacentDescriptor, media[1])
        await assertDisplay(5, preload: 1)
        await PlayerPersistenceUpdates.flush()
        let visits = await fixture.tracker.viewedIndices
        XCTAssertEqual(visits, [5])

        let mode = fixture.modeController
        for target in [PlayerDisplayMode.collectionBrowser, .onePerPage, .collectionBrowser] {
            var completed: Bool?
            if target == .collectionBrowser {
                mode.switchToCollectionBrowser(targetPagePosition: nil) { completed = $0 }
            } else {
                mode.switchToOnePerPage(targetPagePosition: nil) { completed = $0 }
            }
            let settled = await waitUntil(timeout: 5) {
                completed != nil && mode.canRestartCollection &&
                    (target == .collectionBrowser || fixture.browserViewController.view.window == nil)
            }
            guard settled, completed == true else { return XCTFail("Could not switch to \(target)") }
            XCTAssertEqual(mode.activeMode, target)
            await assertDisplay(5, preload: target == .collectionBrowser ? nil : 6)
        }
    }
#endif

    func testBrowserTracksCardTransitionVisibilityWhenRevealedAndOnscreen() async throws {
        let fixture = try await defaultFixture(displayMode: .onePerPage)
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

        XCTAssertEqual(browser.navigationItem.backButtonTitle, fixture.playbackSession.config.initialToken.collectionName)
        browser.setBrowserActive(true)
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

    func testBrowserFocusDefersTokenAndExternalDisplayUntilSettle() async throws {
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
            config: await .fixture(collectionId: item.id, index: 2),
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

    func testPagerRestartsAtFirstPlayableArtworkAndTurnsAcrossMissingRows() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":5,"firstId":"700","hash":[null,"hash-701",null,null,"hash-704"]}
        """.utf8))
        let source = CollectionCatalog.Source(
            id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens)
        )
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "704",
            tokenIndex: 4, tokenCount: source.tokenCount, updatedAt: .distantPast
        )
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage, config: await PlayerPlaybackConfiguration(source: source, start: .resume(saved)),
            thumbnailPlanner: OfflineThumbnailPlanner()
        )
        defer { fixture.tearDown() }
        let ready = await waitUntil(timeout: 5) {
            fixture.chrome.pagerProvider?.canRestartCollection == true && fixture.navigationController.transitionCoordinator == nil
        }
        XCTAssertTrue(ready)
        let session = fixture.playbackSession
        let player = try XCTUnwrap(fixture.chrome.pagerProvider as? HorizontalPlayerContainer)
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let first = PlayerPagePosition(position: -3)
        XCTAssertEqual(session.startPagePosition(), first)
        let restart = try XCTUnwrap(session.restartCollection())
        await restart.value
        let restarted = await waitUntil(timeout: 5) {
            player.canRestartCollection && player.pagerCurrentPagePosition() == first
        }
        XCTAssertTrue(restarted)
        let current = try XCTUnwrap(pager.viewControllers?.first)
        XCTAssertNil(pager.dataSource?.pageViewController(pager, viewControllerBefore: current))
        XCTAssertNotNil(pager.dataSource?.pageViewController(pager, viewControllerAfter: current))
        session.goForward()
        let turned = await waitUntil(timeout: 5) {
            player.canRestartCollection && player.pagerCurrentPagePosition() == .initial
        }
        XCTAssertTrue(turned)
        await PlayerPersistenceUpdates.flush()
        let visits = await fixture.tracker.viewedIndices
        XCTAssertEqual(Array(visits.suffix(2)), [1, 4])
    }

    func testVisibleFinalBrowserCellOnlyCompletesTheCollectionWhenPlayable() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        for finalHash: String? in [nil, "hash-702"] {
            let hashes: [String?] = ["hash-700", "hash-701", finalHash]
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": hashes.count, "firstId": "700", "hash": hashes
            ])
            let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
            let fixture = try PlayerInteractionTestFixture(
                displayMode: .collectionBrowser,
                config: await .init(source: .init(id: item.id, preparedCollection: collection)),
                externalDisplayTokenUpdater: { _ in }, thumbnailPlanner: OfflineThumbnailPlanner()
            )
            defer { fixture.tearDown() }
            let browser = try XCTUnwrap(fixture.browserViewController.children.first as? VerticalCollectionBrowserViewController)
            fixture.browserViewController.setBrowserActive(true)
            browser.view.layoutIfNeeded()
            let grid = try XCTUnwrap(browser.view.subviews.compactMap { $0 as? UICollectionView }.first)
            grid.layoutIfNeeded()
            let last = try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: hashes.count - 1, section: 0)))
            XCTAssertTrue(grid.bounds.contains(last.frame))
            browser.settleCurrentPosition()
            fixture.modeController.flushPendingViewingProgress()
            await PlayerPersistenceUpdates.flush()
            let visits = await fixture.tracker.viewed
            XCTAssertEqual(visits.last?.tokenIndex, 0)
            XCTAssertEqual(visits.contains(where: \.hasBeenViewedToEnd), finalHash != nil)

            let selection = finalHash == nil ? 0 : 1
            await selectBrowserItem(selection, in: fixture, browser: browser, grid: grid)
            let recorded = await fixture.tracker.viewed.dropFirst(visits.count)
            XCTAssertEqual(recorded.map(\.tokenIndex), [selection])
            XCTAssertEqual(recorded.first?.hasViewedToEnd, finalHash != nil)
        }
    }

    func testBrowserSelectionSavesVisibleCompletionEvenWhenProgressChangesBeforePresentation() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let data = Data(#"{"version":2,"count":3,"firstId":"700","hash":["a","b","c"]}"#.utf8)
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        for (conflict, selection) in [(false, 0), (true, 0), (true, 1)] {
            try await withPresentedBrowser(collection, conflictBeforePresentation: conflict) { fixture, browser, grid, store in
                let last = try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: 2, section: 0)))
                XCTAssertTrue(grid.bounds.contains(last.frame))
                let before = await store.progressSnapshot()
                XCTAssertEqual(before.progress(collectionId: item.id)?.tokenIndex, conflict ? 1 : 0)
                XCTAssertEqual(before.viewedToEndCollectionIds.contains(item.id), !conflict)
                XCTAssertEqual(before.recentContinueViewingProgresses.map(\.tokenIndex), conflict ? [1] : [])

                await selectBrowserItem(selection, in: fixture, browser: browser, grid: grid)
                let after = await store.progressSnapshot()
                XCTAssertEqual(after.progress(collectionId: item.id)?.tokenIndex, selection)
                XCTAssertTrue(after.viewedToEndCollectionIds.contains(item.id))
                XCTAssertTrue(after.recentContinueViewingProgresses.isEmpty)
            }
        }
    }

    func testReturningToBrowserWithoutTurningPagePreservesNewerProgressFromAnotherSession() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let hashes = (700..<760).map { "hash-\($0)" }
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": hashes.count, "firstId": "700", "hash": hashes
        ])
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        for useBack in [false, true] {
            var displayedIndex: Int?
            try await withPresentedBrowser(collection, externalDisplayTokenUpdater: { displayedIndex = $0.tokenIndex }) {
                fixture, browser, grid, store in
                let initial = await store.progressSnapshot()
                XCTAssertEqual(initial.progress(collectionId: item.id)?.tokenIndex, 0)
                XCTAssertEqual(browser.currentPagePosition, .initial)
                await selectBrowserItem(1, in: fixture, browser: browser, grid: grid)
                let selected = await store.progressSnapshot()
                XCTAssertEqual(selected.progress(collectionId: item.id)?.tokenIndex, 1)

                await saveProgressFromAnotherSession(at: 20, in: collection, store: store)
                let newer = await store.progressSnapshot()
                XCTAssertEqual(newer.progress(collectionId: item.id)?.tokenIndex, 20)

                await returnToBrowser(in: fixture, useBack: useBack)
                fixture.modeController.flushPendingViewingProgress()
                await PlayerPersistenceUpdates.viewing.flush()
                let returned = await store.progressSnapshot()
                XCTAssertEqual(returned.progress(collectionId: item.id), newer.progress(collectionId: item.id))
                XCTAssertEqual(browser.currentPagePosition, PlayerPagePosition(position: 1))
                XCTAssertEqual(displayedIndex, 1)

                browser.scrollToFirstItemAndPublish()
                let moved = await waitUntil(timeout: 3) { displayedIndex == 0 }
                XCTAssertTrue(moved)
                await PlayerPersistenceUpdates.viewing.flush()
                let first = await store.progress(collectionId: item.id)
                XCTAssertEqual(first?.tokenIndex, 0)
            }
        }
    }

    private func withPresentedBrowser(
        _ collection: PreparedCollection, conflictBeforePresentation: Bool = false,
        externalDisplayTokenUpdater: @escaping @MainActor (GeneratedToken) -> Void = { _ in },
        test: @MainActor (
            PlayerInteractionTestFixture, VerticalCollectionBrowserViewController, UICollectionView, PlayerViewingProgressStore
        ) async throws -> Void
    ) async throws {
        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("Could not open test defaults") }
        let store = PlayerViewingProgressStore(userDefaults: defaults)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let opening = CollectionOpeningCoordinator(gate: .init(), dependencies: .init(
            progressStore: store,
            flushPersistenceUpdates: { await PlayerPersistenceUpdates.viewing.flush() },
            prepareCollection: { _, _ in collection },
            makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
        ))
        var pending: PlayerPlaybackSession?
        await opening.open(
            collectionId: collection.item.id, intent: .resume(), preparation: .init(), present: { pending = $0 }
        )
        let session = try XCTUnwrap(pending)
        if conflictBeforePresentation {
            await saveProgressFromAnotherSession(at: 1, in: collection, store: store)
        }
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .collectionBrowser, config: session.config, playbackOverride: session,
            externalDisplayTokenUpdater: externalDisplayTokenUpdater, thumbnailPlanner: OfflineThumbnailPlanner()
        )
        defer { fixture.tearDown() }
        let browser = try XCTUnwrap(
            fixture.browserViewController.children.first as? VerticalCollectionBrowserViewController
        )
        fixture.browserViewController.setBrowserActive(true)
        browser.view.layoutIfNeeded()
        let grid = try XCTUnwrap(browser.view.subviews.compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()
        browser.settleCurrentPosition()
        session.didPresent()
        fixture.modeController.flushPendingViewingProgress()
        await PlayerPersistenceUpdates.viewing.flush()
        try await test(fixture, browser, grid, store)
    }

    private func saveProgressFromAnotherSession(
        at index: Int, in collection: PreparedCollection, store: PlayerViewingProgressStore
    ) async {
        let item = collection.item
        let tokens = collection.tokens.items
        store.makeViewingSessionTracker(for: item.id).enqueueViewed(PlayerViewingPosition(
            collectionId: item.id, collectionName: item.name, tokenId: tokens[index].id,
            tokenIndex: index, tokenCount: tokens.count
        ))
        await PlayerPersistenceUpdates.viewing.flush()
    }

    private func selectBrowserItem(
        _ index: Int, in fixture: PlayerInteractionTestFixture,
        browser: VerticalCollectionBrowserViewController, grid: UICollectionView
    ) async {
        fixture.modeController.stagePagerViewForTransition()
        let ready = await waitUntil(timeout: 3) {
            fixture.navigationController.transitionCoordinator == nil &&
                fixture.chrome.pagerProvider != nil && fixture.modeController.canRestartCollection
        }
        XCTAssertTrue(ready)
        XCTAssertEqual(fixture.chrome.pagerProvider?.canRestartCollection, false)
        fixture.chrome.onCollectionBrowserExpandRequest = { _ in .fallbackToImmediateOpen }
        let chosen = IndexPath(item: index, section: 0)
        XCTAssertTrue(browser.collectionView(grid, shouldSelectItemAt: chosen))
        browser.collectionView(grid, didSelectItemAt: chosen)
        let opened = await waitUntil(timeout: 5) {
            fixture.modeController.activeMode == .onePerPage && fixture.modeController.canRestartCollection
        }
        XCTAssertTrue(opened)
        fixture.modeController.flushPendingViewingProgress()
        await PlayerPersistenceUpdates.viewing.flush()
    }

    private func returnToBrowser(in fixture: PlayerInteractionTestFixture, useBack: Bool) async {
        if useBack {
            fixture.navigationController.setViewControllers(
                [fixture.rootViewController, fixture.browserViewController], animated: false
            )
            fixture.navigationController.view.layoutIfNeeded()
            fixture.modeController.noteNavigationDidShow(fixture.browserViewController)
        } else {
            fixture.modeController.switchToCollectionBrowser(targetPagePosition: nil)
        }
        let returned = await waitUntil(timeout: 5) {
            fixture.modeController.activeMode == .collectionBrowser && fixture.modeController.canRestartCollection
        }
        XCTAssertTrue(returned)
    }

    func testReturningFromWidgetPreservesUnresolvedProgressUntilSelection() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":4,"firstId":"700","hash":[null,"hash-701",null,"hash-703"]}
        """.utf8))
        let source = CollectionCatalog.Source(id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens))
        for (savedIndex, useBack) in [(1, false), (2, false), (2, true)] {
            let saved = PlayerViewingProgress(
                collectionId: item.id, collectionName: item.name, tokenId: tokens.items[savedIndex].id,
                tokenIndex: savedIndex, tokenCount: source.tokenCount, updatedAt: .distantPast
            )
            let candidate = await CollectionCatalog.widgetTokenInsertion(
                source: source, widgetTokenId: "703", progress: saved
            )
            let insertion = try XCTUnwrap(candidate)
            XCTAssertEqual(insertion.anchorTokenIndex, 1)
            XCTAssertEqual(insertion.isAnchorProgressResolved, savedIndex == 1)
            let fixture = try PlayerInteractionTestFixture(
                displayMode: .onePerPage, config: await .init(source: source, start: .widget(insertion)),
                externalDisplayTokenUpdater: { _ in }, thumbnailPlanner: OfflineThumbnailPlanner()
            )
            defer { fixture.tearDown() }
            let ready = await waitUntil(timeout: 5) {
                fixture.chrome.layoutInteractionState.pagePosition == .initial && fixture.navigationController.transitionCoordinator == nil
            }
            XCTAssertTrue(ready)
            let session = fixture.playbackSession
            XCTAssertTrue(session.isInsertedWidgetToken(pagePosition: .initial))
            await returnToBrowser(in: fixture, useBack: useBack)
            XCTAssertFalse(session.isInsertedWidgetToken(pagePosition: .initial))
            XCTAssertEqual(fixture.browserViewController.currentPagePosition, .initial)
            fixture.modeController.flushPendingViewingProgress()
            await PlayerPersistenceUpdates.flush()
            let visits = await fixture.tracker.viewedIndices
            XCTAssertEqual(visits, savedIndex == 1 ? [1] : [])

            guard savedIndex == 2 else { continue }
            var switched = false
            fixture.modeController.switchToOnePerPage(targetPagePosition: .initial) { switched = $0 }
            let selected = await waitUntil(timeout: 5) { switched }
            XCTAssertTrue(selected)
            await PlayerPersistenceUpdates.flush()
            let selectedVisits = await fixture.tracker.viewedIndices
            XCTAssertEqual(selectedVisits, [1])
        }
    }

    func testTappingUnavailableArtworkPreservesBrowserFocusAndUnresolvedProgress() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":3,"firstId":"700","hash":["hash-700",null,"hash-702"]}
        """.utf8))
        let source = CollectionCatalog.Source(
            id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens)
        )
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "701",
            tokenIndex: 1, tokenCount: source.tokenCount, updatedAt: .distantPast
        )
        let config = try await PlayerPlaybackConfiguration(source: source, start: .resume(saved))
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .collectionBrowser, config: config,
            externalDisplayTokenUpdater: { _ in }, thumbnailPlanner: OfflineThumbnailPlanner()
        )
        defer { fixture.tearDown() }
        let browser = try XCTUnwrap(
            fixture.browserViewController.children.first as? VerticalCollectionBrowserViewController
        )
        fixture.browserViewController.setBrowserActive(true)
        browser.view.layoutIfNeeded()
        let grid = try XCTUnwrap(browser.view.subviews.compactMap { $0 as? UICollectionView }.first)
        grid.layoutIfNeeded()
        let session = fixture.playbackSession
        XCTAssertEqual(browser.currentPagePosition, .initial)
        XCTAssertNil(session.progress(for: session.initialPage))
        var requests = [Int]()
        fixture.chrome.onCollectionBrowserExpandRequest = { selection in
            requests.append(selection.selectedSnapshot.tokenIndex)
            return selection.selectedSnapshot.tokenIndex == 1 ? .fallbackToImmediateOpen : .rejected
        }

        let missing = IndexPath(item: 1, section: 0)
        XCTAssertNotNil(grid.cellForItem(at: missing))
        XCTAssertFalse(browser.collectionView(grid, shouldSelectItemAt: missing))
        browser.collectionView(grid, didSelectItemAt: missing)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(browser.currentPagePosition, .initial)
        XCTAssertNil(session.progress(for: session.initialPage))
        fixture.modeController.flushPendingViewingProgress()
        await PlayerPersistenceUpdates.flush()
        let viewed = await fixture.tracker.viewedIndices
        XCTAssertTrue(viewed.isEmpty)

        let playable = IndexPath(item: 0, section: 0)
        let cell = try XCTUnwrap(grid.cellForItem(at: playable) as? MobilePlayerCollectionBrowserCell)
        XCTAssertNil(cell.descriptor)
        XCTAssertTrue(browser.collectionView(grid, shouldSelectItemAt: playable))
        browser.collectionView(grid, didSelectItemAt: playable)
        XCTAssertEqual(requests, [0])
    }

    func testMissingBrowserTokenCannotPublishAnExternalImageOrProgress() async throws {
        let fixture = try await defaultFixture(
            displayMode: .collectionBrowser,
            tokenProvider: { _ in nil },
            externalDisplayTokenUpdater: { _ in XCTFail("No artwork was resolved") }
        )
        defer { fixture.tearDown() }
        let browser = try XCTUnwrap(
            fixture.browserViewController.children.first as? VerticalCollectionBrowserViewController
        )
        await PlayerPersistenceUpdates.flush()
        let before = await fixture.tracker.viewedIndices
        let next = PlayerPagePosition.initial.advanced(by: 1)
        XCTAssertTrue(fixture.playbackSession.canRender(pagePosition: next))
        XCTAssertEqual(browser.onSettledPagePosition?(next, false), false)
        await PlayerPersistenceUpdates.flush()
        let viewed = await fixture.tracker.viewedIndices
        XCTAssertEqual(viewed, before)
    }

    func testDisconnectFlushDoesNotUpdateExternalDisplay() async throws {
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
        let fixture = try await defaultFixture(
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
        let source = CollectionCatalog.Source(id: item.id)
        let anchorTokenIndex = 2
        let anchor = try XCTUnwrap(source.generateToken(at: anchorTokenIndex))
        let widget = try XCTUnwrap(source.generateToken(at: 3))
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            source: source, widgetTokenId: widget.id, progress: .init(
                collectionId: item.id, collectionName: item.name, tokenId: anchor.id,
                tokenIndex: anchorTokenIndex, tokenCount: source.tokenCount, updatedAt: .distantPast
            )
        )
        let insertion = try XCTUnwrap(candidate)
        let planner = OfflineThumbnailPlanner()
        weak var browser: VerticalCollectionBrowserViewController?
        var installations = [(request: CollectionBrowseThumbnailWindowPlanRequest, window: PlayerDownloadableMediaWindow)]()
        let fixture = try PlayerInteractionTestFixture(
            displayMode: .onePerPage,
            config: await PlayerPlaybackConfiguration(source: source, start: .widget(insertion)),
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
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition(), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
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
        let fixture = try await defaultFixture(displayMode: .onePerPage)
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

    private final class TestPan: UIPanGestureRecognizer {
        private var reportedState: UIGestureRecognizer.State = .possible
        var movement = CGPoint.zero

        override var state: UIGestureRecognizer.State {
            get { reportedState }
            set { reportedState = newValue }
        }

        override func translation(in view: UIView?) -> CGPoint { movement }
    }

    private final class TestScrollView: UIScrollView {
        var testPan: UIPanGestureRecognizer?
        override var panGestureRecognizer: UIPanGestureRecognizer { testPan ?? super.panGestureRecognizer }
    }

    func testOnlyAttachedPagerPansSuppressControlRevealUntilTheNextGesture() async throws {
        let fixture = try await defaultFixture(displayMode: .onePerPage, externalDisplayTokenUpdater: { _ in })
        defer { fixture.tearDown() }
        let chrome = fixture.chrome
        let coordinator = PlayerNavigationChromeCoordinator(
            navigationController: fixture.navigationController,
            playerViewController: fixture.playerViewController,
            browserViewController: fixture.browserViewController,
            modeController: fixture.modeController,
            chrome: chrome,
            onDismiss: {}
        )
        let scroll = TestScrollView()
        fixture.playerViewController.view.addSubview(scroll)
        let horizontal = TestPan()
        scroll.testPan = horizontal
        let tolerance = MobilePlayerGestureTuning.controlsRevealHorizontalScrollTolerance
        let controls = TestPan()
        let reveal = -MobilePlayerGestureTuning.controlsRevealMinimumTranslation - 1
        func send(_ state: UIGestureRecognizer.State, y: CGFloat) {
            if state == .began { chrome.setControlsVisible(false) }
            controls.state = state
            controls.movement.y = y
            coordinator.handleControlsPan(controls)
        }

        horizontal.state = .began
        horizontal.movement.x = -tolerance - 1
        send(.began, y: reveal)
        XCTAssertTrue(chrome.showControls)
        send(.ended, y: reveal)

        chrome.pagerScrollViews.register(scroll)
        send(.began, y: reveal)
        XCTAssertFalse(chrome.showControls)
        send(.ended, y: reveal)

        horizontal.state = .ended
        send(.began, y: reveal)
        XCTAssertTrue(chrome.showControls)
        send(.ended, y: reveal)

        horizontal.state = .changed
        horizontal.movement.x = tolerance
        send(.began, y: reveal)
        XCTAssertTrue(chrome.showControls)
        send(.ended, y: reveal)

        send(.began, y: 0)
        horizontal.movement.x = tolerance + 1
        send(.changed, y: reveal)
        XCTAssertFalse(chrome.showControls)
        scroll.removeFromSuperview()
        withExtendedLifetime(scroll) {
            send(.changed, y: reveal)
            XCTAssertFalse(chrome.showControls)
            send(.cancelled, y: reveal)
            send(.began, y: reveal)
            XCTAssertTrue(chrome.showControls)
        }
    }

    func testPagerRegistersItsScrollViewOnceAcrossLayoutsAndKeepsBrowserSeparate() async throws {
        let fixture = try await defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let ready = await waitUntil { fixture.chrome.pagerProvider != nil }
        XCTAssertTrue(ready)
        let player = try XCTUnwrap(fixture.chrome.pagerProvider as? HorizontalPlayerContainer)
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let paging = try XCTUnwrap(pager.view.subviews.compactMap { $0 as? UIScrollView }.first)
        let browser = try XCTUnwrap(fixture.browserViewController.browserPanGesture.view as? UICollectionView)
        XCTAssertTrue(browser.topEdgeEffect.isHidden)

        var registered = [ObjectIdentifier]()
        fixture.chrome.pagerScrollViews.onRegister = { registered.append(ObjectIdentifier($0)) }
        defer { fixture.chrome.pagerScrollViews.onRegister = nil }
        XCTAssertTrue(registered.contains(ObjectIdentifier(paging)))
        for _ in 0..<2 {
            pager.view.setNeedsLayout()
            pager.view.layoutIfNeeded()
        }
        XCTAssertEqual(Set(registered).count, registered.count)
        XCTAssertFalse(registered.contains(ObjectIdentifier(browser)))
    }

    func testRotationRecognizesOnlyPlayerZoomPinchesAcrossPageChanges() async throws {
        let fixture = try await defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let ready = await waitUntil(timeout: 5) {
            fixture.chrome.pagerProvider != nil && fixture.navigationController.transitionCoordinator == nil
        }
        XCTAssertTrue(ready)
        let player = try XCTUnwrap(fixture.chrome.pagerProvider as? HorizontalPlayerContainer)
        let pager = try XCTUnwrap(player.children.first as? UIPageViewController)
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let controller = try XCTUnwrap(fixture.interactionController)
        controller.install()
        let rotation = try XCTUnwrap(fixture.playerViewController.view.gestureRecognizers?.first {
            $0 is UIRotationGestureRecognizer && $0.delegate === controller
        })

        func zoomPinch(in page: UIViewController) throws -> UIPinchGestureRecognizer {
            let zoom = page.view.subviews.compactMap { $0 as? PlayerZoomScrollView }.first
            return try XCTUnwrap(zoom?.pinchGestureRecognizer)
        }

        let currentPinch = try zoomPinch(in: current)
        XCTAssertTrue(controller.gestureRecognizer(rotation, shouldRecognizeSimultaneouslyWith: currentPinch))

        let unrelated = UIScrollView()
        unrelated.maximumZoomScale = 2
        current.view.addSubview(unrelated)
        fixture.playerViewController.onPlayerLayout?()
        let unrelatedPinch = try XCTUnwrap(unrelated.pinchGestureRecognizer)
        XCTAssertFalse(controller.gestureRecognizer(rotation, shouldRecognizeSimultaneouslyWith: unrelatedPinch))

        let next = try XCTUnwrap(pager.dataSource?.pageViewController(pager, viewControllerAfter: current))
        pager.setViewControllers([next], direction: .forward, animated: false)
        let nextPinch = try zoomPinch(in: next)
        XCTAssertTrue(controller.gestureRecognizer(nextPinch, shouldRecognizeSimultaneouslyWith: rotation))
    }

    func testInstallAndInvalidateAreIdempotentAndCleanUp() async throws {
        let fixture = try await defaultFixture(displayMode: .onePerPage)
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

    func testInvalidatedFacadeDeallocates() async throws {
        let fixture = try await defaultFixture(displayMode: .onePerPage)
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
        let fixture = try await defaultFixture(displayMode: .onePerPage)
        defer { fixture.tearDown() }
        let controller = try XCTUnwrap(fixture.interactionController)
        let initialPageDisplayed = await waitUntil {
            fixture.navigationController.transitionCoordinator == nil
                && fixture.chrome.layoutInteractionState.pagePosition == .initial
        }
        XCTAssertTrue(initialPageDisplayed)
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
        let fixture = try await defaultFixture(displayMode: .onePerPage)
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

    func testExpandFallbackZoomRejectionAndCallbackClearing() async throws {
        let fixture = try await defaultFixture(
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
