import Foundation
import PlayerCatalog
import PlayerMedia

nonisolated enum ArtworkContentResolver {
    enum Failure: Error, Equatable {
        case invalidReference
        case unavailableCollection
        case unavailableToken
        case emptyArtwork
    }

    @MainActor
    static func makeLoadGate() -> PersistentWebContentLoadGate<ArtworkSource, String> {
        PersistentWebContentLoadGate(
            requiresPreparation: requiresPreparation,
            resolve: { try await resolve($0, cache: $1, allowsDownloads: $2) }
        )
    }

    @MainActor
    static func makeDocumentLoadGate() -> PersistentWebContentLoadGate<ArtworkSource, ArtworkDocument> {
        PersistentWebContentLoadGate(
            requiresPreparation: requiresPreparation,
            resolve: { try await resolveDocument($0, cache: $1, allowsDownloads: $2) }
        )
    }

    static func requiresPreparation(_ source: ArtworkSource) -> Bool {
        switch source {
        case .generative: true
        case let .html(html): !PersistentJavaScriptLibrary.requiredDependencies(in: html).isEmpty
        }
    }

    @concurrent
    static func resolve(
        _ source: ArtworkSource,
        cache: PersistentArtworkDependencyCache = .shared,
        allowsDownloads: Bool = true
    ) async throws -> String {
        try await resolveDocument(source, cache: cache, allowsDownloads: allowsDownloads).html
    }

    @concurrent
    static func resolveDocument(
        _ source: ArtworkSource,
        cache: PersistentArtworkDependencyCache = .shared,
        allowsDownloads: Bool = true
    ) async throws -> ArtworkDocument {
        try Task.checkCancellation()
        switch source {
        case let .generative(artwork):
            guard let source = Script.catalogSource(for: artwork.collectionId),
                  source.dependency?.sha256 == artwork.sha256 else {
                throw Failure.invalidReference
            }
            let token = try await resolveToken(artwork, item: source.item, allowsDownloads: allowsDownloads)
            let script = try await source.load(cache: cache, allowsDownloads: allowsDownloads)
            let document = RawHtmlGenerator.createDocument(script: script, token: token)
            try Task.checkCancellation()
            guard !document.html.isEmpty else { throw Failure.emptyArtwork }
            let references = script.renderPlan.references
            guard !references.isEmpty else { return document }
            let html = try await PersistentJavaScriptLibrary.resolve(
                document.html, matching: references, cache: cache, allowsDownloads: allowsDownloads
            )
            try Task.checkCancellation()
            return ArtworkDocument(html: html, startup: document.startup, logicalRenderSize: document.logicalRenderSize)
        case let .html(html):
            let resolved = try await PersistentJavaScriptLibrary.resolve(
                html, cache: cache, allowsDownloads: allowsDownloads
            )
            try Task.checkCancellation()
            return inlineDocument(ArtworkAssetPolicy.protectHTML(resolved))
        }
    }

    private static func resolveToken(
        _ artwork: GenerativeArtwork, item: SuggestedItem, allowsDownloads: Bool
    ) async throws -> CollectionTokens.Item {
        if let token = artwork.token { return token }
        let prepared = try await CollectionCatalog.prepareCollection(
            collectionId: item.id, allowsDownloads: allowsDownloads
        )
        guard let token = TokenGenerator.webGenerativeToken(
            specificCollectionId: item.id, tokenIndex: artwork.tokenIndex, preparedCollection: prepared
        ), token.id == artwork.tokenId else {
            throw Failure.unavailableToken
        }
        return token
    }

    private static func inlineDocument(_ html: String) -> ArtworkDocument {
        func content(_ name: String) -> Substring? {
            let prefix = "<meta name=\"\(name)\" content=\""
            guard let start = html.range(of: prefix, options: .literal)?.upperBound,
                  let end = html[start...].firstIndex(of: "\"") else { return nil }
            return html[start..<end]
        }

        var size: CGSize?
        if let dimensions = content("artblocks-review-render-size") {
            let values = dimensions.split(separator: ",").compactMap { Double($0) }
            if values.count == 2, values.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 16384 }) {
                size = CGSize(width: values[0], height: values[1])
            }
        }
        let startup = content("artblocks-review-startup")
            .flatMap { Data(base64Encoded: String($0)) }
            .flatMap { try? JSONDecoder().decode(ArtworkDocument.Startup.self, from: $0) }
        return ArtworkDocument(html: html, startup: startup, logicalRenderSize: size)
    }

    @concurrent
    static func script(
        collectionId: String,
        cache: PersistentArtworkDependencyCache = .shared,
        allowsDownloads: Bool = true
    ) async throws -> Script {
        try Task.checkCancellation()
        guard let source = Script.catalogSource(for: collectionId) else { throw Failure.unavailableCollection }
        return try await source.load(cache: cache, allowsDownloads: allowsDownloads)
    }

    @concurrent
    static func prepareCollection(
        collectionId: String,
        cache: PersistentArtworkDependencyCache = .shared
    ) async throws {
        let script = try await script(collectionId: collectionId, cache: cache)
        try Task.checkCancellation()
        _ = try await PersistentJavaScriptLibrary.resolve(
            script.renderPlan.references, cache: cache, allowsDownloads: true
        )
    }
}

nonisolated extension ArtworkDocument.Startup: Decodable {
    private enum CodingKeys: CodingKey { case collectionId, tokenId }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            collectionId: try fields.decode(String.self, forKey: .collectionId),
            tokenId: try fields.decode(String.self, forKey: .tokenId),
            profile: try ArtBlocksRenderingStartupProfiles.Profile(from: decoder)
        )
    }
}
