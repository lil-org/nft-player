import Foundation

public nonisolated enum CatalogSlug {
    public static func isValid(_ value: String) -> Bool {
        guard value.utf8.count <= 120 else { return false }
        var needsCharacter = true
        for byte in value.utf8 {
            switch byte {
            case 48...57, 97...122: needsCharacter = false
            case 95 where !needsCharacter: needsCharacter = true
            default: return false
            }
        }
        return !needsCharacter
    }
}

package nonisolated enum CatalogField: String, CodingKey, Sendable {
    case address
    case internalSlug = "internal_slug"
    case collectionId, abId, name, manifestTokenCount, urlPrefix
    case hasMid, standardThumbsPathsAvailable, standardThumbsBaseURL, iosOnly, generativeOnly, script
    case chainId, chain, tokenCount, hasUniformAspectRatio, hasCover, hasThumbnails
    case aspectRatio, iosCollectionBrowserColumnCount, playerBackgroundColor
    case webURL, collectionWebURL, sizedThumbsIndexOffset, artists
}

extension KeyedDecodingContainer where Key == CatalogField {
    func requiredText(_ field: Key) throws -> String {
        let value = try decode(String.self, forKey: field)
        guard value.unicodeScalars.contains(where: { !$0.properties.isWhitespace && $0.value != 0x200B }) else {
            throw DecodingError.dataCorruptedError(forKey: field, in: self, debugDescription: "Expected nonempty text.")
        }
        return value
    }

    package func manifestCount() throws -> Int {
        let count = try decode(Int.self, forKey: .manifestTokenCount)
        guard CatalogCollection.supportedManifestCounts.contains(count) else {
            throw DecodingError.dataCorruptedError(
                forKey: .manifestTokenCount, in: self,
                debugDescription: "Expected a count in \(CatalogCollection.supportedManifestCounts)."
            )
        }
        return count
    }
}

nonisolated struct CatalogSummary: Hashable, Sendable {
    let address: String
    let internalSlug: String
    let collectionId: String?
    let abId: String?
    let name: String
    let urlPrefix: String?
    let hasMid: Bool?
    let standardThumbsPathsAvailable: Bool?
    let standardThumbsBaseURL: String?
    let iosOnly: Bool?
    let generativeOnly: Bool?

    init(_ fields: KeyedDecodingContainer<CatalogField>) throws {
        internalSlug = try fields.requiredText(.internalSlug)
        address = try fields.requiredText(.address)
        name = try fields.requiredText(.name)
        collectionId = try fields.decodeIfPresent(String.self, forKey: .collectionId)
        abId = try fields.decodeIfPresent(String.self, forKey: .abId)
        urlPrefix = try fields.decodeIfPresent(String.self, forKey: .urlPrefix)
        hasMid = try fields.decodeIfPresent(Bool.self, forKey: .hasMid)
        standardThumbsPathsAvailable = try fields.decodeIfPresent(Bool.self, forKey: .standardThumbsPathsAvailable)
        standardThumbsBaseURL = try fields.decodeIfPresent(String.self, forKey: .standardThumbsBaseURL)
        iosOnly = try fields.decodeIfPresent(Bool.self, forKey: .iosOnly)
        generativeOnly = try fields.decodeIfPresent(Bool.self, forKey: .generativeOnly)
    }
}

public nonisolated struct CatalogCollection: Identifiable, Codable, Hashable, Sendable {
    public enum Chain: String, Codable, Hashable, Sendable {
        case ethereum, base, zora, optimism, solana, tezos
    }

    public enum Playback: Sendable {
        case downloadable, webGenerative, native

        package init(renderer: CatalogScript.Kind?, tokenCount: Int?, generativeOnly: Bool?) {
            if generativeOnly != true, renderer != .cardNft2Native, tokenCount != nil || renderer == nil {
                self = .downloadable
            } else {
                self = renderer?.isNativeRenderer == true ? .native : .webGenerative
            }
        }
    }

    public static let supportedManifestCounts = 0...1_000_000

    public static func requiresManifest(slug: String, kind: CatalogScript.Kind?) -> Bool {
        slug != "card_nft_2" || kind != .cardNft2Native
    }

    static func identifier(address: String, abId: String?, collectionId: String?) -> String {
        address + (abId ?? collectionId ?? "")
    }

    public var id: String { Self.identifier(address: address, abId: abId, collectionId: collectionId) }
    public var resourceName: String { internalSlug }
    public var scriptProjectId: String { script?.projectId ?? abId ?? "" }
    public var isSolanaCollection: Bool { chain == .solana }
    public var isTezosCollection: Bool { chain == .tezos }
    public var playback: Playback {
        Playback(renderer: script?.kind, tokenCount: tokenCount, generativeOnly: generativeOnly)
    }
    public var isDownloadableCollection: Bool { playback == .downloadable }

    public func isAvailable(on platform: CollectionPlatformAvailability.Platform = .current) -> Bool {
        CollectionPlatformAvailability.isAvailable(
            iosOnly: iosOnly, generativeOnly: generativeOnly,
            usesArtBlocksRenderer: script?.usesArtBlocksRenderer == true, on: platform
        ) && CollectionPlatformAvailability.isRendererAvailable(
            collectionId: id, isNative: script?.kind.isNativeRenderer == true, on: platform
        )
    }

    public let name: String
    public let internalSlug: String
    public let address: String
    public let chainId: Int
    public let chain: Chain
    public let collectionId: String?
    public let abId: String?
    public let tokenCount: Int?
    public let manifestTokenCount: Int?
    public let hasUniformAspectRatio: Bool?
    public let iosOnly: Bool?
    public let generativeOnly: Bool?
    public let hasCover: Bool?
    public let hasThumbnails: Bool?
    public let urlPrefix: String?
    public let aspectRatio: AspectRatio?
    public let hasMid: Bool?
    public let iosCollectionBrowserColumnCount: Int?
    public let playerBackgroundColor: String?
    public let webURL: String?
    public let collectionWebURL: String?
    public let standardThumbsPathsAvailable: Bool?
    public let standardThumbsBaseURL: String?
    public let sizedThumbsIndexOffset: Int?
    public let artists: [String]
    public let script: CatalogScript?

    private typealias CodingKeys = CatalogField

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CatalogField.self)
        let summary = try CatalogSummary(fields)
        name = summary.name
        internalSlug = summary.internalSlug
        address = summary.address
        collectionId = summary.collectionId
        abId = summary.abId
        iosOnly = summary.iosOnly
        generativeOnly = summary.generativeOnly
        urlPrefix = summary.urlPrefix
        hasMid = summary.hasMid
        standardThumbsPathsAvailable = summary.standardThumbsPathsAvailable
        standardThumbsBaseURL = summary.standardThumbsBaseURL
        chainId = try fields.decode(Int.self, forKey: .chainId)
        chain = try fields.decode(Chain.self, forKey: .chain)
        tokenCount = try fields.decodeIfPresent(Int.self, forKey: .tokenCount)
        script = try fields.decodeIfPresent(CatalogScript.self, forKey: .script)
        if Self.requiresManifest(slug: internalSlug, kind: script?.kind) {
            manifestTokenCount = try fields.manifestCount()
            hasUniformAspectRatio = try fields.decode(Bool.self, forKey: .hasUniformAspectRatio)
        } else {
            guard !fields.contains(.manifestTokenCount), !fields.contains(.hasUniformAspectRatio) else {
                throw DecodingError.dataCorruptedError(
                    forKey: fields.contains(.manifestTokenCount) ? .manifestTokenCount : .hasUniformAspectRatio,
                    in: fields, debugDescription: "A ranged native collection cannot declare manifest metadata."
                )
            }
            manifestTokenCount = nil
            hasUniformAspectRatio = nil
        }
        hasCover = try fields.decodeIfPresent(Bool.self, forKey: .hasCover)
        hasThumbnails = try fields.decodeIfPresent(Bool.self, forKey: .hasThumbnails)
        aspectRatio = try fields.decodeIfPresent(AspectRatio.self, forKey: .aspectRatio)
        iosCollectionBrowserColumnCount = try fields.decodeIfPresent(Int.self, forKey: .iosCollectionBrowserColumnCount)
        playerBackgroundColor = try fields.decodeIfPresent(String.self, forKey: .playerBackgroundColor)
        webURL = try fields.decodeIfPresent(String.self, forKey: .webURL)
        collectionWebURL = try fields.decodeIfPresent(String.self, forKey: .collectionWebURL)
        sizedThumbsIndexOffset = try fields.decodeIfPresent(Int.self, forKey: .sizedThumbsIndexOffset)
        artists = try fields.decode([String].self, forKey: .artists)
    }
}
