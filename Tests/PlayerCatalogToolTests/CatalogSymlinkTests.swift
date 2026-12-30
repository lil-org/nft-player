import Foundation
import XCTest
@testable import PlayerCatalogTool

final class CatalogSymlinkTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        for name in ["links", "files"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        return root
    }

    private func link(_ file: URL, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: target)
    }

    private func sharedManifest(hardLink: Bool) throws -> URL {
        let root = try fixture()
        let first = root.appendingPathComponent("plain.json")
        let second = root.appendingPathComponent("filtered.json")
        try Data("{\"version\":2,\"count\":1,\"firstId\":\"1\"}\n".utf8).write(to: first)
        if hardLink {
            try FileManager.default.linkItem(at: first, to: second)
        } else {
            try link(second, to: "plain.json")
        }
        return root
    }

    func testConflictingSharedManifestsAbortBeforePublishingInEitherOrder() throws {
        let plain = #"{"internal_slug":"plain","manifestTokenCount":1,"hasUniformAspectRatio":false}"#
        let filtered = #"{"internal_slug":"filtered","tokenCount":0}"#
        for hardLink in [true, false] {
            for pair in [[plain, filtered], [filtered, plain]] {
                let root = try sharedManifest(hardLink: hardLink)
                let files = ["items.json", "early.json", "plain.json", "filtered.json"].map { root.appendingPathComponent($0) }
                let entries = [#"{"internal_slug":"early"}"#] + pair
                try Data("[\(entries.joined(separator: ","))]".utf8).write(to: files[0])
                try Data(#"{"version":2,"count":1,"ids":["1"]}"#.utf8).write(to: files[1])
                let before = try files.map { try Data(contentsOf: $0) }

                for check in [true, false] {
                    XCTAssertThrowsError(try updateMetadata(itemsPath: files[0], directory: root, check: check)) { error in
                        let message = String(describing: error)
                        XCTAssertTrue(message.contains("plain") && message.contains("filtered"), message)
                    }
                    XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
                }
            }
        }
    }

    func testCompatibleSharedManifestsUpdateTogether() throws {
        for hardLink in [true, false] {
            let root = try sharedManifest(hardLink: hardLink)
            let catalog = root.appendingPathComponent("items.json")
            let items = #"[{"internal_slug":"plain","tokenCount":0},{"internal_slug":"filtered","tokenCount":0}]"#
            try Data(items.utf8).write(to: catalog)
            XCTAssertEqual(try updateMetadata(itemsPath: catalog, directory: root, check: false).updated, 2)
            let bytes = try Data(contentsOf: root.appendingPathComponent("plain.json"))
            XCTAssertEqual(try TokenManifest(data: bytes).tokens.excludedMediaIndices, [0])
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("filtered.json")), bytes)
            XCTAssertEqual(try updateMetadata(itemsPath: catalog, directory: root, check: true).updated, 0)
        }
    }

    func testUpdatePreservesCatalogAndManifestLinks() throws {
        let root = try fixture()
        let catalog = root.appendingPathComponent("items.json")
        let manifest = root.appendingPathComponent("sample.json")
        let intermediate = root.appendingPathComponent("links/manifest")
        let catalogTarget = root.appendingPathComponent("files/catalog.json")
        let manifestTarget = root.appendingPathComponent("files/token.json")
        try Data(#"[{"internal_slug":"sample"}]"#.utf8).write(to: catalogTarget)
        try Data(#"{"version":2,"count":1,"ids":["1"]}"#.utf8).write(to: manifestTarget)
        try link(catalog, to: catalogTarget.path)
        try link(manifest, to: "links/manifest")
        try link(intermediate, to: "../files/token.json")

        XCTAssertEqual(try updateMetadata(itemsPath: catalog, directory: root, check: false).updated, 1)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: catalog.path), catalogTarget.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: manifest.path), "links/manifest")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: intermediate.path), "../files/token.json")
        XCTAssertEqual(try catalogRecords(from: Data(contentsOf: catalogTarget)).first?.manifestCount, 1)
        XCTAssertEqual(try String(contentsOf: manifestTarget, encoding: .utf8), "{\"version\":2,\"count\":1,\"firstId\":\"1\"}\n")
        XCTAssertEqual(try updateMetadata(itemsPath: catalog, directory: root, check: true).updated, 0)
    }

    func testUpdatePreservesHardLinkedCatalogAndManifestCopies() throws {
        let root = try fixture()
        let catalog = root.appendingPathComponent("items.json")
        let manifest = root.appendingPathComponent("sample.json")
        let published = root.appendingPathComponent("files")
        let publishedCatalog = published.appendingPathComponent("items.json")
        try Data(#"[{"internal_slug":"sample"}]"#.utf8).write(to: catalog)
        try Data(#"{"version":2,"count":1,"ids":["1"]}"#.utf8).write(to: manifest)
        try FileManager.default.linkItem(at: catalog, to: publishedCatalog)
        try FileManager.default.linkItem(at: manifest, to: published.appendingPathComponent("sample.json"))

        XCTAssertEqual(try updateMetadata(itemsPath: catalog, directory: root, check: false).updated, 1)
        XCTAssertEqual(try updateMetadata(itemsPath: publishedCatalog, directory: published, check: true).updated, 0)
    }

    func testWidgetsRejectOutputAliasesOfEitherInputEvenWhenContentMatches() throws {
        let inputs = ["items.json", "widget-eligible-collections.json"]
        for name in inputs {
            for hardLink in [true, false] {
                let root = try fixture()
                let input = root.appendingPathComponent(name)
                let output = root.appendingPathComponent("widget-items.json")
                for file in inputs { try Data("[]\n".utf8).write(to: root.appendingPathComponent(file)) }
                if hardLink {
                    try FileManager.default.linkItem(at: input, to: output)
                } else {
                    try link(output, to: "links/widget")
                    try link(root.appendingPathComponent("links/widget"), to: "../" + name)
                }
                for check in [true, false] {
                    XCTAssertThrowsError(try generateWidgetResources(directory: root, check: check),
                                         "\(name), hardLink=\(hardLink), check=\(check)")
                }
                XCTAssertEqual(try Data(contentsOf: input), Data("[]\n".utf8))
            }
        }
    }

    func testWidgetsCreateAndReplaceTheTargetOfADanglingRelativeChain() throws {
        let root = try fixture()
        let output = root.appendingPathComponent("widget-items.json")
        let intermediate = root.appendingPathComponent("links/widget")
        let target = root.appendingPathComponent("files/output.json")
        try Data("[]".utf8).write(to: root.appendingPathComponent("items.json"))
        try Data("[]".utf8).write(to: root.appendingPathComponent("widget-eligible-collections.json"))
        try link(output, to: "links/widget")
        try link(intermediate, to: "../files/output.json")

        XCTAssertThrowsError(try generateWidgetResources(directory: root, check: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        try generateWidgetResources(directory: root, check: false)
        XCTAssertEqual(try Data(contentsOf: target), Data("[]\n".utf8))
        try Data("stale".utf8).write(to: target)
        try generateWidgetResources(directory: root, check: false)
        XCTAssertEqual(try Data(contentsOf: target), Data("[]\n".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: output.path), "links/widget")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: intermediate.path), "../files/output.json")
        try generateWidgetResources(directory: root, check: true)
    }

    func testCircularLinksAreNeverReplaced() throws {
        let root = try fixture()
        let output = root.appendingPathComponent("widget-items.json")
        let intermediate = root.appendingPathComponent("links/widget")
        try link(output, to: "links/widget")
        try link(intermediate, to: "../widget-items.json")
        XCTAssertThrowsError(try CatalogOutput(output).write(Data()))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: output.path), "links/widget")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: intermediate.path), "../widget-items.json")
    }

    func testImportRefusesAConflictingLinkedOutput() throws {
        let root = try fixture()
        let input = root.appendingPathComponent("files")
        let output = root.appendingPathComponent("links")
        let existing = root.appendingPathComponent("existing.json")
        let linked = output.appendingPathComponent("sample.json")
        try Data(#"{"items":[]}"#.utf8).write(to: input.appendingPathComponent("sample.json"))
        try Data("existing".utf8).write(to: existing)
        try link(linked, to: "../existing.json")
        XCTAssertThrowsError(try importManifests(input: input, output: output))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: linked.path), "../existing.json")
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
        try Data("{\"version\":2,\"count\":0,\"ids\":[]}\n".utf8).write(to: existing)
        XCTAssertEqual(try importManifests(input: input, output: output).written, 0)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: linked.path), "../existing.json")
    }

    func testDanglingLastImportOutputPreventsEarlierWrites() throws {
        let root = try fixture()
        let input = root.appendingPathComponent("files")
        let output = root.appendingPathComponent("links")
        for name in ["a.json", "z.json"] {
            try Data(#"{"items":[]}"#.utf8).write(to: input.appendingPathComponent(name))
        }
        let dangling = output.appendingPathComponent("z.json")
        try link(dangling, to: "../missing.json")
        XCTAssertThrowsError(try importManifests(input: input, output: output)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("z.json") && message.contains("dangling"), message)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["z.json"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path), "../missing.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("missing.json").path))
    }
}
