import AppKit
import XCTest
import PlayerCatalog
@_spi(Testing) import PlayerSync
@testable import NFT_Player

#if DEBUG
nonisolated final class PlayerSessionPersistenceTests: XCTestCase {}

@MainActor
private final class OpeningWindow {
    let navigation = MacNavigationModel()
    let controller: MacNavigationContainerViewController
    let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 777, height: 593),
        styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false
    )

    init() {
        controller = MacNavigationContainerViewController(model: navigation)
        window.contentViewController = controller
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func startSlide(to player: PlayerModel) {
        let destination = CollectionOpeningDestination(
            collectionId: player.currentToken.fullCollectionId,
            opensToken: player.widgetTokenInsertion != nil
        )
        navigation.presentOpening(destination, transition: .slide)
        controller.apply(route: navigation.route, transition: .slide)
        navigation.present(playerModel: player)
        controller.apply(route: navigation.route, transition: .slide)
        XCTAssertTrue(controller.isNavigationTransitionInFlight)
        XCTAssertTrue(navigation.playerPresentationGate.isAwaitingPresentation)
    }

    func waitForSlide() async throws {
        try await Self.waitFor { !self.controller.isNavigationTransitionInFlight }
    }

    func waitForPresentation() async throws {
        try await Self.waitFor { !self.navigation.playerPresentationGate.isAwaitingPresentation }
        await PlayerPersistenceUpdates.flush()
    }

    static func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    func close() {
        navigation.handleMainWindowWillClose()
        if NSApp.isHidden { NSApp.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderOut(nil)
    }
}

@MainActor
extension PlayerSessionPersistenceTests {
    private func makeStore() throws -> (PlayerViewingProgressStore, String) {
        let suite = UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw CocoaError(.fileWriteUnknown)
        }
        addTeardownBlock {
            await PlayerPersistenceUpdates.flush()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        return (PlayerViewingProgressStore(userDefaults: defaults), suite)
    }

    private func open(
        _ intent: CollectionOpeningCoordinator.Intent,
        savedIndex: Int,
        withUnreadableHistory: Bool = false,
        evictWhileOpening: Bool = false,
        gate: PlayerPresentationRequestGate = .init(),
        present: @MainActor (PlayerModel) -> Void = { $0.playback.didPresent() }
    ) async throws -> (PlayerModel, PlayerViewingProgressStore) {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        let (store, suite) = try makeStore()
        addTeardownBlock {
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
        let original = try XCTUnwrap(UserDefaults(suiteName: suite)?.data(forKey: key))
        let opening = CollectionOpeningCoordinator(
            gate: gate,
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
        let player = try XCTUnwrap(model)
        await PlayerPersistenceUpdates.flush()
        XCTAssertEqual(UserDefaults(suiteName: suite)?.data(forKey: key), original)
        present(player)
        await PlayerPersistenceUpdates.flush()
        if withUnreadableHistory {
            XCTAssertEqual(UserDefaults(suiteName: suite)?.data(forKey: key), broken)
        }
        return (player, store)
    }

    func testCancelledOpeningIgnoresLatePresentation() async throws {
        for intent in [CollectionOpeningCoordinator.Intent.resume(), .shuffle, .widget(tokenId: "3")] {
            let gate = PlayerPresentationRequestGate()
            let (model, store) = try await open(intent, savedIndex: 2, gate: gate) { player in
                gate.cancel()
                player.playback.didPresent()
            }
            let snapshot = await store.progressSnapshot()
            let saved = try XCTUnwrap(snapshot.progress(collectionId: model.currentToken.fullCollectionId))
            XCTAssertEqual(saved.updatedAt, .distantPast)
            XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
        }
    }

    func testCancellingPreparationKeepsTheReadySessionOpening() async throws {
        let gate = PlayerPresentationRequestGate()
        let (_, store) = try await open(.widget(tokenId: "3"), savedIndex: 2, gate: gate) { player in
            gate.cancelPendingPreparation()
            player.playback.didPresent()
        }
        let snapshot = await store.progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses.map(\.tokenIndex), [2])
    }

    func testBackDuringOpeningSlideDiscardsReadyPlayerAndProgress() async throws {
        let fixture = OpeningWindow()
        defer { fixture.close() }
        let navigation = fixture.navigation

        let (player, store) = try await open(.resume(), savedIndex: 2, gate: navigation.playerPresentationGate) { player in
            fixture.startSlide(to: player)
            player.markViewed(player.currentProgress)
            navigation.goBack()
            XCTAssertEqual(navigation.route, .collections)
            XCTAssertNil(navigation.session)
        }

        try await fixture.waitForSlide()
        XCTAssertEqual(navigation.route, .collections)
        await PlayerPersistenceUpdates.flush()
        let snapshot = await store.progressSnapshot()
        XCTAssertEqual(snapshot.progress(collectionId: player.currentToken.fullCollectionId)?.updatedAt, .distantPast)
        XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
    }

    func testVisibleWindowConfirmsOpeningThroughAppKit() async throws {
        let fixture = OpeningWindow()
        defer { fixture.close() }
        let (player, store) = try await open(
            .resume(), savedIndex: 2, gate: fixture.navigation.playerPresentationGate, present: fixture.startSlide
        )
        try await fixture.waitForSlide()
        try await fixture.waitForPresentation()
        let saved = await store.progress(collectionId: player.currentToken.fullCollectionId)
        XCTAssertGreaterThan(try XCTUnwrap(saved).updatedAt, .distantPast)
        XCTAssertEqual(saved?.tokenIndex, 2)
    }

    func testHiddenWindowDefersOpeningUntilOrderedFront() async throws {
        try await checkDeferredOpening(hide: { $0.orderOut(nil) }, restore: { $0.orderFrontRegardless() })
    }

    func testMinimizedWindowDefersOpeningUntilRestored() async throws {
        try await checkDeferredOpening(hide: { $0.miniaturize(nil) }, restore: { $0.deminiaturize(nil) })
    }

    func testHiddenAppDefersOpeningUntilUnhidden() async throws {
        try await checkDeferredOpening(hide: { _ in NSApp.hide(nil) }, restore: { _ in NSApp.unhide(nil) })
    }

    func testMinimizingDuringPreparationKeepsTheWindowMinimized() async throws {
        try await checkVisibilityDuringPreparation(hide: { $0.miniaturize(nil) }, restore: { $0.deminiaturize(nil) })
    }

    func testHidingDuringPreparationKeepsTheAppHidden() async throws {
        try await checkVisibilityDuringPreparation(hide: { _ in NSApp.hide(nil) }, restore: { _ in NSApp.unhide(nil) })
    }

    private func checkVisibilityDuringPreparation(hide: (NSWindow) -> Void, restore: (NSWindow) -> Void) async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        let manifest = #"{"version":2,"count":256,"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#
        let prepared = try PreparedCollection(item: item, tokens: CollectionTokens(data: Data(manifest.utf8)))
        for widget in [false, true] {
            let navigation = MacNavigationModel()
            let (store, _) = try makeStore()
            let (pause, resume) = AsyncStream<Void>.makeStream()
            defer { resume.finish() }
            let navigator = Navigator(navigation: navigation, openingDependencies: .init(
                progressStore: store,
                flushPersistenceUpdates: { await PlayerPersistenceUpdates.flush() },
                prepareCollection: { _ in
                    for await _ in pause { break }
                    try Task.checkCancellation()
                    return prepared
                },
                makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
            ))
            let window = navigator.showMainWindow()
            defer {
                window.close()
                if NSApp.isHidden { NSApp.unhide(nil) }
            }
            window.orderOut(nil)
            if widget {
                navigator.requestWidgetPlayer(collectionId: item.id, tokenId: "3", ensureFrontAfterOpening: true) {}
            } else {
                navigator.requestPlayer(collectionId: item.id)
            }
            try await OpeningWindow.waitFor { window.isVisible && navigation.collectionPreparation.isLoading }
            XCTAssertNil(navigation.session)
            hide(window)
            try await OpeningWindow.waitFor { !window.isVisible }
            resume.finish()
            try await OpeningWindow.waitFor { navigation.session != nil }
            XCTAssertFalse(window.isVisible)
            XCTAssertTrue(navigation.playerPresentationGate.isAwaitingPresentation)
            await PlayerPersistenceUpdates.flush()
            let unseen = await store.progressSnapshot()
            XCTAssertEqual(unseen, .empty)

            restore(window)
            try await OpeningWindow.waitFor { window.isVisible && !navigation.playerPresentationGate.isAwaitingPresentation }
            await PlayerPersistenceUpdates.flush()
            let shown = await store.progressSnapshot()
            XCTAssertEqual(shown.recentContinueViewingProgresses.map(\.tokenIndex), [0])
            XCTAssertEqual(navigation.session?.playerModel.currentToken.id, widget ? "3" : "0")
        }
    }

    private func checkDeferredOpening(hide: (NSWindow) -> Void, restore: (NSWindow) -> Void) async throws {
        let fixture = OpeningWindow()
        defer { fixture.close() }
        let gate = fixture.navigation.playerPresentationGate
        let (player, store) = try await open(.widget(tokenId: "3"), savedIndex: 2, gate: gate) { player in
            fixture.startSlide(to: player)
            hide(fixture.window)
        }
        try await fixture.waitForSlide()
        XCTAssertFalse(fixture.window.isVisible)
        XCTAssertTrue(gate.isAwaitingPresentation)
        await PlayerPersistenceUpdates.flush()
        let id = player.currentToken.fullCollectionId
        let hidden = await store.progressSnapshot()
        XCTAssertEqual(hidden.progress(collectionId: id)?.updatedAt, .distantPast)
        XCTAssertTrue(hidden.recentContinueViewingProgresses.isEmpty)

        restore(fixture.window)
        try await fixture.waitForPresentation()
        XCTAssertTrue(fixture.window.isVisible)
        let restored = await store.progressSnapshot()
        XCTAssertEqual(restored.recentContinueViewingProgresses.map(\.tokenIndex), [2])
        XCTAssertGreaterThan(try XCTUnwrap(restored.progress(collectionId: id)).updatedAt, .distantPast)

        fixture.window.orderOut(nil)
        fixture.window.orderFrontRegardless()
        await PlayerPersistenceUpdates.flush()
        let reshown = await store.progressSnapshot()
        XCTAssertEqual(reshown, restored)
    }

    func testBackWhileHiddenDiscardsOpeningAndBufferedProgress() async throws {
        let fixture = OpeningWindow()
        defer { fixture.close() }
        let navigation = fixture.navigation
        let (player, store) = try await open(.resume(), savedIndex: 2, gate: navigation.playerPresentationGate) { player in
            fixture.startSlide(to: player)
            fixture.window.orderOut(nil)
        }
        try await fixture.waitForSlide()
        XCTAssertTrue(navigation.playerPresentationGate.isAwaitingPresentation)
        player.markViewed(player.currentProgress)
        navigation.goBack()
        fixture.window.makeKeyAndOrderFront(nil)
        fixture.controller.apply(route: navigation.route, transition: .none)
        XCTAssertEqual(navigation.route, .collections)
        await PlayerPersistenceUpdates.flush()
        let snapshot = await store.progressSnapshot()
        XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
        XCTAssertEqual(snapshot.progress(collectionId: player.currentToken.fullCollectionId)?.updatedAt, .distantPast)
    }

    func testWidgetReplacementDiscardsUnseenPlayerBeforeRestoringWindow() async throws {
        let navigation = MacNavigationModel.shared
        let navigator = Navigator.shared
        let gate = navigation.playerPresentationGate
        let replacementID = try XCTUnwrap(CollectionCatalog.allItems.first { $0.coverAssetName != "quantizer" }).id
        navigation.resetToCollections()
        let window = navigator.showMainWindow()
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        try await OpeningWindow.waitFor { navigation.commands != nil }
        let controller = try XCTUnwrap(navigation.commands as? MacNavigationContainerViewController)

        for minimize in [false, true] {
            controller.apply(route: navigation.route, transition: .none)
            let (player, store) = try await open(.resume(), savedIndex: 2, gate: gate) { player in
                let destination = CollectionOpeningDestination(collectionId: player.currentToken.fullCollectionId)
                navigation.presentOpening(destination, transition: .slide)
                controller.apply(route: navigation.route, transition: .slide)
                navigation.present(playerModel: player)
                controller.apply(route: navigation.route, transition: .slide)
                if minimize { window.miniaturize(nil) } else { window.orderOut(nil) }
            }
            try await OpeningWindow.waitFor { !controller.isNavigationTransitionInFlight && !window.isVisible }
            XCTAssertTrue(gate.isAwaitingPresentation)
            player.markViewed(player.currentProgress)
            let before = await store.progressSnapshot()
            let finished = expectation(description: "Replacement request finished")
            navigator.requestWidgetPlayer(collectionId: replacementID, tokenId: "1") { finished.fulfill() }
            XCTAssertEqual(navigation.openingDestination?.collectionId, replacementID)
            navigation.resetToCollections()
            await fulfillment(of: [finished], timeout: 5)
            try await OpeningWindow.waitFor { window.isVisible }
            await PlayerPersistenceUpdates.flush()
            let after = await store.progressSnapshot()
            XCTAssertEqual(after, before)
        }
    }

    func testBackAfterWidgetPresentationReturnsToBrowser() async throws {
        let navigation = MacNavigationModel()
        let (_, store) = try await open(.widget(tokenId: "3"), savedIndex: 2, gate: navigation.playerPresentationGate) {
            navigation.present(playerModel: $0)
            $0.playback.didPresent()
        }
        let session = try XCTUnwrap(navigation.session)
        XCTAssertEqual(navigation.route, .player(sessionId: session.id, mode: .onePerPage))
        navigation.goBack()
        XCTAssertEqual(navigation.route, .player(sessionId: session.id, mode: .collectionBrowser))
        let snapshot = await store.progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses.map(\.tokenIndex), [2])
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
