// ∅ 2026 lil org

import XCTest
import PlayerCatalog
@_spi(Testing) import PlayerMediaCache
import PlayerSync
import PlayerPlayback
@testable import nft_player_ios

nonisolated final class MobilePlaybackSessionTests: CollectionTokenFixtureTestCase {}

private actor MobilePlaybackSessionTestViewingTracker:
    PlayerViewingSessionTracking {

    private let preparationStarted: AsyncStream<Void>
    private let preparationStartedContinuation: AsyncStream<Void>.Continuation
    private var restartContinuation:
        CheckedContinuation<PlayerContinueViewingUpdate?, Never>?
    private var isPreparationCancelled = false
    private(set) var viewed = [PlayerViewingProgress]()
    private(set) var restartCount = 0

    init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        self.preparationStarted = stream
        self.preparationStartedContinuation = continuation
    }

    func prepareRestartUpdate(
        collectionId: String?
    ) async -> PlayerContinueViewingUpdate? {
        guard !isPreparationCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            restartContinuation = continuation
            preparationStartedContinuation.yield(())
            preparationStartedContinuation.finish()
        }
    }

    func beginRestart(update: PlayerContinueViewingUpdate?) async {
        restartCount += 1
    }

    func markViewed(_ progress: MobileViewingProgress) async {
        viewed.append(progress)
    }

    func waitUntilPrepareStarted() async -> Bool {
        var iterator = preparationStarted.makeAsyncIterator()
        return await iterator.next() != nil
    }

    func cancelPreparedRestart() {
        isPreparationCancelled = true
        preparationStartedContinuation.finish()
        resumePreparedRestart()
    }

    func resumePreparedRestart() {
        guard let continuation = restartContinuation else { return }
        restartContinuation = nil
        continuation.resume(returning: nil)
    }
}

private actor MobilePlaybackSessionTestThumbnailWindowPlanner:
    CollectionBrowseThumbnailWindowPlanning {

    nonisolated let imageSourcesCache = CollectionBrowseImageSourcesCache()
    private let startedExpectation: XCTestExpectation
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var isReleased = false

    init(startedExpectation: XCTestExpectation) {
        self.startedExpectation = startedExpectation
    }

    func makeWindow(
        for plan: CollectionBrowseThumbnailWindowPlanRequest
    ) async -> PlayerDownloadableMediaWindow? {
        startedExpectation.fulfill()
        if !isReleased {
            await withCheckedContinuation { continuation in
                if isReleased {
                    continuation.resume()
                } else {
                    releaseContinuation = continuation
                }
            }
        }
        let request = plan.window
        let descriptor = CollectionCatalogDownloadableMediaDescriptor(
            collectionId: plan.snapshot.collectionId,
            tokenId: String(request.tokenIndex),
            tokenIndex: request.tokenIndex,
            media: .staticImage(
                url: URL(
                    fileURLWithPath:
                        "/session-order/\(plan.snapshot.collectionId)/"
                            + "\(request.tokenIndex).webp"
                ),
                fileExtension: "webp"
            ),
            purpose: .collectionBrowserThumbnail
        )
        return PlayerDownloadableMediaWindow(
            currentDescriptor: descriptor,
            descriptors: [descriptor],
            decodedDescriptors: [descriptor],
            adjacentDescriptor: nil,
            decodeVariant: request.decodeVariant
        )
    }

    func resume() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@MainActor
private final class MobilePlaybackSessionTestDisplay:
    MobilePlaybackSessionDisplay {
    var canRestartCollection = true

    var pagePosition = PlayerPagePosition.initial
    private(set) var navigations = [PlaybackNavigationDirection]()
    private(set) var flushCount = 0

    func navigate(_ direction: PlaybackNavigationDirection) {
        navigations.append(direction)
    }

    func getCurrentPagePosition() -> PlayerPagePosition {
        pagePosition
    }

    func flushPendingViewingProgress() {
        flushCount += 1
    }
}

@MainActor
private final class MobilePlaybackSessionTestWeakDisplayReference {
    weak var value: MobilePlaybackSessionTestDisplay?

    init(_ value: MobilePlaybackSessionTestDisplay?) {
        self.value = value
    }
}

@MainActor
extension MobilePlaybackSessionTests {

    private func testCollectionIDs() throws -> (String, String) {
        let collectionIDs = SuggestedItemsService.visibleItems
            .map(\.id)
            .filter {
                PlayerCollectionBrowserSupport.isAvailable(
                    forCollectionId: $0
                ) && CollectionCatalog.tokenCount(
                    specificCollectionId: $0
                ) > 0
            }
        guard collectionIDs.count >= 2 else {
            throw XCTSkip("Two playable collections are required")
        }
        return (collectionIDs[0], collectionIDs[1])
    }

    private func dependencyFreeCollectionID() throws -> String {
        try XCTUnwrap(SuggestedItemsService.visibleItems.first { item in
            !TokenGenerator.needsArtworkPreparation(collectionId: item.id)
                && CollectionCatalog.tokenCount(specificCollectionId: item.id) >= 4
                && CollectionCatalog.canGenerateToken(specificCollectionId: item.id, tokenIndex: 0)
        }?.id)
    }

    private func dependencyRegistry(
        preload: @escaping @MainActor (String) -> Void
    ) -> MobilePlaybackSessionRegistry {
        MobilePlaybackSessionRegistry(dependencies: .init(
            makeViewingSessionTracker: { _ in MobilePlaybackSessionTestViewingTracker() },
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            preloadArtworkDependency: preload
        ))
    }

    private func dependencyCollection() throws -> SuggestedItem {
        try XCTUnwrap(SuggestedItemsService.visibleItems.first { $0.internalSlug == "hypertype" })
    }

    private func dependencyAnchorInsertion(
        item: SuggestedItem,
        insertedToken: GeneratedToken
    ) throws -> PlayerWidgetTokenInsertion {
        let tokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: item.id)).items
        return PlayerWidgetTokenInsertion(
            insertedToken: insertedToken,
            insertedTokenIndex: 0,
            anchorProgress: PlayerViewingPosition(
                collectionId: item.id,
                collectionName: item.name,
                tokenId: tokens[2].id,
                tokenIndex: 2,
                tokenCount: tokens.count,
                hasViewedToEnd: false
            ),
            isAnchorProgressResolved: true
        )
    }

    func testArtworkDependencyPreloadStartsForActualCollectionEntries() throws {
        let item = try dependencyCollection()
        let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 7))
        let otherID = try dependencyFreeCollectionID()
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let configurations = [
            MobilePlayerConfig(initialItemId: item.id),
            MobilePlayerConfig(initialItemId: item.id, initialTokenId: token.id,
                               initialTokenIndex: 7, continueViewingCollectionId: item.id),
            MobilePlayerConfig(initialItemId: otherID, specificToken: token),
            MobilePlayerConfig(initialItemId: otherID,
                               widgetTokenInsertion: try dependencyAnchorInsertion(item: item, insertedToken: token))
        ]
        for (index, config) in configurations.enumerated() {
            let session = registry.startSession(config: config)
            XCTAssertTrue(session.isActive)
            XCTAssertEqual(requests, Array(repeating: item.id, count: index + 1))
            session.stopAndDisconnect()
        }
    }

    func testOtherCollectionsAndTokenPreparationDoNotRequestDependencies() throws {
        let item = try dependencyCollection()
        let otherID = try dependencyFreeCollectionID()
        XCTAssertNotEqual(otherID, item.id)
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let session = registry.startSession(config: MobilePlayerConfig(initialItemId: otherID))
        defer { session.stopAndDisconnect() }
        XCTAssertNotNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 0))
        XCTAssertNotNil(session.collectionBrowseSnapshot())
        XCTAssertNotNil(session.prepareCollectionBrowse(containing: .initial))
        _ = session.getToken(pagePosition: .initial)
        _ = session.markViewed(pagePosition: .initial)
        XCTAssertTrue(requests.isEmpty)
    }

    func testPlaybackAndBrowserUseTheirOwnFilteredManifestAfterEviction() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "terraforms"))
        let other = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":4,"ids":["901","902","903","904"],"excludedMediaIndices":[0,2],
         "urlTemplate":{"value":"id","suffix":"?ext=html"}}
        """.utf8))
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1)
        weak var retained: PreparedCollection?
        var snapshot: PlayerCollectionBrowseSnapshot?
        var window: PlayerDownloadableMediaWindow?
        let thumbnails = CollectionBrowseImageSourcesCache()
        do {
            let session = PlayerPlaybackSession(config: .init(
                initialItemId: item.id,
                initialTokenId: "904",
                source: .init(id: item.id, preparedCollection: cache.install(tokens, for: item))
            ))
            retained = session.preparedCollection
            cache.install(tokens, for: other)
            XCTAssertNotNil(retained)
            XCTAssertEqual(session.getToken(pagePosition: .initial).id, "904")
            XCTAssertEqual(session.getToken(pagePosition: .initial.advanced(by: -1)).id, "902")
            XCTAssertEqual(session.progress(pagePosition: .initial)?.tokenIndex, 1)
            window = session.downloadableMediaWindow(pagePosition: .initial, direction: .backward)
            XCTAssertEqual(window?.descriptors.map(\.tokenId), ["904", "902"])
            snapshot = session.collectionBrowseSnapshot()
        }
        do {
            let browser = try XCTUnwrap(snapshot)
            XCTAssertTrue(browser.preparedCollection === retained)
            XCTAssertEqual(browser.itemCount, 2)
            XCTAssertEqual(browser.generateToken(at: 0)?.id, "902")
            let images = try XCTUnwrap(thumbnails.resolveImageSources(snapshot: browser, tokenIndex: 1))
            XCTAssertEqual(images.thumbnailDescriptor.tokenId, "904")
        }
        snapshot = nil
        XCTAssertNotNil(retained)
        XCTAssertEqual(window?.currentDescriptor.tokenId, "904")
        window = nil
        XCTAssertNil(retained)
    }

    func testGenerativePlaybackDoesNotSwitchManifestsWhenAnotherSessionOpens() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        func session(firstId: String) throws -> PlayerPlaybackSession {
            let tokens = try CollectionTokens(data: Data("""
            {"version":2,"count":2,"firstId":"\(firstId)","hash":["hash-\(firstId)-0","hash-\(firstId)-1"]}
            """.utf8))
            return PlayerPlaybackSession(config: .init(
                initialItemId: item.id,
                source: .init(id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens))
            ))
        }
        let first = try session(firstId: "700")
        let second = try session(firstId: "900")
        let secondToken = second.getToken(pagePosition: .initial)
        XCTAssertEqual(secondToken.id, "900")
        let firstToken = first.getToken(pagePosition: .initial.advanced(by: 1))
        XCTAssertEqual(firstToken.id, "701")
        let cache = JavaScriptLibraryFixtures.cache
        let secondDocument = try await ArtworkContentResolver.resolveDocument(secondToken.webSource(), cache: cache)
        let firstDocument = try await ArtworkContentResolver.resolveDocument(firstToken.webSource(), cache: cache, allowsDownloads: false)
        XCTAssertTrue(secondDocument.html.contains("hash-900-0"))
        XCTAssertTrue(firstDocument.html.contains("hash-700-1"))
        XCTAssertFalse(first.canRender(pagePosition: .initial.advanced(by: 2)))
        let browser = try XCTUnwrap(first.collectionBrowseSnapshot())
        XCTAssertEqual(browser.itemCount, 2)
        let images = try XCTUnwrap(CollectionBrowseImageSourcesCache().resolveImageSources(snapshot: browser, tokenIndex: 0))
        XCTAssertEqual(images.thumbnailDescriptor.tokenId, "700")
    }

    func testRestoringProgressUsesSavedIndexThenTokenIdentity() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: item.id)).items
        let first = try XCTUnwrap(tokens.first)
        let last = try XCTUnwrap(tokens.last)
        XCTAssertNotEqual(first.id, last.id)

        for (index, expectedID) in [(0, first.id), (tokens.count, last.id)] {
            let progress = PlayerViewingProgress(
                collectionId: item.id,
                collectionName: item.name,
                tokenId: last.id,
                tokenIndex: index,
                tokenCount: tokens.count + 1,
                updatedAt: .distantPast
            )
            let source = PlayerPlaybackSession(collectionId: item.id, initialProgress: progress)
            XCTAssertEqual(source.getToken(pagePosition: .initial).id, expectedID)
            XCTAssertFalse(source.suppressesUnresolvedInitialProgress)
            XCTAssertEqual(source.progress(pagePosition: .initial)?.tokenId, expectedID)
        }
    }

    func testUnresolvedRestoreDisplaysFirstTokenWithoutRecordingItUntilNavigation() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: item.id)).items
        let first = try XCTUnwrap(tokens.first)
        let progress = PlayerViewingProgress(
            collectionId: item.id,
            collectionName: item.name,
            tokenId: "removed-token",
            tokenIndex: tokens.count,
            tokenCount: tokens.count + 1,
            updatedAt: .distantPast
        )
        let source = PlayerPlaybackSession(collectionId: item.id, initialProgress: progress)
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        XCTAssertEqual(source.getToken(pagePosition: .initial).id, first.id)
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        XCTAssertNil(source.progress(pagePosition: .initial))
        let next = PlayerPagePosition.initial.advanced(by: 1)
        let preview = try XCTUnwrap(source.progress(pagePosition: next))
        XCTAssertEqual(preview.tokenIndex, 1)
        XCTAssertEqual(preview, source.progress(pagePosition: next, resolvedToken: source.getToken(pagePosition: next)))
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        XCTAssertNil(source.progress(pagePosition: .initial, hasViewedToEnd: true))
        source.acknowledgeIntentionalViewingPosition()
        XCTAssertFalse(source.suppressesUnresolvedInitialProgress)
        XCTAssertEqual(source.progress(pagePosition: .initial)?.tokenId, first.id)
    }

    func testInitialSettlementWaitsForPresentationAndIsDiscardedOnEarlyDisconnect() async throws {
        let collectionID = try dependencyFreeCollectionID()
        for didAppear in [false, true] {
            let tracker = MobilePlaybackSessionTestViewingTracker()
            let registry = MobilePlaybackSessionRegistry(dependencies: .init(
                makeViewingSessionTracker: { _ in tracker },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            ))
            let gate = PlayerPresentationRequestGate()
            let request = gate.begin()
            gate.stage(request, present: {}, persist: {})
            let session = registry.startSession(config: MobilePlayerConfig(
                initialItemId: collectionID, presentation: request
            ))
            let initial = try XCTUnwrap(session.markViewed(pagePosition: .initial, hasViewedToEnd: true))
            await PlayerPersistenceUpdates.flush()
            let before = await tracker.viewed
            XCTAssertTrue(before.isEmpty)

            if didAppear { request.didPresent() }
            session.stopAndDisconnect()
            request.didPresent()
            await PlayerPersistenceUpdates.flush()
            let after = await tracker.viewed
            XCTAssertEqual(after.map(\.position), didAppear ? [initial] : [])
        }
    }

    func testOnlySettledPagesAcknowledgeRestorationAndRecordFreshProgress() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            makeViewingSessionTracker: { _ in tracker },
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {}
        ))
        let session = registry.startSession(config: MobilePlayerConfig(
            initialItemId: try dependencyFreeCollectionID(),
            initialTokenId: "removed-token",
            initialTokenIndex: Int.max
        ))
        defer { session.stopAndDisconnect() }
        let next = PlayerPagePosition.initial.advanced(by: 1)
        let token = session.getToken(pagePosition: next)
        let preview = try XCTUnwrap(session.progress(pagePosition: next, resolvedToken: token))
        XCTAssertEqual(session.progress(pagePosition: next, resolvedToken: token), preview)
        XCTAssertNil(session.markViewed(pagePosition: .initial.advanced(by: -1)))
        XCTAssertNil(session.markViewed(pagePosition: .initial))
        await PlayerPersistenceUpdates.flush()
        let beforeSettlement = await tracker.viewed
        XCTAssertTrue(beforeSettlement.isEmpty)

        XCTAssertEqual(session.markViewed(pagePosition: next), preview)
        let completion = try XCTUnwrap(session.markViewed(pagePosition: next, hasViewedToEnd: true))
        XCTAssertTrue(completion.hasBeenViewedToEnd)
        XCTAssertFalse(completion.isComplete)
        let first = try XCTUnwrap(session.markViewed(pagePosition: .initial))
        await PlayerPersistenceUpdates.flush()
        let saved = await tracker.viewed
        XCTAssertEqual(saved.map(\.position), [preview, completion, first])
        XCTAssertEqual(saved.map(\.tokenIndex), [1, 1, 0])
        XCTAssertEqual(Set(saved.map(\.updatedAt)).count, 3)
        XCTAssertEqual(saved.map(\.updatedAt), saved.map(\.updatedAt).sorted())
    }

    func testWidgetPagePrefetchesTheSavedLastPageAndPreservesItsProgress() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: item.id)).items
        let first = try XCTUnwrap(tokens.first)
        let last = try XCTUnwrap(tokens.last)
        let anchor = PlayerViewingProgress(
            collectionId: item.id,
            collectionName: item.name,
            tokenId: last.id,
            tokenIndex: tokens.count - 1,
            tokenCount: tokens.count,
            updatedAt: .distantPast
        )
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id,
            widgetTokenId: first.id,
            progress: anchor
        ))
        let source = PlayerPlaybackSession(config: .init(initialItemId: item.id, widgetTokenInsertion: insertion))

        XCTAssertTrue(source.isInsertedWidgetToken(pagePosition: .initial))
        let progress = try XCTUnwrap(source.progress(pagePosition: .initial))
        XCTAssertEqual(progress.tokenId, last.id)
        XCTAssertTrue(progress.isComplete)
        XCTAssertTrue(progress.hasViewedToEnd)
        XCTAssertEqual(progress, source.progress(pagePosition: .initial))
        XCTAssertEqual(progress, insertion.automaticAnchorProgress)
        let forward = try XCTUnwrap(source.downloadableMediaWindow(pagePosition: .initial, direction: .forward))
        XCTAssertEqual(forward.descriptors.prefix(2).map(\.tokenId), [first.id, last.id])
        XCTAssertEqual(forward.adjacentDescriptor?.tokenId, last.id)

        let next = PlayerPagePosition.initial.advanced(by: 1)
        XCTAssertFalse(source.isInsertedWidgetToken(pagePosition: next))
        let backward = try XCTUnwrap(source.downloadableMediaWindow(pagePosition: next, direction: .backward))
        XCTAssertEqual(backward.currentDescriptor.tokenId, last.id)
        XCTAssertEqual(backward.adjacentDescriptor?.tokenId, first.id)
    }

    func testUnresolvedWidgetAnchorIsNeverRecordedAsAnAutomaticView() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: item.id)).items
        let saved = PlayerViewingProgress(
            collectionId: item.id,
            collectionName: item.name,
            tokenId: "removed-token",
            tokenIndex: tokens.count,
            tokenCount: tokens.count + 1,
            updatedAt: .distantPast
        )
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id,
            widgetTokenId: try XCTUnwrap(tokens.last).id,
            progress: saved
        ))
        let source = PlayerPlaybackSession(config: .init(initialItemId: item.id, widgetTokenInsertion: insertion))
        XCTAssertNil(insertion.automaticAnchorProgress)
        XCTAssertNil(source.progress(pagePosition: .initial))
        let next = PlayerPagePosition.initial.advanced(by: 1)
        XCTAssertEqual(source.progress(pagePosition: next)?.tokenIndex, 0)
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        source.acknowledgeIntentionalViewingPosition()
        XCTAssertNil(source.progress(pagePosition: .initial))
        XCTAssertEqual(source.progress(pagePosition: next)?.tokenId, tokens.first?.id)
    }

    func testWidgetSettlementAndRevisitsNeverStampTheOpeningAnchorAgain() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let widget = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 3))
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: widget.id, progress: nil
        ))
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            makeViewingSessionTracker: { _ in tracker },
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {}
        ))
        let session = registry.startSession(config: MobilePlayerConfig(
            initialItemId: item.id, widgetTokenInsertion: insertion
        ))
        defer { session.stopAndDisconnect() }
        XCTAssertEqual(session.markViewed(pagePosition: .initial), insertion.anchorProgress)
        XCTAssertEqual(session.markViewed(pagePosition: .initial), insertion.anchorProgress)
        let realPage = try XCTUnwrap(session.markViewed(pagePosition: .initial.advanced(by: 2)))
        XCTAssertEqual(realPage.tokenIndex, 1)
        XCTAssertEqual(session.markViewed(pagePosition: .initial), insertion.anchorProgress)
        await PlayerPersistenceUpdates.flush()
        let events = await tracker.viewed
        XCTAssertEqual(events.map(\.position), [realPage])
    }

    func testWidgetRestartRestoresCatalogOrderOnlyAfterCommit() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: item.id)).items
        let widget = try XCTUnwrap(tokens.dropFirst(3).first)
        let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: widget.id, progress: nil
        ))
        enum Outcome: CaseIterable { case cancelled, transitioning, committed }
        for outcome in Outcome.allCases {
            let tracker = MobilePlaybackSessionTestViewingTracker()
            let registry = MobilePlaybackSessionRegistry(dependencies: .init(
                makeViewingSessionTracker: { _ in tracker },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            ))
            let session = registry.startSession(config: MobilePlayerConfig(
                initialItemId: item.id, widgetTokenInsertion: insertion
            ))
            defer { session.stopAndDisconnect() }
            let display = MobilePlaybackSessionTestDisplay()
            display.pagePosition = insertion.pagePosition(forTokenIndex: tokens.count - 1)
            session.attach(display: display)
            XCTAssertEqual(session.getToken(pagePosition: .initial).id, widget.id)

            let restart = try XCTUnwrap(session.restartCollection())
            guard await waitUntilPrepareStarted(tracker) else {
                restart.cancel()
                await tracker.cancelPreparedRestart()
                return XCTFail("Restart preparation did not start")
            }
            XCTAssertTrue(session.isInsertedWidgetToken(pagePosition: .initial))
            switch outcome {
            case .cancelled: restart.cancel()
            case .transitioning: display.canRestartCollection = false
            case .committed: break
            }
            await tracker.resumePreparedRestart()
            await restart.value
            await PlayerPersistenceUpdates.flush()

            let restartCount = await tracker.restartCount
            if outcome != .committed {
                XCTAssertEqual(restartCount, 0)
                XCTAssertTrue(display.navigations.isEmpty)
                XCTAssertTrue(session.isInsertedWidgetToken(pagePosition: .initial))
                XCTAssertEqual(session.startPagePosition(), .initial.advanced(by: 1))
                continue
            }

            XCTAssertEqual(restartCount, 1)
            XCTAssertEqual(display.navigations, [.restartCollection])
            XCTAssertEqual(session.startPagePosition(), .initial)
            XCTAssertFalse(session.isInsertedWidgetToken(pagePosition: .initial))
            XCTAssertFalse(session.canRender(pagePosition: .initial.advanced(by: -1)))
            for (index, token) in tokens.prefix(4).enumerated() {
                let page = PlayerPagePosition.initial.advanced(by: index)
                XCTAssertEqual(session.getToken(pagePosition: page).id, token.id)
                XCTAssertEqual(session.markViewed(pagePosition: page)?.tokenIndex, index)
            }
            await PlayerPersistenceUpdates.flush()
            let viewed = await tracker.viewed
            XCTAssertEqual(viewed.map(\.tokenId), tokens.prefix(4).map(\.id))
        }
    }

    func testWidgetAnchorDependencyWaitsForCommittedCollectionBrowse() throws {
        let item = try dependencyCollection()
        let otherID = try dependencyFreeCollectionID()
        let insertedToken = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: otherID, tokenIndex: 0))
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let session = registry.startSession(config: MobilePlayerConfig(
            initialItemId: item.id,
            widgetTokenInsertion: try dependencyAnchorInsertion(item: item, insertedToken: insertedToken)
        ))
        defer { session.stopAndDisconnect() }
        XCTAssertEqual(session.getToken(pagePosition: .initial).fullCollectionId, otherID)
        _ = session.markViewed(pagePosition: .initial)
        let preparation = try XCTUnwrap(session.prepareCollectionBrowse(containing: .initial))
        XCTAssertEqual(preparation.snapshot.collectionId, item.id)
        XCTAssertTrue(requests.isEmpty)
        let invalid = PlayerCollectionBrowsePreparation(
            sourcePagePosition: preparation.sourcePagePosition,
            snapshot: preparation.snapshot,
            focusedTokenIndex: preparation.focusedTokenIndex + 1,
            requiresWidgetInsertionExit: preparation.requiresWidgetInsertionExit
        )
        XCTAssertEqual(session.commitCollectionBrowse(preparation: invalid), .unavailable)
        XCTAssertTrue(requests.isEmpty)
        guard case .resolved(let position) = session.commitCollectionBrowse(preparation: preparation) else {
            return XCTFail("Expected the prepared collection to commit")
        }
        XCTAssertEqual(requests, [item.id])
        XCTAssertEqual(session.getToken(pagePosition: position).fullCollectionId, item.id)
        _ = session.markViewed(pagePosition: position)
        let repeated = try XCTUnwrap(session.prepareCollectionBrowse(containing: position))
        XCTAssertEqual(session.commitCollectionBrowse(preparation: repeated), .resolved(position))
        XCTAssertEqual(requests, [item.id])
    }

    func testSettledCollectionChangePreloadsOnceAndStopsAfterDisconnect() throws {
        let item = try dependencyCollection()
        let otherID = try dependencyFreeCollectionID()
        let insertedToken = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: otherID, tokenIndex: 0))
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let session = registry.startSession(config: MobilePlayerConfig(
            initialItemId: item.id,
            widgetTokenInsertion: try dependencyAnchorInsertion(item: item, insertedToken: insertedToken)
        ))
        let anchorPosition = PlayerPagePosition(position: 1)
        XCTAssertEqual(session.getToken(pagePosition: anchorPosition).fullCollectionId, item.id)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertNotNil(session.markViewed(pagePosition: anchorPosition))
        XCTAssertEqual(requests, [item.id])
        XCTAssertNotNil(session.markViewed(pagePosition: anchorPosition))
        XCTAssertEqual(requests, [item.id])
        let preparation = try XCTUnwrap(session.prepareCollectionBrowse(containing: anchorPosition))
        session.stopAndDisconnect()
        XCTAssertNil(session.markViewed(pagePosition: anchorPosition))
        XCTAssertEqual(session.commitCollectionBrowse(preparation: preparation), .unavailable)
        XCTAssertEqual(requests, [item.id])
    }

    func testSessionsWithSharedConfigIDKeepIndependentStateAndDisplays() throws {
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in
                    MobilePlaybackSessionTestViewingTracker()
                },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let (firstCollectionID, secondCollectionID) = try testCollectionIDs()
        let sharedConfigID = UUID()
        let firstSession = registry.startSession(
            config: MobilePlayerConfig(
                id: sharedConfigID,
                initialItemId: firstCollectionID
            )
        )
        let secondSession = registry.startSession(
            config: MobilePlayerConfig(
                id: sharedConfigID,
                initialItemId: secondCollectionID
            )
        )
        let firstDisplay = MobilePlaybackSessionTestDisplay()
        let secondDisplay = MobilePlaybackSessionTestDisplay()
        firstSession.attach(display: firstDisplay)
        secondSession.attach(display: secondDisplay)

        XCTAssertEqual(
            firstSession.collectionBrowseSnapshot()?.collectionId,
            firstCollectionID
        )
        XCTAssertEqual(
            secondSession.collectionBrowseSnapshot()?.collectionId,
            secondCollectionID
        )

        firstSession.goForward()

        XCTAssertEqual(firstDisplay.navigations.count, 1)
        switch try XCTUnwrap(firstDisplay.navigations.first) {
        case .forward:
            break
        case .back, .restartCollection:
            XCTFail("First session routed an unexpected navigation")
        }
        XCTAssertTrue(secondDisplay.navigations.isEmpty)

        firstSession.stopAndDisconnect()
        secondSession.stopAndDisconnect()
    }

    func testDisconnectedSessionReturnsFallbacksAndRejectsActions() async throws {
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in
                    MobilePlaybackSessionTestViewingTracker()
                },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let (collectionID, _) = try testCollectionIDs()
        let session = registry.startSession(
            config: MobilePlayerConfig(initialItemId: collectionID)
        )
        let display = MobilePlaybackSessionTestDisplay()
        session.attach(display: display)
        let preparation = try XCTUnwrap(
            session.prepareCollectionBrowse(containing: .initial)
        )

        session.stopAndDisconnect()
        session.goForward()
        session.goBack()
        session.restartCollection()

        XCTAssertEqual(display.flushCount, 1)
        XCTAssertTrue(display.navigations.isEmpty)
        XCTAssertEqual(session.getToken(pagePosition: .initial), .empty)
        XCTAssertFalse(session.canRender(pagePosition: .initial))
        XCTAssertNil(session.pageLabel(pagePosition: .initial))
        XCTAssertFalse(
            session.isInsertedWidgetToken(pagePosition: .initial)
        )
        XCTAssertNil(session.collectionBrowseSnapshot())
        XCTAssertNil(session.prepareCollectionBrowse(containing: .initial))
        XCTAssertEqual(
            session.commitCollectionBrowse(preparation: preparation),
            .unavailable
        )
        XCTAssertNil(
            session.collectionBrowseThumbnailDescriptor(
                pagePosition: .initial
            )
        )
        let layoutState = session.layoutInteractionState(
            displayMode: .onePerPage,
            pagePosition: .initial,
            collectionBrowserAvailable: true
        )
        XCTAssertFalse(layoutState.collectionBrowserAvailable)
        XCTAssertNil(layoutState.currentDescriptor)
        XCTAssertNil(
            session.prepareDownloadableMediaWindow(
                pagePosition: .initial,
                direction: .forward
            )
        )
        session.prepareCollectionBrowseThumbnailWindow(.init(
            tokenIndex: 0, direction: .forward, prefetchStride: 1, columnCount: 1
        ))
        XCTAssertNil(
            session.downloadableMediaDescriptor(pagePosition: .initial)
        )
        XCTAssertFalse(
            session.hasNavigationDestination(
                from: .initial,
                direction: .forward
            )
        )
        XCTAssertNil(session.markViewed(pagePosition: .initial))
        XCTAssertNil(
            session.progress(
                pagePosition: .initial,
                resolvedToken: .empty
            )
        )
        let shareItem = await session.downloadedFileShareItem(
            pagePosition: .initial
        )
        XCTAssertNil(shareItem)
        XCTAssertEqual(session.startPagePosition(), .initial)
    }

    func testStopsSessionsByIdentityAndPreservesCacheCleanupPolicy() {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        var clearedOwnerIDs = [UUID]()
        var cancelAllCount = 0
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in tracker },
                clearActiveMediaWindow: { clearedOwnerIDs.append($0) },
                cancelAllMediaDownloads: { cancelAllCount += 1 }
            )
        )
        let firstSession = registry.startSession(config: MobilePlayerConfig())
        let secondSession = registry.startSession(config: MobilePlayerConfig())
        let thirdSession = registry.startSession(config: MobilePlayerConfig())
        let firstDisplay = MobilePlaybackSessionTestDisplay()
        let secondDisplay = MobilePlaybackSessionTestDisplay()
        let thirdDisplay = MobilePlaybackSessionTestDisplay()
        firstSession.attach(display: firstDisplay)
        secondSession.attach(display: secondDisplay)
        thirdSession.attach(display: thirdDisplay)

        firstSession.stopAndDisconnect()

        XCTAssertEqual(firstDisplay.flushCount, 1)
        XCTAssertEqual(registry.activeSessionCount, 2)
        XCTAssertEqual(clearedOwnerIDs.count, 1)
        XCTAssertEqual(cancelAllCount, 0)

        secondSession.stopAndDisconnect()

        XCTAssertEqual(secondDisplay.flushCount, 1)
        XCTAssertEqual(registry.activeSessionCount, 1)
        XCTAssertEqual(clearedOwnerIDs.count, 2)
        XCTAssertEqual(Set(clearedOwnerIDs).count, 2)
        XCTAssertEqual(cancelAllCount, 0)

        thirdSession.stopAndDisconnect()
        thirdSession.stopAndDisconnect()

        XCTAssertEqual(thirdDisplay.flushCount, 1)
        XCTAssertEqual(registry.activeSessionCount, 0)
        XCTAssertEqual(clearedOwnerIDs.count, 2)
        XCTAssertEqual(cancelAllCount, 1)
    }

    func testCancellingRestartDuringPreparationPreservesUnresolvedRestoration() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            makeViewingSessionTracker: { _ in tracker },
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {}
        ))
        let session = registry.startSession(config: MobilePlayerConfig(
            initialItemId: try dependencyFreeCollectionID(),
            initialTokenId: "removed-token"
        ))
        defer { session.stopAndDisconnect() }
        let display = MobilePlaybackSessionTestDisplay()
        session.attach(display: display)
        XCTAssertNil(session.markViewed(pagePosition: .initial))
        let restart = try XCTUnwrap(session.restartCollection())
        guard await waitUntilPrepareStarted(tracker) else {
            restart.cancel()
            await tracker.cancelPreparedRestart()
            return XCTFail("Restart preparation did not start")
        }

        restart.cancel()
        await tracker.resumePreparedRestart()
        await restart.value
        XCTAssertTrue(display.navigations.isEmpty)
        XCTAssertNil(session.markViewed(pagePosition: .initial))
        await PlayerPersistenceUpdates.flush()
        let restartCount = await tracker.restartCount
        XCTAssertEqual(restartCount, 0)
    }

    func testPendingRestartDoesNotRetainOrNavigateReplacedDisplay() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in tracker },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let session = registry.startSession(config: MobilePlayerConfig(
            initialItemId: try dependencyFreeCollectionID(),
            initialTokenId: "removed-token"
        ))
        var originalDisplay: MobilePlaybackSessionTestDisplay? =
            MobilePlaybackSessionTestDisplay()
        let originalDisplayReference =
            MobilePlaybackSessionTestWeakDisplayReference(originalDisplay)
        session.attach(display: originalDisplay!)
        let restartTask = try XCTUnwrap(session.restartCollection())
        guard await waitUntilPrepareStarted(tracker) else {
            session.stopAndDisconnect()
            await tracker.cancelPreparedRestart()
            restartTask.cancel()
            XCTFail("Restart preparation did not start")
            return
        }
        let replacementDisplay = MobilePlaybackSessionTestDisplay()
        session.attach(display: replacementDisplay)

        originalDisplay = nil
        XCTAssertNil(originalDisplayReference.value)
        await tracker.resumePreparedRestart()
        await restartTask.value

        XCTAssertTrue(replacementDisplay.navigations.isEmpty)
        XCTAssertNil(session.markViewed(pagePosition: .initial))
        session.stopAndDisconnect()
    }

    func testPendingRestartCannotNavigateAfterDisconnect() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in tracker },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let session = registry.startSession(config: MobilePlayerConfig())
        let display = MobilePlaybackSessionTestDisplay()
        session.attach(display: display)
        let restartTask = try XCTUnwrap(session.restartCollection())
        guard await waitUntilPrepareStarted(tracker) else {
            session.stopAndDisconnect()
            await tracker.cancelPreparedRestart()
            restartTask.cancel()
            XCTFail("Restart preparation did not start")
            return
        }

        session.stopAndDisconnect()
        await tracker.resumePreparedRestart()
        await restartTask.value

        XCTAssertEqual(display.flushCount, 1)
        XCTAssertTrue(display.navigations.isEmpty)
        XCTAssertEqual(registry.activeSessionCount, 0)
    }

    func testThumbnailWindowPreparationCancellationRejectsPendingTask()
        async throws {
        let collectionID = try testCollectionIDs().0
        let preparationStarted = expectation(
            description: "Thumbnail preparation started"
        )
        let planner = MobilePlaybackSessionTestThumbnailWindowPlanner(
            startedExpectation: preparationStarted
        )
        var applicationChecks = 0
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in
                    MobilePlaybackSessionTestViewingTracker()
                },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {},
                makeThumbnailPlanner: { planner },
                installDownloadableMediaWindow: { _, _ in
                    applicationChecks += 1
                }
            )
        )
        let session = registry.startSession(
            config: MobilePlayerConfig(initialItemId: collectionID)
        )
        var completions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        session.prepareCollectionBrowseThumbnailWindow(
            .init(tokenIndex: 0, direction: .forward, prefetchStride: 9, columnCount: 5, quality: .smallThumbnail),
            completion: { completions.append($0) }
        )
        await fulfillment(of: [preparationStarted], timeout: 1)

        session.cancelPendingCollectionBrowseThumbnailWindowPreparation()
        XCTAssertEqual(completions, [.superseded])
        await planner.resume()

        XCTAssertEqual(completions, [.superseded])
        XCTAssertEqual(applicationChecks, 0)
        session.stopAndDisconnect()
    }

    func testThumbnailWindowPreparationReportsPlannedAndUnavailable()
        async throws {
        let collectionID = try testCollectionIDs().0
        let imageSourcesCache = CollectionBrowseImageSourcesCache {
            snapshot, tokenIndex in
            let descriptor = CollectionCatalogDownloadableMediaDescriptor(
                collectionId: snapshot.collectionId,
                tokenId: String(tokenIndex),
                tokenIndex: tokenIndex,
                media: .staticImage(
                    url: URL(
                        fileURLWithPath:
                            "/session-result/\(tokenIndex).webp"
                    ),
                    fileExtension: "webp"
                ),
                purpose: .collectionBrowserThumbnail
            )
            return CollectionBrowseImageSources(
                smallThumbnailDescriptor: descriptor,
                thumbnailDescriptor: descriptor,
                largeDescriptor: descriptor
            )
        }
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            makeViewingSessionTracker: { _ in
                MobilePlaybackSessionTestViewingTracker()
            },
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            makeThumbnailPlanner: {
                CollectionBrowseThumbnailWindowPlanner(imageSourcesCache: imageSourcesCache)
            },
            installDownloadableMediaWindow: { _, _ in
                XCTFail("A planned window must not be installed")
            }
        ))
        let session = registry.startSession(
            config: MobilePlayerConfig(initialItemId: collectionID)
        )
        var plannedCompletions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        let plannedCompletion = expectation(description: "Window planned")

        prepareTestThumbnailWindow(
            on: session,
            completion: {
                plannedCompletions.append($0)
                plannedCompletion.fulfill()
            },
            shouldApply: { false }
        )

        await fulfillment(of: [plannedCompletion], timeout: 1)
        XCTAssertEqual(plannedCompletions, [.planned])
        session.stopAndDisconnect()

        let unavailableCache = CollectionBrowseImageSourcesCache {
            _, _ in nil
        }
        let unavailableRegistry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in
                    MobilePlaybackSessionTestViewingTracker()
                },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {},
                makeThumbnailPlanner: {
                    CollectionBrowseThumbnailWindowPlanner(imageSourcesCache: unavailableCache)
                },
                installDownloadableMediaWindow: { _, _ in
                    XCTFail("An unavailable window must not be installed")
                }
            )
        )
        let unavailableSession = unavailableRegistry.startSession(
            config: MobilePlayerConfig(initialItemId: collectionID)
        )
        var unavailableCompletions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        let unavailableCompletion = expectation(
            description: "Window unavailable"
        )

        prepareTestThumbnailWindow(
            on: unavailableSession,
            completion: {
                unavailableCompletions.append($0)
                unavailableCompletion.fulfill()
            }
        )

        await fulfillment(of: [unavailableCompletion], timeout: 1)
        XCTAssertEqual(unavailableCompletions, [.unavailable])
        unavailableSession.stopAndDisconnect()
    }

    func testThumbnailWindowPreparationOrderingAcrossSessions()
        async throws {
        let newerCommitted = try await thumbnailWindowOrderingResult(
            cancelsNewerPreparation: false
        )
        XCTAssertEqual(newerCommitted.newerCompletions, [.committed])
        XCTAssertEqual(newerCommitted.olderCompletions, [.planned])
        XCTAssertEqual(
            newerCommitted.installedCollectionIDs,
            [newerCommitted.newerCollectionID]
        )

        let newerCancelled = try await thumbnailWindowOrderingResult(
            cancelsNewerPreparation: true
        )
        XCTAssertEqual(newerCancelled.newerCompletions, [.superseded])
        XCTAssertEqual(newerCancelled.olderCompletions, [.committed])
        XCTAssertEqual(
            newerCancelled.installedCollectionIDs,
            [newerCancelled.olderCollectionID]
        )
    }

    func testThumbnailWindowReplacementIsReentrantSafe() async throws {
        let collectionID = try testCollectionIDs().0
        let imageSourcesCache = CollectionBrowseImageSourcesCache {
            snapshot, tokenIndex in
            let descriptor = CollectionCatalogDownloadableMediaDescriptor(
                collectionId: snapshot.collectionId,
                tokenId: String(tokenIndex),
                tokenIndex: tokenIndex,
                media: .staticImage(
                    url: URL(
                        fileURLWithPath:
                            "/session-reentrant/\(tokenIndex).webp"
                    ),
                    fileExtension: "webp"
                ),
                purpose: .collectionBrowserThumbnail
            )
            return CollectionBrowseImageSources(
                smallThumbnailDescriptor: descriptor,
                thumbnailDescriptor: descriptor,
                largeDescriptor: descriptor
            )
        }
        let planner = CollectionBrowseThumbnailWindowPlanner(
            imageSourcesCache: imageSourcesCache
        )
        var installedTokenIndices = [Int]()
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in
                    MobilePlaybackSessionTestViewingTracker()
                },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {},
                makeThumbnailPlanner: { planner },
                installDownloadableMediaWindow: { window, _ in
                    installedTokenIndices.append(
                        window.currentDescriptor.tokenIndex
                    )
                }
            )
        )
        let session = registry.startSession(
            config: MobilePlayerConfig(initialItemId: collectionID)
        )
        var firstCompletions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        var secondCompletions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        var thirdCompletions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        let firstCompletion = expectation(description: "First window superseded")
        let secondCompletion = expectation(description: "Second window superseded")
        let thirdCompletion = expectation(description: "Third window committed")
        var thirdPreparationStarted = false
        prepareTestThumbnailWindow(
            on: session,
            tokenIndex: 0,
            completion: { result in
                firstCompletions.append(result)
                firstCompletion.fulfill()
                guard result == .superseded,
                      !thirdPreparationStarted else { return }
                thirdPreparationStarted = true
                self.prepareTestThumbnailWindow(
                    on: session,
                    tokenIndex: 0,
                    completion: {
                        thirdCompletions.append($0)
                        thirdCompletion.fulfill()
                    }
                )
            }
        )
        prepareTestThumbnailWindow(
            on: session,
            tokenIndex: 0,
            completion: {
                secondCompletions.append($0)
                secondCompletion.fulfill()
            }
        )

        await fulfillment(
            of: [firstCompletion, secondCompletion, thirdCompletion],
            timeout: 1
        )

        XCTAssertEqual(firstCompletions, [.superseded])
        XCTAssertEqual(secondCompletions, [.superseded])
        XCTAssertEqual(thirdCompletions, [.committed])
        XCTAssertEqual(installedTokenIndices, [0])
        session.stopAndDisconnect()
    }

    private func thumbnailWindowOrderingResult(
        cancelsNewerPreparation: Bool
    ) async throws -> (
        olderCollectionID: String,
        newerCollectionID: String,
        olderCompletions: [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ],
        newerCompletions: [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ],
        installedCollectionIDs: [String]
    ) {
        let (olderCollectionID, newerCollectionID) = try testCollectionIDs()
        let olderStarted = expectation(description: "Older preparation started")
        let newerStarted = expectation(description: "Newer preparation started")
        let olderPlanner = MobilePlaybackSessionTestThumbnailWindowPlanner(
            startedExpectation: olderStarted
        )
        let newerPlanner = MobilePlaybackSessionTestThumbnailWindowPlanner(
            startedExpectation: newerStarted
        )
        var planners = [olderPlanner, newerPlanner]
        var installedCollectionIDs = [String]()
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                makeViewingSessionTracker: { _ in
                    MobilePlaybackSessionTestViewingTracker()
                },
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {},
                makeThumbnailPlanner: { planners.removeFirst() },
                installDownloadableMediaWindow: { window, _ in
                    installedCollectionIDs.append(
                        window.currentDescriptor.collectionId
                    )
                }
            )
        )
        let olderSession = registry.startSession(
            config: MobilePlayerConfig(initialItemId: olderCollectionID)
        )
        let newerSession = registry.startSession(
            config: MobilePlayerConfig(initialItemId: newerCollectionID)
        )
        var olderCompletions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        var newerCompletions = [
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ]()
        let olderCompletion = expectation(description: "Older window completed")
        let newerCompletion = expectation(description: "Newer window completed")
        prepareTestThumbnailWindow(
            on: olderSession,
            completion: {
                olderCompletions.append($0)
                olderCompletion.fulfill()
            }
        )
        await fulfillment(of: [olderStarted], timeout: 1)
        prepareTestThumbnailWindow(
            on: newerSession,
            completion: {
                newerCompletions.append($0)
                newerCompletion.fulfill()
            }
        )
        await fulfillment(of: [newerStarted], timeout: 1)

        if cancelsNewerPreparation {
            newerSession
                .cancelPendingCollectionBrowseThumbnailWindowPreparation()
        }
        await newerPlanner.resume()
        await fulfillment(of: [newerCompletion], timeout: 1)
        await olderPlanner.resume()
        await fulfillment(of: [olderCompletion], timeout: 1)
        olderSession.stopAndDisconnect()
        newerSession.stopAndDisconnect()

        return (
            olderCollectionID,
            newerCollectionID,
            olderCompletions,
            newerCompletions,
            installedCollectionIDs
        )
    }

    private func prepareTestThumbnailWindow(
        on session: MobilePlaybackSession,
        tokenIndex: Int = 0,
        completion: @escaping @MainActor (
            MobileCollectionBrowseThumbnailWindowPreparationResult
        ) -> Void,
        shouldApply: @escaping @MainActor () -> Bool = { true }
    ) {
        session.prepareCollectionBrowseThumbnailWindow(
            .init(
                tokenIndex: tokenIndex, direction: .forward, prefetchStride: 9,
                columnCount: 5, quality: .smallThumbnail
            ),
            shouldApply: shouldApply,
            completion: completion
        )
    }

    private func waitUntilPrepareStarted(
        _ tracker: MobilePlaybackSessionTestViewingTracker
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await tracker.waitUntilPrepareStarted()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return false
            }
            let didStart = await group.next() ?? false
            group.cancelAll()
            return didStart
        }
    }
}

@MainActor
extension MobilePlaybackSessionTests {
    func testPrewarmedTokenMatchesOnlyItsPreparedCollectionWithoutRetainingIt() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data(#"{"version":2,"count":2,"firstId":"700"}"#.utf8))
        weak var original: PreparedCollection?
        let warmed: PlayerTokenPrewarmer.PreparedToken
        do {
            let prepared = PreparedCollection(item: item, tokens: tokens)
            original = prepared
            let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
            warmed = try XCTUnwrap(PlayerTokenPrewarmer.PreparedToken(source: source, tokenId: "701"))
            XCTAssertEqual(warmed.token(for: source)?.id, "701")
            XCTAssertEqual(warmed.token(for: source)?.tokenIndex, 1)
        }
        XCTAssertNil(original)
        let replacement = try CollectionTokens(data: Data(#"{"version":2,"count":2,"firstId":"900"}"#.utf8))
        let reopened = CollectionCatalog.Source(id: item.id, preparedCollection: PreparedCollection(item: item, tokens: replacement))
        XCTAssertNil(warmed.token(for: reopened))
        XCTAssertEqual(reopened.generateToken(at: 1)?.id, "901")
    }

    func testPrewarmedRangedNativeTokenNeedsNoManifest() throws {
        let source = CollectionCatalog.Source(id: NativeMetalCardRenderKind.cardNft2.collectionId)
        XCTAssertNil(source.preparedCollection)
        let warmed = try XCTUnwrap(PlayerTokenPrewarmer.PreparedToken(source: source, tokenId: nil))
        XCTAssertEqual(warmed.token(for: source)?.id, "1")
        XCTAssertEqual(warmed.token(for: source)?.nativeMetalCardRenderKind, .cardNft2)
    }
}
