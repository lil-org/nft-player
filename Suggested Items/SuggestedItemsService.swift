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

    static let bundle = Bundle.main
    private static let preparedCollections = PreparedCollectionCache(capacity: 8)

    static func resourceURL(_ name: String) -> URL? {
        bundle.url(forResource: name, withExtension: "json")
    }

    private static let snapshot: CatalogSnapshot = {
        func read(_ name: String) -> Data? {
            resourceURL(name).flatMap { try? Data(contentsOf: $0) }
        }
        let snapshot = CatalogSnapshot(items: read("items"), artists: read("artists"))
        for issue in snapshot.issues {
            Logger().error("Catalog: \(issue.description, privacy: .public)")
        }
        return snapshot
    }()

    static let allItems = snapshot.collections
    static let visibleItems = allItems.filter { $0.isAvailable() }
    static let allDownloadableCollectionItems = visibleItems.filter(\.isDownloadableCollection)

    static func item(id: String) -> SuggestedItem? {
        snapshot.collection(id: id)
    }

    static func item(resourceName: String) -> SuggestedItem? {
        snapshot.collection(resourceName: resourceName)
    }

    static func isCollectionAvailableOnCurrentPlatform(id: String) -> Bool {
        item(id: id)?.isAvailable() ?? true
    }

    static func artists(forCollectionId collectionId: String) -> [SuggestedArtist] {
        snapshot.artists(forCollectionID: collectionId)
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
