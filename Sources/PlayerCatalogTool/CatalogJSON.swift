import Foundation
import PlayerCatalog

struct CatalogError: Error, CustomStringConvertible {
    let description: String

    init(_ message: String) {
        description = message
    }
}

func catalogRecords(from data: Data) throws -> [CatalogEntry] {
    let catalog = try CatalogJSON(data)
    let entries: [CatalogEntry]
    do {
        entries = try JSONDecoder().decode([CatalogEntry].self, from: catalog.data)
    } catch DecodingError.typeMismatch {
        throw CatalogError("items.json must contain an array of collections.")
    }
    var seen = Set<String>()
    for entry in entries where !seen.insert(entry.slug).inserted {
        throw CatalogError("Duplicate internal_slug \(entry.slug).")
    }
    return entries
}

func prettyJSON(_ value: Any, keys: [String]) throws -> Data {
    try prettyJSON(value) { object, _ in keys.filter { object[$0] != nil } }
}

func updatedCatalog(_ metadata: [ManifestMetadata?], original: Data) throws -> Data {
    guard var records = try JSONSerialization.jsonObject(with: original) as? [[String: Any]],
          records.count == metadata.count else {
        throw CatalogError("Cannot recover catalog records.")
    }
    let countKey = CatalogField.manifestTokenCount.rawValue
    let uniformKey = CatalogField.hasUniformAspectRatio.rawValue
    let generatedFields = [countKey, uniformKey]
    for index in records.indices {
        records[index][countKey] = metadata[index]?.count
        records[index][uniformKey] = metadata[index]?.uniform
    }

    var order = [[String]]()
    var stack = [Int]()
    var skipGeneratedValue = false
    try checkJSONStructure(original) { token in
        switch token {
        case .start:
            if stack.isEmpty { skipGeneratedValue = false }
            stack.append(order.count)
            if !skipGeneratedValue { order.append([]) }
        case .end:
            stack.removeLast()
        case .key(let key):
            guard let index = stack.last else { return }
            if stack.count == 1 { skipGeneratedValue = generatedFields.contains(key) }
            if !skipGeneratedValue { order[index].append(key) }
        }
    }
    var objects = order.makeIterator()
    return try prettyJSON(records) { object, depth in
        guard var keys = objects.next() else { throw CatalogError("Cannot recover catalog field order.") }
        if depth == 1 { keys += generatedFields.filter { object[$0] != nil } }
        return keys
    }
}

private func prettyJSON(_ value: Any, keys: ([String: Any], Int) throws -> [String]) throws -> Data {
    func scalar(_ value: Any) throws -> String {
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: bytes, as: UTF8.self)
    }

    func render(_ value: Any, depth: Int) throws -> String {
        let indent = String(repeating: "  ", count: depth)
        let prefix = "\n" + indent + "  "
        let parts: [String]
        let delimiters: (String, String)
        if let object = value as? [String: Any] {
            let names = try keys(object, depth)
            guard names.count == object.count, Set(names) == Set(object.keys) else {
                throw CatalogError("Catalog field order does not match the input.")
            }
            delimiters = ("{", "}")
            parts = try names.map { key in try scalar(key) + ": " + render(object[key]!, depth: depth + 1) }
        } else if let array = value as? [Any] {
            delimiters = ("[", "]")
            parts = try array.map { try render($0, depth: depth + 1) }
        } else {
            return try scalar(value)
        }
        let body = parts.isEmpty ? "" : prefix + parts.joined(separator: "," + prefix) + "\n" + indent
        return delimiters.0 + body + delimiters.1
    }

    return Data((try render(value, depth: 0) + "\n").utf8)
}
