import Foundation
import PlayerCatalog

private let widgetFields = [
    "address", "internal_slug", "collectionId", "abId", "name", "manifestTokenCount", "urlPrefix",
    "hasMid", "standardThumbsPathsAvailable", "standardThumbsBaseURL", "iosOnly", "generativeOnly", "script"
]

private func widgetMetadata(_ item: [String: Any], slug: String) throws -> [String: Any] {
    var metadata = item.filter { widgetFields.contains($0.key) }
    for field in ["address", "internal_slug", "name"] {
        guard let value = metadata[field] as? String,
              value.unicodeScalars.contains(where: { !$0.properties.isWhitespace && $0.value != 0x200B }) else {
            throw CatalogError("\(slug): \(field) must be a non-empty string.")
        }
    }
    if let script = metadata["script"], !(script is NSNull) {
        guard let object = script as? [String: Any], let kind = object["kind"] as? String, !kind.isEmpty else {
            throw CatalogError("\(slug): script must contain a non-empty kind string.")
        }
        metadata["script"] = ["kind": kind]
    }

    let data = try JSONSerialization.data(withJSONObject: metadata)
    let widget: WidgetCollection
    do {
        widget = try JSONDecoder().decode(WidgetCollection.self, from: data)
    } catch DecodingError.typeMismatch(let type, let context) where type == String.self || type == Bool.self {
        let field = context.codingPath.last?.stringValue ?? "field"
        throw CatalogError("\(slug): \(field) must be a \(type == String.self ? "string" : "boolean").")
    } catch {
        throw CatalogError("\(slug): invalid manifestTokenCount.")
    }
    guard TokenManifest.supportedCounts.contains(widget.manifestTokenCount) else {
        throw CatalogError("\(slug): invalid manifestTokenCount.")
    }
    metadata["manifestTokenCount"] = widget.manifestTokenCount
    return metadata
}

func generateWidgetResources(directory: URL, check: Bool) throws {
    let eligibilityURL = directory.appendingPathComponent("widget-eligible-collections.json")
    let catalogURL = directory.appendingPathComponent("items.json")
    let eligibility = try Data(contentsOf: eligibilityURL)
    try checkJSONStructure(eligibility)
    guard let slugs = try? JSONDecoder().decode([String].self, from: eligibility), slugs.allSatisfy(isValidSlug) else {
        throw CatalogError("widget-eligible-collections.json must contain an array of valid internal_slug strings.")
    }
    guard Set(slugs).count == slugs.count else {
        throw CatalogError("Duplicate collection slugs in widget-eligible-collections.json.")
    }
    let items = try catalogRecords(from: Data(contentsOf: catalogURL))
    let bySlug = Dictionary(uniqueKeysWithValues: items.map { ($0.slug, $0.record) })
    let selected = try slugs.map { slug in
        guard let item = bySlug[slug] else {
            throw CatalogError("Missing collection slug in items.json: \(slug)")
        }
        return try widgetMetadata(item, slug: slug)
    }
    let output = try CatalogOutput(directory.appendingPathComponent("widget-items.json"), protecting: [catalogURL, eligibilityURL])
    let expected = try prettyJSON(selected, keys: widgetFields + ["kind"])
    if check {
        do {
            if try Data(contentsOf: output.url) == expected { return }
        } catch CocoaError.fileReadNoSuchFile {}
        throw CatalogError("Generated widget resources are out of date. Run player-catalog widgets.")
    }
    try output.write(expected)
}
