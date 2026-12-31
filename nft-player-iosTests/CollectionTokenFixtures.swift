import Foundation
import XCTest
import PlayerCatalog
import PlayerSync
@testable import nft_player_ios

nonisolated enum CollectionTokenFixtures {
    enum Failure: LocalizedError {
        case missingManifest(String)

        var errorDescription: String? {
            switch self {
            case .missingManifest(let name):
                "Missing collection fixture \(name). Run node scripts/hydrate-collection-test-manifests.mjs, then rebuild the test bundle."
            }
        }
    }

    static func url(collectionId: String) -> URL? {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId),
              item.manifestTokenCount != nil else { return nil }
        return Bundle(for: CollectionTokenFixtureTestCase.self).url(
            forResource: item.resourceName, withExtension: "json", subdirectory: "CollectionManifests"
        )
    }

    static func data(collectionId: String) throws -> Data {
        guard let url = url(collectionId: collectionId) else { throw Failure.missingManifest(collectionId) }
        return try Data(contentsOf: url)
    }

    static func tokens(collectionId: String) throws -> CollectionTokens {
        try CollectionTokens(data: data(collectionId: collectionId))
    }

    static func preparedCollection(collectionId: String) throws -> PreparedCollection {
        let item = try XCTUnwrap(SuggestedItemsService.scriptItem(collectionId: collectionId))
        return PreparedCollection(item: item, tokens: try tokens(collectionId: item.id))
    }

    static func source(collectionId: String) throws -> CollectionCatalog.Source {
        let prepared = try preparedCollection(collectionId: collectionId)
        return CollectionCatalog.Source(id: prepared.item.id, preparedCollection: prepared)
    }

    static func twoTokenWebManifest(firstId: String) -> Data {
        Data("""
        {"version":2,"count":2,"firstId":"\(firstId)","hash":["hash-\(firstId)-0","hash-\(firstId)-1"]}
        """.utf8)
    }
}

nonisolated class CollectionTokenFixtureTestCase: XCTestCase {
    @MainActor private var installedFixtures = Set<UUID>()

    @MainActor
    @discardableResult
    func prepareCollectionFixture(_ collectionId: String) throws -> PreparedCollection {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId),
              item.manifestTokenCount != nil else { throw CollectionTokenFixtures.Failure.missingManifest(collectionId) }
        let current = SuggestedItemsService.preparedCollection(id: item.id)
        if let current, installedFixtures.contains(current.identity) { return current }
        let tokens = try CollectionTokenFixtures.tokens(collectionId: item.id)
        let prepared = SuggestedItemsService.installTokens(tokens, for: item, replacing: current)
        installedFixtures.insert(prepared.identity)
        addTeardownBlock {
#if DEBUG
            if SuggestedItemsService.preparedCollection(id: item.id) === prepared {
                CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
            }
#else
            withExtendedLifetime(prepared) {}
#endif
        }
        return prepared
    }

    @MainActor
    func preparePlaybackFixture(_ collectionId: String) throws {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId) else {
            throw CollectionTokenFixtures.Failure.missingManifest(collectionId)
        }
        guard !TokenGenerator.isRangedNativeCollection(item.id) else { return }
        try prepareCollectionFixture(item.id)
    }
}

extension PlayerPlaybackConfiguration {
    @MainActor
    static func fixture(collectionId: String, index: Int = 0, id: UUID = UUID()) throws -> Self {
        let source = CollectionCatalog.Source(id: collectionId)
        guard index != 0 else { return try Self(id: id, source: source) }
        let token = try XCTUnwrap(source.generateToken(at: index))
        let progress = PlayerViewingProgress(
            collectionId: collectionId, collectionName: token.collectionName, tokenId: token.id,
            tokenIndex: index, tokenCount: source.tokenCount, updatedAt: .distantPast
        )
        return try Self(id: id, source: source, start: .resume(progress))
    }
}

#if DEBUG
private actor CollectionPreparationTransportProbe {
    private(set) var urls: [URL] = []
    private let data: Data
    private var statusCode: Int
    private let offline: Bool

    init(data: Data, statusCode: Int = 200, offline: Bool = false) {
        self.data = data
        self.statusCode = statusCode
        self.offline = offline
    }

    func fetch(_ url: URL) throws -> (data: Data, statusCode: Int) {
        urls.append(url)
        if offline { throw URLError(.notConnectedToInternet) }
        return (data, statusCode)
    }

    func setStatusCode(_ statusCode: Int) {
        self.statusCode = statusCode
    }
}

nonisolated final class CollectionTokenColdPreparationTests: CollectionTokenFixtureTestCase {}

@MainActor
extension CollectionTokenColdPreparationTests {
    func testNamedFixturePinsOnlyRequestedManifestUntilTeardown() throws {
        let requested = try XCTUnwrap(SuggestedItemsService.item(resourceName: "fidenza"))
        let unrelated = try XCTUnwrap(SuggestedItemsService.item(resourceName: "terraforms"))
        for item in [requested, unrelated] {
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id)
        }
        addTeardownBlock {
            XCTAssertNil(SuggestedItemsService.preparedCollection(id: requested.id))
        }

        let raw = try CollectionTokenFixtures.tokens(collectionId: unrelated.id)
        XCTAssertEqual(raw.items.count, unrelated.manifestTokenCount)
        let stale = try CollectionCatalog.installPreparedTokens(
            CollectionTokenFixtures.twoTokenWebManifest(firstId: "700"), collectionId: requested.id
        )
        let prepared = try prepareCollectionFixture(requested.resourceName)
        XCTAssertFalse(prepared === stale)
        XCTAssertEqual(prepared.tokens.items.count, requested.manifestTokenCount)
        XCTAssertTrue(try prepareCollectionFixture(requested.id) === prepared)
        XCTAssertTrue(SuggestedItemsService.preparedCollection(id: requested.id) === prepared)
        XCTAssertNil(SuggestedItemsService.preparedCollection(id: unrelated.id))
    }

    private struct Fixture {
        let item: SuggestedItem
        let data: Data
        let tokens: CollectionTokens
    }

    private func fixture(_ slug: String = "fidenza") throws -> Fixture {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: slug))
        let data = try CollectionTokenFixtures.data(collectionId: item.id)
        return Fixture(item: item, data: data, tokens: try CollectionTokens(data: data))
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ColdCollectionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func assertPreparedFidenza(_ fixture: Fixture) throws {
        XCTAssertEqual(CollectionCatalog.tokenCount(specificCollectionId: fixture.item.id), fixture.tokens.items.count)
        for index in [0, fixture.tokens.items.count - 1] {
            let expected = fixture.tokens.items[index]
            let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: fixture.item.id, tokenIndex: index))
            XCTAssertEqual(token.fullCollectionId, fixture.item.id)
            XCTAssertEqual(token.id, expected.id)
            XCTAssertEqual(CollectionCatalog.tokenIndex(specificCollectionId: fixture.item.id, tokenId: expected.id), index)
            let generated = try XCTUnwrap(TokenGenerator.webGenerativeToken(specificCollectionId: fixture.item.id, tokenIndex: index))
            XCTAssertEqual(generated.hash, expected.hash)
            XCTAssertNotNil(generated.hash)
            let media = try XCTUnwrap(CollectionCatalog.collectionBrowseThumbnailDescriptor(specificCollectionId: fixture.item.id, tokenIndex: index))
            XCTAssertEqual(media.tokenId, expected.id)
            XCTAssertEqual(media.url.absoluteString, "https://cdn.lil.org/player/fidenza/thumbs/\(index).webp")
        }
    }

    func testDefaultBrowserSnapshotsBindEachManifestAndRetryColdLookups() throws {
        let fixture = try fixture()
        let id = fixture.item.id
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id) }
        func snapshot() -> PlayerCollectionBrowseSnapshot {
            PlayerCollectionBrowseSnapshot(collectionId: id, itemCount: 2, initialTokenIndex: 0)
        }

        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        let cold = snapshot()
        let cache = CollectionBrowseImageSourcesCache()
        XCTAssertNil(cache.resolveImageSources(snapshot: cold, tokenIndex: 0))
        XCTAssertEqual(cache.cachedImageSourceCount, 0)

        let first = try CollectionCatalog.installPreparedTokens(
            CollectionTokenFixtures.twoTokenWebManifest(firstId: "700"), collectionId: id
        )
        let original = snapshot()
        XCTAssertTrue(original.preparedCollection === first)
        XCTAssertEqual(cache.resolveImageSources(snapshot: cold, tokenIndex: 0)?.thumbnailDescriptor.tokenId, "700")
        XCTAssertEqual(cache.cachedImageSources(snapshot: original, tokenIndex: 0)?.thumbnailDescriptor.tokenId, "700")

        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        try CollectionCatalog.installPreparedTokens(
            CollectionTokenFixtures.twoTokenWebManifest(firstId: "900"), collectionId: id
        )
        let replacement = snapshot()
        XCTAssertNil(cache.cachedImageSources(snapshot: replacement, tokenIndex: 0))
        XCTAssertNil(cache.cachedImageSources(snapshot: cold, tokenIndex: 0))
        XCTAssertEqual(cache.resolveImageSources(snapshot: replacement, tokenIndex: 0)?.thumbnailDescriptor.tokenId, "900")
        XCTAssertEqual(cache.cachedImageSources(snapshot: cold, tokenIndex: 0)?.thumbnailDescriptor.tokenId, "900")
        XCTAssertEqual(cache.resolveImageSources(snapshot: original, tokenIndex: 1)?.thumbnailDescriptor.tokenId, "701")
        XCTAssertEqual(original.generateToken(at: 0)?.id, "700")
    }

    func testColdPreparationDownloadsAndInstallsCanonicalTokenModels() async throws {
        let fixture = try fixture()
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id) }
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: "FIDENZA")
        XCTAssertNil(SuggestedItemsService.cachedTokens(collectionId: fixture.item.id))
        XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: fixture.item.id, tokenIndex: 0))
        let cold = CollectionCatalog.Source(id: fixture.item.id)
        XCTAssertGreaterThan(cold.tokenCount, 0)
        XCTAssertFalse(cold.canGenerateToken(at: 0))
        XCTAssertThrowsError(try PlayerPlaybackConfiguration(source: cold))
        let probe = CollectionPreparationTransportProbe(data: fixture.data)
        let cache = PersistentCollectionTokenCache(rootURL: try directory(), transport: { try await probe.fetch($0) })
        try await CollectionCatalog.prepareCollection(collectionId: fixture.item.id.uppercased(), cache: cache)
        try assertPreparedFidenza(fixture)
        XCTAssertNil(cold.generateToken(at: 0))
        XCTAssertThrowsError(try PlayerPlaybackConfiguration(source: cold))
        let config = try PlayerPlaybackConfiguration.fixture(collectionId: fixture.item.id)
        XCTAssertEqual(config.initialToken.id, fixture.tokens.items[0].id)
        try await CollectionCatalog.prepareCollection(collectionId: "fidenza", cache: cache)
        let urls = await probe.urls
        XCTAssertEqual(urls, [URL(string: "https://cdn.lil.org/player/collections/fidenza.json")!])
    }

    func testColdFailureLeavesModelsUnavailableAndCanRetry() async throws {
        let fixture = try fixture()
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id) }
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id)
        let probe = CollectionPreparationTransportProbe(data: fixture.data, statusCode: 503)
        let cache = PersistentCollectionTokenCache(rootURL: try directory(), transport: { try await probe.fetch($0) })
        do {
            try await CollectionCatalog.prepareCollection(collectionId: fixture.item.id, allowsDownloads: false, cache: cache)
            XCTFail("An uncached collection should not become ready offline")
        } catch CollectionCatalog.PreparationFailure.notCached {}
        let beforeDownload = await probe.urls
        XCTAssertTrue(beforeDownload.isEmpty)
        do {
            try await CollectionCatalog.prepareCollection(collectionId: fixture.item.id, cache: cache)
            XCTFail("Failed download must fail collection preparation")
        } catch let failure as PersistentCollectionTokenCache.Failure {
            XCTAssertEqual(failure, .httpStatus(503))
        }
        XCTAssertNil(SuggestedItemsService.cachedTokens(collectionId: fixture.item.id))
        XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: fixture.item.id, tokenIndex: 0))
        await probe.setStatusCode(200)
        try await CollectionCatalog.prepareCollection(collectionId: fixture.item.id, cache: cache)
        try assertPreparedFidenza(fixture)
        let urls = await probe.urls
        XCTAssertEqual(urls, Array(repeating: URL(string: "https://cdn.lil.org/player/collections/fidenza.json")!, count: 2))
    }

    func testRecreatedCachePreparesOfflineAfterClearingAllInMemoryModels() async throws {
        let fixture = try fixture()
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id) }
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id)
        let root = try directory()
        let first = CollectionPreparationTransportProbe(data: fixture.data)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await first.fetch($0) })
        try await CollectionCatalog.prepareCollection(collectionId: fixture.item.id, cache: cache)
        let offline = CollectionPreparationTransportProbe(data: Data(), offline: true)
        let recreated = PersistentCollectionTokenCache(rootURL: root, transport: { try await offline.fetch($0) })
        for allowsDownloads in [false, true] {
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id)
            XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: fixture.item.id, tokenIndex: 0))
            try await CollectionCatalog.prepareCollection(
                collectionId: fixture.item.id,
                allowsDownloads: allowsDownloads,
                cache: recreated
            )
            try assertPreparedFidenza(fixture)
        }
        let firstURLs = await first.urls
        let offlineURLs = await offline.urls
        XCTAssertEqual(firstURLs, [URL(string: "https://cdn.lil.org/player/collections/fidenza.json")!])
        XCTAssertTrue(offlineURLs.isEmpty)
    }

    func testDuplicateIDsKeepTheRestoredIndexThroughPagingAndRendering() async throws {
        for slug in ["nouns", "fidenza"] {
            let fixture = try fixture(slug)
            defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id) }
            let collectionId = fixture.item.id
            var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.data) as? [String: Any])
            var ids = fixture.tokens.items.map(\.id)
            ids[3] = ids[1]
            payload["firstId"] = nil
            payload["ids"] = ids
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: collectionId)
            try CollectionCatalog.installPreparedTokens(JSONSerialization.data(withJSONObject: payload), collectionId: collectionId)

            let config = try PlayerPlaybackConfiguration.fixture(collectionId: collectionId, index: 3)
            let token = config.initialToken
            let context = try XCTUnwrap(CollectionCatalog.tokenContext(for: token))
            XCTAssertEqual(context.tokenIndex, 3)
            let pager = PlayerPlaybackSession(config: config)
            XCTAssertEqual(pager.getToken(pagePosition: .initial), token)
            XCTAssertEqual(pager.progress(pagePosition: .initial)?.tokenIndex, 3)
            XCTAssertEqual(pager.getToken(pagePosition: .initial.advanced(by: 1))?.id, ids[4])
            for (savedIndex, expectedIndex) in [(3, 3), (ids.count, 1)] {
                let progress = PlayerViewingProgress(
                    collectionId: collectionId,
                    collectionName: fixture.item.name,
                    tokenId: ids[3],
                    tokenIndex: savedIndex,
                    tokenCount: ids.count + 1,
                    updatedAt: .distantPast
                )
                let restored = try PlayerPlaybackConfiguration(source: config.source, start: .resume(progress))
                XCTAssertEqual(restored.initialToken.tokenIndex, expectedIndex)
                let insertion = try XCTUnwrap(CollectionCatalog.widgetTokenInsertion(
                    collectionId: collectionId, widgetTokenId: ids[0], progress: progress
                ))
                XCTAssertTrue(insertion.isAnchorProgressResolved)
                XCTAssertEqual(insertion.anchorTokenIndex, expectedIndex)
            }
            if let hash = fixture.tokens.items[3].hash {
                let html = try await ArtworkContentResolver.resolve(token.webSource(), cache: JavaScriptLibraryFixtures.cache)
                XCTAssertTrue(html.contains(hash))
            } else {
                XCTAssertEqual(CollectionCatalog.downloadableMediaDescriptor(for: context)?.tokenIndex, 3)
            }
        }
    }

    func testNativePreparationRepairsInvalidIDsBeforeDisplayingCards() async throws {
        let fixture = try fixture("poncho_drifella")
        let id = fixture.item.id
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id) }
        let root = try directory()
        let file = root.appendingPathComponent("poncho_drifella.json")
        let count = fixture.tokens.items.count
        XCTAssertEqual(count, NativeMetalCardRenderKind.ponchoDrifella.tokenCount)
        let invalid = fixture.tokens.items.indices.map { "card-\($0 + 1)" }
        try JSONSerialization.data(withJSONObject: ["version": 2, "count": count, "ids": invalid]).write(to: file)
        let probe = CollectionPreparationTransportProbe(data: fixture.data)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let prepared = try await CollectionCatalog.prepareCollection(collectionId: id, cache: cache)
        XCTAssertEqual(try Data(contentsOf: file), fixture.data)
        let source = CollectionCatalog.Source(id: id, preparedCollection: try XCTUnwrap(prepared))
        for index in [0, count - 1] {
            XCTAssertEqual(source.generateToken(at: index)?.id, String(index + 1))
            XCTAssertEqual(source.mediaDescriptor(at: index)?.tokenId, String(index + 1))
        }
    }

    func testColdDownloadablePreparationPreservesIDsMediaAndExclusions() async throws {
        let fixture = try fixture("terraforms")
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id) }
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: fixture.item.id)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.data) as? [String: Any])
        payload["excludedMediaIndices"] = [0, 2]
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        let probe = CollectionPreparationTransportProbe(data: bytes)
        let cache = PersistentCollectionTokenCache(rootURL: try directory(), transport: { try await probe.fetch($0) })
        XCTAssertNil(CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: fixture.item.id, tokenIndex: 0))
        try await CollectionCatalog.prepareCollection(collectionId: "terraforms", cache: cache)
        XCTAssertEqual(CollectionCatalog.tokenCount(specificCollectionId: fixture.item.id), fixture.tokens.items.count - 2)
        for (preparedIndex, originalIndex) in [(0, 1), (1, 3)] {
            let expected = fixture.tokens.items[originalIndex]
            XCTAssertEqual(CollectionCatalog.tokenIndex(specificCollectionId: fixture.item.id, tokenId: expected.id), preparedIndex)
            let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: fixture.item.id, tokenIndex: preparedIndex))
            XCTAssertEqual(token.id, expected.id)
            let media = try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: fixture.item.id, tokenIndex: preparedIndex))
            XCTAssertEqual(media.tokenId, expected.id)
            XCTAssertEqual(media.url.absoluteString, "https://tokens.mathcastles.xyz/terraforms/token-html/\(expected.id)?ext=html")
            XCTAssertEqual(media.aspectRatio, expected.aspectRatio ?? fixture.item.aspectRatio)
        }
        for originalIndex in [0, 2] {
            XCTAssertNil(CollectionCatalog.tokenIndex(specificCollectionId: fixture.item.id, tokenId: fixture.tokens.items[originalIndex].id))
        }
        let urls = await probe.urls
        XCTAssertEqual(urls, [URL(string: "https://cdn.lil.org/player/collections/terraforms.json")!])
    }

    func testDefaultCacheUsesHostAppGroupAndRecreatedCacheReadsItOffline() async throws {
        let container = try XCTUnwrap(FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PersistentCollectionTokenCache.appGroupIdentifier
        ))
        let root = container.appendingPathComponent("Library/Application Support/CollectionTokens", isDirectory: true)
        let resourceName = "collection-cache-test-" + UUID().uuidString
        let file = root.appendingPathComponent(resourceName + ".json")
        let lock = root.appendingPathComponent(resourceName + ".lock")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: lock)
        }
        let bytes = Data(#"{"version":2,"count":1,"firstId":"0"}"#.utf8)
        let first = CollectionPreparationTransportProbe(data: bytes)
        let cache = PersistentCollectionTokenCache(transport: { try await first.fetch($0) })
        let resource = PersistentCollectionTokenCache.Resource(name: resourceName, expectedCount: 1)
        let downloaded = try await cache.manifest(for: resource)
        XCTAssertEqual(downloaded.media.id(at: 0), "0")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let firstURLs = await first.urls
        XCTAssertEqual(firstURLs, [PersistentCollectionTokenCache.baseURL.appendingPathComponent(resourceName + ".json")])

        let offline = CollectionPreparationTransportProbe(data: Data(), offline: true)
        let recreated = PersistentCollectionTokenCache(transport: { try await offline.fetch($0) })
        let restored = try await recreated.manifest(for: resource)
        XCTAssertEqual(restored.media.id(at: 0), "0")
        let offlineURLs = await offline.urls
        XCTAssertTrue(offlineURLs.isEmpty)
    }
}
#endif

nonisolated final class PreparedCollectionCacheTests: XCTestCase {
    private func item(_ slug: String) throws -> SuggestedItem {
        try XCTUnwrap(SuggestedItemsService.item(resourceName: slug))
    }

    private func tokens() throws -> CollectionTokens {
        try CollectionTokens(data: Data(#"{"version":2,"count":1,"firstId":"0"}"#.utf8))
    }

    func testLookupRefreshesRecencyAndEvictsUnusedCollection() throws {
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 2)
        let first = try item("fidenza")
        let second = try item("nouns")
        let third = try item("terraforms")
        let tokens = try tokens()
        cache.install(tokens, for: first)
        cache.install(tokens, for: second)
        XCTAssertNotNil(cache.collection(id: first.id))
        cache.install(tokens, for: third)
        XCTAssertNil(cache.collection(id: second.id))
        XCTAssertNotNil(cache.collection(id: first.id))
        XCTAssertNotNil(cache.collection(id: third.id))
    }

    func testLiveCollectionRemainsDiscoverableAndCanBeReleasedAfterEviction() throws {
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1)
        let first = try item("fidenza")
        let second = try item("nouns")
        let tokens = try tokens()
        var active: SuggestedItemsService.PreparedCollection? = cache.install(tokens, for: first)
        cache.install(tokens, for: second)
        XCTAssertTrue(cache.collection(id: first.id) === active)
        XCTAssertNil(cache.collection(id: second.id))
        cache.install(tokens, for: second)
        XCTAssertTrue(cache.install(tokens, for: first) === active)
        cache.install(tokens, for: second)
        active = nil
        XCTAssertNil(cache.collection(id: first.id))
    }

    func testConcurrentInstallsShareOneInstance() async throws {
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1)
        let item = try item("fidenza")
        let tokens = try tokens()
        let collections = await withTaskGroup(of: SuggestedItemsService.PreparedCollection.self) { group in
            for _ in 0..<32 {
                group.addTask { cache.install(tokens, for: item) }
            }
            var results = Set<SuggestedItemsService.PreparedCollection>()
            for await collection in group { results.insert(collection) }
            return results
        }
        XCTAssertEqual(collections.count, 1)
        XCTAssertTrue(cache.collection(id: item.id) === collections.first)
    }

    func testRepairReplacesOnlyTheFailedCopy() throws {
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 2)
        let item = try item("nouns")
        let missing = try tokens()
        let failed = cache.install(missing, for: item)
        let playable = try CollectionTokens(data: Data(#"{"version":2,"count":1,"firstId":"0","urlSuffix":["0.png"]}"#.utf8))
        let repaired = cache.install(playable, for: item, replacing: failed)
        XCTAssertNil(failed.downloadableIndex.token(at: 0)?.urlSuffix)
        XCTAssertEqual(repaired.downloadableIndex.token(at: 0)?.urlSuffix, "0.png")
        XCTAssertTrue(cache.install(missing, for: item, replacing: failed) === repaired)
        XCTAssertTrue(cache.collection(id: item.id) === repaired)
    }

#if DEBUG
    func testResetForgetsBothRecentAndLiveCollections() throws {
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1)
        let item = try item("fidenza")
        let tokens = try tokens()
        let active = cache.install(tokens, for: item)
        cache.install(tokens, for: try self.item("nouns"))
        cache.remove(id: item.id)
        XCTAssertNil(cache.collection(id: item.id))
        weak var replacement: SuggestedItemsService.PreparedCollection? = cache.install(tokens, for: item)
        XCTAssertFalse(replacement === active)
        cache.remove(id: item.id)
        XCTAssertNil(replacement)
    }
#endif
}

nonisolated extension GeneratedToken {
    func webSource() throws -> ArtworkSource {
        guard case let .web(source) = content else {
            XCTFail("Expected a web token")
            throw ArtworkContentResolver.Failure.invalidReference
        }
        return source
    }
}
