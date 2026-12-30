import Foundation
import PlayerCatalog

struct ManifestMetadata {
    static let fields = ["manifestTokenCount", "hasUniformAspectRatio"]
    let count: Int
    let uniform: Bool

    func apply(to record: inout [String: Any]) {
        record["manifestTokenCount"] = count
        record["hasUniformAspectRatio"] = uniform
    }

    func matches(_ record: [String: Any]) -> Bool {
        boolean(record["hasUniformAspectRatio"]) == uniform && safeCount(record["manifestTokenCount"]) == count
    }
}

private func boolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}

private func safeCount(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          let count = number as? Int, (0...9_007_199_254_740_991).contains(count) else { return nil }
    return count
}

struct CatalogEntry {
    let slug: String
    let record: [String: Any]
    private let urlPrefix: String

    init(slug: String, record: [String: Any]) throws {
        self.slug = slug
        self.record = record
        if let value = record["urlPrefix"], !(value is NSNull) {
            guard let prefix = value as? String else { throw CatalogError("\(slug): urlPrefix must be a string.") }
            urlPrefix = prefix
        } else {
            urlPrefix = ""
        }
    }

    var requiresManifest: Bool {
        let kind = (record["script"] as? [String: Any])?["kind"] as? String
        return slug != "card_nft_2" || kind != "native.card-nft-2"
    }

    var hasMetadata: Bool { ManifestMetadata.fields.contains { record[$0] != nil } }
    var manifestCount: Int? { safeCount(record["manifestTokenCount"]) }

    private func defaultRatio() throws -> AspectRatio? {
        guard let value = record["aspectRatio"], !(value is NSNull) else { return nil }
        guard let parts = value as? [Any], parts.count == 2,
              let width = safeCount(parts[0]), let height = safeCount(parts[1]), width > 0, height > 0 else {
            throw CatalogError("\(slug): collection aspectRatio must be a positive integer pair.")
        }
        return AspectRatio(width: width, height: height)
    }

    private func exclusions(in items: CollectionTokens.Items) throws -> [Int] {
        guard let expected = record["tokenCount"], !(expected is NSNull),
              boolean(record["generativeOnly"]) != true else { return [] }
        let excluded = items.indices.filter { index in
            guard let suffix = items[index].urlSuffix else { return true }
            return ArtworkMediaResolver.resolveDownloadable(urlPrefix + suffix) == nil
        }
        let accepted = items.count - excluded.count
        guard safeCount(expected) == accepted else {
            throw CatalogError("\(slug): tokenCount is \(expected), but \(accepted) tokens have supported downloadable media. Update tokenCount before regenerating metadata.")
        }
        return excluded
    }

    func process(_ data: Data, checkingFixture: Bool = false) throws -> (metadata: ManifestMetadata, canonical: Data) {
        let manifest: TokenManifest
        do {
            manifest = try TokenManifest(data: data)
        } catch DecodingError.dataCorrupted(let context) where context.codingPath.isEmpty {
            throw CatalogError("\(slug): cannot read token manifest. \(context.debugDescription)")
        } catch {
            throw CatalogError("\(slug): \(error)")
        }
        let items = manifest.tokens.items
        if checkingFixture, manifestCount != items.count {
            throw CatalogError("\(slug): manifest metadata does not match the catalog.")
        }
        let ratio = try defaultRatio()
        let uniform = !items.isEmpty && ratio != nil && items.allSatisfy { ($0.aspectRatio ?? ratio) == ratio }
        let metadata = ManifestMetadata(count: items.count, uniform: uniform)
        if checkingFixture, !metadata.matches(record) {
            throw CatalogError("\(slug): manifest metadata does not match the catalog.")
        }
        let excluded = try exclusions(in: items)
        do {
            return (metadata, try manifest.canonicalData(exclusions: excluded))
        } catch {
            throw CatalogError("\(slug): \(error)")
        }
    }

    func validateFixture(_ data: Data) throws {
        let (_, canonical) = try process(data, checkingFixture: true)
        guard data == canonical else {
            throw CatalogError("\(slug): noncanonical test manifest or stale media exclusions.")
        }
    }
}
