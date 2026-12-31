import PlayerCatalog
import PlayerPlayback
@_spi(Testing) import PlayerSync
import SwiftUI
import UIKit
import XCTest
@testable import nft_player_vision

extension VisionPlayerModel {
    static func fixture(_ playback: PlayerPlaybackSession) -> VisionPlayerModel {
        let bookmarks = PlayerBookmarkController(
            dependencies: .init(
                storedState: { _ in .init(isBookmarked: false, isTogglePending: false, isReady: true) },
                isBookmarked: { _ in false },
                enqueueUpdate: { _, _, _ in false }
            ),
            notificationCenter: NotificationCenter()
        )
        return VisionPlayerModel(playback: playback, bookmarkController: bookmarks)
    }
}

nonisolated final class CollectionOpeningTests: XCTestCase {
    @MainActor
    private func prepareSession(
        gate: PlayerPresentationRequestGate, intent: CollectionOpeningCoordinator.Intent,
        suffixes: [String?] = ["0.png", "1.png", "2.png"], savedIndex: Int? = nil
    ) async throws -> (PlayerPlaybackSession, PlayerViewingProgressStore) {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try CollectionTokens(data: JSONSerialization.data(withJSONObject: [
            "version": 2, "count": suffixes.count, "firstId": "0", "urlSuffix": suffixes
        ]))
        let collection = PreparedCollection(item: item, tokens: tokens)
        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        let store = PlayerViewingProgressStore(userDefaults: defaults)
        addTeardownBlock {
            await PlayerPersistenceUpdates.flush()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        if let savedIndex {
            await store.save(PlayerViewingProgress(
                collectionId: item.id, collectionName: item.name, tokenId: String(savedIndex),
                tokenIndex: savedIndex, tokenCount: suffixes.count, updatedAt: .distantPast
            ))
        }
        let opening = CollectionOpeningCoordinator(gate: gate, dependencies: .init(
            progressStore: store,
            flushPersistenceUpdates: CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates,
            prepareCollection: { _, _ in collection },
            makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
        ))
        var playback: PlayerPlaybackSession?
        await opening.open(
            collectionId: item.id, intent: intent, preparation: CollectionPreparationState(),
            present: { playback = $0 }
        )
        return (try XCTUnwrap(playback), store)
    }

    @MainActor
    func testRecreatingPlayerModelDoesNotRecordAnotherViewingEvent() async throws {
        let (playback, store) = try await prepareSession(gate: .init(), intent: .resume(), savedIndex: 1)
        let model = VisionPlayerModel.fixture(playback)
        model.didPresent()
        await PlayerPersistenceUpdates.flush()
        let saved = await store.progress(collectionId: playback.source.id)
        XCTAssertEqual(saved?.tokenIndex, 1)
        XCTAssertNotEqual(saved?.updatedAt, .distantPast)

        let replacement = VisionPlayerModel.fixture(playback)
        XCTAssertEqual(replacement.id, model.id)
        replacement.didPresent()
        await PlayerPersistenceUpdates.flush()
        let unchanged = await store.progress(collectionId: playback.source.id)
        XCTAssertEqual(unchanged, saved)
    }

    @MainActor
    func testProgressAndContinueViewingWaitForPlayerAppearance() async throws {
        let gate = PlayerPresentationRequestGate()
        let (playback, store) = try await prepareSession(gate: gate, intent: .resume())
        let model = VisionPlayerModel.fixture(playback)
        await PlayerPersistenceUpdates.flush()
        let before = await store.progressSnapshot()
        XCTAssertEqual(before, .empty)

        model.didPresent()
        await PlayerPersistenceUpdates.flush()
        let after = await store.progressSnapshot()
        let progress = try XCTUnwrap(after.progress(collectionId: model.currentPage.context.collectionId))
        XCTAssertEqual(progress.tokenId, "0")
        XCTAssertEqual(after.recentContinueViewingProgresses, [progress])

        model.display(try XCTUnwrap(model.page(at: .initial.advanced(by: 1))), direction: .forward)
        model.didPresent()
        await PlayerPersistenceUpdates.flush()
        let moved = await store.progressSnapshot()
        XCTAssertEqual(moved.recentContinueViewingProgresses.map(\.tokenId), ["1"])
    }

    @MainActor
    func testOnlyPlayableFallbackShowsCompletionWithoutOverwritingSavedPosition() async throws {
        let (playback, store) = try await prepareSession(
            gate: .init(), intent: .resume(), suffixes: ["0.png", nil], savedIndex: 1
        )
        let model = VisionPlayerModel.fixture(playback)
        model.didPresent()
        await PlayerPersistenceUpdates.flush()
        XCTAssertEqual(model.currentPage.token.tokenIndex, 0)
        XCTAssertFalse(model.currentPage.canGoBack)
        XCTAssertFalse(model.currentPage.canGoForward)
        XCTAssertTrue(model.currentPage.isCollectionComplete)
        let saved = await store.progress(collectionId: model.currentPage.context.collectionId)
        XCTAssertEqual(saved?.tokenIndex, 1)
        XCTAssertEqual(saved?.updatedAt, .distantPast)
    }

    @MainActor
    func testViewAgainRefreshesTheOnlyPlayableArtworkOnlyOnCommit() async throws {
        let (playback, _) = try await prepareSession(
            gate: .init(), intent: .resume(), suffixes: ["0.gif", nil]
        )
        let model = VisionPlayerModel.fixture(playback)
        model.didPresent()
        let pager = VisionPlayerPageController(playerModel: model)
        defer { pager.cleanup() }
        pager.loadViewIfNeeded()
        let page = try XCTUnwrap(pager.viewControllers?.first as? VisionPlayerPageHostController)
        page.view.frame = CGRect(x: 0, y: 0, width: 1200, height: 900)
        page.view.layoutIfNeeded()
        let scroll = try XCTUnwrap(page.view.subviews.compactMap { $0 as? UIScrollView }.first)
        scroll.setZoomScale(2, animated: false)
        let generation = page.renderGeneration
        XCTAssertTrue(model.currentPage.isCollectionComplete)

        let cancelled = try XCTUnwrap(pager.restartCollection())
        cancelled.cancel()
        await cancelled.value
        pager.update()
        XCTAssertEqual(scroll.zoomScale, 2)
        XCTAssertEqual(page.renderGeneration, generation)

        let restart = try XCTUnwrap(pager.restartCollection())
        await restart.value
        XCTAssertEqual(model.currentPage.position, .initial)
        XCTAssertEqual(scroll.zoomScale, scroll.minimumZoomScale)
        XCTAssertEqual(page.renderGeneration, generation + 1)
        scroll.setZoomScale(2, animated: false)
        pager.update()
        XCTAssertEqual(scroll.zoomScale, 2)
        XCTAssertEqual(page.renderGeneration, generation + 1)
    }

    @MainActor
    func testWidgetAppearanceSavesOnlyTheAnchor() async throws {
        let gate = PlayerPresentationRequestGate()
        let (playback, store) = try await prepareSession(gate: gate, intent: .widget(tokenId: "1"))
        let model = VisionPlayerModel.fixture(playback)
        XCTAssertEqual(model.currentPage.token.id, "1")
        await PlayerPersistenceUpdates.flush()
        let before = await store.progressSnapshot()
        XCTAssertEqual(before, .empty)

        model.didPresent()
        await PlayerPersistenceUpdates.flush()
        let after = await store.progressSnapshot()
        XCTAssertEqual(after.recentContinueViewingProgresses.map(\.tokenId), ["0"])
    }

    @MainActor
    func testLateAppearanceCannotSaveACancelledPlayerOrWidgetAnchor() async throws {
        for intent in [CollectionOpeningCoordinator.Intent.resume(), .widget(tokenId: "1")] {
            let gate = PlayerPresentationRequestGate()
            let (playback, store) = try await prepareSession(gate: gate, intent: intent)
            let model = VisionPlayerModel.fixture(playback)
            if case .widget = intent { XCTAssertEqual(model.currentPage.token.id, "1") }
            gate.cancel()
            model.didPresent()
            await PlayerPersistenceUpdates.flush()
            let snapshot = await store.progressSnapshot()
            XCTAssertEqual(snapshot, .empty)
        }
    }

    @MainActor
    func testPreparationAndRetryLeaveThePlayerSurfaceEmptyUntilFailure() async {
        let preparation = CollectionPreparationState()
        func contentSize() -> CGSize {
            let host = UIHostingController(rootView: CollectionOpeningErrorView(preparation: preparation))
            return host.sizeThatFits(in: CGSize(width: 720, height: 540))
        }

        var retried = false
        let prepared = await preparation.prepare(
            collectionId: "missing",
            operation: { _ in
                XCTAssertTrue(preparation.isLoading)
                XCTAssertEqual(contentSize(), .zero)
                throw URLError(.notConnectedToInternet)
            },
            isCurrent: { true },
            retry: { retried = true }
        )
        XCTAssertNil(prepared)
        XCTAssertGreaterThan(contentSize().height, 0)
        preparation.retry()
        XCTAssertTrue(retried)
        XCTAssertEqual(contentSize(), .zero)
    }
}
