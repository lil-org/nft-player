import Foundation
import XCTest
@_spi(Testing) import PlayerSync
@testable import NFT_Player

#if DEBUG
nonisolated final class PlayerSessionPersistenceTests: XCTestCase {}

@MainActor
extension PlayerSessionPersistenceTests {
    private func open(
        _ intent: CollectionOpeningCoordinator.Intent,
        savedIndex: Int,
        withUnreadableHistory: Bool = false,
        evictWhileOpening: Bool = false
    ) async throws -> (PlayerModel, PlayerViewingProgressStore) {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let store = PlayerViewingProgressStore(userDefaults: defaults)
        addTeardownBlock {
            await PlayerPersistenceUpdates.flush()
            UserDefaults.standard.removePersistentDomain(forName: suite)
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        }
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        let manifest = #"{"version":2,"count":5,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        try CollectionCatalog.installPreparedTokens(Data(manifest.utf8), collectionId: item.id)
        await store.save(PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: String(savedIndex),
            tokenIndex: savedIndex, tokenCount: 5, updatedAt: .distantPast
        ))
        let key = "playerViewingActivity.v1"
        let broken = Data("truncated".utf8)
        if withUnreadableHistory {
            UserDefaults(suiteName: suite)?.set(broken, forKey: key)
        }
        let opening = CollectionOpeningCoordinator(
            gate: PlayerPresentationRequestGate(),
            dependencies: .init(
                progressStore: store,
                flushPersistenceUpdates: {
                    if evictWhileOpening {
                        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
                    }
                    await PlayerPersistenceUpdates.flush()
                },
                prepareCollection: { try await CollectionCatalog.prepareCollection(collectionId: $0, allowsDownloads: false) },
                makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
            )
        )
        var model: PlayerModel?
        let accepted = await opening.open(
            collectionId: item.id, intent: intent, preparation: CollectionPreparationState(),
            present: { model = $0 }
        )
        XCTAssertTrue(accepted)
        await PlayerPersistenceUpdates.flush()
        if withUnreadableHistory {
            XCTAssertEqual(UserDefaults(suiteName: suite)?.data(forKey: key), broken)
        }
        return (try XCTUnwrap(model), store)
    }

    func testWidgetSelectionOpensWithoutOverwritingUnreadableHistory() async throws {
        let (model, _) = try await open(.widget(tokenId: "3"), savedIndex: 2, withUnreadableHistory: true)
        XCTAssertTrue(model.isCurrentTokenInsertedWidgetToken)
        XCTAssertEqual(model.currentToken.tokenIndex, 3)
        XCTAssertNil(model.currentProgress)
    }

    func testWidgetOpeningRetainsManifestWhenEvictedBeforeProgressLookup() async throws {
        for unreadable in [false, true] {
            let (model, _) = try await open(
                .widget(tokenId: "3"), savedIndex: 2,
                withUnreadableHistory: unreadable, evictWhileOpening: true
            )
            let expectedAnchor = unreadable ? 0 : 2
            XCTAssertNotNil(model.playback.preparedCollection)
            XCTAssertTrue(model.isCurrentTokenInsertedWidgetToken)
            XCTAssertEqual(model.currentToken.tokenIndex, 3)
            XCTAssertEqual(model.widgetTokenInsertion?.anchorTokenIndex, expectedAnchor)
            XCTAssertTrue(model.navigate(.forward))
            XCTAssertEqual(model.currentToken.tokenIndex, expectedAnchor)
        }
    }

    func testOpeningAndRestartUseTheInjectedStore() async throws {
        for intent in [CollectionOpeningCoordinator.Intent.resume(), .shuffle, .widget(tokenId: "missing")] {
            let (model, store) = try await open(intent, savedIndex: 2)
            let id = model.currentToken.fullCollectionId
            XCTAssertEqual(model.currentToken.tokenIndex, 2)
            let opened = await store.progressSnapshot()
            XCTAssertEqual(opened.recentContinueViewingProgresses.map(\.tokenIndex), [2])
            XCTAssertGreaterThan(try XCTUnwrap(opened.progress(collectionId: id)).updatedAt, .distantPast)

            await model.restartCollection(ifCurrent: { true }, onCommit: {}).value
            await PlayerPersistenceUpdates.flush()
            let restarted = await store.progressSnapshot()
            XCTAssertTrue(restarted.recentContinueViewingProgresses.isEmpty)
            model.markViewed(model.currentProgress)
            await PlayerPersistenceUpdates.flush()
            let first = await store.progress(collectionId: id)
            XCTAssertEqual(first?.tokenIndex, 0)
        }
    }

    func testWidgetNavigationKeepsWritingToTheOpeningStore() async throws {
        let (model, store) = try await open(.widget(tokenId: "0"), savedIndex: 2)
        let id = model.currentToken.fullCollectionId
        XCTAssertNil(model.currentProgress)
        let anchor = await store.progress(collectionId: id)
        XCTAssertEqual(anchor?.tokenIndex, 2)
        XCTAssertTrue(model.navigate(.back))
        model.markViewed(model.currentProgress)
        await PlayerPersistenceUpdates.flush()
        let saved = await store.progress(collectionId: id)
        XCTAssertEqual(saved?.tokenIndex, 1)
    }

    func testNavigationCannotCompleteACollectionBeforeThePageIsDisplayed() async throws {
        let (model, store) = try await open(.resume(), savedIndex: 3)
        let id = model.currentToken.fullCollectionId
        let before = await store.progress(collectionId: id)
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertTrue(model.isCurrentCollectionComplete)
        XCTAssertFalse(model.navigate(.forward))
        XCTAssertTrue(model.navigate(.back))
        await PlayerPersistenceUpdates.flush()
        let unchanged = await store.progressSnapshot()
        XCTAssertEqual(unchanged.progress(collectionId: id), before)
        XCTAssertFalse(unchanged.viewedToEndCollectionIds.contains(id))
        XCTAssertEqual(unchanged.recentContinueViewingProgresses.map(\.tokenIndex), [3])

        XCTAssertTrue(model.navigate(.forward))
        model.markViewed(model.currentProgress)
        await PlayerPersistenceUpdates.flush()
        let displayed = await store.progressSnapshot()
        XCTAssertTrue(displayed.viewedToEndCollectionIds.contains(id))
        XCTAssertTrue(displayed.recentContinueViewingProgresses.isEmpty)
    }
}
#endif
