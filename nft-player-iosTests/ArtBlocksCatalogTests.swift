import Foundation
import PlayerMedia
import PlayerMediaCache
import XCTest
import PlayerCatalog
@testable import nft_player_ios

extension CollectionTokens.Items {
    nonisolated func resolvingAspectRatios(default aspectRatio: AspectRatio?) -> [CollectionTokens.Item] {
        map { $0.resolvingAspectRatio(default: aspectRatio) }
    }
}

nonisolated final class ArtBlocksCatalogTests: CollectionTokenFixtureTestCase {}

@MainActor
extension ArtBlocksCatalogTests {
    private var tokenFixture: Data {
        Data("""
        {
          "version": 2,
          "count": 5,
          "ids": ["legacy", "extension", "named-hash", "named-extension", "hash-only"],
          "urlSuffix": ["legacy.png", "extension.JPG", "named.png", "named.webp", "art.png"],
          "name": [null, null, "Named artwork", "Extension artwork", null],
          "hash": [null, null, "0xabc", null, "0xdef"],
          "aspectRatio": [null, null, [16, 9], null, null]
        }
        """.utf8)
    }

    private func tokenData(items: [[String: Any]]) throws -> Data {
        var payload: [String: Any] = [
            "version": 2,
            "count": items.count,
            "ids": try items.map { try XCTUnwrap($0["id"] as? String) }
        ]
        for key in Set(items.flatMap(\.keys)).subtracting(["id"]) {
            payload[key] = items.map { $0[key] ?? NSNull() }
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    private func tokenData(rows: String) throws -> Data {
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rows.utf8)) as? [[String: Any]])
        return try tokenData(items: items)
    }

    private func collectionFixture(metadata: [String: Any] = [:]) throws -> SuggestedItem {
        var payload: [String: Any] = [
            "name": "Fixture", "address": "0xfixture", "chainId": 1,
            "chain": "ethereum", "tokenCount": 5, "artists": [],
            "internal_slug": "fixture", "manifestTokenCount": 5, "hasUniformAspectRatio": false
        ]
        payload.merge(metadata) { _, value in value }
        return try JSONDecoder().decode(SuggestedItem.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    func testCollectionTokensPreserveNamesHashesSuffixesAndAspectRatiosAfterRoundTrip() throws {
        let collection = try collectionFixture(metadata: ["urlPrefix": "https://example.com/", "aspectRatio": [3, 4]])
        let tokens = try CollectionTokens(data: tokenFixture)
        XCTAssertEqual(tokens.items.map(\.id), ["legacy", "extension", "named-hash", "named-extension", "hash-only"])
        XCTAssertEqual(tokens.items.map(\.urlSuffix), [
            "legacy.png", "extension.JPG", "named.png", "named.webp", "art.png"
        ])
        XCTAssertEqual(tokens.items.map(\.name), [nil, nil, "Named artwork", "Extension artwork", nil])
        XCTAssertEqual(tokens.items.map(\.hash), [nil, nil, "0xabc", nil, "0xdef"])
        XCTAssertEqual(tokens.items[2].aspectRatio, AspectRatio(width: 16, height: 9))
        XCTAssertNil(tokens.items[0].aspectRatio)
        XCTAssertEqual(tokens.items[0].resolvingAspectRatio(default: collection.aspectRatio).aspectRatio, AspectRatio(width: 3, height: 4))

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(tokens)
        let restored = try JSONDecoder().decode(CollectionTokens.self, from: encoded)
        XCTAssertEqual(restored.items.map(\.urlSuffix), tokens.items.map(\.urlSuffix))
        XCTAssertEqual(restored.items.map(\.name), tokens.items.map(\.name))
        XCTAssertEqual(restored.items.map(\.hash), tokens.items.map(\.hash))
        XCTAssertEqual(restored.items.map(\.aspectRatio), tokens.items.map(\.aspectRatio))
        XCTAssertEqual(try encoder.encode(restored), encoded)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["version", "count", "ids", "name", "hash", "urlSuffix", "aspectRatio"])
        XCTAssertEqual(payload["version"] as? Int, 2)
        XCTAssertEqual(payload["count"] as? Int, 5)
        XCTAssertEqual((payload["urlSuffix"] as? [String])?.first, "legacy.png")
        let ratios = try XCTUnwrap(payload["aspectRatio"] as? [Any])
        XCTAssertTrue(ratios[0] is NSNull)
        XCTAssertEqual(ratios[2] as? [Int], [16, 9])
    }

    func testIndividualTokenRoundTripPreservesSuffixAndRatio() throws {
        let tokens = try CollectionTokens(data: tokenFixture)
        for index in [0, 2] {
            let token = tokens.items[index].resolvingAspectRatio(default: AspectRatio(width: 3, height: 4))
            let restored = try JSONDecoder().decode(CollectionTokens.Item.self, from: JSONEncoder().encode(token))
            XCTAssertEqual(restored.id, token.id)
            XCTAssertEqual(restored.name, token.name)
            XCTAssertEqual(restored.urlSuffix, token.urlSuffix)
            XCTAssertEqual(restored.aspectRatio, token.aspectRatio)
            XCTAssertEqual(restored.hash, token.hash)
        }
        XCTAssertNil(tokens.items[0].aspectRatio)
    }

    func testDownloadableTokensPreserveNamesExtensionsAndAspectRatios() throws {
        let collection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collectionFixture(
            metadata: ["urlPrefix": "https://example.com/", "aspectRatio": [3, 4]]
        )))
        let tokens = try CollectionTokens(data: tokenFixture).downloadableItems
        XCTAssertEqual(tokens.map(\.id), ["legacy", "extension", "named-hash", "named-extension", "hash-only"])
        XCTAssertEqual(tokens.map(\.name), [nil, nil, "Named artwork", "Extension artwork", nil])
        XCTAssertEqual(tokens.map { $0.resolvedFileExtension(collection: collection) }, ["png", "jpg", "png", "webp", "png"])
        XCTAssertEqual(tokens[2].resolvedURLString(collection: collection), "https://example.com/named.png")
        XCTAssertEqual(tokens[4].resolvedURLString(collection: collection), "https://example.com/art.png")
        XCTAssertEqual(tokens[2].aspectRatio, AspectRatio(width: 16, height: 9))
        XCTAssertNil(tokens[0].aspectRatio)
        XCTAssertEqual(tokens[0].resolvedAspectRatio(collection: collection), AspectRatio(width: 3, height: 4))
    }

    func testDownloadableMediaExtensionsUseURLPathsThenFirstQueryHint() throws {
        let collection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collectionFixture(
            metadata: ["urlPrefix": "https://example.com/"]
        )))
        let cases: [(suffix: String, expected: String?)] = [
            ("1.SVG?ext=png#frame", "svg"),
            ("2?ext=%20.HTML%20", "html"),
            ("3?ext=PNG#preview", "png"),
            ("4?format=png", nil),
            ("5?ext=", nil),
            ("6.webp", "webp"),
            ("7?ext=jpg&ext=png", "jpg"),
            ("8?ext=&ext=png", nil),
            ("9?ext&ext=png", nil),
            ("10#ext=png", nil),
            ("11?next=image.png", nil),
            ("12.txt?ext=png", "txt"),
            ("13?ext=unknown", "unknown"),
            ("14?ext=%20.%20", nil),
            ("15?EXT=png", nil),
            ("16", nil)
        ]
        let data = try tokenData(items: cases.enumerated().map {
            ["id": String($0.offset), "urlSuffix": $0.element.suffix]
        })
        let payload = try CollectionTokens(data: data)
        for (token, entry) in zip(payload.downloadableItems, cases) {
            XCTAssertEqual(token.resolvedFileExtension(collection: collection), entry.expected, entry.suffix)
        }
    }

    func testRemovedTokenFileExtensionsAreIgnoredAndNotEncoded() throws {
        let collection = try collectionFixture(metadata: ["urlPrefix": "https://example.com/"])
        let downloadableCollection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collection))
        let data = try tokenData(rows: """
        [
            {"id":"1","urlSuffix":"extensionless","fileExtension":"html"},
            {"id":"2","urlSuffix":"art.JPG","fileExtension":"webp"},
            {"id":"3","urlSuffix":"art?ext=html","fileExtension":"png"}
        ]
        """)
        let bundled = try CollectionTokens(data: data)
        let downloadable = bundled.downloadableItems
        XCTAssertEqual(
            downloadable.map { $0.resolvedFileExtension(collection: downloadableCollection) },
            [nil, "jpg", "html"]
        )
        let encoded = try JSONEncoder().encode(downloadable)
        let items = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        for item in items {
            XCTAssertEqual(Set(item.keys), ["id", "urlSuffix"])
        }
    }

    func testRemovedTokenMetadataIsIgnoredAndNotEncoded() throws {
        let data = Data(#"{"version":2,"count":1,"firstId":"1","urlSuffix":["https://example.com/1"],"isComplete":false,"defaultFileExtension":"html","urlPrefix":"https://ignored.example/","hasMid":false}"#.utf8)
        let bundled = try JSONDecoder().decode(CollectionTokens.self, from: data)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(bundled)) as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), ["version", "count", "ids", "urlSuffix"])
        XCTAssertNil(bundled.items.first?.aspectRatio)

        let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == "terraforms" })
        let collection = try XCTUnwrap(DownloadableCollectionIndexItem(item: item))
        XCTAssertNil(try XCTUnwrap(bundled.downloadableItems.first).resolvedFileExtension(collection: collection))
    }

    func testTerraformsURLHintsPreserveHTMLMediaAndThumbnails() throws {
        let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == "terraforms" })
        let tokens = try prepareCollectionFixture(item.id).tokens
        XCTAssertEqual(tokens.items.count, 9844)
        XCTAssertEqual(CollectionCatalog.tokenCount(specificCollectionId: item.id), 9844)

        for (index, token) in tokens.items.resolvingAspectRatios(default: item.aspectRatio).enumerated() {
            XCTAssertEqual(token.urlSuffix, "\(token.id)?ext=html")
            let descriptor = try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: item.id, tokenIndex: index))
            guard case let .html(url, fileExtension) = descriptor.media else {
                XCTFail("Expected HTML for Terraforms token \(token.id)")
                continue
            }
            XCTAssertEqual(descriptor.tokenId, token.id)
            XCTAssertEqual(url.absoluteString, "https://tokens.mathcastles.xyz/terraforms/token-html/\(token.id)?ext=html")
            XCTAssertEqual(fileExtension, "html")
            let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(specificCollectionId: item.id, tokenIndex: index))
            XCTAssertEqual(sources.thumbnailDescriptor.url.absoluteString, "https://cdn.lil.org/player/terraforms/thumbs/\(token.id).webp")
        }
    }

    func testRawTokenRoundTripPreservesSuffixesAndOnlyItemOverrides() throws {
        let tokens = try JSONDecoder().decode(CollectionTokens.self, from: tokenFixture)
        let encoded = try JSONEncoder().encode(tokens)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["version", "count", "ids", "name", "hash", "urlSuffix", "aspectRatio"])
        XCTAssertEqual(payload["version"] as? Int, 2)
        XCTAssertEqual(payload["count"] as? Int, 5)
        XCTAssertEqual((payload["urlSuffix"] as? [String])?.first, "legacy.png")
        let ratios = try XCTUnwrap(payload["aspectRatio"] as? [Any])
        XCTAssertTrue(ratios[0] is NSNull)
        XCTAssertEqual(ratios[2] as? [Int], [16, 9])
    }

    func testTokensPreserveFullURLsWithAnEmptyOrAbsentPrefix() throws {
        let urls = ["https://example.com/art.png?size=2#preview", "https://other.example/art?ext=JPG"]
        for metadata: [String: Any] in [["urlPrefix": ""], [:]] {
            let collection = try collectionFixture(metadata: metadata)
            let downloadableCollection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collection))
            let data = try tokenData(items: [
                ["id": "1", "urlSuffix": urls[0], "hash": "0xabc"],
                ["id": "2", "urlSuffix": urls[1]]
            ])
            let bundled = try CollectionTokens(data: data)
            let downloadable = bundled.downloadableItems
            XCTAssertEqual(bundled.items.compactMap(\.urlSuffix), urls)
            XCTAssertEqual(downloadable.compactMap { $0.resolvedURLString(collection: downloadableCollection) }, urls)
            XCTAssertEqual(bundled.items[0].hash, "0xabc")
            XCTAssertEqual(downloadable[1].resolvedFileExtension(collection: downloadableCollection), "jpg")
        }
    }

    func testTokensIgnoreRemovedFieldsAndResolveSuffixesAndImplicitSources() throws {
        let collection = try collectionFixture(metadata: ["urlPrefix": "https://prefix.example/"])
        let downloadableCollection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collection))
        let data = try tokenData(rows: """
        [
            {"id":"a","urlSuffix":"a.png","url":"https://ignored.example/a","sh":"asset",
             "imageAspectRatio":[1,1],"referencePixelSize":[2400,3600],
             "previewImageAspectRatio":[2,3],"previewReferencePixelSize":[1200,1800],
             "previewContractParameters":{"ignored":"value"}},
            {"id":"b","url":"https://ignored.example/b","sh":"asset"},
            {"id":"c"}
        ]
        """)
        let bundled = try CollectionTokens(data: data)
        let downloadable = bundled.downloadableItems
        XCTAssertEqual(bundled.items.map(\.urlSuffix), ["a.png", nil, nil])
        XCTAssertEqual(downloadable.map { $0.resolvedURLString(collection: downloadableCollection) }, [
            "https://prefix.example/a.png",
            nil,
            nil
        ])
        for item in downloadable.dropFirst() {
            XCTAssertNil(item.resolvedMedia(collection: downloadableCollection))
        }
        XCTAssertNil(bundled.items[0].contractParameters)
        XCTAssertNil(bundled.items[0].aspectRatio)
        let encoded = try JSONEncoder().encode(downloadable[0])
        let item = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(item.keys), ["id", "urlSuffix"])
        let restored = try CollectionTokens(data: JSONEncoder().encode(bundled))
        XCTAssertEqual(restored.items.map(\.urlSuffix), bundled.items.map(\.urlSuffix))
    }

    func testDownloadableTokenCarriesItsDescriptorAndBuildsImageFallbackWithNeighbor() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "tigerbob"))
        try prepareCollectionFixture(item.id)
        let count = CollectionCatalog.tokenCount(specificCollectionId: item.id)
        XCTAssertGreaterThan(count, 1)
        for index in [0, count - 1] {
            let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: index))
            let primary = try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(
                specificCollectionId: item.id, tokenIndex: index
            ))
            XCTAssertEqual(token.content, .downloadable(primary))
            for direction in [PlayerMediaPrefetchDirection.forward, .backward] {
                let adjacent = index + direction.adjacentOffset
                let next = CollectionCatalog.downloadableMediaDescriptor(
                    specificCollectionId: item.id, tokenIndex: adjacent
                )
                XCTAssertEqual(next == nil, !(0..<count).contains(adjacent))
                let request = PlayerMediaSelection(primary, direction: direction)
                XCTAssertEqual(request.fallbackHTML, PlayerMediaHTML.createImageHTML(
                    imageURL: primary.url.absoluteString, nextImageURL: next?.url.absoluteString
                ))
            }
        }
    }

    func testDownloadableMediaWrappersProtectAssetsBeforeScripts() throws {
        let documents = [
            PlayerMediaHTML.createImageHTML(imageURL: "https://cdn.lil.org/image.png"),
            PlayerMediaHTML.createVideoHTML(videoURL: "https://cdn.lil.org/video.mp4"),
            PlayerMediaHTML.createInlineHTMLDocumentHTML(
                documentHTML: "<html><head><script>window.ready = true;</script></head></html>",
                baseURL: "https://tokens.mathcastles.xyz/terraforms/token-html/42?ext=html"
            ),
        ]
        for document in documents {
            let policy = try XCTUnwrap(document.range(of: ArtworkAssetPolicy.contentSecurityPolicyMetaTag))
            let script = try XCTUnwrap(document.range(of: "<script>"))
            XCTAssertLessThan(policy.lowerBound, script.lowerBound)
        }
        XCTAssertEqual(documents[2].components(separatedBy: "Content-Security-Policy").count - 1, 2)
        XCTAssertTrue(documents[2].contains(".srcdoc = documentHTML;"))

        let placeholder = PlayerMediaHTML.createHTMLDocumentPlaceholder()
        XCTAssertTrue(placeholder.contains(ArtworkAssetPolicy.contentSecurityPolicyMetaTag))
        XCTAssertFalse(placeholder.contains(".src ="))
        XCTAssertFalse(placeholder.contains("src="))
    }

    func testTokensUseCollectionRatioAndPreserveItemOverrides() throws {
        let collection = try collectionFixture(metadata: ["aspectRatio": [32, 18]])
        let downloadableCollection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collection))
        let data = try tokenData(rows: #"[{"id":"a"},{"id":"b","aspectRatio":[6,8]},{"id":"c","aspectRatio":[64,36]}]"#)
        let expected = [AspectRatio(width: 16, height: 9), AspectRatio(width: 3, height: 4), AspectRatio(width: 16, height: 9)]
        let bundled = try CollectionTokens(data: data)
        let downloadable = bundled.downloadableItems
        XCTAssertNil(bundled.items[0].aspectRatio)
        XCTAssertNil(downloadable[0].aspectRatio)
        XCTAssertEqual(bundled.items.resolvingAspectRatios(default: collection.aspectRatio).compactMap(\.aspectRatio), expected)
        XCTAssertEqual(downloadable.compactMap { $0.resolvedAspectRatio(collection: downloadableCollection) }, expected)
        let encoded = try JSONEncoder().encode(bundled)
        let restored = try CollectionTokens(data: encoded)
        XCTAssertEqual(restored.items.resolvingAspectRatios(default: collection.aspectRatio).compactMap(\.aspectRatio), expected)
        XCTAssertNil(restored.items[0].aspectRatio)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["version", "count", "ids", "aspectRatio"])
    }

    func testTokenRatiosWorkWithoutACollectionDefault() throws {
        let collection = try collectionFixture()
        let downloadableCollection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collection))
        let data = try tokenData(rows: #"[{"id":"a","aspectRatio":[4,3]},{"id":"b"}]"#)
        let bundled = try CollectionTokens(data: data)
        let downloadable = bundled.downloadableItems
        let expected: [AspectRatio?] = [AspectRatio(width: 4, height: 3), nil]
        XCTAssertEqual(bundled.items.map(\.aspectRatio), expected)
        XCTAssertEqual(downloadable.map(\.aspectRatio), expected)
        XCTAssertEqual(bundled.items.resolvingAspectRatios(default: collection.aspectRatio).map(\.aspectRatio), expected)
        XCTAssertEqual(downloadable.map { $0.resolvedAspectRatio(collection: downloadableCollection) }, expected)
        let encoded = try JSONEncoder().encode(bundled)
        let restored = try JSONDecoder().decode(CollectionTokens.self, from: encoded)
        XCTAssertEqual(restored.items.map(\.aspectRatio), expected)
    }

    func testCollectionMetadataCanBeAbsentOrNull() throws {
        for metadata: [String: Any] in [[:], ["aspectRatio": NSNull(), "urlPrefix": NSNull(), "hasMid": NSNull()]] {
            let collection = try collectionFixture(metadata: metadata)
            let downloadableCollection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collection))
            let data = try tokenData(rows: #"[{"id":"a","aspectRatio":null,"urlSuffix":"https://example.com/a.png"}]"#)
            let bundled = try CollectionTokens(data: data)
            let downloadable = bundled.downloadableItems
            XCTAssertNil(try XCTUnwrap(bundled.items.first).aspectRatio)
            XCTAssertNil(try XCTUnwrap(downloadable.first).aspectRatio)
            XCTAssertEqual(bundled.items.first?.urlSuffix, "https://example.com/a.png")
            XCTAssertEqual(downloadable.first?.resolvedURLString(collection: downloadableCollection), "https://example.com/a.png")
            XCTAssertTrue(downloadableCollection.hasMid)
        }
    }

    func testDecodersRejectMalformedCollectionAndItemAspectRatios() throws {
        let invalidRatios: [Any] = [[], [1], [1, 1, 1], [0, 1], [-1, 1], [1.5, 1], ["1", "1"], "1:1", ["width": 1, "height": 1]]
        for ratio in invalidRatios {
            XCTAssertThrowsError(try collectionFixture(metadata: ["aspectRatio": ratio]))
            let data = try tokenData(items: [["id": "a", "aspectRatio": ratio]])
            XCTAssertThrowsError(try JSONDecoder().decode(CollectionTokens.self, from: data))
        }
    }

    func testCollectionTokensRequireCompactManifests() throws {
        for json in [
            #"{"items":[["a","a.png"]]}"#,
            #"{"items":[{"id":"a","urlSuffix":"a.png"}]}"#,
            #"{"version":1,"count":1,"ids":["a"]}"#
        ] {
            let data = Data(json.utf8)
            XCTAssertThrowsError(try CollectionTokens(data: data), json)
        }
        let item = Data(#"{"id":"a","urlSuffix":"a.png"}"#.utf8)
        let token = try JSONDecoder().decode(CollectionTokens.Item.self, from: item)
        XCTAssertEqual(token.id, "a")
        XCTAssertEqual(token.urlSuffix, "a.png")
    }

    func testCompactTokenRangesAndExplicitIdentifiersPreserveExactValues() throws {
        let cases: [(json: String, ids: [String])] = [
            (#"{"version":2,"count":3,"firstId":"7"}"#, ["7", "8", "9"]),
            (#"{"version":2,"count":2,"firstId":"9223372036854775806"}"#, ["9223372036854775806", "9223372036854775807"]),
            (#"{"version":2,"count":0,"ids":[]}"#, []),
            (#"{"version":2,"count":5,"ids":["01","-1","9223372036854775808","mint-address","9"]}"#,
             ["01", "-1", "9223372036854775808", "mint-address", "9"])
        ]
        for entry in cases {
            let data = Data(entry.json.utf8)
            let tokens = try CollectionTokens(data: data)
            XCTAssertEqual(tokens.items.map(\.id), entry.ids)
            XCTAssertEqual(tokens.downloadableItems, tokens.items)
        }
    }

    func testCompactOptionalColumnsAndExclusionsSurviveRoundTrip() throws {
        let data = Data("""
        {"version":2,"count":3,"firstId":"0",
         "name":[null,"Second",null],"hash":["0xabc",null,"0xdef"],
         "urlSuffix":[null,"art.html",null],"aspectRatio":[null,[6,8],[16,9]],
         "contractParameters":[{"a":"1","b":"two"},null,{}],"excludedMediaIndices":[1]}
        """.utf8)
        let tokens = try CollectionTokens(data: data)
        let restored = try CollectionTokens(data: JSONEncoder().encode(tokens))
        for payload in [tokens, restored] {
            XCTAssertEqual(payload.items.map(\.id), ["0", "1", "2"])
            XCTAssertEqual(payload.items.map(\.name), [nil, "Second", nil])
            XCTAssertEqual(payload.items.map(\.hash), ["0xabc", nil, "0xdef"])
            XCTAssertEqual(payload.items.map(\.urlSuffix), [nil, "art.html", nil])
            XCTAssertEqual(payload.items.map(\.aspectRatio), [nil, AspectRatio(width: 3, height: 4), AspectRatio(width: 16, height: 9)])
            XCTAssertEqual(payload.items.map(\.contractParameters), [["a": "1", "b": "two"], nil, [:]])
            XCTAssertEqual(payload.excludedMediaIndices, [1])
        }
    }

    func testCompactTemplatesUseSourcePositionsBeforeDownloadableSelection() throws {
        for (value, suffixes) in [
            ("id", ["mint-a.png", "mint-b.png", "mint-c.png"]),
            ("index0", ["0.png", "1.png", "2.png"]),
            ("index1", ["1.png", "2.png", "3.png"])
        ] {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": 3, "ids": ["mint-a", "mint-b", "mint-c"],
                "urlTemplate": ["value": value, "suffix": ".png"], "excludedMediaIndices": [0, 2]
            ])
            let tokens = try CollectionTokens(data: data)
            XCTAssertEqual(tokens.items.map(\.urlSuffix), suffixes)
            let downloadable = tokens.downloadableItems
            XCTAssertEqual(downloadable.map(\.id), ["mint-b"])
            XCTAssertEqual(downloadable.map(\.urlSuffix), [suffixes[1]])
        }
    }

    func testCompactDecoderRejectsMalformedRepresentations() throws {
        let invalid: [String] = [
            #"{"version":3,"count":1,"ids":["0"]}"#,
            #"{"version":2,"count":-1,"ids":[]}"#,
            #"{"version":2,"count":1.5,"firstId":"0"}"#,
            #"{"version":2,"count":1}"#,
            #"{"version":2,"count":1,"firstId":"0","ids":["0"]}"#,
            #"{"version":2,"count":1,"firstId":0}"#,
            #"{"version":2,"count":1,"firstId":"-1"}"#,
            #"{"version":2,"count":1,"firstId":"01"}"#,
            #"{"version":2,"count":1,"firstId":"+1"}"#,
            #"{"version":2,"count":1,"firstId":"9223372036854775808"}"#,
            #"{"version":2,"count":2,"firstId":"9223372036854775807"}"#,
            #"{"version":2,"count":2,"ids":["0"]}"#,
            #"{"version":2,"count":1,"ids":[0]}"#,
            #"{"version":2,"count":1,"ids":[null]}"#,
            #"{"version":2,"count":1,"ids":[""]}"#,
            #"{"version":2,"count":1,"ids":["0"],"items":[{"id":"0"}]}"#,
            #"{"version":2,"count":1,"ids":["0"],"name":[]}"#,
            #"{"version":2,"count":1,"ids":["0"],"hash":[null,null]}"#,
            #"{"version":2,"count":1,"ids":["0"],"contractParameters":[]}"#,
            #"{"version":2,"count":1,"ids":["0"],"urlSuffix":["a","b"]}"#,
            #"{"version":2,"count":1,"ids":["0"],"aspectRatio":[]}"#,
            #"{"version":2,"count":1,"ids":["0"],"urlTemplate":{"value":"id","suffix":".png"},"urlSuffix":["0.png"]}"#,
            #"{"version":2,"count":1,"ids":["0"],"urlTemplate":{"value":"index2","suffix":".png"}}"#,
            #"{"version":2,"count":1,"ids":["0"],"urlTemplate":{"value":"id"}}"#,
            #"{"version":2,"count":1,"ids":["0"],"excludedMediaIndices":[-1]}"#,
            #"{"version":2,"count":1,"ids":["0"],"excludedMediaIndices":[1]}"#,
            #"{"version":2,"count":2,"firstId":"0","excludedMediaIndices":[0,0]}"#,
            #"{"version":2,"count":2,"firstId":"0","excludedMediaIndices":[1,0]}"#
        ]
        for json in invalid {
            let data = Data(json.utf8)
            XCTAssertThrowsError(try CollectionTokens(data: data), json)
        }
    }

    func testDownloadableSelectionMatchesMediaResolutionAndPreservesDuplicates() throws {
        let collection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collectionFixture(
            metadata: ["urlPrefix": "https://cdn.lil.org/artwork/"]
        )))
        let cases: [(suffixes: [String], exclusions: [Int])] = [
            (["a.png", "b?ext=html", "c.svg"], []),
            (["a.txt", "b", "c?ext="], [0, 1, 2]),
            (["a.txt", "b.png", "c?ext=&ext=png", "d?ext=%20.HTML%20", "e.SVG?ext=jpg"], [0, 2])
        ]
        for entry in cases {
            let ids = entry.suffixes.indices.map { $0 < 3 ? "duplicate" : String($0) }
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": ids.count, "ids": ids,
                "urlSuffix": entry.suffixes, "excludedMediaIndices": entry.exclusions
            ])
            let payload = try CollectionTokens(data: data)
            let accepted = payload.items.filter { $0.resolvedMedia(collection: collection) != nil }
            let downloadable = payload.downloadableItems
            XCTAssertEqual(Array(downloadable), accepted)
            XCTAssertEqual(payload.items.count, ids.count)
            if entry.exclusions == [0, 2] {
                XCTAssertEqual(downloadable.map(\.id), ["duplicate", "3", "4"])
                XCTAssertEqual(downloadable.first?.urlSuffix, "b.png")
            }
        }
    }

    func testTokenIndexUsesFirstMatchingIDAndPreservesAspectRatioOrderAfterExclusions() async throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":4,"ids":["a","b","a","a"],
         "aspectRatio":[[1,1],null,[16,9],null],"excludedMediaIndices":[0]}
        """.utf8))
        let portrait = AspectRatio(width: 3, height: 4)
        let wide = AspectRatio(width: 16, height: 9)
        let all = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: portrait)
        let filtered = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: portrait)

        let firstA = await all.index(for: "a")
        XCTAssertEqual(firstA, 0)
        let firstB = await all.index(for: "b")
        XCTAssertEqual(firstB, 1)
        let missing = await all.index(for: "missing")
        XCTAssertNil(missing)
        let originalRatios = await all.aspectRatioProfile
        XCTAssertEqual(originalRatios, .variable([AspectRatio(width: 1, height: 1), portrait, wide, portrait]))
        let includedB = await filtered.index(for: "b")
        XCTAssertEqual(includedB, 0)
        let includedA = await filtered.index(for: "a")
        XCTAssertEqual(includedA, 1)
        let missingFiltered = await filtered.index(for: "missing")
        XCTAssertNil(missingFiltered)
        let filteredRatios = await filtered.aspectRatioProfile
        XCTAssertEqual(filteredRatios, .variable([portrait, wide, portrait]))
        XCTAssertEqual(filtered.token(at: 1), tokens.items[2])
        XCTAssertNil(filtered.token(at: -1))
        XCTAssertNil(filtered.token(at: 3))
    }

    func testLargeTemplatedRangeUsesDirectLookupAndCanonicalIDs() async throws {
        let tokens = try CollectionTokens(data: Data("""
        {"version":2,"count":1000000000,"firstId":"7",
         "urlTemplate":{"value":"index1","suffix":".jpg"},"excludedMediaIndices":[0,2,3,999999998]}
        """.utf8))
        let ratio = AspectRatio(width: 16, height: 9)
        let index = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: ratio)
        XCTAssertEqual(index.tokens.count, 999_999_996)
        let profile = await index.aspectRatioProfile
        XCTAssertEqual(profile, .uniform(ratio))
        XCTAssertEqual(index.token(at: 0)?.id, "8")
        XCTAssertEqual(index.token(at: 1)?.urlSuffix, "5.jpg")
        let second = await index.index(for: "11")
        XCTAssertEqual(second, 1)
        let last = await index.index(for: "1000000006")
        XCTAssertEqual(last, index.tokens.count - 1)
        XCTAssertEqual(index.tokens.last?.urlSuffix, "1000000000.jpg")
        for invalid in ["", "08", " 8", "8 ", "-8", "+8", "6", "7", "9", "10", "1000000005", "1000000007", "9223372036854775808"] {
            let position = await index.index(for: invalid)
            XCTAssertNil(position, invalid)
        }
        let maximum = try CollectionTokens(data: Data(#"{"version":2,"count":2,"firstId":"9223372036854775806"}"#.utf8))
        let maximumIndex = CollectionTokenIndex(tokens: maximum.items, defaultAspectRatio: nil)
        let maximumID = await maximumIndex.index(for: String(Int64.max))
        XCTAssertEqual(maximumID, 1)
        XCTAssertEqual(maximumIndex.tokens.last?.id, String(Int64.max))
        let negativeID = await maximumIndex.index(for: "-9223372036854775808")
        XCTAssertNil(negativeID)
    }

    func testFilteredRangesPreserveSourceColumnsForEveryExclusionPattern() async throws {
        for mask in 0..<64 {
            let exclusions = (0..<6).filter { mask & (1 << $0) != 0 }
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 2, "count": 6, "firstId": "0", "excludedMediaIndices": exclusions,
                "urlTemplate": ["value": "index0", "suffix": ".webp"],
                "name": (0..<6).map { "name-\($0)" }, "aspectRatio": (1...6).map { [$0, 1] }
            ])
            let tokens = try CollectionTokens(data: data)
            let index = CollectionTokenIndex(tokens: tokens.downloadableItems, defaultAspectRatio: nil)
            let expected = (0..<6).filter { !exclusions.contains($0) }
            XCTAssertEqual(Array(index.tokens), expected.map { tokens.items[$0] })
            var profile = AspectRatioProfileBuilder()
            for source in 0..<6 {
                let position = await index.index(for: String(source))
                XCTAssertEqual(position, expected.firstIndex(of: source))
                if !exclusions.contains(source) { profile.append(AspectRatio(width: source + 1, height: 1)) }
            }
            let ratios = await index.aspectRatioProfile
            XCTAssertEqual(ratios, profile.profile)
        }
    }

    func testDerivedIndexesStayWithTheirPreparedTokens() async throws {
        let tokens = try CollectionTokens(data: tokenFixture)
        let first = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: AspectRatio(width: 1, height: 1))
        let profile = await first.aspectRatioProfile
        let initial = await first.index(for: "hash-only")
        XCTAssertEqual(initial, 4)
        weak var oldIndex: CollectionTokenIndex?
        for number in 0..<20 {
            let index = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: nil)
            if number == 0 { oldIndex = index }
            let position = await index.index(for: "legacy")
            XCTAssertEqual(position, 0)
            let missing = await index.aspectRatioProfile
            XCTAssertNil(missing)
        }
        XCTAssertNil(oldIndex)
        XCTAssertEqual(first.token(at: 4), tokens.items[4])
        let unchanged = await first.index(for: "hash-only")
        XCTAssertEqual(unchanged, 4)
        let retained = await first.aspectRatioProfile
        XCTAssertEqual(retained, profile)
    }

    func testDownloadableSelectionDoesNotResolveMediaUntilRequested() throws {
        let data = Data(#"{"version":2,"count":2,"firstId":"0","urlSuffix":["art.txt","missing"]}"#.utf8)
        let payload = try CollectionTokens(data: data)
        XCTAssertEqual(payload.downloadableItems, payload.items)
        let collection = try XCTUnwrap(DownloadableCollectionIndexItem(item: collectionFixture(
            metadata: ["urlPrefix": "https://cdn.lil.org/artwork/"]
        )))
        XCTAssertTrue(payload.downloadableItems.allSatisfy { $0.resolvedMedia(collection: collection) == nil })
    }

    func testUniformProfilesAvoidLoadingAndVariableProfilesRemainLazy() async {
        let ratio = AspectRatio(width: 3, height: 4)
        let variable = AspectRatioProfile.variable([ratio, AspectRatio(width: 1, height: 1)])
        var loadCount = 0
        let load: () -> AspectRatioProfile? = {
            loadCount += 1
            return variable
        }
        let uniform = await CollectionTokenMetadata.aspectRatioProfile(
            count: 2, isUniform: true, defaultAspectRatio: ratio, loading: load
        )
        XCTAssertEqual(uniform, .uniform(ratio))
        for marker in [false, true] {
            let empty = await CollectionTokenMetadata.aspectRatioProfile(
                count: 0, isUniform: marker, defaultAspectRatio: ratio, loading: load
            )
            XCTAssertNil(empty)
        }
        XCTAssertEqual(loadCount, 0)
        let variableCases: [(Int, Bool, AspectRatio?)] = [
            (2, false, ratio), (2, false, nil)
        ]
        for (count, marker, defaultRatio) in variableCases {
            let resolved = await CollectionTokenMetadata.aspectRatioProfile(
                count: count, isUniform: marker, defaultAspectRatio: defaultRatio, loading: load
            )
            XCTAssertEqual(resolved, variable)
        }
        XCTAssertEqual(loadCount, variableCases.count)
        let missing = await CollectionTokenMetadata.aspectRatioProfile(
            count: 2, isUniform: false, defaultAspectRatio: nil, loading: { nil }
        )
        XCTAssertNil(missing)
    }

    func testCatalogResourcesAreFlatAndTokenManifestsStayOutOfApplicationBundle() throws {
        XCTAssertNotNil(SuggestedItemsService.resourceURL("items"))
        XCTAssertNotNil(SuggestedItemsService.resourceURL("artists"))
        XCTAssertNil(Bundle.main.url(forResource: "Suggested", withExtension: "bundle"))
        XCTAssertNil(Bundle.main.url(forResource: "WidgetSuggested", withExtension: "bundle"))
        XCTAssertNil(Bundle.main.url(forResource: "CollectionManifests", withExtension: nil))
        for item in SuggestedItemsService.allItems {
            XCTAssertNil(Bundle.main.url(forResource: item.resourceName, withExtension: "json"), item.name)
            XCTAssertNil(Bundle.main.url(forResource: item.resourceName, withExtension: "json", subdirectory: "Tokens"), item.name)
        }
    }

    func testPreparedCollectionAndNativeRangeNeedNoFurtherManifestDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = PersistentCollectionTokenCache(rootURL: root) { _ in
            XCTFail("Prepared and native collections must not download manifests")
            throw URLError(.notConnectedToInternet)
        }
        for slug in ["fidenza", "terraforms", "card_nft_2"] {
            let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: slug))
            try preparePlaybackFixture(slug)
            try await CollectionCatalog.prepareCollection(collectionId: item.id, allowsDownloads: false, cache: cache)
            XCTAssertNotNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 0), slug)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testUnknownCollectionPreparationFailsWithoutNetworkAccess() async throws {
        let cache = PersistentCollectionTokenCache(rootURL: FileManager.default.temporaryDirectory) { _ in
            XCTFail("Unknown collections must not produce CDN requests")
            throw URLError(.badURL)
        }
        do {
            try await CollectionCatalog.prepareCollection(collectionId: "unknown_collection", cache: cache)
            XCTFail("Unknown collection must fail preparation")
        } catch CollectionCatalog.PreparationFailure.unknownCollection {
        }
    }

    func testCollectionTokenMetadataMatchesEveryResourceAndAcceptedDownloadableRecord() throws {
        for item in SuggestedItemsService.allItems {
            guard let url = CollectionTokenFixtures.url(collectionId: item.id) else {
                XCTAssertEqual(item.internalSlug, "card_nft_2")
                XCTAssertNil(item.manifestTokenCount)
                XCTAssertNil(item.hasUniformAspectRatio)
                continue
            }
            let data = try Data(contentsOf: url)
            let payload = try CollectionTokens(data: data)
            XCTAssertEqual(item.manifestTokenCount, payload.items.count, item.name)
            var profileBuilder = AspectRatioProfileBuilder()
            for token in payload.items {
                profileBuilder.append(token.resolvingAspectRatio(default: item.aspectRatio).aspectRatio)
            }
            let expectedUniform: Bool
            if case let .uniform(ratio)? = profileBuilder.profile {
                expectedUniform = ratio == item.aspectRatio
            } else {
                expectedUniform = false
            }
            XCTAssertEqual(item.hasUniformAspectRatio, expectedUniform, item.name)
            if let collection = DownloadableCollectionIndexItem(item: item) {
                let accepted = payload.items.filter { $0.resolvedMedia(collection: collection) != nil }
                XCTAssertEqual(Array(payload.downloadableItems), accepted, item.name)
                XCTAssertEqual(item.tokenCount, accepted.count, item.name)
            }
        }
    }

    func testGridIncludesEveryVisibleCollectionOnceIncludingGenerativeSolanaAndTezos() throws {
        let script: [String: Any] = ["kind": "js", "expectedByteCount": 4, "sha256": String(repeating: "a", count: 64)]
        let rows: [[String: Any]] = ["solana", "ethereum", "tezos"].map { chain in
            [
                "internal_slug": chain, "name": chain, "address": chain, "chain": chain,
                "chainId": chain == "ethereum" ? 1 : 0, "artists": [], "generativeOnly": true,
                "manifestTokenCount": 1, "hasUniformAspectRatio": false, "script": script
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: rows)
        let app = CatalogSnapshot(items: data, artists: Data("{}".utf8))
        let widgets = WidgetCollection.catalog(from: data)
        XCTAssertTrue(app.issues.isEmpty)
        XCTAssertTrue(widgets.issues.isEmpty)
        let visible = app.collections.filter { $0.isAvailable() }
        let grid = CollectionCatalog.itemsForGrid(visible)
        XCTAssertEqual(grid.map(\.id), ["ethereum", "solana", "tezos"])
        for entry in widgets.collections {
            XCTAssertTrue(grid.contains { $0.id == entry.id })
            XCTAssertEqual(entry.playback, .webGenerative)
            XCTAssertEqual(app.collection(id: entry.id)?.playback, entry.playback)
        }

        let bundled = CollectionCatalog.allItems.map(\.id)
        XCTAssertEqual(Set(bundled), Set(SuggestedItemsService.visibleItems.map(\.id)))
        XCTAssertEqual(bundled.count, Set(bundled).count)
    }

    func testManifestMetadataPreservesGenerativeAndNativeRouting() async throws {
        let downloadable = try XCTUnwrap(SuggestedItemsService.item(resourceName: "terraforms"))
        XCTAssertGreaterThan(try XCTUnwrap(downloadable.manifestTokenCount), 0)
        for id in [downloadable.id, "unknown_collection"] {
            XCTAssertFalse(TokenGenerator.canGenerate(id: id))
            XCTAssertEqual(TokenGenerator.tokenCount(specificCollectionId: id), 0)
            let ratioProfile = await TokenGenerator.aspectRatioProfile(specificCollectionId: id)
            XCTAssertNil(ratioProfile)
        }
        for slug in ["fidenza", "ringers", "poncho_drifella", "card_nft_2"] {
            let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == slug })
            XCTAssertNil(item.tokenCount, slug)
            XCTAssertNil(DownloadableCollectionIndexItem(item: item), slug)
            XCTAssertFalse(CollectionCatalog.isDownloadableCollection(specificCollectionId: item.id), slug)
            if slug == "card_nft_2" {
                XCTAssertEqual(TokenGenerator.tokenCount(specificCollectionId: item.id), CardNft2CardMetadata.tokenCount)
            } else {
                XCTAssertNotNil(item.manifestTokenCount, slug)
                XCTAssertEqual(TokenGenerator.tokenCount(specificCollectionId: item.id), item.manifestTokenCount)
            }
        }
    }

    func testMixedProfilesAndResolvedTokensPreserveCollectionDefaultsAndOverrides() async throws {
        for slug in ["focus", "degenerative"] {
            let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == slug })
            let raw = try prepareCollectionFixture(item.id).tokens.items
            let resolved = raw.resolvingAspectRatios(default: item.aspectRatio)
            XCTAssertEqual(item.hasUniformAspectRatio, false, slug)
            let ratioProfile = await TokenGenerator.aspectRatioProfile(specificCollectionId: item.id)
            XCTAssertEqual(ratioProfile, .variable(resolved.compactMap(\.aspectRatio)))
            let inheritedIndex = try XCTUnwrap(raw.firstIndex { $0.aspectRatio == nil })
            let overrideIndex = try XCTUnwrap(raw.firstIndex { $0.aspectRatio != nil })
            for index in [inheritedIndex, overrideIndex] {
                XCTAssertEqual(TokenGenerator.webGenerativeToken(specificCollectionId: item.id, tokenIndex: index)?.aspectRatio, resolved[index].aspectRatio)
            }
            XCTAssertNil(raw[inheritedIndex].aspectRatio)
        }
    }

    func testResourceAndCoverNamesUseSlugsWithoutChangingCollectionIdentity() throws {
        var sourceIDs = Set<String>()
        for item in SuggestedItemsService.allItems {
            let slug = item.internalSlug
            XCTAssertEqual(item.resourceName, slug)
            XCTAssertEqual(SuggestedItemsService.item(resourceName: slug), item)
            XCTAssertEqual(SuggestedItemsService.item(id: item.id), item)
            XCTAssertEqual(CollectionCatalogItem(item: item).id, item.id)
            XCTAssertEqual(CollectionCatalogItem(item: item).coverAssetName, slug)
            XCTAssertFalse(slug.isEmpty, item.name)
            XCTAssertFalse(slug.contains("/"), item.name)

            if item.internalSlug == "card_nft_2" {
                XCTAssertNil(CollectionTokenFixtures.url(collectionId: item.id))
            } else {
                let url = try XCTUnwrap(CollectionTokenFixtures.url(collectionId: item.id), item.name)
                XCTAssertEqual(url.lastPathComponent, slug + ".json")
                try CollectionCatalog.installPreparedTokens(Data(contentsOf: url), collectionId: item.id)
#if DEBUG
                defer { CollectionCatalog.resetPreparedCollectionForTesting(collectionId: item.id) }
#endif
                XCTAssertNotNil(SuggestedItemsService.cachedTokens(collectionId: item.id), item.name)
            }

            if let metadata = item.script {
                let script = try XCTUnwrap(Script(item: item, value: ""), item.name)
                XCTAssertEqual(script.id, item.id, item.name)
                XCTAssertEqual(script.address, item.address, item.name)
                XCTAssertEqual(script.name, item.name, item.name)
                XCTAssertEqual(script.chain, item.chain, item.name)
                XCTAssertEqual(script.chainId, item.chainId, item.name)
                XCTAssertEqual(script.metadata, metadata, item.name)
                XCTAssertTrue(TokenGenerator.canGenerate(id: item.id), item.name)
                if metadata.kind.isNativeRenderer {
                    XCTAssertNil(item.scriptDependency, item.name)
                    XCTAssertTrue(script.value.isEmpty, item.name)
                } else {
                    let dependency = try XCTUnwrap(item.scriptDependency, item.name)
                    let fileExtension = try XCTUnwrap(metadata.kind.sourceFileExtension)
                    XCTAssertEqual(dependency.id, "script:" + slug)
                    if metadata.sourceURL == nil {
                        XCTAssertEqual(dependency.remoteURL.pathExtension, fileExtension)
                    }
                    XCTAssertGreaterThan(dependency.expectedByteCount, 0)
                    XCTAssertNotNil(dependency.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression))
                    sourceIDs.insert(dependency.id)
                }
            } else {
                XCTAssertNil(Script(item: item, value: ""), item.name)
                XCTAssertNil(item.scriptDependency, item.name)
                XCTAssertFalse(TokenGenerator.canGenerate(id: item.id), item.name)
            }
        }
        XCTAssertEqual(sourceIDs.count, SuggestedItemsService.allItems.filter {
            $0.script?.kind.isNativeRenderer == false
        }.count)
        let directory = SuggestedItemsService.bundle.bundleURL.appendingPathComponent("Scripts")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertNil(Bundle.main.url(forResource: "ArtworkScripts", withExtension: nil))
        XCTAssertNil(CollectionTokenFixtures.url(collectionId: "unknown_collection"))
        XCTAssertNil(SuggestedItemsService.scriptItem(collectionId: "unknown_collection"))
    }

    func testResourceLookupPreservesLowercaseIdentifierFallback() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "archetype"))
        XCTAssertEqual(item.id, item.id.lowercased())
        let uppercaseId = item.id.uppercased()
        XCTAssertNotEqual(uppercaseId, item.id)
        XCTAssertNil(SuggestedItemsService.item(id: uppercaseId))

        let tokensURL = try XCTUnwrap(CollectionTokenFixtures.url(collectionId: item.id))
        XCTAssertEqual(CollectionTokenFixtures.url(collectionId: uppercaseId), tokensURL)
        for identifier in [item.id, uppercaseId, item.resourceName, item.resourceName.uppercased()] {
            let resolvedItem = try XCTUnwrap(SuggestedItemsService.scriptItem(collectionId: identifier))
            XCTAssertEqual(resolvedItem, item)
            XCTAssertEqual(resolvedItem.scriptDependency, item.scriptDependency)
        }

        try prepareCollectionFixture(item.id)
        let tokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: item.id))
        let uppercaseTokens = try XCTUnwrap(SuggestedItemsService.cachedTokens(collectionId: uppercaseId))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(uppercaseTokens), try encoder.encode(tokens))

        let solana = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.chain == .solana })
        let lowercasedSolanaId = solana.id.lowercased()
        XCTAssertNotEqual(lowercasedSolanaId, solana.id)
        XCTAssertNotNil(CollectionTokenFixtures.url(collectionId: solana.id))
        XCTAssertNil(SuggestedItemsService.item(id: lowercasedSolanaId))
        XCTAssertNil(CollectionTokenFixtures.url(collectionId: lowercasedSolanaId))
    }

    func testNativeGenerationUsesCatalogMetadataWithoutSourceFiles() throws {
        for slug in ["card_nft_2", "poncho_drifella"] {
            let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: slug))
            try preparePlaybackFixture(item.id)
            let script = try XCTUnwrap(Script(item: item, value: ""))
            XCTAssertNil(item.scriptDependency)
            XCTAssertTrue(script.kind.isNativeRenderer)
            XCTAssertTrue(script.value.isEmpty)
            XCTAssertTrue(TokenGenerator.canGenerate(id: item.id))
            let token = try XCTUnwrap(TokenGenerator.generateToken(specificCollectionId: item.id, tokenIndex: 0))
            XCTAssertEqual(token.fullCollectionId, item.id)
            XCTAssertEqual(token.nativeMetalCardRenderKind, script.kind.nativeMetalCardRenderKind)
        }
    }

    func testSourceFormatsAndRendererMetadataRoundTripThroughTheCatalog() throws {
        for (slug, kind, fileExtension) in [
            ("hypertype", Script.Kind.svg, "js"),
            ("genesis", .processingjs146, "pde"),
            ("construction_token", .processingjs146, "pde"),
            ("spiroflakes", .html, "html")
        ] {
            let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: slug))
            let script = try JavaScriptLibraryFixtures.script(collectionId: item.id)
            XCTAssertEqual(script.kind, kind)
            XCTAssertEqual(script.kind.sourceFileExtension, fileExtension)
            XCTAssertFalse(script.value.isEmpty)
        }
        for item in SuggestedItemsService.allItems where item.script != nil {
            let restored = try JSONDecoder().decode(SuggestedItem.self, from: JSONEncoder().encode(item))
            XCTAssertEqual(restored.script, item.script, item.name)
        }
    }

    func testArtworkSourceDescriptorsRequirePinsAndValidateExplicitURLs() throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "archetype"))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        let metadata = try XCTUnwrap(encoded["script"] as? [String: Any])
        for (key, value) in [
            ("expectedByteCount", NSNull()), ("expectedByteCount", 0),
            ("sha256", NSNull()), ("sha256", "invalid"),
            ("sourceURL", "http://cdn.lil.org/source.js"),
            ("sourceURL", "https://user@cdn.lil.org/source.js"),
            ("sourceURL", "https://cdn.lil.org/source.js#fragment"),
            ("sourceURL", "https://example.test/source.js")
        ] as [(String, Any)] {
            var changed = metadata
            changed[key] = value
            var fields = encoded
            fields["script"] = changed
            let decoded = try JSONDecoder().decode(SuggestedItem.self, from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertNil(decoded.scriptDependency, "\(key): \(value)")
        }
        var changed = metadata
        changed["sourceURL"] = "https://cdn.lil.org/player/scripts/pinned-source.js"
        var fields = encoded
        fields["script"] = changed
        let decoded = try JSONDecoder().decode(SuggestedItem.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertEqual(decoded.scriptDependency?.remoteURL.absoluteString, "https://cdn.lil.org/player/scripts/pinned-source.js")
        XCTAssertEqual(decoded.scriptDependency?.id, item.scriptDependency?.id)
        XCTAssertEqual(decoded.scriptDependency?.sha256, item.scriptDependency?.sha256)
    }

    func testResourceSlugIsRequiredWithoutChangingIdentityOrCoverMetadata() throws {
        let item = try collectionFixture(metadata: ["hasCover": false, "abId": "42"])
        XCTAssertEqual(item.id, "0xfixture42")
        XCTAssertEqual(item.resourceName, "fixture")
        XCTAssertEqual(CollectionCatalogItem(item: item).coverAssetName, "fixture")
        XCTAssertFalse(CollectionCatalogItem(item: item).hasCover)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        for slug: Any? in [nil, NSNull(), "", " \n "] {
            var fields = encoded
            fields["internal_slug"] = slug
            XCTAssertThrowsError(try JSONDecoder().decode(
                SuggestedItem.self, from: JSONSerialization.data(withJSONObject: fields)
            ))
        }
    }

    private var artBlocksCollections: [SuggestedItem] {
        SuggestedItemsService.allItems.filter { $0.script?.renderingProfile == .artBlocks }
    }

    func testArtBlocksCollectionsHaveCoversAndBrowsersWithGenerativeOnlyPlayback() throws {
        XCTAssertFalse(artBlocksCollections.isEmpty)
        for item in artBlocksCollections {
            XCTAssertEqual(item.id, item.address + (item.abId ?? ""), item.name)
            XCTAssertEqual(item.iosOnly, true)
            XCTAssertEqual(item.hasCover, true)
            XCTAssertEqual(item.hasThumbnails, true)
            XCTAssertEqual(item.standardThumbsPathsAvailable, true)
            XCTAssertFalse(item.isDownloadableCollection)
            XCTAssertNil(item.tokenCount)
            XCTAssertEqual(SuggestedItemsService.artists(forCollectionId: item.id).count, item.artists.count, item.name)
            XCTAssertTrue(SuggestedItemsService.visibleItems.contains { $0.id == item.id })
            XCTAssertTrue(CollectionCatalog.allItems.contains { $0.id == item.id && $0.hasCover })
            let slug = item.internalSlug
            XCTAssertEqual(CollectionCatalogItem(item: item).coverAssetName, slug, item.name)
            XCTAssertTrue(TokenGenerator.usesArtBlocksRenderer(collectionId: item.id))
            XCTAssertTrue(CollectionCatalog.canOpenCollection(specificCollectionId: item.id))
            XCTAssertFalse(CollectionCatalog.isDownloadableCollection(specificCollectionId: item.id))
            XCTAssertTrue(PlayerCollectionBrowserSupport.isAvailable(forCollectionId: item.id))
            XCTAssertTrue(CollectionCatalog.collectionBrowseMidImagesAvailable(specificCollectionId: item.id))
            let prepared = PreparedCollection(item: item, tokens: try CollectionTokenFixtures.tokens(collectionId: item.id))
            let descriptor = try XCTUnwrap(CollectionCatalog.collectionBrowseThumbnailDescriptor(
                specificCollectionId: item.id, tokenIndex: 0, preparedCollection: prepared
            ))
            XCTAssertTrue(PlayerCollectionBrowserSupport.isAvailable(for: descriptor))
            XCTAssertTrue(descriptor.isStaticImage)
            XCTAssertTrue(descriptor.isCollectionBrowserThumbnail)
            let token = try XCTUnwrap(CollectionCatalog.generateToken(
                specificCollectionId: item.id, tokenIndex: 0, preparedCollection: prepared
            ))
            XCTAssertNil(token.media)
            XCTAssertTrue(token.isWebGenerative)
        }
        XCTAssertEqual(PlayerDisplayMode.initialMode(hasWidgetTokenInsertion: false, collectionBrowserAvailable: true), .collectionBrowser)
        XCTAssertEqual(PlayerDisplayMode.initialMode(hasWidgetTokenInsertion: true, collectionBrowserAvailable: true), .onePerPage)
    }

    func testAllMintedRecordsDecodeWithHashesAndStableNavigationIdentity() async throws {
        for item in artBlocksCollections {
            let tokens = try CollectionTokenFixtures.tokens(collectionId: item.id)
            let prepared = PreparedCollection(item: item, tokens: tokens)
            let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
            XCTAssertFalse(tokens.items.isEmpty, item.name)
            XCTAssertEqual(Set(tokens.items.map(\.id)).count, tokens.items.count, item.name)
            XCTAssertEqual(source.tokenCount, tokens.items.count)
            let projectID = try XCTUnwrap(item.abId.flatMap(Int.init))
            let slug = item.internalSlug
            for (index, token) in tokens.items.resolvingAspectRatios(default: item.aspectRatio).enumerated() {
                XCTAssertEqual(token.id, String(projectID * 1_000_000 + index), item.name)
                XCTAssertNotNil(token.hash?.range(of: "^0x[0-9a-fA-F]{64}$", options: .regularExpression), item.name + " " + token.id)
                XCTAssertNotNil(token.aspectRatio, item.name + " " + token.id)
                let resolvedIndex = await source.tokenIndex(for: token.id)
                XCTAssertEqual(resolvedIndex, index)
            }
            for index in Set([0, tokens.items.count / 2, tokens.items.count - 1]) {
                let token = tokens.items[index].resolvingAspectRatio(default: item.aspectRatio)
                let resolvedIndex = await TokenGenerator.tokenIndex(
                    specificCollectionId: item.id, tokenId: token.id, preparedCollection: prepared
                )
                XCTAssertEqual(resolvedIndex, index)
                let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(
                    specificCollectionId: item.id, tokenIndex: index, preparedCollection: prepared
                ))
                let base = "https://cdn.lil.org/player/\(slug)"
                XCTAssertEqual(sources.thumbnailDescriptor.url.absoluteString, "\(base)/thumbs/\(index).webp")
                XCTAssertEqual(sources.smallThumbnailDescriptor.url.absoluteString, "\(base)/thumbs/260/\(index).webp")
                XCTAssertEqual(sources.smallestThumbnailDescriptor?.url.absoluteString, "\(base)/thumbs/140/\(index).webp")
                XCTAssertEqual(sources.largeDescriptor.url.absoluteString, "\(base)/mid/\(index).webp")
                for descriptor in [sources.thumbnailDescriptor, sources.smallThumbnailDescriptor, sources.largeDescriptor] {
                    XCTAssertEqual(descriptor.collectionId, item.id)
                    XCTAssertEqual(descriptor.tokenId, token.id)
                    XCTAssertEqual(descriptor.tokenIndex, index)
                    XCTAssertEqual(descriptor.aspectRatio, token.aspectRatio)
                }
                XCTAssertEqual(sources.smallestThumbnailDescriptor?.tokenId, token.id)
                XCTAssertEqual(sources.smallestThumbnailDescriptor?.aspectRatio, token.aspectRatio)
            }
            for index in [-1, tokens.items.count] {
                XCTAssertNil(CollectionCatalog.collectionBrowseThumbnailDescriptor(
                    specificCollectionId: item.id, tokenIndex: index, preparedCollection: prepared
                ))
            }
        }
    }

    func testNeighborhoodUsesPerTokenAspectRatiosForBrowsingAndPlayback() async throws {
        let item = try XCTUnwrap(artBlocksCollections.first { $0.internalSlug == "neighborhood" })
        let tokens = try prepareCollectionFixture(item.id).tokens.items
            .resolvingAspectRatios(default: item.aspectRatio)
        for (index, width, height) in [(0, 16, 9), (3, 1, 1), (7, 9, 16)] {
            let ratio = AspectRatio(width: width, height: height)
            XCTAssertEqual(tokens[index].id, String(146_000_000 + index))
            XCTAssertEqual(tokens[index].aspectRatio, ratio)
            let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(specificCollectionId: item.id, tokenIndex: index))
            XCTAssertEqual(sources.thumbnailDescriptor.aspectRatio, ratio)
            XCTAssertEqual(sources.smallThumbnailDescriptor.aspectRatio, ratio)
            XCTAssertEqual(sources.smallestThumbnailDescriptor?.aspectRatio, ratio)
            XCTAssertEqual(sources.largeDescriptor.aspectRatio, ratio)
            let generated = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: index))
            XCTAssertEqual(generated.id, tokens[index].id)
            XCTAssertNil(generated.media)
            XCTAssertTrue(generated.isWebGenerative)
        }
        let ratioProfile = await TokenGenerator.aspectRatioProfile(specificCollectionId: item.id)
        XCTAssertEqual(ratioProfile, .variable(tokens.compactMap(\.aspectRatio)))
    }

    func testDegenerativeAndAssemblyUseImageRatiosForPlayback() async throws {
        for (slug, expected) in [
            ("degenerative", [AspectRatio(width: 400, height: 289), AspectRatio(width: 600, height: 437)]),
            ("assembly", [AspectRatio(width: 5, height: 6)])
        ] {
            let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == slug })
            let tokens = try prepareCollectionFixture(item.id).tokens.items
                .resolvingAspectRatios(default: item.aspectRatio)
            for ratio in expected {
                let index = try XCTUnwrap(tokens.firstIndex { $0.aspectRatio == ratio })
                XCTAssertEqual(TokenGenerator.webGenerativeToken(specificCollectionId: item.id, tokenIndex: index)?.aspectRatio, ratio)
                let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(specificCollectionId: item.id, tokenIndex: index))
                XCTAssertEqual(sources.thumbnailDescriptor.aspectRatio, ratio)
                XCTAssertEqual(sources.largeDescriptor.aspectRatio, ratio)
            }
            if slug == "degenerative" {
                XCTAssertEqual(Set(tokens.compactMap(\.aspectRatio)).count, 32)
                let ratioProfile = await TokenGenerator.aspectRatioProfile(specificCollectionId: item.id)
                XCTAssertEqual(ratioProfile, .variable(tokens.compactMap(\.aspectRatio)))
            } else {
                let ratioProfile = await TokenGenerator.aspectRatioProfile(specificCollectionId: item.id)
                XCTAssertEqual(ratioProfile, .uniform(expected[0]))
            }
        }
    }

    func testLargeCollectionsGenerateOnlyRequestedTokensWithoutImages() async throws {
        for name in ["Friendship Bracelets", "Trademark", "Flowers"] {
            let item = try XCTUnwrap(artBlocksCollections.first { $0.name == name })
            try prepareCollectionFixture(item.id)
            let count = CollectionCatalog.tokenCount(specificCollectionId: item.id)
            XCTAssertGreaterThan(count, 1_000)
            for index in [0, count / 2, count - 1] {
                let token = try XCTUnwrap(TokenGenerator.generateToken(specificCollectionId: item.id, tokenIndex: index))
                XCTAssertEqual(token.fullCollectionId, item.id)
                XCTAssertNil(token.media)
                XCTAssertTrue(token.isWebGenerative)
                let resolvedIndex = await TokenGenerator.tokenIndex(specificCollectionId: item.id, tokenId: token.id)
                XCTAssertEqual(resolvedIndex, index)
            }
            XCTAssertNil(TokenGenerator.generateToken(specificCollectionId: item.id, tokenIndex: count))
            XCTAssertNil(TokenGenerator.generateToken(specificCollectionId: item.id, tokenIndex: -1))
        }
    }

    func testCatalogMetadataRoundTripsAndOptionalCapabilitiesKeepTheirDefaults() throws {
        let item = try collectionFixture(metadata: ["aspectRatio": [3, 4]])
        let encoder = JSONEncoder()
        let decoded = try JSONDecoder().decode(SuggestedItem.self, from: encoder.encode(item))
        XCTAssertEqual(decoded, item)
        XCTAssertNil(decoded.generativeOnly)
        XCTAssertNil(decoded.iosOnly)
        XCTAssertTrue(CollectionCatalogItem(item: decoded).hasCover)
        XCTAssertEqual(decoded.manifestTokenCount, 5)
        XCTAssertEqual(decoded.hasUniformAspectRatio, false)
    }

    func testManifestMetadataIsRequiredAndRejectsInvalidCounts() throws {
        let item = try collectionFixture()
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        for field in ["manifestTokenCount", "hasUniformAspectRatio"] {
            for value: Any? in [nil, NSNull(), "invalid"] {
                var fields = encoded
                fields[field] = value
                XCTAssertThrowsError(try JSONDecoder().decode(
                    SuggestedItem.self, from: JSONSerialization.data(withJSONObject: fields)
                ), field)
            }
        }
        XCTAssertThrowsError(try collectionFixture(metadata: ["manifestTokenCount": -1]))
        let empty = try collectionFixture(metadata: ["manifestTokenCount": 0])
        XCTAssertEqual(empty.manifestTokenCount, 0)
        XCTAssertEqual(empty.hasUniformAspectRatio, false)
    }

    func testOnlyTheRangedNativeCardCollectionCanOmitManifestMetadata() throws {
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(collectionFixture())
        ) as? [String: Any])
        for (slug, kind, isRangedNative) in [
            ("card_nft_2", "native.card-nft-2", true),
            ("different_slug", "native.card-nft-2", false),
            ("card_nft_2", "native.poncho-drifella", false),
            ("poncho_drifella", "native.poncho-drifella", false),
            ("card_nft_2", "js", false)
        ] {
            var fields = encoded
            fields["internal_slug"] = slug
            fields["script"] = ["kind": kind]
            fields.removeValue(forKey: "manifestTokenCount")
            fields.removeValue(forKey: "hasUniformAspectRatio")
            let data = try JSONSerialization.data(withJSONObject: fields)
            if isRangedNative {
                let item = try JSONDecoder().decode(SuggestedItem.self, from: data)
                XCTAssertNil(item.manifestTokenCount)
                XCTAssertNil(item.hasUniformAspectRatio)
            } else {
                XCTAssertThrowsError(try JSONDecoder().decode(SuggestedItem.self, from: data), slug)
            }
        }
    }

    func testMiNoteCollectionsOpenWithCoversNamesAndIndividualArtworkLinks() async throws {
        for (slug, count) in [("mi_note", 166), ("mi_note_3", 105)] {
            let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == slug })
            XCTAssertTrue(SuggestedItemsService.visibleItems.contains(item))
            XCTAssertTrue(CollectionCatalog.allItems.contains { $0.id == item.id && $0.hasCover })
            XCTAssertTrue(CollectionCatalog.canOpenCollection(specificCollectionId: item.id))
            XCTAssertTrue(PlayerCollectionBrowserSupport.isAvailable(forCollectionId: item.id))
            XCTAssertEqual(CollectionCatalog.tokenCount(specificCollectionId: item.id), count)
            XCTAssertEqual(SuggestedItemsService.artists(forCollectionId: item.id).map(\.id), ["yomme"])
            XCTAssertEqual(CollectionCatalog.collectionWebURL(specificCollectionId: item.id)?.absoluteString, item.collectionWebURL)
            XCTAssertEqual(CollectionCatalogItem(item: item).coverAssetName, slug)

            let tokens = try prepareCollectionFixture(item.id).tokens.items
                .resolvingAspectRatios(default: item.aspectRatio)
            XCTAssertEqual(tokens.count, count)
            for (index, expected) in tokens.enumerated() {
                XCTAssertFalse(try XCTUnwrap(expected.name).isEmpty)
                let expectedURL = (item.urlPrefix ?? "") + (try XCTUnwrap(expected.urlSuffix))
                let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: index))
                XCTAssertEqual(token.id, expected.id)
                XCTAssertEqual(token.fullCollectionId, item.id)
                XCTAssertEqual(token.address, item.address)
                XCTAssertEqual(token.displayName, expected.name)
                XCTAssertEqual(token.media?.url.absoluteString, expectedURL)
                let resolvedIndex = await CollectionCatalog.tokenIndex(specificCollectionId: item.id, tokenId: token.id)
                XCTAssertEqual(resolvedIndex, index)
                XCTAssertEqual(token.url?.absoluteString, "https://eth.blockscout.com/token/\(item.address)/instance/\(expected.id)?tab=metadata")

                let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(specificCollectionId: item.id, tokenIndex: index))
                let originalURL = try XCTUnwrap(URL(string: expectedURL))
                let stem = originalURL.deletingPathExtension().lastPathComponent
                let base = "https://cdn.lil.org/player/\(slug)"
                XCTAssertEqual(sources.thumbnailDescriptor.url.absoluteString, "\(base)/thumbs/\(stem).webp")
                XCTAssertEqual(sources.smallThumbnailDescriptor.url.absoluteString, "\(base)/thumbs/260/\(index).webp")
                XCTAssertEqual(sources.smallestThumbnailDescriptor?.url.absoluteString, "\(base)/thumbs/140/\(index).webp")
                XCTAssertEqual(sources.largeDescriptor.url.absoluteString, "\(base)/mid/\(stem).webp")
                XCTAssertEqual(sources.thumbnailDescriptor.aspectRatio, expected.aspectRatio)
                XCTAssertNotNil(expected.aspectRatio)
            }
            XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: -1))
            XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: count))
        }
    }

    func testPreparedStaticCollectionsOpenWithCoversAndPreservedCDNMediaIdentity() async throws {
        let collections = [
            ("bokeh", 300, ["mpkoz"]),
            ("glass", 300, ["eric_de_giuli"]),
            ("memory_loss", 256, []),
            ("primavera", 70, ["baret_lavida"]),
            ("subtraction_reconfiguration", 100, ["juan_pedro_vallejo"]),
            ("talim", 99, []),
            ("the_colors_that_heal", 142, ["ryan_green"]),
            ("twos", 64, ["emily_edelman"]),
            ("whispering_sands", 100, ["hugo_caselles_dupre"]),
            ("windwoven", 110, ["radix"])
        ]
        for (slug, count, artists) in collections {
            let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == slug })
            XCTAssertEqual(item.chain, .ethereum)
            XCTAssertEqual(item.chainId, slug == "talim" ? 42161 : 1)
            XCTAssertEqual(item.hasCover, true)
            XCTAssertNil(item.generativeOnly)
            XCTAssertTrue(item.isDownloadableCollection)
            XCTAssertEqual(item.tokenCount, count)
            XCTAssertEqual(item.standardThumbsPathsAvailable, true)
            XCTAssertNil(item.sizedThumbsIndexOffset)
            XCTAssertEqual(SuggestedItemsService.artists(forCollectionId: item.id).map(\.id), artists)
            XCTAssertTrue(SuggestedItemsService.visibleItems.contains(item))
            XCTAssertTrue(CollectionCatalog.allItems.contains { $0.id == item.id && $0.hasCover })
            XCTAssertTrue(CollectionCatalog.canOpenCollection(specificCollectionId: item.id))
            XCTAssertTrue(CollectionCatalog.isDownloadableCollection(specificCollectionId: item.id))
            XCTAssertTrue(PlayerCollectionBrowserSupport.isAvailable(forCollectionId: item.id))
            XCTAssertFalse(TokenGenerator.usesArtBlocksRenderer(collectionId: item.id))
            XCTAssertTrue(CollectionCatalog.collectionBrowseMidImagesAvailable(specificCollectionId: item.id))
            XCTAssertEqual(CollectionCatalog.tokenCount(specificCollectionId: item.id), count)
            XCTAssertEqual(CollectionCatalogItem(item: item).coverAssetName, slug)

            let projectID = try XCTUnwrap(item.abId.flatMap(Int.init))
            let tokens = try prepareCollectionFixture(item.id).tokens
            XCTAssertEqual(tokens.items.count, count)
            XCTAssertEqual(Set(tokens.items.map(\.id)).count, count)
            let base = "https://cdn.lil.org/player/\(slug)"
            for (index, expected) in tokens.items.resolvingAspectRatios(default: item.aspectRatio).enumerated() {
                XCTAssertEqual(expected.id, String(projectID * 1_000_000 + index))
                XCTAssertEqual((item.urlPrefix ?? "") + (try XCTUnwrap(expected.urlSuffix)), "\(base)/\(index).png")
                XCTAssertNotNil(expected.aspectRatio)
                let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: index))
                XCTAssertEqual(token.id, expected.id)
                XCTAssertEqual(token.fullCollectionId, item.id)
                let resolvedIndex = await CollectionCatalog.tokenIndex(specificCollectionId: item.id, tokenId: token.id)
                XCTAssertEqual(resolvedIndex, index)
                let media = try XCTUnwrap(token.media)
                guard case let .staticImage(url, fileExtension) = media else {
                    XCTFail("Expected PNG artwork for \(slug)/\(index)")
                    continue
                }
                XCTAssertEqual(url.absoluteString, "\(base)/\(index).png")
                XCTAssertEqual(fileExtension, "png")
                let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(specificCollectionId: item.id, tokenIndex: index))
                XCTAssertEqual(sources.thumbnailDescriptor.url.absoluteString, "\(base)/thumbs/\(index).webp")
                XCTAssertEqual(sources.smallThumbnailDescriptor.url.absoluteString, "\(base)/thumbs/260/\(index).webp")
                XCTAssertEqual(sources.smallestThumbnailDescriptor?.url.absoluteString, "\(base)/thumbs/140/\(index).webp")
                XCTAssertEqual(sources.largeDescriptor.url.absoluteString, "\(base)/mid/\(index).webp")
                XCTAssertEqual(sources.thumbnailDescriptor.aspectRatio, expected.aspectRatio)
                XCTAssertEqual(sources.largeDescriptor.aspectRatio, expected.aspectRatio)
            }
            XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: -1))
            XCTAssertNil(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: count))
        }
    }

    func testPrimaveraPreservesMixedArtworkAspectRatios() throws {
        let item = try XCTUnwrap(SuggestedItemsService.allItems.first { $0.internalSlug == "primavera" })
        let tokens = try prepareCollectionFixture(item.id).tokens.items
            .resolvingAspectRatios(default: item.aspectRatio)
        let expectations = [(0, 6, 5), (1, 9, 16), (2, 16, 9), (4, 5, 6), (15, 1, 1)]
        for (index, width, height) in expectations {
            let expected = AspectRatio(width: width, height: height)
            XCTAssertEqual(tokens[index].aspectRatio, expected)
            let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(specificCollectionId: item.id, tokenIndex: index))
            XCTAssertEqual(sources.thumbnailDescriptor.aspectRatio, expected)
            XCTAssertEqual(sources.smallThumbnailDescriptor.aspectRatio, expected)
            XCTAssertEqual(sources.smallestThumbnailDescriptor?.aspectRatio, expected)
            XCTAssertEqual(sources.largeDescriptor.aspectRatio, expected)
        }
        XCTAssertEqual(Set(tokens.compactMap(\.aspectRatio)).count, 5)
    }
}
