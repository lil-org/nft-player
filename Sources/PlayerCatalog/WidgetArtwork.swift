import Foundation

public nonisolated struct WidgetCollection: Codable, Hashable, Sendable {
    public enum BuiltIn: String, CaseIterable, Sendable {
        case tojibaCPUCorp = "AU9F91RsrqQEeN8sshErtQnT8CgYxrg9YD9n4AHHvus7"
        case defaultSelection = "0x30f9efa712dde239a13a5fef1a8c7a6ac530a26d"
    }

    package static let projectionFields: [CatalogField] = [
        .address, .internalSlug, .collectionId, .abId, .name, .manifestTokenCount, .urlPrefix,
        .hasMid, .standardThumbsPathsAvailable, .standardThumbsBaseURL, .iosOnly, .generativeOnly, .script, .tokenCount
    ]

    private let summary: CatalogSummary
    private let script: Script?
    private let mixedDownloadCount: Int?
    public let playback: CatalogCollection.Playback
    public let manifestTokenCount: Int
    public var name: String { summary.name.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var id: String {
        CatalogCollection.identifier(address: summary.address, abId: summary.abId, collectionId: summary.collectionId)
    }
    public var resourceName: String { summary.internalSlug }
    var urlPrefix: String? { summary.urlPrefix }
    var hasMid: Bool { summary.hasMid ?? true }
    var standardThumbsPathsAvailable: Bool { summary.standardThumbsPathsAvailable ?? false }
    var standardThumbsBaseURL: String? { summary.standardThumbsBaseURL }

    private struct Script: Codable, Hashable, Sendable {
        let kind: String
        var renderer: CatalogScript.Kind? { .init(rawValue: kind) }
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CatalogField.self)
        summary = try CatalogSummary(fields)
        manifestTokenCount = try fields.manifestCount()
        script = try fields.decodeIfPresent(Script.self, forKey: .script)
        let count = try fields.decodeIfPresent(Int.self, forKey: .tokenCount)
        playback = .init(renderer: script?.renderer, tokenCount: count, generativeOnly: summary.generativeOnly)
        // Only a download with a script needs the count to disambiguate the compact record.
        mixedDownloadCount = script != nil && playback == .downloadable ? count : nil
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CatalogField.self)
        try fields.encode(summary.address, forKey: .address)
        try fields.encode(summary.internalSlug, forKey: .internalSlug)
        try fields.encodeIfPresent(summary.collectionId, forKey: .collectionId)
        try fields.encodeIfPresent(summary.abId, forKey: .abId)
        try fields.encode(summary.name, forKey: .name)
        try fields.encode(manifestTokenCount, forKey: .manifestTokenCount)
        try fields.encodeIfPresent(summary.urlPrefix, forKey: .urlPrefix)
        try fields.encodeIfPresent(summary.hasMid, forKey: .hasMid)
        try fields.encodeIfPresent(summary.standardThumbsPathsAvailable, forKey: .standardThumbsPathsAvailable)
        try fields.encodeIfPresent(summary.standardThumbsBaseURL, forKey: .standardThumbsBaseURL)
        try fields.encodeIfPresent(summary.iosOnly, forKey: .iosOnly)
        try fields.encodeIfPresent(summary.generativeOnly, forKey: .generativeOnly)
        try fields.encodeIfPresent(script, forKey: .script)
        try fields.encodeIfPresent(mixedDownloadCount, forKey: .tokenCount)
    }

    public func validateForPublication() throws {
        let kind = script?.renderer
        if let script, kind == nil { throw CatalogIssue("script.kind", "Unknown renderer '\(script.kind)'.") }
        try validateIdentity(renderer: kind, generativeOnly: summary.generativeOnly)
        guard CatalogCollection.requiresManifest(slug: resourceName, kind: kind) else {
            throw CatalogIssue("manifestTokenCount", "Widgets require a manifest-backed collection.")
        }
        if let mixedDownloadCount, !(0...manifestTokenCount).contains(mixedDownloadCount) {
            throw CatalogIssue("tokenCount", "Expected a count between zero and the manifest size.")
        }
        try kind?.validateRenderer()
    }

    func validatePreviewMetadata() throws {
        guard manifestTokenCount > 0, mixedDownloadCount != 0 else {
            throw CatalogIssue("manifestTokenCount", "An empty manifest cannot provide a widget preview.")
        }
        guard hasMid else { return }
        guard standardThumbsPathsAvailable else {
            if playback == .webGenerative { return }
            throw CatalogIssue("standardThumbsPathsAvailable", "Mid previews require standard thumbnail paths.")
        }
        if let base = standardThumbsBaseURL, !CollectionBrowseImageURLMapping.supportsMidImages(at: base) {
            throw CatalogIssue("standardThumbsBaseURL", "Expected an HTTPS thumbs directory on cdn.lil.org.")
        }
    }

    public func isAvailable(on platform: CollectionPlatformAvailability.Platform = .current) -> Bool {
        CollectionPlatformAvailability.isAvailable(
            iosOnly: summary.iosOnly, generativeOnly: summary.generativeOnly, on: platform
        ) && CollectionPlatformAvailability.isRendererAvailable(
            collectionId: id, isNative: script?.renderer?.isNativeRenderer == true, on: platform
        )
    }

    @concurrent
    public func randomStaticImageReference(
        cache: PersistentCollectionTokenCache = .shared
    ) async throws -> WidgetStaticImageReference? {
        guard manifestTokenCount > 0 else { return nil }
        let manifest = try await cache.manifest(for: .init(
            name: resourceName, expectedCount: manifestTokenCount, requiredMedia: mediaRequirement
        ))
        return manifest.media.randomStaticImageReference(collection: self)
    }

    private var mediaRequirement: PersistentCollectionTokenCache.Resource.MediaRequirement {
        switch playback {
        case .webGenerative: .webGenerative
        case .native: .native
        case .downloadable: .downloadable(urlPrefix: urlPrefix ?? "")
        }
    }
}

public nonisolated struct WidgetStaticImageReference: Hashable, Sendable {
    public let tokenId: String
    public let url: URL
}

nonisolated extension CompactTokenManifest.Media {
    func item(at index: Int) -> WidgetTokenItem {
        let id = id(at: index)
        return WidgetTokenItem(
            id: id,
            urlSuffix: urlSuffix(at: index, id: id),
            sourceIndex: index
        )
    }

    public func randomStaticImageReference(collection: WidgetCollection) -> WidgetStaticImageReference? {
        var generator = SystemRandomNumberGenerator()
        return randomStaticImageReference(collection: collection, using: &generator)
    }

    func randomStaticImageReference<G: RandomNumberGenerator>(
        collection: WidgetCollection,
        using generator: inout G,
        isDownloadable: (String) -> Bool = { ArtworkMediaResolver.resolveDownloadable($0) != nil }
    ) -> WidgetStaticImageReference? {
        let requiresHash = collection.playback == .webGenerative
        guard !requiresHash || hashes != nil else { return nil }
        if collection.playback == .native, !hasNativeCardIDs { return nil }
        let excluded = Set(excludedMediaIndices)

        func playable(_ index: Int) -> Bool {
            if requiresHash { return CollectionTokens.Item.hasWebGenerativeHash(hashes?[index]) }
            if collection.playback == .native { return true }
            guard !excluded.contains(index),
                  let url = item(at: index).resolvedURLString(collection: collection) else { return false }
            return isDownloadable(url)
        }

        var firstPlayableByID: [String: Int]?
        func preview(at index: Int) -> WidgetStaticImageReference? {
            if let firstPlayableByID {
                guard firstPlayableByID[id(at: index)] == index else { return nil }
                return item(at: index).staticImageReference(collection: collection)
            }
            guard playable(index),
                  let reference = item(at: index).staticImageReference(collection: collection) else { return nil }
            guard let ids = explicitIDs, ids[..<index].contains(reference.tokenId) else { return reference }

            var first = [String: Int]()
            for (row, id) in ids.enumerated() where first[id] == nil && playable(row) {
                first[id] = row
            }
            firstPlayableByID = first
            return first[reference.tokenId] == index ? reference : nil
        }

        var remainingCount = count
        var swaps = [Int: Int]()
        while remainingCount > 0 {
            let position = Int.random(in: 0..<remainingCount, using: &generator)
            let index = swaps[position] ?? position
            if let reference = preview(at: index) { return reference }
            remainingCount -= 1
            swaps[position] = swaps[remainingCount] ?? remainingCount
            swaps[remainingCount] = nil
        }
        return nil
    }
}

nonisolated struct WidgetTokenItem: Decodable, Hashable, Sendable {
    let id: String
    let urlSuffix: String?
    let sourceIndex: Int?

    init(id: String, urlSuffix: String?, sourceIndex: Int? = nil) {
        self.id = id
        self.urlSuffix = urlSuffix
        self.sourceIndex = sourceIndex
    }

    func staticImageReference(collection: WidgetCollection) -> WidgetStaticImageReference? {
        if urlSuffix == nil, collection.hasMid, collection.playback == .webGenerative {
            guard let url = CollectionBrowseImageURLMapping.generativeMidURL(
                slug: collection.resourceName,
                sourceIndex: sourceIndex
            ) else {
                return nil
            }
            return WidgetStaticImageReference(tokenId: id, url: url)
        }

        guard let urlString = resolvedURLString(collection: collection),
              let resolved = ArtworkMediaResolver.resolve(urlString),
              let components = URLComponents(url: resolved.url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host?.isEmpty == false else {
            return nil
        }

        let url: URL
        if collection.hasMid {
            guard let midURL = CollectionBrowseImageURLMapping.downloadableMidURL(
                    for: resolved.url,
                    standardThumbsPathsAvailable: collection.standardThumbsPathsAvailable,
                    standardThumbsBaseURL: collection.standardThumbsBaseURL
                  ) else {
                return nil
            }
            url = midURL
        } else {
            guard case .staticImage? = resolved.kind else { return nil }
            url = resolved.url
        }
        guard ArtworkAssetPolicy.allowsRemoteURL(url) else { return nil }
        return WidgetStaticImageReference(tokenId: id, url: url)
    }

    fileprivate func resolvedURLString(collection: WidgetCollection) -> String? {
        if let urlSuffix {
            return (collection.urlPrefix ?? "") + urlSuffix
        }
        return nil
    }
}

public nonisolated struct WidgetCachedImage: Sendable {
    public let data: Data
    public let tokenId: String?

    public init(data: Data, tokenId: String?) {
        self.data = data
        self.tokenId = tokenId
    }
}

public nonisolated enum WidgetImageCacheCodec {
    private struct Record: Codable {
        let version: Int
        let data: Data
        let tokenId: String?
    }

    private static func version(for collection: WidgetCollection) -> Int {
        collection.playback == .webGenerative ? 3 : 2
    }

    public static func decode(_ data: Data, for collection: WidgetCollection) -> WidgetCachedImage? {
        guard let record = try? PropertyListDecoder().decode(Record.self, from: data),
              record.version == version(for: collection) else {
            return nil
        }
        if collection.playback == .native, let id = record.tokenId {
            guard let number = Int(id), number > 0, number <= collection.manifestTokenCount,
                  id == String(number) else { return nil }
        }
        return WidgetCachedImage(data: record.data, tokenId: record.tokenId)
    }

    public static func encode(_ image: WidgetCachedImage, for collection: WidgetCollection) -> Data? {
        let record = Record(
            version: version(for: collection),
            data: image.data,
            tokenId: image.tokenId?.isEmpty == false ? image.tokenId : nil
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(record)
    }
}
