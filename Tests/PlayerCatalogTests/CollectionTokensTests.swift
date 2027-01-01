import Foundation
import os
@testable import PlayerCatalog
import XCTest

final class CollectionTokensTests: XCTestCase {
    private let prefix = "https://cdn.lil.org/player/example/"

    func testPlaybackCandidatesUseHashRowsOrFilteredDownloadRows() throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":8,"firstId":"0","excludedMediaIndices":[0,3,6],
         "hash":["ok",null,"","  ","a","b",null,"\\n"],
         "urlSuffix":["a.png",null,"b.png","c.png","missing","d.png",null,null]}
        """.utf8))
        XCTAssertEqual(tokens.playbackCandidates(for: .webGenerative), IndexSet([0, 4, 5]))
        XCTAssertEqual(tokens.playbackCandidates(for: .downloadable, urlPrefix: prefix), IndexSet([1, 3]))
        XCTAssertEqual(tokens.playbackCandidates(for: .native), IndexSet(integersIn: 0..<8))
    }

    func testTemplateCandidatesStayCompactWithoutExpandingRows() throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":1000000000,"firstId":"0","excludedMediaIndices":[1,2,3],
         "urlTemplate":{"value":"id","suffix":".png"}}
        """.utf8))
        XCTAssertTrue(tokens.playbackCandidates(for: .webGenerative).isEmpty)
        let indices = tokens.playbackCandidates(for: .downloadable, urlPrefix: prefix)
        XCTAssertEqual(indices.count, 999_999_997)
        XCTAssertEqual(indices.rangeView.count, 1)
        XCTAssertTrue(tokens.playbackCandidates(for: .downloadable, urlPrefix: "https://example.org/").isEmpty)
    }

    func testDownloadCandidatesUseTheFullMediaPolicyBeforeNavigation() throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":7,"firstId":"0","urlSuffix":[
          "https://cdn.lil.org/a.jpg","https://unlisted.example/b.png","http://cdn.lil.org/c.gif",
          "https://cdn.lil.org/d.txt?ext=png","https://cdn.lil.org/e?ext=MP4",
          "https://tokens.mathcastles.xyz/terraforms/token-html/10?ext=html",null]}
        """.utf8))
        XCTAssertEqual(tokens.playbackCandidates(for: .downloadable), IndexSet([0, 4, 5]))
    }

    func testIDTemplatesCheckVariableExtensionsInFilteredPositions() throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":5,"ids":["skip.png","a.zip","b.gif","c","d?ext=html"],
         "urlTemplate":{"value":"id","suffix":""},"excludedMediaIndices":[0]}
        """.utf8))
        XCTAssertEqual(tokens.playbackCandidates(for: .downloadable, urlPrefix: prefix), IndexSet([1, 3]))
    }

    func testTemplateQueryMayDependOnTheRowNumber() throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":5,"firstId":"1","urlTemplate":{"value":"index1","suffix":""}}
        """.utf8))
        XCTAssertEqual(tokens.playbackCandidates(for: .downloadable, urlPrefix: prefix + "art?ext=mp"), IndexSet([3]))
    }

    @MainActor
    func testLookupsBuildOnlyRequestedColumns() async throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":3,"ids":["a","b","a"],"aspectRatio":[[3,2],null,[1,1]]}
        """.utf8))
        let byID = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: nil)
        let bySize = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: nil)
        XCTAssertEqual(byID.token(at: 2)?.id, "a")
        XCTAssertFalse(byID.requestedIndexesForTesting.identifiers)
        XCTAssertFalse(byID.requestedIndexesForTesting.aspectRatios)

        let last = await byID.firstIndex(for: "a") { index in
            XCTAssertFalse(Thread.isMainThread)
            return index > 0
        }
        XCTAssertEqual(last, 2)
        XCTAssertTrue(byID.requestedIndexesForTesting.identifiers)
        XCTAssertFalse(byID.requestedIndexesForTesting.aspectRatios)

        let incomplete = await bySize.aspectRatioProfile
        XCTAssertNil(incomplete)
        XCTAssertTrue(bySize.requestedIndexesForTesting.aspectRatios)
        XCTAssertFalse(bySize.requestedIndexesForTesting.identifiers)
    }

    @MainActor
    func testRangedIDsAndDefaultSizesNeedNeitherIndex() async throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":1000000000,"firstId":"7","excludedMediaIndices":[0,2,3,999999998]}
        """.utf8))
        let size = AspectRatio(width: 3, height: 2)
        let index = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: size)
        let last = await index.firstIndex(for: "1000000006") { _ in true }
        let excluded = await index.index(for: "9")
        let profile = await index.aspectRatioProfile

        XCTAssertEqual(last, index.tokens.count - 1)
        XCTAssertNil(excluded)
        XCTAssertEqual(profile, .uniform(size))
        XCTAssertFalse(index.requestedIndexesForTesting.identifiers)
        XCTAssertFalse(index.requestedIndexesForTesting.aspectRatios)
    }

    @MainActor
    func testConcurrentRequestsShareBackgroundWorkAndCacheAnAbsentResult() async {
        let lookup = DeferredTokenIndex<Int?>()
        let builds = OSAllocatedUnfairLock(initialState: 0)
        await withTaskGroup(of: Int?.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    await lookup.value {
                        XCTAssertFalse(Thread.isMainThread)
                        builds.withLock { $0 += 1 }
                        return nil
                    }
                }
            }
            for await result in group { XCTAssertNil(result) }
        }
        let cached = await lookup.value { 1 }
        XCTAssertNil(cached)
        XCTAssertEqual(builds.withLock { $0 }, 1)
    }

    @MainActor
    func testCancelledReaderDoesNotCancelSharedIndex() async {
        let lookup = DeferredTokenIndex<Int>()
        let reader = Task {
            await lookup.value {
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertFalse(Task.isCancelled)
                return 7
            }
        }
        reader.cancel()
        let value = await reader.value
        let shared = await lookup.value { 8 }
        XCTAssertEqual(value, 7)
        XCTAssertEqual(shared, 7)
    }

    @MainActor
    func testFilteredColumnsMatchMaterializedRowsForEveryExclusionPattern() async throws {
        let ids = ["a", "b", "a", "c", "a", "b"]
        let defaultRatio = AspectRatio(width: 1, height: 1)
        for mask in 0..<(1 << ids.count) {
            let excluded = ids.indices.filter { mask & (1 << $0) != 0 }
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": ids.count, "ids": ids, "excludedMediaIndices": excluded,
                "aspectRatio": [[2, 1], NSNull(), [2, 1], [1, 3], NSNull(), [1, 3]] as [Any]
            ])
            let tokens = try CollectionTokens(data: data)
            let visible = ids.indices.filter { !excluded.contains($0) }.map { tokens.items[$0] }
            for fallback in [defaultRatio, nil] {
                let view = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: fallback)
                async let profile = view.aspectRatioProfile
                var builder = AspectRatioProfileBuilder()
                for token in visible { builder.append(token.aspectRatio ?? fallback) }
                for id in ["a", "b", "c", "missing"] {
                    let first = await view.index(for: id)
                    XCTAssertEqual(first, visible.firstIndex { $0.id == id })
                    for start in 0...visible.count {
                        let matching = await view.firstIndex(for: id) { $0 >= start }
                        XCTAssertEqual(matching, visible.indices.first { $0 >= start && visible[$0].id == id })
                    }
                }
                let actual = await profile
                XCTAssertEqual(actual, builder.profile)
            }
        }
    }

    @MainActor
    func testDerivedLookupDoesNotRetainItsManifestIndex() async throws {
        let tokens = try CollectionTokens(data: Data(#"{"version":2,"count":2,"ids":["a","b"]}"#.utf8))
        weak var released: CollectionTokenIndex?
        do {
            let index = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: nil)
            released = index
            let position = await index.index(for: "b")
            XCTAssertEqual(position, 1)
        }
        XCTAssertNil(released)
    }

    @MainActor
    func testFilteredIndexKeepsOriginalTemplatePositionsAndRatioOverridesAfterEncoding() async throws {
        let data = Data("""
        {"version":2,"count":4,"ids":["a","b","a","a"],"excludedMediaIndices":[0,3],
         "name":["excluded","second","third",null],"aspectRatio":[null,null,[6,8],null],
         "urlTemplate":{"value":"index1","suffix":".webp"}}
        """.utf8)
        let decoded = try CollectionTokens(data: data)
        let roundTrip = try CollectionTokens(data: JSONEncoder().encode(decoded))
        let square = AspectRatio(width: 1, height: 1)
        let portrait = AspectRatio(width: 3, height: 4)

        for tokens in [decoded, roundTrip] {
            let all = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: square)
            let filtered = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: square)
            let original = await all.index(for: "a")
            XCTAssertEqual(original, 0)
            let included = await filtered.index(for: "a")
            XCTAssertEqual(included, 1)
            let next = await all.firstIndex(for: "a", where: { $0 > 0 })
            XCTAssertEqual(next, 2)
            let missing = await filtered.firstIndex(for: "a", where: { $0 > 1 })
            XCTAssertNil(missing)
            XCTAssertEqual(filtered.tokens.map(\.urlSuffix), ["2.webp", "3.webp"])
            XCTAssertEqual(filtered.token(at: 1)?.name, "third")
            let profile = await filtered.aspectRatioProfile
            XCTAssertEqual(profile, .variable([square, portrait]))
            XCTAssertEqual(filtered.token(at: 0)?.resolvingAspectRatio(default: square).aspectRatio, square)
            XCTAssertEqual(filtered.token(at: 1)?.resolvingAspectRatio(default: square).aspectRatio, portrait)
        }
    }

    @MainActor
    func testPlayableLookupUsesFilteredPositionsForDuplicateIDs() async throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":5,"ids":["a","a","b","a","a"],"excludedMediaIndices":[0,3]}
        """.utf8))
        let filtered = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: nil)
        let next = await filtered.firstIndex(for: "a", where: { $0 != 0 })
        XCTAssertEqual(next, 2)
        let missing = await filtered.firstIndex(for: "b", where: { _ in false })
        XCTAssertNil(missing)
        let included = await filtered.index(for: "a")
        XCTAssertEqual(included, 0)
    }

    @MainActor
    func testPlayerAndWidgetShareTokenIdentityAndSourceIndex() async throws {
        let collection = try JSONDecoder().decode(WidgetCollection.self, from: Data("""
        {"address":"0xabc","internal_slug":"a_collection","manifestTokenCount":1,
         "name":"A collection","script":{"kind":"js"}}
        """.utf8))
        let manifest = try JSONDecoder().decode(CompactTokenManifest.self, from: Data("""
        {"version":2,"count":1,"firstId":"9223372036854775807","hash":["0x123"]}
        """.utf8))
        let tokens = CollectionTokens(manifest: manifest)
        let index = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: nil)
        let image = try XCTUnwrap(manifest.media.randomStaticImageReference(collection: collection))
        let link = try XCTUnwrap(WidgetDeepLink.collection(id: collection.id, tokenId: image.tokenId).url)
        let target = try XCTUnwrap(WidgetDeepLink(url: link)?.collectionTarget { $0 == collection.id })
        let tokenId = try XCTUnwrap(target.tokenId)

        XCTAssertEqual(tokenId, String(Int64.max))
        let position = await index.index(for: tokenId)
        XCTAssertEqual(position, 0)
        XCTAssertEqual(index.token(at: 0)?.hash, "0x123")
        XCTAssertEqual(image.url.absoluteString, "https://cdn.lil.org/player/a_collection/mid/0.webp")
    }
}
