import XCTest
import PlayerCatalog

final class CatalogScriptTests: XCTestCase {
    private let digest = String(repeating: "a1", count: 32)

    func testRendererMetadataRoundTripsWithoutRequiringSourcePins() throws {
        let data = Data(#"""
        {
          "kind": "svg", "projectId": "73", "renderingProfile": "artBlocks",
          "nftPlayerDisplayTuning": "sample", "requiresInitialCanvas": false,
          "additionalLibraries": ["p5js100", "three167"], "isModule": true,
          "externalAssetDependencies": [
            {"index": 0, "cid": "asset", "dependency_type": "ONCHAIN", "data": "value", "bytecode_address": "0x1"}
          ]
        }
        """#.utf8)
        let script = try JSONDecoder().decode(CatalogScript.self, from: data)
        XCTAssertEqual(script, CatalogScript(
            kind: .svg, projectId: "73", renderingProfile: .artBlocks, nftPlayerDisplayTuning: "sample",
            requiresInitialCanvas: false, additionalLibraries: [.p5js100, .three167], isModule: true,
            externalAssetDependencies: [
                .init(index: 0, cid: "asset", dependency_type: "ONCHAIN", data: "value", bytecode_address: "0x1")
            ]
        ))
        XCTAssertTrue(script.usesArtBlocksRenderer)
        XCTAssertEqual(try JSONDecoder().decode(CatalogScript.self, from: JSONEncoder().encode(script)), script)
        assertInvalid(script, path: "script.expectedByteCount")
    }

    func testSourceFormatsAndExplicitURLUseTheSamePinnedFilename() throws {
        for (kind, ext) in [(CatalogScript.Kind.js, "js"), (.svg, "js"), (.processingjs146, "pde"), (.html, "html")] {
            var script = CatalogScript(kind: kind, expectedByteCount: 123, sha256: digest)
            let descriptor = try XCTUnwrap(script.sourceDescriptor(for: "sample"))
            XCTAssertEqual(descriptor.url.absoluteString, "https://cdn.lil.org/player/scripts/sample.\(ext)")
            XCTAssertEqual(descriptor.filename, "\(digest).\(ext)")
            script.sourceURL = "https://cdn.lil.org/player/custom.js"
            let custom = try XCTUnwrap(script.sourceDescriptor(for: "sample"))
            XCTAssertEqual(custom.url.absoluteString, script.sourceURL)
            XCTAssertEqual(custom.filename, descriptor.filename)
        }
    }

    func testNativeRenderersHaveNoSource() throws {
        for kind in [CatalogScript.Kind.ponchoDrifellaNative, .cardNft2Native] {
            let script = CatalogScript(kind: kind)
            XCTAssertTrue(kind.isNativeRenderer)
            XCTAssertNil(try script.sourceDescriptor(for: "sample"))
            assertInvalid(.init(kind: kind, expectedByteCount: 1), path: "script")
            assertInvalid(.init(kind: kind, sha256: digest), path: "script")
            assertInvalid(.init(kind: kind, sourceURL: "https://cdn.lil.org/art.js"), path: "script")
            assertInvalid(.init(kind: kind, additionalLibraries: [.tone]), path: "script.additionalLibraries")
        }
    }

    func testPublicationRequiresProductionLibrariesButDecodingRemainsIndependent() throws {
        let unavailable: [CatalogScript.Kind] = [
            .ort1140, .seedrandom305, .p5svg, .p5js140, .p5js160, .three160, .three155, .babylon500
        ]
        for kind in unavailable {
            let script = CatalogScript(kind: kind, expectedByteCount: 1, sha256: digest)
            XCTAssertEqual(try JSONDecoder().decode(CatalogScript.self, from: JSONEncoder().encode(script)), script)
            assertInvalid(script, path: "script.kind")
        }
        for kind in [CatalogScript.Kind.js, .svg, .html, .twemoji, .three167, .p5js100] {
            let script = CatalogScript(kind: kind, additionalLibraries: [.tone1504], expectedByteCount: 1, sha256: digest)
            XCTAssertNotNil(try script.sourceDescriptor(for: "sample"))
        }
        for kind in unavailable + [.three167, .twemoji, .html, .js, .svg, .cardNft2Native] {
            let script = CatalogScript(
                kind: .js, additionalLibraries: [.tone, kind], expectedByteCount: 1, sha256: digest
            )
            assertInvalid(script, path: "script.additionalLibraries[1]")
        }
    }

    func testSourcePinsAllowSharedBytesAndDistinctVersionsButRejectConflicts() throws {
        var pins = CatalogSourcePins()
        var script = CatalogScript(kind: .js, expectedByteCount: 10, sha256: digest)
        try pins.register(XCTUnwrap(script.sourceDescriptor(for: "first")))
        script.sourceURL = "https://cdn.lil.org/player/scripts/first.js"
        try pins.register(XCTUnwrap(script.sourceDescriptor(for: "alias")))
        script.expectedByteCount = 11
        XCTAssertThrowsError(try pins.register(XCTUnwrap(script.sourceDescriptor(for: "wrong_size")))) {
            XCTAssertEqual(($0 as? CatalogIssue)?.path, "script.expectedByteCount")
        }
        script.sha256 = String(repeating: "2", count: 64)
        script.sourceURL = "https://CDN.LIL.ORG:443/player/scripts/first.js"
        XCTAssertThrowsError(try pins.register(XCTUnwrap(script.sourceDescriptor(for: "wrong_digest")))) {
            XCTAssertEqual(($0 as? CatalogIssue)?.path, "script.sourceURL")
        }
        script.sourceURL = "https://cdn.lil.org/player/scripts/first.js?v=2"
        try pins.register(XCTUnwrap(script.sourceDescriptor(for: "new_version")))
    }

    func testDotSegmentsResolveBeforePinningAndPreserveOtherEscapes() throws {
        var pins = CatalogSourcePins()
        var script = CatalogScript(kind: .js, expectedByteCount: 10, sha256: digest)
        for segment in ["..", "%2e%2E", ".%2e", "%2E."] {
            script.sourceURL = "https://cdn.lil.org/player/scripts/\(segment)/lib/%2E/p5js100.js"
            let source = try XCTUnwrap(script.sourceDescriptor(for: "sample"))
            XCTAssertEqual(source.url.absoluteString, "https://cdn.lil.org/player/lib/p5js100.js")
            XCTAssertThrowsError(try pins.register(source)) {
                XCTAssertTrue(String(describing: $0).contains("library:p5js100"))
            }
        }
        let name = "sample%2Ejs%2F%252e?version=%2e%2e"
        script.sourceURL = "https://cdn.lil.org/player/%2e/scripts/" + name
        let source = try XCTUnwrap(script.sourceDescriptor(for: "sample"))
        XCTAssertEqual(source.url.absoluteString, "https://cdn.lil.org/player/scripts/" + name)
        try pins.register(source)
    }

    func testArtworkPinsMustAgreeWithProductionLibraries() throws {
        var pins = CatalogSourcePins()
        for library in CatalogJavaScriptLibrary.pins {
            let owner = library.id
            var script = CatalogScript(
                kind: .js, expectedByteCount: library.expectedByteCount, sha256: digest,
                sourceURL: "https://CDN.LIL.ORG:443" + library.remoteURL.path()
            )
            XCTAssertThrowsError(try pins.register(XCTUnwrap(script.sourceDescriptor(for: "wrong_digest")))) {
                XCTAssertEqual(($0 as? CatalogIssue)?.path, "script.sourceURL")
                XCTAssertTrue(String(describing: $0).contains(owner))
            }
            script.sourceURL = nil
            script.sha256 = library.sha256
            script.expectedByteCount = library.expectedByteCount + 1
            XCTAssertThrowsError(try pins.register(XCTUnwrap(script.sourceDescriptor(for: "wrong_size")))) {
                XCTAssertEqual(($0 as? CatalogIssue)?.path, "script.expectedByteCount")
                XCTAssertTrue(String(describing: $0).contains(owner))
            }
            script.sourceURL = library.remoteURL.absoluteString
            script.expectedByteCount = library.expectedByteCount
            try pins.register(XCTUnwrap(script.sourceDescriptor(for: "matching")))
        }
    }

    func testSourceValidationIdentifiesTheInvalidField() {
        let script = CatalogScript(kind: .js, expectedByteCount: 1, sha256: digest)
        assertInvalid(script, slug: "../sample", path: "internal_slug")
        for count in [0, -1, 9_007_199_254_740_992] {
            assertInvalid(.init(kind: .js, expectedByteCount: count, sha256: digest), path: "script.expectedByteCount")
        }
        let invalidHashes: [String?] = [
            nil, digest.uppercased(), digest + "\n", String(digest.dropLast()), String(repeating: "g", count: 64)
        ]
        for hash in invalidHashes {
            assertInvalid(.init(kind: .js, expectedByteCount: 1, sha256: hash), path: "script.sha256")
        }
        for url in [
            "https://example.com/art.js", "http://cdn.lil.org/art.js", "https://cdn.lil.org/art.js#fragment",
            "https://user@cdn.lil.org/art.js", "https://cdn.lil.org:8443/art.js", "/relative.js"
        ] {
            var invalid = script
            invalid.sourceURL = url
            assertInvalid(invalid, path: "script.sourceURL")
        }
    }

    private func assertInvalid(_ script: CatalogScript, slug: String = "sample", path: String, line: UInt = #line) {
        XCTAssertThrowsError(try script.sourceDescriptor(for: slug), line: line) {
            XCTAssertEqual(($0 as? CatalogIssue)?.path, path, line: line)
        }
    }
}
