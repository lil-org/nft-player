import Foundation
import os

@MainActor
protocol DownloadableMediaDecodeDelegate: AnyObject {
    var foregroundKey: String? { get }
    func hasImageDemand(forKey key: String) -> Bool
    func hasForegroundImageDemand(forKey key: String) -> Bool
    func requestedVariants(forKey key: String) -> Set<DownloadableMediaImageDecodeVariant>
    func didDecodeImage(
        _ entry: DownloadableMediaImageEntry,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String
    ) -> Bool
    func didFailToDecode(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String,
        origin: DownloadableMediaDecodeCoordinator.Origin
    ) async
}

@MainActor
final class DownloadableMediaDecodeCoordinator {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor
    typealias Variant = DownloadableMediaImageDecodeVariant
    typealias Request = DownloadableMediaWindowPlanner.DecodeRequest

    enum Origin {
        case cachedFile
        case freshDownload
    }

    private struct Decode {
        let location: DownloadableMediaDiskLocation
        let variant: Variant
        let origin: Origin
        let generation = DownloadableMediaImageDecodeGeneration()
    }

    private static let signposter = OSSignposter(subsystem: "org.lil.nft-player", category: "media-cache")
    private let foregroundDecoder: any DownloadableMediaImageDecoding
    private let prefetchDecoder: any DownloadableMediaImageDecoding
    private let memoryCache: DownloadableMediaMemoryCache
    private let planner: DownloadableMediaWindowPlanner
    private let diskStore: DownloadableMediaDiskStore
    private let eviction: DownloadableMediaEviction
    private var windowVariants = [String: Set<Variant>]()
    private var active = [String: Decode]()
    private var pending = DownloadableMediaDecodeQueue()
    private var runningForegroundKey: String?
    private var runningPrefetchKey: String?
    weak var delegate: (any DownloadableMediaDecodeDelegate)?

    init(
        foregroundDecoder: any DownloadableMediaImageDecoding,
        prefetchDecoder: any DownloadableMediaImageDecoding,
        memoryCache: DownloadableMediaMemoryCache,
        planner: DownloadableMediaWindowPlanner,
        diskStore: DownloadableMediaDiskStore,
        eviction: DownloadableMediaEviction
    ) {
        self.foregroundDecoder = foregroundDecoder
        self.prefetchDecoder = prefetchDecoder
        self.memoryCache = memoryCache
        self.planner = planner
        self.diskStore = diskStore
        self.eviction = eviction
    }

    func setWindow(_ requests: [Request]) {
        windowVariants.removeAll(keepingCapacity: !requests.isEmpty)
        for request in requests {
            let key = planner.key(for: request.descriptor)
            let variant = request.variant.normalized
            if memoryCache.image(forKey: key, variant: variant) == nil {
                windowVariants[key, default: []].insert(variant)
            }
        }
        for key in Array(active.keys) {
            reconcile(forKey: key)
        }
    }

    func clearWindow() {
        setWindow([])
    }

    func invalidateAll() {
        for decode in active.values {
            decode.generation.invalidate()
            eviction.release(decode.location.descriptor)
        }
        windowVariants.removeAll()
        active.removeAll()
        pending = DownloadableMediaDecodeQueue()
    }

    func requestCachedImage(at location: DownloadableMediaDiskLocation, variant: Variant) {
        if active[location.key] != nil {
            demandChanged(forKey: location.key)
            return
        }
        enqueue(
            location: location,
            variant: preferredVariant(forKey: location.key) ?? variant,
            origin: .cachedFile
        )
        startNextIfNeeded()
    }

    func requestDownloadedImage(at location: DownloadableMediaDiskLocation) -> Bool {
        guard let variant = preferredVariant(forKey: location.key) else { return false }
        enqueue(location: location, variant: variant, origin: .freshDownload)
        startNextIfNeeded()
        return true
    }

    func decodeWindow(_ requests: [Request], availability: DownloadableMediaFileAvailability) {
        var preferredKeys = [String]()
        preferredKeys.reserveCapacity(requests.count)
        for request in requests {
            let location = planner.location(for: request.descriptor)
            let key = location.key
            preferredKeys.append(key)
            discardCachedVariants(forKey: key)
            guard planner.activeWindow?.decodedKeys.contains(key) == true,
                  windowVariants[key]?.contains(request.variant.normalized) == true,
                  availability.hasFile(forKey: key) == true else { continue }
            if active[key] != nil {
                reconcile(forKey: key)
            } else {
                enqueue(
                    location: location,
                    variant: preferredVariant(forKey: key) ?? request.variant,
                    origin: .cachedFile
                )
            }
        }
        pending.prioritize(preferredKeys)
        promoteForeground()
        startNextIfNeeded()
    }

    private func preferredVariant(forKey key: String) -> Variant? {
        discardCachedVariants(forKey: key)
        if let requested = delegate?.requestedVariants(forKey: key) {
            for variant in requested.sorted(by: Variant.higherPriority)
            where memoryCache.image(forKey: key, variant: variant) == nil {
                return variant
            }
        }
        return windowVariants[key]?.min(by: Variant.higherPriority)
    }

    private func settlePendingWindowDecodeVariants(
        forKey key: String,
        attemptedVariant: Variant,
        cachedVariant: Variant?
    ) {
        guard var variants = windowVariants[key] else { return }
        variants.remove(attemptedVariant.normalized)
        if let cachedVariant {
            variants = variants.filter { !cachedVariant.satisfies($0) }
        }
        windowVariants[key] = variants.isEmpty ? nil : variants
    }

    private func discardCachedVariants(forKey key: String) {
        guard let variants = windowVariants[key] else { return }
        let remaining = variants.filter { memoryCache.image(forKey: key, variant: $0) == nil }
        windowVariants[key] = remaining.isEmpty ? nil : remaining
    }

    private func enqueue(location: DownloadableMediaDiskLocation, variant: Variant, origin: Origin) {
        let key = location.key
        if let existing = active[key] {
            guard origin == .freshDownload, existing.origin == .cachedFile else { return }
            existing.generation.invalidate()
            pending.remove(key)
        } else {
            eviction.retain(location.descriptor)
        }
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
        active[key] = Decode(location: location, variant: variant.normalized, origin: origin)
        enqueueKey(key)
    }

    func demandChanged(forKey key: String, addedForegroundDemand: Bool = false) {
        if addedForegroundDemand { pending.foregroundDemandAdded(forKey: key) }
        updatePendingDemand(forKey: key)
        reconcile(forKey: key)
        startNextIfNeeded()
    }

    func updatePendingDemand(forKey key: String) {
        if pending.contains(key) { enqueueKey(key) }
    }

    private func enqueueKey(_ key: String) {
        pending.enqueue(key, hasDemand: delegate?.hasImageDemand(forKey: key) == true)
        promoteForeground()
    }

    private func reconcile(forKey key: String) {
        guard let decode = active[key] else { return }
        let preferred = preferredVariant(forKey: key)
        guard preferred != decode.variant, decode.generation.invalidateIfPending() else { return }
        guard let preferred else {
            active.removeValue(forKey: key)
            pending.remove(key)
            eviction.release(decode.location.descriptor)
            return
        }
        active[key] = Decode(
            location: decode.location,
            variant: preferred,
            origin: decode.origin
        )
        if !pending.contains(key) { enqueueKey(key) }
    }

    func promoteForeground() {
        guard let key = delegate?.foregroundKey,
              planner.activeWindow?.decodedKeys.contains(key) == true else { return }
        pending.promote(key)
    }

    private func finish(_ decode: Decode, with entry: DownloadableMediaImageEntry) {
        let location = decode.location
        let cached = delegate?.didDecodeImage(entry, for: location.descriptor, key: location.key) == true
        settlePendingWindowDecodeVariants(
            forKey: location.key, attemptedVariant: decode.variant, cachedVariant: cached ? entry.variant : nil
        )
        if let variant = preferredVariant(forKey: location.key) {
            enqueue(location: location, variant: variant, origin: .cachedFile)
        }
    }

    private func startNextIfNeeded() {
        guard runningForegroundKey == nil, let delegate,
              let (key, isForeground) = pending.popNext(
                foregroundKey: delegate.foregroundKey,
                runningPrefetchKey: runningPrefetchKey,
                hasForegroundDemand: delegate.hasForegroundImageDemand(forKey:)
              ), let decode = active[key] else { return }
        let decoder = isForeground ? foregroundDecoder : prefetchDecoder
        if isForeground {
            runningForegroundKey = key
        } else {
            runningPrefetchKey = key
        }
#if DEBUG && os(iOS)
        imageDecodeCountForTesting += 1
#endif
        let interval = Self.signposter.beginInterval("Decode", id: Self.signposter.makeSignpostID())
        Task(priority: isForeground ? .userInitiated : .utility) { @MainActor [weak self] in
            guard let self else { return }
            let transfer: DownloadableMediaDecodedImageTransfer?
            let fallback: Variant
            if let variantDecoder = decoder as? any DownloadableMediaVariantImageDecoding {
                fallback = decode.variant
                transfer = await variantDecoder.decode(
                    at: decode.location.mediaURL,
                    variant: decode.variant,
                    generation: decode.generation
                )
            } else {
                fallback = .full
                transfer = await decoder.decode(at: decode.location.mediaURL, generation: decode.generation)
            }
            Self.signposter.endInterval("Decode", interval)
            if isForeground {
                runningForegroundKey = nil
            } else {
                runningPrefetchKey = nil
            }
            if let transfer, active[key]?.generation === decode.generation {
                active.removeValue(forKey: key)
                eviction.release(decode.location.descriptor)
                if let image = transfer.image {
                    let entry = DownloadableMediaImageEntry(image: image, variant: transfer.variant ?? fallback)
                    finish(decode, with: entry)
                } else {
                    await self.delegate?.didFailToDecode(decode.location.descriptor, key: key, origin: decode.origin)
                }
            }
            startNextIfNeeded()
        }
    }

#if DEBUG && os(iOS)
    private(set) var imageDecodeCountForTesting = 0

    func hasActiveImageDecodeForTesting(for descriptor: Descriptor) -> Bool {
        let key = planner.key(for: descriptor)
        return active[key] != nil || runningForegroundKey == key || runningPrefetchKey == key || pending.contains(key)
    }

    func hasPendingWindowDecodeVariantForTesting(for descriptor: Descriptor, variant: Variant) -> Bool {
        windowVariants[planner.key(for: descriptor)]?.contains(variant.normalized) == true
    }
#endif
}
