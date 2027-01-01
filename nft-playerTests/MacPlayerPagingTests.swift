import AppKit
import PlayerCatalog
import PlayerMedia
import PlayerPlayback
@_spi(Testing) import PlayerMediaCache
import WebKit
import XCTest
import PlayerSync
@testable import NFT_Player

nonisolated final class MacPlayerPagingTests: XCTestCase {}

private actor PagingTracker: PlayerViewingSessionTracking {
    private(set) var restarts = 0
    private(set) var viewedIndices = [Int]()

    func prepareRestartUpdate(collectionId: String?) async -> PlayerContinueViewingUpdate? { nil }
    func beginRestart(update: PlayerContinueViewingUpdate?, firstTokenIndex: Int) async { restarts += 1 }
    func markViewed(_ progress: PlayerViewingProgress) async { viewedIndices.append(progress.tokenIndex) }
}

@MainActor
extension MacPlayerPagingTests {
#if DEBUG
    private func makePlayer(
        _ collection: PreparedCollection,
        start: PlayerPlaybackConfiguration.Start = .start,
        tracker: (any PlayerViewingSessionTracking)? = nil
    ) async throws -> PlayerModel {
        let source = CollectionCatalog.Source(id: collection.item.id, preparedCollection: collection)
        let config = try await PlayerPlaybackConfiguration(source: source, start: start)
        return PlayerModel(playback: PlayerPlaybackSession(config: config, tracker: tracker))
    }

    private func webCollection(hashes: [String?]) throws -> PreparedCollection {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let manifest = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": hashes.count, "firstId": "700", "hash": hashes
        ])
        return PreparedCollection(item: item, tokens: try CollectionTokens(data: manifest))
    }

    func testNavigationSkipsMissingHashesWithoutRenumberingArtwork() async throws {
        let collection = try webCollection(hashes: ["a", nil, " ", "b", "", "c", nil])
        let model = try await makePlayer(collection)
        XCTAssertFalse(model.navigate(.back))
        XCTAssertNil(model.playback.getToken(pagePosition: .initial.advanced(by: 1)))
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertEqual(model.currentToken.id, "703")
        XCTAssertEqual(model.currentProgress?.tokenIndex, 3)
        XCTAssertEqual(model.currentProgress?.tokenCount, 7)
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertEqual(model.currentProgress?.tokenIndex, 5)
        XCTAssertTrue(model.currentPage.isCollectionComplete)
        XCTAssertFalse(model.currentProgress?.hasBeenViewedToEnd == true)
        XCTAssertFalse(model.navigate(.forward))
        XCTAssertTrue(model.navigate(.back))
        XCTAssertEqual(model.currentProgress?.tokenIndex, 3)
        XCTAssertTrue(model.navigate(.back))
        XCTAssertEqual(model.currentToken.id, "700")
    }

    func testNavigationAcrossGapsPreservesTheInsertedWidgetPage() async throws {
        let collection = try webCollection(hashes: ["a", nil, "b", nil, "c"])
        let item = collection.item
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "702",
            tokenIndex: 2, tokenCount: 5, updatedAt: .distantPast
        )
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            source: .init(id: item.id, preparedCollection: collection), widgetTokenId: "704", progress: saved
        )
        let insertion = try XCTUnwrap(candidate)
        let model = try await makePlayer(collection, start: .widget(insertion))
        XCTAssertTrue(model.navigate(.back))
        XCTAssertEqual(model.currentProgress?.tokenIndex, 0)
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertTrue(model.currentPage.isInsertedWidgetToken)
        XCTAssertEqual(model.currentToken.id, "704")
        XCTAssertNil(model.currentProgress)
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertEqual(model.currentProgress?.tokenIndex, 2)
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertEqual(model.currentProgress?.tokenIndex, 4)
        XCTAssertTrue(model.currentPage.isCollectionComplete)
    }

    func testViewAgainStartsAtFirstPlayableRowAfterResumingAtEnd() async throws {
        let collection = try webCollection(hashes: [nil, "", "a", nil, "b"])
        let saved = PlayerViewingProgress(
            collectionId: collection.item.id, collectionName: collection.item.name, tokenId: "704",
            tokenIndex: 4, tokenCount: 5, updatedAt: .distantPast
        )
        let tracker = PagingTracker()
        let model = try await makePlayer(collection, start: .resume(saved), tracker: tracker)
        XCTAssertTrue(model.currentPage.isCollectionComplete)
        await model.restartCollection(ifCurrent: { true }, onCommit: {}).value
        await PlayerPersistenceUpdates.flush()
        let restarts = await tracker.restarts
        XCTAssertEqual(restarts, 1)
        XCTAssertEqual(model.currentToken.id, "702")
        XCTAssertEqual(model.currentProgress?.tokenIndex, 2)
        XCTAssertEqual(model.currentProgress?.tokenCount, 5)
        XCTAssertFalse(model.navigate(.back))
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertEqual(model.currentToken.id, "704")
    }

    func testViewAgainResetsZoomAndReloadsTheOnlyPlayableArtwork() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        let data = Data(#"{"version":2,"count":2,"firstId":"1","urlSuffix":["1.gif",null]}"#.utf8)
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let model = try await makePlayer(collection, tracker: PagingTracker())
        XCTAssertTrue(model.currentPage.isCollectionComplete)

        try await withPager(model: model, fileExtension: "gif") { pager, _ in
            try await waitForFreshArtwork(in: pager)
            let view = try XCTUnwrap(pager.selectedViewController?.view)
            let web = try XCTUnwrap(visibleWeb(in: view))
            _ = try await web.evaluateJavaScript("window.wasPlaying = true")
            let media = try XCTUnwrap(descendants(view, of: MacPlayerMediaContainerView.self).first)
            let zoom = try XCTUnwrap(media.subviews.compactMap { $0 as? NSScrollView }.first)
            zoom.magnification = 2
            pager.syncSelection()
            XCTAssertTrue(pager.isCurrentPageZoomed)
            let marker = try await web.evaluateJavaScript("window.wasPlaying")
            XCTAssertEqual(marker as? Bool, true)

            await model.restartCollection(ifCurrent: { true }, onCommit: { pager.syncSelectionAfterRestart() }).value
            await PlayerPersistenceUpdates.flush()
            try await waitForFreshArtwork(in: pager)
            XCTAssertFalse(pager.isCurrentPageZoomed)
            XCTAssertEqual(model.currentToken.id, "1")
        }
    }

    func testBrowserRecordsEachAcceptedSelectionOnce() async throws {
        let collection = try webCollection(hashes: ["a", nil, "c"])
        for index in [0, 2] {
            let tracker = PagingTracker()
            let player = try await makePlayer(collection, tracker: tracker)
            let model = MacNavigationModel()
            model.present(playerModel: player, transition: .none)
            let container = MacNavigationContainerViewController(model: model)
            let window = makeArtworkTestWindow(content: container.view)
            defer {
                model.handleMainWindowWillClose()
                window.close()
            }
            window.contentView?.layoutSubtreeIfNeeded()
            let browser = try XCTUnwrap(container.children.compactMap { $0 as? MacCollectionBrowserViewController }.first)
            await browser.waitForPendingSettlementForTesting()
            browser.select(tokenIndex: 1)
            XCTAssertEqual(model.route.displayMode, .collectionBrowser)
            browser.select(tokenIndex: index)
            try await waitUntil { model.route.displayMode == .onePerPage && !container.isNavigationTransitionInFlight }
            await PlayerPersistenceUpdates.viewing.flush()
            let viewed = await tracker.viewedIndices
            XCTAssertEqual(viewed, [0, index])
        }
    }

    func testBrowserMediaActionsNeverFallBackToThePagerForAnUnavailableRow() async throws {
        let collection = try webCollection(hashes: ["a", nil, "c"])
        let player = try await makePlayer(collection, tracker: PagingTracker())
        let model = MacNavigationModel()
        model.present(playerModel: player, transition: .none)
        let container = MacNavigationContainerViewController(model: model)
        let window = makeArtworkTestWindow(content: container.view)
        defer {
            model.handleMainWindowWillClose()
            window.close()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let browser = try XCTUnwrap(container.children.compactMap { $0 as? MacCollectionBrowserViewController }.first)
        try await waitUntil { model.canViewOnBlockExplorer }
        XCTAssertEqual(container.mediaTarget?.id, "700")

        model.updateBrowserFocus(tokenIndex: 1)
        let unavailableTitle = "\(collection.item.name) \(Strings.pagePosition(current: 2, total: 3))"
        try await waitUntil { model.title == unavailableTitle }
        XCTAssertFalse(model.canViewOnBlockExplorer)
        XCTAssertEqual(container.mediaTarget?.id, "700")
        model.updateBrowserFocus(tokenIndex: 0)
        try await waitUntil { model.canViewOnBlockExplorer }

        browser.select(tokenIndex: 1)
        XCTAssertNil(container.mediaTarget)
        try await waitUntil { !model.canViewOnBlockExplorer }
        XCTAssertFalse(model.canUseMediaFile)
        XCTAssertEqual(player.currentToken.id, "700")

        browser.scroll(toTokenIndex: 2, animated: false)
        try await waitUntil { model.canViewOnBlockExplorer }
        XCTAssertEqual(container.mediaTarget?.id, "702")
        XCTAssertEqual(container.mediaTarget?.url, player.playback.source.generateToken(at: 2)?.url)
    }

    func testRapidBrowserScrollReversalsKeepTheTitleAndMediaActionsOnTheFocusedRow() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        let last = 30
        let suffixes = (0...last).map { $0 == last ? nil : "\($0).png" }
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": suffixes.count, "firstId": "0", "urlSuffix": suffixes
        ])
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let player = try await makePlayer(collection, tracker: PagingTracker())
        let model = MacNavigationModel()
        model.present(playerModel: player, transition: .none)
        let container = MacNavigationContainerViewController(model: model)
        let window = makeArtworkTestWindow(content: container.view)
        defer {
            model.handleMainWindowWillClose()
            window.close()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let browser = try XCTUnwrap(container.children.compactMap { $0 as? MacCollectionBrowserViewController }.first)
        let scroll = try XCTUnwrap(descendants(browser.view, of: NSScrollView.self).first)
        let document = try XCTUnwrap(scroll.documentView)
        try await waitUntil {
            document.frame.height > scroll.contentView.bounds.height && container.mediaTarget?.tokenIndex == 0
                && model.canUseMediaFile && model.canViewOnBlockExplorer
        }
        let bottom = document.frame.height - scroll.contentView.bounds.height
        let firstTitle = player.playerWindowTitle
        let lastTitle = "\(item.name) \(Strings.pagePosition(current: last + 1, total: suffixes.count))"
        var publishedIndex: Int?
        let publish = try XCTUnwrap(browser.onFocusedTokenIndex)
        browser.onFocusedTokenIndex = { index in
            publishedIndex = index
            publish(index)
        }
        @MainActor func move(to y: CGFloat) {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        browser.scroll(toTokenIndex: 0, animated: false)
        XCTAssertEqual(publishedIndex, 0)
        move(to: bottom)
        XCTAssertNil(container.mediaTarget)
        move(to: 0)
        await browser.waitForPendingFocusPublicationForTesting()
        XCTAssertEqual(publishedIndex, 0)
        XCTAssertEqual(container.mediaTarget?.tokenIndex, 0)
        XCTAssertEqual(model.title, firstTitle)
        XCTAssertTrue(model.canUseMediaFile)
        XCTAssertTrue(model.canViewOnBlockExplorer)

        move(to: bottom)
        try await waitUntil { model.title == lastTitle && !model.canUseMediaFile && !model.canViewOnBlockExplorer }
        browser.scroll(toTokenIndex: last, animated: false)
        move(to: 0)
        XCTAssertEqual(container.mediaTarget?.tokenIndex, 0)
        move(to: bottom)
        await browser.waitForPendingFocusPublicationForTesting()
        XCTAssertEqual(publishedIndex, last)
        XCTAssertNil(container.mediaTarget)
        XCTAssertEqual(model.title, lastTitle)
        XCTAssertFalse(model.canUseMediaFile)
        XCTAssertFalse(model.canViewOnBlockExplorer)

        move(to: 0)
        try await waitUntil { model.title == firstTitle && model.canUseMediaFile && model.canViewOnBlockExplorer }
    }

    func testMediaExportKeepsTheSessionRowAfterManifestReplacement() async throws {
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer")).id
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id) }
        let original = Data("""
        {"version":2,"count":3,"firstId":"700","excludedMediaIndices":[0],
         "name":["Skipped","Current/Art","Focused:Art"],"urlTemplate":{"value":"id","suffix":".png"}}
        """.utf8)
        let collection = try CollectionCatalog.installPreparedTokens(original, collectionId: id)
        let model = try await makePlayer(collection)

        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        let actions = MacPlayerMediaActions { model.currentToken }
        XCTAssertTrue(actions.canUseMediaFile)
        let current = try XCTUnwrap(MacPlayerMediaActions.MediaFileRequest(token: model.currentToken))
        XCTAssertEqual(current.descriptor.tokenId, "701")
        XCTAssertEqual(current.descriptor.url.lastPathComponent, "701.png")
        XCTAssertEqual(current.defaultFileName, "Current-Art.png")

        let replacement = Data("""
        {"version":2,"count":2,"firstId":"900","urlTemplate":{"value":"id","suffix":".gif"}}
        """.utf8)
        try CollectionCatalog.installPreparedTokens(replacement, collectionId: id)
        XCTAssertEqual(CollectionCatalog.generateToken(specificCollectionId: id, tokenIndex: 1)?.id, "901")
        let focused = model.playback.source.generateToken(at: 1)
        let request = try XCTUnwrap(MacPlayerMediaActions.MediaFileRequest(token: focused))
        XCTAssertEqual(request.descriptor.tokenId, "702")
        XCTAssertEqual(request.descriptor.url.lastPathComponent, "702.png")
        XCTAssertEqual(request.defaultFileName, "Focused-Art.png")
        XCTAssertNil(MacPlayerMediaActions.MediaFileRequest(token: .empty))
        XCTAssertFalse(MacPlayerMediaActions { nil }.canUseMediaFile)
    }

    func testOnlyRealPagesCanPublishProgressAfterAWidgetOpening() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
        let manifest = #"{"version":2,"count":7,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        let collection = try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: item.id)
        let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 3))
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: token.id, progress: nil
        )
        let insertion = try XCTUnwrap(candidate)
        let model = try await makePlayer(collection, start: .widget(insertion))
        let widget = model.currentPage
        XCTAssertNil(model.currentProgress)
        let window = try XCTUnwrap(model.playback.downloadableMediaWindow(for: widget, direction: .forward))
        XCTAssertEqual(window.adjacentDescriptor?.tokenIndex, insertion.anchorTokenIndex)
        XCTAssertEqual(model.playback.previewNeighbor(for: widget, direction: .forward), window.adjacentDescriptor)
        let position = try XCTUnwrap(model.playback.pagePosition(forTokenIndex: 3))
        let ordinary = try XCTUnwrap(model.playback.page(at: position))
        XCTAssertEqual(widget.token, ordinary.token)
        XCTAssertEqual(widget.bookmarkTarget, ordinary.bookmarkTarget)
        XCTAssertNotEqual(widget, ordinary)
        XCTAssertEqual(model.playback.previewNeighbor(for: ordinary, direction: .forward)?.tokenIndex, 4)
        model.display(ordinary)
        XCTAssertEqual(model.currentProgress?.tokenIndex, 3)
        model.display(widget)
        XCTAssertNil(model.currentProgress)
        let preparation = try XCTUnwrap(model.playback.prepareCollectionBrowse(from: widget))
        XCTAssertTrue(model.commitWidgetExit(preparation))
        XCTAssertEqual(model.currentPage.position, widget.position)
        XCTAssertNil(model.playback.downloadableMediaWindow(for: widget, direction: .forward))
        XCTAssertNil(model.playback.previewNeighbor(for: widget, direction: .forward))
        model.display(widget)
        XCTAssertFalse(model.currentPage.isInsertedWidgetToken)
        XCTAssertEqual(model.currentProgress, insertion.anchorProgress)
    }

    func testWidgetRestartCommitsOnlyWhileThePagerIsCurrent() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
        let manifest = #"{"version":2,"count":5,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        let collection = try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: item.id)
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "4",
            tokenIndex: 4, tokenCount: 5, updatedAt: .distantPast
        )
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: "0", progress: saved
        )
        let insertion = try XCTUnwrap(candidate)
        let tracker = PagingTracker()
        let model = try await makePlayer(collection, start: .widget(insertion), tracker: tracker)
        try await withPager(model: model, fileExtension: "png") { pager, _ in
            XCTAssertTrue(model.currentPage.isInsertedWidgetToken)
            XCTAssertEqual(pager.arrangedObjects.count, 6)
            XCTAssertEqual(pager.selectedIndex, 4)
            XCTAssertTrue(pager.navigateForwardFromChrome(animation: .immediate))
            XCTAssertTrue(model.currentPage.isCollectionComplete)
            await model.restartCollection(ifCurrent: { false }, onCommit: { XCTFail("Stale restart") }).value
            XCTAssertEqual(model.widgetTokenInsertion, insertion)
            XCTAssertEqual(model.currentToken.id, "4")
            XCTAssertEqual(pager.selectedIndex, 5)
            XCTAssertEqual(pager.arrangedObjects.count, 6)

            await model.restartCollection(ifCurrent: { true }, onCommit: { pager.syncSelectionAfterRestart() }).value
            await PlayerPersistenceUpdates.flush()
            let restarts = await tracker.restarts
            XCTAssertEqual(restarts, 1)
            XCTAssertNil(model.widgetTokenInsertion)
            XCTAssertEqual(model.currentProgress?.tokenId, "0")
            XCTAssertEqual(model.playback.getToken(pagePosition: .initial.advanced(by: 4))?.id, "4")
            XCTAssertFalse(model.playback.canRender(pagePosition: .initial.advanced(by: 5)))
            XCTAssertNil(model.playback.getToken(pagePosition: .initial.advanced(by: 5)))
            XCTAssertEqual(pager.arrangedObjects.count, 5)
            XCTAssertEqual(pager.selectedIndex, 0)
            let first = try XCTUnwrap(pager.arrangedObjects.first as? NSObject)
            XCTAssertEqual(pager.selectedViewController?.representedObject as? NSObject, first)
            XCTAssertFalse(pager.navigateBackFromChrome(animation: .immediate))

            for index in 1...4 {
                XCTAssertTrue(pager.navigateForwardFromChrome(animation: .immediate))
                XCTAssertEqual(pager.selectedIndex, index)
                XCTAssertEqual(model.currentToken.id, String(index))
                XCTAssertFalse(model.currentPage.isInsertedWidgetToken)
            }
            XCTAssertFalse(pager.navigateForwardFromChrome(animation: .immediate))
            XCTAssertTrue(pager.navigateBackFromChrome(animation: .immediate))
            XCTAssertEqual(model.currentToken.id, "3")
        }
    }

    func testPagerAndBrowserProgressRequireAnIntentionalViewAfterFailedRestoration() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
        let manifest = #"{"version":2,"count":7,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        let collection = try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: item.id)
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "removed",
            tokenIndex: 7, tokenCount: 8, updatedAt: .distantPast
        )
        let model = try await makePlayer(collection, start: .resume(saved))
        XCTAssertNil(model.currentProgress)
        XCTAssertNil(model.browserPage(at: 1))
        XCTAssertTrue(model.suppressesUnresolvedInitialProgress)

        let position = try XCTUnwrap(model.playback.pagePosition(forTokenIndex: 1))
        model.display(try XCTUnwrap(model.playback.page(at: position)))
        let displayed = try XCTUnwrap(model.currentProgress)
        XCTAssertEqual(displayed, model.currentProgress)
        let browserPage = try XCTUnwrap(model.browserPage(at: 1))
        XCTAssertEqual(model.currentPage, browserPage)
        XCTAssertEqual(displayed, model.playback.progress(for: browserPage))
        let completed = try XCTUnwrap(model.playback.progress(for: browserPage, hasViewedToEnd: true))
        XCTAssertFalse(completed.isComplete)
        XCTAssertTrue(completed.hasBeenViewedToEnd)
        XCTAssertFalse(displayed.hasBeenViewedToEnd)
        XCTAssertEqual(model.currentProgress, displayed)
    }

    func testBrowserWaitsForAReplacementAfterCorruptThumbnailRemoval() async throws {
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer")).id
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id) }
        let manifest = #"{"version":2,"count":1,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        let collection = try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: id)
        let model = try await makePlayer(collection)
        let item = try XCTUnwrap(CollectionCatalog.collectionBrowseThumbnailDescriptor(specificCollectionId: id, tokenIndex: 0))
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let downloader = ArtworkFixtureDownloader(failures: [Data("undecodable".utf8)], artwork: gif)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = DownloadableMediaCache(
            layout: .init(cacheRoot: root.appendingPathComponent("cache"), stagingRoot: root.appendingPathComponent("staging")),
            downloader: downloader, notificationCenter: NotificationCenter()
        )
        let browser = MacCollectionBrowserViewController(
            session: MacPlayerSession(playerModel: model), model: .shared, mediaCache: cache
        )
        let window = makeArtworkTestWindow(content: browser.view)
        defer {
            browser.navigationScreenDidMoveOffstage()
            window.close()
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: root)
        }
        let removed = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: cache.notificationCenter
        )
        removed.handler = { $0.object as? DownloadableMediaCacheFileAvailabilityChange == .becameUnavailable }
        browser.view.layoutSubtreeIfNeeded()
        browser.prepareForIncomingTransition()
        await fulfillment(of: [removed], timeout: 5)
        let repeated = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: cache.notificationCenter
        )
        repeated.isInverted = true
        await fulfillment(of: [repeated], timeout: 0.25)
        let requests = await downloader.requests
        XCTAssertEqual(requests, 1)
        XCTAssertNil(browser.thumbnailImage(tokenIndex: 0))

        let replacement = await cache.file(for: item)
        XCTAssertNotNil(replacement)
        try await waitUntil { browser.thumbnailImage(tokenIndex: 0) != nil }
        let total = await downloader.requests
        XCTAssertEqual(total, 2)
    }

    private func withPager(
        fileExtension: String,
        run: @MainActor (MacPlayerPageController, PlayerModel, DownloadableMediaCache) async throws -> Void
    ) async throws {
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer")).id
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id) }
        let manifest = #"{"version":2,"count":7,"firstId":"0","urlTemplate":{"value":"id","suffix":".\#(fileExtension)"}}"#
        let collection = try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: id)
        let model = try await makePlayer(collection)
        let position = try XCTUnwrap(model.playback.pagePosition(forTokenIndex: 2))
        model.display(try XCTUnwrap(model.playback.page(at: position)))
        try await withPager(model: model, fileExtension: fileExtension) { pager, cache in
            try await run(pager, model, cache)
        }
    }

    private func withPager(
        model: PlayerModel,
        fileExtension: String,
        run: @MainActor (MacPlayerPageController, DownloadableMediaCache) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let artwork: Data
        if fileExtension == "mp4" {
            artwork = try await PlayerVideoFixture.make()
        } else {
            let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
            artwork = fileExtension == "gif"
                ? gif
                : try XCTUnwrap(NSBitmapImageRep(data: gif)?.representation(using: .png, properties: [:]))
        }
        let cache = DownloadableMediaCache(
            layout: .init(
                cacheRoot: root.appendingPathComponent("cache"),
                stagingRoot: root.appendingPathComponent("staging")
            ),
            downloader: ArtworkFixtureDownloader(failures: [], artwork: artwork),
            notificationCenter: NotificationCenter()
        )
        let pager = MacPlayerPageController(playerModel: model, playerMenuDelegate: nil, mediaCache: cache)
        let window = makeArtworkTestWindow(content: pager.view)
        defer {
            pager.cleanup()
            window.close()
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: root)
        }
        pager.view.layoutSubtreeIfNeeded()
        pager.activateContent()
        try await run(pager, cache)
    }

    func testAnimatedPagingKeepsThePrefetchedNeighborDecoded() async throws {
        try await withPager(fileExtension: "png") { pager, model, cache in
            let neighbor = try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(
                specificCollectionId: model.currentToken.fullCollectionId, tokenIndex: 4
            ))
            try await waitUntil { cache.sharpestCachedDecodedImageEntry(for: neighbor) != nil }
            let preview = try XCTUnwrap(cache.sharpestCachedDecodedImageEntry(for: neighbor)?.image)
            XCTAssertTrue(pager.navigateForwardFromChrome(animation: .animated))
            try await waitUntil { !pager.isTransitionInFlight }
            XCTAssertEqual(model.currentToken.tokenIndex, 3)
            XCTAssertTrue(cache.sharpestCachedDecodedImageEntry(for: neighbor)?.image === preview)
        }
    }

    func testAnimatedPagingRestoresCachedVideoGeometryOnRevisit() async throws {
        try await withPager(fileExtension: "mp4") { pager, model, cache in
            let bounds = pager.view.bounds
            let side = min(bounds.width, bounds.height)
            XCTAssertNotEqual(bounds.width, bounds.height)
            let square = pager.view.convert(CGRect(
                x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side
            ), to: nil)
            for index in [2, 3, 2, 3] {
                if index != pager.selectedIndex {
                    let started = index > pager.selectedIndex
                        ? pager.navigateForwardFromChrome(animation: .animated)
                        : pager.navigateBackFromChrome(animation: .animated)
                    XCTAssertTrue(started)
                    try await waitUntil { !pager.isTransitionInFlight }
                }
                XCTAssertEqual(model.currentToken.tokenIndex, index)
                let selected = try XCTUnwrap(pager.selectedViewController)
                let descriptor = try XCTUnwrap(model.currentToken.downloadableMediaDescriptor)
                try await waitUntil {
                    guard let web = visibleWeb(in: selected.view), !web.isLoading,
                          let url = cache.knownLocalFileURL(for: descriptor),
                          descendants(selected.view, of: MacPlayerCardTransitionCanvas.self).isEmpty else { return false }
                    let src = try? await web.evaluateJavaScript(
                        "tokenVideo.readyState >= 2 && tokenVideo.getAttribute('src')"
                    )
                    return src as? String == url.absoluteString
                }
                try await waitUntil { pager.currentMediaFrameInWindow() == square }
                XCTAssertEqual(pager.currentMediaFrameInWindow(), square, "Video at index \(index)")
            }
            pager.deactivateContent()
            pager.activateContent()
            try await waitUntil { pager.currentMediaFrameInWindow() == square }
        }
    }

    func testGIFPreviewAndSwipeRespectThePlaybackPreloadBudgetAcrossGaps() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        for nextIndex in [3, 12] {
            var suffixes = [String?](repeating: nil, count: nextIndex + 1)
            for index in [0, 1, nextIndex] { suffixes[index] = "\(index).gif" }
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": suffixes.count, "firstId": "0", "urlSuffix": suffixes
            ])
            let model = try await makePlayer(PreparedCollection(item: item, tokens: try CollectionTokens(data: data)))
            let window = try XCTUnwrap(model.playback.downloadableMediaWindow(
                pagePosition: .initial.advanced(by: 1), direction: .forward
            ))
            let next = try XCTUnwrap(model.playback.source.mediaDescriptor(at: nextIndex))
            XCTAssertEqual(window.adjacentDescriptor, nextIndex == 3 ? next : nil)

            try await withPager(model: model, fileExtension: "gif") { pager, cache in
                let file = await cache.file(for: window.currentDescriptor)
                XCTAssertNotNil(file)
                let nextFile = await cache.file(for: next)
                let url = try XCTUnwrap(nextFile)
                let page = try XCTUnwrap(pager.arrangedObjects.dropFirst().first)
                let identifier = pager.pageController(pager, identifierFor: page)
                let staged = pager.pageController(pager, viewControllerForIdentifier: identifier)
                let host = makeArtworkTestWindow(content: staged.view)
                defer { host.close() }
                pager.pageController(pager, prepare: staged, with: page)
                let media = try XCTUnwrap(descendants(staged.view, of: MacPlayerMediaContainerView.self).first)
                XCTAssertEqual(media.imagePreloadForTesting, window.adjacentDescriptor)

                pager.pageControllerWillStartLiveTransition(pager)
                pager.pageController(pager, prepare: staged, with: page)
                staged.view.layoutSubtreeIfNeeded()
                XCTAssertEqual(media.imagePreloadForTesting, window.adjacentDescriptor)
                try await waitUntil {
                    guard let web = visibleWeb(in: media), web.presentedMediaSize != nil else { return false }
                    guard window.adjacentDescriptor != nil else { return true }
                    let key = try? await web.evaluateJavaScript(
                        "window.__downloadableTokenImagePreloads?.find(entry => entry.didLoad)?.key"
                    )
                    return key as? String == url.absoluteString
                }
            }
        }
    }

    func testAnimatedPagingKeepsTheIncomingGIFViewAfterTheSlide() async throws {
        try await withPager(fileExtension: "gif") { pager, model, cache in
            for index in [3, 4, 5, 6, 5, 4, 3, 2] {
                let source = try XCTUnwrap(pager.selectedViewController)
                try await waitUntil { visibleWeb(in: source.view) != nil }
                let outgoing = try XCTUnwrap(visibleWeb(in: source.view))
                let started = index > pager.selectedIndex
                    ? pager.navigateForwardFromChrome(animation: .animated)
                    : pager.navigateBackFromChrome(animation: .animated)
                XCTAssertTrue(started)
                var staged: MacPlayerMediaContainerView?
                var stagedWeb: PlayerWebView?
                try await waitUntil {
                    guard pager.isTransitionInFlight else { return true }
                    staged = staged ?? descendants(pager.view, of: MacPlayerMediaContainerView.self)
                        .first { !$0.isDescendant(of: source.view) }
                    if let staged, stagedWeb == nil { stagedWeb = visibleWeb(in: staged) }
                    return false
                }
                let selected = try XCTUnwrap(pager.selectedViewController)
                XCTAssertEqual(model.currentToken.tokenIndex, index)
                let destination = try XCTUnwrap(staged)
                XCTAssertTrue(destination.isDescendant(of: selected.view))
                XCTAssertTrue(outgoing.isHidden)
                let descriptor = try XCTUnwrap(model.currentToken.downloadableMediaDescriptor)
                var state = "no visible web view"
                try await waitUntil(message: "GIF at index \(index) timed out: \(state)") {
                    guard let web = visibleWeb(in: destination) else { return false }
                    guard let url = cache.knownLocalFileURL(for: descriptor) else {
                        state = "missing local file"
                        return false
                    }
                    let covered = !descendants(destination, of: MacPlayerCardTransitionCanvas.self).isEmpty
                    let image = try? await web.evaluateJavaScript("""
                        [tokenImage.complete, tokenImage.naturalWidth, tokenImage.getAttribute('src')]
                        """) as? [Any]
                    let version = await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
                        .withGeneration(cache.fileGeneration(for: url))
                    state = "loading \(web.isLoading), covered \(covered), image \(String(describing: image)), expected \(version.imageURL)"
                    return !web.isLoading && !covered && image?[0] as? Bool == true
                        && image?[1] as? Int == 1 && image?[2] as? String == version.imageURL.absoluteString
                }
                if let stagedWeb { XCTAssertTrue(stagedWeb === visibleWeb(in: destination)) }
            }
        }
    }

    private func waitForFreshArtwork(in pager: MacPlayerPageController) async throws {
        try await waitUntil {
            guard let view = pager.selectedViewController?.view,
                  let web = visibleWeb(in: view), !web.isLoading else { return false }
            let ready = try? await web.evaluateJavaScript(
                "!window.wasPlaying && tokenImage.complete && tokenImage.naturalWidth === 1"
            )
            return ready as? Bool == true
        }
    }

    private func visibleWeb(in view: NSView) -> PlayerWebView? {
        descendants(view, of: PlayerWebView.self).first { !$0.isHidden }
    }
#endif

    func testReusedWebPageStaysCoveredUntilTheNextArtworkDraws() async throws {
        let media = MacPlayerMediaContainerView(playerMenuDelegate: nil)
        let window = makeArtworkTestWindow(content: media)
        defer {
            media.cleanup()
            window.close()
        }
        for id in ["first", "second"] {
            let html = "<title>\(id)</title><canvas></canvas>"
            let token = GeneratedToken(
                fullCollectionId: "", collectionName: "", address: "", id: id,
                content: .web(.html(html)), displayName: id, displayTokenId: id, url: nil
            )
            media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
            media.layoutSubtreeIfNeeded()
            let web = try XCTUnwrap(descendants(media, of: PlayerWebView.self).first)
            let cover = try XCTUnwrap(descendants(media, of: MacPlayerCardTransitionCanvas.self).first)
            XCTAssertFalse(cover.isHidden)
            media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
            try await waitUntil { web.title == id && !web.isLoading }
            XCTAssertNotNil(cover.superview)
            XCTAssertFalse(cover.isHidden)
            _ = try await web.evaluateJavaScript("document.querySelector('canvas').getContext('2d').fillRect(0,0,50,50); true")
            try await waitUntil { cover.superview == nil }
            media.suspendContent()
        }
    }

    private func waitUntil(
        message: @autoclosure () -> String = "Timed out waiting for the page",
        file: StaticString = #filePath, line: UInt = #line, _ ready: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message(), file: file, line: line)
    }

    private func descendants<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
        view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants($0, of: type) }
    }
}
