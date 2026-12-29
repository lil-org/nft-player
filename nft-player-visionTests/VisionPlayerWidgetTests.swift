import UIKit
import XCTest
@_spi(Testing) import PlayerSync
import PlayerPlayback
@testable import nft_player_vision

nonisolated final class VisionPlayerWidgetTests: XCTestCase {}

@MainActor
extension VisionPlayerWidgetTests {
    private func makePlayer(
        syncWhileOpening: Bool = false
    ) async throws -> (VisionPlayerModel, PlayerViewingProgressStore) {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let manifest = Data("""
        {"version":2,"count":5,"firstId":"0",
         "urlSuffix":["widget.svg","catalog-next.png","movie.mp4","page.html","saved.png"]}
        """.utf8)
        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CocoaError(.fileWriteUnknown)
        }
        addTeardownBlock {
            await PlayerPersistenceUpdates.flush()
            UserDefaults.standard.removePersistentDomain(forName: suite)
#if DEBUG
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
#endif
        }
        try CollectionCatalog.installPreparedTokens(manifest, collectionId: item.id)
        let anchor = PlayerViewingProgress(
            collectionId: item.id,
            collectionName: item.name,
            tokenId: "4",
            tokenIndex: 4,
            tokenCount: 5,
            updatedAt: .distantPast
        )
        let store = PlayerViewingProgressStore(userDefaults: defaults)
        await store.save(anchor)
        let prepared = await store.prepareWidgetOpening(collectionId: item.id)
        let opening = try XCTUnwrap(prepared)
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: "0", progress: opening.progress
        ))
        if syncWhileOpening {
            let next = await store.prepareContinueViewingUpdate(collectionId: item.id)
            let synced = PlayerViewingProgress(
                collectionId: item.id, collectionName: item.name, tokenId: "2", tokenIndex: 2, tokenCount: 5,
                updatedAt: try XCTUnwrap(next).updatedAt
            )
            _ = await store.mergeSyncedProgressData(try JSONEncoder().encode([item.id: synced]))
        }
        await store.applyWidgetOpening(opening, anchor: insertion.automaticAnchorProgress)
        let bookmarks = PlayerBookmarkController(
            dependencies: .init(
                storedState: { _ in .init(isBookmarked: false, isTogglePending: false, isReady: true) },
                isBookmarked: { _ in false },
                enqueueUpdate: { _, _, _ in false }
            ),
            notificationCenter: NotificationCenter()
        )
        let model = VisionPlayerModel(
            config: VisionPlayerConfig(initialItemId: item.id, continueViewingCollectionId: item.id, widgetTokenInsertion: insertion),
            progressStore: store,
            bookmarkController: bookmarks
        )
        return (model, store)
    }

    func testRetryCoversTheViewportAndAllowsPagingWhileArtworkIsZoomed() async throws {
        let (model, _) = try await makePlayer()
        let page = VisionPlayerPageHostController(
            playerModel: model, pagePosition: .initial, preferredPrefetchDirection: .forward,
            ownsDownloadableMediaWindow: false, shouldIgnoreDoubleTap: { _, _ in false }
        )
        let view = try XCTUnwrap(page.view)
        view.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        view.layoutIfNeeded()
        let scroll = try XCTUnwrap(view.subviews.compactMap { $0 as? UIScrollView }.first)
        let artwork = try XCTUnwrap(page.viewForZooming(in: scroll))
        let offset = CGPoint(x: 36, y: 48)
        for scale: CGFloat in [2.5, 4] {
            scroll.setZoomScale(scale, animated: false)
            scroll.setContentOffset(offset, animated: false)
            let center = CGPoint(x: artwork.bounds.midX, y: artwork.bounds.midY)
            XCTAssertFalse(view.bounds.contains(artwork.convert(center, to: view)))
            XCTAssertTrue(page.requiresZoomEdgeForPaging)

            page.setRetryAction {}
            view.layoutIfNeeded()
            let overlay = try XCTUnwrap(view.subviews.last)
            XCTAssertFalse(overlay === scroll)
            XCTAssertEqual(overlay.frame, view.bounds)
            XCTAssertFalse(page.requiresZoomEdgeForPaging)
            page.setRetryAction(nil)
            XCTAssertNil(overlay.superview)
            XCTAssertEqual(scroll.zoomScale, scale)
            XCTAssertEqual(scroll.contentOffset, offset)
            XCTAssertTrue(page.requiresZoomEdgeForPaging)
        }

        page.setRetryAction {}
        let oldOverlay = try XCTUnwrap(view.subviews.last)
        page.update(
            pagePosition: .initial.advanced(by: 1), preferredPrefetchDirection: .forward,
            ownsDownloadableMediaWindow: false
        )
        XCTAssertNil(oldOverlay.superview)
        XCTAssertEqual(scroll.zoomScale, scroll.minimumZoomScale)
        XCTAssertFalse(page.requiresZoomEdgeForPaging)
    }

    private func cancelBackSwipe(
        on pager: VisionPlayerPageController, queueCommands: () -> Void
    ) throws -> Task<Void, Never> {
        pager.loadViewIfNeeded()
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let pending = try XCTUnwrap(pager.pageViewController(pager, viewControllerBefore: current))
        pager.pageViewController(pager, willTransitionTo: [pending])
        XCTAssertFalse(pager.canRestartCollection)
        queueCommands()
        pager.pageViewController(
            pager, didFinishAnimating: true, previousViewControllers: [current], transitionCompleted: false
        )
        return try XCTUnwrap(pager.pendingReplay)
    }

    private func waitForSettlement(of pager: VisionPlayerPageController) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !pager.canRestartCollection && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pager.canRestartCollection)
        XCTAssertNil(pager.pendingReplay)
    }

    func testCompletedSwipeReplaysQueuedBackFromTheNewPage() async throws {
        let (model, store) = try await makePlayer()
        let pager = VisionPlayerPageController(playerModel: model)
        defer { pager.cleanup() }
        pager.loadViewIfNeeded()
        let current = try XCTUnwrap(pager.viewControllers?.first)
        let pending = try XCTUnwrap(pager.pageViewController(pager, viewControllerBefore: current))
        pager.pageViewController(pager, willTransitionTo: [pending])
        XCTAssertTrue(pager.goBack(animated: false))
        XCTAssertEqual(model.currentPagePosition, .initial)

        let finished = await withCheckedContinuation { continuation in
            pager.setViewControllers([pending], direction: .reverse, animated: false) {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertTrue(finished)
        pager.pageViewController(
            pager, didFinishAnimating: finished, previousViewControllers: [current], transitionCompleted: true
        )
        let replay = try XCTUnwrap(pager.pendingReplay)
        XCTAssertEqual(model.currentPagePosition, .initial.advanced(by: -1))
        XCTAssertEqual(model.currentToken.id, "3")

        await replay.value
        XCTAssertFalse(replay.isCancelled)
        try await waitForSettlement(of: pager)
        XCTAssertEqual(model.currentPagePosition, .initial.advanced(by: -2))
        XCTAssertEqual(model.currentToken.id, "2")
        await PlayerPersistenceUpdates.flush()
        let saved = await store.progress(collectionId: model.currentToken.fullCollectionId)
        XCTAssertEqual(saved?.tokenId, "2")
    }

    func testCancelledSwipeReplaysOnlyTheLatestCommandFromTheWidgetPage() async throws {
        let (model, _) = try await makePlayer()
        let pager = VisionPlayerPageController(playerModel: model)
        defer { pager.cleanup() }
        let replay = try cancelBackSwipe(on: pager) {
            XCTAssertTrue(pager.goBack(animated: true))
            XCTAssertTrue(pager.goForward(animated: false))
            XCTAssertEqual(model.currentPagePosition, .initial)
        }
        await replay.value
        XCTAssertFalse(replay.isCancelled)
        try await waitForSettlement(of: pager)
        XCTAssertEqual(model.currentPagePosition, .initial.advanced(by: 1))
        XCTAssertEqual(model.currentToken.id, "4")
        XCTAssertFalse(pager.goForward(animated: false))
    }

    func testNewNavigationSupersedesReplayAfterACancelledSwipe() async throws {
        let (model, _) = try await makePlayer()
        let pager = VisionPlayerPageController(playerModel: model)
        defer { pager.cleanup() }
        let replay = try cancelBackSwipe(on: pager) {
            XCTAssertTrue(pager.goForward(animated: false))
        }
        XCTAssertTrue(pager.goBack(animated: false))
        await replay.value
        XCTAssertTrue(replay.isCancelled)
        try await waitForSettlement(of: pager)
        XCTAssertEqual(model.currentPagePosition, .initial.advanced(by: -1))
        XCTAssertEqual(model.currentToken.id, "3")
    }

    func testViewAgainSupersedesQueuedBackAfterACancelledSwipe() async throws {
        let (model, store) = try await makePlayer()
        model.display(pagePosition: .initial.advanced(by: 1), direction: .forward)
        XCTAssertTrue(model.showsCompletionControls)
        let pager = VisionPlayerPageController(playerModel: model)
        defer { pager.cleanup() }
        let replay = try cancelBackSwipe(on: pager) {
            XCTAssertTrue(pager.goBack(animated: false))
            XCTAssertNil(pager.restartCollection())
        }
        let restart = try XCTUnwrap(pager.restartCollection())
        await replay.value
        await restart.value
        XCTAssertTrue(replay.isCancelled)
        XCTAssertNil(pager.pendingReplay)
        pager.update()
        XCTAssertTrue(pager.canRestartCollection)
        XCTAssertEqual(model.currentPagePosition, .initial)
        XCTAssertEqual(model.currentToken.id, "0")
        XCTAssertFalse(model.canGoBack)
        await PlayerPersistenceUpdates.flush()
        let saved = await store.progress(collectionId: model.currentToken.fullCollectionId)
        XCTAssertEqual(saved?.tokenId, "0")
    }

    func testWidgetDisplayPreservesSyncedProgressUntilARealPageIsViewed() async throws {
        let (model, store) = try await makePlayer(syncWhileOpening: true)
        let id = model.currentToken.fullCollectionId
        await PlayerPersistenceUpdates.flush()
        let afterLaunch = await store.progress(collectionId: id)
        XCTAssertEqual(afterLaunch?.tokenId, "2")
        model.display(pagePosition: .initial.advanced(by: -1), direction: .backward)
        await PlayerPersistenceUpdates.flush()
        let afterNavigation = await store.progress(collectionId: id)
        XCTAssertEqual(afterNavigation?.tokenId, "3")
        model.display(pagePosition: .initial, direction: .forward)
        await PlayerPersistenceUpdates.flush()
        let afterReturn = await store.progress(collectionId: id)
        XCTAssertEqual(afterReturn, afterNavigation)
    }

    func testCompletionControlsFollowDisplayedPageWhileWidgetPreservesSavedPosition() async throws {
        let (model, store) = try await makePlayer()
        XCTAssertFalse(model.showsCompletionControls)
        XCTAssertTrue(model.canGoForward)
        XCTAssertEqual(model.currentToken.id, "0")
        await PlayerPersistenceUpdates.flush()
        let persisted = await store.progress(collectionId: model.currentToken.fullCollectionId)
        let opening = try XCTUnwrap(persisted)
        XCTAssertEqual(opening.tokenId, "4")
        XCTAssertTrue(opening.hasViewedToEnd)
        XCTAssertGreaterThan(opening.updatedAt, .distantPast)

        model.display(pagePosition: .initial.advanced(by: 1), direction: .forward)
        XCTAssertTrue(model.showsCompletionControls)
        XCTAssertFalse(model.canGoForward)
        XCTAssertEqual(model.currentToken.id, "4")

        model.display(pagePosition: .initial, direction: .backward)
        XCTAssertFalse(model.showsCompletionControls)
        XCTAssertEqual(model.currentToken.id, "0")
        await PlayerPersistenceUpdates.flush()
        let returned = await store.progress(collectionId: model.currentToken.fullCollectionId)
        let latest = try XCTUnwrap(returned)
        XCTAssertEqual(latest.position, opening.position)
        XCTAssertGreaterThan(latest.updatedAt, opening.updatedAt)
    }

    func testRestartRemovesWidgetAndRecordsTheRealFirstPage() async throws {
        let (model, store) = try await makePlayer()
        let collectionId = model.currentToken.fullCollectionId
        model.display(pagePosition: .initial.advanced(by: 1), direction: .forward)
        XCTAssertTrue(model.showsCompletionControls)

        let restart = try XCTUnwrap(model.restartCollection())
        await restart.value
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(model.currentPagePosition, .initial)
        XCTAssertEqual(model.currentToken.id, "0")
        XCTAssertFalse(model.canGoBack)
        XCTAssertFalse(model.showsCompletionControls)
        let saved = await store.progress(collectionId: collectionId)
        XCTAssertEqual(saved?.tokenId, "0")
        XCTAssertEqual(saved?.hasViewedToEnd, true)
        let first = model.pageMedia(
            for: model.currentPagePosition, direction: model.preferredPrefetchDirection, ownsWindow: true
        )
        XCTAssertEqual(first.window?.adjacentDescriptor?.tokenId, "1")
        XCTAssertEqual(first.request?.adjacentImage?.tokenId, "1")

        for index in 1...4 {
            model.display(pagePosition: .initial.advanced(by: index), direction: .forward)
            XCTAssertEqual(model.currentToken.id, String(index))
        }
        XCTAssertTrue(model.showsCompletionControls)
        XCTAssertFalse(model.canGoForward)
    }

    func testCancellingRestartPreservesWidgetAnchorAndCompletion() async throws {
        let (model, store) = try await makePlayer()
        let anchor = PlayerPagePosition.initial.advanced(by: 1)
        model.display(pagePosition: anchor, direction: .forward)
        await PlayerPersistenceUpdates.flush()
        let collectionId = model.currentToken.fullCollectionId
        let before = await store.progress(collectionId: collectionId)
        XCTAssertEqual(before?.tokenId, "4")

        let restart = try XCTUnwrap(model.restartCollection())
        restart.cancel()
        await restart.value
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(model.currentPagePosition, anchor)
        XCTAssertTrue(model.showsCompletionControls)
        model.display(pagePosition: .initial, direction: .backward)
        XCTAssertEqual(model.currentToken.id, "0")
        XCTAssertTrue(model.canGoBack)
        await PlayerPersistenceUpdates.flush()
        let after = await store.progress(collectionId: collectionId)
        XCTAssertEqual(after, before)
    }

    func testTransitionStartingDuringRestartKeepsTheWidgetPageOrder() async throws {
        let (model, _) = try await makePlayer()
        let last = PlayerPagePosition.initial.advanced(by: 1)
        model.display(pagePosition: last, direction: .forward)
        var transitioning = true
        XCTAssertNil(model.restartCollection { !transitioning })
        transitioning = false
        let restart = try XCTUnwrap(model.restartCollection { !transitioning })
        transitioning = true
        await restart.value
        XCTAssertEqual(model.currentPagePosition, last)
        XCTAssertTrue(model.showsCompletionControls)
        XCTAssertEqual(model.pageMedia(for: .initial.advanced(by: -1), direction: .backward, ownsWindow: false).token.id, "3")
    }

    func testDismissingBeforeRestartCompletesPreservesSavedPosition() async throws {
        let (model, store) = try await makePlayer()
        let lastPage = PlayerPagePosition.initial.advanced(by: 1)
        model.display(pagePosition: lastPage, direction: .forward)
        XCTAssertTrue(model.showsCompletionControls)
        await PlayerPersistenceUpdates.flush()

        var dismissed = false
        let destination = VisionCollectionDestinationView(
            preparation: CollectionPreparationState(),
            playerModel: model,
            onDismiss: { dismissed = true }
        )
        let restart = try XCTUnwrap(model.restartCollection())
        destination.dismiss()
        XCTAssertTrue(dismissed)
        await restart.value
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(model.currentPagePosition, lastPage)
        let saved = await store.progress(collectionId: model.currentToken.fullCollectionId)
        XCTAssertEqual(saved?.tokenId, "4")
    }

    func testImageFallbackAndPrefetchUseWidgetPageOrderInBothDirections() async throws {
        let (model, _) = try await makePlayer()
        let widget = model.pageMedia(for: .initial, direction: .forward, ownsWindow: true)
        let saved = model.pageMedia(for: .initial.advanced(by: 1), direction: .backward, ownsWindow: true)
        let widgetURL = try XCTUnwrap(widget.descriptor?.url.absoluteString)
        let savedURL = try XCTUnwrap(saved.descriptor?.url.absoluteString)

        XCTAssertEqual(widget.window?.adjacentDescriptor?.tokenId, "4")
        XCTAssertEqual(widget.request?.fallbackHTML, DownloadableTokenHTML.createImageHTML(
            imageURL: widgetURL, nextImageURL: savedURL
        ))
        XCTAssertEqual(saved.window?.adjacentDescriptor?.tokenId, "0")
        XCTAssertEqual(saved.request?.fallbackHTML, DownloadableTokenHTML.createImageHTML(
            imageURL: savedURL, nextImageURL: widgetURL
        ))
    }

    func testFallbackOmitsIneligiblePreloadsAndPreservesNonImageHTML() async throws {
        let (model, _) = try await makePlayer()
        let end = model.pageMedia(for: .initial.advanced(by: 1), direction: .forward, ownsWindow: true)
        let inactive = model.pageMedia(for: .initial, direction: .forward, ownsWindow: false)
        let beforeHTML = model.pageMedia(for: .initial, direction: .backward, ownsWindow: true)
        let beforeVideo = model.pageMedia(for: .initial.advanced(by: -3), direction: .forward, ownsWindow: true)
        XCTAssertNil(inactive.window)
        for page in [end, inactive, beforeHTML, beforeVideo] {
            let url = try XCTUnwrap(page.descriptor?.url.absoluteString)
            XCTAssertEqual(page.request?.fallbackHTML, DownloadableTokenHTML.createImageHTML(imageURL: url))
        }
        for offset in [-1, -2] {
            let page = model.pageMedia(for: .initial.advanced(by: offset), direction: .forward, ownsWindow: true)
            let descriptor = try XCTUnwrap(page.descriptor)
            let expected = offset == -1
                ? DownloadableTokenHTML.createHTMLDocumentPlaceholder()
                : DownloadableTokenHTML.createVideoHTML(videoURL: descriptor.url.absoluteString)
            XCTAssertEqual(page.request?.fallbackHTML, expected)
        }
    }
}
