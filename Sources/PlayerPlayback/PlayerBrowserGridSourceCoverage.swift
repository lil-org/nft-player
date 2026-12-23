// ∅ 2026 lil org

import Foundation

public nonisolated struct PlayerBrowserGridSourceRepresentation<ID: Hashable>: Hashable {
    let id: ID
    let sourceItem: Int

    public init(id: ID, sourceItem: Int) {
        self.id = id
        self.sourceItem = sourceItem
    }
}

public nonisolated struct PlayerBrowserGridSourceCoveragePlan<ID: Hashable>: Equatable {
    public let readyDestinationByRepresentation: [ID: Int]
    public let fallbackRepresentationIDs: Set<ID>
    public let coveredDestinationItems: Set<Int>

    public static var empty: Self {
        Self(
            representations: [],
            selectedSourceItems: [],
            preparedRepresentationIDs: [],
            destinationBySourceItem: { _ in nil }
        )
    }

    public init(
        representations: some Sequence<PlayerBrowserGridSourceRepresentation<ID>>,
        selectedSourceItems: Set<Int>,
        preparedRepresentationIDs: Set<ID>,
        lockedFallbackIDs: Set<ID> = [],
        destinationBySourceItem: (Int) -> Int?
    ) {
        var readyDestinationByRepresentation = [ID: Int]()
        var fallbackRepresentationIDs = Set<ID>()
        var coveredDestinationItems = Set<Int>()

        for representation in representations {
            let id = representation.id
            guard selectedSourceItems.contains(representation.sourceItem),
                  preparedRepresentationIDs.contains(id), !lockedFallbackIDs.contains(id),
                  let destinationItem = destinationBySourceItem(representation.sourceItem) else {
                if readyDestinationByRepresentation[id] == nil { fallbackRepresentationIDs.insert(id) }
                continue
            }
            readyDestinationByRepresentation[id] = destinationItem
            fallbackRepresentationIDs.remove(id)
            coveredDestinationItems.insert(destinationItem)
        }

        self.readyDestinationByRepresentation = readyDestinationByRepresentation
        self.fallbackRepresentationIDs = fallbackRepresentationIDs
        self.coveredDestinationItems = coveredDestinationItems
    }
}

extension PlayerBrowserGridSourceRepresentation: Sendable where ID: Sendable {}

extension PlayerBrowserGridSourceCoveragePlan: Sendable where ID: Sendable {}
