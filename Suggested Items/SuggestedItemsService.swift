// ∅ 2026 lil org

import Foundation
import os
import PlayerCatalog

nonisolated enum SuggestedItemsService {

    nonisolated final class PreparedCollection: Hashable, Sendable {
        let identity = UUID()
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

        static func == (lhs: PreparedCollection, rhs: PreparedCollection) -> Bool {
            lhs === rhs
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(ObjectIdentifier(self))
        }
    }

    nonisolated final class PreparedCollectionCache: Sendable {
        private struct Reference: Sendable {
            weak var collection: PreparedCollection?
        }

        private struct State: Sendable {
            let capacity: Int
            var entries = [String: Reference]()
            var recent = [PreparedCollection]()

            mutating func promote(_ collection: PreparedCollection) {
                guard recent.last !== collection else { return }
                if let index = recent.firstIndex(where: { $0 === collection }) {
                    recent.remove(at: index)
                }
                recent.append(collection)
                if recent.count > capacity {
                    recent.removeFirst()
                    entries = entries.filter { $0.value.collection != nil }
                }
            }
        }

        private let state: OSAllocatedUnfairLock<State>

        init(capacity: Int) {
            precondition(capacity > 0)
            state = OSAllocatedUnfairLock(initialState: State(capacity: capacity))
        }

        func collection(id: String) -> PreparedCollection? {
            state.withLock { state in
                guard let collection = state.entries[id]?.collection else { return nil }
                state.promote(collection)
                return collection
            }
        }

        @discardableResult
        func install(
            _ tokens: CollectionTokens, for item: SuggestedItem, replacing failed: PreparedCollection? = nil
        ) -> PreparedCollection {
            let id = item.id
            return state.withLock { state in
                if let current = state.entries[id]?.collection {
                    guard current === failed else {
                        state.promote(current)
                        return current
                    }
                    state.recent.removeAll { $0 === current }
                }
                let collection = PreparedCollection(item: item, tokens: tokens)
                state.entries[id] = Reference(collection: collection)
                state.promote(collection)
                return collection
            }
        }

#if DEBUG
        func remove(id: String) {
            state.withLock { state in
                guard let collection = state.entries.removeValue(forKey: id)?.collection else { return }
                state.recent.removeAll { $0 === collection }
            }
        }
#endif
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

    static let bundle = Bundle.main
    private static let preparedCollections = PreparedCollectionCache(capacity: 8)

    static func resourceURL(_ name: String) -> URL? {
        bundle.url(forResource: name, withExtension: "json")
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
    
    static func preparedCollection(id: String, preferring prepared: PreparedCollection? = nil) -> PreparedCollection? {
        if let prepared, prepared.item.id == id { return prepared }
        return preparedCollections.collection(id: id)
    }

    static func cachedTokens(collectionId: String) -> CollectionTokens? {
        guard let item = scriptItem(collectionId: collectionId) else { return nil }
        return preparedCollection(id: item.id)?.tokens
    }

#if DEBUG
    static func removePreparedTokens(collectionId: String) {
        preparedCollections.remove(id: collectionId)
    }
#endif

    @discardableResult
    static func installTokens(
        _ tokens: CollectionTokens, for item: SuggestedItem, replacing failed: PreparedCollection? = nil
    ) -> PreparedCollection {
        preparedCollections.install(tokens, for: item, replacing: failed)
    }

    static func scriptItem(collectionId: String) -> SuggestedItem? {
        let lowercaseId = collectionId.lowercased()
        return item(id: collectionId) ?? item(id: lowercaseId)
            ?? item(resourceName: collectionId) ?? item(resourceName: lowercaseId)
    }

}
