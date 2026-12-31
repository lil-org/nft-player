import Foundation

nonisolated protocol CatalogRecord: Decodable, Sendable {
    var resourceName: String { get }
    var id: String { get }
}

extension CatalogRecord {
    func validateIdentity(renderer: CatalogScript.Kind?, generativeOnly: Bool?) throws {
        guard CatalogSlug.isValid(resourceName) else { throw CatalogIssue("internal_slug", "Invalid collection slug.") }
        guard CatalogScript.NativeRenderer(collectionId: id) == renderer?.nativeMetalCardRenderKind else {
            throw CatalogIssue("script.kind", "Native renderer does not match the collection ID.")
        }
        if renderer == .cardNft2Native, CatalogCollection.requiresManifest(slug: resourceName, kind: renderer) {
            throw CatalogIssue("internal_slug", "The ranged native renderer requires 'card_nft_2'.")
        }
        if generativeOnly == true, renderer == nil {
            throw CatalogIssue("script", "A generative-only collection requires a renderer.")
        }
    }
}

private nonisolated struct CatalogIndex<Item: CatalogRecord>: DecodableWithConfiguration, Sendable {
    typealias DecodingConfiguration = (Item) throws -> Void

    var items = [Item]()
    var byID = [String: Int]()
    var bySlug = [String: Int]()
    var issues = [CatalogIssue]()

    init(from decoder: Decoder, configuration validate: DecodingConfiguration) throws {
        var rows = try decoder.unkeyedContainer()
        if let count = rows.count {
            items.reserveCapacity(count)
            byID.reserveCapacity(count)
            bySlug.reserveCapacity(count)
        }
        while !rows.isAtEnd {
            let index = rows.currentIndex
            // Advance before decoding so a bad record cannot discard its neighbors.
            let row = try rows.superDecoder()
            let item: Item
            do {
                item = try Item(from: row)
            } catch {
                issues.append(CatalogIssue(decoding: error))
                continue
            }
            let slug = item.resourceName
            let id = item.id
            do {
                guard bySlug[slug] == nil else {
                    throw CatalogIssue("internal_slug", "Duplicate collection slug '\(slug)'.")
                }
                if let existing = byID[id] {
                    throw CatalogIssue("address", "Collection ID '\(id)' also belongs to '\(items[existing].resourceName)'.")
                }
                try validate(item)
                bySlug[slug] = items.count
                byID[id] = items.count
                items.append(item)
            } catch {
                issues.append(CatalogIssue(decoding: error).prefixed("[\(index)] (\(slug))"))
            }
        }
        if rows.currentIndex == 0 { issues.append(CatalogIssue("", "Expected at least one collection.")) }
    }

    private init(issue: CatalogIssue) { issues = [issue] }

    static func load(_ data: Data?, file: String, validate: @escaping DecodingConfiguration) -> Self {
        guard let data else { return Self(issue: CatalogIssue(file, "Missing or unreadable resource.")) }
        do {
            var index = try JSONDecoder().decode(Self.self, from: data, configuration: validate)
            index.issues = index.issues.map { $0.prefixed(file) }
            return index
        } catch {
            return Self(issue: CatalogIssue(decoding: error).prefixed(file))
        }
    }
}

extension CatalogCollection: CatalogRecord {
    @discardableResult
    public func validateForPublication() throws -> CatalogScript.SourceDescriptor? {
        try validateIdentity(renderer: script?.kind, generativeOnly: generativeOnly)
        guard chainId >= 0 else { throw CatalogIssue("chainId", "Expected a nonnegative chain ID.") }
        if let count = tokenCount {
            guard count >= 0 else { throw CatalogIssue("tokenCount", "Expected a nonnegative count.") }
            if generativeOnly != true, let manifestTokenCount, count > manifestTokenCount {
                throw CatalogIssue("tokenCount", "Downloadable count exceeds the manifest size.")
            }
        }
        if hasUniformAspectRatio == true {
            guard manifestTokenCount != 0 else {
                throw CatalogIssue("hasUniformAspectRatio", "An empty manifest has no uniform aspect ratio.")
            }
            guard aspectRatio != nil else {
                throw CatalogIssue("aspectRatio", "A uniform collection requires a default aspect ratio.")
            }
        }
        if let columns = iosCollectionBrowserColumnCount, columns <= 0 {
            throw CatalogIssue("iosCollectionBrowserColumnCount", "Expected a positive column count.")
        }
        for (key, value) in [(CatalogField.webURL, webURL), (.collectionWebURL, collectionWebURL),
                             (.standardThumbsBaseURL, standardThumbsBaseURL)] {
            if let value, catalogWebURL(value) == nil { throw CatalogIssue(key.rawValue, "Expected an HTTP or HTTPS URL.") }
        }
        if let script { return try script.sourceDescriptor(for: internalSlug) }
        guard tokenCount != nil else {
            throw CatalogIssue("tokenCount", "A collection without a renderer requires a downloadable token count.")
        }
        return nil
    }
}

extension WidgetCollection: CatalogRecord {
    public static func catalog(from data: Data?) -> (collections: [Self], issues: [CatalogIssue]) {
        let index = CatalogIndex<Self>.load(data, file: "widget-items.json") {
            try $0.validateForPublication()
            try $0.validatePreviewMetadata()
        }
        return (index.items, index.issues)
    }
}

public nonisolated struct CatalogSnapshot: Sendable {
    private let index: CatalogIndex<CatalogCollection>
    public let artistsBySlug: [String: CatalogArtist]
    public let issues: [CatalogIssue]
    public var collections: [CatalogCollection] { index.items }

    public init(items: Data?, artists: Data?) {
        var pins = CatalogSourcePins()
        index = CatalogIndex<CatalogCollection>.load(items, file: "items.json") { item in
            if let source = try item.validateForPublication() { try pins.register(source) }
        }
        var artistIssues = [CatalogIssue]()
        artistsBySlug = CatalogArtist.load(artists, issues: &artistIssues)
        var membershipIssues = [CatalogIssue]()
        if artists != nil, !index.items.isEmpty {
            Self.checkMembership(index: index, artists: artistsBySlug, issues: &membershipIssues)
        }
        issues = index.issues + artistIssues.sorted { $0.path < $1.path }
            + membershipIssues.sorted { ($0.path, $0.message) < ($1.path, $1.message) }
    }

    private static func checkMembership(
        index: CatalogIndex<CatalogCollection>, artists: [String: CatalogArtist], issues: inout [CatalogIssue]
    ) {
        var expected = [String: Set<String>]()
        for item in index.items {
            for slug in item.artists {
                guard artists[slug] != nil else {
                    issues.append(CatalogIssue("items.json.\(item.internalSlug).artists", "Unknown artist '\(slug)'."))
                    continue
                }
                if !expected[slug, default: []].insert(item.internalSlug).inserted {
                    issues.append(CatalogIssue("items.json.\(item.internalSlug).artists", "Duplicate artist '\(slug)'."))
                }
            }
        }
        for (slug, artist) in artists {
            var remaining = expected.removeValue(forKey: slug) ?? []
            var seen = Set<String>()
            for name in artist.collections {
                if !seen.insert(name).inserted {
                    issues.append(CatalogIssue("artists.json.\(slug).collections", "Duplicate collection '\(name)'."))
                } else if remaining.remove(name) == nil {
                    let reason = index.bySlug[name] == nil
                        ? "Unknown collection '\(name)'." : "Collection '\(name)' does not list this artist."
                    issues.append(CatalogIssue("artists.json.\(slug).collections", reason))
                }
            }
            for name in remaining {
                issues.append(CatalogIssue("items.json.\(name).artists", "Artist '\(slug)' does not list this collection."))
            }
        }
    }

    public func collection(id: String) -> CatalogCollection? {
        index.byID[id].map { index.items[$0] }
    }

    public func collection(resourceName: String) -> CatalogCollection? {
        index.bySlug[resourceName].map { index.items[$0] }
    }

    public func artists(forCollectionID id: String) -> [CatalogArtist] {
        guard let slugs = collection(id: id)?.artists else { return [] }
        var seen = Set<String>()
        return slugs.compactMap { seen.insert($0).inserted ? artistsBySlug[$0] : nil }
    }
}
