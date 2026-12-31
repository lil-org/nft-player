import Foundation
import PlayerCatalog

struct ManifestMetadata {
    let count: Int
    let uniform: Bool
}

struct CatalogEntry: Decodable {
    let slug: String
    let requiresManifest: Bool
    let hasMetadata: Bool
    let manifestCount: Int?
    private let uniform: Bool?
    private let urlPrefix: String
    private let ratio: AspectRatio?
    private let expectedDownloads: Int?
    private let scriptPlayback: CatalogCollection.Playback?

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CatalogField.self)
        guard let slug = try? fields.decode(String.self, forKey: .internalSlug), CatalogSlug.isValid(slug) else {
            throw CatalogError("Invalid internal_slug at catalog index \(decoder.codingPath.last?.intValue ?? 0).")
        }
        self.slug = slug

        func optional<T: Decodable>(_ type: T.Type, _ key: CatalogField, _ requirement: String? = nil) throws -> T? {
            do {
                return try fields.decodeIfPresent(type, forKey: key)
            } catch {
                if let requirement { throw CatalogError("\(slug): \(key.stringValue) must be \(requirement).") }
                throw CatalogError("\(slug): \(CatalogIssue(decoding: error))")
            }
        }

        let script = try optional(CatalogScript.self, .script)
        requiresManifest = CatalogCollection.requiresManifest(slug: slug, kind: script?.kind)
        urlPrefix = try optional(String.self, .urlPrefix, "a string") ?? ""
        ratio = try optional(AspectRatio.self, .aspectRatio, "a positive integer pair")
        let generativeOnly = try? fields.decode(Bool.self, forKey: .generativeOnly)
        let tokenCount = try optional(Int.self, .tokenCount)
        let playback = CatalogCollection.Playback(
            renderer: script?.kind, tokenCount: tokenCount, generativeOnly: generativeOnly
        )
        expectedDownloads = playback == .downloadable ? tokenCount : nil
        scriptPlayback = script == nil ? nil : playback

        // The updater must be able to repair missing, null and incorrectly typed generated fields.
        hasMetadata = fields.contains(.manifestTokenCount) || fields.contains(.hasUniformAspectRatio)
        manifestCount = try? fields.manifestCount()
        uniform = try? fields.decode(Bool.self, forKey: .hasUniformAspectRatio)
    }

    func matches(_ metadata: ManifestMetadata) -> Bool {
        manifestCount == metadata.count && uniform == metadata.uniform
    }

    private func exclusions(in items: CollectionTokens.Items) throws -> [Int] {
        guard let expected = expectedDownloads else { return [] }
        let excluded = items.indices.filter { index in
            guard let suffix = items[index].urlSuffix else { return true }
            return ArtworkMediaResolver.resolveDownloadable(urlPrefix + suffix) == nil
        }
        let accepted = items.count - excluded.count
        guard expected == accepted else {
            throw CatalogError("\(slug): tokenCount is \(expected), but \(accepted) tokens have supported downloadable media. Update tokenCount before regenerating metadata.")
        }
        return excluded
    }

    func process(_ data: Data, checkingFixture: Bool = false) throws -> (metadata: ManifestMetadata, canonical: Data) {
        let manifest: TokenManifest
        do {
            manifest = try TokenManifest(data: data)
            if let scriptPlayback {
                try manifest.tokens.media.validateGenerativePlayback(scriptPlayback)
            }
        } catch DecodingError.dataCorrupted(let context) where context.codingPath.isEmpty {
            throw CatalogError("\(slug): cannot read token manifest. \(context.debugDescription)")
        } catch let error as DecodingError {
            throw CatalogError("\(slug): \(CatalogIssue(decoding: error))")
        } catch {
            throw CatalogError("\(slug): \(error)")
        }
        let items = manifest.tokens.items
        if checkingFixture, manifestCount != items.count {
            throw CatalogError("\(slug): manifest metadata does not match the catalog.")
        }
        let uniform = !items.isEmpty && ratio != nil && items.allSatisfy { ($0.aspectRatio ?? ratio) == ratio }
        let metadata = ManifestMetadata(count: items.count, uniform: uniform)
        if checkingFixture, !matches(metadata) {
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
