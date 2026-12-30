// ∅ 2026 lil org

import Foundation
import PlayerMedia

#if os(macOS)
import AppKit
#else
import UIKit
#endif

private nonisolated struct DownloadableMediaMemoryKey: Hashable, Sendable {
    let mediaKey: String
    let variant: DownloadableMediaImageDecodeVariant

    init(_ mediaKey: String, variant: DownloadableMediaImageDecodeVariant) {
        self.mediaKey = mediaKey
        self.variant = variant.normalized
    }

    var storageKey: NSString {
        variant.cacheKey(forMediaKey: mediaKey) as NSString
    }
}

private nonisolated final class DownloadableMediaMemoryEntry {
    let key: DownloadableMediaMemoryKey
    let image: DownloadableMediaImage
    private let evictionRecorder: DownloadableMediaMemoryEvictionRecorder

    init(
        key: DownloadableMediaMemoryKey,
        image: DownloadableMediaImage,
        evictionRecorder: DownloadableMediaMemoryEvictionRecorder
    ) {
        self.key = key
        self.image = image
        self.evictionRecorder = evictionRecorder
    }

    deinit {
        evictionRecorder.recordEviction(forKey: key)
    }
}

private nonisolated final class DownloadableMediaMemoryEvictionRecorder:
    @unchecked Sendable {

    private let lock = NSLock()
    private var evictedKeys = Set<DownloadableMediaMemoryKey>()

    func recordEviction(forKey key: DownloadableMediaMemoryKey) {
        _ = lock.withLock { evictedKeys.insert(key) }
    }

    func takeEvictedKeys() -> Set<DownloadableMediaMemoryKey> {
        lock.withLock {
            let result = evictedKeys
            evictedKeys.removeAll(keepingCapacity: false)
            return result
        }
    }
}

private nonisolated final class DownloadableMediaMemoryRetirement:
    @unchecked Sendable {

    private var caches: [NSCache<NSString, DownloadableMediaMemoryEntry>]
    private var retainedImages: [DownloadableMediaImage]

    init(
        caches: [NSCache<NSString, DownloadableMediaMemoryEntry>],
        retainedImages: [DownloadableMediaImage]
    ) {
        self.caches = caches
        self.retainedImages = retainedImages
    }

    func releaseContents() {
        autoreleasepool {
            caches.forEach { $0.removeAllObjects() }
            caches.removeAll(keepingCapacity: false)
            retainedImages.removeAll(keepingCapacity: false)
        }
    }
}

private actor DownloadableMediaMemoryRetirementLane {
    func retire(_ retirement: DownloadableMediaMemoryRetirement) -> Bool {
        let ranOnMainThread = Thread.isMainThread
        retirement.releaseContents()
        return ranOnMainThread
    }
}

public nonisolated struct DownloadableMediaImageSnapshot: Sendable {
    fileprivate let layout: DownloadableMediaCacheLayout
    fileprivate let mediaByKey: [String: DownloadableMediaMemoryCache.CachedMedia]

    public func contains(
        _ descriptor: PlayerMediaDescriptor,
        satisfying variant: DownloadableMediaImageDecodeVariant
    ) -> Bool {
        mediaByKey[layout.cacheKey(for: descriptor)]?.variants.contains {
            $0.satisfies(variant)
        } == true
    }
}

@MainActor
@_spi(Testing) public final class DownloadableMediaMemoryCache {
    public struct Lookup {
        public let entry: DownloadableMediaImageEntry
        let recordsDiskAccess: Bool
    }

    nonisolated fileprivate struct CachedMedia: Sendable {
        let collectionId: String
        var variants = [DownloadableMediaImageDecodeVariant]()

        mutating func insert(_ variant: DownloadableMediaImageDecodeVariant) {
            let index = variants.firstIndex {
                $0 == variant || DownloadableMediaImageDecodeVariant.higherPriority($0, variant)
            } ?? variants.endIndex
            guard index == variants.endIndex || variants[index] != variant else { return }
            variants.insert(variant, at: index)
        }
    }

    private static let defaultMemoryCostLimit = 512 * 1024 * 1024
    private static let memoryCostLimitPerDescriptor = 64 * 1024 * 1024
#if os(iOS)
    private static let mediaFirstCountLimit = 240
    private static let minimumMediaFirstMemoryCostLimit: UInt64 = 768 * 1024 * 1024
    private static let maximumMediaFirstMemoryCostLimit: UInt64 = 2 * 1024 * 1024 * 1024
    private static let thumbnailCountLimit = 4096
    private static let maximumThumbnailImageCost = 2 * 1024 * 1024
    private static let minimumThumbnailMemoryCostLimit: UInt64 = 256 * 1024 * 1024
    private static let maximumThumbnailMemoryCostLimit: UInt64 = 512 * 1024 * 1024
#endif

    private var cache = NSCache<NSString, DownloadableMediaMemoryEntry>()
#if os(iOS)
    private var thumbnailCache = NSCache<NSString, DownloadableMediaMemoryEntry>()
#endif
    private var evictionRecorder = DownloadableMediaMemoryEvictionRecorder()
    private let retirementLane = DownloadableMediaMemoryRetirementLane()
    private var retirementTask: Task<Bool, Never>?
    private var mediaByKey = [String: CachedMedia]()
#if DEBUG && os(iOS)
    private var injectedImages = [DownloadableMediaMemoryKey: DownloadableMediaImage]()
#endif
#if DEBUG && (os(iOS) || os(macOS))
    private var acceptsInsertionsForTesting = true

    public func setAcceptsInsertionsForTesting(_ acceptsInsertions: Bool) {
        acceptsInsertionsForTesting = acceptsInsertions
    }
#endif

    public convenience init() {
        self.init(decodedDescriptorCount: PlayerDownloadableMediaWindowLayout.decodedWindowCapacity)
    }

    public init(decodedDescriptorCount: Int) {
        configureLimits(decodedDescriptorCount: decodedDescriptorCount)
    }

    public func snapshot(layout: DownloadableMediaCacheLayout) -> DownloadableMediaImageSnapshot? {
        reconcileEvictions()
        return mediaByKey.isEmpty ? nil : DownloadableMediaImageSnapshot(layout: layout, mediaByKey: mediaByKey)
    }

    public func lookup(
        forKey mediaKey: String,
        variant requested: DownloadableMediaImageDecodeVariant?
    ) -> Lookup? {
        if let requested {
            let exact = exactLookup(DownloadableMediaMemoryKey(mediaKey, variant: requested))
            if exact != nil || requested == .full { return exact }
        }
        guard let variants = mediaByKey[mediaKey]?.variants else { return nil }
        for variant in variants {
            if let requested, !variant.satisfies(requested) { continue }
            if let hit = exactLookup(DownloadableMediaMemoryKey(mediaKey, variant: variant)) {
                return hit
            }
        }
        return nil
    }

    public func sharpestLookup(forKey mediaKey: String) -> Lookup? {
        guard let variants = mediaByKey[mediaKey]?.variants else { return nil }
        var best: Lookup?
        var bestWidth: CGFloat = 0
        for variant in variants.reversed() {
            guard let hit = exactLookup(DownloadableMediaMemoryKey(mediaKey, variant: variant)) else { continue }
            if variant == .full { return hit }
            let image = hit.entry.image
#if os(macOS)
            let width = CGFloat(image.representations.map(\.pixelsWide).max() ?? 0)
#else
            let width = image.size.width * image.scale
#endif
            if best == nil || width > bestWidth {
                best = hit
                bestWidth = width
            }
        }
        return best
    }

    private func exactLookup(_ key: DownloadableMediaMemoryKey) -> Lookup? {
#if DEBUG && os(iOS)
        if let image = injectedImages[key] {
            return Lookup(
                entry: DownloadableMediaImageEntry(image: image, variant: key.variant),
                recordsDiskAccess: false
            )
        }
#endif
        let image: DownloadableMediaImage? = autoreleasepool {
            let storageKey = key.storageKey
#if os(iOS)
            if let entry = thumbnailCache.object(forKey: storageKey) {
                return entry.image
            }
#endif
            return cache.object(forKey: storageKey)?.image
        }
        guard let image else {
            mediaByKey[key.mediaKey]?.variants.removeAll { $0 == key.variant }
            if mediaByKey[key.mediaKey]?.variants.isEmpty == true {
                mediaByKey.removeValue(forKey: key.mediaKey)
            }
            return nil
        }
        return Lookup(
            entry: DownloadableMediaImageEntry(image: image, variant: key.variant),
            recordsDiskAccess: true
        )
    }

    public func image(
        forKey mediaKey: String,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) -> DownloadableMediaImage? {
        lookup(forKey: mediaKey, variant: variant)?.entry.image
    }

    @discardableResult
    public func insert(
        _ image: DownloadableMediaImage,
        forKey mediaKey: String,
        collectionId: String,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) -> Bool {
#if DEBUG && (os(iOS) || os(macOS))
        guard acceptsInsertionsForTesting else { return false }
#endif
        let key = DownloadableMediaMemoryKey(mediaKey, variant: variant)
        let imageCost = estimatedCost(of: image)
        let wasAdmitted = autoreleasepool {
            let storageKey = key.storageKey
#if os(iOS)
            let destinationCache: NSCache<NSString, DownloadableMediaMemoryEntry>
            if imageCost <= Self.maximumThumbnailImageCost {
                destinationCache = thumbnailCache
                cache.removeObject(forKey: storageKey)
            } else {
                destinationCache = cache
                thumbnailCache.removeObject(forKey: storageKey)
            }
#else
            let destinationCache = cache
#endif
            destinationCache.setObject(
                DownloadableMediaMemoryEntry(
                    key: key,
                    image: image,
                    evictionRecorder: evictionRecorder
                ),
                forKey: storageKey,
                cost: imageCost
            )
            return destinationCache.object(forKey: storageKey) != nil
        }
        if wasAdmitted {
            record(key, collectionId: collectionId)
            if key.variant == .full, mediaByKey[mediaKey]?.variants.contains(.playbackPreview) == true {
                let previewKey = DownloadableMediaMemoryKey(mediaKey, variant: .playbackPreview).storageKey
#if os(iOS)
                thumbnailCache.removeObject(forKey: previewKey)
#endif
                cache.removeObject(forKey: previewKey)
            }
        }
        reconcileEvictions()
        return wasAdmitted
    }

    private func record(_ key: DownloadableMediaMemoryKey, collectionId: String) {
        mediaByKey[key.mediaKey, default: CachedMedia(collectionId: collectionId)]
            .insert(key.variant)
    }

    private func reconcileEvictions() {
        for key in evictionRecorder.takeEvictedKeys() {
            _ = exactLookup(key)
        }
    }

    func configureLimits(decodedDescriptorCount: Int) {
#if os(iOS)
        if cache.countLimit != Self.mediaFirstCountLimit {
            cache.countLimit = Self.mediaFirstCountLimit
        }
        let thumbnailCostLimit = Self.thumbnailMemoryCostLimit
        if thumbnailCache.countLimit != Self.thumbnailCountLimit {
            thumbnailCache.countLimit = Self.thumbnailCountLimit
        }
        if thumbnailCache.totalCostLimit != thumbnailCostLimit {
            thumbnailCache.totalCostLimit = thumbnailCostLimit
        }
        let totalCostLimit = Self.mediaFirstMemoryCostLimit - thumbnailCostLimit
        if cache.totalCostLimit != totalCostLimit {
            cache.totalCostLimit = totalCostLimit
        }
#else
        let countLimit = max(
            PlayerDownloadableMediaWindowLayout.decodedWindowCapacity,
            decodedDescriptorCount
        )
        if cache.countLimit != countLimit {
            cache.countLimit = countLimit
        }
        let descriptorDerivedCostLimit = Self.memoryCostLimit(
            for: countLimit
        )
#if os(macOS)
        let totalCostLimit = min(
            descriptorDerivedCostLimit,
            Self.macMemoryCostLimit
        )
#else
        let totalCostLimit = descriptorDerivedCostLimit
#endif
        if cache.totalCostLimit != totalCostLimit {
            cache.totalCostLimit = totalCostLimit
        }
#endif
        reconcileEvictions()
    }

#if !os(iOS)
    public func evictOutsideWindow(collectionId: String, allowedMediaKeys: Set<String>) {
        evictMedia { key, media in
            media.collectionId == collectionId && !allowedMediaKeys.contains(key)
        }
    }

    public func evictOutsideActiveCollection(_ collectionId: String) {
        evictMedia { _, media in media.collectionId != collectionId }
    }

    private func evictMedia(where shouldEvict: (String, CachedMedia) -> Bool) {
        for (mediaKey, media) in mediaByKey where shouldEvict(mediaKey, media) {
            mediaByKey.removeValue(forKey: mediaKey)
            for variant in media.variants {
                cache.removeObject(forKey: DownloadableMediaMemoryKey(mediaKey, variant: variant).storageKey)
            }
        }
    }
#endif

    func clear() {
        var retiredCaches = [cache]
        cache = replacementCache(for: cache)
#if os(iOS)
        retiredCaches.append(thumbnailCache)
        thumbnailCache = replacementCache(for: thumbnailCache)
#endif
        evictionRecorder = DownloadableMediaMemoryEvictionRecorder()
        mediaByKey.removeAll(keepingCapacity: false)

#if DEBUG && os(iOS)
        let retainedImages = Array(injectedImages.values)
        injectedImages.removeAll(keepingCapacity: false)
#else
        let retainedImages = [DownloadableMediaImage]()
#endif
        let retirement = DownloadableMediaMemoryRetirement(
            caches: retiredCaches,
            retainedImages: retainedImages
        )
        let previousTask = retirementTask
        let retirementLane = retirementLane
        retirementTask = Task(priority: .utility) {
            _ = await previousTask?.value
            return await retirementLane.retire(retirement)
        }
    }

#if DEBUG && os(iOS)
    var metadataCountsForTesting: (count: Int, capacity: Int) {
        (
            mediaByKey.values.reduce(0) { $0 + $1.variants.count },
            max(cache.countLimit + thumbnailCache.countLimit, 1)
        )
    }

    public func installInjectedImage(
        _ image: DownloadableMediaImage,
        forKey mediaKey: String,
        collectionId: String,
        variant: DownloadableMediaImageDecodeVariant
    ) {
        let key = DownloadableMediaMemoryKey(mediaKey, variant: variant)
        injectedImages[key] = image
        record(key, collectionId: collectionId)
        reconcileEvictions()
    }

    func removeInjectedImage(forKey mediaKey: String, variant: DownloadableMediaImageDecodeVariant) {
        let key = DownloadableMediaMemoryKey(mediaKey, variant: variant)
        injectedImages.removeValue(forKey: key)
        evictionRecorder.recordEviction(forKey: key)
    }

    func waitForRetirementForTesting() async -> Bool? {
        await retirementTask?.value
    }

    func thumbnailImageForTesting(forKey key: String) -> DownloadableMediaImage? {
        autoreleasepool {
            thumbnailCache.object(forKey: DownloadableMediaMemoryKey(key, variant: .full).storageKey)?.image
        }
    }

    func mediaImageForTesting(forKey key: String) -> DownloadableMediaImage? {
        autoreleasepool {
            cache.object(forKey: DownloadableMediaMemoryKey(key, variant: .full).storageKey)?.image
        }
    }

    func removeImageForTesting(forKey mediaKey: String, variant: DownloadableMediaImageDecodeVariant) {
        let key = DownloadableMediaMemoryKey(mediaKey, variant: variant).storageKey
        thumbnailCache.removeObject(forKey: key)
        cache.removeObject(forKey: key)
    }

    var limitsForTesting: (
        thumbnailCount: Int,
        thumbnailCost: Int,
        mediaCount: Int,
        mediaCost: Int,
        combinedCost: Int
    ) {
        (
            thumbnailCache.countLimit,
            thumbnailCache.totalCostLimit,
            cache.countLimit,
            cache.totalCostLimit,
            Self.mediaFirstMemoryCostLimit
        )
    }
#endif

    private func replacementCache(
        for retiredCache: NSCache<NSString, DownloadableMediaMemoryEntry>
    ) -> NSCache<NSString, DownloadableMediaMemoryEntry> {
        let replacement = NSCache<NSString, DownloadableMediaMemoryEntry>()
        replacement.countLimit = retiredCache.countLimit
        replacement.totalCostLimit = retiredCache.totalCostLimit
        return replacement
    }

    private func estimatedCost(of image: DownloadableMediaImage) -> Int {
#if os(macOS)
        guard let cgImage = image.cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        ) else {
            let width = Int(image.size.width)
            let height = Int(image.size.height)
            return max(width * height * 4, 1)
        }
        return max(cgImage.bytesPerRow * cgImage.height, 1)
#else
        if let cgImage = image.cgImage {
            return max(cgImage.bytesPerRow * cgImage.height, 1)
        }
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(width * height * 4, 1)
#endif
    }

    private static func memoryCostLimit(
        for decodedDescriptorCapacity: Int
    ) -> Int {
        max(
            defaultMemoryCostLimit,
            max(decodedDescriptorCapacity, 1) * memoryCostLimitPerDescriptor
        )
    }

#if os(macOS)
    private static var macMemoryCostLimit: Int {
        let physicalMemoryLimit = min(
            ProcessInfo.processInfo.physicalMemory / 8,
            UInt64(1024 * 1024 * 1024)
        )
        return max(defaultMemoryCostLimit, Int(physicalMemoryLimit))
    }
#endif

#if os(iOS)
    private static var thumbnailMemoryCostLimit: Int {
        Int(min(
            max(
                ProcessInfo.processInfo.physicalMemory / 16,
                minimumThumbnailMemoryCostLimit
            ),
            maximumThumbnailMemoryCostLimit
        ))
    }

    private static var mediaFirstMemoryCostLimit: Int {
        let boundedLimit = min(
            max(
                ProcessInfo.processInfo.physicalMemory / 4,
                minimumMediaFirstMemoryCostLimit
            ),
            maximumMediaFirstMemoryCostLimit
        )
        return Int(boundedLimit)
    }
#endif
}
