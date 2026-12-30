import Foundation

struct CatalogError: Error, CustomStringConvertible {
    let description: String

    init(_ message: String) {
        description = message
    }
}

func isValidSlug(_ value: String) -> Bool {
    value.utf8.count <= 120 && value.wholeMatch(of: /[a-z0-9]+(?:_[a-z0-9]+)*/) != nil
}

func catalogRecords(from data: Data) throws -> [CatalogEntry] {
    try checkJSONStructure(data)
    guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        throw CatalogError("items.json must contain an array of collections.")
    }
    var seen = Set<String>()
    return try items.enumerated().map { index, item in
        guard let slug = item["internal_slug"] as? String, isValidSlug(slug) else {
            throw CatalogError("Invalid internal_slug at catalog index \(index).")
        }
        guard seen.insert(slug).inserted else { throw CatalogError("Duplicate internal_slug \(slug).") }
        return try CatalogEntry(slug: slug, record: item)
    }
}

func prettyJSON(_ value: Any, keys: [String]) throws -> Data {
    try prettyJSON(value) { object, _ in keys.filter { object[$0] != nil } }
}

func updatedCatalog(_ records: [[String: Any]], original: Data) throws -> Data {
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
            if stack.count == 1 { skipGeneratedValue = ManifestMetadata.fields.contains(key) }
            if !skipGeneratedValue { order[index].append(key) }
        }
    }
    var objects = order.makeIterator()
    return try prettyJSON(records) { object, depth in
        guard var keys = objects.next() else { throw CatalogError("Cannot recover catalog field order.") }
        if depth == 1 { keys += ManifestMetadata.fields.filter { object[$0] != nil } }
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
