import AppKit
@_spi(Testing) import PlayerMediaCache
import WebKit
import XCTest
import PlayerSync
@testable import NFT_Player

nonisolated final class MacPlayerPagingTests: XCTestCase {}

private actor PagingTracker: PlayerViewingSessionTracking {
    private(set) var restarts = 0

    func prepareRestartUpdate(collectionId: String?) async -> PlayerContinueViewingUpdate? { nil }
    func beginRestart(update: PlayerContinueViewingUpdate?) async { restarts += 1 }
    func markViewed(_ progress: PlayerViewingProgress) async {}
}

@MainActor
extension MacPlayerPagingTests {
#if DEBUG
    func testMediaExportKeepsTheSessionRowAfterManifestReplacement() throws {
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer")).id
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id) }
        let original = Data("""
        {"version":2,"count":3,"firstId":"700","excludedMediaIndices":[0],
         "name":["Skipped","Current/Art","Focused:Art"],"urlTemplate":{"value":"id","suffix":".png"}}
        """.utf8)
        try CollectionCatalog.installPreparedTokens(original, collectionId: id)
        let model = PlayerModel(collectionId: id, initialProgress: nil)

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
        let focused = model.playback.source?.generateToken(at: 1)
        let request = try XCTUnwrap(MacPlayerMediaActions.MediaFileRequest(token: focused))
        XCTAssertEqual(request.descriptor.tokenId, "702")
        XCTAssertEqual(request.descriptor.url.lastPathComponent, "702.png")
        XCTAssertEqual(request.defaultFileName, "Focused-Art.png")
        XCTAssertNil(MacPlayerMediaActions.MediaFileRequest(token: .empty))
        XCTAssertFalse(MacPlayerMediaActions { nil }.canUseMediaFile)
    }

    func testOnlyRealPagesCanPublishProgressAfterAWidgetOpening() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
        let manifest = #"{"version":2,"count":7,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: item.id)
        let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 3))
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: token.id, progress: nil
        ))
        let model = PlayerModel(widgetTokenInsertion: insertion)
        XCTAssertNil(model.currentProgress)
        model.showPagedToken(token)
        XCTAssertEqual(model.currentProgress?.tokenIndex, 3)
        model.showPagedToken(token, isInsertedWidgetToken: true)
        XCTAssertNil(model.currentProgress)
        XCTAssertTrue(model.exitWidgetTokenInsertion(selectingTokenAt: 0))
        XCTAssertEqual(model.currentProgress, insertion.anchorProgress)
    }

    func testWidgetRestartCommitsOnlyWhileThePagerIsCurrent() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
        let manifest = #"{"version":2,"count":5,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: item.id)
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "4",
            tokenIndex: 4, tokenCount: 5, updatedAt: .distantPast
        )
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: "0", progress: saved
        ))
        let tracker = PagingTracker()
        let model = PlayerModel(playback: PlayerPlaybackSession(
            config: .init(initialItemId: item.id, widgetTokenInsertion: insertion), tracker: tracker
        ))
        try await withPager(model: model, fileExtension: "png") { pager, _ in
            XCTAssertTrue(model.isCurrentTokenInsertedWidgetToken)
            XCTAssertEqual(pager.arrangedObjects.count, 6)
            XCTAssertEqual(pager.selectedIndex, 4)
            XCTAssertTrue(pager.navigateForwardFromChrome(animation: .immediate))
            XCTAssertTrue(model.isCurrentCollectionComplete)
            await model.restartCollection(ifCurrent: { false }, onCommit: { XCTFail("Stale restart") }).value
            XCTAssertEqual(model.widgetTokenInsertion, insertion)
            XCTAssertEqual(model.currentToken.id, "4")
            XCTAssertEqual(pager.selectedIndex, 5)
            XCTAssertEqual(pager.arrangedObjects.count, 6)

            await model.restartCollection(ifCurrent: { true }, onCommit: { pager.syncSelection() }).value
            await PlayerPersistenceUpdates.flush()
            let restarts = await tracker.restarts
            XCTAssertEqual(restarts, 1)
            XCTAssertNil(model.widgetTokenInsertion)
            XCTAssertEqual(model.currentProgress?.tokenId, "0")
            XCTAssertEqual(model.playback.getToken(pagePosition: .initial.advanced(by: 4)).id, "4")
            XCTAssertFalse(model.playback.canRender(pagePosition: .initial.advanced(by: 5)))
            XCTAssertEqual(pager.arrangedObjects.count, 5)
            XCTAssertEqual(pager.selectedIndex, 0)
            let first = try XCTUnwrap(pager.arrangedObjects.first as? NSObject)
            XCTAssertEqual(pager.selectedViewController?.representedObject as? NSObject, first)
            XCTAssertFalse(pager.navigateBackFromChrome(animation: .immediate))

            for index in 1...4 {
                XCTAssertTrue(pager.navigateForwardFromChrome(animation: .immediate))
                XCTAssertEqual(pager.selectedIndex, index)
                XCTAssertEqual(model.currentToken.id, String(index))
                XCTAssertFalse(model.isCurrentTokenInsertedWidgetToken)
            }
            XCTAssertFalse(pager.navigateForwardFromChrome(animation: .immediate))
            XCTAssertTrue(pager.navigateBackFromChrome(animation: .immediate))
            XCTAssertEqual(model.currentToken.id, "3")
        }
    }

    func testPagerAndBrowserProgressRequireAnIntentionalViewAfterFailedRestoration() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
        let manifest = #"{"version":2,"count":7,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: item.id)
        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "removed",
            tokenIndex: 7, tokenCount: 8, updatedAt: .distantPast
        )
        let model = PlayerModel(collectionId: item.id, initialProgress: saved)
        XCTAssertNil(model.currentProgress)
        XCTAssertNil(model.viewingProgress(collectionId: item.id, tokenIndex: 1, hasViewedToEnd: true))
        XCTAssertTrue(model.suppressesUnresolvedInitialProgress)

        model.showPagedToken(try XCTUnwrap(CollectionCatalog.generateToken(
            specificCollectionId: item.id, tokenIndex: 1
        )))
        let displayed = try XCTUnwrap(model.currentProgress)
        XCTAssertEqual(displayed, model.currentProgress)
        XCTAssertEqual(displayed, model.viewingProgress(collectionId: item.id, tokenIndex: 1, hasViewedToEnd: false))
        let completed = try XCTUnwrap(model.viewingProgress(
            collectionId: item.id, tokenIndex: 1, hasViewedToEnd: true
        ))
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
        try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: id)
        let model = PlayerModel(collectionId: id, initialProgress: nil)
        model.showPagedToken(try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: id, tokenIndex: 0)))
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
        try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: id)
        let model = PlayerModel(collectionId: id, initialProgress: nil)
        model.showPagedToken(try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: id, tokenIndex: 2)))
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
                    let version = await PlayerMediaMetadata.FileVersion.load(fileURL: url, descriptor: descriptor)
                        .withGeneration(cache.fileGeneration(for: url))
                    state = "loading \(web.isLoading), covered \(covered), image \(String(describing: image)), expected \(version.imageURL)"
                    return !web.isLoading && !covered && image?[0] as? Bool == true
                        && image?[1] as? Int == 1 && image?[2] as? String == version.imageURL.absoluteString
                }
                if let stagedWeb { XCTAssertTrue(stagedWeb === visibleWeb(in: destination)) }
            }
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
