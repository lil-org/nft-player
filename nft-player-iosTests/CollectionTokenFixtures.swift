import Foundation
import os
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
    func assertConfigurationFails(
        source: CollectionCatalog.Source, start: PlayerPlaybackConfiguration.Start = .start,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await PlayerPlaybackConfiguration(source: source, start: start)
            XCTFail("Expected playback configuration to fail", file: file, line: line)
        } catch is PlayerPlaybackConfiguration.Failure {
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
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
    static func fixture(collectionId: String, index: Int = 0, id: UUID = UUID()) async throws -> Self {
        let source = CollectionCatalog.Source(id: collectionId)
        guard index != 0 else { return try await Self(id: id, source: source) }
        let token = try XCTUnwrap(source.generateToken(at: index))
        let progress = PlayerViewingProgress(
            collectionId: collectionId, collectionName: token.collectionName, tokenId: token.id,
            tokenIndex: index, tokenCount: source.tokenCount, updatedAt: .distantPast
        )
        return try await Self(id: id, source: source, start: .resume(progress))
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

private actor CollectionRepairProbe {
    private(set) var candidates = [PreparedCollection]()

    func canOpen(_ source: CollectionCatalog.Source) -> Bool {
        guard let candidate = source.preparedCollection else { return false }
        candidates.append(candidate)
        return source.canGenerateToken(at: 0)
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

    private func assertPreparedFidenza(_ fixture: Fixture) async throws {
        XCTAssertEqual(CollectionCatalog.tokenCount(specificCollectionId: fixture.item.id), fixture.tokens.items.count)
        for index in [0, fixture.tokens.items.count - 1] {
            let expected = fixture.tokens.items[index]
            let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: fixture.item.id, tokenIndex: index))
            XCTAssertEqual(token.fullCollectionId, fixture.item.id)
            XCTAssertEqual(token.id, expected.id)
            let resolvedIndex = await CollectionCatalog.tokenIndex(specificCollectionId: fixture.item.id, tokenId: expected.id)
            XCTAssertEqual(resolvedIndex, index)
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
        await assertConfigurationFails(source: cold)
        let probe = CollectionPreparationTransportProbe(data: fixture.data)
        let cache = PersistentCollectionTokenCache(rootURL: try directory(), transport: { try await probe.fetch($0) })
        try await CollectionCatalog.prepareCollection(collectionId: fixture.item.id.uppercased(), cache: cache)
        try await assertPreparedFidenza(fixture)
        XCTAssertNil(cold.generateToken(at: 0))
        await assertConfigurationFails(source: cold)
        let config = try await PlayerPlaybackConfiguration.fixture(collectionId: fixture.item.id)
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
        try await assertPreparedFidenza(fixture)
        let urls = await probe.urls
        XCTAssertEqual(urls, Array(repeating: URL(string: "https://cdn.lil.org/player/collections/fidenza.json")!, count: 2))
    }

    private func manifestMissingFirstHash(_ fixture: Fixture, firstId: String) throws -> Data {
        var hashes = fixture.tokens.items.map(\.hash)
        hashes[0] = nil
        return try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": hashes.count, "firstId": firstId, "hash": hashes
        ])
    }

    func testRepairInstallsTheExactCollectionValidatedFromDiskOrDownload() async throws {
        let fixture = try fixture()
        let id = fixture.item.id
        let stale = try manifestMissingFirstHash(fixture, firstId: "0")
        for validDiskCopy in [true, false] {
            CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
            defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id) }
            let failed = try CollectionCatalog.installPreparedTokens(stale, collectionId: id)
            let root = try directory()
            let file = root.appendingPathComponent(fixture.item.resourceName + ".json")
            try (validDiskCopy ? fixture.data : stale).write(to: file)
            let transport = CollectionPreparationTransportProbe(data: fixture.data, offline: validDiskCopy)
            let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await transport.fetch($0) })
            let validation = CollectionRepairProbe()
            let repair = CollectionCatalog.Repair(failed: failed) { source in
                XCTAssertTrue(SuggestedItemsService.preparedCollection(id: id) === failed)
                return await validation.canOpen(source)
            }

            let result = try await CollectionCatalog.prepareCollection(collectionId: id, repair: repair, cache: cache)
            let candidates = await validation.candidates
            XCTAssertEqual(candidates.count, validDiskCopy ? 2 : 3)
            XCTAssertTrue(candidates.first === failed)
            let accepted = try XCTUnwrap(candidates.last)
            XCTAssertTrue(result === accepted)
            XCTAssertTrue(SuggestedItemsService.preparedCollection(id: id) === accepted)
            let requests = await transport.urls
            XCTAssertEqual(requests.count, validDiskCopy ? 0 : 1)
            XCTAssertEqual(try Data(contentsOf: file), fixture.data)
        }
    }

    func testRejectedRepairDownloadPreservesTheFailedCollectionAndDiskCopy() async throws {
        let fixture = try fixture()
        let id = fixture.item.id
        CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id)
        defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: id) }
        let stale = try manifestMissingFirstHash(fixture, firstId: "0")
        let failed = try CollectionCatalog.installPreparedTokens(stale, collectionId: id)
        let root = try directory()
        let file = root.appendingPathComponent(fixture.item.resourceName + ".json")
        try stale.write(to: file)
        let transport = CollectionPreparationTransportProbe(data: try manifestMissingFirstHash(fixture, firstId: "1000"))
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await transport.fetch($0) })
        let repair = CollectionCatalog.Repair(failed: failed) { source in
            XCTAssertTrue(SuggestedItemsService.preparedCollection(id: id) === failed)
            return source.canGenerateToken(at: 0)
        }

        do {
            try await CollectionCatalog.prepareCollection(collectionId: id, repair: repair, cache: cache)
            XCTFail("A replacement with an unavailable first artwork should fail validation")
        } catch PersistentCollectionTokenCache.Failure.invalidManifest {}
        let requests = await transport.urls
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(SuggestedItemsService.preparedCollection(id: id) === failed)
        XCTAssertEqual(try Data(contentsOf: file), stale)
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
            try await assertPreparedFidenza(fixture)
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

            let config = try await PlayerPlaybackConfiguration.fixture(collectionId: collectionId, index: 3)
            let token = config.initialToken
            let resolvedContext = await CollectionCatalog.tokenContext(for: token)
            let context = try XCTUnwrap(resolvedContext)
            XCTAssertEqual(context.tokenIndex, 3)
            let idOnly = GeneratedToken(
                fullCollectionId: collectionId, collectionName: token.collectionName, address: token.address,
                id: token.id, content: token.content, displayName: token.displayName,
                displayTokenId: token.displayTokenId, url: token.url
            )
            let firstMatch = await CollectionCatalog.tokenContext(for: idOnly)
            XCTAssertEqual(firstMatch?.tokenIndex, 1)
            let pager = PlayerPlaybackSession(config: config)
            XCTAssertEqual(pager.getToken(pagePosition: .initial), token)
            XCTAssertEqual(pager.progress(for: pager.initialPage)?.tokenIndex, 3)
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
                let restored = try await PlayerPlaybackConfiguration(source: config.source, start: .resume(progress))
                XCTAssertEqual(restored.initialToken.tokenIndex, expectedIndex)
                let candidate = await CollectionCatalog.widgetTokenInsertion(
                    collectionId: collectionId, widgetTokenId: ids[0], progress: progress
                )
                let insertion = try XCTUnwrap(candidate)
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
            let resolvedIndex = await CollectionCatalog.tokenIndex(specificCollectionId: fixture.item.id, tokenId: expected.id)
            XCTAssertEqual(resolvedIndex, preparedIndex)
            let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: fixture.item.id, tokenIndex: preparedIndex))
            XCTAssertEqual(token.id, expected.id)
            let media = try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: fixture.item.id, tokenIndex: preparedIndex))
            XCTAssertEqual(media.tokenId, expected.id)
            XCTAssertEqual(media.url.absoluteString, "https://tokens.mathcastles.xyz/terraforms/token-html/\(expected.id)?ext=html")
            XCTAssertEqual(media.aspectRatio, expected.aspectRatio ?? fixture.item.aspectRatio)
        }
        for originalIndex in [0, 2] {
            let resolvedIndex = await CollectionCatalog.tokenIndex(specificCollectionId: fixture.item.id, tokenId: fixture.tokens.items[originalIndex].id)
            XCTAssertNil(resolvedIndex)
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

    func testConcurrentInstallsBuildAndShareOneInstance() async throws {
        let builds = OSAllocatedUnfairLock(initialState: 0)
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1) { item, tokens in
            builds.withLock { $0 += 1 }
            return PreparedCollection(item: item, tokens: tokens)
        }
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
        XCTAssertEqual(builds.withLock { $0 }, 1)
        XCTAssertEqual(collections.count, 1)
        XCTAssertTrue(cache.collection(id: item.id) === collections.first)
    }

    func testPendingBuildAllowsUnrelatedInstallsAndKeepsAWinningRepair() throws {
        let first = try item("fidenza")
        let other = try item("nouns")
        let tokens = try tokens()
        let failed = PreparedCollection(item: first, tokens: tokens)
        let repaired = PreparedCollection(item: first, tokens: tokens)
        let started = expectation(description: "First collection started preparing")
        let published = expectation(description: "Other collection and repair installed")
        let finished = expectation(description: "Pending install returned the repaired collection")
        let resume = DispatchSemaphore(value: 0)
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 2) { item, tokens in
            if item.id == first.id {
                started.fulfill()
                resume.wait()
            }
            return PreparedCollection(item: item, tokens: tokens)
        }
        XCTAssertTrue(cache.install(failed, replacing: nil) === failed)
        DispatchQueue.global().async {
            XCTAssertTrue(cache.install(tokens, for: first, replacing: failed) === repaired)
            finished.fulfill()
        }
        wait(for: [started], timeout: 3)
        DispatchQueue.global().async {
            let unrelated = cache.install(tokens, for: other)
            XCTAssertTrue(cache.collection(id: other.id) === unrelated)
            XCTAssertTrue(cache.collection(id: first.id) === failed)
            XCTAssertTrue(cache.install(repaired, replacing: failed) === repaired)
            published.fulfill()
        }
        wait(for: [published], timeout: 3)
        resume.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertTrue(cache.collection(id: first.id) === repaired)
    }

    func testRepairReplacesOnlyTheFailedCopy() throws {
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 2)
        let item = try item("nouns")
        let missing = try tokens()
        let failed = cache.install(missing, for: item)
        let playable = try CollectionTokens(data: Data(#"{"version":2,"count":1,"firstId":"0","urlSuffix":["0.png"]}"#.utf8))
        let delayed = PreparedCollection(item: item, tokens: playable)
        let repaired = cache.install(playable, for: item, replacing: failed)
        XCTAssertTrue(cache.install(delayed, replacing: failed) === repaired)
        XCTAssertNil(failed.indexedTokens.token(at: 0)?.urlSuffix)
        XCTAssertEqual(repaired.indexedTokens.token(at: 0)?.urlSuffix, "0.png")
        XCTAssertTrue(cache.install(missing, for: item, replacing: failed) === repaired)
        XCTAssertTrue(cache.collection(id: item.id) === repaired)
    }

#if DEBUG
    func testLateRepairCannotRepopulateTheCacheAfterReset() throws {
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1)
        let item = try item("fidenza")
        let failed = cache.install(try tokens(), for: item)
        let repair = PreparedCollection(item: item, tokens: failed.tokens)
        cache.remove(id: item.id)
        XCTAssertTrue(cache.install(repair, replacing: failed) === repair)
        XCTAssertNil(cache.collection(id: item.id))
        let uncached = cache.install(repair.tokens, for: item, replacing: failed)
        XCTAssertNil(cache.collection(id: item.id))
        XCTAssertFalse(cache.install(repair.tokens, for: item) === uncached)
    }

    func testLateRepairCannotDisplaceANewInstallAfterReset() throws {
        let item = try item("fidenza")
        let tokens = try tokens()
        let failed = PreparedCollection(item: item, tokens: tokens)
        let repair = PreparedCollection(item: item, tokens: tokens)
        let replacement = PreparedCollection(item: item, tokens: tokens)
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let install = DispatchGroup()
        defer {
            resume.signal()
            XCTAssertEqual(install.wait(timeout: .now() + 3), .success)
        }
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1) { _, _ in
            started.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
            return replacement
        }
        XCTAssertTrue(cache.install(failed, replacing: nil) === failed)
        cache.remove(id: item.id)
        DispatchQueue.global().async(group: install) {
            XCTAssertTrue(cache.install(tokens, for: item) === replacement)
        }
        guard started.wait(timeout: .now() + 3) == .success else { return XCTFail("Replacement did not start") }
        _ = cache.install(repair, replacing: failed)
        XCTAssertNil(cache.collection(id: item.id))
        resume.signal()
        XCTAssertEqual(install.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(cache.install(repair, replacing: failed) === replacement)
        XCTAssertTrue(cache.collection(id: item.id) === replacement)
    }

    func testResetPreventsAnUnfinishedColdInstallFromRepopulatingTheCache() throws {
        try checkResetDuringColdInstall(overlappingReplacement: false)
    }

    func testResetLetsANewInstallStartAndSurviveTheOldInstallFinishing() throws {
        try checkResetDuringColdInstall(overlappingReplacement: true)
    }

    private func checkResetDuringColdInstall(overlappingReplacement: Bool) throws {
        let item = try item("fidenza")
        func collection(_ id: String) throws -> PreparedCollection {
            let data = CollectionTokenFixtures.twoTokenWebManifest(firstId: id)
            return PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
        }
        let old = try collection("123")
        let replacement = try collection("456")
        let oldStarted = DispatchSemaphore(value: 0)
        let resumeOld = DispatchSemaphore(value: 0)
        let oldFinished = DispatchSemaphore(value: 0)
        let replacementStarted = DispatchSemaphore(value: 0)
        let resumeReplacement = DispatchSemaphore(value: 0)
        let installs = DispatchGroup()
        defer {
            resumeOld.signal()
            resumeReplacement.signal()
            XCTAssertEqual(installs.wait(timeout: .now() + 3), .success)
        }
        let cache = SuggestedItemsService.PreparedCollectionCache(capacity: 1) { _, tokens in
            if tokens.items[0].id == "123" {
                oldStarted.signal()
                XCTAssertEqual(resumeOld.wait(timeout: .now() + 10), .success)
                return old
            }
            if overlappingReplacement {
                replacementStarted.signal()
                XCTAssertEqual(resumeReplacement.wait(timeout: .now() + 10), .success)
            }
            return replacement
        }
        DispatchQueue.global().async(group: installs) {
            XCTAssertTrue(cache.install(old.tokens, for: item) === old)
            oldFinished.signal()
        }
        guard oldStarted.wait(timeout: .now() + 3) == .success else { return XCTFail("Cold install did not start") }
        cache.remove(id: item.id)
        if overlappingReplacement {
            DispatchQueue.global().async(group: installs) {
                XCTAssertTrue(cache.install(replacement.tokens, for: item) === replacement)
            }
            guard replacementStarted.wait(timeout: .now() + 3) == .success else {
                return XCTFail("Replacement could not start while the old install was paused")
            }
        }
        resumeOld.signal()
        guard oldFinished.wait(timeout: .now() + 3) == .success else { return XCTFail("Cold install did not finish") }
        XCTAssertNil(cache.collection(id: item.id))
        if overlappingReplacement {
            resumeReplacement.signal()
            XCTAssertEqual(installs.wait(timeout: .now() + 3), .success)
        } else {
            XCTAssertTrue(cache.install(replacement.tokens, for: item) === replacement)
        }
        XCTAssertTrue(cache.collection(id: item.id) === replacement)
    }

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
