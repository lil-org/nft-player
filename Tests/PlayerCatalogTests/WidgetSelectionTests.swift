import Foundation
import XCTest
@testable import PlayerCatalog

final class WidgetSelectionTests: XCTestCase {
    func testEmptyManifestHasNoImage() throws {
        let payload = try payload(#"{"version":2,"count":0,"firstId":"0"}"#)
        var generator = LastIndexGenerator()

        XCTAssertEqual(payload.count, 0)
        XCTAssertNil(payload.randomStaticImageReference(collection: try collection(), using: &generator))
        XCTAssertEqual(generator.calls, 0)
    }

    func testUnsupportedManifestExhaustsCandidates() throws {
        let payload = try payload("""
            {"version":2,"count":3,"firstId":"0","hash":["a","b","c"],
            "urlSuffix":["file:///0.png","file:///1.png","file:///2.png"]}
            """)
        var generator = LastIndexGenerator()

        XCTAssertNil(payload.randomStaticImageReference(collection: try collection(), using: &generator))
        XCTAssertGreaterThan(generator.calls, 0)
        XCTAssertLessThanOrEqual(generator.calls, payload.count)
    }

    func testSelectionSkipsInvalidCandidateAndPreservesManifestPosition() throws {
        let payload = try payload("""
            {"version":2,"count":3,"ids":["mint-c","mint-a","mint-b"],"hash":["a","b","c"],
            "urlSuffix":[null,null,"file:///invalid.png"]}
            """)
        var generator = LastIndexGenerator()
        let reference = try XCTUnwrap(payload.randomStaticImageReference(
            collection: try collection(),
            using: &generator
        ))

        XCTAssertEqual(generator.calls, 2)
        XCTAssertEqual(reference.tokenId, "mint-a")
        XCTAssertEqual(reference.url.absoluteString, "https://cdn.lil.org/player/artwork/mid/1.webp")
        XCTAssertEqual(payload.item(at: 1).sourceIndex, 1)
    }

    func testWebSelectionSkipsMissingAndBlankHashesIncludingExplicitImages() throws {
        let payload = try payload("""
            {"version":2,"count":5,"firstId":"700","hash":[null,"hash-701",null,"","  "],
             "urlSuffix":[null,null,"https://cdn.lil.org/artwork/2.png",null,null]}
            """)
        var generator = LastIndexGenerator()
        let reference = try XCTUnwrap(payload.randomStaticImageReference(
            collection: try collection(["standardThumbsPathsAvailable": true]), using: &generator
        ))
        XCTAssertEqual(reference.tokenId, "701")
        XCTAssertEqual(reference.url.absoluteString, "https://cdn.lil.org/player/artwork/mid/1.webp")
        XCTAssertEqual(generator.calls, 4)
    }

    func testMissingHashColumnDoesNotRequireScanningEveryWebRow() throws {
        let payload = try payload(#"{"version":2,"count":38965,"firstId":"123000000"}"#)
        var generator = LastIndexGenerator()
        XCTAssertNil(payload.randomStaticImageReference(collection: try collection(), using: &generator))
        XCTAssertEqual(generator.calls, 0)
    }

    func testDuplicateWebIDsOnlyPreviewTheirFirstPlayableRow() throws {
        let payload = try payload("""
            {"version":2,"count":3,"ids":["x","x","x"],"hash":[null,"first","later"]}
            """)
        var generator = LastIndexGenerator()
        let reference = try XCTUnwrap(payload.randomStaticImageReference(
            collection: try collection(), using: &generator
        ))
        XCTAssertEqual(reference.tokenId, "x")
        XCTAssertEqual(reference.url.lastPathComponent, "1.webp")
    }

    func testDuplicateDownloadIDsUseTheFirstPlayableUnexcludedSource() throws {
        let payload = try payload("""
            {"version":2,"count":4,"ids":["x","x","x","x"],
             "urlSuffix":["excluded.png",null,"first.png","later.png"],"excludedMediaIndices":[0]}
            """)
        let collection = try collection([
            "script": NSNull(), "urlPrefix": "https://cdn.lil.org/player/artwork/", "hasMid": false
        ])
        var generator = LastIndexGenerator()
        let reference = try XCTUnwrap(payload.randomStaticImageReference(collection: collection, using: &generator))
        XCTAssertEqual(reference.tokenId, "x")
        XCTAssertEqual(reference.url.lastPathComponent, "first.png")
    }

    func testDuplicateLinksWithUnplayableRowsRequireOnlyLinearURLChecks() throws {
        let gap = 1_024
        let ids = ["fallback"] + Array(repeating: "duplicate", count: gap * 2)
        let suffixes = ["fallback.png"] + Array(repeating: "missing.txt", count: gap)
            + ["first.mp4"] + Array(repeating: "later.png", count: gap - 1)
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 2, "count": ids.count, "ids": ids, "urlSuffix": suffixes
        ])
        let media = try JSONDecoder().decode(CompactTokenManifest.self, from: data).media
        let collection = try collection([
            "script": NSNull(), "urlPrefix": "https://cdn.lil.org/artwork/", "hasMid": false
        ])
        var generator = LastIndexGenerator()
        var checks = 0
        let reference = media.randomStaticImageReference(collection: collection, using: &generator) { url in
            checks += 1
            return ArtworkMediaResolver.resolveDownloadable(url) != nil
        }
        XCTAssertEqual(reference?.tokenId, "fallback")
        XCTAssertLessThanOrEqual(checks, 2 * ids.count)
    }

    func testUniqueDownloadIDsOnlyValidateTheSampledRow() throws {
        let media = try payload("""
            {"version":2,"count":3,"ids":["a","b","c"],"urlTemplate":{"value":"id","suffix":".png"}}
            """)
        let collection = try collection([
            "script": NSNull(), "urlPrefix": "https://cdn.lil.org/artwork/", "hasMid": false
        ])
        var generator = LastIndexGenerator()
        var checks = 0
        let reference = media.randomStaticImageReference(collection: collection, using: &generator) { url in
            checks += 1
            return ArtworkMediaResolver.resolveDownloadable(url) != nil
        }
        XCTAssertEqual(reference?.tokenId, "c")
        XCTAssertEqual(checks, 1)
    }

    func testWidgetSkipsDisallowedOriginalEvenIfItsPreviewUsesTheCDN() throws {
        let payload = try payload("""
            {"version":2,"count":2,"ids":["x","x"],"urlSuffix":["1.html","2?ext=html"]}
            """)
        let collection = try collection([
            "script": NSNull(), "urlPrefix": "https://tokens.mathcastles.xyz/terraforms/token-html/",
            "standardThumbsPathsAvailable": true,
            "standardThumbsBaseURL": "https://cdn.lil.org/player/terraforms/thumbs/"
        ])
        var generator = LastIndexGenerator()
        let reference = try XCTUnwrap(payload.randomStaticImageReference(collection: collection, using: &generator))
        XCTAssertEqual(reference.url.absoluteString, "https://cdn.lil.org/player/terraforms/mid/2.webp")
    }

    func testIndexTemplatesPreserveCustomIDsAndFilenames() throws {
        for (template, filename) in [("index0", "1"), ("index1", "2")] {
            let payload = try payload("""
                {"version":2,"count":2,"ids":["mint-999","mint-42"],"hash":["a","b"],
                "urlTemplate":{"value":"\(template)","suffix":".png"}}
                """)
            var generator = LastIndexGenerator()
            let reference = try XCTUnwrap(payload.randomStaticImageReference(
                collection: try collection([
                    "urlPrefix": "https://cdn.lil.org/artwork/",
                    "standardThumbsPathsAvailable": true,
                ]),
                using: &generator
            ))

            XCTAssertEqual(generator.calls, 1)
            XCTAssertEqual(reference.tokenId, "mint-42")
            XCTAssertEqual(reference.url.absoluteString, "https://cdn.lil.org/artwork/mid/\(filename).webp")
        }
    }

    func testLargeCompactRangeSelectsNativeAndDownloadableArtworkWithoutHashes() throws {
        for script: Any in [NSNull(), ["kind": "native.poncho-drifella"]] {
            let first = script is NSNull ? 123_000_000 : 1
            let payload = try payload("""
                {"version":2,"count":38965,"firstId":"\(first)","urlTemplate":{"value":"index0","suffix":".png"}}
                """)
            XCTAssertEqual(payload.count, 38_965)
            var generator = LastIndexGenerator()
            let reference = try XCTUnwrap(payload.randomStaticImageReference(
                collection: try collection([
                    "script": script, "urlPrefix": "https://cdn.lil.org/player/artwork/",
                    "standardThumbsPathsAvailable": true,
                ]), using: &generator
            ))
            XCTAssertEqual(generator.calls, 1)
            XCTAssertEqual(reference.tokenId, String(first + 38_964))
            XCTAssertEqual(reference.url.absoluteString, "https://cdn.lil.org/player/artwork/mid/38964.webp")
        }
    }

    func testNativePreviewCannotLinkToAnInvalidCard() throws {
        let widget = try collection([
            "script": ["kind": "native.poncho-drifella"], "urlPrefix": "https://cdn.lil.org/cards/",
            "standardThumbsPathsAvailable": true, "manifestTokenCount": 2,
        ])
        let media = try payload("""
            {"version":2,"count":2,"ids":["1","card-2"],"urlTemplate":{"value":"index1","suffix":".png"}}
            """)
        var generator = LastIndexGenerator()
        XCTAssertNil(media.randomStaticImageReference(collection: widget, using: &generator))
        XCTAssertEqual(generator.calls, 0)
    }

    private func payload(_ json: String) throws -> CompactTokenManifest.Media {
        try JSONDecoder().decode(CompactTokenManifest.self, from: Data(json.utf8)).media
    }

    private func collection(_ fields: [String: Any] = [:]) throws -> WidgetCollection {
        var values: [String: Any] = [
            "address": "collection",
            "name": "Artwork",
            "chain": "solana",
            "internal_slug": "artwork",
            "manifestTokenCount": 3,
            "script": ["kind": "js"],
        ]
        values.merge(fields) { _, replacement in replacement }
        return try JSONDecoder().decode(
            WidgetCollection.self,
            from: JSONSerialization.data(withJSONObject: values)
        )
    }

    private struct LastIndexGenerator: RandomNumberGenerator {
        var calls = 0

        mutating func next() -> UInt64 {
            calls += 1
            return .max
        }
    }
}
