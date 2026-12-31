import Foundation
import PlayerCatalog

struct TokenManifest: Decodable {
    private typealias Dimensions = AspectRatio.Dimensions

    let tokens: CollectionTokens
    private let ratios: [Dimensions?]?
    private let importedData: Data?

    private static let allowLegacy = CodingUserInfoKey(rawValue: "allowLegacy")!
    static let supportedCounts = CatalogCollection.supportedManifestCounts
    private static let columns: Set<String> = ["name", "hash", "urlSuffix", "aspectRatio", "contractParameters"]

    init(data: Data, allowLegacy: Bool = false) throws {
        try checkJSONStructure(data)
        let decoder = JSONDecoder()
        decoder.userInfo[Self.allowLegacy] = allowLegacy
        self = try decoder.decode(Self.self, from: data)
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        if fields.contains("items"), decoder.userInfo[Self.allowLegacy] as? Bool == true {
            try fields.requireOnly(["items", "excludedMediaIndices"])
            if let count = try fields.nestedUnkeyedContainer(forKey: "items").count {
                try Self.validateCount(count)
            }
            let rows = try fields.decode([LegacyRow].self, forKey: "items")
            let exclusions = fields.contains("excludedMediaIndices")
                ? try fields.decode([Int].self, forKey: "excludedMediaIndices") : []
            ratios = rows.map(\.dimensions)
            let converted = try Self.encode(rows.map(\.item), ratios: ratios, exclusions: exclusions)
            tokens = converted.tokens
            importedData = converted.data
            return
        }

        try Self.validateCompactFields(fields)
        ratios = try fields.decodeIfPresent([Dimensions?].self, forKey: "aspectRatio")
        tokens = try CollectionTokens(from: decoder)
        importedData = nil
    }

    static func media(from data: Data) throws -> CompactTokenManifest.Media {
        try checkJSONStructure(data)
        return try JSONDecoder().decode(ValidatedMedia.self, from: data).media
    }

    private struct ValidatedMedia: Decodable {
        let media: CompactTokenManifest.Media

        init(from decoder: Decoder) throws {
            try TokenManifest.validateCompactFields(decoder.container(keyedBy: Field.self))
            media = try CompactTokenManifest(from: decoder).media
        }
    }

    private static func validateCompactFields(_ fields: KeyedDecodingContainer<Field>) throws {
        guard try fields.decodeIfPresent(Int.self, forKey: "version") == 2 else {
            throw CatalogError("Unsupported token manifest version")
        }
        try Self.validateCount(fields.decode(Int.self, forKey: "count"))
        try fields.requireOnly(Self.columns.union([
            "version", "count", "firstId", "ids", "urlTemplate", "excludedMediaIndices"
        ]))
        if fields.contains("urlTemplate") {
            try fields.nestedContainer(keyedBy: Field.self, forKey: "urlTemplate").requireOnly(["value", "suffix"])
        }
    }

    private static func validateCount(_ count: Int) throws {
        guard supportedCounts.contains(count) else {
            throw CatalogError("Manifest contains \(count) tokens. The catalog tool supports up to \(supportedCounts.upperBound) per manifest.")
        }
    }

    private struct LegacyRow: Decodable {
        private static let keys = TokenManifest.columns.union(["id"])
        let item: CollectionTokens.Item
        let dimensions: Dimensions?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            try fields.requireOnly(Self.keys)
            dimensions = try fields.decodeIfPresent(Dimensions.self, forKey: "aspectRatio")
            item = try CollectionTokens.Item(from: decoder)
            guard !item.id.isEmpty else { throw CatalogError("Token ID must not be empty") }
        }
    }

    func canonicalData(exclusions: [Int]? = nil) throws -> Data {
        if let importedData, exclusions == nil { return importedData }
        return try Self.encode(tokens.items, ratios: ratios, exclusions: exclusions ?? tokens.excludedMediaIndices).data
    }

    private static func encode(
        _ rows: some Collection<CollectionTokens.Item>, ratios: [Dimensions?]?, exclusions: [Int]
    ) throws -> (data: Data, tokens: CollectionTokens) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func json<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }

        var fields = [#""version":2"#, #""count":\#(rows.count)"#]
        func column<T: Encodable>(_ name: String, _ values: [T?]) throws {
            if values.contains(where: { $0 != nil }) {
                fields.append("\"\(name)\":\(try json(values))")
            }
        }

        let ids = rows.map(\.id)
        if let first = ids.first, let start = Int64(first), start >= 0,
           start <= Int64.max - Int64(ids.count - 1),
           ids.indices.allSatisfy({ ids[$0] == String(start + Int64($0)) }) {
            fields.append(#""firstId":\#(try json(first))"#)
        } else {
            fields.append(#""ids":\#(try json(ids))"#)
        }
        try column("name", rows.map(\.name))
        try column("hash", rows.map(\.hash))
        if let template = urlTemplate(for: rows) {
            fields.append(#""urlTemplate":{"value":"\#(template.value)","suffix":\#(try json(template.suffix))}"#)
        } else {
            try column("urlSuffix", rows.map(\.urlSuffix))
        }
        if let ratios { try column("aspectRatio", ratios) }
        if rows.contains(where: { $0.contractParameters != nil }) {
            let parameters = try rows.map { row -> String in
                guard let values = row.contractParameters else { return "null" }
                let pairs = try values.keys.sorted(by: parameterOrder).map { key in
                    try json(key) + ":" + json(values[key])
                }
                return "{" + pairs.joined(separator: ",") + "}"
            }
            fields.append(#""contractParameters":[\#(parameters.joined(separator: ","))]"#)
        }
        if !exclusions.isEmpty {
            fields.append(#""excludedMediaIndices":\#(try json(exclusions))"#)
        }

        let data = Data(("{" + fields.joined(separator: ",") + "}\n").utf8)
        let decoded = try CollectionTokens(data: data)
        guard decoded.items.elementsEqual(rows), decoded.excludedMediaIndices == exclusions else {
            throw CatalogError("Conversion must preserve every ordered token value and exclusion")
        }
        return (data, decoded)
    }

    private static func urlTemplate(
        for rows: some Collection<CollectionTokens.Item>
    ) -> (value: String, suffix: String)? {
        guard let first = rows.first, let firstSuffix = first.urlSuffix else { return nil }
        for value in ["id", "index0", "index1"] {
            func prefix(_ index: Int, _ id: String) -> String {
                value == "id" ? id : String(index + (value == "index1" ? 1 : 0))
            }
            let start = prefix(0, first.id).utf8
            guard firstSuffix.utf8.starts(with: start) else { continue }
            let suffix = String(decoding: firstSuffix.utf8.dropFirst(start.count), as: UTF8.self)
            if rows.enumerated().allSatisfy({ index, row in
                row.urlSuffix?.utf8.elementsEqual((prefix(index, row.id) + suffix).utf8) == true
            }) {
                return (value, suffix)
            }
        }
        return nil
    }

    private static func parameterOrder(_ left: String, _ right: String) -> Bool {
        func arrayIndex(_ key: String) -> UInt32 {
            guard let index = UInt32(key), String(index) == key else { return .max }
            return index
        }
        let a = arrayIndex(left), b = arrayIndex(right)
        return a == b ? left.utf16.lexicographicallyPrecedes(right.utf16) : a < b
    }
}

private struct Field: CodingKey, ExpressibleByStringLiteral {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init(stringLiteral value: String) { stringValue = value }
    init?(intValue: Int) { return nil }
}

private extension KeyedDecodingContainer where Key == Field {
    func requireOnly(_ allowed: Set<String>) throws {
        if let key = allKeys.first(where: { !allowed.contains($0.stringValue) }) {
            throw CatalogError("Unsupported token manifest field \(key.stringValue)")
        }
    }
}
