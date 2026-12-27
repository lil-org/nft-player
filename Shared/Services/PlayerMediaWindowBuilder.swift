import Foundation
import PlayerMediaCache

nonisolated extension PlayerMediaWindowBuilder.Position {
    init(
        _ context: PlayerTokenContext,
        page: PlayerPagePosition = .initial,
        insertion: PlayerWidgetTokenInsertion? = nil
    ) {
        self.init(
            collectionId: context.collectionId, tokenIndex: context.tokenIndex, tokenCount: context.tokenCount,
            page: page.position, insertion: insertion?.windowInsertion
        )
    }
}

extension PlayerMediaWindowBuilder {
    convenience init() {
        self.init(resolve: CollectionCatalog.downloadableMediaDescriptor(specificCollectionId:tokenIndex:))
    }

    func makeWindow(
        context: PlayerTokenContext,
        direction: PlayerMediaPrefetchDirection,
        page: PlayerPagePosition = .initial,
        insertion: PlayerWidgetTokenInsertion? = nil,
        capacity: Capacity? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> PlayerDownloadableMediaWindow? {
        makeWindow(
            at: Position(context, page: page, insertion: insertion),
            direction: direction, capacity: capacity, now: now
        )
    }
}

extension DownloadableMediaCache {
    @discardableResult
    func prepareWindow(
        for context: PlayerTokenContext?,
        ownerId: UUID,
        direction: PrefetchDirection,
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
