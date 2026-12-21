import XCTest
@testable import nft_player_vision

nonisolated final class VisionPlayerWidgetTests: XCTestCase {}

@MainActor
extension VisionPlayerWidgetTests {
    private func makePlayer() throws -> (VisionPlayerModel, PlayerViewingProgressStore) {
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
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: "0", progress: anchor
        ))
        let store = PlayerViewingProgressStore(userDefaults: defaults)
        let bookmarks = PlayerBookmarkController(
            dependencies: .init(
                storedState: { _ in .init(isBookmarked: false, isTogglePending: false, isReady: true) },
                isBookmarked: { _ in false },
                enqueueUpdate: { _, _, _ in false }
            ),
            notificationCenter: NotificationCenter()
        )
        let model = VisionPlayerModel(
            config: VisionPlayerConfig(initialItemId: item.id, widgetTokenInsertion: insertion),
            progressStore: store,
            bookmarkController: bookmarks
        )
        return (model, store)
    }

    func testCompletionControlsFollowDisplayedPageWhileWidgetPreservesSavedPosition() async throws {
        let (model, store) = try makePlayer()
        XCTAssertFalse(model.showsCompletionControls)
        XCTAssertTrue(model.canGoForward)
        XCTAssertEqual(model.currentToken.id, "0")
        await PlayerPersistenceUpdates.flush()
        let persisted = await store.progress(collectionId: model.currentToken.fullCollectionId)
        XCTAssertEqual(persisted?.tokenId, "4")

        model.display(pagePosition: .initial.advanced(by: 1), direction: .forward)
        XCTAssertTrue(model.showsCompletionControls)
        XCTAssertFalse(model.canGoForward)
        XCTAssertEqual(model.currentToken.id, "4")

        model.display(pagePosition: .initial, direction: .backward)
        XCTAssertFalse(model.showsCompletionControls)
        XCTAssertEqual(model.currentToken.id, "0")
    }

    func testDismissingBeforeRestartCompletesPreservesSavedPosition() async throws {
        let (model, store) = try makePlayer()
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

    func testImageFallbackAndPrefetchUseWidgetPageOrderInBothDirections() throws {
        let (model, _) = try makePlayer()
        let widget = model.pageMedia(for: .initial, direction: .forward, ownsWindow: true)
        let saved = model.pageMedia(for: .initial.advanced(by: 1), direction: .backward, ownsWindow: true)
        let widgetURL = try XCTUnwrap(widget.descriptor?.url.absoluteString)
        let savedURL = try XCTUnwrap(saved.descriptor?.url.absoluteString)

        XCTAssertEqual(widget.window?.adjacentDescriptor?.tokenId, "4")
        XCTAssertEqual(widget.fallbackHTML(for: try XCTUnwrap(widget.descriptor)), DownloadableTokenHTML.createImageHTML(
            imageURL: widgetURL, nextImageURL: savedURL
        ))
        XCTAssertEqual(saved.window?.adjacentDescriptor?.tokenId, "0")
        XCTAssertEqual(saved.fallbackHTML(for: try XCTUnwrap(saved.descriptor)), DownloadableTokenHTML.createImageHTML(
            imageURL: savedURL, nextImageURL: widgetURL
        ))
    }

    func testFallbackOmitsIneligiblePreloadsAndPreservesNonImageHTML() throws {
        let (model, _) = try makePlayer()
        let end = model.pageMedia(for: .initial.advanced(by: 1), direction: .forward, ownsWindow: true)
        let inactive = model.pageMedia(for: .initial, direction: .forward, ownsWindow: false)
        let beforeHTML = model.pageMedia(for: .initial, direction: .backward, ownsWindow: true)
        let beforeVideo = model.pageMedia(for: .initial.advanced(by: -3), direction: .forward, ownsWindow: true)
        XCTAssertNil(inactive.window)
        for page in [end, inactive, beforeHTML, beforeVideo] {
            let url = try XCTUnwrap(page.descriptor?.url.absoluteString)
            XCTAssertEqual(page.fallbackHTML(for: try XCTUnwrap(page.descriptor)), DownloadableTokenHTML.createImageHTML(imageURL: url))
        }
        for offset in [-1, -2] {
            let page = model.pageMedia(for: .initial.advanced(by: offset), direction: .forward, ownsWindow: true)
            let descriptor = try XCTUnwrap(page.descriptor)
            let expected = offset == -1
                ? DownloadableTokenHTML.createHTMLDocumentPlaceholder()
                : DownloadableTokenHTML.createVideoHTML(videoURL: descriptor.url.absoluteString)
            XCTAssertEqual(page.fallbackHTML(for: descriptor), expected)
        }
    }
}
