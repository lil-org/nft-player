import Foundation
import PlayerCatalog
import XCTest
@testable import PlayerCatalogTool

final class TokenManifestTests: XCTestCase {
    private func assertCanonical(
        _ source: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let input = try TokenManifest(data: Data(source.utf8), allowLegacy: true)
        let data = try input.canonicalData()
        XCTAssertEqual(data, Data((expected + "\n").utf8), String(decoding: data, as: UTF8.self), file: file, line: line)
        let decoded = try TokenManifest(data: data)
        XCTAssertEqual(decoded.tokens.items, input.tokens.items, file: file, line: line)
        XCTAssertEqual(decoded.tokens.excludedMediaIndices, input.tokens.excludedMediaIndices, file: file, line: line)
        XCTAssertEqual(try decoded.canonicalData(), data, file: file, line: line)
    }

    func testRangesPreserveCanonicalDecimalIDsThroughInt64Max() throws {
        for (first, last) in [("0", "1"), ("8", "9"), ("9223372036854775806", "9223372036854775807")] {
            try assertCanonical(
                #"{"items":[{"id":"\#(first)"},{"id":"\#(last)"}]}"#,
                #"{"version":2,"count":2,"firstId":"\#(first)"}"#
            )
        }
    }

    func testExplicitIDsPreserveOrderAndSpelling() throws {
        for ids in [
            [], ["0", "2"], ["1", "1"], ["mint"], ["01", "02"], ["-1", "0"],
            ["9223372036854775807", "9223372036854775808"], ["18446744073709551615"]
        ] {
            let rows = ids.map { #"{"id":"\#($0)"}"# }.joined(separator: ",")
            let values = ids.map { #""\#($0)""# }.joined(separator: ",")
            try assertCanonical(
                #"{"items":[\#(rows)]}"#,
                #"{"version":2,"count":\#(ids.count),"ids":[\#(values)]}"#
            )
        }
    }

    func testColumnsPreserveEmptyValuesPlaceholdersAndOriginalRatios() throws {
        try assertCanonical(
            """
            {"items":[
              {"id":"10","name":"","hash":"0x123","aspectRatio":[8,6],"contractParameters":{"z":"two","a":"one"}},
              {"id":"11","urlSuffix":""}
            ]}
            """,
            #"{"version":2,"count":2,"firstId":"10","name":["",null],"hash":["0x123",null],"urlSuffix":[null,""],"aspectRatio":[[8,6],null],"contractParameters":[{"a":"one","z":"two"},null]}"#
        )
        try assertCanonical(
            #"{"version":2,"ids":["1"],"count":1,"aspectRatio":[null],"name":[null],"hash":[null],"contractParameters":[null]}"#,
            #"{"version":2,"count":1,"firstId":"1"}"#
        )
    }

    func testContractParameterOrderAndEscapingMatchCanonicalJSON() throws {
        try assertCanonical(
            #"{"items":[{"id":"a","name":"A / \"B\"\n","contractParameters":{"10":"ten","2":"two","01":"one","z":"z","😀":"face","\uE000":"private","a":"/"}}]}"#,
            #"{"version":2,"count":1,"ids":["a"],"name":["A / \"B\"\n"],"contractParameters":[{"2":"two","10":"ten","01":"one","a":"/","z":"z","😀":"face","\#u{E000}":"private"}]}"#
        )
    }

    func testTemplatesPreferIDsThenZeroBasedThenOneBasedSourceIndices() throws {
        for (ids, suffixes, expectedIDs, value, suffix) in [
            (#"["0","1"]"#, #"["0.png","1.png"]"#, #""firstId":"0""#, "id", ".png"),
            (#"["mint","other"]"#, #"["0?ext=svg","1?ext=svg"]"#, #""ids":["mint","other"]"#, "index0", "?ext=svg"),
            (#"["mint","other"]"#, #"["1.gif","2.gif"]"#, #""ids":["mint","other"]"#, "index1", ".gif"),
            (#"["abc","def"]"#, #"["abc","def"]"#, #""ids":["abc","def"]"#, "id", "")
        ] {
            try assertCanonical(
                #"{"version":2,"count":2,"ids":\#(ids),"urlSuffix":\#(suffixes),"excludedMediaIndices":[0]}"#,
                #"{"version":2,"count":2,\#(expectedIDs),"urlTemplate":{"value":"\#(value)","suffix":"\#(suffix)"},"excludedMediaIndices":[0]}"#
            )
        }
        for suffixes in [#"["1.png",null]"#, #"["01.png","02.png"]"#] {
            let data = #"{"version":2,"count":2,"firstId":"1","urlSuffix":\#(suffixes)}"#
            try assertCanonical(data, data)
        }
    }

    func testExclusionsCanBePreservedReplacedOrRemoved() throws {
        let source = #"{"version":2,"count":3,"firstId":"1","excludedMediaIndices":[0,2]}"#
        try assertCanonical(source, source)
        let input = try TokenManifest(data: Data(source.utf8))
        XCTAssertEqual(try input.canonicalData(exclusions: []), Data((#"{"version":2,"count":3,"firstId":"1"}"# + "\n").utf8))
        XCTAssertEqual(
            try input.canonicalData(exclusions: [1]),
            Data((#"{"version":2,"count":3,"firstId":"1","excludedMediaIndices":[1]}"# + "\n").utf8)
        )
        for exclusions in [[-1], [3], [0, 0], [2, 1]] {
            XCTAssertThrowsError(try input.canonicalData(exclusions: exclusions))
        }
        for invalid in ["[-1]", "[3]", "[0,0]", "[2,1]", "[0.5]", "null"] {
            let malformed = source.replacingOccurrences(of: "[0,2]", with: invalid)
            XCTAssertThrowsError(try TokenManifest(data: Data(malformed.utf8)), malformed)
        }
    }

    func testRejectsRangesBeforeExpansion() throws {
        let limit = TokenManifest.supportedCounts.upperBound
        let boundary = #"{"version":2,"count":\#(limit),"firstId":"0"}"#
        XCTAssertEqual(try TokenManifest(data: Data(boundary.utf8)).tokens.items.count, limit)
        for count in [limit + 1, 4_294_967_296, 9_007_199_254_740_991] {
            let source = #"{"version":2,"count":\#(count),"firstId":"0"}"#
            XCTAssertThrowsError(try TokenManifest(data: Data(source.utf8))) { error in
                XCTAssertTrue(String(describing: error).contains("up to \(limit)"))
            }
        }
    }

    func testAmbiguousKeysFailBeforeDecoding() {
        for parameters in [
            #"{"é":"one","e\u0301":"two"}"#,
            #"{"a":"one","\u0061":"two"}"#,
            #"{"\uD83D\uDE00":"one","😀":"two"}"#
        ] {
            let compact = #"{"version":2,"count":1,"firstId":"0","contractParameters":[\#(parameters)]}"#
            let legacy = #"{"items":[{"id":"0","contractParameters":\#(parameters)}]}"#
            for source in [compact, legacy] {
                XCTAssertThrowsError(try TokenManifest(data: Data(source.utf8), allowLegacy: true)) { error in
                    XCTAssertTrue(String(describing: error).contains("Duplicate"))
                }
            }
        }
    }

    func testStructuralChecksIgnoreQuotedPunctuationAndScopeKeysToOneObject() throws {
        let source = #"{"version":2,"count":2,"firstId":"0","name":["a,] } \"x\":","b,} \\"],"contractParameters":[{"a":"one"},{"a":"two"}]}"#
        try assertCanonical(source, source)
        for invalid in [
            #"{"version":2,"count":1,"firstId":"0", }"#,
            #"{"version":2,"count":1,"firstId":"0","name":["a",]}"#,
            #"{"version":2,"count":1,"firstId":"0","name":["a"],"name":["b"]}"#,
            "{\"items\":[{\"id\":\"a\"},\n\t ]}"
        ] {
            XCTAssertThrowsError(try TokenManifest(data: Data(invalid.utf8), allowLegacy: true), invalid)
        }
    }

    func testRejectsMalformedSchemasAndConflictingFields() {
        for source in [
            "null", "[]", "{}", #"{"items":{}}"#, #"{"items":[],"version":2}"#,
            #"{"version":1,"count":2,"firstId":"1"}"#, #"{"version":3,"count":2,"firstId":"1"}"#,
            #"{"version":2,"count":-1,"firstId":"1"}"#, #"{"version":2,"count":1.1,"firstId":"1"}"#,
            #"{"version":2,"count":2,"firstId":"1","ids":["1","2"]}"#, #"{"version":2,"count":0}"#,
            #"{"version":2,"count":2,"firstId":"01"}"#, #"{"version":2,"count":2,"firstId":"-1"}"#,
            #"{"version":2,"count":2,"firstId":"9223372036854775807"}"#,
            #"{"version":2,"count":0,"firstId":"9223372036854775808"}"#,
            #"{"version":2,"count":2,"ids":["1"]}"#, #"{"version":2,"count":1,"ids":[1]}"#,
            #"{"version":2,"count":1,"ids":[""]}"#, #"{"version":2,"count":9007199254740992,"firstId":"0"}"#
        ] {
            XCTAssertThrowsError(try TokenManifest(data: Data(source.utf8)), source)
        }
        for field in [
            #""name":["one"]"#, #""hash":[null,false]"#, #""aspectRatio":[[0,1],null]"#,
            #""aspectRatio":[[1.5,1],null]"#, #""contractParameters":[{"a":1},null]"#,
            #""urlTemplate":{"value":"index2","suffix":".png"}"#,
            #""urlTemplate":{"value":"id","suffix":".png"},"urlSuffix":[null,null]"#,
            #""urlTemplate":{"value":"id"}"#, #""urlTemplate":{"value":"id","suffix":"","extra":true}"#,
            #""extra":true"#
        ] {
            let source = #"{"version":2,"count":2,"firstId":"1",\#(field)}"#
            XCTAssertThrowsError(try TokenManifest(data: Data(source.utf8)), source)
        }
    }

    func testLegacyImportIsExplicitAndRejectsMalformedRows() {
        XCTAssertThrowsError(try TokenManifest(data: Data(#"{"items":[]}"#.utf8))) { error in
            XCTAssertEqual(String(describing: error), "Unsupported token manifest version")
        }
        for source in [#"{"items":[],"version":2}"#, #"{"items":[],"extra":true}"#, #"{"items":{}}"#] {
            XCTAssertThrowsError(try TokenManifest(data: Data(source.utf8), allowLegacy: true), source)
        }
        for row in [
            "null", "[]", "{}", #"{"id":1}"#, #"{"id":""}"#, #"{"id":"1","extra":true}"#,
            #"{"id":"1","name":1}"#, #"{"id":"1","hash":false}"#, #"{"id":"1","urlSuffix":{}}"#,
            #"{"id":"1","aspectRatio":[1,2,3]}"#, #"{"id":"1","aspectRatio":[9007199254740992,1]}"#,
            #"{"id":"1","contractParameters":[]}"#, #"{"id":"1","contractParameters":{"count":1}}"#
        ] {
            let source = #"{"items":[\#(row)]}"#
            XCTAssertThrowsError(try TokenManifest(data: Data(source.utf8), allowLegacy: true), source)
        }
    }
}
