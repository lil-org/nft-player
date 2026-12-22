import Foundation

@MainActor
final class DownloadableMediaDemand {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor
    typealias Variant = DownloadableMediaImageDecodeVariant
    typealias FileRequest = DownloadableMediaAsyncRequest<URL?>

    struct ImageRequest {
        let variant: Variant
        let policy: DownloadableMediaImagePolicy
        let onPreview: DownloadableMediaCache.PreviewHandler?
        let result: DownloadableMediaAsyncRequest<DownloadableMediaImageEntry?>
    }

    struct Asset {
        let descriptor: Descriptor
        var images = [UUID: ImageRequest]()
        var files = [UUID: FileRequest]()
        var leases = 0
        var needsCorruptFileRemoval = false
        var downloading = false
        var decoding = false

        func isPending(_ id: UUID) -> Bool {
            images[id]?.result.isCancelled == false || files[id]?.isCancelled == false
        }

        var hasConsumers: Bool { leases > 0 || !images.isEmpty || !files.isEmpty }
        var needsImageDownload: Bool {
            images.values.contains { $0.policy != .localOnly && !$0.result.isCancelled }
        }
        var needsDownload: Bool { leases > 0 || !files.isEmpty || needsImageDownload }
    }

    private let eviction: DownloadableMediaEviction
    private(set) var assets = [String: Asset]()

    init(eviction: DownloadableMediaEviction) {
        self.eviction = eviction
    }

    subscript(key: String) -> Asset? { assets[key] }

    func acquire(_ descriptor: Descriptor, key: String, _ update: (inout Asset) -> Void) {
        if assets[key] == nil { eviction.retain(descriptor) }
        update(&assets[key, default: Asset(descriptor: descriptor)])
    }

    @discardableResult
    func release<T>(_ key: String, _ update: (inout Asset) -> T) -> T? {
        guard let index = assets.index(forKey: key) else { return nil }
        let result = update(&assets.values[index])
        let asset = assets.values[index]
        if !asset.hasConsumers && !asset.downloading && !asset.decoding {
            assets.removeValue(forKey: key)
            eviction.release(asset.descriptor)
        }
        return result
    }

    @discardableResult
    func removeRequest(_ id: UUID, key: String) -> Bool {
        release(key) {
            $0.images.removeValue(forKey: id) != nil || $0.files.removeValue(forKey: id) != nil
        } == true
    }

    func releaseLease(forKey key: String) -> Bool {
        release(key) { asset in
            asset.leases -= 1
            guard asset.leases == 0, asset.needsCorruptFileRemoval else { return false }
            asset.needsCorruptFileRemoval = false
            return true
        } == true
    }

    func hasImageDemand(forKey key: String) -> Bool {
        assets[key]?.images.isEmpty == false
    }

    func hasForegroundImageDemand(forKey key: String) -> Bool {
        assets[key]?.images.values.contains {
            $0.policy == .foreground && !$0.result.isCancelled
        } == true
    }

    func requestedVariants(forKey key: String) -> Set<Variant> {
        guard let asset = assets[key] else { return [] }
        return Set(asset.images.values.compactMap { $0.result.isCancelled ? nil : $0.variant })
    }

    func detachImages(forKey key: String, satisfying variant: Variant? = nil) -> [ImageRequest] {
        release(key) { asset in
            guard let variant else {
                defer { asset.images.removeAll() }
                return Array(asset.images.values)
            }
            let matches = asset.images.filter { variant.satisfies($0.value.variant) }
            for id in matches.keys { asset.images[id] = nil }
            return Array(matches.values)
        } ?? []
    }

    func detachFiles(forKey key: String) -> [FileRequest] {
        release(key) { asset in
            defer { asset.files.removeAll() }
            return Array(asset.files.values)
        } ?? []
    }
}
