import Foundation
import PlayerCatalog
import XCTest

final class CollectionTokensTests: XCTestCase {
    func testDerivedLookupDoesNotRetainItsManifestIndex() throws {
        let tokens = try CollectionTokens(data: Data(#"{"version":2,"count":2,"ids":["a","b"]}"#.utf8))
        weak var released: CollectionTokenIndex?
        do {
            let index = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: nil)
            released = index
            XCTAssertEqual(index.index(for: "b"), 1)
        }
        XCTAssertNil(released)
    }

    func testFilteredIndexKeepsOriginalTemplatePositionsAndRatioOverridesAfterEncoding() throws {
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
            XCTAssertEqual(all.index(for: "a"), 0)
            XCTAssertEqual(filtered.index(for: "a"), 1)
            XCTAssertEqual(all.firstIndex(for: "a", where: { $0 > 0 }), 2)
            XCTAssertNil(filtered.firstIndex(for: "a", where: { $0 > 1 }))
            XCTAssertEqual(filtered.tokens.map(\.urlSuffix), ["2.webp", "3.webp"])
            XCTAssertEqual(filtered.token(at: 1)?.name, "third")
            XCTAssertEqual(filtered.aspectRatioProfile, .variable([square, portrait]))
            XCTAssertEqual(filtered.token(at: 0)?.resolvingAspectRatio(default: square).aspectRatio, square)
            XCTAssertEqual(filtered.token(at: 1)?.resolvingAspectRatio(default: square).aspectRatio, portrait)
        }
    }

    func testPlayableLookupUsesFilteredPositionsForDuplicateIDs() throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":5,"ids":["a","a","b","a","a"],"excludedMediaIndices":[0,3]}
        """.utf8))
        let filtered = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: nil)
        XCTAssertEqual(filtered.firstIndex(for: "a", where: { $0 != 0 }), 2)
        XCTAssertNil(filtered.firstIndex(for: "b", where: { _ in false }))
        XCTAssertEqual(filtered.index(for: "a"), 0)
    }

    func testPlayerAndWidgetShareTokenIdentityAndSourceIndex() throws {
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
        XCTAssertEqual(index.index(for: tokenId), 0)
        XCTAssertEqual(index.token(at: 0)?.hash, "0x123")
        XCTAssertEqual(image.url.absoluteString, "https://cdn.lil.org/player/a_collection/mid/0.webp")
    }
}
