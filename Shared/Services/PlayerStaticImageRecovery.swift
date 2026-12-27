#if os(iOS) || os(macOS)
import Foundation
import PlayerMediaCache

@MainActor
final class PlayerStaticImageRecovery: NSObject {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor

    private let cache: DownloadableMediaCache
    private var descriptor: Descriptor?
    private var onReady: (@MainActor (DownloadableMediaImage) -> Void)?
    private var load: Task<Void, Never>?

    init(cache: DownloadableMediaCache = .shared) {
        self.cache = cache
    }

    isolated deinit {
        cancel()
    }

    func start(for descriptor: Descriptor, onReady: @escaping @MainActor (DownloadableMediaImage) -> Void) {
        cancel()
        self.descriptor = descriptor
        self.onReady = onReady
        cache.notificationCenter.addObserver(
            self, selector: #selector(fileAvailable(_:)),
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil
        )
        loadIfAvailable(descriptor)
    }

    func cancel() {
        cache.notificationCenter.removeObserver(self)
        descriptor = nil
        onReady = nil
        load?.cancel()
        load = nil
    }

    @objc private func fileAvailable(_ notification: Notification) {
        guard let descriptor,
              notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable,
              cache.fileAvailabilityChange(notification, affects: descriptor) else { return }
        loadIfAvailable(descriptor)
    }

    private func loadIfAvailable(_ descriptor: Descriptor) {
        guard load == nil else { return }
        if let image = cache.cachedDecodedImage(for: descriptor) {
            finish(image)
            return
        }
        guard cache.knownLocalFileURL(for: descriptor) != nil else { return }
        load = Task { [weak self, cache] in
            guard !Task.isCancelled else { return }
            let image = await cache.image(for: descriptor, policy: .preservingPrefetch)
            guard !Task.isCancelled, let self else { return }
            load = nil
            if let image { finish(image) }
        }
    }

    private func finish(_ image: DownloadableMediaImage) {
        let callback = onReady
        cancel()
        callback?(image)
    }
}
#endif
