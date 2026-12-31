import Foundation
import XCTest
@testable import PlayerCatalogTool

final class ManifestMetadataTests: XCTestCase {
    func testUpdateRepairsGeneratedFieldsAndPreservesCustomMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("items.json")
        let original = Data("""
        [
          {"internal_slug":"sample","manifestTokenCount":{"obsolete":true},"aspectRatio":[8,6],
           "custom":{"hasUniformAspectRatio":null,"keep":1},"hasUniformAspectRatio":0},
          {"internal_slug":"card_nft_2","script":{"kind":"native.card-nft-2"},"manifestTokenCount":null}
        ]
        """.utf8)
        try original.write(to: path)
        let sample = root.appendingPathComponent("sample.json")
        try Data("{\"version\":2,\"count\":1,\"firstId\":\"1\"}\n".utf8).write(to: sample)

        XCTAssertThrowsError(try updateMetadata(itemsPath: path, directory: root, check: true))
        XCTAssertEqual(try Data(contentsOf: path), original)
        XCTAssertEqual(try updateMetadata(itemsPath: path, directory: root, check: false).updated, 2)
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [[String: Any]])
        XCTAssertEqual(records[0]["manifestTokenCount"] as? Int, 1)
        XCTAssertEqual(records[0]["hasUniformAspectRatio"] as? Bool, true)
        XCTAssertEqual(records[0]["aspectRatio"] as? [Int], [8, 6])
        let custom = try XCTUnwrap(records[0]["custom"] as? [String: Any])
        XCTAssertTrue(custom["hasUniformAspectRatio"] is NSNull)
        XCTAssertEqual(custom["keep"] as? Int, 1)
        XCTAssertNil(records[1]["manifestTokenCount"])
        XCTAssertNil(records[1]["hasUniformAspectRatio"])
        XCTAssertEqual(try updateMetadata(itemsPath: path, directory: root, check: true).updated, 0)
    }

    func testInvalidManifestInputsIdentifyTheCollectionAndField() {
        for (key, value) in [
            ("script", #"{"kind":"unknown"}"#), ("urlPrefix", "false"),
            ("aspectRatio", "[9007199254740992,1]"), ("tokenCount", "true")
        ] {
            let data = Data(#"[{"internal_slug":"sample","\#(key)":\#(value)}]"#.utf8)
            XCTAssertThrowsError(try catalogRecords(from: data)) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains("sample") && message.contains(key), message)
                if key == "script" { XCTAssertTrue(message.contains("script.kind"), message) }
            }
        }
    }

    func testOnlyTheNativeRangedCollectionCanSkipItsManifest() throws {
        for (slug, kind, required) in [
            ("card_nft_2", "native.card-nft-2", false), ("other", "native.card-nft-2", true),
            ("card_nft_2", "native.poncho-drifella", true), ("card_nft_2", "js", true)
        ] {
            let data = Data(#"[{"internal_slug":"\#(slug)","script":{"kind":"\#(kind)"}}]"#.utf8)
            let item = try XCTUnwrap(catalogRecords(from: data).first)
            XCTAssertEqual(item.requiresManifest, required)
        }
    }
}
