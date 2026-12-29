import PlayerCatalog
import PlayerPlayback
@_spi(Testing) import PlayerSync
import SwiftUI
import XCTest
@testable import nft_player_vision

nonisolated final class CollectionOpeningTests: XCTestCase {
    @MainActor
    private func preparePlayer(
        gate: PlayerPresentationRequestGate, intent: CollectionOpeningCoordinator.Intent
    ) async throws -> (VisionPlayerModel, PlayerViewingProgressStore) {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":3,"firstId":"0","urlSuffix":["0.png","1.png","2.png"]}
        """.utf8))
        let collection = PreparedCollection(item: item, tokens: tokens)
        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        let store = PlayerViewingProgressStore(userDefaults: defaults)
        addTeardownBlock {
            await PlayerPersistenceUpdates.flush()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let opening = CollectionOpeningCoordinator(gate: gate, dependencies: .init(
            progressStore: store,
            flushPersistenceUpdates: { await PlayerPersistenceUpdates.flush() },
            prepareCollection: { _ in collection },
            makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
        ))
        var config: VisionPlayerConfig?
        await opening.open(
            collectionId: item.id, intent: intent, preparation: CollectionPreparationState(),
            present: { config = $0.preparedConfig() }
        )
        let bookmarks = PlayerBookmarkController(
            dependencies: .init(
                storedState: { _ in .init(isBookmarked: false, isTogglePending: false, isReady: true) },
                isBookmarked: { _ in false },
                enqueueUpdate: { _, _, _ in false }
            ),
            notificationCenter: NotificationCenter()
        )
        let model = VisionPlayerModel(
            config: try XCTUnwrap(config), progressStore: store, bookmarkController: bookmarks
        )
        return (model, store)
    }

    @MainActor
    func testProgressAndContinueViewingWaitForPlayerAppearance() async throws {
        let gate = PlayerPresentationRequestGate()
        let (model, store) = try await preparePlayer(gate: gate, intent: .resume())
        await PlayerPersistenceUpdates.flush()
        let before = await store.progressSnapshot()
        XCTAssertEqual(before, .empty)

        model.didPresent()
        await PlayerPersistenceUpdates.flush()
        let after = await store.progressSnapshot()
        let progress = try XCTUnwrap(after.progress(collectionId: model.currentToken.fullCollectionId))
        XCTAssertEqual(progress.tokenId, "0")
        XCTAssertEqual(after.recentContinueViewingProgresses, [progress])

        model.display(pagePosition: .initial.advanced(by: 1), direction: .forward)
        model.didPresent()
        await PlayerPersistenceUpdates.flush()
        let moved = await store.progressSnapshot()
        XCTAssertEqual(moved.recentContinueViewingProgresses.map(\.tokenId), ["1"])
    }

    @MainActor
    func testWidgetAppearanceSavesOnlyTheAnchor() async throws {
        let gate = PlayerPresentationRequestGate()
        let (model, store) = try await preparePlayer(gate: gate, intent: .widget(tokenId: "1"))
        XCTAssertEqual(model.currentToken.id, "1")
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
            let (model, store) = try await preparePlayer(gate: gate, intent: intent)
            if case .widget = intent { XCTAssertEqual(model.currentToken.id, "1") }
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
