import AppKit
import os
import XCTest
import PlayerCatalog
import PlayerPlayback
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
                    await CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates()
                },
                prepareCollection: { id, _ in
                    try await CollectionCatalog.prepareCollection(collectionId: id, allowsDownloads: false)
                },
                makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
            )
        )
        var model: PlayerModel?
        let accepted = await opening.open(
            collectionId: item.id, intent: intent, preparation: CollectionPreparationState(),
            present: { model = PlayerModel(playback: $0) }
        )
        XCTAssertTrue(accepted)
        let player = try XCTUnwrap(model)
        await PlayerPersistenceUpdates.viewing.flush()
        XCTAssertEqual(UserDefaults(suiteName: suite)?.data(forKey: key), original)
        present(player)
        await PlayerPersistenceUpdates.viewing.flush()
        if withUnreadableHistory {
            XCTAssertEqual(UserDefaults(suiteName: suite)?.data(forKey: key), broken)
        }
        return (player, store)
    }

    func testMissingInitialMediaRetriesWithoutWritingUntilPresentation() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "quantizer"))
        let count = try XCTUnwrap(item.manifestTokenCount)
        let repaired = Data(#"{"version":2,"count":\#(count),"firstId":"0","urlTemplate":{"value":"id","suffix":".png"}}"#.utf8)
        for savedIndex: Int? in [nil, 2] {
            _ = try await assertManifestRecovery(item: item, firstId: 0, repaired: repaired, savedIndex: savedIndex) {
                if savedIndex == nil { throw CancellationError() }
                throw URLError(.notConnectedToInternet)
            }
        }
    }

    func testRetryRejectsDisallowedTerraformsURLsBeforeReplacingCachesOrWritingHistory() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "terraforms"))
        let count = try XCTUnwrap(item.manifestTokenCount)
        func manifest(suffix: String) -> Data {
            Data("""
            {"version":2,"count":\(count),"firstId":"1","urlTemplate":{"value":"id","suffix":"\(suffix)"}}
            """.utf8)
        }
        let rejected = manifest(suffix: ".html")
        let repaired = manifest(suffix: "?ext=html")
        for savedIndex: Int? in [nil, 2] {
            let token = try await assertManifestRecovery(
                item: item, firstId: 1, repaired: repaired, savedIndex: savedIndex
            ) { rejected }
            let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
            XCTAssertEqual(descriptor.url.absoluteString, "https://tokens.mathcastles.xyz/terraforms/token-html/\(token.id)?ext=html")
        }
    }

    func testMissingWebHashRetriesWithoutWritingUntilPresentation() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let count = try XCTUnwrap(item.manifestTokenCount)
        let url = try XCTUnwrap(Bundle(for: PlayerSessionPersistenceTests.self).url(
            forResource: item.resourceName, withExtension: "json", subdirectory: "CollectionManifests"
        ))
        let repaired = try Data(contentsOf: url)
        let tokens = try CollectionTokens(data: repaired)
        let firstId = try XCTUnwrap(tokens.items.first.flatMap { Int($0.id) })
        let invalid = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": count, "firstId": String(firstId), "hash": Array(repeating: NSNull(), count: count)
        ])
        for savedIndex: Int? in [nil, 2] {
            let token = try await assertManifestRecovery(
                item: item, firstId: firstId, repaired: repaired, savedIndex: savedIndex
            ) { invalid }
            guard case let .web(.generative(artwork)) = token.content else { return XCTFail("Expected web artwork") }
            let hash = try XCTUnwrap(tokens.items[savedIndex ?? 0].hash)
            XCTAssertEqual(artwork.token?.hash, hash)
        }
    }

    func testRetryAcceptsTheRequestedArtworkWhenTheFirstRowIsUnavailable() async throws {
        enum Scenario: CaseIterable { case widget, savedDuringDownload, queuedBeforeOfflineRetry, queuedDuringDownload }
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let count = try XCTUnwrap(item.manifestTokenCount)
        func manifest(playableIndex: Int) throws -> Data {
            var hashes = [String?](repeating: nil, count: count)
            hashes[playableIndex] = "playable"
            return try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": count, "firstId": "700", "hash": hashes
            ])
        }
        let replacement = try manifest(playableIndex: 2)
        let progress = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "702",
            tokenIndex: 2, tokenCount: count, updatedAt: .distantPast
        )
        for scenario in Scenario.allCases {
            let fromWidget = scenario == .widget
            let offline = scenario == .queuedBeforeOfflineRetry
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
                try? FileManager.default.removeItem(at: root)
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent(item.resourceName + ".json")
            let cached = offline ? replacement : try manifest(playableIndex: 1)
            try cached.write(to: file)
            let (store, _) = try makeStore()
            var releaseSave: AsyncStream<Void>.Continuation?
            defer { releaseSave?.finish() }
            let queueSave: @MainActor () -> Void = {
                let (blocked, release) = AsyncStream<Void>.makeStream()
                releaseSave = release
                PlayerPersistenceUpdates.viewing.enqueue {
                    for await _ in blocked {}
                    await store.save(progress)
                }
            }
            let downloads = OSAllocatedUnfairLock(initialState: 0)
            let cache = PersistentCollectionTokenCache(rootURL: root) { _ in
                downloads.withLock { $0 += 1 }
                switch scenario {
                case .widget: break
                case .savedDuringDownload: await store.save(progress)
                case .queuedBeforeOfflineRetry: throw URLError(.notConnectedToInternet)
                case .queuedDuringDownload: await queueSave()
                }
                return (replacement, 200)
            }
            let opening = CollectionOpeningCoordinator(gate: .init(), dependencies: .init(
                progressStore: store,
                flushPersistenceUpdates: {
                    releaseSave?.finish()
                    await CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates()
                },
                prepareCollection: { id, repair in
                    try await CollectionCatalog.prepareCollection(collectionId: id, repair: repair, cache: cache)
                },
                makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
            ))
            let preparation = CollectionPreparationState()
            var player: PlayerModel?
            let accepted = await opening.open(
                collectionId: item.id, intent: fromWidget ? .widget(tokenId: "702") : .resume(),
                preparation: preparation, present: { player = PlayerModel(playback: $0) }
            )
            XCTAssertFalse(accepted)
            XCTAssertNotNil(preparation.errorMessage)
            if offline { queueSave() }
            preparation.retry()
            try await OpeningWindow.waitFor { player != nil || preparation.errorMessage != nil }
            XCTAssertEqual(downloads.withLock { $0 }, offline ? 0 : 1, "\(scenario)")
            let ready = try XCTUnwrap(player, "\(scenario): \(preparation.errorMessage ?? "Expected a playable retry")")
            XCTAssertEqual(ready.currentToken.id, "702")
            XCTAssertEqual(ready.currentPage.isInsertedWidgetToken, fromWidget)
            XCTAssertEqual(try Data(contentsOf: file), replacement)
            await PlayerPersistenceUpdates.flush()
            let saved = await store.progress(collectionId: item.id)
            XCTAssertEqual(saved, fromWidget ? nil : progress)
        }
    }

    private func assertManifestRecovery(
        item: SuggestedItem, firstId: Int, repaired: Data, savedIndex: Int?,
        firstAttempt: @escaping @Sendable () throws -> Data
    ) async throws -> GeneratedToken {
        let count = try XCTUnwrap(item.manifestTokenCount)
        let missing = Data(#"{"version":2,"count":\#(count),"firstId":"\#(firstId)"}"#.utf8)
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(item.resourceName + ".json")
        try missing.write(to: file)
        let downloads = OSAllocatedUnfairLock(initialState: 0)
        let cache = PersistentCollectionTokenCache(rootURL: root) { _ in
            let attempt = downloads.withLock {
                $0 += 1
                return $0
            }
            if attempt == 1 { return (try firstAttempt(), 200) }
            return (repaired, 200)
        }
        let (store, _) = try makeStore()
        if let savedIndex {
            await store.save(PlayerViewingProgress(
                collectionId: item.id, collectionName: item.name, tokenId: String(firstId + savedIndex),
                tokenIndex: savedIndex, tokenCount: count, updatedAt: .distantPast
            ))
        }
        let original = await store.progressSnapshot()
        let preparation = CollectionPreparationState()
        let gate = PlayerPresentationRequestGate()
        let opening = CollectionOpeningCoordinator(gate: gate, dependencies: .init(
            progressStore: store,
            flushPersistenceUpdates: CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates,
            prepareCollection: { id, repair in
                try await CollectionCatalog.prepareCollection(collectionId: id, repair: repair, cache: cache)
            },
            makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
        ))
        var model: PlayerModel?
        let ready = expectation(description: "Repaired collection ready")
        let accepted = await opening.open(
            collectionId: item.id, intent: .resume(), preparation: preparation,
            present: {
                model = PlayerModel(playback: $0)
                ready.fulfill()
            }
        )
        XCTAssertFalse(accepted)
        XCTAssertNil(model)
        XCTAssertNotNil(preparation.errorMessage)
        XCTAssertFalse(gate.isAwaitingPresentation)
        XCTAssertEqual(downloads.withLock { $0 }, 0)
        let unavailable = CollectionCatalog.Source(id: item.id)
        XCTAssertNotNil(unavailable.preparedCollection)
        preparation.retry()
        try await OpeningWindow.waitFor { preparation.errorMessage != nil }
        XCTAssertEqual(downloads.withLock { $0 }, 1)
        XCTAssertNil(model)
        XCTAssertEqual(try Data(contentsOf: file), missing)
        XCTAssertTrue(unavailable.preparedCollection === SuggestedItemsService.preparedCollection(id: item.id))
        await PlayerPersistenceUpdates.flush()
        let failed = await store.progressSnapshot()
        XCTAssertEqual(failed, original)

        preparation.retry()
        await fulfillment(of: [ready], timeout: 2)
        let player = try XCTUnwrap(model)
        XCTAssertNil(preparation.errorMessage)
        XCTAssertEqual(downloads.withLock { $0 }, 2)
        XCTAssertEqual(try Data(contentsOf: file), repaired)
        XCTAssertNil(unavailable.generateToken(at: 0))
        XCTAssertTrue(player.playback.preparedCollection === SuggestedItemsService.preparedCollection(id: item.id))
        XCTAssertEqual(player.currentToken.tokenIndex, savedIndex ?? 0)
        await PlayerPersistenceUpdates.flush()
        let pending = await store.progressSnapshot()
        XCTAssertEqual(pending, original)

        player.playback.didPresent()
        await PlayerPersistenceUpdates.flush()
        let shown = await store.progressSnapshot()
        XCTAssertEqual(shown.recentContinueViewingProgresses.map(\.tokenIndex), [savedIndex ?? 0])
        return player.currentToken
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
            player.playback.markViewed(player.currentPage)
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
                flushPersistenceUpdates: CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates,
                prepareCollection: { _, _ in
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
        player.playback.markViewed(player.currentPage)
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
            player.playback.markViewed(player.currentPage)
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

    private func presentBrowserCollection(
        in fixture: OpeningWindow, hashes: [String?],
        intent: CollectionOpeningCoordinator.Intent = .resume(), savedIndex: Int? = nil,
        beforePresentation: @MainActor (PlayerViewingProgressStore, PlayerPlaybackSession) async throws -> Void = { _, _ in }
    ) async throws -> (PlayerModel, PlayerViewingProgressStore) {
        fixture.window.setContentSize(NSSize(width: 400, height: 300))
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": hashes.count, "firstId": "700", "hash": hashes
        ])
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let (store, _) = try makeStore()
        if let savedIndex {
            await store.save(PlayerViewingProgress(
                collectionId: item.id, collectionName: item.name, tokenId: collection.tokens.items[savedIndex].id,
                tokenIndex: savedIndex, tokenCount: hashes.count, updatedAt: .distantPast
            ))
        }
        let opening = CollectionOpeningCoordinator(gate: fixture.navigation.playerPresentationGate, dependencies: .init(
            progressStore: store,
            flushPersistenceUpdates: CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates,
            prepareCollection: { _, _ in collection },
            makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
        ))
        var pending: PlayerPlaybackSession?
        let accepted = await opening.open(
            collectionId: item.id, intent: intent, preparation: fixture.navigation.collectionPreparation,
            present: { pending = $0 }
        )
        XCTAssertTrue(accepted)
        let playback = try XCTUnwrap(pending)
        try await beforePresentation(store, playback)
        fixture.startSlide(to: PlayerModel(playback: playback))
        try await fixture.waitForSlide()
        try await fixture.waitForPresentation()
        return (try XCTUnwrap(fixture.navigation.session?.playerModel), store)
    }

    func testInitialBrowserSettlementRespectsAnotherWindowsPageTurnUntilExplicitSelection() async throws {
        for count in [3, 60] {
            for otherWindowMoved in [false, true] {
                let fixture = OpeningWindow()
                defer { fixture.close() }
                var before: PlayerViewingProgressSnapshot?
                let (player, store) = try await presentBrowserCollection(
                    in: fixture, hashes: Array(repeating: "hash", count: count), savedIndex: 0
                ) { store, playback in
                    guard otherWindowMoved else { return }
                    let next = try XCTUnwrap(playback.page(at: try XCTUnwrap(playback.initialPage.nextPosition)))
                    let position = try XCTUnwrap(playback.progress(for: next))
                    store.makeViewingSessionTracker(for: position.collectionId).enqueueViewed(position)
                    await PlayerPersistenceUpdates.viewing.flush()
                    before = await store.progressSnapshot()
                }
                let browser = try XCTUnwrap(fixture.controller.children.compactMap { $0 as? MacCollectionBrowserViewController }.first)
                await browser.waitForPendingSettlementForTesting()
                await PlayerPersistenceUpdates.viewing.flush()
                XCTAssertEqual(browser.focusedTokenIndex, 0)
                let id = player.currentToken.fullCollectionId
                let after = await store.progressSnapshot()
                if otherWindowMoved {
                    XCTAssertEqual(before?.progress(collectionId: id)?.tokenIndex, 1)
                    XCTAssertEqual(after, before)

                    browser.select(tokenIndex: 0)
                    try await OpeningWindow.waitFor { fixture.navigation.route.displayMode == .onePerPage }
                    try await fixture.waitForSlide()
                    await PlayerPersistenceUpdates.viewing.flush()
                    let selected = await store.progressSnapshot()
                    XCTAssertEqual(player.currentPage, player.playback.initialPage)
                    XCTAssertEqual(selected.progress(collectionId: id)?.tokenIndex, 0)
                    XCTAssertEqual(selected.viewedToEndCollectionIds.contains(id), count == 3)
                } else {
                    XCTAssertEqual(after.progress(collectionId: id)?.tokenIndex, 0)
                    XCTAssertEqual(after.viewedToEndCollectionIds.contains(id), count == 3)
                }
            }
        }
    }

    func testBrowserOnlyRecordsCompletionWhenTheFinalArtworkIsPlayable() async throws {
        for playable in [false, true] {
            let fixture = OpeningWindow()
            defer { fixture.close() }
            var hashes = [String?](repeating: "hash", count: 999)
            if !playable { hashes[hashes.count - 1] = nil }
            let (player, store) = try await presentBrowserCollection(in: fixture, hashes: hashes)
            let id = player.currentToken.fullCollectionId
            let browser = try XCTUnwrap(fixture.controller.children.compactMap { $0 as? MacCollectionBrowserViewController }.first)
            fixture.window.contentView?.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(browser.view.subviews.compactMap { $0 as? NSScrollView }.first)
            let document = try XCTUnwrap(scroll.documentView)
            try await OpeningWindow.waitFor { document.frame.height > scroll.contentView.bounds.height }
            let bottom = document.frame.height - scroll.contentView.bounds.height
            for y in [bottom, 0] {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                await browser.waitForPendingSettlementForTesting()
                await PlayerPersistenceUpdates.flush()
                XCTAssertEqual(browser.focusedTokenIndex, y == bottom ? hashes.count - 1 : 0)
            }
            let snapshot = await store.progressSnapshot()
            XCTAssertEqual(snapshot.progress(collectionId: id)?.tokenIndex, 0)
            XCTAssertEqual(snapshot.viewedToEndCollectionIds.contains(id), playable)
            XCTAssertEqual(snapshot.recentContinueViewingProgresses.isEmpty, playable)
        }
    }

    func testBackFromWidgetPreservesUnresolvedProgressUntilBrowserSelection() async throws {
        let fixture = OpeningWindow()
        defer { fixture.close() }
        var hashes = [String?](repeating: "hash", count: 999)
        hashes[0] = nil
        hashes[4] = nil
        let (player, store) = try await presentBrowserCollection(
            in: fixture, hashes: hashes, intent: .widget(tokenId: "707"), savedIndex: 4
        )
        let id = player.currentToken.fullCollectionId
        let before = await store.progressSnapshot()
        XCTAssertEqual(before.progress(collectionId: id)?.tokenIndex, 4)
        XCTAssertTrue(player.currentPage.isInsertedWidgetToken)
        fixture.navigation.showCollectionBrowser(transition: .none)
        fixture.controller.apply(route: fixture.navigation.route, transition: .none)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let browser = try XCTUnwrap(fixture.controller.children.compactMap { $0 as? MacCollectionBrowserViewController }.first)
        await browser.waitForPendingSettlementForTesting()
        await PlayerPersistenceUpdates.flush()
        XCTAssertEqual(browser.focusedTokenIndex, 1)
        XCTAssertNil(player.widgetTokenInsertion)
        let returned = await store.progressSnapshot()
        XCTAssertEqual(returned, before)

        browser.select(tokenIndex: 2)
        try await OpeningWindow.waitFor { fixture.navigation.route.displayMode == .onePerPage }
        try await fixture.waitForSlide()
        await PlayerPersistenceUpdates.flush()
        let selected = await store.progressSnapshot()
        XCTAssertEqual(selected.progress(collectionId: id)?.tokenIndex, 2)
        XCTAssertEqual(selected.recentContinueViewingProgresses.map(\.tokenId), ["702"])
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
        XCTAssertTrue(model.currentPage.isInsertedWidgetToken)
        XCTAssertEqual(model.currentToken.tokenIndex, 3)
        XCTAssertNil(model.currentProgress)
    }

    func testWidgetLinkUsesTheFirstPlayableDuplicateWithoutChangingCatalogLookup() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let widget = try JSONDecoder().decode(WidgetCollection.self, from: JSONEncoder().encode(item))
        for firstHash: String? in [nil, "first"] {
            let hashes: [String?] = [firstHash, "second"]
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": 2, "ids": ["x", "x"], "hash": hashes
            ])
            let manifest = try JSONDecoder().decode(CompactTokenManifest.self, from: data)
            let collection = PreparedCollection(item: item, tokens: CollectionTokens(manifest: manifest))
            let source = CollectionCatalog.Source(id: item.id, preparedCollection: collection)
            let first = await source.tokenIndex(for: "x")
            XCTAssertEqual(first, 0)
            let preview = try XCTUnwrap(manifest.media.randomStaticImageReference(collection: widget))
            XCTAssertEqual(preview.tokenId, "x")
            XCTAssertEqual(preview.url.lastPathComponent, firstHash == nil ? "1.webp" : "0.webp")
            let candidate = await CollectionCatalog.widgetTokenInsertion(
                source: source, widgetTokenId: preview.tokenId, progress: nil
            )
            let insertion = try XCTUnwrap(candidate)
            let config = try await PlayerPlaybackConfiguration(source: source, start: .widget(insertion))
            XCTAssertEqual(config.initialToken.tokenIndex, firstHash == nil ? 1 : 0)
        }
    }

    func testWidgetOpensWhenTheFirstHashIsMissingAndPreservesUnresolvedProgress() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":5,"firstId":"700","hash":[null,"first",null,"saved","widget"]}
        """.utf8))
        let collection = PreparedCollection(item: item, tokens: tokens)
        for savedIndex: Int? in [nil, 2, 3] {
            let (store, _) = try makeStore()
            if let savedIndex {
                await store.save(PlayerViewingProgress(
                    collectionId: item.id, collectionName: item.name, tokenId: tokens.items[savedIndex].id,
                    tokenIndex: savedIndex, tokenCount: tokens.items.count, updatedAt: .distantPast
                ))
            }
            let before = await store.progressSnapshot()
            let opening = CollectionOpeningCoordinator(gate: .init(), dependencies: .init(
                progressStore: store,
                flushPersistenceUpdates: CollectionOpeningCoordinator.Dependencies.live.flushPersistenceUpdates,
                prepareCollection: { _, _ in collection },
                makeWidgetTokenInsertion: CollectionCatalog.widgetTokenInsertion
            ))
            var model: PlayerModel?
            await opening.open(
                collectionId: item.id, intent: .widget(tokenId: "704"), preparation: .init(),
                present: { model = PlayerModel(playback: $0) }
            )
            let player = try XCTUnwrap(model)
            let insertion = try XCTUnwrap(player.widgetTokenInsertion)
            let anchor = savedIndex == 3 ? 3 : 1
            XCTAssertEqual(player.currentToken.id, "704")
            XCTAssertEqual(insertion.anchorTokenIndex, anchor)
            XCTAssertEqual(insertion.isAnchorProgressResolved, savedIndex != 2)
            player.playback.didPresent()
            await PlayerPersistenceUpdates.flush()
            let after = await store.progressSnapshot()
            if savedIndex == 2 {
                XCTAssertEqual(after, before)
            } else {
                XCTAssertEqual(after.recentContinueViewingProgresses.map(\.tokenIndex), [anchor])
            }
            XCTAssertTrue(player.navigate(.forward))
            XCTAssertEqual(player.currentToken.tokenIndex, anchor)
        }
    }

    func testWidgetOpeningRetainsManifestWhenEvictedBeforeProgressLookup() async throws {
        for unreadable in [false, true] {
            let (model, _) = try await open(
                .widget(tokenId: "3"), savedIndex: 2,
                withUnreadableHistory: unreadable, evictWhileOpening: true
            )
            let expectedAnchor = unreadable ? 0 : 2
            XCTAssertNotNil(model.playback.preparedCollection)
            XCTAssertTrue(model.currentPage.isInsertedWidgetToken)
            XCTAssertEqual(model.currentToken.tokenIndex, 3)
            XCTAssertEqual(model.widgetTokenInsertion?.anchorTokenIndex, expectedAnchor)
            XCTAssertTrue(model.navigate(.forward))
            XCTAssertEqual(model.currentToken.tokenIndex, expectedAnchor)
        }
    }

    func testResumeAndRestartDoNotWaitForPendingBookmarks() async throws {
        let (blocked, release) = AsyncStream<Void>.makeStream()
        PlayerPersistenceUpdates.bookmarks.enqueue { for await _ in blocked {} }
        let restarted = expectation(description: "Resumed and restarted while a bookmark is pending")
        let task = Task {
            let (model, store) = try await open(.resume(), savedIndex: 2)
            XCTAssertEqual(model.currentToken.tokenIndex, 2)
            await model.restartCollection(ifCurrent: { true }, onCommit: {}).value
            model.playback.markViewed(model.currentPage)
            await PlayerPersistenceUpdates.viewing.flush()
            let snapshot = await store.progressSnapshot()
            XCTAssertEqual(snapshot.progress(collectionId: model.currentToken.fullCollectionId)?.tokenIndex, 0)
            XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
            restarted.fulfill()
        }
        await fulfillment(of: [restarted], timeout: 2)
        release.finish()
        try await task.value
    }

    func testDeferredOpeningPreservesProgressChangedBeforePresentation() async throws {
        let intents: [CollectionOpeningCoordinator.Intent] = [.resume(), .shuffle, .widget(tokenId: "missing"), .widget(tokenId: "0")]
        for intent in intents {
            let (model, store) = try await open(intent, savedIndex: 2) { _ in }
            if model.currentPage.isInsertedWidgetToken {
                let preparation = try XCTUnwrap(model.playback.prepareCollectionBrowse(from: model.currentPage))
                XCTAssertTrue(model.commitWidgetExit(preparation))
            }
            let page = model.currentPage
            let id = page.context.collectionId
            let incoming = PlayerViewingProgress(
                collectionId: id, collectionName: page.token.collectionName, tokenId: "4",
                tokenIndex: 4, tokenCount: 5, updatedAt: Date().addingTimeInterval(-60), hasViewedToEnd: true
            )
            let data = try JSONEncoder().encode([id: incoming])
            _ = await store.mergeSyncedProgressData(data)
            let before = await store.progressSnapshot()
            XCTAssertEqual(before.progress(collectionId: id), incoming)

            model.playback.markViewed(page, hasViewedToEnd: true)
            model.playback.didPresent()
            model.playback.markViewed(page, hasViewedToEnd: true)
            model.playback.markViewed(page)
            await PlayerPersistenceUpdates.viewing.flush()
            let presented = await store.progressSnapshot()
            XCTAssertEqual(presented, before)

            XCTAssertTrue(model.navigate(.forward))
            model.playback.markViewed(model.currentPage)
            await PlayerPersistenceUpdates.viewing.flush()
            let moved = await store.progress(collectionId: id)
            XCTAssertEqual(moved?.tokenIndex, 3)
        }
    }

    func testInitialCompletionAndNavigationWaitForPresentationInOrder() async throws {
        for cancelled in [false, true] {
            let gate = PlayerPresentationRequestGate()
            let (model, store) = try await open(.resume(), savedIndex: 0, gate: gate) { _ in }
            let before = await store.progressSnapshot()
            model.playback.markViewed(model.currentPage, hasViewedToEnd: true)
            XCTAssertTrue(model.navigate(.forward))
            model.playback.markViewed(model.currentPage)
            await PlayerPersistenceUpdates.viewing.flush()
            let pending = await store.progressSnapshot()
            XCTAssertEqual(pending, before)

            if cancelled { gate.cancel() }
            model.playback.didPresent()
            await PlayerPersistenceUpdates.viewing.flush()
            let after = await store.progressSnapshot()
            if cancelled {
                XCTAssertEqual(after, before)
            } else {
                let saved = try XCTUnwrap(after.progress(collectionId: model.currentToken.fullCollectionId))
                XCTAssertEqual(saved.tokenIndex, 1)
                XCTAssertTrue(saved.hasBeenViewedToEnd)
                XCTAssertTrue(after.recentContinueViewingProgresses.isEmpty)
            }
        }
    }

    func testAutomaticCompletionAfterPresentationRequiresTheOriginalOpening() async throws {
        let (model, store) = try await open(.resume(), savedIndex: 0)
        let page = model.currentPage
        let id = page.context.collectionId
        let next = try XCTUnwrap(model.playback.page(at: try XCTUnwrap(page.nextPosition)))
        let otherPosition = try XCTUnwrap(model.playback.progress(for: next))
        store.makeViewingSessionTracker(for: id).enqueueViewed(otherPosition)
        await PlayerPersistenceUpdates.viewing.flush()
        let before = await store.progressSnapshot()
        XCTAssertEqual(before.progress(collectionId: id)?.tokenIndex, 1)

        model.playback.markViewed(page, hasViewedToEnd: true)
        model.playback.markViewed(page)
        await PlayerPersistenceUpdates.viewing.flush()
        let after = await store.progressSnapshot()
        XCTAssertEqual(after, before)

        model.acknowledgeIntentionalViewingPosition()
        model.playback.markViewed(page, hasViewedToEnd: true)
        await PlayerPersistenceUpdates.viewing.flush()
        let selected = await store.progressSnapshot()
        XCTAssertEqual(selected.progress(collectionId: id)?.tokenIndex, 0)
        XCTAssertTrue(selected.viewedToEndCollectionIds.contains(id))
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
            model.playback.markViewed(model.currentPage)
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
        model.playback.markViewed(model.currentPage)
        await PlayerPersistenceUpdates.flush()
        let saved = await store.progress(collectionId: id)
        XCTAssertEqual(saved?.tokenIndex, 1)
    }

    func testNavigationCannotCompleteACollectionBeforeThePageIsDisplayed() async throws {
        let (model, store) = try await open(.resume(), savedIndex: 3)
        let id = model.currentToken.fullCollectionId
        let before = await store.progress(collectionId: id)
        XCTAssertTrue(model.navigate(.forward))
        XCTAssertTrue(model.currentPage.isCollectionComplete)
        XCTAssertFalse(model.navigate(.forward))
        XCTAssertTrue(model.navigate(.back))
        await PlayerPersistenceUpdates.flush()
        let unchanged = await store.progressSnapshot()
        XCTAssertEqual(unchanged.progress(collectionId: id), before)
        XCTAssertFalse(unchanged.viewedToEndCollectionIds.contains(id))
        XCTAssertEqual(unchanged.recentContinueViewingProgresses.map(\.tokenIndex), [3])

        XCTAssertTrue(model.navigate(.forward))
        model.playback.markViewed(model.currentPage)
        await PlayerPersistenceUpdates.flush()
        let displayed = await store.progressSnapshot()
        XCTAssertTrue(displayed.viewedToEndCollectionIds.contains(id))
        XCTAssertTrue(displayed.recentContinueViewingProgresses.isEmpty)
    }
}
#endif
