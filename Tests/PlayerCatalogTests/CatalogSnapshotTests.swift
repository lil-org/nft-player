import Foundation
import XCTest
@testable import PlayerCatalog

final class CatalogSnapshotTests: XCTestCase {
    private func collection(_ slug: String, address: String? = nil, artists: [String] = []) -> [String: Any] {
        [
            "internal_slug": slug, "name": slug, "address": address ?? slug, "artists": artists,
            "chain": "ethereum", "chainId": 1, "tokenCount": 5, "manifestTokenCount": 5, "hasUniformAspectRatio": false,
            "standardThumbsPathsAvailable": true
        ]
    }

    private func snapshot(_ items: [Any], artists: [String: Any] = [:]) throws -> CatalogSnapshot {
        try CatalogSnapshot(
            items: JSONSerialization.data(withJSONObject: items),
            artists: JSONSerialization.data(withJSONObject: artists)
        )
    }

    func testBrokenRecordsDoNotEraseValidNeighborsOrChangeLookupOrder() throws {
        var broken = collection("broken")
        broken["script"] = ["kind": "unsupported"]
        var last = collection("last", address: "contract")
        last["collectionId"] = "ignored"
        last["abId"] = "42"
        let result = try snapshot([collection("first"), broken, NSNull(), last])
        XCTAssertEqual(result.collections.map(\.id), ["first", "contract42"])
        XCTAssertEqual(result.collection(id: "contract42"), result.collection(resourceName: "last"))
        XCTAssertNil(result.collection(resourceName: "broken"))
        XCTAssertTrue(result.issues.contains { $0.path == "items.json[1].script.kind" })
        XCTAssertTrue(result.issues.contains { $0.path == "items.json[2]" })
    }

    func testDuplicatesCannotSplitTheIdentityAndSlugIndexes() throws {
        let result = try snapshot([
            collection("first"), collection("second", address: "first"),
            collection("first", address: "other"), collection("second")
        ])
        XCTAssertEqual(result.collections.map(\.id), ["first", "second"])
        XCTAssertEqual(result.collection(resourceName: "second")?.id, "second")
        XCTAssertNil(result.collection(id: "other"))
        XCTAssertEqual(result.issues.count, 2)
    }

    func testInvalidScriptPinsCountsAndSlugsAreIsolated() throws {
        var unsafe = collection("unsafe")
        unsafe["script"] = ["kind": "js", "expectedByteCount": 4, "sha256": "invalid"]
        var count = collection("bad_count")
        count["tokenCount"] = 6
        let result = try snapshot([unsafe, count, collection("../path"), collection("ok")])
        XCTAssertEqual(result.collections.map(\.id), ["ok"])
        XCTAssertEqual(result.issues.count, 3)
        for field in ["script.sha256", "tokenCount", "internal_slug"] {
            XCTAssertTrue(result.issues.contains { $0.path.hasSuffix(field) })
        }
    }

    func testArtistsKeepCatalogOrderAndValidLinksWhenOneLinkIsMalformed() throws {
        let result = try snapshot([collection("work", artists: ["z", "a"])], artists: [
            "z": ["name": "Z", "website": "file:///bad", "x": "https://x.com/z", "collections": ["work"]],
            "a": ["name": "A", "collections": ["work"]],
            "broken": ["name": 42, "collections": []]
        ])
        let artists = result.artists(forCollectionID: "work")
        XCTAssertEqual(artists.map(\.name), ["Z", "A"])
        XCTAssertEqual(artists.first?.x?.absoluteString, "https://x.com/z")
        XCTAssertNil(artists.first?.website)
        XCTAssertNil(result.artistsBySlug["broken"])
        XCTAssertEqual(result.issues.map(\.path), ["artists.json.broken.name", "artists.json.z.website"])
    }

    func testArtistReferencesMustMatchInBothDirections() throws {
        let result = try snapshot([collection("work", artists: ["missing", "a"])], artists: [
            "a": ["name": "A", "collections": []], "b": ["name": "B", "collections": ["work", "unknown"]]
        ])
        XCTAssertEqual(result.issues.count, 4)
        XCTAssertEqual(result.artists(forCollectionID: "work").map(\.id), ["a"])
        XCTAssertEqual(Set(result.issues.map(\.path)), ["items.json.work.artists", "artists.json.b.collections"])
    }

    func testMissingRendererIsReportedBeforeDependentArtistReferences() throws {
        var item = collection("broken", artists: ["artist"])
        item["generativeOnly"] = true
        let result = try snapshot([item, collection("ok")], artists: [
            "artist": ["name": "Artist", "collections": ["broken"]]
        ])
        XCTAssertEqual(result.collections.map(\.id), ["ok"])
        XCTAssertEqual(result.issues.first?.path, "items.json[0] (broken).script")
    }

    func testDuplicateArtistIDsAreReportedAndOnlyDisplayedOnce() throws {
        let result = try snapshot([collection("work", artists: ["author", "author"])], artists: [
            "author": ["name": "Author", "collections": ["work", "work"]]
        ])
        XCTAssertEqual(result.artists(forCollectionID: "work").map(\.id), ["author"])
        XCTAssertEqual(result.issues.count, 2)
    }

    func testCountsAndRawDimensionsMatchTheMetadataUpdater() throws {
        var generative = collection("generative")
        generative["generativeOnly"] = true
        generative["tokenCount"] = 900
        generative["script"] = ["kind": "js", "expectedByteCount": 4, "sha256": String(repeating: "a", count: 64)]
        var empty = collection("empty")
        empty["tokenCount"] = 0
        empty["manifestTokenCount"] = 0
        empty["hasUniformAspectRatio"] = true
        empty["aspectRatio"] = [1, 1]
        var unsafe = collection("unsafe")
        unsafe["aspectRatio"] = [9_007_199_254_740_992, 2]
        let result = try snapshot([generative, empty, unsafe])
        XCTAssertEqual(result.collections.map(\.id), ["generative"])
        XCTAssertEqual(result.issues.count, 2)
    }

    func testNativeRendererIdentityAndPlatformAvailability() throws {
        let id = CatalogScript.NativeRenderer.cardNft2.collectionId
        var native = collection("card_nft_2", address: id)
        native["tokenCount"] = nil
        native["manifestTokenCount"] = nil
        native["hasUniformAspectRatio"] = nil
        native["script"] = ["kind": "native.card-nft-2"]
        let result = try snapshot([native])
        XCTAssertTrue(result.issues.isEmpty)
        let item = try XCTUnwrap(result.collection(id: id))
        XCTAssertNil(item.manifestTokenCount)
        XCTAssertTrue(item.isAvailable(on: .iOS))
        XCTAssertTrue(item.isAvailable(on: .macOS))
        XCTAssertFalse(item.isAvailable(on: .tvOS))
        XCTAssertFalse(item.isAvailable(on: .visionOS))
        var renamed = native
        renamed["internal_slug"] = "renamed_card"
        renamed["manifestTokenCount"] = 5
        renamed["hasUniformAspectRatio"] = false
        XCTAssertTrue(try snapshot([renamed]).issues.first?.path.hasSuffix("internal_slug") == true)
        native["address"] = "wrong"
        XCTAssertTrue(try snapshot([native]).issues.first?.path.hasSuffix("script.kind") == true)
    }

    func testSharedArtworkCannotHaveConflictingByteCounts() throws {
        let records = [1, 2].map { size in
            var record = collection("item_\(size)")
            record["script"] = ["kind": "html", "expectedByteCount": size, "sha256": String(repeating: "a", count: 64)]
            return record
        }
        let result = try snapshot(records)
        XCTAssertEqual(result.issues.map(\.path), ["items.json[1] (item_2).script.expectedByteCount"])
        XCTAssertEqual(result.collections.map(\.internalSlug), ["item_1"])
    }

    func testMissingOrDamagedFilesReportIssuesIndependently() throws {
        let items = try JSONSerialization.data(withJSONObject: [collection("ok")])
        let missing = CatalogSnapshot(items: items, artists: nil)
        XCTAssertEqual(missing.collections.map(\.id), ["ok"])
        XCTAssertEqual(missing.issues.map(\.path), ["artists.json"])
        let damaged = CatalogSnapshot(items: Data("[".utf8), artists: Data("{}".utf8))
        XCTAssertTrue(damaged.collections.isEmpty)
        XCTAssertEqual(damaged.issues.map(\.path), ["items.json"])
    }

    func testWidgetCatalogRejectsOnlyTheBadRows() throws {
        var unknown = collection("unsupported")
        unknown["script"] = ["kind": "not_a_renderer"]
        var excessive = collection("too_big")
        excessive["manifestTokenCount"] = 1_000_001
        let result = WidgetCollection.catalog(from: try JSONSerialization.data(withJSONObject: [
            collection("a"), unknown, excessive, collection("a"), collection("b")
        ]))
        XCTAssertEqual(result.collections.map(\.id), ["a", "b"])
        XCTAssertEqual(result.issues.count, 3)
        XCTAssertTrue(result.issues.allSatisfy { $0.path.hasPrefix("widget-items.json[") })
    }

    func testInvalidWidgetRenderersCannotClaimTheNextRecordsIDOrSlug() {
        let poncho = CatalogScript.NativeRenderer.ponchoDrifella.collectionId
        let data = Data("""
        [
          {"name":"Missing","internal_slug":"missing","address":"shared","manifestTokenCount":1,"generativeOnly":true},
          {"name":"Wrong","internal_slug":"good","address":"other","manifestTokenCount":1,"script":{"kind":"native.poncho-drifella"}},
          {"name":"Download","internal_slug":"good","address":"shared","manifestTokenCount":1,"hasMid":false},
          {"name":"Wrong","internal_slug":"wrong","address":"\(poncho)","manifestTokenCount":1,"script":{"kind":"js"}},
          {"name":"Native","internal_slug":"poncho_drifella","address":"\(poncho)","manifestTokenCount":1,
           "script":{"kind":"native.poncho-drifella"},"standardThumbsPathsAvailable":true}
        ]
        """.utf8)
        let result = WidgetCollection.catalog(from: data)
        XCTAssertEqual(result.collections.map(\.name), ["Download", "Native"])
        XCTAssertEqual(result.issues.map(\.path), [
            "widget-items.json[0] (missing).script",
            "widget-items.json[1] (good).script.kind",
            "widget-items.json[3] (wrong).script.kind"
        ])
    }

    func testUnusablePreviewsCannotShadowAValidWidgetSelection() {
        let data = Data("""
        [
          {"name":"Empty","internal_slug":"empty","address":"shared","manifestTokenCount":0,"hasMid":false},
          {"name":"Missing paths","internal_slug":"good","address":"other","manifestTokenCount":1},
          {"name":"Original","internal_slug":"good","address":"shared","manifestTokenCount":1,"hasMid":false}
        ]
        """.utf8)
        let result = WidgetCollection.catalog(from: data)
        XCTAssertEqual(result.collections.map(\.name), ["Original"])
        XCTAssertEqual(result.issues.map(\.path), [
            "widget-items.json[0] (empty).manifestTokenCount",
            "widget-items.json[1] (good).standardThumbsPathsAvailable"
        ])
    }

    func testWidgetsCannotDeclareAManifestForTheRangedNativeRenderer() throws {
        let id = CatalogScript.NativeRenderer.cardNft2.collectionId
        let data = Data("""
        [{"name":"Card","internal_slug":"card_nft_2","address":"\(id)","manifestTokenCount":1,
          "script":{"kind":"native.card-nft-2"}}]
        """.utf8)
        XCTAssertEqual(try JSONDecoder().decode([WidgetCollection].self, from: data).first?.id, id)
        let result = WidgetCollection.catalog(from: data)
        XCTAssertTrue(result.collections.isEmpty)
        XCTAssertEqual(result.issues.map(\.path), ["widget-items.json[0] (card_nft_2).manifestTokenCount"])
    }

    func testAppRoundTripsTheOriginalFlatShapeAndWidgetUsesTheSameIdentity() throws {
        var item = collection("sample", address: "contract")
        item["abId"] = "42"
        item["collectionId"] = "secondary"
        item["aspectRatio"] = [4, 3]
        item["script"] = ["kind": "js", "projectId": "test"]
        let decoder = JSONDecoder()
        let app = try decoder.decode(CatalogCollection.self, from: JSONSerialization.data(withJSONObject: item))
        let data = try JSONEncoder().encode(app)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), Set(item.keys))
        XCTAssertEqual(try decoder.decode(CatalogCollection.self, from: data), app)
        let widget = try decoder.decode(WidgetCollection.self, from: data)
        XCTAssertEqual(widget.id, app.id)
        XCTAssertEqual(widget.resourceName, app.resourceName)
        XCTAssertEqual(app.scriptProjectId, "test")
    }
}
