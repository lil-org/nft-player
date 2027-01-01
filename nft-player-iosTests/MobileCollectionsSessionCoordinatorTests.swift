// ∅ 2026 lil org

import Foundation
import Observation
import SwiftUI
import UIKit
import XCTest
import PlayerCatalog
import PlayerPlayback
@_spi(Testing) import PlayerSync
@testable import nft_player_ios

nonisolated final class MobileCollectionsSessionCoordinatorTests: CollectionTokenFixtureTestCase {
    override func tearDown() async throws {
        await PlayerPersistenceUpdates.flush()
        try await super.tearDown()
    }
}

@MainActor
extension MobileCollectionsSessionCoordinatorTests {

    func testInitialRefreshLoadsProgressResetsScrollAndPrewarms() async throws {
        let item = try firstCollectionItem()
        let progress = makeProgress(collectionId: item.id, tokenIndex: 3)
        let snapshot = makeSnapshot([progress])
        let store = CoordinatorProgressStore(snapshot: snapshot)
        let fixture = try makeFixture(
            store: store,
            prewarmCollectionIds: ["prewarm-a", "prewarm-b"]
        )

        XCTAssertFalse(fixture.coordinator.isReadyToRevealNavigation)

        await fixture.coordinator.refreshViewingProgress(
            id: fixture.coordinator.viewingProgressRefreshID
        )

        XCTAssertTrue(fixture.coordinator.hasLoadedViewingProgress)
        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)
        XCTAssertEqual(fixture.coordinator.continueViewingScrollResetID, 1)
        XCTAssertEqual(fixture.coordinator.recentContinueViewingProgresses, [progress])
        XCTAssertEqual(
            fixture.recorder.prewarmRequests,
            [
                CoordinatorPrewarmRequest(
                    progress: progress,
                    collectionIds: ["prewarm-a", "prewarm-b"]
                ),
            ]
        )
    }

    func testStaleRefreshIsRejectedWhileRefreshFlagsCoalesce() async throws {
        let item = try firstCollectionItem()
        let staleProgress = makeProgress(collectionId: item.id, tokenIndex: 1)
        let freshProgress = makeProgress(collectionId: item.id, tokenIndex: 6)
        let snapshots = CoordinatorValueQueue<PlayerViewingProgressSnapshot>()
        let store = CoordinatorProgressStore(
            snapshot: .empty,
            snapshotQueue: snapshots
        )
        let fixture = try makeFixture(store: store)

        await snapshots.send(.empty)
        await fixture.coordinator.refreshViewingProgress(id: 0)
        XCTAssertEqual(fixture.coordinator.continueViewingScrollResetID, 1)
        XCTAssertEqual(fixture.recorder.prewarmRequests.count, 1)

        fixture.coordinator.viewingProgressDidChange()
        let staleRefreshID = fixture.coordinator.viewingProgressRefreshID
        fixture.coordinator.applicationDidBecomeActive()
        let currentRefreshID = fixture.coordinator.viewingProgressRefreshID

        let staleTask = Task {
            await fixture.coordinator.refreshViewingProgress(id: staleRefreshID)
        }
        await assertWaiterCount(1, in: snapshots)
        await snapshots.send(makeSnapshot([staleProgress]))
        await staleTask.value

        XCTAssertEqual(fixture.coordinator.viewingProgressSnapshot, .empty)
        XCTAssertEqual(fixture.coordinator.continueViewingScrollResetID, 1)
        XCTAssertEqual(fixture.recorder.prewarmRequests.count, 1)

        let currentTask = Task {
            await fixture.coordinator.refreshViewingProgress(id: currentRefreshID)
        }
        await assertWaiterCount(1, in: snapshots)
        await snapshots.send(makeSnapshot([freshProgress]))
        await currentTask.value

        XCTAssertEqual(
            fixture.coordinator.viewingProgressSnapshot,
            makeSnapshot([freshProgress])
        )
        XCTAssertEqual(fixture.coordinator.continueViewingScrollResetID, 2)
        XCTAssertEqual(fixture.recorder.prewarmRequests.count, 2)
        XCTAssertEqual(fixture.recorder.prewarmRequests.last?.progress, freshProgress)
    }

    func testActivationResetSurvivesCoalescedProgressChangeWithUnchangedLeader() async throws {
        let item = try firstCollectionItem()
        let progress = makeProgress(collectionId: item.id, tokenIndex: 2)
        let fixture = try makeFixture(
            store: CoordinatorProgressStore(snapshot: makeSnapshot([progress]))
        )
        let coordinator = fixture.coordinator
        await coordinator.refreshViewingProgress(id: coordinator.viewingProgressRefreshID)

        coordinator.applicationDidBecomeActive()
        let staleID = coordinator.viewingProgressRefreshID
        coordinator.viewingProgressDidChange()
        await coordinator.refreshViewingProgress(id: staleID)
        XCTAssertEqual(coordinator.continueViewingScrollResetID, 1)

        await coordinator.refreshViewingProgress(id: coordinator.viewingProgressRefreshID)
        XCTAssertEqual(coordinator.continueViewingScrollResetID, 2)
        XCTAssertEqual(fixture.recorder.prewarmRequests.count, 2)

        coordinator.viewingProgressDidChange()
        await coordinator.refreshViewingProgress(id: coordinator.viewingProgressRefreshID)
        XCTAssertEqual(coordinator.continueViewingScrollResetID, 2)
        XCTAssertEqual(fixture.recorder.prewarmRequests.count, 2)
    }

    func testUpdateRefreshesWithNewInputsAndObservesWidgetState() async throws {
        let items = try firstCollectionItems(count: 2)
        let removedProgress = makeProgress(collectionId: items[0].id, tokenIndex: 1)
        let visibleProgress = makeProgress(collectionId: items[1].id, tokenIndex: 2)
        let fixture = try makeFixture(store: CoordinatorProgressStore())

        await fixture.coordinator.refreshViewingProgress(id: 0)
        fixture.recorder.prewarmRequests.removeAll()

        fixture.coordinator.update(
            collectionItems: [items[1]],
            widgetLaunchPresentationState: fixture.widgetState,
            dependencies: fixture.dependencies,
            initialCollectionIdsForPrewarm: { ["collection-update"] }
        )
        XCTAssertEqual(fixture.coordinator.viewingProgressRefreshID, 1)

        let updatedFixture = try makeFixture(
            store: CoordinatorProgressStore(
                snapshot: makeSnapshot([removedProgress, visibleProgress])
            )
        )
        let widgetURL = try widgetURL(collectionId: items[1].id)
        prepareWidgetLaunch(widgetURL, fixture: updatedFixture)
        fixture.coordinator.update(
            collectionItems: [items[1]],
            widgetLaunchPresentationState: updatedFixture.widgetState,
            dependencies: updatedFixture.dependencies,
            initialCollectionIdsForPrewarm: { ["updated-prewarm"] }
        )

        XCTAssertEqual(fixture.coordinator.viewingProgressRefreshID, 2)
        XCTAssertTrue(fixture.coordinator.isPreparingWidgetPlayerPresentation)
        await fixture.coordinator.refreshViewingProgress(id: 2)
        XCTAssertEqual(
            fixture.coordinator.recentContinueViewingProgresses,
            [visibleProgress]
        )
        XCTAssertEqual(
            updatedFixture.recorder.prewarmRequests,
            [
                CoordinatorPrewarmRequest(
                    progress: visibleProgress,
                    collectionIds: ["updated-prewarm"]
                ),
            ]
        )
    }

    func testNormalOpenRestoresAnimatedPresentation() async throws {
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)

        let didOpenInstantly = await fixture.coordinator
            .requestCollectionOpen(
                collectionId: item.id,
                transition: .instant
            ).value
        XCTAssertTrue(didOpenInstantly)
        let supersededConfig = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertFalse(
            fixture.coordinator.playerPresentationTransition
                .animatesNavigationTransition
        )

        let didOpenNormally = await fixture.coordinator
            .requestCollectionOpen(collectionId: item.id).value
        XCTAssertTrue(didOpenNormally)
        XCTAssertTrue(
            fixture.coordinator.playerPresentationTransition
                .animatesNavigationTransition
        )

        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        fixture.coordinator.didPresentPlayer(supersededConfig)
        await assertNoOpeningWrites(to: store)
        fixture.coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testCollectionOpenUsesSavedProgressWhenAvailable() async throws {
        await PlayerPersistenceUpdates.flush()
        let item = try firstCollectionItem()
        let progress = makeProgress(collectionId: item.id, tokenIndex: 4)
        let store = CoordinatorProgressStore(
            progressByCollectionId: [item.id: progress]
        )
        let fixture = try makeFixture(store: store)

        let didOpen = await fixture.coordinator
            .requestResumeViewing(progress).value

        XCTAssertTrue(didOpen)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, item.id)
        XCTAssertEqual(fixture.coordinator.playerConfig?.start, .resume(progress))
        XCTAssertEqual(fixture.coordinator.playerConfig?.initialToken.tokenIndex, 4)
        XCTAssertTrue(
            fixture.coordinator.playerPresentationTransition
                .animatesNavigationTransition
        )
        XCTAssertEqual(fixture.recorder.hapticCount, 1)
        await assertNoOpeningWrites(to: store)

        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        fixture.coordinator.didPresentPlayer(config)
        fixture.coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testOpeningAndSettlingShareOneWriteButKeepCompletionAndLaterNavigation() async throws {
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)
        let opened = await fixture.coordinator.requestCollectionOpen(collectionId: item.id).value
        XCTAssertTrue(opened)
        let playback = try XCTUnwrap(fixture.coordinator.playback)
        let first = try XCTUnwrap(playback.markViewed(playback.initialPage))
        await assertNoOpeningWrites(to: store)
        fixture.coordinator.didPresentPlayer(playback.config)
        fixture.coordinator.didPresentPlayer(playback.config)
        playback.markViewed(playback.initialPage)
        await PlayerPersistenceUpdates.flush()
        let opening = await store.metrics()
        XCTAssertEqual(opening.savedProgresses.map(\.position), [first])
        XCTAssertEqual(opening.appliedUpdates.map(\.updatedAt), opening.savedProgresses.map(\.updatedAt))

        playback.markViewed(playback.initialPage, hasViewedToEnd: true)
        playback.markViewed(playback.initialPage, hasViewedToEnd: true)
        playback.markViewed(playback.initialPage)
        playback.markViewed(try XCTUnwrap(playback.page(at: .initial.advanced(by: 1))))
        playback.markViewed(playback.initialPage)
        await PlayerPersistenceUpdates.flush()
        let final = await store.metrics()
        XCTAssertEqual(final.savedProgresses.map(\.tokenIndex), [0, 0, 1, 0])
        XCTAssertEqual(final.savedProgresses.map(\.hasViewedToEnd), [false, true, false, false])
        XCTAssertEqual(Set(final.savedProgresses.prefix(2).map(\.updatedAt)).count, 1)
    }

    func testShufflePrefersUnfinishedCollectionsAndRechecksCompletionBeforePlayback() async throws {
        let items = try firstCollectionItems(count: 2)
        let finished = makeProgress(collectionId: items[0].id, tokenIndex: 9)
        let partial = makeProgress(collectionId: items[1].id, tokenIndex: 3)
        let store = CoordinatorProgressStore(snapshot: makeSnapshot([finished, partial]))
        let fixture = try makeFixture(store: store)
        let opening = CollectionOpeningCoordinator(
            gate: PlayerPresentationRequestGate(), dependencies: fixture.dependencies.opening
        )
        let selection = await opening.shuffledCollection(in: items)
        let chosen = try XCTUnwrap(selection)
        XCTAssertEqual(chosen.id, partial.collectionId)
        XCTAssertEqual(chosen.initialTokenIndex, partial.tokenIndex)

        await store.setProgress(makeProgress(collectionId: chosen.id, tokenIndex: 9))
        let opened = await opening.open(
            collectionId: chosen.id, intent: .shuffle, preparation: CollectionPreparationState(),
            present: { destination in
                XCTAssertEqual(destination.config.collectionId, chosen.id)
                XCTAssertEqual(destination.config.start, .start)
            }
        )
        XCTAssertTrue(opened)
        await assertNoOpeningWrites(to: store)
        opening.request.didPresent()
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [chosen.id])
    }

    func testCollectionOpenWithoutProgressStartsAtCollection() async throws {
        await PlayerPersistenceUpdates.flush()
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)

        let didOpen = await fixture.coordinator
            .requestCollectionOpen(collectionId: item.id).value
        await assertNoOpeningWrites(to: store)

        XCTAssertTrue(didOpen)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, item.id)
        XCTAssertEqual(fixture.coordinator.playerConfig?.start, .start)
        XCTAssertEqual(fixture.coordinator.playerConfig?.initialToken.tokenIndex, 0)
    }

    func testHistoryRecoveredBeforePresentationSurvivesUntilIntentionalNavigation() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":5,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}
        """.utf8))
        let collection = PreparedCollection(item: item, tokens: tokens)
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        guard let storage = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        let store = PlayerViewingProgressStore(userDefaults: storage)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let key = "playerViewingActivity.v1"
        await store.save(PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "3",
            tokenIndex: 3, tokenCount: 5, updatedAt: .distantPast
        ))
        let original = try XCTUnwrap(defaults.data(forKey: key))
        let cases: [(CollectionOpeningCoordinator.Intent, Int)] = [
            (.resume(), 0), (.resume(fallback: makeProgress(collectionId: item.id, tokenIndex: 1)), 1),
            (.shuffle, 0), (.widget(tokenId: "2"), 2), (.widget(tokenId: "missing"), 0)
        ]
        for (intent, index) in cases {
            defaults.set(Data("truncated".utf8), forKey: key)
            let opening = CollectionOpeningCoordinator(gate: .init(), dependencies: .init(
                progressStore: store,
                flushPersistenceUpdates: CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates,
                prepareCollection: { _, _ in collection },
                makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
            ))
            var presented: PlayerPlaybackSession?
            await opening.open(
                collectionId: item.id, intent: intent, preparation: CollectionPreparationState(),
                present: { presented = $0 }
            )
            let playback = try XCTUnwrap(presented)
            XCTAssertEqual(playback.initialToken.tokenIndex, index)
            defaults.set(original, forKey: key)
            playback.didPresent()
            XCTAssertNil(playback.markViewed(playback.initialPage, hasViewedToEnd: true))
            await PlayerPersistenceUpdates.viewing.flush()
            XCTAssertEqual(defaults.data(forKey: key), original)

            let next = try XCTUnwrap(playback.markViewed(try XCTUnwrap(playback.page(at: .initial.advanced(by: 1)))))
            await PlayerPersistenceUpdates.viewing.flush()
            let saved = try await store.readProgress(collectionId: item.id)
            XCTAssertEqual(saved?.position, next)
        }
    }

    func testResumeOpensSelectedPositionWithoutPersistenceWhenHistoryIsUnavailable() async throws {
        let item = try firstCollectionItem()
        let selected = makeProgress(collectionId: item.id, tokenIndex: 3)
        let store = CoordinatorProgressStore(allowsContinueViewingUpdate: false)
        let fixture = try makeFixture(store: store)

        let accepted = await fixture.coordinator.requestResumeViewing(selected).value

        XCTAssertTrue(accepted)
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertEqual(config.collectionId, item.id)
        XCTAssertEqual(config.start, .resume(selected))
        XCTAssertEqual(config.initialToken.tokenIndex, selected.tokenIndex)
        fixture.coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.requestedProgressCollectionIds, [item.id])
        XCTAssertTrue(metrics.appliedUpdates.isEmpty)
        XCTAssertTrue(metrics.savedProgresses.isEmpty)
    }

    func testShuffleOpensWithoutPersistenceWhenUpdatesAreUnavailable() async throws {
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore(allowsContinueViewingUpdate: false)
        let fixture = try makeFixture(store: store)
        let opening = CollectionOpeningCoordinator(
            gate: PlayerPresentationRequestGate(), dependencies: fixture.dependencies.opening
        )
        var presented: PlayerPlaybackSession?
        let accepted = await opening.open(
            collectionId: item.id, intent: .shuffle, preparation: CollectionPreparationState(),
            present: { presented = $0 }
        )
        XCTAssertTrue(accepted)
        let destination = try XCTUnwrap(presented)
        XCTAssertEqual(destination.config.collectionId, item.id)
        XCTAssertEqual(destination.config.start, .start)
        opening.request.didPresent()
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertTrue(metrics.appliedUpdates.isEmpty)
        XCTAssertTrue(metrics.savedProgresses.isEmpty)
    }

    func testSupersededAsynchronousOpenOnlyPresentsLatestRequest() async throws {
        await PlayerPersistenceUpdates.flush()
        let items = try firstCollectionItems(count: 2)
        let progressResults = CoordinatorValueQueue<PlayerViewingProgress?>()
        let store = CoordinatorProgressStore(progressQueue: progressResults)
        let fixture = try makeFixture(store: store)

        let firstTask = fixture.coordinator.requestCollectionOpen(
            collectionId: items[0].id
        )
        await assertWaiterCount(1, in: progressResults)
        let secondTask = fixture.coordinator.requestCollectionOpen(
            collectionId: items[1].id
        )
        await assertWaiterCount(2, in: progressResults)

        await progressResults.send(
            makeProgress(collectionId: items[0].id, tokenIndex: 2)
        )
        await progressResults.send(nil)

        let firstResult = await firstTask.value
        let secondResult = await secondTask.value
        await assertNoOpeningWrites(to: store)

        XCTAssertFalse(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, items[1].id)
        XCTAssertEqual(fixture.recorder.hapticCount, 1)
    }

    func testSupersededWidgetLookupCannotPresentOrSaveItsAnchor() async throws {
        let collection = try prepareCollectionFixture("fidenza")
        let id = collection.item.id
        let tokenId = try XCTUnwrap(collection.tokens.items.first?.id)
        let pending = CoordinatorValueQueue<Void>()
        let gate = PlayerPresentationRequestGate()
        let store = CoordinatorProgressStore()
        let opening = CollectionOpeningCoordinator(gate: gate, dependencies: .init(
            progressStore: store,
            flushPersistenceUpdates: {},
            prepareCollection: { _, _ in collection },
            makeWidgetTokenInsertion: { source, tokenId, progress in
                await pending.next()
                return await CollectionCatalog.widgetTokenInsertion(source: source, widgetTokenId: tokenId, progress: progress)
            }
        ))
        let task = Task {
            await opening.open(
                collectionId: id, intent: .widget(tokenId: tokenId), preparation: CollectionPreparationState(),
                present: { _ in XCTFail("Superseded widget appeared") }
            )
        }
        await assertWaiterCount(1, in: pending)
        let replacement = gate.begin()
        await pending.send(())
        let accepted = await task.value
        XCTAssertFalse(accepted)
        XCTAssertTrue(gate.isPending(replacement))
        opening.request.didPresent()
        await assertNoOpeningWrites(to: store)
    }

    func testProgressChangeWaitsUntilMatchingPlayerDismissal() async throws {
        await PlayerPersistenceUpdates.flush()
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)

        let didOpen = await fixture.coordinator.requestCollectionOpen(
            collectionId: item.id,
            transition: .instant
        ).value
        XCTAssertTrue(
            didOpen
        )
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertFalse(
            fixture.coordinator.playerPresentationTransition
                .animatesNavigationTransition
        )

        fixture.coordinator.viewingProgressDidChange()
        XCTAssertEqual(fixture.coordinator.viewingProgressRefreshID, 0)

        fixture.coordinator.dismissPlayer(try await .fixture(collectionId: item.id))
        XCTAssertEqual(fixture.coordinator.playerConfig?.id, config.id)
        XCTAssertEqual(fixture.coordinator.viewingProgressRefreshID, 0)

        fixture.coordinator.dismissPlayer(config)
        XCTAssertNil(fixture.coordinator.playerConfig)
        fixture.coordinator.didPresentPlayer(config)
        await assertNoOpeningWrites(to: store)
        XCTAssertTrue(
            fixture.coordinator.playerPresentationTransition
                .animatesNavigationTransition
        )
        XCTAssertEqual(fixture.coordinator.viewingProgressRefreshID, 1)

        fixture.coordinator.viewingProgressDidChange()
        XCTAssertEqual(fixture.coordinator.viewingProgressRefreshID, 2)
    }

    func testImmediateDismissalAfterDidShowKeepsTheOpening() async throws {
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)
        _ = await fixture.coordinator.requestCollectionOpen(collectionId: item.id).value
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)

        fixture.coordinator.didPresentPlayer(config)
        fixture.coordinator.dismissPlayer(config)
        await PlayerPersistenceUpdates.flush()

        let metrics = await store.metrics()
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testCollectionUpdateKeepsOnlyAnAlreadyPresentedPlayer() async throws {
        let item = try firstCollectionItem()
        for didPresent in [false, true] {
            let store = CoordinatorProgressStore()
            let fixture = try makeFixture(store: store)
            let coordinator = fixture.coordinator
            _ = await coordinator.requestCollectionOpen(collectionId: item.id).value
            let config = try XCTUnwrap(coordinator.playerConfig)

            if didPresent { coordinator.didPresentPlayer(config) }
            coordinator.update(
                collectionItems: [item],
                widgetLaunchPresentationState: fixture.widgetState,
                dependencies: fixture.dependencies,
                initialCollectionIdsForPrewarm: { [] }
            )
            coordinator.didPresentPlayer(config)

            XCTAssertNil(coordinator.openingDestination)
            XCTAssertEqual(coordinator.playerConfig?.id, didPresent ? config.id : nil)
            await PlayerPersistenceUpdates.flush()
            let metrics = await store.metrics()
            XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), didPresent ? [item.id] : [])
        }
    }

    func testCancellationImmediatelyAfterDidShowKeepsWidgetPlayerAndSavesAnchorOnce() async throws {
        let item = try firstCollectionItem()
        let insertion = try await makeWidgetInsertion(collectionId: item.id)
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store, widgetTokenInsertion: insertion)
        let url = try widgetURL(collectionId: item.id, tokenId: insertion.insertedToken.id)
        let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await task.value
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)

        fixture.coordinator.didPresentPlayer(config)
        fixture.coordinator.cancel()

        XCTAssertEqual(fixture.coordinator.playerConfig?.id, config.id)
        XCTAssertNil(fixture.coordinator.openingDestination)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.savedProgresses.map(\.position), [insertion.anchorProgress])
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testInvalidAndInvisibleWidgetLinksAreRejectedAndUnstaged() async throws {
        let fixture = try makeFixture(store: CoordinatorProgressStore())
        let invalidURL = try XCTUnwrap(
            URL(string: "https://example.com/collection?id=invalid")
        )

        XCTAssertNil(fixture.coordinator.handleOpenURL(invalidURL))
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)

        let invisibleURL = try XCTUnwrap(
            WidgetDeepLink.collection(id: "invisible", tokenId: nil).url
        )
        fixture.widgetState.prepareForIncomingURLs(
            [invisibleURL],
            isApplicationLaunch: true,
            isSupportedCollection: { _ in true }
        )
        XCTAssertTrue(fixture.widgetState.isPreparingWidgetPlayerPresentation)

        XCTAssertNil(fixture.coordinator.handleOpenURL(invisibleURL))
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        XCTAssertNil(fixture.coordinator.playerConfig)
    }

    func testCollectionWidgetHandoffFinishesOnlyAfterMatchingPresentation() async throws {
        await PlayerPersistenceUpdates.flush()
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)
        let url = try widgetURL(collectionId: item.id)
        prepareWidgetLaunch(url, fixture: fixture)

        let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await task.value
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)

        XCTAssertTrue(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        XCTAssertFalse(
            fixture.coordinator.playerPresentationTransition
                .animatesNavigationTransition
        )

        fixture.coordinator.didPresentPlayer(try await .fixture(collectionId: item.id))
        XCTAssertTrue(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        await assertNoOpeningWrites(to: store)

        await presentPlayer(config, in: fixture.coordinator)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testWidgetTokenInsertionAndFallbackPrepareExpectedConfigurations() async throws {
        await PlayerPersistenceUpdates.flush()
        let item = try firstCollectionItem()
        let insertion = try await makeWidgetInsertion(collectionId: item.id)
        let insertionStore = CoordinatorProgressStore()
        let insertionFixture = try makeFixture(
            store: insertionStore,
            widgetTokenInsertion: insertion
        )
        let tokenURL = try widgetURL(
            collectionId: item.id,
            tokenId: insertion.insertedToken.id
        )

        let insertionTask = try XCTUnwrap(
            insertionFixture.coordinator.handleOpenURL(tokenURL)
        )
        await insertionTask.value
        await assertNoOpeningWrites(to: insertionStore)

        let config = try XCTUnwrap(insertionFixture.coordinator.playerConfig)
        XCTAssertEqual(config.widgetTokenInsertion, insertion)
        XCTAssertEqual(
            insertionFixture.recorder.widgetRequests.first?.tokenId,
            insertion.insertedToken.id
        )
        insertionFixture.coordinator.didPresentPlayer(config)
        insertionFixture.coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let insertionMetrics = await insertionStore.metrics()
        XCTAssertEqual(insertionMetrics.savedProgresses.map(\.collectionId), [item.id])
        XCTAssertEqual(insertionMetrics.appliedUpdates.map(\.collectionId), [item.id])
        let saved = try XCTUnwrap(insertionMetrics.savedProgresses.first)
        XCTAssertEqual(saved.position, insertion.anchorProgress)
        XCTAssertEqual(saved.updatedAt, insertionMetrics.appliedUpdates.first?.updatedAt)

        let fallbackStore = CoordinatorProgressStore()
        let fallbackFixture = try makeFixture(store: fallbackStore)
        let fallbackTask = try XCTUnwrap(
            fallbackFixture.coordinator.handleOpenURL(tokenURL)
        )
        await fallbackTask.value
        await assertNoOpeningWrites(to: fallbackStore)

        let fallbackConfig = try XCTUnwrap(fallbackFixture.coordinator.playerConfig)
        XCTAssertNil(fallbackConfig.widgetTokenInsertion)
        XCTAssertEqual(fallbackConfig.collectionId, item.id)
        XCTAssertEqual(fallbackFixture.recorder.flushCount, 2)
        fallbackFixture.coordinator.didPresentPlayer(fallbackConfig)
        await PlayerPersistenceUpdates.flush()
        let fallbackMetrics = await fallbackStore.metrics()
        XCTAssertEqual(fallbackMetrics.savedProgresses.map(\.tokenIndex), [fallbackConfig.initialToken.tokenIndex])
        XCTAssertEqual(fallbackMetrics.appliedUpdates.map(\.collectionId), [item.id])
        XCTAssertEqual(
            fallbackMetrics.requestedProgressCollectionIds,
            [item.id, item.id]
        )
    }

    func testWidgetHandoffPreservesTokenAndFallbackWithoutPersistence() async throws {
        let item = try firstCollectionItem()
        let saved = makeProgress(collectionId: item.id, tokenIndex: 2)
        let insertion = try await makeWidgetInsertion(collectionId: item.id)
        let store = CoordinatorProgressStore(
            progressByCollectionId: [item.id: saved], allowsContinueViewingUpdate: false
        )
        let tokenIds: [String?] = [nil, insertion.insertedToken.id, "missing"]
        for tokenId in tokenIds {
            let expected = tokenId == insertion.insertedToken.id ? insertion : nil
            let fixture = try makeFixture(store: store, widgetTokenInsertion: expected)
            let url = try widgetURL(collectionId: item.id, tokenId: tokenId)
            prepareWidgetLaunch(url, fixture: fixture)
            let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
            await task.value

            let config = try XCTUnwrap(fixture.coordinator.playerConfig)
            XCTAssertEqual(config.collectionId, item.id)
            XCTAssertEqual(config.widgetTokenInsertion, expected)
            XCTAssertEqual(config.start, expected.map(PlayerPlaybackConfiguration.Start.widget) ?? .resume(saved))
            XCTAssertEqual(fixture.recorder.widgetRequests.first?.tokenId, tokenId)
            await presentPlayer(config, in: fixture.coordinator)
            XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        }
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertTrue(metrics.appliedUpdates.isEmpty)
        XCTAssertTrue(metrics.savedProgresses.isEmpty)
    }

    func testCancelledWidgetHandoffDoesNotStartReadOnlyPlayback() async throws {
        let item = try firstCollectionItem()
        let insertion = try await makeWidgetInsertion(collectionId: item.id)
        let progress = CoordinatorValueQueue<PlayerViewingProgress?>()
        let store = CoordinatorProgressStore(progressQueue: progress, allowsContinueViewingUpdate: false)
        let fixture = try makeFixture(store: store, widgetTokenInsertion: insertion)
        let url = try widgetURL(collectionId: item.id, tokenId: insertion.insertedToken.id)
        prepareWidgetLaunch(url, fixture: fixture)
        let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await assertWaiterCount(1, in: progress)
        await progress.send(nil)
        await assertWaiterCount(1, in: progress)
        fixture.coordinator.cancel()
        await progress.send(nil)
        await task.value

        XCTAssertNil(fixture.coordinator.playerConfig)
        XCTAssertTrue(fixture.recorder.widgetRequests.isEmpty)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
    }

    func testCancelledWidgetHandoffClearsPresentationStaging() async throws {
        let item = try firstCollectionItem()
        let flushQueue = CoordinatorValueQueue<Void>()
        let cancelledFixture = try makeFixture(
            store: CoordinatorProgressStore(),
            flushQueue: flushQueue
        )
        let cancelledURL = try widgetURL(collectionId: item.id)
        prepareWidgetLaunch(cancelledURL, fixture: cancelledFixture)
        let cancelledTask = try XCTUnwrap(
            cancelledFixture.coordinator.handleOpenURL(cancelledURL)
        )
        await assertWaiterCount(1, in: flushQueue)

        cancelledFixture.coordinator.cancel()
        await flushQueue.send(())
        await cancelledTask.value

        XCTAssertNil(cancelledFixture.coordinator.playerConfig)
        XCTAssertFalse(
            cancelledFixture.widgetState.isPreparingWidgetPlayerPresentation
        )
    }

    func testCancelledReadyWidgetIgnoresLatePresentationAndDiscardsAnchor() async throws {
        let item = try firstCollectionItem()
        let insertion = try await makeWidgetInsertion(collectionId: item.id)
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store, widgetTokenInsertion: insertion)
        let url = try widgetURL(collectionId: item.id, tokenId: insertion.insertedToken.id)
        prepareWidgetLaunch(url, fixture: fixture)
        let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await task.value
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertEqual(config.widgetTokenInsertion, insertion)

        fixture.coordinator.cancel()
        fixture.coordinator.didPresentPlayer(config)

        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        await assertNoOpeningWrites(to: store)
    }

    func testConfigurationUpdateClearsBlockedWidgetHandoff() async throws {
        let items = try firstCollectionItems(count: 2)
        let flushQueue = CoordinatorValueQueue<Void>()
        let fixture = try makeFixture(
            store: CoordinatorProgressStore(),
            flushQueue: flushQueue
        )
        let url = try widgetURL(collectionId: items[0].id)
        prepareWidgetLaunch(url, fixture: fixture)
        let task = try XCTUnwrap(
            fixture.coordinator.handleOpenURL(url)
        )
        await assertWaiterCount(1, in: flushQueue)

        fixture.coordinator.update(
            collectionItems: [items[0]],
            widgetLaunchPresentationState: fixture.widgetState,
            dependencies: fixture.dependencies,
            initialCollectionIdsForPrewarm: { [] }
        )

        XCTAssertFalse(
            fixture.widgetState.isPreparingWidgetPlayerPresentation
        )
        await flushQueue.send(())
        await task.value
        XCTAssertNil(fixture.coordinator.playerConfig)
    }

    func testPresentationGateDefersThenPresentsOrDiscardsHandoff() async throws {
        await PlayerPersistenceUpdates.flush()
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)

        let openTask = fixture.coordinator.requestCollectionOpen(
            collectionId: item.id
        )
        let continueResolution = try XCTUnwrap(
            fixture.coordinator.resolutionForPendingPresentationRequest()
        )
        let didOpen = await openTask.value
        XCTAssertTrue(didOpen)
        XCTAssertNil(fixture.coordinator.playerConfig)

        continueResolution(false)
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        await assertNoOpeningWrites(to: store)
        fixture.coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])

        let handoffStore = CoordinatorProgressStore()
        let handoffFixture = try makeFixture(store: handoffStore)
        let url = try widgetURL(collectionId: item.id)
        prepareWidgetLaunch(url, fixture: handoffFixture)
        let handoffTask = try XCTUnwrap(
            handoffFixture.coordinator.handleOpenURL(url)
        )
        let discardResolution = try XCTUnwrap(
            handoffFixture.coordinator.resolutionForPendingPresentationRequest()
        )

        await handoffTask.value
        XCTAssertNil(handoffFixture.coordinator.playerConfig)
        XCTAssertTrue(handoffFixture.widgetState.isPreparingWidgetPlayerPresentation)

        discardResolution(true)
        XCTAssertNil(handoffFixture.coordinator.playerConfig)
        XCTAssertFalse(
            handoffFixture.widgetState.isPreparingWidgetPlayerPresentation
        )
        await assertNoOpeningWrites(to: handoffStore)
    }

    func testCompletedBackCancelsManifestPreparationAndWidgetHandoffImmediately() async throws {
        let item = try firstCollectionItem()
        let preparations = CoordinatorValueQueue<Void>()
        let cancelled = expectation(description: "Manifest preparation cancelled")
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store, prepareCollection: { _, _ in
            await withTaskCancellationHandler {
                await preparations.next()
            } onCancel: {
                cancelled.fulfill()
            }
            try Task.checkCancellation()
            return nil
        })
        let url = try widgetURL(collectionId: item.id, tokenId: "widget-token")
        let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await assertWaiterCount(1, in: preparations)
        let resolution = try XCTUnwrap(
            fixture.coordinator.resolutionForPendingPresentationRequest()
        )

        resolution(true)

        XCTAssertNil(fixture.coordinator.openingDestination)
        XCTAssertFalse(fixture.coordinator.collectionPreparation.isLoading)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        XCTAssertNil(fixture.coordinator.collectionPreparation.errorMessage)
        await fulfillment(of: [cancelled], timeout: 2)
        await preparations.send(())
        await task.value
        XCTAssertNil(fixture.coordinator.playerConfig)
        let metrics = await store.metrics()
        XCTAssertTrue(metrics.preparedUpdates.isEmpty)
        XCTAssertTrue(metrics.appliedUpdates.isEmpty)
    }

    func testCancelledBackKeepsManifestPreparationAndWidgetHandoff() async throws {
        let item = try firstCollectionItem()
        let insertion = try await makeWidgetInsertion(collectionId: item.id)
        let preparations = CoordinatorValueQueue<Void>()
        let fixture = try makeFixture(
            store: CoordinatorProgressStore(),
            widgetTokenInsertion: insertion,
            prepareCollection: { _, _ in
                await preparations.next()
                try Task.checkCancellation()
                return nil
            }
        )
        let url = try widgetURL(collectionId: item.id, tokenId: insertion.insertedToken.id)
        let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await assertWaiterCount(1, in: preparations)
        let resolution = try XCTUnwrap(
            fixture.coordinator.resolutionForPendingPresentationRequest()
        )

        let destination = fixture.coordinator.openingDestination
        resolution(false)

        XCTAssertEqual(fixture.coordinator.openingDestination, destination)
        XCTAssertTrue(fixture.coordinator.collectionPreparation.isLoading)
        XCTAssertTrue(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        await preparations.send(())
        await task.value
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertEqual(config.widgetTokenInsertion, insertion)
        await presentPlayer(config, in: fixture.coordinator)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
    }

    func testSupersededBackCompletionKeepsNewManifestPreparationAndWidgetHandoff() async throws {
        let items = try firstCollectionItems(count: 2)
        let insertion = try await makeWidgetInsertion(collectionId: items[1].id)
        let preparations = CoordinatorValueQueue<Void>()
        let fixture = try makeFixture(
            store: CoordinatorProgressStore(),
            widgetTokenInsertion: insertion,
            prepareCollection: { _, _ in
                await preparations.next()
                try Task.checkCancellation()
                return nil
            }
        )
        let firstURL = try widgetURL(collectionId: items[0].id, tokenId: "first-token")
        let firstTask = try XCTUnwrap(fixture.coordinator.handleOpenURL(firstURL))
        await assertWaiterCount(1, in: preparations)
        let resolution = try XCTUnwrap(
            fixture.coordinator.resolutionForPendingPresentationRequest()
        )
        let secondURL = try widgetURL(collectionId: items[1].id, tokenId: insertion.insertedToken.id)
        let secondTask = try XCTUnwrap(fixture.coordinator.handleOpenURL(secondURL))
        await assertWaiterCount(2, in: preparations)

        resolution(true)

        XCTAssertTrue(fixture.coordinator.collectionPreparation.isLoading)
        XCTAssertTrue(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        await preparations.send(())
        await preparations.send(())
        await firstTask.value
        await secondTask.value
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertEqual(config.collectionId, items[1].id)
        XCTAssertEqual(config.widgetTokenInsertion, insertion)
        XCTAssertEqual(fixture.recorder.hapticCount, 1)
        await presentPlayer(config, in: fixture.coordinator)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
    }

    func testManifestPreparationOpensDestinationBeforeTokensAreReady() async throws {
        let item = try firstCollectionItem()
        let preparations = CoordinatorValueQueue<Void>()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store, prepareCollection: { _, _ in
            await preparations.next()
            return nil
        })
        await fixture.coordinator.refreshViewingProgress(id: 0)

        let task = fixture.coordinator.requestCollectionOpen(collectionId: item.id)
        let destination = try XCTUnwrap(fixture.coordinator.openingDestination)
        XCTAssertEqual(destination.collectionId, item.id)
        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)
        await assertWaiterCount(1, in: preparations)

        XCTAssertEqual(fixture.coordinator.openingDestination?.id, destination.id)
        XCTAssertTrue(fixture.coordinator.collectionPreparation.isLoading)
        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)
        XCTAssertNil(fixture.coordinator.playerConfig)
        XCTAssertEqual(fixture.recorder.hapticCount, 0)
        let pendingMetrics = await store.metrics()
        XCTAssertTrue(pendingMetrics.preparedUpdates.isEmpty)
        XCTAssertTrue(pendingMetrics.appliedUpdates.isEmpty)

        await preparations.send(())
        let didOpen = await task.value
        XCTAssertTrue(didOpen)
        XCTAssertFalse(fixture.coordinator.collectionPreparation.isLoading)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, item.id)
        await presentPlayer(try XCTUnwrap(fixture.coordinator.playerConfig), in: fixture.coordinator)
        XCTAssertNil(fixture.coordinator.openingDestination)
    }

    func testUnplayableOpeningRetriesWithoutPresentingOrPreparingHistory() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let catalogItem = try XCTUnwrap(CollectionCatalog.allItems.first { $0.id == item.id })
        let missing = PreparedCollection(item: item, tokens: try CollectionTokens(data: Data("""
        {"version":2,"count":2,"firstId":"0","excludedMediaIndices":[0,1]}
        """.utf8)))
        let repaired = try CollectionTokens(data: Data("""
        {"version":2,"count":2,"firstId":"0","urlSuffix":["0.png","1.png"]}
        """.utf8))
        let store = CoordinatorProgressStore()
        var attempts = 0
        let fixture = try makeFixture(store: store, collectionItems: [catalogItem], prepareCollection: { _, repair in
            attempts += 1
            guard let repair else { return missing }
            XCTAssertTrue(repair.failed === missing)
            return PreparedCollection(item: item, tokens: repaired)
        })
        let coordinator = fixture.coordinator
        let accepted = await coordinator.requestCollectionOpen(collectionId: item.id).value
        XCTAssertFalse(accepted)
        XCTAssertNil(coordinator.playerConfig)
        XCTAssertNotNil(coordinator.collectionPreparation.errorMessage)
        XCTAssertEqual(fixture.recorder.hapticCount, 0)
        let failed = await store.metrics()
        XCTAssertTrue(failed.preparedUpdates.isEmpty)
        await assertNoOpeningWrites(to: store)

        coordinator.collectionPreparation.retry()
        await assertPlayerReady(coordinator)
        let config = try XCTUnwrap(coordinator.playerConfig)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(config.start, .start)
        XCTAssertEqual(config.initialToken.id, "0")
        XCTAssertNil(coordinator.collectionPreparation.errorMessage)
        await assertNoOpeningWrites(to: store)
        coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let shown = await store.metrics()
        XCTAssertEqual(shown.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testManifestFailureDoesNotSaveProgressAndRetryPreservesSavedPosition() async throws {
        let item = try firstCollectionItem()
        let progress = makeProgress(collectionId: item.id, tokenIndex: 4)
        let store = CoordinatorProgressStore(progressByCollectionId: [item.id: progress])
        let retryPreparation = CoordinatorValueQueue<Void>()
        var attempts = 0
        let fixture = try makeFixture(store: store, prepareCollection: { _, failed in
            XCTAssertNil(failed)
            attempts += 1
            if attempts == 1 { throw URLError(.notConnectedToInternet) }
            await retryPreparation.next()
            return nil
        })

        let openTask = fixture.coordinator.requestResumeViewing(progress)
        let destination = try XCTUnwrap(fixture.coordinator.openingDestination)
        XCTAssertEqual(destination.initialTokenIndex, progress.tokenIndex)
        let didOpen = await openTask.value
        XCTAssertFalse(didOpen)
        XCTAssertEqual(fixture.coordinator.openingDestination?.id, destination.id)
        XCTAssertNotNil(fixture.coordinator.collectionPreparation.errorMessage)
        XCTAssertNil(fixture.coordinator.playerConfig)
        let failedMetrics = await store.metrics()
        XCTAssertTrue(failedMetrics.preparedUpdates.isEmpty)
        XCTAssertTrue(failedMetrics.appliedUpdates.isEmpty)

        fixture.coordinator.collectionPreparation.retry()
        await assertWaiterCount(1, in: retryPreparation)
        XCTAssertEqual(fixture.coordinator.openingDestination?.id, destination.id)
        XCTAssertNil(fixture.coordinator.collectionPreparation.errorMessage)
        await retryPreparation.send(())
        await assertPlayerReady(fixture.coordinator)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, item.id)
        XCTAssertEqual(fixture.coordinator.playerConfig?.start, .resume(progress))
        XCTAssertEqual(fixture.coordinator.playerConfig?.initialToken.tokenIndex, progress.tokenIndex)
    }

    func testRetryResumesProgressUpdatedWhileManifestIsLoading() async throws {
        let item = try firstCollectionItem()
        let original = makeProgress(collectionId: item.id, tokenIndex: 2)
        let latest = makeProgress(collectionId: item.id, tokenIndex: 6)
        let store = CoordinatorProgressStore(progressByCollectionId: [item.id: original])
        let retry = CoordinatorValueQueue<Void>()
        var attempts = 0
        let fixture = try makeFixture(store: store, prepareCollection: { _, _ in
            attempts += 1
            if attempts == 1 { throw URLError(.notConnectedToInternet) }
            await retry.next()
            return nil
        })

        let opened = await fixture.coordinator.requestResumeViewing(original).value
        XCTAssertFalse(opened)
        fixture.coordinator.collectionPreparation.retry()
        await assertWaiterCount(1, in: retry)
        await store.setProgress(latest)
        await retry.send(())
        await assertPlayerReady(fixture.coordinator)
        await assertNoOpeningWrites(to: store)

        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertEqual(config.start, .resume(latest))
        XCTAssertEqual(config.initialToken.tokenIndex, latest.tokenIndex)
        fixture.coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testCancelledManifestPreparationNeverPresentsOrSaves() async throws {
        let item = try firstCollectionItem()
        let delayed = try CollectionTokenFixtures.preparedCollection(collectionId: item.id)
        let preparations = CoordinatorValueQueue<PreparedCollection>()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store, prepareCollection: { _, _ in
            await preparations.next()
        })
        let task = fixture.coordinator.requestCollectionOpen(collectionId: item.id)
        await assertWaiterCount(1, in: preparations)

        fixture.coordinator.cancel()
        await preparations.send(delayed)
        let didOpen = await task.value
        await PlayerPersistenceUpdates.flush()

        XCTAssertFalse(didOpen)
        XCTAssertFalse(fixture.coordinator.collectionPreparation.isLoading)
        XCTAssertNil(fixture.coordinator.collectionPreparation.errorMessage)
        XCTAssertNil(fixture.coordinator.playerConfig)
        let metrics = await store.metrics()
        XCTAssertTrue(metrics.preparedUpdates.isEmpty)
        XCTAssertTrue(metrics.appliedUpdates.isEmpty)
    }

    func testSupersededManifestCompletionCannotReplaceNewSelection() async throws {
        let items = try firstCollectionItems(count: 2)
        let delayed = try CollectionTokenFixtures.preparedCollection(collectionId: items[0].id)
        let preparations = CoordinatorValueQueue<PreparedCollection>()
        let fixture = try makeFixture(store: CoordinatorProgressStore(), prepareCollection: { id, _ in
            guard id == items[0].id else { return nil }
            return await preparations.next()
        })
        let firstTask = fixture.coordinator.requestCollectionOpen(collectionId: items[0].id)
        await assertWaiterCount(1, in: preparations)
        let secondResult = await fixture.coordinator.requestCollectionOpen(collectionId: items[1].id).value
        await preparations.send(delayed)
        let firstResult = await firstTask.value

        XCTAssertFalse(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, items[1].id)
        XCTAssertEqual(fixture.recorder.hapticCount, 1)
        XCTAssertNil(fixture.coordinator.collectionPreparation.errorMessage)
    }

    func testWidgetRetryKeepsTokenAndDefersInsertionUntilManifestIsReady() async throws {
        let item = try firstCollectionItem()
        let insertion = try await makeWidgetInsertion(collectionId: item.id)
        let preparations = CoordinatorValueQueue<Void>()
        let store = CoordinatorProgressStore()
        var attempts = 0
        let fixture = try makeFixture(
            store: store,
            widgetTokenInsertion: insertion,
            prepareCollection: { _, _ in
                attempts += 1
                if attempts == 1 { throw URLError(.notConnectedToInternet) }
                await preparations.next()
                return nil
            }
        )
        await fixture.coordinator.refreshViewingProgress(id: 0)
        let url = try widgetURL(collectionId: item.id, tokenId: insertion.insertedToken.id)
        prepareWidgetLaunch(url, fixture: fixture)
        let task = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await task.value

        XCTAssertTrue(fixture.recorder.widgetRequests.isEmpty)
        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        fixture.coordinator.collectionPreparation.retry()
        await assertWaiterCount(1, in: preparations)
        XCTAssertTrue(fixture.recorder.widgetRequests.isEmpty)
        await preparations.send(())
        await assertPlayerReady(fixture.coordinator)
        await assertNoOpeningWrites(to: store)
        XCTAssertEqual(fixture.recorder.widgetRequests.first?.tokenId, insertion.insertedToken.id)
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertEqual(config.widgetTokenInsertion, insertion)
        fixture.coordinator.didPresentPlayer(config)
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertEqual(metrics.savedProgresses.map(\.position), [insertion.anchorProgress])
        XCTAssertEqual(metrics.appliedUpdates.map(\.collectionId), [item.id])
    }

    func testSelectingCollectionUnstagesSupersededWidgetDownloadImmediately() async throws {
        let items = try firstCollectionItems(count: 2)
        let delayed = try CollectionTokenFixtures.preparedCollection(collectionId: items[0].id)
        let preparations = CoordinatorValueQueue<PreparedCollection>()
        let fixture = try makeFixture(store: CoordinatorProgressStore(), prepareCollection: { id, _ in
            guard id == items[0].id else { return nil }
            return await preparations.next()
        })
        await fixture.coordinator.refreshViewingProgress(id: 0)
        let url = try widgetURL(collectionId: items[0].id, tokenId: "widget-token")
        prepareWidgetLaunch(url, fixture: fixture)
        let firstTask = try XCTUnwrap(fixture.coordinator.handleOpenURL(url))
        await assertWaiterCount(1, in: preparations)
        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)

        let didOpen = await fixture.coordinator.requestCollectionOpen(collectionId: items[1].id).value
        XCTAssertTrue(didOpen)
        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)
        XCTAssertFalse(fixture.widgetState.isPreparingWidgetPlayerPresentation)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, items[1].id)

        await preparations.send(delayed)
        await firstTask.value
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, items[1].id)
        XCTAssertTrue(fixture.recorder.widgetRequests.isEmpty)
    }

    private func makeNavigationCoordinator() -> MobileCollectionsNavigationView<Color>.Coordinator {
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            installDownloadableMediaWindow: { _, _ in }
        ))
        return .init(startPlaybackSession: registry.startSession(playback:))
    }

    func testOpeningGridMatchesFirstBrowserPlaceholders() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let destination = CollectionOpeningDestination(collectionId: item.id)
        let root = UIHostingController(rootView: Color.black)
        let navigation = PlayerNavigationController(rootViewController: root)
        let coordinator = makeNavigationCoordinator()
        coordinator.attach(navigationController: navigation, rootViewController: root)
        let didShowOpening = expectation(description: "Opening grid appeared")
        let observer = CoordinatorNavigationObserver(forwardingTo: coordinator, didShowOpening: didShowOpening)
        navigation.delegate = observer
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigation
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            withExtendedLifetime(observer) {
                coordinator.invalidate()
                window.isHidden = true
            }
        }
        let didShowBrowser = expectation(description: "Collection browser appeared")
        let preparation = CollectionPreparationState()
        func present(_ playback: PlayerPlaybackSession?) {
            coordinator.update(
                playback: playback,
                openingDestination: destination,
                collectionPreparation: preparation,
                onDismissOpeningDestination: { _ in },
                presentationTransition: playback == nil ? .animated : .instant,
                onWillDismissPlayer: { nil },
                onDidPresentPlayer: { _ in didShowBrowser.fulfill() },
                onDismissPlayer: { _ in }
            )
            window.layoutIfNeeded()
        }

        present(nil)
        await fulfillment(of: [didShowOpening], timeout: 2)
        let opening = try XCTUnwrap(navigation.topViewController as? UIHostingController<CollectionOpeningView>)
        let frames = opening.rootView.destination.placeholderFrames(
            viewportSize: opening.view.bounds.size,
            displayScale: opening.traitCollection.displayScale,
            topContentInset: opening.rootView.topContentInset,
            bottomContentInset: opening.rootView.bottomContentInset
        )
        XCTAssertFalse(frames.isEmpty)

        try preparePlaybackFixture(item.id)
        present(PlayerPlaybackSession(config: try await .fixture(collectionId: item.id), tracker: CoordinatorProgressStore()))
        let browser = try XCTUnwrap(
            navigation.topViewController?.children.first as? VerticalCollectionBrowserViewController
        )
        let grid = try XCTUnwrap(browser.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let tolerance = 1 / grid.traitCollection.displayScale
        for (index, expected) in frames.enumerated() {
            let cell = try XCTUnwrap(
                grid.cellForItem(at: IndexPath(item: index, section: 0)) as? MobilePlayerCollectionBrowserCell
            )
            XCTAssertNil(cell.descriptor)
            let placeholder = try XCTUnwrap(
                cell.contentView.subviews.compactMap { $0 as? PlayerMediaPlaceholderView }.first
            )
            let shape = try XCTUnwrap(placeholder.layer.sublayers?.first)
            let frame = placeholder.convert(shape.frame, to: window)
            let expectedX = grid.effectiveUserInterfaceLayoutDirection == .rightToLeft
                ? grid.bounds.width - expected.maxX : expected.minX
            XCTAssertEqual(frame.minX, expectedX, accuracy: tolerance)
            XCTAssertEqual(frame.minY, expected.minY, accuracy: tolerance)
            XCTAssertEqual(frame.width, expected.width, accuracy: tolerance)
            XCTAssertEqual(frame.height, expected.height, accuracy: tolerance)
        }
        await fulfillment(of: [didShowBrowser], timeout: 2)
    }

    func testNavigationPushesLoadingDestinationAndBackCancelsPreparation() async throws {
        let item = try firstCollectionItem()
        let delayed = try CollectionTokenFixtures.preparedCollection(collectionId: item.id)
        let preparations = CoordinatorValueQueue<PreparedCollection>()
        let fixture = try makeFixture(store: CoordinatorProgressStore(), prepareCollection: { _, _ in
            await preparations.next()
        })
        let task = fixture.coordinator.requestCollectionOpen(collectionId: item.id, transition: .instant)
        let destination = try XCTUnwrap(fixture.coordinator.openingDestination)
        let root = UIHostingController(rootView: Color.black)
        let navigation = PlayerNavigationController(rootViewController: root)
        let navigationCoordinator = makeNavigationCoordinator()
        navigationCoordinator.attach(navigationController: navigation, rootViewController: root)
        let didShowOpening = expectation(description: "Loading destination finished appearing")
        let navigationObserver = CoordinatorNavigationObserver(
            forwardingTo: navigationCoordinator,
            didShowOpening: didShowOpening
        )
        navigation.delegate = navigationObserver
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigation
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            withExtendedLifetime(navigationObserver) {
                navigationCoordinator.invalidate()
                window.isHidden = true
            }
        }
        navigationCoordinator.update(
            playback: fixture.coordinator.playback,
            openingDestination: destination,
            collectionPreparation: fixture.coordinator.collectionPreparation,
            onDismissOpeningDestination: fixture.coordinator.dismissOpeningDestination,
            presentationTransition: .instant,
            onWillDismissPlayer: fixture.coordinator.resolutionForPendingPresentationRequest,
            onDidPresentPlayer: fixture.coordinator.didPresentPlayer,
            onDismissPlayer: fixture.coordinator.dismissPlayer
        )

        XCTAssertEqual(navigation.viewControllers.count, 2)
        XCTAssertNil(navigation.topViewController?.navigationItem.title)
        XCTAssertTrue(navigation.topViewController is UIHostingController<CollectionOpeningView>)
        let moreButton = navigation.topViewController?.navigationItem.rightBarButtonItem
        XCTAssertEqual(moreButton?.accessibilityLabel, Strings.more)
        XCTAssertEqual(moreButton?.isHidden, false)
        XCTAssertNotNil(moreButton?.image)
        XCTAssertNotNil(moreButton?.menu)
        XCTAssertNil(fixture.coordinator.playerConfig)
        await fulfillment(of: [didShowOpening], timeout: 2)
        await assertWaiterCount(1, in: preparations)
        XCTAssertTrue(navigation.topViewController?.navigationItem.rightBarButtonItem === moreButton)

        navigation.popToRootViewController(animated: false)
        let dismissalDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fixture.coordinator.openingDestination != nil, ContinuousClock.now < dismissalDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertNil(fixture.coordinator.openingDestination)
        await preparations.send(delayed)
        let didOpen = await task.value
        XCTAssertFalse(didOpen)
        XCTAssertEqual(navigation.viewControllers.count, 1)
        XCTAssertNil(fixture.coordinator.playerConfig)
    }

    func testNavigationCompletedBackDoesNotDiscardNewReadyDestination() async throws {
        let items = try firstCollectionItems(count: 2)
        let delayed = try CollectionTokenFixtures.preparedCollection(collectionId: items[0].id)
        let preparations = CoordinatorValueQueue<PreparedCollection>()
        let fixture = try makeFixture(store: CoordinatorProgressStore(), prepareCollection: { id, _ in
            guard id == items[0].id else { return nil }
            return await preparations.next()
        })
        let firstTask = fixture.coordinator.requestCollectionOpen(collectionId: items[0].id, transition: .instant)
        let root = UIHostingController(rootView: Color.black)
        let navigation = PlayerNavigationController(rootViewController: root)
        let navigationCoordinator = makeNavigationCoordinator()
        navigationCoordinator.attach(navigationController: navigation, rootViewController: root)
        navigation.delegate = navigationCoordinator
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigation
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            navigationCoordinator.invalidate()
            window.isHidden = true
        }
        func synchronize(_ transition: PlayerPresentationTransition) {
            navigationCoordinator.update(
                playback: fixture.coordinator.playback,
                openingDestination: fixture.coordinator.openingDestination,
                collectionPreparation: fixture.coordinator.collectionPreparation,
                onDismissOpeningDestination: fixture.coordinator.dismissOpeningDestination,
                presentationTransition: transition,
                onWillDismissPlayer: fixture.coordinator.resolutionForPendingPresentationRequest,
                onDidPresentPlayer: fixture.coordinator.didPresentPlayer,
                onDismissPlayer: fixture.coordinator.dismissPlayer
            )
        }
        synchronize(.instant)
        XCTAssertTrue(navigation.topViewController is UIHostingController<CollectionOpeningView>)
        await assertWaiterCount(1, in: preparations)
        let backResolution = try XCTUnwrap(fixture.coordinator.resolutionForPendingPresentationRequest())
        let secondDidOpen = await fixture.coordinator.requestCollectionOpen(collectionId: items[1].id).value
        XCTAssertTrue(secondDidOpen)
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        synchronize(.animated)
        navigation.delegate = nil
        navigation.setViewControllers([root], animated: false)
        navigation.delegate = navigationCoordinator
        backResolution(true)
        navigationCoordinator.navigationController(navigation, didShow: root, animated: false)
        await preparations.send(delayed)
        _ = await firstTask.value

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while navigation.viewControllers.count == 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(fixture.coordinator.playerConfig?.id, config.id)
        XCTAssertGreaterThan(navigation.viewControllers.count, 1)
        XCTAssertFalse(navigation.topViewController is UIHostingController<CollectionOpeningView>)
    }

    func testDestinationOpensBeforePersistenceFlushAndSavedPositionLookup() async throws {
        let item = try firstCollectionItem()
        let flushes = CoordinatorValueQueue<Void>()
        let progressResults = CoordinatorValueQueue<PlayerViewingProgress?>()
        let store = CoordinatorProgressStore(progressQueue: progressResults)
        let fixture = try makeFixture(store: store, flushQueue: flushes)
        let task = fixture.coordinator.requestCollectionOpen(collectionId: item.id)
        let destination = try XCTUnwrap(fixture.coordinator.openingDestination)

        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)
        XCTAssertNil(fixture.coordinator.playerConfig)
        await assertWaiterCount(1, in: flushes)
        XCTAssertEqual(fixture.coordinator.openingDestination?.id, destination.id)
        XCTAssertEqual(fixture.recorder.hapticCount, 0)
        await flushes.send(())
        await assertWaiterCount(1, in: progressResults)
        XCTAssertEqual(fixture.coordinator.openingDestination?.id, destination.id)
        XCTAssertEqual(fixture.recorder.hapticCount, 0)

        fixture.coordinator.dismissOpeningDestination(destination)
        await progressResults.send(nil)
        let didOpen = await task.value
        XCTAssertFalse(didOpen)
        XCTAssertNil(fixture.coordinator.openingDestination)
        XCTAssertNil(fixture.coordinator.playerConfig)
        let metrics = await store.metrics()
        XCTAssertTrue(metrics.preparedUpdates.isEmpty)
        XCTAssertTrue(metrics.appliedUpdates.isEmpty)
    }

    func testDismissedSupersededDestinationCannotCancelNewSelection() async throws {
        let items = try firstCollectionItems(count: 2)
        let firstCollection = try CollectionTokenFixtures.preparedCollection(collectionId: items[0].id)
        let secondCollection = try CollectionTokenFixtures.preparedCollection(collectionId: items[1].id)
        let preparations = CoordinatorValueQueue<PreparedCollection>()
        let fixture = try makeFixture(store: CoordinatorProgressStore(), prepareCollection: { _, _ in
            await preparations.next()
        })
        let first = fixture.coordinator.requestCollectionOpen(collectionId: items[0].id)
        let oldDestination = try XCTUnwrap(fixture.coordinator.openingDestination)
        await assertWaiterCount(1, in: preparations)
        let second = fixture.coordinator.requestCollectionOpen(collectionId: items[1].id)
        let newDestination = try XCTUnwrap(fixture.coordinator.openingDestination)
        let invalidSelection = await fixture.coordinator.requestCollectionOpen(collectionId: "missing").value
        XCTAssertFalse(invalidSelection)
        XCTAssertEqual(fixture.coordinator.openingDestination?.id, newDestination.id)
        fixture.coordinator.dismissOpeningDestination(oldDestination)
        XCTAssertEqual(fixture.coordinator.openingDestination?.id, newDestination.id)
        await assertWaiterCount(2, in: preparations)
        await preparations.send(firstCollection)
        await preparations.send(secondCollection)
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertFalse(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(fixture.coordinator.playerConfig?.collectionId, items[1].id)
        XCTAssertTrue(fixture.coordinator.playerConfig?.source.preparedCollection === secondCollection)
    }

    func testBackAfterPreparationBeforeShellReplacementDiscardsReadyPlayer() async throws {
        let item = try firstCollectionItem()
        let store = CoordinatorProgressStore()
        let fixture = try makeFixture(store: store)
        let task = fixture.coordinator.requestCollectionOpen(collectionId: item.id)
        let destination = try XCTUnwrap(fixture.coordinator.openingDestination)
        let didOpen = await task.value
        XCTAssertTrue(didOpen)
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)

        fixture.coordinator.dismissOpeningDestination(destination)
        fixture.coordinator.didPresentPlayer(config)

        XCTAssertNil(fixture.coordinator.openingDestination)
        XCTAssertNil(fixture.coordinator.playerConfig)
        await assertNoOpeningWrites(to: store)
    }

    func testDelayedReadyUpdateCannotReopenDismissedLoadingDestination() async throws {
        for completesDismissalBeforeUpdate in [false, true] {
            let item = try firstCollectionItem()
            let preparations = CoordinatorValueQueue<Void>()
            let store = CoordinatorProgressStore()
            let fixture = try makeFixture(store: store, prepareCollection: { _, _ in
                await preparations.next()
                return nil
            })
            let task = fixture.coordinator.requestCollectionOpen(collectionId: item.id, transition: .instant)
            let root = UIHostingController(rootView: Color.black)
            let navigation = PlayerNavigationController(rootViewController: root)
            let navigationCoordinator = makeNavigationCoordinator()
            navigationCoordinator.attach(navigationController: navigation, rootViewController: root)
            navigation.delegate = navigationCoordinator
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive })
            let window = UIWindow(windowScene: scene)
            window.rootViewController = navigation
            window.isHidden = false
            window.layoutIfNeeded()
            defer {
                navigationCoordinator.invalidate()
                window.isHidden = true
            }
            func synchronize() {
                navigationCoordinator.update(
                    playback: fixture.coordinator.playback,
                    openingDestination: fixture.coordinator.openingDestination,
                    collectionPreparation: fixture.coordinator.collectionPreparation,
                    onDismissOpeningDestination: fixture.coordinator.dismissOpeningDestination,
                    presentationTransition: .instant,
                    onWillDismissPlayer: fixture.coordinator.resolutionForPendingPresentationRequest,
                    onDidPresentPlayer: fixture.coordinator.didPresentPlayer,
                    onDismissPlayer: fixture.coordinator.dismissPlayer
                )
            }
            synchronize()
            XCTAssertTrue(navigation.topViewController is UIHostingController<CollectionOpeningView>)
            await assertWaiterCount(1, in: preparations)
            await preparations.send(())
            let didOpen = await task.value
            XCTAssertTrue(didOpen)
            XCTAssertNotNil(fixture.coordinator.playerConfig)
            XCTAssertTrue(navigation.topViewController is UIHostingController<CollectionOpeningView>)

            navigation.popToRootViewController(animated: false)
            XCTAssertTrue(navigation.topViewController === root)
            if completesDismissalBeforeUpdate {
                navigationCoordinator.navigationController(navigation, didShow: root, animated: false)
            }
            synchronize()
            XCTAssertTrue(navigation.topViewController === root)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while fixture.coordinator.playerConfig != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertTrue(navigation.topViewController === root)
            XCTAssertNil(fixture.coordinator.playerConfig)
            XCTAssertNil(fixture.coordinator.openingDestination)
            await assertNoOpeningWrites(to: store)
        }
    }

#if DEBUG
    func testColdManifestDestinationDoesNotConstructPlayerUntilCanonicalTokensAreInstalled() async throws {
        let fidenza = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let item = try XCTUnwrap(CollectionCatalog.allItems.first { $0.id == fidenza.id })
        let data = try Data(contentsOf: XCTUnwrap(CollectionTokenFixtures.url(collectionId: item.id)))
        let tokens = try CollectionTokens(data: data)
        let tokenIndex = 4
        let token = tokens.items[tokenIndex]
        let progress = PlayerViewingProgress(
            collectionId: item.id,
            collectionName: item.name,
            tokenId: token.id,
            tokenIndex: tokenIndex,
            tokenCount: tokens.items.count,
            updatedAt: Date()
        )
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
        let downloads = CoordinatorValueQueue<Void>()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PersistentCollectionTokenCache(rootURL: directory, transport: { _ in
            await downloads.next()
            return (data, 200)
        })
        let flushes = CoordinatorValueQueue<Void>()
        let fixture = try makeFixture(
            store: CoordinatorProgressStore(progressByCollectionId: [item.id: progress]),
            flushQueue: flushes,
            collectionItems: [item],
            prepareCollection: { id, repair in
                let prepared = try await CollectionCatalog.prepareCollection(collectionId: id, repair: repair, cache: cache)
                return try XCTUnwrap(prepared)
            }
        )
        let task = fixture.coordinator.requestResumeViewing(progress)
        XCTAssertEqual(fixture.coordinator.openingDestination?.collectionId, item.id)
        XCTAssertTrue(fixture.coordinator.isReadyToRevealNavigation)
        await assertWaiterCount(1, in: downloads)
        XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: tokenIndex))
        XCTAssertNil(fixture.coordinator.playerConfig)
        XCTAssertEqual(fixture.recorder.hapticCount, 0)

        await downloads.send(())
        await assertWaiterCount(1, in: flushes)
        weak var prepared = SuggestedItemsService.preparedCollection(id: item.id)
        XCTAssertEqual(
            CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: tokenIndex)?.id,
            token.id
        )
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        await flushes.send(())
        let didOpen = await task.value
        XCTAssertTrue(didOpen)
        let config = try XCTUnwrap(fixture.coordinator.playerConfig)
        XCTAssertEqual(config.start, .resume(progress))
        XCTAssertEqual(config.initialToken.id, token.id)
        XCTAssertEqual(config.initialToken.tokenIndex, tokenIndex)
        XCTAssertNotNil(prepared)
        XCTAssertTrue(config.source.preparedCollection === prepared)
    }
#endif

    private func presentPlayer(_ config: PlayerPlaybackConfiguration, in coordinator: MobileCollectionsSessionCoordinator) async {
        let finished = expectation(description: "Opening destination cleared")
        withObservationTracking {
            _ = coordinator.openingDestination
        } onChange: {
            finished.fulfill()
        }
        coordinator.didPresentPlayer(config)
        await fulfillment(of: [finished], timeout: 2)
    }

    private func assertNoOpeningWrites(
        to store: CoordinatorProgressStore,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await PlayerPersistenceUpdates.flush()
        let metrics = await store.metrics()
        XCTAssertTrue(metrics.appliedUpdates.isEmpty, file: file, line: line)
        XCTAssertTrue(metrics.savedProgresses.isEmpty, file: file, line: line)
    }

    private func assertPlayerReady(
        _ coordinator: MobileCollectionsSessionCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if coordinator.playerConfig != nil { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Expected player configuration", file: file, line: line)
    }

    private func makeFixture(
        store: CoordinatorProgressStore,
        widgetTokenInsertion: PlayerWidgetTokenInsertion? = nil,
        prewarmCollectionIds: [String] = ["prewarm"],
        flushQueue: CoordinatorValueQueue<Void>? = nil,
        collectionItems: [CollectionCatalogItem]? = nil,
        prepareCollection: @escaping @MainActor (String, CollectionCatalog.Repair?) async throws -> PreparedCollection? = { _, _ in nil }
    ) throws -> CoordinatorFixture {
        let items = try collectionItems ?? firstCollectionItems(count: 2)
        let widgetState = WidgetLaunchPresentationState()
        let recorder = CoordinatorRecorder()
        let visibleCollectionIds = Set(items.map(\.id))
        let dependencies = MobileCollectionsSessionCoordinator.Dependencies(
            opening: .init(
                progressStore: store,
                flushPersistenceUpdates: {
                    recorder.flushCount += 1
                    if let flushQueue {
                        await flushQueue.next()
                    }
                },
                prepareCollection: { id, repair in
                    if let prepared = try await prepareCollection(id, repair) { return prepared }
                    guard !Task.isCancelled, !TokenGenerator.isRangedNativeCollection(id) else { return nil }
                    return try self.prepareCollectionFixture(id)
                },
                makeWidgetTokenInsertion: { source, tokenId, progress in
                    recorder.widgetRequests.append(
                        CoordinatorWidgetRequest(
                            collectionId: source.id,
                            tokenId: tokenId,
                            progress: progress
                        )
                    )
                    return widgetTokenInsertion
                }
            ),
            canOpenCollection: { visibleCollectionIds.contains($0) },
            schedulePlayerPrewarm: { progress, collectionIds in
                recorder.prewarmRequests.append(
                    CoordinatorPrewarmRequest(
                        progress: progress,
                        collectionIds: collectionIds
                    )
                )
            },
            emitSelectionHaptic: {
                recorder.hapticCount += 1
            }
        )
        let coordinator = MobileCollectionsSessionCoordinator(
            collectionItems: items,
            widgetLaunchPresentationState: widgetState,
            dependencies: dependencies,
            initialCollectionIdsForPrewarm: { prewarmCollectionIds }
        )
        return CoordinatorFixture(
            coordinator: coordinator,
            widgetState: widgetState,
            recorder: recorder,
            dependencies: dependencies
        )
    }

    private func firstCollectionItem() throws -> CollectionCatalogItem {
        try XCTUnwrap(CollectionCatalog.allItems.first)
    }

    private func firstCollectionItems(count: Int) throws -> [CollectionCatalogItem] {
        let items = Array(CollectionCatalog.allItems.prefix(count))
        guard items.count == count else {
            throw XCTSkip("The mobile catalog does not contain enough collections")
        }
        return items
    }

    private func makeProgress(
        collectionId: String,
        tokenIndex: Int
    ) -> PlayerViewingProgress {
        PlayerViewingProgress(
            collectionId: collectionId,
            collectionName: "Collection \(collectionId)",
            tokenId: "token-\(tokenIndex)",
            tokenIndex: tokenIndex,
            tokenCount: 10,
            updatedAt: Date(timeIntervalSince1970: TimeInterval(tokenIndex + 1))
        )
    }

    private func makeSnapshot(
        _ progresses: [PlayerViewingProgress]
    ) -> PlayerViewingProgressSnapshot {
        PlayerViewingProgressSnapshot(
            progressByCollectionId: Dictionary(
                uniqueKeysWithValues: progresses.map { ($0.collectionId, $0) }
            ),
            percentagesByCollectionId: Dictionary(
                uniqueKeysWithValues: progresses.map {
                    ($0.collectionId, $0.percent)
                }
            ),
            viewedToEndCollectionIds: Set(
                progresses.filter(\.hasBeenViewedToEnd).map(\.collectionId)
            ),
            recentContinueViewingProgresses: progresses
        )
    }

    private func makeWidgetInsertion(collectionId: String) async throws -> PlayerWidgetTokenInsertion {
        try preparePlaybackFixture(collectionId)
        let source = CollectionCatalog.Source(id: collectionId)
        let token = try XCTUnwrap(source.generateToken(at: 3))
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            source: source, widgetTokenId: token.id, progress: makeProgress(collectionId: collectionId, tokenIndex: 2)
        )
        return try XCTUnwrap(candidate)
    }

    private func widgetURL(
        collectionId: String,
        tokenId: String? = nil
    ) throws -> URL {
        try XCTUnwrap(
            WidgetDeepLink.collection(id: collectionId, tokenId: tokenId).url
        )
    }

    private func prepareWidgetLaunch(
        _ url: URL,
        fixture: CoordinatorFixture
    ) {
        fixture.widgetState.prepareForIncomingURLs(
            [url],
            isApplicationLaunch: true,
            isSupportedCollection: { _ in true }
        )
    }

    private func assertWaiterCount<Value: Sendable>(
        _ expectedCount: Int,
        in queue: CoordinatorValueQueue<Value>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if await queue.waiterCount == expectedCount {
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let actualCount = await queue.waiterCount
        XCTFail(
            "Expected \(expectedCount) waiters, found \(actualCount)",
            file: file,
            line: line
        )
    }
}

@MainActor
private final class CoordinatorNavigationObserver: NSObject, UINavigationControllerDelegate {
    private let delegate: any UINavigationControllerDelegate
    private var didShowOpening: XCTestExpectation?

    init(forwardingTo delegate: any UINavigationControllerDelegate, didShowOpening: XCTestExpectation) {
        self.delegate = delegate
        self.didShowOpening = didShowOpening
    }

    func navigationController(
        _ navigationController: UINavigationController,
        willShow viewController: UIViewController,
        animated: Bool
    ) {
        delegate.navigationController?(navigationController, willShow: viewController, animated: animated)
    }

    func navigationController(
        _ navigationController: UINavigationController,
        didShow viewController: UIViewController,
        animated: Bool
    ) {
        delegate.navigationController?(navigationController, didShow: viewController, animated: animated)
        if viewController is UIHostingController<CollectionOpeningView> {
            didShowOpening?.fulfill()
            didShowOpening = nil
        }
    }
}

private struct CoordinatorFixture {
    let coordinator: MobileCollectionsSessionCoordinator
    let widgetState: WidgetLaunchPresentationState
    let recorder: CoordinatorRecorder
    let dependencies: MobileCollectionsSessionCoordinator.Dependencies
}

@MainActor
private final class CoordinatorRecorder {
    var flushCount = 0
    var hapticCount = 0
    var prewarmRequests = [CoordinatorPrewarmRequest]()
    var widgetRequests = [CoordinatorWidgetRequest]()
}

private struct CoordinatorPrewarmRequest: Equatable {
    let progress: PlayerViewingProgress?
    let collectionIds: [String]
}

private struct CoordinatorWidgetRequest: Equatable {
    let collectionId: String
    let tokenId: String
    let progress: PlayerViewingProgress?
}

private actor CoordinatorProgressStore: CollectionProgressStoring, PlayerViewingSessionTracking {
    struct Metrics: Sendable {
        let requestedProgressCollectionIds: [String]
        let preparedUpdates: [PlayerContinueViewingUpdate]
        let savedProgresses: [PlayerViewingProgress]
        let appliedUpdates: [PlayerContinueViewingUpdate]
    }

    private var progressByCollectionId: [String: PlayerViewingProgress]
    private var snapshot: PlayerViewingProgressSnapshot
    private let snapshotQueue:
        CoordinatorValueQueue<PlayerViewingProgressSnapshot>?
    private let progressQueue: CoordinatorValueQueue<PlayerViewingProgress?>?
    private let allowsContinueViewingUpdate: Bool
    private var requestedProgressCollectionIds = [String]()
    private var preparedUpdates = [PlayerContinueViewingUpdate]()
    private var savedProgresses = [PlayerViewingProgress]()
    private var appliedUpdates = [PlayerContinueViewingUpdate]()

    init(
        progressByCollectionId: [String: PlayerViewingProgress] = [:],
        snapshot: PlayerViewingProgressSnapshot = .empty,
        snapshotQueue: CoordinatorValueQueue<PlayerViewingProgressSnapshot>? = nil,
        progressQueue: CoordinatorValueQueue<PlayerViewingProgress?>? = nil,
        allowsContinueViewingUpdate: Bool = true
    ) {
        self.progressByCollectionId = progressByCollectionId
        self.snapshot = snapshot
        self.snapshotQueue = snapshotQueue
        self.progressQueue = progressQueue
        self.allowsContinueViewingUpdate = allowsContinueViewingUpdate
    }

    func setProgress(_ progress: PlayerViewingProgress) {
        progressByCollectionId[progress.collectionId] = progress
    }

    func readProgress(collectionId: String) async -> PlayerViewingProgress? {
        requestedProgressCollectionIds.append(collectionId)
        if let progressQueue {
            return await progressQueue.next()
        }
        return progressByCollectionId[collectionId]
    }

    func progressSnapshot() async -> PlayerViewingProgressSnapshot {
        if let snapshotQueue {
            return await snapshotQueue.next()
        }
        return snapshot
    }

    nonisolated func makeViewingSessionTracker(for collectionId: String) -> any PlayerViewingSessionTracking { self }

    func prepareRestartUpdate(collectionId: String?) async -> PlayerContinueViewingUpdate? { nil }
    func beginRestart(update: PlayerContinueViewingUpdate?, firstTokenIndex: Int) async {}

    func markViewed(_ progress: PlayerViewingProgress) {
        guard allowsContinueViewingUpdate else { return }
        savedProgresses.append(progress)
        appliedUpdates.append(PlayerContinueViewingUpdate(
            collectionId: progress.collectionId, updatedAt: progress.updatedAt, isRemoved: progress.hasBeenViewedToEnd
        ))
    }

    func prepareWidgetOpening(collectionId: String) async -> PlayerWidgetOpening? {
        let progress = await readProgress(collectionId: collectionId)
        guard allowsContinueViewingUpdate else { return nil }
        let update = PlayerContinueViewingUpdate(
            collectionId: collectionId,
            updatedAt: Date(timeIntervalSince1970: 1),
            isRemoved: false
        )
        preparedUpdates.append(update)
        return PlayerWidgetOpening(progress: progress, update: update)
    }

    func applyOpening(_ opening: PlayerViewingOpening, position: PlayerViewingPosition) async -> PlayerViewingProgress? {
        guard allowsContinueViewingUpdate else { return nil }
        let progress = position.recorded(at: opening.update.updatedAt)
        markViewed(progress)
        return progress
    }

    func completeOpening(_ saved: PlayerViewingProgress) {
        guard !saved.hasBeenViewedToEnd, savedProgresses.last == saved else { return }
        markViewed(PlayerViewingProgress(
            collectionId: saved.collectionId, collectionName: saved.collectionName, tokenId: saved.tokenId,
            tokenIndex: saved.tokenIndex, tokenCount: saved.tokenCount, updatedAt: saved.updatedAt, hasViewedToEnd: true
        ))
    }

    func metrics() -> Metrics {
        Metrics(
            requestedProgressCollectionIds: requestedProgressCollectionIds,
            preparedUpdates: preparedUpdates,
            savedProgresses: savedProgresses,
            appliedUpdates: appliedUpdates
        )
    }
}

private actor CoordinatorValueQueue<Value: Sendable> {
    private var values = [Value]()
    private var waiters = [CheckedContinuation<Value, Never>]()

    var waiterCount: Int {
        waiters.count
    }

    func next() async -> Value {
        if !values.isEmpty {
            return values.removeFirst()
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func send(_ value: sending Value) {
        guard !waiters.isEmpty else {
            values.append(value)
            return
        }
        waiters.removeFirst().resume(returning: value)
    }
}
