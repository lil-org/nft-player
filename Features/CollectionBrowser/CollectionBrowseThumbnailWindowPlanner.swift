import Foundation
import PlayerCatalog
import PlayerMediaCache
import PlayerPlayback

import os

nonisolated struct CollectionBrowseThumbnailWindowPlanRequest: Sendable {
    let snapshot: PlayerCollectionBrowseSnapshot
    let tokenIndex: Int
    let direction: PlayerMediaPrefetchDirection
    let prefetchStride: Int
    let columnCount: Int
    var quality: CollectionBrowseImageQuality = .thumbnail
    var requiredTokenRange: ClosedRange<Int>?
    let visibleTokenRange: ClosedRange<Int>?
    var isFileOnly = false
    var decodeVariant: DownloadableMediaImageDecodeVariant = .full
    var cachedImages: DownloadableMediaImageSnapshot?
    var displayedHigherQualityThumbnailTokenIndices: Set<Int> = []
    var displayedLargeTokenIndices: Set<Int> = []
    var locallyAvailableLargeTokenIndices: Set<Int> = []

    func compactCoverage(
        imageSources: CollectionBrowseImageSources?
    ) -> PlayerCollectionBrowseMediaWindowPolicy.CompactCoverage? {
        guard quality.isDenseGridThumbnail,
              let requiredTokenRange,
              let imageSources,
              let descriptor = imageSources.descriptor(for: quality),
              descriptor != imageSources.thumbnailDescriptor else {
            return nil
        }
        return PlayerCollectionBrowseMediaWindowPolicy.compactCoverage(
            centeredAt: tokenIndex,
            requiredTokenRange: requiredTokenRange,
            itemCount: snapshot.itemCount,
            columnCount: columnCount,
            prefetchStride: prefetchStride,
            prefersIncreasingIndices: direction == .forward
        )
    }

    fileprivate func candidate(
        for index: Int,
        sources: @autoclosure () -> CollectionBrowseImageSources?
    ) -> PlayerCollectionBrowseMediaWindowLayout.Candidate? {
        let selection = CollectionBrowseImageWindowSelection.resolve(
            requiredQuality: quality,
            isDisplayingSatisfyingThumbnail: displayedHigherQualityThumbnailTokenIndices.contains(index),
            isDisplayingLargeImage: displayedLargeTokenIndices.contains(index),
            largeImageIsLocallyAvailable: locallyAvailableLargeTokenIndices.contains(index)
        )
        if selection == .omitSatisfiedToken,
           cachedImages == nil || !displayedHigherQualityThumbnailTokenIndices.contains(index) {
            return nil
        }
        guard let sources = sources() else { return nil }
        let requiredQuality: CollectionBrowseImageQuality = selection == .locallyAvailableLarge ? .large : quality
        guard let descriptor = sources.descriptor(for: requiredQuality) else { return nil }
        if let cachedImages {
            let candidates = sources.candidateDescriptors(
                satisfying: requiredQuality,
                allowsLocalLargeUpgrade: !isFileOnly
            )
            if let cached = candidates.first(where: {
                (selection != .omitSatisfiedToken || $0 != descriptor)
                    && cachedImages.contains($0, satisfying: decodeVariant)
            }) {
                return .retain(cached)
            }
        }
        return selection == .omitSatisfiedToken ? nil : .request(descriptor)
    }
}

nonisolated protocol CollectionBrowseThumbnailWindowPlanning: Sendable {
    var imageSourcesCache: CollectionBrowseImageSourcesCache { get }
    func makeWindow(
        for request: CollectionBrowseThumbnailWindowPlanRequest
    ) async -> PlayerDownloadableMediaWindow?
}

private nonisolated extension PlayerCollectionBrowseSnapshot {
    func resolvedForThumbnails() -> Self? {
        guard preparedCollection == nil,
              SuggestedItemsService.item(id: collectionId)?.manifestTokenCount != nil else { return self }
        guard let prepared = SuggestedItemsService.preparedCollection(id: collectionId) else { return nil }
        return Self(
            collectionId: collectionId, itemCount: itemCount, initialTokenIndex: initialTokenIndex,
            preparedCollection: prepared
        )
    }
}

nonisolated final class CollectionBrowseImageSourcesCache: Sendable {
    private struct CollectionKey: Hashable, Sendable {
        let collectionId: String
        let itemCount: Int
        let preparedIdentity: UUID?

        init(_ snapshot: PlayerCollectionBrowseSnapshot) {
            collectionId = snapshot.collectionId
            itemCount = snapshot.itemCount
            preparedIdentity = snapshot.preparedCollection?.identity
        }
    }

    private struct Key: Hashable, Sendable {
        let collection: CollectionKey
        let tokenIndex: Int

        init(_ snapshot: PlayerCollectionBrowseSnapshot, _ tokenIndex: Int) {
            collection = CollectionKey(snapshot)
            self.tokenIndex = tokenIndex
        }
    }

    private struct Entry: Sendable {
        let sources: CollectionBrowseImageSources?
        var older: Key?
        var newer: Key?
    }

    private struct Storage: Sendable {
        var revision: UInt = 0
        var recent = [Key: Entry]()
        var oldest: Key?
        var newest: Key?
        var visible: (collection: CollectionKey, range: ClosedRange<Int>)?
        var visibleOverflow = [Key: Entry]()

        func isVisible(_ key: Key) -> Bool {
            guard let visible else { return false }
            return key.collection == visible.collection && visible.range.contains(key.tokenIndex)
        }

        mutating func lookup(_ key: Key) -> Entry? {
            guard let entry = recent[key] else { return visibleOverflow[key] }
            guard key != newest else { return entry }
            if let older = entry.older {
                recent[older]?.newer = entry.newer
            } else {
                oldest = entry.newer
            }
            if let newer = entry.newer {
                recent[newer]?.older = entry.older
            }
            append(entry.sources, for: key)
            return entry
        }

        mutating func insert(_ sources: CollectionBrowseImageSources?, for key: Key, limit: Int) {
            if recent.count >= limit, let oldest, let evicted = recent.removeValue(forKey: oldest) {
                self.oldest = evicted.newer
                if let next = evicted.newer {
                    recent[next]?.older = nil
                } else {
                    newest = nil
                }
                if isVisible(oldest) {
                    visibleOverflow[oldest] = evicted
                }
            }
            append(sources, for: key)
        }

        private mutating func append(_ sources: CollectionBrowseImageSources?, for key: Key) {
            recent[key] = Entry(sources: sources, older: newest)
            if let newest {
                recent[newest]?.newer = key
            } else {
                oldest = key
            }
            newest = key
        }
    }

    private let maximumCachedImageSourceCount: Int
    private let imageSourcesResolver: @Sendable (
        PlayerCollectionBrowseSnapshot, Int
    ) -> CollectionBrowseImageSources?
    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    init(
        maximumCachedImageSourceCount: Int = 512,
        imageSourcesResolver: @escaping @Sendable (
            PlayerCollectionBrowseSnapshot,
            Int
        ) -> CollectionBrowseImageSources? = {
            CollectionCatalog.collectionBrowseImageSources(
                specificCollectionId: $0.collectionId,
                tokenIndex: $1,
                preparedCollection: $0.preparedCollection
            )
        }
    ) {
        self.maximumCachedImageSourceCount = max(maximumCachedImageSourceCount, 1)
        self.imageSourcesResolver = imageSourcesResolver
    }

    static func thumbnailsOnly() -> CollectionBrowseImageSourcesCache {
        CollectionBrowseImageSourcesCache { snapshot, tokenIndex in
            guard let descriptor = CollectionCatalog.collectionBrowseThumbnailDescriptor(
                specificCollectionId: snapshot.collectionId,
                tokenIndex: tokenIndex,
                preparedCollection: snapshot.preparedCollection
            ), PlayerCollectionBrowserSupport.isAvailable(for: descriptor) else {
                return nil
            }
            return CollectionBrowseImageSources(
                thumbnailDescriptor: descriptor,
                largeDescriptor: descriptor
            )
        }
    }

    func clear() {
        storage.withLock { $0 = Storage(revision: $0.revision &+ 1) }
    }

    fileprivate func retainVisibleImageSources(
        snapshot: PlayerCollectionBrowseSnapshot,
        tokenRange: ClosedRange<Int>?
    ) {
        storage.withLock { state in
            state.visible = tokenRange.map { (CollectionKey(snapshot), $0) }
            state.visibleOverflow = state.visibleOverflow.filter { state.isVisible($0.key) }
        }
    }

    func resolveImageSources(
        snapshot: PlayerCollectionBrowseSnapshot,
        tokenIndex: Int
    ) -> CollectionBrowseImageSources? {
        guard let snapshot = snapshot.resolvedForThumbnails(),
              snapshot.pagePosition(forTokenIndex: tokenIndex) != nil else { return nil }
        let key = Key(snapshot, tokenIndex)
        let (cached, revision) = storage.withLock { ($0.lookup(key), $0.revision) }
        if let cached { return cached.sources }

        let resolved = imageSourcesResolver(snapshot, tokenIndex)
        return storage.withLock { state in
            guard state.revision == revision else { return nil }
            if let cached = state.lookup(key) { return cached.sources }
            state.insert(resolved, for: key, limit: maximumCachedImageSourceCount)
            return resolved
        }
    }

    func cachedImageSources(
        snapshot: PlayerCollectionBrowseSnapshot?,
        tokenIndex: Int
    ) -> CollectionBrowseImageSources? {
        guard let snapshot = snapshot?.resolvedForThumbnails(),
              snapshot.pagePosition(forTokenIndex: tokenIndex) != nil else { return nil }
        let key = Key(snapshot, tokenIndex)
        return storage.withLock { $0.lookup(key)?.sources }
    }

    var cachedImageSourceCount: Int {
        storage.withLock { $0.recent.count + $0.visibleOverflow.count }
    }
}

actor CollectionBrowseThumbnailWindowPlanner: CollectionBrowseThumbnailWindowPlanning {
    nonisolated let imageSourcesCache: CollectionBrowseImageSourcesCache

    init(imageSourcesCache: CollectionBrowseImageSourcesCache = .init()) {
        self.imageSourcesCache = imageSourcesCache
    }

    func makeWindow(
        for request: CollectionBrowseThumbnailWindowPlanRequest
    ) async -> PlayerDownloadableMediaWindow? {
        guard !Task.isCancelled, let snapshot = request.snapshot.resolvedForThumbnails(),
              snapshot.pagePosition(forTokenIndex: request.tokenIndex) != nil else {
            return nil
        }
        imageSourcesCache.retainVisibleImageSources(
            snapshot: snapshot,
            tokenRange: request.visibleTokenRange ?? request.requiredTokenRange
        )
        let center = imageSources(snapshot: snapshot, tokenIndex: request.tokenIndex)
        guard !Task.isCancelled else { return nil }
        let window = PlayerCollectionBrowseMediaWindowLayout.makeWindow(
            centeredAt: request.tokenIndex,
            itemCount: snapshot.itemCount,
            direction: request.direction,
            prefetchStride: request.prefetchStride,
            columnCount: request.columnCount,
            compactCoverage: request.compactCoverage(imageSources: center),
            visibleTokenRange: request.visibleTokenRange,
            includesDecodedDescriptors: !request.isFileOnly,
            decodeVariant: request.decodeVariant
        ) { index in
            request.candidate(
                for: index,
                sources: imageSources(snapshot: snapshot, tokenIndex: index)
            )
        }
        return Task.isCancelled ? nil : window
    }

    func imageSources(
        snapshot: PlayerCollectionBrowseSnapshot,
        tokenIndex: Int
    ) -> CollectionBrowseImageSources? {
        guard !Task.isCancelled else { return nil }
        return imageSourcesCache.resolveImageSources(snapshot: snapshot, tokenIndex: tokenIndex)
    }
}
