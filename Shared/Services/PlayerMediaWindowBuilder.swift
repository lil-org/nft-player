import Foundation
import PlayerMediaCache

nonisolated extension PlayerMediaWindowBuilder.Position {
    init(_ context: PlayerTokenContext) {
        self.init(collectionId: context.collectionId, tokenIndex: context.tokenIndex, tokenCount: context.tokenCount)
    }
}

extension PlayerMediaWindowBuilder {
    convenience init(source: CollectionCatalog.Source? = nil) {
        self.init { collectionId, index in
            if let source, source.id == collectionId {
                return source.mediaDescriptor(at: index)
            }
            return CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: collectionId, tokenIndex: index)
        }
    }

    func makeWindow(
        context: PlayerTokenContext,
        direction: PlayerMediaPrefetchDirection,
        capacity: Capacity? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> PlayerDownloadableMediaWindow? {
        makeWindow(
            at: Position(context),
            direction: direction, capacity: capacity, now: now
        )
    }
}

extension DownloadableMediaCache {
    @discardableResult
    func prepareWindow(
        for context: PlayerTokenContext?,
        ownerId: UUID,
        direction: PlayerMediaPrefetchDirection,
        ownership: WindowOwnership = .exclusive,
        using builder: PlayerMediaWindowBuilder
    ) -> PlayerDownloadableMediaWindow? {
        guard let context else { return nil }
        return prepareWindow(
            at: PlayerMediaWindowBuilder.Position(context),
            ownerId: ownerId, direction: direction, ownership: ownership, using: builder
        )
    }
}
