import Foundation

public nonisolated struct CatalogScript: Codable, Hashable, Sendable {
    public enum NativeRenderer: String, Hashable, CaseIterable, Sendable {
        case ponchoDrifella
        case cardNft2

        public var collectionId: String {
            switch self {
            case .cardNft2:
                return "EAzEpagtyeRAx9npnpVMpygoA8ouX7DRpLTghhPvYTiu"
            case .ponchoDrifella:
                return "JCTP3kK3xGtWs5mDHxJBuRro38HftaiCDdKsfkXuK2gH"
            }
        }

        public init?(collectionId: String) {
            guard let renderKind = Self.allCases.first(where: { $0.collectionId == collectionId }) else {
                return nil
            }
            self = renderKind
        }
    }

    public enum Kind: String, Codable, Hashable, Sendable {
        case svg, js, p5js100, regl, twemoji, three, tone, paper, p5js190, processingjs146
        case html, p5js140, p5js11111, three160, three167, babylon500, tone1504
        case ort1140, p5js160, seedrandom305, p5svg, three155
        case ponchoDrifellaNative = "native.poncho-drifella"
        case cardNft2Native = "native.card-nft-2"

        public var nativeMetalCardRenderKind: NativeRenderer? {
            switch self {
            case .ponchoDrifellaNative: .ponchoDrifella
            case .cardNft2Native: .cardNft2
            default: nil
            }
        }

        public var isNativeRenderer: Bool { nativeMetalCardRenderKind != nil }

        public func validateRenderer() throws {
            switch self {
            case .ort1140, .seedrandom305, .p5svg:
                throw CatalogIssue("script.kind", "'\(rawValue)' has no artwork renderer.")
            case .js, .svg, .html, .twemoji, .ponchoDrifellaNative, .cardNft2Native:
                break
            default:
                guard CatalogJavaScriptLibrary.kinds.contains(self) else {
                    throw CatalogIssue("script.kind", "No pinned JavaScript library for '\(rawValue)'.")
                }
            }
        }

        public var sourceFileExtension: String? {
            guard !isNativeRenderer else { return nil }
            return switch self {
            case .html: "html"
            case .processingjs146: "pde"
            default: "js"
            }
        }
    }

    public enum RenderingProfile: String, Codable, Hashable, Sendable {
        case artBlocks
    }

    public struct ExternalAssetDependency: Codable, Hashable, Sendable {
        public let index: Int
        public let cid: String
        public let dependency_type: String
        public let data: String?
        public let bytecode_address: String?

        public init(index: Int, cid: String, dependency_type: String, data: String?, bytecode_address: String?) {
            self.index = index
            self.cid = cid
            self.dependency_type = dependency_type
            self.data = data
            self.bytecode_address = bytecode_address
        }
    }

    public struct SourceDescriptor: Encodable, Hashable, Sendable {
        public let slug: String
        public let url: URL
        public let expectedByteCount: Int
        public let sha256: String
        public let fileExtension: String
        public let filename: String

        private enum CodingKeys: String, CodingKey {
            case slug, url, expectedByteCount, sha256, filename
            case fileExtension = "extension"
        }
    }

    public var kind: Kind
    public var projectId: String?
    public var renderingProfile: RenderingProfile?
    public var nftPlayerDisplayTuning: String?
    public var requiresInitialCanvas: Bool?
    public var additionalLibraries: [Kind]?
    public var isModule: Bool?
    public var externalAssetDependencies: [ExternalAssetDependency]?
    public var expectedByteCount: Int?
    public var sha256: String?
    public var sourceURL: String?

    public init(
        kind: Kind,
        projectId: String? = nil,
        renderingProfile: RenderingProfile? = nil,
        nftPlayerDisplayTuning: String? = nil,
        requiresInitialCanvas: Bool? = nil,
        additionalLibraries: [Kind]? = nil,
        isModule: Bool? = nil,
        externalAssetDependencies: [ExternalAssetDependency]? = nil,
        expectedByteCount: Int? = nil,
        sha256: String? = nil,
        sourceURL: String? = nil
    ) {
        self.kind = kind
        self.projectId = projectId
        self.renderingProfile = renderingProfile
        self.nftPlayerDisplayTuning = nftPlayerDisplayTuning
        self.requiresInitialCanvas = requiresInitialCanvas
        self.additionalLibraries = additionalLibraries
        self.isModule = isModule
        self.externalAssetDependencies = externalAssetDependencies
        self.expectedByteCount = expectedByteCount
        self.sha256 = sha256
        self.sourceURL = sourceURL
    }

    public var usesArtBlocksRenderer: Bool { renderingProfile == .artBlocks }

    private static func resolvedSourceURL(_ source: String) -> URL? {
        guard var components = URLComponents(string: source) else { return nil }
        if components.percentEncodedPath.contains("%") {
            // Node resolves encoded dot segments before requesting artwork. Preserve all other escapes.
            components.percentEncodedPath = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
                .map { segment in
                    switch segment.lowercased() {
                    case "%2e": "."
                    case "%2e%2e", ".%2e", "%2e.": ".."
                    default: String(segment)
                    }
                }.joined(separator: "/")
        }
        return components.url?.standardized
    }

    public func sourceDescriptor(for slug: String) throws -> SourceDescriptor? {
        guard CatalogSlug.isValid(slug) else {
            throw CatalogIssue("internal_slug", "Invalid collection slug.")
        }
        try kind.validateRenderer()
        guard let fileExtension = kind.sourceFileExtension else {
            guard expectedByteCount == nil, sha256 == nil, sourceURL == nil else {
                throw CatalogIssue("script", "Native renderers must not declare source descriptors.")
            }
            if let additionalLibraries, !additionalLibraries.isEmpty {
                throw CatalogIssue("script.additionalLibraries", "Native renderers cannot load JavaScript libraries.")
            }
            return nil
        }
        guard let expectedByteCount, (1...9_007_199_254_740_991).contains(expectedByteCount) else {
            throw CatalogIssue("script.expectedByteCount", "Expected a positive safe integer.")
        }
        guard let sha256, sha256.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
            throw CatalogIssue("script.sha256", "Expected 64 lowercase hexadecimal characters.")
        }
        for (index, library) in (additionalLibraries ?? []).enumerated() {
            guard library != .three167, library != .twemoji, CatalogJavaScriptLibrary.kinds.contains(library) else {
                throw CatalogIssue(
                    "script.additionalLibraries[\(index)]", "Cannot load '\(library.rawValue)' as an additional library."
                )
            }
        }
        let source = sourceURL ?? "https://cdn.lil.org/player/scripts/\(slug).\(fileExtension)"
        guard let url = Self.resolvedSourceURL(source), url.fragment == nil, ArtworkAssetPolicy.allowsRemoteURL(url) else {
            throw CatalogIssue("script.sourceURL", "Assets must use HTTPS on cdn.lil.org.")
        }
        return SourceDescriptor(
            slug: slug, url: url, expectedByteCount: expectedByteCount, sha256: sha256,
            fileExtension: fileExtension, filename: "\(sha256).\(fileExtension)"
        )
    }
}

package nonisolated struct CatalogSourcePins {
    private var sizes = [String: (bytes: Int, owner: String)]()
    private var digests = [String: (digest: String, owner: String)]()

    package init() {
        for library in CatalogJavaScriptLibrary.pins {
            let owner = library.id
            sizes[library.sha256] = (library.expectedByteCount, owner)
            digests[Self.key(for: library.remoteURL)] = (library.sha256, owner)
        }
    }

    private static func key(for url: URL) -> String {
        // All verified source URLs share the HTTPS CDN origin, including explicit port 443.
        let path = url.path(percentEncoded: true)
        return (path.isEmpty ? "/" : path) + (url.query(percentEncoded: true).map { "?" + $0 } ?? "")
    }

    package mutating func register(_ source: CatalogScript.SourceDescriptor) throws {
        if let previous = sizes[source.sha256], previous.bytes != source.expectedByteCount {
            throw CatalogIssue("script.expectedByteCount", "Byte count conflicts with '\(previous.owner)' for the same digest.")
        }
        let key = Self.key(for: source.url)
        if let previous = digests[key], previous.digest != source.sha256 {
            throw CatalogIssue("script.sourceURL", "Source URL has a different SHA-256 pin in '\(previous.owner)'.")
        }
        if sizes[source.sha256] == nil { sizes[source.sha256] = (source.expectedByteCount, source.slug) }
        if digests[key] == nil { digests[key] = (source.sha256, source.slug) }
    }
}
