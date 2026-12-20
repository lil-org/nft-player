import Foundation

nonisolated enum ArtworkContentResolver {
    enum Failure: Error, Equatable {
        case invalidReference
        case unavailableCollection
        case unavailableToken
        case emptyArtwork
    }

    private struct Request: Codable {
        let collectionId: String
        let tokenId: String
        let tokenIndex: Int?
        let sha256: String
    }

    private static let referencePrefix = "nft-player-artwork:"
    private static let versionedReferencePrefix = referencePrefix + "v1:"

    @MainActor
    static func makeLoadGate() -> PersistentWebContentLoadGate<String> {
        PersistentWebContentLoadGate(
            requiresPreparation: requiresPreparation,
            resolve: { try await resolve($0, cache: $1, allowsDownloads: $2) }
        )
    }

    @MainActor
    static func makeDocumentLoadGate() -> PersistentWebContentLoadGate<ArtworkDocument> {
        PersistentWebContentLoadGate(
            requiresPreparation: requiresPreparation,
            resolve: { try await resolveDocument($0, cache: $1, allowsDownloads: $2) }
        )
    }

    static func reference(collectionId: String, tokenId: String, tokenIndex: Int? = nil, sha256: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let request = Request(collectionId: collectionId, tokenId: tokenId, tokenIndex: tokenIndex, sha256: sha256)
        return versionedReferencePrefix + (try! encoder.encode(request)).base64EncodedString()
    }

    static func requiresPreparation(_ html: String) -> Bool {
        html.hasPrefix(referencePrefix)
            || !PersistentJavaScriptLibrary.requiredDependencies(in: html).isEmpty
    }

    @concurrent
    static func resolve(
        _ html: String,
        cache: PersistentArtworkDependencyCache = .shared,
        allowsDownloads: Bool = true
    ) async throws -> String {
        try await resolveDocument(html, cache: cache, allowsDownloads: allowsDownloads).html
    }

    @concurrent
    static func resolveDocument(
        _ html: String,
        cache: PersistentArtworkDependencyCache = .shared,
        allowsDownloads: Bool = true
    ) async throws -> ArtworkDocument {
        try Task.checkCancellation()
        let generated: ArtworkDocument?
        if html.hasPrefix(referencePrefix) {
            guard html.hasPrefix(versionedReferencePrefix),
                  let data = Data(base64Encoded: String(html.dropFirst(versionedReferencePrefix.count))),
                  let request = try? JSONDecoder().decode(Request.self, from: data) else {
                throw Failure.invalidReference
            }
            guard let item = SuggestedItemsService.scriptItem(collectionId: request.collectionId),
                  let dependency = item.scriptDependency,
                  dependency.sha256 == request.sha256 else {
                throw Failure.invalidReference
            }
            try await CollectionCatalog.prepareCollection(
                collectionId: item.id, allowsDownloads: allowsDownloads
            )
            guard let tokenIndex = request.tokenIndex ?? TokenGenerator.tokenIndex(specificCollectionId: item.id, tokenId: request.tokenId),
                  let token = TokenGenerator.webGenerativeToken(specificCollectionId: item.id, tokenIndex: tokenIndex),
                  token.id == request.tokenId else {
                throw Failure.unavailableToken
            }
            let script = try await script(collectionId: item.id, cache: cache, allowsDownloads: allowsDownloads)
            try Task.checkCancellation()
            generated = RawHtmlGenerator.createDocument(script: script, token: token)
            guard generated?.html.isEmpty == false else { throw Failure.emptyArtwork }
        } else {
            generated = nil
        }
        let resolved = try await PersistentJavaScriptLibrary.resolve(
            generated?.html ?? html, cache: cache, allowsDownloads: allowsDownloads
        )
        try Task.checkCancellation()
        let protected = ArtworkAssetPolicy.protectHTML(resolved)
        if let generated {
            return ArtworkDocument(html: protected, startup: generated.startup, logicalRenderSize: generated.logicalRenderSize)
        }
        return inlineDocument(protected)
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
            let data: Data
            if allowsDownloads {
                data = try await cache.data(for: dependency)
            } else {
                guard let cachedData = try await cache.cachedData(for: dependency) else {
                    throw PersistentArtworkDependencyCache.Failure.notCached
                }
                data = cachedData
            }
            try Task.checkCancellation()
            guard let value = String(data: data, encoding: .utf8) else {
                throw PersistentArtworkDependencyCache.Failure.invalidUTF8
            }
            source = value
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
                group.addTask { _ = try await cache.data(for: dependency) }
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
