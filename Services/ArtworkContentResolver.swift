import Foundation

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
        let document: ArtworkDocument
        switch source {
        case let .generative(collectionId, tokenId, tokenIndex, sha256):
            guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId),
                  let dependency = item.scriptDependency,
                  dependency.sha256 == sha256 else {
                throw Failure.invalidReference
            }
            try await CollectionCatalog.prepareCollection(
                collectionId: item.id, allowsDownloads: allowsDownloads
            )
            guard let token = TokenGenerator.webGenerativeToken(specificCollectionId: item.id, tokenIndex: tokenIndex),
                  token.id == tokenId else {
                throw Failure.unavailableToken
            }
            let value = try await cache.javaScript(for: dependency, allowsDownloads: allowsDownloads)
            try Task.checkCancellation()
            guard let script = Script(item: item, value: value) else { throw Failure.unavailableCollection }
            document = RawHtmlGenerator.createDocument(script: script, token: token)
            guard !document.html.isEmpty else { throw Failure.emptyArtwork }
        case let .html(html):
            let resolved = try await resolveHTML(html, cache: cache, allowsDownloads: allowsDownloads)
            return inlineDocument(resolved)
        }
        let html = try await resolveHTML(document.html, cache: cache, allowsDownloads: allowsDownloads)
        return ArtworkDocument(html: html, startup: document.startup, logicalRenderSize: document.logicalRenderSize)
    }

    private static func resolveHTML(
        _ html: String,
        cache: PersistentArtworkDependencyCache,
        allowsDownloads: Bool
    ) async throws -> String {
        let resolved = try await PersistentJavaScriptLibrary.resolve(
            html, cache: cache, allowsDownloads: allowsDownloads
        )
        try Task.checkCancellation()
        return ArtworkAssetPolicy.protectHTML(resolved)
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
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId),
              let metadata = item.script else { throw Failure.unavailableCollection }
        let source: String
        if metadata.kind.isNativeRenderer {
            source = ""
        } else {
            guard let dependency = item.scriptDependency else {
                throw PersistentArtworkDependencyCache.Failure.invalidDescriptor
            }
            source = try await cache.javaScript(for: dependency, allowsDownloads: allowsDownloads)
        }
        guard let script = Script(item: item, value: source) else { throw Failure.unavailableCollection }
        return script
    }

    @concurrent
    static func prepareCollection(
        collectionId: String,
        cache: PersistentArtworkDependencyCache = .shared
    ) async throws {
        let script = try await script(collectionId: collectionId, cache: cache)
        try Task.checkCancellation()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for dependency in RawHtmlGenerator.requiredDependencies(for: script) {
                group.addTask { _ = try await cache.javaScript(for: dependency) }
            }
            try await group.waitForAll()
        }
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
