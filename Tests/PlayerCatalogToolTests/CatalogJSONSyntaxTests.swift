import Foundation
import XCTest
@testable import PlayerCatalogTool

final class CatalogJSONSyntaxTests: XCTestCase {
    private func items(custom: String) -> Data {
        Data("""
        [{"internal_slug":"sample","address":"sample","name":"Sample","chainId":1,"chain":"ethereum",
          "artists":["author"],"tokenCount":1,"manifestTokenCount":1,"hasUniformAspectRatio":false,
          "urlPrefix":"https://cdn.lil.org/player/sample/","hasMid":false,"custom":{"nested":[\(custom)]}}]
        """.utf8)
    }

    func testAllCatalogProjectionsRejectMalformedUnusedValues() throws {
        let eligible = try CatalogJSON(Data(#"["sample"]"#.utf8))
        let valid = items(custom: #"-1.25e+3,"a\nb",0.1,true,null"#)
        XCTAssertEqual(try catalogRecords(from: valid).map(\.slug), ["sample"])
        XCTAssertTrue(try artworkSources(catalog: valid).isEmpty)
        XCTAssertNoThrow(try widgetResources(catalog: CatalogJSON(valid), eligibility: eligible))

        for value in ["1e", "01", "1.", "-00.1", #""\q""#, #""\u00xz""#] {
            let data = items(custom: value)
            XCTAssertThrowsError(try catalogRecords(from: data), value)
            XCTAssertThrowsError(try artworkSources(catalog: data), value)
            XCTAssertThrowsError(try widgetResources(catalog: CatalogJSON(data), eligibility: eligible), value)
            XCTAssertThrowsError(try fixtures(
                catalog: data, directory: nil, staging: nil, seedOnly: false, download: nil
            ), value)
        }
    }

    private func widgetFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try Data(#"["sample"]"#.utf8).write(to: root.appendingPathComponent("widget-eligible-collections.json"))
        try Data(#"{"author":{"name":"Author","collections":["sample"]}}"#.utf8).write(to: root.appendingPathComponent("artists.json"))
        try items(custom: "1").write(to: root.appendingPathComponent("items.json"))
        try generateWidgetResources(directory: root, check: false)
        return root
    }

    func testWidgetPreviewValidatesStrictManifestSyntaxAndSchema() throws {
        let root = try widgetFixture()
        let manifest = root.appendingPathComponent("sample.json")
        let row = #""version":2,"count":1,"firstId":"1","urlSuffix":["1.png"]"#
        try Data("{\(row)}".utf8).write(to: manifest)
        XCTAssertNoThrow(try validateCatalog(directory: root, manifestDirectory: root))

        for (source, reason) in [
            ("{\(row),}", "Trailing comma"),
            (#"{\#(row),"count":1}"#, "Duplicate"),
            (#"{\#(row),"\u0076ersion":2}"#, "Duplicate"),
            (#"{\#(row),"contractParameters":[{"é":"a","e\u0301":"b"}]}"#, "Duplicate"),
            (#"{\#(row),"extra":true}"#, "Unsupported token manifest field extra"),
            (#"{"version":2,"count":1,"firstId":"1","urlTemplate":{"value":"id","suffix":".png","extra":42}}"#,
             "Unsupported token manifest field extra"),
            (#"{"version":2,"count":1000001,"firstId":"1"}"#, "supports up to")
        ] {
            try Data(source.utf8).write(to: manifest)
            XCTAssertThrowsError(try validateCatalog(directory: root, manifestDirectory: root), source) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains("sample.json") && message.contains(reason), message)
            }
        }
    }

    func testInvalidMetadataCannotPublishWidgetsOrRewriteManifests() throws {
        let root = try widgetFixture()
        let catalog = root.appendingPathComponent("items.json")
        let artists = root.appendingPathComponent("artists.json")
        let widget = root.appendingPathComponent("widget-items.json")
        let manifest = root.appendingPathComponent("sample.json")
        let original = Data(#"{"version":2,"count":1,"ids":["1"],"urlSuffix":["1.png"]}"#.utf8)
        try original.write(to: manifest)
        XCTAssertNoThrow(try validateCatalog(directory: root))

        try items(custom: "1e").write(to: catalog)
        XCTAssertThrowsError(try validateCatalog(directory: root)) {
            XCTAssertTrue(String(describing: $0).contains("items.json"))
        }
        let previous = Data("previous widget output".utf8)
        try previous.write(to: widget)
        XCTAssertThrowsError(try generateWidgetResources(directory: root, check: false))
        XCTAssertThrowsError(try updateMetadata(itemsPath: catalog, directory: root, check: false))
        XCTAssertEqual(try Data(contentsOf: widget), previous)
        XCTAssertEqual(try Data(contentsOf: manifest), original)
        XCTAssertEqual(try Data(contentsOf: catalog), items(custom: "1e"))

        try items(custom: "1").write(to: catalog)
        try Data(#"{"author":{"name":"Author","collections":["sample"],"custom":01}}"#.utf8).write(to: artists)
        XCTAssertThrowsError(try validateCatalog(directory: root)) {
            XCTAssertTrue(String(describing: $0).contains("artists.json"))
        }
    }
}
