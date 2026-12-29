import Foundation

public nonisolated struct WidgetCollection: Decodable, Hashable, Sendable {
    let address: String
    let internalSlug: String
    public let manifestTokenCount: Int
    let collectionId: String?
    let abId: String?
    public let name: String
    let urlPrefix: String?
    let hasMid: Bool
    let standardThumbsPathsAvailable: Bool
    let standardThumbsBaseURL: String?
    private let script: WidgetCollectionScript?
    private let iosOnly: Bool?
    private let generativeOnly: Bool?

    enum CodingKeys: String, CodingKey {
        case address
        case internalSlug = "internal_slug"
        case manifestTokenCount
        case collectionId
        case abId
        case name
        case urlPrefix
        case hasMid
        case standardThumbsPathsAvailable
        case standardThumbsBaseURL
        case script
        case iosOnly
        case generativeOnly
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        address = try container.decode(String.self, forKey: .address)
        internalSlug = try container.decode(String.self, forKey: .internalSlug)
        manifestTokenCount = try container.decode(Int.self, forKey: .manifestTokenCount)
        guard !internalSlug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .internalSlug,
                in: container,
                debugDescription: "Collection resource slug must not be empty"
            )
        }
        collectionId = try container.decodeIfPresent(String.self, forKey: .collectionId)
        abId = try container.decodeIfPresent(String.self, forKey: .abId)
        urlPrefix = try container.decodeIfPresent(String.self, forKey: .urlPrefix)
        hasMid = try container.decodeIfPresent(Bool.self, forKey: .hasMid) ?? true
        standardThumbsPathsAvailable = try container.decodeIfPresent(
            Bool.self,
            forKey: .standardThumbsPathsAvailable
        ) ?? false
        standardThumbsBaseURL = try container.decodeIfPresent(String.self, forKey: .standardThumbsBaseURL)
        script = try container.decodeIfPresent(WidgetCollectionScript.self, forKey: .script)
        iosOnly = try container.decodeIfPresent(Bool.self, forKey: .iosOnly)
        generativeOnly = try container.decodeIfPresent(Bool.self, forKey: .generativeOnly)

        name = try container.decode(String.self, forKey: .name)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .name,
                in: container,
                debugDescription: "Collection name must not be empty"
            )
        }
    }

    public var id: String {
        address + (abId ?? collectionId ?? "")
    }

    public var resourceName: String {
        internalSlug
    }

    public func isAvailable(on platform: CollectionPlatformAvailability.Platform = .current) -> Bool {
        CollectionPlatformAvailability.isAvailable(iosOnly: iosOnly, generativeOnly: generativeOnly, on: platform)
            && CollectionPlatformAvailability.isRendererAvailable(
                collectionId: id,
                isNative: hasNativeScript,
                on: platform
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
        if hasWebGenerativeScript { return .webGenerative }
        if hasNativeScript { return .none }
        return .downloadable(urlPrefix: urlPrefix ?? "")
    }

    fileprivate var hasWebGenerativeScript: Bool {
        script?.kind.isEmpty == false && !hasNativeScript
    }

    fileprivate var hasNativeScript: Bool {
        script?.kind.hasPrefix("native.") == true
    }
}

public nonisolated struct WidgetStaticImageReference: Hashable, Sendable {
    public let tokenId: String
    public let url: URL
}

nonisolated private struct WidgetCollectionScript: Decodable, Hashable, Sendable {
    let kind: String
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
        let requiresHash = collection.hasWebGenerativeScript
        guard !requiresHash || hashes != nil else { return nil }
        let excluded = Set(excludedMediaIndices)

        func playable(_ index: Int) -> Bool {
            if requiresHash { return CollectionTokens.Item.hasWebGenerativeHash(hashes?[index]) }
            if collection.hasNativeScript { return true }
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
        if urlSuffix == nil, collection.hasMid, collection.hasWebGenerativeScript {
            guard let url = CollectionBrowseImageURLMapping.generativeMidURL(
                slug: collection.internalSlug,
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
        collection.hasWebGenerativeScript ? 3 : 2
    }

    public static func decode(_ data: Data, for collection: WidgetCollection) -> WidgetCachedImage? {
        guard let record = try? PropertyListDecoder().decode(Record.self, from: data),
              record.version == version(for: collection) else {
            return nil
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
