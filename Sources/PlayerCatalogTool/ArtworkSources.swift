import Foundation
import PlayerCatalog

private struct ArtworkSourceEntry: Decodable {
    let descriptor: CatalogScript.SourceDescriptor?

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CatalogField.self)
        guard fields.contains(.script), try !fields.decodeNil(forKey: .script) else {
            descriptor = nil
            return
        }
        let slug = try fields.decode(String.self, forKey: .internalSlug)
        do {
            let script = try fields.decode(CatalogScript.self, forKey: .script)
            descriptor = try script.sourceDescriptor(for: slug)
        } catch {
            throw CatalogError("\(slug): \(CatalogIssue(decoding: error))")
        }
    }
}

func artworkSources(catalog: Data) throws -> [CatalogScript.SourceDescriptor] {
    let input = try CatalogJSON(catalog)
    var pins = CatalogSourcePins()
    do {
        return try JSONDecoder().decode([ArtworkSourceEntry].self, from: input.data).compactMap { entry in
            guard let source = entry.descriptor else { return nil }
            do {
                try pins.register(source)
            } catch {
                throw CatalogError("\(source.slug): \(error)")
            }
            return source
        }
    } catch DecodingError.typeMismatch(_, let context) where context.codingPath.isEmpty {
        throw CatalogError("items.json must contain an array.")
    } catch let error as DecodingError {
        throw CatalogIssue(decoding: error)
    }
}
