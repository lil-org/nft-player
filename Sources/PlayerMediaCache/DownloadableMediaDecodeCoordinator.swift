import Foundation
import PlayerMedia
import os

@MainActor
protocol DownloadableMediaDecodeDelegate: AnyObject {
    var foregroundKey: DownloadableMediaKey? { get }
    func didDecodeImage(
        _ entry: DownloadableMediaImageEntry,
        for descriptor: PlayerMediaDescriptor,
        key: DownloadableMediaKey
    ) -> Bool
    func fileState(forKey key: DownloadableMediaKey) -> DownloadableMediaFileState
    func didFailToDecode(
        at location: DownloadableMediaDiskLocation,
        generation: UInt64?,
        origin: DownloadableMediaFileOrigin
    ) async
}

@MainActor
final class DownloadableMediaDecodeCoordinator {
    typealias Descriptor = PlayerMediaDescriptor
    typealias Variant = DownloadableMediaImageDecodeVariant
    typealias Request = DownloadableMediaWindowPlanner.DecodeRequest

    private struct Decode {
        let location: DownloadableMediaDiskLocation
        let variant: Variant
        let origin: DownloadableMediaFileOrigin
        let generation = DownloadableMediaImageDecodeGeneration()
    }

    private static let signposter = OSSignposter(subsystem: "org.lil.nft-player", category: "media-cache")
    private let foregroundDecoder: any DownloadableMediaImageDecoding
    private let prefetchDecoder: any DownloadableMediaImageDecoding
    private let memoryCache: DownloadableMediaMemoryCache
    private let planner: DownloadableMediaWindowPlanner
    private let diskStore: DownloadableMediaDiskStore
    private let demand: DownloadableMediaDemand
    private var windowVariants = [DownloadableMediaKey: Set<Variant>]()
    private var active = [DownloadableMediaKey: Decode]()
    private var pending = DownloadableMediaDecodeQueue()
    private var runningForegroundKey: DownloadableMediaKey?
    private var runningPrefetchKey: DownloadableMediaKey?
    weak var delegate: (any DownloadableMediaDecodeDelegate)?

    init(
        foregroundDecoder: any DownloadableMediaImageDecoding,
        prefetchDecoder: any DownloadableMediaImageDecoding,
        memoryCache: DownloadableMediaMemoryCache,
        planner: DownloadableMediaWindowPlanner,
        diskStore: DownloadableMediaDiskStore,
        demand: DownloadableMediaDemand
    ) {
        self.foregroundDecoder = foregroundDecoder
        self.prefetchDecoder = prefetchDecoder
        self.memoryCache = memoryCache
        self.planner = planner
        self.diskStore = diskStore
        self.demand = demand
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
            demand.release(decode.location.key) { $0.decoding = false }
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

    func requestImage(at location: DownloadableMediaDiskLocation, origin: DownloadableMediaFileOrigin) -> Bool {
        guard let variant = preferredVariant(forKey: location.key) else { return false }
        enqueue(location: location, variant: variant, origin: origin)
        startNextIfNeeded()
        return true
    }

    func decodeWindow(_ requests: [Request]) {
        var preferredKeys = [DownloadableMediaKey]()
        preferredKeys.reserveCapacity(requests.count)
        for request in requests {
            let location = planner.location(for: request.descriptor)
            let key = location.key
            preferredKeys.append(key)
            discardCachedVariants(forKey: key)
            guard planner.activeWindow?.decodedKeys.contains(key) == true,
                  windowVariants[key]?.contains(request.variant.normalized) == true,
                  delegate?.fileState(forKey: key) == .available else { continue }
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

    private func preferredVariant(forKey key: DownloadableMediaKey) -> Variant? {
        discardCachedVariants(forKey: key)
        for variant in demand.requestedVariants(forKey: key).sorted(by: Variant.higherPriority)
        where memoryCache.image(forKey: key, variant: variant) == nil {
            return variant
        }
        return windowVariants[key]?.min(by: Variant.higherPriority)
    }

    private func settlePendingWindowDecodeVariants(
        forKey key: DownloadableMediaKey,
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

    private func discardCachedVariants(forKey key: DownloadableMediaKey) {
        guard let variants = windowVariants[key] else { return }
        let remaining = variants.filter { memoryCache.image(forKey: key, variant: $0) == nil }
        windowVariants[key] = remaining.isEmpty ? nil : remaining
    }

    private func enqueue(location: DownloadableMediaDiskLocation, variant: Variant, origin: DownloadableMediaFileOrigin) {
        let key = location.key
        if let existing = active[key] {
            guard origin == .freshDownload, existing.origin == .cachedFile else { return }
            existing.generation.invalidate()
            pending.remove(key)
        } else {
            demand.acquire(location.descriptor, key: key) { $0.decoding = true }
        }
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
        active[key] = Decode(location: location, variant: variant.normalized, origin: origin)
        enqueueKey(key)
    }

    func demandChanged(forKey key: DownloadableMediaKey, addedForegroundDemand: Bool = false) {
        if addedForegroundDemand { pending.foregroundDemandAdded(forKey: key) }
        updatePendingDemand(forKey: key)
        reconcile(forKey: key)
        startNextIfNeeded()
    }

    func updatePendingDemand(forKey key: DownloadableMediaKey) {
        if pending.contains(key) { enqueueKey(key) }
    }

    private func enqueueKey(_ key: DownloadableMediaKey) {
        pending.enqueue(key, hasDemand: demand.hasImageDemand(forKey: key))
        promoteForeground()
    }

    private func reconcile(forKey key: DownloadableMediaKey) {
        guard let decode = active[key] else { return }
        let preferred = preferredVariant(forKey: key)
        guard preferred != decode.variant, decode.generation.invalidateIfPending() else { return }
        guard let preferred else {
            active.removeValue(forKey: key)
            pending.remove(key)
            demand.release(decode.location.key) { $0.decoding = false }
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
                hasForegroundDemand: demand.hasForegroundImageDemand(forKey:)
              ), let decode = active[key] else { return }
        let decoder = isForeground ? foregroundDecoder : prefetchDecoder
        if isForeground {
            runningForegroundKey = key
        } else {
            runningPrefetchKey = key
        }
#if DEBUG && (os(iOS) || os(macOS))
        imageDecodeCountForTesting += 1
#endif
        let interval = Self.signposter.beginInterval("Decode", id: Self.signposter.makeSignpostID())
        Task(priority: isForeground ? .userInitiated : .utility) { @MainActor [weak self] in
            guard let self else { return }
            let generation = diskStore.fileGeneration(for: decode.location.mediaURL)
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
                demand.release(decode.location.key) { $0.decoding = false }
                if let image = transfer.image {
                    let entry = DownloadableMediaImageEntry(image: image, variant: transfer.variant ?? fallback)
                    finish(decode, with: entry)
                } else {
                    await self.delegate?.didFailToDecode(at: decode.location, generation: generation, origin: decode.origin)
                }
            }
            startNextIfNeeded()
        }
    }

#if DEBUG && (os(iOS) || os(macOS))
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
