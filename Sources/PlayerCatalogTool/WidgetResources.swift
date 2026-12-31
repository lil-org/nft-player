import Foundation
import PlayerCatalog

private struct WidgetProjection: Encodable {
    let collection: WidgetCollection
    let explicitNulls: [CatalogField]

    func encode(to encoder: Encoder) throws {
        try collection.encode(to: encoder)
        guard !explicitNulls.isEmpty else { return }
        var fields = encoder.container(keyedBy: CatalogField.self)
        for key in explicitNulls { try fields.encodeNil(forKey: key) }
    }
}

private struct WidgetSelection: DecodableWithConfiguration {
    var bySlug = [String: WidgetProjection]()

    init(from decoder: Decoder, configuration eligible: Set<String>) throws {
        var items = try decoder.unkeyedContainer()
        var seen = Set<String>()
        while !items.isAtEnd {
            let index = items.currentIndex
            let item = try items.superDecoder()
            let fields = try item.container(keyedBy: CatalogField.self)
            guard let slug = try? fields.decode(String.self, forKey: .internalSlug), CatalogSlug.isValid(slug) else {
                throw CatalogError("Invalid internal_slug at catalog index \(index).")
            }
            guard seen.insert(slug).inserted else { throw CatalogError("Duplicate internal_slug \(slug).") }
            guard eligible.contains(slug) else { continue }

            do {
                let widget = try WidgetCollection(from: item)
                try widget.validateForPublication()
                let nulls = try WidgetCollection.projectionFields.filter { field in
                    guard field != .tokenCount, fields.contains(field) else { return false }
                    return try fields.decodeNil(forKey: field)
                }
                bySlug[slug] = WidgetProjection(collection: widget, explicitNulls: nulls)
            } catch {
                throw CatalogError("\(slug): \(CatalogIssue(decoding: error))")
            }
        }
    }
}

func widgetResources(catalog: CatalogJSON, eligibility: CatalogJSON) throws -> Data {
    let decoder = JSONDecoder()
    guard let slugs = try? decoder.decode([String].self, from: eligibility.data), slugs.allSatisfy(CatalogSlug.isValid) else {
        throw CatalogError("widget-eligible-collections.json must contain an array of valid internal_slug strings.")
    }
    let eligible = Set(slugs)
    guard eligible.count == slugs.count else {
        throw CatalogError("Duplicate collection slugs in widget-eligible-collections.json.")
    }
    let selection: WidgetSelection
    do {
        selection = try decoder.decode(WidgetSelection.self, from: catalog.data, configuration: eligible)
    } catch DecodingError.typeMismatch {
        throw CatalogError("items.json must contain an array of collections.")
    } catch let error as DecodingError {
        throw CatalogIssue(decoding: error)
    }
    var seenIDs = Set<String>()
    let selected = try slugs.map { slug in
        guard let item = selection.bySlug[slug] else {
            throw CatalogError("Missing collection slug in items.json: \(slug)")
        }
        guard seenIDs.insert(item.collection.id).inserted else {
            throw CatalogError("\(slug): duplicate widget collection ID '\(item.collection.id)'.")
        }
        return item
    }
    let projected = try JSONSerialization.jsonObject(with: JSONEncoder().encode(selected))
    return try prettyJSON(projected, keys: WidgetCollection.projectionFields.map(\.rawValue) + ["kind"])
}

@discardableResult
func generateWidgetResources(directory: URL, check: Bool, catalog: CatalogJSON? = nil) throws -> Data {
    let eligibilityURL = directory.appendingPathComponent("widget-eligible-collections.json")
    let catalogURL = directory.appendingPathComponent("items.json")
    let expected = try widgetResources(
        catalog: catalog ?? CatalogJSON(contentsOf: catalogURL),
        eligibility: CatalogJSON(contentsOf: eligibilityURL)
    )
    let output = try CatalogOutput(directory.appendingPathComponent("widget-items.json"), protecting: [catalogURL, eligibilityURL])
    if check {
        do {
            if try Data(contentsOf: output.url) == expected { return expected }
        } catch CocoaError.fileReadNoSuchFile {}
        throw CatalogError("Generated widget resources are out of date. Run player-catalog widgets.")
    }
    try output.write(expected)
    return expected
}
