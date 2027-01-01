// ∅ 2026 lil org

import UIKit
import PlayerMedia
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

    func beginRestart(update: PlayerContinueViewingUpdate?, firstTokenIndex: Int) async {
        restartCount += 1
    }

    func markViewed(_ progress: PlayerViewingProgress) async {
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

private extension MobilePlaybackSessionRegistry {
    func startTestSession(
        config: PlayerPlaybackConfiguration,
        tracker: MobilePlaybackSessionTestViewingTracker = .init()
    ) -> MobilePlaybackSession {
        startSession(playback: .init(config: config, tracker: tracker))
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
        let descriptor = PlayerMediaDescriptor(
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
    var onFlush: (() -> Void)?

    func navigate(_ direction: PlaybackNavigationDirection) {
        navigations.append(direction)
    }

    func getCurrentPagePosition() -> PlayerPagePosition {
        pagePosition
    }

    func flushPendingViewingProgress() {
        flushCount += 1
        onFlush?()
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

    private func browserCollectionID(_ slug: String) throws -> String {
        let id = try prepareCollectionFixture(slug).item.id
        XCTAssertTrue(PlayerCollectionBrowserSupport.isAvailable(forCollectionId: id))
        return id
    }

    private func dependencyFreeCollectionID() throws -> String {
        let id = try browserCollectionID("landscape_sublime")
        XCTAssertFalse(TokenGenerator.needsArtworkPreparation(collectionId: id))
        XCTAssertGreaterThanOrEqual(CollectionCatalog.tokenCount(specificCollectionId: id), 4)
        return id
    }

    private func unresolvedConfiguration() async throws -> PlayerPlaybackConfiguration {
        let source = CollectionCatalog.Source(id: try dependencyFreeCollectionID())
        let token = try XCTUnwrap(source.generateToken(at: 0))
        let progress = PlayerViewingProgress(
            collectionId: source.id, collectionName: token.collectionName, tokenId: "removed-token",
            tokenIndex: source.tokenCount, tokenCount: source.tokenCount + 1, updatedAt: .distantPast
        )
        return try await .init(source: source, start: .resume(progress))
    }

    private func dependencyRegistry(
        preload: @escaping @MainActor (String) -> Void
    ) -> MobilePlaybackSessionRegistry {
        MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            preloadArtworkDependency: preload
        ))
    }

    private func dependencyCollection() throws -> SuggestedItem {
        try prepareCollectionFixture("hypertype").item
    }

    private func dependencyAnchorInsertion(item: SuggestedItem) async throws -> PlayerWidgetTokenInsertion {
        let source = CollectionCatalog.Source(id: item.id)
        let anchor = try XCTUnwrap(source.generateToken(at: 2))
        let insertedToken = try XCTUnwrap(source.generateToken(at: 7))
        let progress = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: anchor.id,
            tokenIndex: 2, tokenCount: source.tokenCount, updatedAt: .distantPast
        )
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            source: source, widgetTokenId: insertedToken.id, progress: progress
        )
        return try XCTUnwrap(candidate)
    }

    func testArtworkDependencyPreloadStartsForActualCollectionEntries() async throws {
        let item = try dependencyCollection()
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let configurations = [
            try await PlayerPlaybackConfiguration.fixture(collectionId: item.id),
            try await PlayerPlaybackConfiguration.fixture(collectionId: item.id, index: 7),
            try await PlayerPlaybackConfiguration(source: .init(id: item.id), start: .widget(dependencyAnchorInsertion(item: item)))
        ]
        for (index, config) in configurations.enumerated() {
            let session = registry.startTestSession(config: config)
            XCTAssertTrue(session.isActive)
            XCTAssertEqual(requests, Array(repeating: item.id, count: index + 1))
            session.stopAndDisconnect()
        }
    }

    func testConfigurationRejectsProgressAndWidgetTokensFromAnotherCollection() async throws {
        let item = try dependencyCollection()
        let source = CollectionCatalog.Source(id: item.id)
        let other = CollectionCatalog.Source(id: try dependencyFreeCollectionID())
        let foreignToken = try XCTUnwrap(other.generateToken(at: 0))
        let foreignProgress = PlayerViewingProgress(
            collectionId: other.id, collectionName: foreignToken.collectionName, tokenId: foreignToken.id,
            tokenIndex: 0, tokenCount: other.tokenCount, updatedAt: .distantPast
        )
        await assertConfigurationFails(source: source, start: .resume(foreignProgress))

        let insertion = try await dependencyAnchorInsertion(item: item)
        await assertConfigurationFails(source: other, start: .widget(insertion))
        let mismatched = PlayerWidgetTokenInsertion(
            insertedToken: foreignToken, insertedTokenIndex: 0,
            anchorProgress: insertion.anchorProgress, isAnchorProgressResolved: true
        )
        await assertConfigurationFails(source: source, start: .widget(mismatched))
    }

    func testWidgetMustMatchThePinnedManifestAndAnchor() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        func source(_ suffix: String) throws -> CollectionCatalog.Source {
            let tokens = try CollectionTokens(data: Data("""
            {"version":2,"count":2,"firstId":"0","urlSuffix":["0.png","\(suffix)"]}
            """.utf8))
            return .init(id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens))
        }
        let original = try source("1.png")
        let replacement = try source("replaced.png")
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            source: original, widgetTokenId: "1", progress: nil
        )
        let insertion = try XCTUnwrap(candidate)
        let config = try await PlayerPlaybackConfiguration(source: original, start: .widget(insertion))
        XCTAssertEqual(config.initialToken, insertion.insertedToken)
        await assertConfigurationFails(source: replacement, start: .widget(insertion))

        let invalidAnchor = PlayerWidgetTokenInsertion(
            insertedToken: insertion.insertedToken, insertedTokenIndex: insertion.insertedTokenIndex,
            anchorProgress: .init(
                collectionId: item.id, collectionName: item.name, tokenId: "1", tokenIndex: 0, tokenCount: 2
            ),
            isAnchorProgressResolved: true
        )
        await assertConfigurationFails(source: original, start: .widget(invalidAnchor))
    }

    func testConfigurationRequiresAPlayableInitialToken() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        await assertConfigurationFails(source: .init(id: "missing-collection"))
        for manifest in [
            #"{"version":2,"count":0,"firstId":"0"}"#,
            #"{"version":2,"count":1,"firstId":"0","excludedMediaIndices":[0]}"#,
            #"{"version":2,"count":1,"firstId":"0"}"#
        ] {
            let tokens = try CollectionTokens(data: Data(manifest.utf8))
            let source = CollectionCatalog.Source(
                id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens)
            )
            await assertConfigurationFails(source: source)
        }
    }

    func testUnavailablePagesDoNotProducePlaceholderTokensOrProgress() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":2,"firstId":"0","urlSuffix":["first.png",null]}
        """.utf8))
        let source = CollectionCatalog.Source(
            id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens)
        )
        let session = PlayerPlaybackSession(config: try await .init(source: source))
        XCTAssertEqual(session.initialToken.id, "0")
        XCTAssertNil(session.destination(from: .initial, direction: .forward))
        for index in [-1, 1, 2, Int.max] {
            let position = PlayerPagePosition(position: index)
            XCTAssertFalse(session.canRender(pagePosition: position))
            XCTAssertNil(session.getToken(pagePosition: position))
            XCTAssertNil(session.page(at: position))
        }
        XCTAssertEqual(session.getToken(pagePosition: .initial), session.initialToken)
    }

    func testUnsupportedDownloadURLsLeaveGapsInFilteredPlaybackOrder() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":10,"firstId":"100","excludedMediaIndices":[1,5],
         "urlSuffix":["100.zip","101.gif","102.png","103.bin","104?ext=mp4","105.jpg",null,"107","108.webp","109.zip"]}
        """.utf8))
        let prepared = PreparedCollection(item: item, tokens: tokens)
        let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
        XCTAssertEqual(prepared.playbackCandidates, IndexSet([1, 3, 6]))
        XCTAssertEqual(source.tokenCount, 8)

        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "104",
            tokenIndex: 3, tokenCount: 8, updatedAt: .distantPast
        )
        let session = PlayerPlaybackSession(config: try await .init(source: source, start: .resume(saved)))
        XCTAssertEqual(session.playableTokenBounds, 1...6)
        XCTAssertEqual(session.pageBounds, -2...3)
        let middle = session.initialPage
        XCTAssertEqual(middle.token.id, "104")
        let first = try XCTUnwrap(session.page(at: try XCTUnwrap(middle.previousPosition)))
        let last = try XCTUnwrap(session.page(at: try XCTUnwrap(middle.nextPosition)))
        XCTAssertEqual(first.token.id, "102")
        XCTAssertEqual(first.position, session.startPagePosition)
        XCTAssertEqual(first.nextPosition, middle.position)
        XCTAssertEqual(last.token.id, "108")
        XCTAssertEqual(last.previousPosition, middle.position)
        XCTAssertTrue(last.isCollectionComplete)
        let progress = try XCTUnwrap(session.progress(for: last))
        XCTAssertEqual(progress.tokenIndex, 6)
        XCTAssertFalse(progress.isComplete)
        for index in [0, 2, 4, 5, 7] {
            let position = try XCTUnwrap(session.pagePosition(forTokenIndex: index))
            XCTAssertNil(session.page(at: position))
        }
    }

    func testWebPlaybackUsesHashesRegardlessOfDownloadURLsAndExclusions() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":3,"firstId":"700","hash":["first",null,"last"],
         "urlSuffix":["700.zip","701.png",null],"excludedMediaIndices":[0,2]}
        """.utf8))
        let prepared = PreparedCollection(item: item, tokens: tokens)
        XCTAssertEqual(prepared.playbackCandidates, IndexSet([0, 2]))
        let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
        let session = PlayerPlaybackSession(config: try await .init(source: source))
        XCTAssertEqual(session.playableTokenBounds, 0...2)
        let next = try XCTUnwrap(session.initialPage.nextPosition)
        XCTAssertEqual(session.page(at: next)?.token.id, "702")
    }

    func testImagePreloadMatchesTheNextPageAcrossUnavailableRows() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let data = Data(#"{"version":2,"count":3,"firstId":"0","urlSuffix":["0.gif",null,"2.gif"]}"#.utf8)
        let collection = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let session = PlayerPlaybackSession(config: try await .init(
            source: .init(id: item.id, preparedCollection: collection)
        ))
        let next = try XCTUnwrap(session.destination(from: .initial, direction: .forward))
        let target = try XCTUnwrap(session.getToken(pagePosition: next)?.downloadableMediaDescriptor)
        XCTAssertEqual(target.tokenIndex, 2)
        let window = try XCTUnwrap(session.downloadableMediaWindow(pagePosition: .initial, direction: .forward))
        let request = PlayerMediaSelection(window.currentDescriptor, adjacent: window.adjacentDescriptor)
        XCTAssertTrue(window.descriptors.contains(target))
        XCTAssertEqual(request.adjacentImage, target)
    }

    func testWebRowsWithoutHashesAreUnavailableForPlayback() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":4,"firstId":"700","hash":["hash-700",null,"","   "]}
        """.utf8))
        let prepared = PreparedCollection(item: item, tokens: tokens)
        let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
        let session = PlayerPlaybackSession(config: try await .init(source: source))
        XCTAssertEqual(session.initialToken.id, "700")
        XCTAssertNil(session.destination(from: .initial, direction: .forward))
        for index in 1..<source.tokenCount {
            let tokenId = tokens.items[index].id
            let page = try XCTUnwrap(session.pagePosition(forTokenIndex: index))
            XCTAssertFalse(session.canRender(pagePosition: page))
            XCTAssertNil(session.getToken(pagePosition: page))
            XCTAssertNil(session.page(at: page))
            let warmed = await PlayerTokenPrewarmer.PreparedToken(source: source, tokenId: tokenId)
            let widget = await CollectionCatalog.widgetTokenInsertion(source: source, widgetTokenId: tokenId, progress: nil)
            XCTAssertNil(warmed)
            XCTAssertNil(widget)
            XCTAssertNil(TokenGenerator.webGenerativeToken(
                specificCollectionId: item.id, tokenIndex: index, preparedCollection: prepared
            ))
        }

        let saved = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "701",
            tokenIndex: 1, tokenCount: source.tokenCount, updatedAt: .distantPast
        )
        let resumed = PlayerPlaybackSession(config: try await .init(source: source, start: .resume(saved)))
        XCTAssertEqual(resumed.initialToken.id, "700")
        XCTAssertNil(resumed.progress(for: resumed.initialPage))
    }

    private func sparseWebCollection() throws -> (CollectionCatalog.Source, PlayerViewingProgress) {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        var hashes = [String?](repeating: nil, count: 8_195)
        hashes[1] = " "
        hashes[2] = "first"
        hashes[4_095] = ""
        hashes[4_096] = "middle"
        hashes[4_097] = "\n"
        hashes[8_192] = "last"
        hashes[8_193] = "  "
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": hashes.count, "firstId": "0", "hash": hashes
        ])
        let prepared = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
        let progress = PlayerViewingProgress(
            collectionId: item.id, collectionName: item.name, tokenId: "4096",
            tokenIndex: 4_096, tokenCount: hashes.count, updatedAt: .distantPast
        )
        return (source, progress)
    }

    func testTokenLookupCachesThePageAndKeepsItAcrossUnavailableRows() async throws {
        let (source, progress) = try sparseWebCollection()
        let session = PlayerPlaybackSession(config: try await .init(source: source, start: .resume(progress)))
        let next = try XCTUnwrap(session.initialPage.nextPosition)
        XCTAssertNil(session.cachedPage(at: next))

        let token = try XCTUnwrap(session.getToken(pagePosition: next))
        let cached = try XCTUnwrap(session.cachedPage(at: next))
        XCTAssertEqual(cached.token, token)
        XCTAssertNil(session.getToken(pagePosition: next.advanced(by: -1)))
        XCTAssertEqual(session.cachedPage(at: next), cached)
        XCTAssertEqual(session.page(at: next), cached)
    }

    func testSparseWebResumeKeepsCatalogPositionsAndSkipsUnavailableRowsBothWays() async throws {
        let (source, progress) = try sparseWebCollection()
        let session = PlayerPlaybackSession(config: try await .init(source: source, start: .resume(progress)))
        let middle = session.initialPage
        XCTAssertEqual(session.playableTokenBounds, 2...8_192)
        XCTAssertEqual(session.pageBounds, -4_094...4_096)
        XCTAssertEqual(middle.context.tokenIndex, 4_096)
        XCTAssertEqual(middle.context.tokenCount, 8_195)
        let first = try XCTUnwrap(session.page(at: try XCTUnwrap(middle.previousPosition)))
        let last = try XCTUnwrap(session.page(at: try XCTUnwrap(middle.nextPosition)))
        XCTAssertEqual(first.position, session.startPagePosition)
        XCTAssertEqual(first.token.id, "2")
        XCTAssertNil(first.previousPosition)
        XCTAssertEqual(first.nextPosition, .initial)
        XCTAssertEqual(last.token.id, "8192")
        XCTAssertEqual(last.previousPosition, .initial)
        XCTAssertTrue(last.isCollectionComplete)
        let lastProgress = try XCTUnwrap(session.progress(for: last))
        XCTAssertFalse(lastProgress.isComplete)
        for index in [0, 1, 4_095, 4_097, 8_193, 8_194] {
            let position = try XCTUnwrap(session.pagePosition(forTokenIndex: index))
            XCTAssertFalse(session.canRender(pagePosition: position))
            XCTAssertNil(session.page(at: position))
        }
        let gap = try XCTUnwrap(session.pagePosition(forTokenIndex: 4_095))
        XCTAssertEqual(session.destination(from: gap, direction: .back), first.position)
        XCTAssertEqual(session.destination(from: gap, direction: .forward), middle.position)
    }

    func testSparseWebWidgetAndItsOrdinaryCopyHaveDistinctNeighborsUntilBrowserHandoff() async throws {
        let (source, progress) = try sparseWebCollection()
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            source: source, widgetTokenId: progress.tokenId, progress: progress
        )
        let insertion = try XCTUnwrap(candidate)
        let registry = dependencyRegistry { _ in }
        let session = registry.startTestSession(config: try await .init(source: source, start: .widget(insertion)))
        defer { session.stopAndDisconnect() }
        let widget = session.initialPage
        let first = try XCTUnwrap(session.page(at: session.startPagePosition()))
        let copy = try XCTUnwrap(session.page(at: try XCTUnwrap(widget.nextPosition)))
        XCTAssertEqual(first.context.tokenIndex, 2)
        XCTAssertEqual(first.nextPosition, widget.position)
        XCTAssertEqual(widget.previousPosition, first.position)
        XCTAssertTrue(widget.isInsertedWidgetToken)
        XCTAssertEqual(widget.token, copy.token)
        XCTAssertFalse(copy.isInsertedWidgetToken)
        XCTAssertEqual(copy.previousPosition, widget.position)
        XCTAssertEqual(copy.nextPosition?.position, 4_097)

        let preparation = try XCTUnwrap(session.prepareCollectionBrowse(containing: widget.position))
        XCTAssertEqual(session.commitCollectionBrowse(preparation: preparation), .resolved(.initial))
        let rebased = try XCTUnwrap(session.page(at: .initial))
        XCTAssertEqual(rebased.token, copy.token)
        XCTAssertFalse(rebased.isInsertedWidgetToken)
        XCTAssertEqual(rebased.previousPosition, first.position)
        XCTAssertEqual(rebased.nextPosition?.position, 4_096)
        XCTAssertEqual(session.destination(from: first.position, direction: .forward), rebased.position)
        XCTAssertNil(session.progress(for: widget))
        XCTAssertNil(session.progress(for: copy))
    }

    func testOtherCollectionsAndTokenPreparationDoNotRequestDependencies() async throws {
        let item = try dependencyCollection()
        let otherID = try dependencyFreeCollectionID()
        XCTAssertNotEqual(otherID, item.id)
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let session = registry.startTestSession(config: try await .fixture(collectionId: otherID))
        defer { session.stopAndDisconnect() }
        XCTAssertNotNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 0))
        XCTAssertNotNil(session.collectionBrowseSnapshot())
        XCTAssertNotNil(session.prepareCollectionBrowse(containing: .initial))
        _ = session.getToken(pagePosition: .initial)
        _ = session.markViewed(session.initialPage)
        XCTAssertTrue(requests.isEmpty)
    }

    func testPlaybackAndBrowserUseTheirOwnFilteredManifestAfterEviction() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "terraforms"))
        let other = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":4,"ids":["901","902","903","904"],"excludedMediaIndices":[0,2],
         "aspectRatio":[[1,1],[2,3],[1,1],[4,3]],
         "urlTemplate":{"value":"id","suffix":"?ext=html"}}
        """.utf8))
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1)
        weak var retained: PreparedCollection?
        var snapshot: PlayerCollectionBrowseSnapshot?
        var window: PlayerDownloadableMediaWindow?
        let thumbnails = CollectionBrowseImageSourcesCache()
        do {
            let progress = PlayerViewingProgress(
                collectionId: item.id, collectionName: item.name, tokenId: "904", tokenIndex: 3,
                tokenCount: 4, updatedAt: .distantPast
            )
            let session = PlayerPlaybackSession(config: try await .init(
                source: .init(id: item.id, preparedCollection: cache.install(tokens, for: item)),
                start: .resume(progress)
            ))
            retained = session.preparedCollection
            cache.install(tokens, for: other)
            XCTAssertNotNil(retained)
            XCTAssertEqual(session.getToken(pagePosition: .initial)?.id, "904")
            XCTAssertEqual(session.getToken(pagePosition: .initial.advanced(by: -1))?.id, "902")
            XCTAssertEqual(session.progress(for: session.initialPage)?.tokenIndex, 1)
            window = session.downloadableMediaWindow(pagePosition: .initial, direction: .backward)
            XCTAssertEqual(window?.descriptors.map(\.tokenId), ["904", "902"])
            snapshot = session.collectionBrowseSnapshot()
        }
        do {
            let browser = try XCTUnwrap(snapshot)
            XCTAssertTrue(browser.preparedCollection === retained)
            XCTAssertEqual(browser.itemCount, 2)
            XCTAssertEqual(browser.aspectRatioProfile, .variable([
                AspectRatio(width: 2, height: 3), AspectRatio(width: 4, height: 3)
            ]))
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
        func session(firstId: String) async throws -> PlayerPlaybackSession {
            let tokens = try CollectionTokens(data: CollectionTokenFixtures.twoTokenWebManifest(firstId: firstId))
            return PlayerPlaybackSession(config: try await .init(
                source: .init(id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens))
            ))
        }
        let first = try await session(firstId: "700")
        let second = try await session(firstId: "900")
        let secondToken = second.initialToken
        XCTAssertEqual(secondToken.id, "900")
        let firstToken = try XCTUnwrap(first.getToken(pagePosition: .initial.advanced(by: 1)))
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

    func testRestoringProgressUsesSavedIndexThenTokenIdentity() async throws {
        let collection = try prepareCollectionFixture("nouns")
        let item = collection.item
        let tokens = collection.tokens.items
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
            let source = PlayerPlaybackSession(config: try await .init(source: .init(id: item.id), start: .resume(progress)))
            XCTAssertEqual(source.getToken(pagePosition: .initial)?.id, expectedID)
            XCTAssertFalse(source.suppressesUnresolvedInitialProgress)
            XCTAssertEqual(source.progress(for: source.initialPage)?.tokenId, expectedID)
        }
    }

    func testUnresolvedRestoreDisplaysFirstTokenWithoutRecordingItUntilNavigation() async throws {
        let collection = try prepareCollectionFixture("nouns")
        let item = collection.item
        let tokens = collection.tokens.items
        let first = try XCTUnwrap(tokens.first)
        let progress = PlayerViewingProgress(
            collectionId: item.id,
            collectionName: item.name,
            tokenId: "removed-token",
            tokenIndex: tokens.count,
            tokenCount: tokens.count + 1,
            updatedAt: .distantPast
        )
        let source = PlayerPlaybackSession(config: try await .init(source: .init(id: item.id), start: .resume(progress)))
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        XCTAssertEqual(source.getToken(pagePosition: .initial)?.id, first.id)
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        XCTAssertNil(source.progress(for: source.initialPage))
        let next = PlayerPagePosition.initial.advanced(by: 1)
        let page = try XCTUnwrap(source.page(at: next))
        let preview = try XCTUnwrap(source.progress(for: page))
        XCTAssertEqual(preview.tokenIndex, 1)
        XCTAssertEqual(preview, source.progress(for: try XCTUnwrap(source.page(at: next))))
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        XCTAssertNil(source.progress(for: source.initialPage, hasViewedToEnd: true))
        source.acknowledgeIntentionalViewingPosition()
        XCTAssertFalse(source.suppressesUnresolvedInitialProgress)
        XCTAssertEqual(source.progress(for: source.initialPage)?.tokenId, first.id)
    }

    func testInitialSettlementWaitsForPresentationAndIsDiscardedOnEarlyDisconnect() async throws {
        let collectionID = try dependencyFreeCollectionID()
        for didAppear in [false, true] {
            let tracker = MobilePlaybackSessionTestViewingTracker()
            let registry = MobilePlaybackSessionRegistry(dependencies: .init(
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            ))
            let gate = PlayerPresentationRequestGate()
            let request = gate.begin()
            gate.stage(request, present: {}, persist: {})
            let session = registry.startTestSession(
                config: try await .init(source: .init(id: collectionID), presentation: request), tracker: tracker
            )
            let initial = try XCTUnwrap(session.markViewed(session.initialPage, hasViewedToEnd: true))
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
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {}
        ))
        let playback = PlayerPlaybackSession(config: try await unresolvedConfiguration(), tracker: tracker)
        let session = registry.startSession(playback: playback)
        defer { session.stopAndDisconnect() }
        let next = PlayerPagePosition.initial.advanced(by: 1)
        let page = try XCTUnwrap(session.page(at: next))
        let preview = try XCTUnwrap(session.progress(for: page))
        XCTAssertEqual(session.progress(for: page), preview)
        XCTAssertNil(session.page(at: .initial.advanced(by: -1)))
        XCTAssertNil(session.markViewed(session.initialPage))
        await PlayerPersistenceUpdates.flush()
        let beforeSettlement = await tracker.viewed
        XCTAssertTrue(beforeSettlement.isEmpty)
        XCTAssertTrue(playback.suppressesUnresolvedInitialProgress)

        XCTAssertEqual(session.markViewed(page), preview)
        XCTAssertFalse(playback.suppressesUnresolvedInitialProgress)
        let completion = try XCTUnwrap(session.markViewed(page, hasViewedToEnd: true))
        XCTAssertTrue(completion.hasBeenViewedToEnd)
        XCTAssertFalse(completion.isComplete)
        let first = try XCTUnwrap(session.markViewed(session.initialPage))
        await PlayerPersistenceUpdates.flush()
        let saved = await tracker.viewed
        XCTAssertEqual(saved.map(\.position), [preview, completion, first])
        XCTAssertEqual(saved.map(\.tokenIndex), [1, 1, 0])
        XCTAssertEqual(Set(saved.map(\.updatedAt)).count, 3)
        XCTAssertEqual(saved.map(\.updatedAt), saved.map(\.updatedAt).sorted())
    }

    func testWidgetPagePrefetchesTheSavedLastPageAndPreservesItsProgress() async throws {
        let collection = try prepareCollectionFixture("nouns")
        let item = collection.item
        let tokens = collection.tokens.items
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
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id,
            widgetTokenId: first.id,
            progress: anchor
        )
        let insertion = try XCTUnwrap(candidate)
        let source = PlayerPlaybackSession(config: try await .init(source: .init(id: item.id), start: .widget(insertion)))

        XCTAssertTrue(source.isInsertedWidgetToken(pagePosition: .initial))
        let progress = try XCTUnwrap(source.progress(for: source.initialPage))
        XCTAssertEqual(progress.tokenId, last.id)
        XCTAssertTrue(progress.isComplete)
        XCTAssertTrue(progress.hasViewedToEnd)
        XCTAssertEqual(progress, source.progress(for: source.initialPage))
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

    func testUnresolvedWidgetAnchorIsNeverRecordedAsAnAutomaticView() async throws {
        let collection = try prepareCollectionFixture("nouns")
        let item = collection.item
        let tokens = collection.tokens.items
        let saved = PlayerViewingProgress(
            collectionId: item.id,
            collectionName: item.name,
            tokenId: "removed-token",
            tokenIndex: tokens.count,
            tokenCount: tokens.count + 1,
            updatedAt: .distantPast
        )
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id,
            widgetTokenId: try XCTUnwrap(tokens.last).id,
            progress: saved
        )
        let insertion = try XCTUnwrap(candidate)
        let source = PlayerPlaybackSession(config: try await .init(source: .init(id: item.id), start: .widget(insertion)))
        XCTAssertNil(insertion.automaticAnchorProgress)
        XCTAssertNil(source.progress(for: source.initialPage))
        let next = PlayerPagePosition.initial.advanced(by: 1)
        XCTAssertEqual(source.progress(for: try XCTUnwrap(source.page(at: next)))?.tokenIndex, 0)
        XCTAssertTrue(source.suppressesUnresolvedInitialProgress)
        source.acknowledgeIntentionalViewingPosition()
        XCTAssertNil(source.progress(for: source.initialPage))
        XCTAssertEqual(source.progress(for: try XCTUnwrap(source.page(at: next)))?.tokenId, tokens.first?.id)
    }

    func testWidgetSettlementAndRevisitsNeverStampTheOpeningAnchorAgain() async throws {
        let item = try prepareCollectionFixture("nouns").item
        let widget = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 3))
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: widget.id, progress: nil
        )
        let insertion = try XCTUnwrap(candidate)
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {}
        ))
        let session = registry.startTestSession(
            config: try await .init(source: .init(id: item.id), start: .widget(insertion)), tracker: tracker
        )
        defer { session.stopAndDisconnect() }
        XCTAssertEqual(session.markViewed(session.initialPage), insertion.anchorProgress)
        XCTAssertEqual(session.markViewed(session.initialPage), insertion.anchorProgress)
        let realPage = try XCTUnwrap(session.markViewed(try XCTUnwrap(session.page(at: .initial.advanced(by: 2)))))
        XCTAssertEqual(realPage.tokenIndex, 1)
        XCTAssertEqual(session.markViewed(session.initialPage), insertion.anchorProgress)
        await PlayerPersistenceUpdates.flush()
        let events = await tracker.viewed
        XCTAssertEqual(events.map(\.position), [realPage])
    }

    func testWidgetRestartRestoresCatalogOrderOnlyAfterCommit() async throws {
        let collection = try prepareCollectionFixture("nouns")
        let item = collection.item
        let tokens = collection.tokens.items
        let widget = try XCTUnwrap(tokens.dropFirst(3).first)
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            collectionId: item.id, widgetTokenId: widget.id, progress: nil
        )
        let insertion = try XCTUnwrap(candidate)
        enum Outcome: CaseIterable { case cancelled, transitioning, committed }
        for outcome in Outcome.allCases {
            let tracker = MobilePlaybackSessionTestViewingTracker()
            let registry = MobilePlaybackSessionRegistry(dependencies: .init(
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            ))
            let session = registry.startTestSession(
                config: try await .init(source: .init(id: item.id), start: .widget(insertion)), tracker: tracker
            )
            defer { session.stopAndDisconnect() }
            let display = MobilePlaybackSessionTestDisplay()
            display.pagePosition = try XCTUnwrap(insertion.order.position(forTokenIndex: tokens.count - 1))
            session.attach(display: display)
            XCTAssertEqual(session.getToken(pagePosition: .initial)?.id, widget.id)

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
                let page = try XCTUnwrap(session.page(at: .initial.advanced(by: index)))
                XCTAssertEqual(page.token.id, token.id)
                XCTAssertEqual(session.markViewed(page)?.tokenIndex, index)
            }
            await PlayerPersistenceUpdates.flush()
            let viewed = await tracker.viewed
            XCTAssertEqual(viewed.map(\.tokenId), tokens.prefix(4).map(\.id))
        }
    }

    func testWidgetBrowseUsesTheOriginalDependencyAndCommitsOnlyItsAnchor() async throws {
        let item = try dependencyCollection()
        let insertion = try await dependencyAnchorInsertion(item: item)
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let session = registry.startTestSession(config: try await .init(source: .init(id: item.id), start: .widget(insertion)))
        defer { session.stopAndDisconnect() }
        XCTAssertEqual(requests, [item.id])
        XCTAssertEqual(session.getToken(pagePosition: .initial), insertion.insertedToken)
        _ = session.markViewed(session.initialPage)
        let preparation = try XCTUnwrap(session.prepareCollectionBrowse(containing: .initial))
        XCTAssertEqual(preparation.snapshot.collectionId, item.id)
        XCTAssertEqual(preparation.focusedTokenIndex, insertion.anchorTokenIndex)
        let invalid = PlayerCollectionBrowsePreparation(
            sourcePage: preparation.sourcePage,
            snapshot: preparation.snapshot,
            focusedTokenIndex: preparation.focusedTokenIndex + 1
        )
        XCTAssertEqual(session.commitCollectionBrowse(preparation: invalid), .unavailable)
        XCTAssertEqual(session.getToken(pagePosition: .initial), insertion.insertedToken)
        XCTAssertEqual(requests, [item.id])
        guard case .resolved(let position) = session.commitCollectionBrowse(preparation: preparation) else {
            return XCTFail("Expected the prepared collection to commit")
        }
        XCTAssertEqual(requests, [item.id])
        XCTAssertEqual(session.getToken(pagePosition: position)?.id, insertion.anchorProgress.tokenId)
        _ = session.markViewed(try XCTUnwrap(session.page(at: position)))
        let repeated = try XCTUnwrap(session.prepareCollectionBrowse(containing: position))
        XCTAssertEqual(session.commitCollectionBrowse(preparation: repeated), .resolved(position))
        XCTAssertEqual(requests, [item.id])
    }

    func testSettlingWidgetAnchorDoesNotPreloadAgainOrSaveAfterDisconnect() async throws {
        let item = try dependencyCollection()
        let insertion = try await dependencyAnchorInsertion(item: item)
        var requests = [String]()
        let registry = dependencyRegistry { requests.append($0) }
        let session = registry.startTestSession(config: try await .init(source: .init(id: item.id), start: .widget(insertion)))
        let anchorPosition = PlayerPagePosition(position: 1)
        let anchor = try XCTUnwrap(session.page(at: anchorPosition))
        XCTAssertEqual(anchor.token.id, insertion.anchorProgress.tokenId)
        XCTAssertEqual(requests, [item.id])
        XCTAssertNotNil(session.markViewed(anchor))
        XCTAssertEqual(requests, [item.id])
        XCTAssertNotNil(session.markViewed(anchor))
        XCTAssertEqual(requests, [item.id])
        let preparation = try XCTUnwrap(session.prepareCollectionBrowse(containing: anchorPosition))
        session.stopAndDisconnect()
        XCTAssertNil(session.markViewed(anchor))
        XCTAssertEqual(session.commitCollectionBrowse(preparation: preparation), .unavailable)
        XCTAssertEqual(requests, [item.id])
    }

    func testSnapshotsCannotCrossSessionsOrSurviveWidgetExitAtTheSamePosition() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns"))
        let data = Data(#"{"version":2,"count":3,"firstId":"0","urlSuffix":["a.png",null,"b.png"]}"#.utf8)
        let prepared = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
        let candidate = await CollectionCatalog.widgetTokenInsertion(
            source: source, widgetTokenId: "0", progress: nil
        )
        let insertion = try XCTUnwrap(candidate)
        let config = try await PlayerPlaybackConfiguration(source: source, start: .widget(insertion))
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let first = PlayerPlaybackSession(config: config, tracker: tracker)
        let second = PlayerPlaybackSession(config: config, tracker: tracker)
        let widget = first.initialPage
        let anchor = try XCTUnwrap(first.page(at: try XCTUnwrap(widget.nextPosition)))
        XCTAssertEqual(anchor.token, widget.token)
        XCTAssertEqual(anchor.bookmarkTarget, widget.bookmarkTarget)
        XCTAssertNotEqual(anchor, widget)
        XCTAssertNil(second.markViewed(anchor))
        XCTAssertNil(second.downloadableMediaWindow(for: widget, direction: .forward))
        XCTAssertEqual(first.downloadableMediaWindow(for: widget, direction: .forward)?.adjacentDescriptor?.tokenIndex, 0)

        let preparation = try XCTUnwrap(first.prepareCollectionBrowse(containing: widget.position))
        XCTAssertEqual(second.commitCollectionBrowse(preparation), .unavailable)
        XCTAssertEqual(second.page(at: .initial), second.initialPage)
        XCTAssertEqual(first.commitCollectionBrowse(preparation), .resolved(.initial))
        XCTAssertEqual(first.commitCollectionBrowse(preparation), .unavailable)
        let page = try XCTUnwrap(first.page(at: .initial))
        XCTAssertEqual(widget.token, page.token)
        XCTAssertEqual(widget.position, page.position)
        XCTAssertNotEqual(widget, page)
        XCTAssertNil(first.markViewed(anchor))
        XCTAssertNil(first.markViewed(widget))
        XCTAssertNil(first.downloadableMediaWindow(for: widget, direction: .forward))
        XCTAssertEqual(first.downloadableMediaWindow(for: page, direction: .forward)?.adjacentDescriptor?.tokenIndex, 2)
        XCTAssertEqual(first.markViewed(page)?.tokenIndex, 0)
        await PlayerPersistenceUpdates.flush()
        let viewed = await tracker.viewed
        XCTAssertEqual(viewed.map(\.tokenIndex), [0])
    }

    func testSessionsWithSharedConfigIDKeepIndependentStateAndDisplays() async throws {
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let firstCollectionID = try browserCollectionID("hyperhash")
        let secondCollectionID = try browserCollectionID("spectron")
        let sharedConfigID = UUID()
        let firstSession = registry.startTestSession(
            config: try await .fixture(collectionId: firstCollectionID, id: sharedConfigID)
        )
        let secondSession = registry.startTestSession(
            config: try await .fixture(collectionId: secondCollectionID, id: sharedConfigID)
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

    func testDisconnectedSessionReturnsNoTokenAndRejectsActions() async throws {
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let collectionID = try browserCollectionID("hyperhash")
        let session = registry.startTestSession(
            config: try await .fixture(collectionId: collectionID)
        )
        let display = MobilePlaybackSessionTestDisplay()
        session.attach(display: display)
        let preparation = try XCTUnwrap(
            session.prepareCollectionBrowse(containing: .initial)
        )

        let initial = try XCTUnwrap(session.page(at: .initial))
        session.stopAndDisconnect()
        session.goForward()
        session.goBack()
        session.restartCollection()

        XCTAssertEqual(display.flushCount, 1)
        XCTAssertTrue(display.navigations.isEmpty)
        XCTAssertNil(session.getToken(pagePosition: .initial))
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
        XCTAssertNil(session.destination(from: .initial, direction: .forward))
        XCTAssertNil(session.page(at: .initial))
        XCTAssertNil(session.markViewed(session.initialPage))
        XCTAssertNil(session.progress(for: initial))
        let shareItem = await session.downloadedFileShareItem(for: initial)
        XCTAssertNil(shareItem)
        XCTAssertEqual(session.startPagePosition(), .initial)
    }

    func testExternalDisplayUsesItsOwnSceneDelegate() {
        XCTAssertTrue(AppDelegate.configuration(for: .windowApplication).delegateClass === SceneDelegate.self)
        XCTAssertTrue(AppDelegate.configuration(for: .windowExternalDisplayNonInteractive).delegateClass === ExternalSceneDelegate.self)
    }

    func testIdleTimerStaysDisabledUntilLastPlayerCloses() async throws {
        let application = UIApplication.shared
        let original = application.isIdleTimerDisabled
        defer { application.isIdleTimerDisabled = original }
        application.isIdleTimerDisabled = false
        let config = try await PlayerPlaybackConfiguration.fixture(collectionId: dependencyFreeCollectionID())
        let first = MobilePlaybackController.shared.startSession(playback: .init(config: config))
        XCTAssertTrue(application.isIdleTimerDisabled)
        let second = MobilePlaybackController.shared.startSession(playback: .init(config: config))
        first.stopAndDisconnect()
        XCTAssertTrue(application.isIdleTimerDisabled)
        second.stopAndDisconnect()
        XCTAssertFalse(application.isIdleTimerDisabled)
    }

    func testStopsSessionsByIdentityAndPreservesCacheCleanupPolicy() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        var clearedOwnerIDs = [UUID]()
        var cancelAllCount = 0
        var activityChanges = [Bool]()
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                clearActiveMediaWindow: { clearedOwnerIDs.append($0) },
                cancelAllMediaDownloads: { cancelAllCount += 1 },
                setPlaybackActive: { activityChanges.append($0) }
            )
        )
        let config = try await PlayerPlaybackConfiguration.fixture(collectionId: dependencyFreeCollectionID())
        let firstSession = registry.startTestSession(config: config, tracker: tracker)
        let secondSession = registry.startTestSession(config: config, tracker: tracker)
        let thirdSession = registry.startTestSession(config: config, tracker: tracker)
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
        XCTAssertEqual(activityChanges, [true])

        thirdSession.stopAndDisconnect()
        thirdSession.stopAndDisconnect()

        XCTAssertEqual(thirdDisplay.flushCount, 1)
        XCTAssertEqual(registry.activeSessionCount, 0)
        XCTAssertEqual(clearedOwnerIDs.count, 2)
        XCTAssertEqual(cancelAllCount, 1)
        XCTAssertEqual(activityChanges, [true, false])

        registry.startTestSession(config: config, tracker: tracker).stopAndDisconnect()
        XCTAssertEqual(activityChanges, [true, false, true, false])
    }

    func testExternalDisplayRestoresOnlyActivePublishersInFocusOrder() async throws {
        var shown = [GeneratedToken?]()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            renderExternalDisplay: { item, replay in
                XCTAssertFalse(replay)
                shown.append(item?.token)
            }
        ))
        let config = try await PlayerPlaybackConfiguration.fixture(collectionId: dependencyFreeCollectionID())
        let first = registry.startTestSession(config: config)
        let second = registry.startTestSession(config: config)
        let third = registry.startTestSession(config: config)
        let a = config.initialToken
        let b = try XCTUnwrap(config.source.generateToken(at: 1))
        let c = try XCTUnwrap(config.source.generateToken(at: 2))
        let d = try XCTUnwrap(config.source.generateToken(at: 3))
        first.showOnExternalDisplay(a)
        second.showOnExternalDisplay(b)
        first.showOnExternalDisplay(c)
        third.showOnExternalDisplay(d)
        let unpublished = registry.startTestSession(config: config)
        let display = MobilePlaybackSessionTestDisplay()
        display.onFlush = { second.showOnExternalDisplay(a) }
        second.attach(display: display)
        second.stopAndDisconnect()
        second.showOnExternalDisplay(b)
        XCTAssertEqual(shown, [a, b, c, d])

        third.stopAndDisconnect()
        XCTAssertEqual(shown, [a, b, c, d, c])
        first.stopAndDisconnect()
        XCTAssertEqual(shown, [a, b, c, d, c, nil])
        unpublished.stopAndDisconnect()
        XCTAssertEqual(shown.count, 6)
    }

    func testPreloadRefreshCannotTakeOwnershipOfIdenticalArtwork() async throws {
        var shown = [ExternalDisplayItem?]()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            renderExternalDisplay: { item, _ in shown.append(item) }
        ))
        let config = try await PlayerPlaybackConfiguration.fixture(collectionId: browserCollectionID("landscape_sublime"))
        let first = registry.startTestSession(config: config)
        let second = registry.startTestSession(config: config)
        let token = config.initialToken
        let current = try XCTUnwrap(token.downloadableMediaDescriptor)
        let next = try XCTUnwrap(config.source.mediaDescriptor(at: 1))
        let request = PlayerMediaSelection(current, adjacent: next)
        first.showOnExternalDisplay(token)
        second.showOnExternalDisplay(token, media: PlayerMediaSelection(next, adjacent: current))
        first.showOnExternalDisplay(token, media: request, update: .preload)
        XCTAssertEqual(shown, [ExternalDisplayItem(token), ExternalDisplayItem(token)])
        second.stopAndDisconnect()
        XCTAssertEqual(shown.count, 3)
        let restored = try XCTUnwrap(shown.last ?? nil)
        XCTAssertEqual(restored.adjacentImage, next)
        first.showOnExternalDisplay(token, update: .preload)
        first.stopAndDisconnect()
        XCTAssertEqual(Array(shown.suffix(2)), [ExternalDisplayItem(token), nil])
    }

    func testCancellingRestartDuringPreparationPreservesUnresolvedRestoration() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(dependencies: .init(
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {}
        ))
        let session = registry.startTestSession(config: try await unresolvedConfiguration(), tracker: tracker)
        defer { session.stopAndDisconnect() }
        let display = MobilePlaybackSessionTestDisplay()
        session.attach(display: display)
        XCTAssertNil(session.markViewed(session.initialPage))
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
        XCTAssertNil(session.markViewed(session.initialPage))
        await PlayerPersistenceUpdates.flush()
        let restartCount = await tracker.restartCount
        XCTAssertEqual(restartCount, 0)
    }

    func testPendingRestartDoesNotRetainOrNavigateReplacedDisplay() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let session = registry.startTestSession(config: try await unresolvedConfiguration(), tracker: tracker)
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
        XCTAssertNil(session.markViewed(session.initialPage))
        session.stopAndDisconnect()
    }

    func testPendingRestartCannotNavigateAfterDisconnect() async throws {
        let tracker = MobilePlaybackSessionTestViewingTracker()
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {}
            )
        )
        let session = registry.startTestSession(
            config: try await .fixture(collectionId: dependencyFreeCollectionID()), tracker: tracker
        )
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
        let collectionID = try browserCollectionID("hyperhash")
        let preparationStarted = expectation(
            description: "Thumbnail preparation started"
        )
        let planner = MobilePlaybackSessionTestThumbnailWindowPlanner(
            startedExpectation: preparationStarted
        )
        var applicationChecks = 0
        let registry = MobilePlaybackSessionRegistry(
            dependencies: .init(
                clearActiveMediaWindow: { _ in },
                cancelAllMediaDownloads: {},
                makeThumbnailPlanner: { planner },
                installDownloadableMediaWindow: { _, _ in
                    applicationChecks += 1
                }
            )
        )
        let session = registry.startTestSession(
            config: try await .fixture(collectionId: collectionID)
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
        let collectionID = try browserCollectionID("hyperhash")
        let imageSourcesCache = CollectionBrowseImageSourcesCache {
            snapshot, tokenIndex in
            let descriptor = PlayerMediaDescriptor(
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
            clearActiveMediaWindow: { _ in },
            cancelAllMediaDownloads: {},
            makeThumbnailPlanner: {
                CollectionBrowseThumbnailWindowPlanner(imageSourcesCache: imageSourcesCache)
            },
            installDownloadableMediaWindow: { _, _ in
                XCTFail("A planned window must not be installed")
            }
        ))
        let session = registry.startTestSession(
            config: try await .fixture(collectionId: collectionID)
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
        let unavailableSession = unavailableRegistry.startTestSession(
            config: try await .fixture(collectionId: collectionID)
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
        let collectionID = try browserCollectionID("hyperhash")
        let imageSourcesCache = CollectionBrowseImageSourcesCache {
            snapshot, tokenIndex in
            let descriptor = PlayerMediaDescriptor(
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
        let session = registry.startTestSession(
            config: try await .fixture(collectionId: collectionID)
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
        let olderCollectionID = try browserCollectionID("hyperhash")
        let newerCollectionID = try browserCollectionID("spectron")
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
        let olderSession = registry.startTestSession(
            config: try await .fixture(collectionId: olderCollectionID)
        )
        let newerSession = registry.startTestSession(
            config: try await .fixture(collectionId: newerCollectionID)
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
    func testPrewarmingAndRestorationChooseTheSameDuplicateAndFallback() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":4,"ids":["duplicate","missing","duplicate","last"],
         "hash":["first",null,"second","last"]}
        """.utf8))
        let source = CollectionCatalog.Source(id: item.id, preparedCollection: PreparedCollection(item: item, tokens: tokens))
        for (saved, expected) in [(2, 2), (1, 0), (4, 0)] {
            let progress = PlayerViewingProgress(
                collectionId: item.id, collectionName: item.name, tokenId: "duplicate",
                tokenIndex: saved, tokenCount: 5, updatedAt: .distantPast
            )
            let warmed = await PlayerTokenPrewarmer.PreparedToken(
                source: source, tokenId: progress.tokenId, savedIndex: progress.tokenIndex
            )
            let config = try await PlayerPlaybackConfiguration(source: source, start: .resume(progress))
            XCTAssertEqual(config.initialToken.tokenIndex, expected)
            XCTAssertEqual(warmed?.token(for: source), config.initialToken)
        }
    }

    func testPrewarmedTokenMatchesOnlyItsPreparedCollectionWithoutRetainingIt() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let tokens = try CollectionTokens(data: CollectionTokenFixtures.twoTokenWebManifest(firstId: "700"))
        weak var original: PreparedCollection?
        let warmed: PlayerTokenPrewarmer.PreparedToken
        do {
            let prepared = PreparedCollection(item: item, tokens: tokens)
            original = prepared
            let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
            let preparedToken = await PlayerTokenPrewarmer.PreparedToken(source: source, tokenId: "701")
            warmed = try XCTUnwrap(preparedToken)
            XCTAssertEqual(warmed.token(for: source)?.id, "701")
            XCTAssertEqual(warmed.token(for: source)?.tokenIndex, 1)
        }
        XCTAssertNil(original)
        let replacement = try CollectionTokens(data: CollectionTokenFixtures.twoTokenWebManifest(firstId: "900"))
        let reopened = CollectionCatalog.Source(id: item.id, preparedCollection: PreparedCollection(item: item, tokens: replacement))
        XCTAssertNil(warmed.token(for: reopened))
        XCTAssertEqual(reopened.generateToken(at: 1)?.id, "901")
    }

    func testPrewarmedRangedNativeTokenNeedsNoManifest() async throws {
        let source = CollectionCatalog.Source(id: NativeMetalCardRenderKind.cardNft2.collectionId)
        XCTAssertNil(source.preparedCollection)
        let preparedToken = await PlayerTokenPrewarmer.PreparedToken(source: source, tokenId: nil)
        let warmed = try XCTUnwrap(preparedToken)
        XCTAssertEqual(warmed.token(for: source)?.id, "1")
        XCTAssertEqual(warmed.token(for: source)?.nativeMetalCardRenderKind, .cardNft2)
        let config = try await PlayerPlaybackConfiguration(source: source)
        XCTAssertEqual(config.initialToken, warmed.token(for: source))
        let session = PlayerPlaybackSession(config: config)
        XCTAssertEqual(session.getToken(pagePosition: .initial.advanced(by: 1))?.id, "2")
        XCTAssertNil(session.getToken(pagePosition: .initial.advanced(by: source.tokenCount)))
    }
}
