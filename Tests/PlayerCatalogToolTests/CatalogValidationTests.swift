import Foundation
import PlayerCatalog
import XCTest
@testable import PlayerCatalogTool

final class CatalogValidationTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let items = ["one", "two"].map { slug in
            """
            {"internal_slug":"\(slug)","address":"\(slug)","name":"\(slug)","chain":"ethereum","chainId":1,
             "tokenCount":1,"manifestTokenCount":1,"hasUniformAspectRatio":false,"artists":["artist"],
             "standardThumbsPathsAvailable":true}
            """
        }
        let artists = #"{"artist":{"name":"Artist","collections":["one","two"]}}"#
        try Data("[\(items.joined(separator: ","))]".utf8).write(to: root.appendingPathComponent("items.json"))
        try Data(artists.utf8).write(to: root.appendingPathComponent("artists.json"))
        try Data(#"["one"]"#.utf8).write(to: root.appendingPathComponent("widget-eligible-collections.json"))
        try generateWidgetResources(directory: root, check: false)
        return root
    }

    private func assertRejected(
        _ root: URL, shipping: Bool = false, manifestDirectory: URL? = nil,
        containing fragments: String..., file: StaticString = #filePath, line: UInt = #line
    ) throws {
        func contents() throws -> [String: Data] {
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        }
        let before = try contents()
        XCTAssertThrowsError(
            try validateCatalog(directory: root, shipping: shipping, manifestDirectory: manifestDirectory),
            file: file, line: line
        ) { error in
            let message = String(describing: error)
            for fragment in fragments {
                XCTAssertTrue(message.contains(fragment), "Missing '\(fragment)' in \(message)", file: file, line: line)
            }
        }
        XCTAssertEqual(try contents(), before, file: file, line: line)
    }

    private func editItems(_ root: URL, _ edit: (inout [[String: Any]]) -> Void) throws {
        let file = root.appendingPathComponent("items.json")
        var items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        edit(&items)
        try JSONSerialization.data(withJSONObject: items).write(to: file)
    }

    private func script(_ kind: String = "js", digest: Character = "a") -> [String: Any] {
        ["kind": kind, "expectedByteCount": 4, "sha256": String(repeating: digest, count: 64)]
    }

    func testValidationReturnsTheFullCatalog() throws {
        let snapshot = try validateCatalog(directory: fixture())
        XCTAssertEqual(snapshot.collections.map(\.internalSlug), ["one", "two"])
        XCTAssertEqual(snapshot.artistsBySlug["artist"]?.collections, ["one", "two"])
        XCTAssertTrue(snapshot.issues.isEmpty)
    }

    func testInvalidNonWidgetItemReportsNestedField() throws {
        let root = try fixture()
        try editItems(root) { $0[1]["script"] = ["kind": "unknown"] }
        try assertRejected(root, containing: "items.json[1].script.kind:")
    }

    func testMissingPlaybackMetadataFailsEvenWhenWidgetOutputIsCurrent() throws {
        let root = try fixture()
        try editItems(root) { items in
            items[0]["tokenCount"] = nil
            items[1]["generativeOnly"] = true
        }
        try generateWidgetResources(directory: root, check: true)
        try assertRejected(root, containing: "(one).tokenCount", "(two).script")
    }

    func testLibraryCannotBePublishedAsTheMainRenderer() throws {
        let root = try fixture()
        try editItems(root) { $0[0]["script"] = script("p5svg") }
        try assertRejected(root, containing: "(one).script.kind", "p5svg")
        XCTAssertThrowsError(try generateWidgetResources(directory: root, check: false)) { error in
            XCTAssertTrue(String(describing: error).contains("script.kind"))
        }
    }

    func testExplicitSourceCannotConflictWithAnotherCollectionsDefaultURL() throws {
        let root = try fixture()
        try editItems(root) { items in
            var alias = script(digest: "b")
            alias["sourceURL"] = "https://cdn.lil.org/player/scripts/one.js"
            items[0]["script"] = script()
            items[1]["script"] = alias
        }
        try generateWidgetResources(directory: root, check: false)
        try assertRejected(root, containing: "(two).script.sourceURL", "one")
    }

    func testMissingProductionLibraryFailsBeforePublishing() throws {
        let root = try fixture()
        try editItems(root) { items in
            items[0]["script"] = script("babylon500")
            var artwork = script()
            artwork["additionalLibraries"] = ["tone1504", "seedrandom305"]
            items[1]["script"] = artwork
        }
        try assertRejected(root, containing: "(one).script.kind", "babylon500",
                           "(two).script.additionalLibraries[1]", "seedrandom305")
    }

    func testMixedCollectionProjectsTheSamePlayableTokenAsTheApp() throws {
        let root = try fixture()
        let catalog = root.appendingPathComponent("items.json")
        let manifest = root.appendingPathComponent("one.json")
        let source = Data("""
        {"version":2,"count":2,"firstId":"1","hash":["abc",null],"urlSuffix":[null,"2.png"]}
        """.utf8)
        try source.write(to: manifest)
        try Data(#"{"version":2,"count":1,"firstId":"1","urlSuffix":["https://cdn.lil.org/1.png"]}"#.utf8)
            .write(to: root.appendingPathComponent("two.json"))
        try editItems(root) { items in
            items[0]["script"] = script()
            items[0]["urlPrefix"] = "https://cdn.lil.org/"
        }

        func check(_ playback: CatalogCollection.Playback, tokenID: String) throws {
            _ = try updateMetadata(itemsPath: catalog, directory: root, check: false)
            let data = try generateWidgetResources(directory: root, check: false)
            let snapshot = try validateCatalog(directory: root, manifestDirectory: root)
            let widget = try XCTUnwrap(WidgetCollection.catalog(from: data).collections.first)
            let app = try XCTUnwrap(snapshot.collection(id: widget.id))
            XCTAssertEqual(app.playback, playback)
            XCTAssertEqual(widget.playback, playback)
            let compact = try JSONDecoder().decode(CompactTokenManifest.self, from: Data(contentsOf: manifest))
            let preview = try XCTUnwrap(compact.media.randomStaticImageReference(collection: widget))
            XCTAssertEqual(preview.tokenId, tokenID)
            let tokens = CollectionTokens(manifest: compact)
            if app.isDownloadableCollection {
                XCTAssertEqual(tokens.downloadableItems.map(\.id), [preview.tokenId])
            } else {
                XCTAssertEqual(tokens.items.filter { $0.webGenerativeHash != nil }.map(\.id), [preview.tokenId])
            }
        }

        try check(.downloadable, tokenID: "2")
        try editItems(root) { $0[0]["generativeOnly"] = true }
        try check(.webGenerative, tokenID: "1")
    }

    func testAppOnlyWebCollectionRequiresAPlayableHashInEveryManifestCheck() throws {
        let root = try fixture()
        let catalog = root.appendingPathComponent("items.json")
        let file = root.appendingPathComponent("two.json")
        try editItems(root) { items in
            items[1]["script"] = script()
            items[1]["tokenCount"] = nil
            items[1]["manifestTokenCount"] = 2
        }
        try Data(#"{"version":2,"count":1,"firstId":"1","urlSuffix":["https://cdn.lil.org/1.png"]}"#.utf8)
            .write(to: root.appendingPathComponent("one.json"))
        let original = try Data(contentsOf: catalog)
        let entry = try XCTUnwrap(catalogRecords(from: original).last)
        for hashes in ["", #","hash":[null," \t"]"#] {
            let invalid = Data("{\"version\":2,\"count\":2,\"firstId\":\"1\"\(hashes)}\n".utf8)
            try invalid.write(to: file)
            try assertRejected(root, manifestDirectory: root, containing: "two.json", "nonblank token hash")
            for check in [false, true] {
                XCTAssertThrowsError(try updateMetadata(itemsPath: catalog, directory: root, check: check)) {
                    XCTAssertTrue(String(describing: $0).contains("two: hash:"), "\($0)")
                }
            }
            XCTAssertThrowsError(try entry.validateFixture(invalid)) {
                XCTAssertTrue(String(describing: $0).contains("nonblank token hash"))
            }
            XCTAssertEqual(try Data(contentsOf: catalog), original)
            XCTAssertEqual(try Data(contentsOf: file), invalid)
        }
        try Data(#"{"version":2,"count":2,"firstId":"1","hash":[null,"ok"]}"#.utf8).write(to: file)
        _ = try updateMetadata(itemsPath: catalog, directory: root, check: false)
        XCTAssertNoThrow(try validateCatalog(directory: root, manifestDirectory: root))
        XCTAssertNoThrow(try entry.validateFixture(Data(contentsOf: file)))
    }

    func testNativeCardIDsMatchTheOneBasedPositionsUsedForThumbnails() throws {
        let root = try fixture()
        let file = root.appendingPathComponent("two.json")
        try editItems(root) { items in
            items[1]["address"] = CatalogScript.NativeRenderer.ponchoDrifella.collectionId
            items[1]["script"] = ["kind": "native.poncho-drifella"]
            items[1]["tokenCount"] = nil
            items[1]["manifestTokenCount"] = 2
            items[1]["urlPrefix"] = "https://cdn.lil.org/cards/"
        }
        try Data(#"{"version":2,"count":1,"firstId":"1","urlSuffix":["https://cdn.lil.org/1.png"]}"#.utf8)
            .write(to: root.appendingPathComponent("one.json"))
        func manifest(_ ids: String) -> Data {
            Data(#"{"version":2,"count":2,\#(ids),"urlTemplate":{"value":"index1","suffix":".png"}}"#.utf8)
        }
        let catalog = root.appendingPathComponent("items.json")
        try manifest(#""ids":["card-1","card-2"]"#).write(to: file)
        try assertRejected(root, manifestDirectory: root, containing: "two.json", "Native card IDs")
        try Data(#"["one","two"]"#.utf8).write(to: root.appendingPathComponent("widget-eligible-collections.json"))
        try generateWidgetResources(directory: root, check: false)
        for ids in [#""ids":["1","card-2"]"#, #""ids":["2","1"]"#, #""firstId":"0""#] {
            try manifest(ids).write(to: file)
            try assertRejected(root, manifestDirectory: root, containing: "two.json", "Native card IDs")
            XCTAssertThrowsError(try updateMetadata(itemsPath: catalog, directory: root, check: false)) {
                XCTAssertTrue(String(describing: $0).contains("Native card IDs"))
            }
        }
        for ids in [#""ids":["1","2"]"#, #""firstId":"1""#] {
            try manifest(ids).write(to: file)
            XCTAssertNoThrow(try validateCatalog(directory: root, manifestDirectory: root))
        }
    }

    func testArtworkCannotOverrideAProductionLibraryPin() throws {
        let root = try fixture()
        try editItems(root) { items in
            var artwork = script("p5js100")
            artwork["sourceURL"] = "https://cdn.lil.org/player/lib/p5js100.js"
            items[1]["script"] = artwork
        }
        try assertRejected(root, containing: "(two).script.sourceURL", "library:p5js100")
    }

    func testArtistLinkAndBothDirectionsOfMembershipAreChecked() throws {
        let root = try fixture()
        let artists = #"{"artist":{"name":"Artist","website":"invalid","collections":["one","missing"]}}"#
        try Data(artists.utf8).write(to: root.appendingPathComponent("artists.json"))
        try assertRejected(
            root, containing: "artists.json.artist.website:", "artists.json.artist.collections:", "items.json.two.artists:"
        )
    }

    func testStrictJSONErrorsIdentifyTheInput() throws {
        for (filename, source, issue) in [
            ("items.json", "[{},]", "Trailing comma"),
            ("artists.json", #"{"artist":{},"\u0061rtist":{}}"#, "Duplicate")
        ] {
            let root = try fixture()
            try Data(source.utf8).write(to: root.appendingPathComponent(filename))
            try assertRejected(root, containing: filename, issue)
        }
    }

    func testPublicationRejectsAnEmptyWidgetCatalog() throws {
        let root = try fixture()
        try Data("[]".utf8).write(to: root.appendingPathComponent("widget-eligible-collections.json"))
        try generateWidgetResources(directory: root, check: false)
        try assertRejected(root, containing: "widget-items.json")
    }

    func testShippingRequiresBothBuiltInWidgetCollectionsOnEveryWidgetPlatform() throws {
        let root = try fixture()
        let fixed = WidgetCollection.BuiltIn.tojibaCPUCorp.rawValue
        let fallback = WidgetCollection.BuiltIn.defaultSelection.rawValue
        try assertRejected(root, shipping: true, containing: fixed, fallback)
        try editItems(root) { items in
            items[0]["address"] = fixed
            items[1]["address"] = fallback
        }
        let selection = root.appendingPathComponent("widget-eligible-collections.json")
        for (included, missing) in [("one", "defaultSelection"), ("two", "tojibaCPUCorp")] {
            try JSONEncoder().encode([included]).write(to: selection)
            try generateWidgetResources(directory: root, check: false)
            try assertRejected(root, shipping: true, containing: missing)
        }
        try JSONEncoder().encode(["one", "two"]).write(to: selection)
        try generateWidgetResources(directory: root, check: false)
        XCTAssertNoThrow(try validateCatalog(directory: root, shipping: true))
        try editItems(root) { items in
            items[0]["script"] = script()
            items[0]["iosOnly"] = true
            items[0]["generativeOnly"] = true
            items[0]["tokenCount"] = nil
        }
        try generateWidgetResources(directory: root, check: false)
        try assertRejected(root, shipping: true, containing: "tojibaCPUCorp", "macOS", "visionOS")
    }

    func testPreviewValidationUsesTheWidgetsImageRoutes() throws {
        let root = try fixture()
        try editItems(root) { $0[0]["standardThumbsPathsAvailable"] = nil }
        try generateWidgetResources(directory: root, check: false)
        try assertRejected(root, containing: "(one).standardThumbsPathsAvailable")

        for base in ["https://cdn.lil.org/previews/", "https://example.org/thumbs/",
                     "http://cdn.lil.org/thumbs/", "https://cdn.lil.org/thumbs/?v=1"] {
            try editItems(root) { items in
                items[0]["standardThumbsPathsAvailable"] = true
                items[0]["standardThumbsBaseURL"] = base
            }
            try generateWidgetResources(directory: root, check: false)
            try assertRejected(root, containing: "(one).standardThumbsBaseURL")
        }
        try editItems(root) { $0[0]["standardThumbsBaseURL"] = "https://cdn.lil.org/player/one/thumbs/" }
        try generateWidgetResources(directory: root, check: false)
        XCTAssertNoThrow(try validateCatalog(directory: root))

        try editItems(root) { items in
            items[0]["standardThumbsPathsAvailable"] = nil
            items[0]["standardThumbsBaseURL"] = nil
            items[0]["hasMid"] = false
        }
        try generateWidgetResources(directory: root, check: false)
        XCTAssertNoThrow(try validateCatalog(directory: root))

        try editItems(root) { items in
            items[0]["hasMid"] = nil
            items[0]["tokenCount"] = nil
            items[0]["script"] = script()
        }
        try generateWidgetResources(directory: root, check: false)
        XCTAssertNoThrow(try validateCatalog(directory: root))
    }

    func testOptionalManifestCheckRequiresAPlayablePreviewAndMatchingCount() throws {
        let root = try fixture()
        try editItems(root) { items in
            items[0]["urlPrefix"] = "https://cdn.lil.org/player/one/"
            items[0]["hasMid"] = false
        }
        try generateWidgetResources(directory: root, check: false)
        let file = root.appendingPathComponent("one.json")
        try Data(#"{"version":2,"count":1,"firstId":"1","urlSuffix":["1.mp4"]}"#.utf8).write(to: file)
        XCTAssertNoThrow(try validateCatalog(directory: root))
        try assertRejected(root, manifestDirectory: root, containing: "one.json", "preview")
        try Data(#"{"version":2,"count":0,"ids":[]}"#.utf8).write(to: file)
        try assertRejected(root, manifestDirectory: root, containing: "one.json", "count")
        try Data(#"{"version":2,"count":1,"firstId":"1","urlSuffix":["1.png"]}"#.utf8).write(to: file)
        XCTAssertNoThrow(try validateCatalog(directory: root, manifestDirectory: root))
    }

    func testWidgetSelectionNeedsAtLeastOneNonemptyCollectionOnEachWidgetPlatform() throws {
        let root = try fixture()
        try editItems(root) { items in
            items[0]["script"] = script()
            items[0]["generativeOnly"] = true
            items[0]["iosOnly"] = true
            items[0]["tokenCount"] = nil
            items[1]["tokenCount"] = 0
            items[1]["manifestTokenCount"] = 0
        }
        try Data(#"["one","two"]"#.utf8).write(to: root.appendingPathComponent("widget-eligible-collections.json"))
        try generateWidgetResources(directory: root, check: false)
        try assertRejected(root, containing: "widget-eligible-collections.json", "macOS", "visionOS")
        try editItems(root) { $0[1]["manifestTokenCount"] = 1 }
        try generateWidgetResources(directory: root, check: false)
        try assertRejected(root, containing: "macOS", "visionOS")
        try editItems(root) { $0[1]["tokenCount"] = 1 }
        try generateWidgetResources(directory: root, check: false)
        XCTAssertNoThrow(try validateCatalog(directory: root))
    }

    func testWidgetProjectionRejectsIdentityCollisions() {
        let items = Data("""
        [{"name":"A","internal_slug":"a","address":"contract","abId":"1","manifestTokenCount":1},
         {"name":"B","internal_slug":"b","address":"contract1","manifestTokenCount":1}]
        """.utf8)
        XCTAssertThrowsError(try widgetResources(
            catalog: CatalogJSON(items), eligibility: CatalogJSON(Data(#"["a","b"]"#.utf8))
        )) {
            XCTAssertTrue(String(describing: $0).contains("contract1"))
        }
    }

    func testValidationNeverCreatesOrRefreshesWidgetOutput() throws {
        let root = try fixture()
        let output = root.appendingPathComponent("widget-items.json")
        try FileManager.default.removeItem(at: output)
        try assertRejected(root, containing: "player-catalog widgets")
        try Data("[]\n".utf8).write(to: output)
        try assertRejected(root, containing: "player-catalog widgets")
    }
}
