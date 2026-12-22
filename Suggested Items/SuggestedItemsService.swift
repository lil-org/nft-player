// ∅ 2026 lil org

import Foundation
import os
import PlayerCatalog

nonisolated private let alternativeResourcesPathStorage = OSAllocatedUnfairLock(
    initialState: Optional<String>.none
)

nonisolated var alternativeResourcesPath: String? {
    get { alternativeResourcesPathStorage.withLock { $0 } }
    set { alternativeResourcesPathStorage.withLock { $0 = newValue } }
}

nonisolated enum SuggestedItemsService {

    final class PreparedCollection: Sendable {
        let item: SuggestedItem
        let tokens: CollectionTokens
        let sourceIndex: CollectionTokenIndex
        let downloadableIndex: CollectionTokenIndex

        init(item: SuggestedItem, tokens: CollectionTokens) {
            self.item = item
            self.tokens = tokens
            sourceIndex = CollectionTokenIndex(tokens: tokens.items, defaultAspectRatio: item.aspectRatio)
            downloadableIndex = tokens.excludedMediaIndices.isEmpty ? sourceIndex : CollectionTokenIndex(
                tokens: tokens.downloadableItems,
                defaultAspectRatio: item.aspectRatio
            )
        }
    }

    private struct Snapshot: Sendable {
        let allItems: [SuggestedItem]
        let itemsById: [String: SuggestedItem]
        let itemsByResourceName: [String: SuggestedItem]
        let artistsBySlug: [String: SuggestedArtist]
    }

    private struct SuggestedArtistMetadata: Decodable {

        let name: String
        private let website: String?
        private let x: String?
        private let bluesky: String?

        func artist(slug: String) -> SuggestedArtist {
            SuggestedArtist(
                id: slug,
                name: name,
                website: Self.webURL(website),
                x: Self.webURL(x),
                bluesky: Self.webURL(bluesky)
            )
        }

        private static func webURL(_ value: String?) -> URL? {
            guard let value,
                  let url = URL(string: value),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host?.isEmpty == false else {
                return nil
            }
            return url
        }

        private enum CodingKeys: CodingKey {
            case name
            case website
            case x
            case bluesky
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            website = try? container.decode(String.self, forKey: .website)
            x = try? container.decode(String.self, forKey: .x)
            bluesky = try? container.decode(String.self, forKey: .bluesky)
        }

    }
    
    private static let alternativeResourceDirectoryURL = alternativeResourcesPath.map {
        URL(fileURLWithPath: $0 + "/Contents/Resources", isDirectory: true)
    }

    static let bundle = Bundle.main
    private static let preparedCollections = OSAllocatedUnfairLock(initialState: [String: PreparedCollection]())

    static func resourceURL(_ name: String) -> URL? {
        if let alternativeResourceDirectoryURL {
            let url = alternativeResourceDirectoryURL.appendingPathComponent(name + ".json")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return bundle.url(forResource: name, withExtension: "json")
    }

    private static let snapshot: Snapshot = {
        let allItems = loadItems(resource: "items")

        let itemsById = allItems.reduce(into: [String: SuggestedItem]()) { result, item in
            result[item.id] = result[item.id] ?? item
        }
        let itemsByResourceName = allItems.reduce(into: [String: SuggestedItem]()) { result, item in
            result[item.resourceName] = result[item.resourceName] ?? item
        }

        let artistsBySlug: [String: SuggestedArtist]
        if let url = resourceURL("artists"),
           let data = try? Data(contentsOf: url),
           let metadataBySlug = try? JSONDecoder().decode(
            [String: SuggestedArtistMetadata].self,
            from: data
           ) {
            artistsBySlug = metadataBySlug.reduce(into: [:]) { result, entry in
                result[entry.key] = entry.value.artist(slug: entry.key)
            }
        } else {
            artistsBySlug = [:]
        }

        return Snapshot(
            allItems: allItems,
            itemsById: itemsById,
            itemsByResourceName: itemsByResourceName,
            artistsBySlug: artistsBySlug
        )
    }()

    private static func loadItems(resource: String) -> [SuggestedItem] {
        guard let url = resourceURL(resource),
              let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([SuggestedItem].self, from: data) else {
            return []
        }
        return items
    }

    static let allItems = snapshot.allItems
    static let visibleItems = snapshot.allItems.filter {
        isCollectionAvailableOnCurrentPlatform(id: $0.id)
    }
    static let allDownloadableCollectionItems = visibleItems.filter(\.isDownloadableCollection)

    static func item(id: String) -> SuggestedItem? {
        snapshot.itemsById[id]
    }

    static func item(resourceName: String) -> SuggestedItem? {
        snapshot.itemsByResourceName[resourceName]
    }

    static func isCollectionAvailableOnCurrentPlatform(id: String) -> Bool {
        guard let item = item(id: id) else { return true }
        return CollectionPlatformAvailability.isAvailable(
            iosOnly: item.iosOnly,
            generativeOnly: item.generativeOnly,
            usesArtBlocksRenderer: item.script?.renderingProfile == .artBlocks
        )
    }

    static func artists(forCollectionId collectionId: String) -> [SuggestedArtist] {
        guard let artistSlugs = item(id: collectionId)?.artists else { return [] }
        return artistSlugs.compactMap { snapshot.artistsBySlug[$0] }
    }
    
    static func preparedCollection(id: String) -> PreparedCollection? {
        preparedCollections.withLock { $0[id] }
    }

    static func cachedTokens(collectionId: String) -> CollectionTokens? {
        guard let item = scriptItem(collectionId: collectionId) else { return nil }
        return preparedCollection(id: item.id)?.tokens
    }

#if DEBUG
    static func removePreparedTokens(collectionId: String) {
        _ = preparedCollections.withLock { $0.removeValue(forKey: collectionId) }
    }
#endif

    static func installTokens(_ tokens: CollectionTokens, for item: SuggestedItem) {
        let id = item.id
        preparedCollections.withLock { cache in
            if cache[id] == nil { cache[id] = PreparedCollection(item: item, tokens: tokens) }
        }
    }

    static func scriptItem(collectionId: String) -> SuggestedItem? {
        let lowercaseId = collectionId.lowercased()
        return item(id: collectionId) ?? item(id: lowercaseId)
            ?? item(resourceName: collectionId) ?? item(resourceName: lowercaseId)
    }

}
