import Foundation
import ImageIO

public nonisolated struct CollectionCoverRequest: Hashable, Sendable {
    public let assetName: String
    public let pixelSide: Int

    public init?(assetName: String, targetSize: CGSize, displayScale: CGFloat) {
        guard targetSize.width > 0, targetSize.height > 0, displayScale > 0,
              let pixels = Int(exactly: ceil(max(targetSize.width, targetSize.height) * displayScale)),
              pixels > 0 else { return nil }
        self.assetName = assetName
        pixelSide = pixels
    }

    fileprivate var key: NSString { "\(pixelSide):\(assetName)" as NSString }
}

nonisolated final class CollectionCoverDecoder: @unchecked Sendable {
    typealias Decode = @Sendable (Data, Int) -> CGImage?

    private let images = NSCache<NSString, CGImage>()
    private let decode: Decode

    init(memoryCostLimit: Int = 64 * 1024 * 1024, decode: @escaping Decode = CollectionCoverDecoder.thumbnail) {
        self.decode = decode
        images.countLimit = 320
        images.totalCostLimit = memoryCostLimit
    }

    func cachedImage(for request: CollectionCoverRequest) -> CGImage? {
        images.object(forKey: request.key)
    }

    func image(for request: CollectionCoverRequest, data: Data) -> CGImage? {
        guard let image = decode(data, request.pixelSide) else { return nil }
        let cost = image.bytesPerRow * image.height
        if cost <= images.totalCostLimit {
            images.setObject(image, forKey: request.key, cost: cost)
        }
        return image
    }

    static func thumbnail(_ data: Data, pixelSide: Int) -> CGImage? {
        autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceGetCount(source) > 0,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
                  let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
                  width > 0, height > 0 else { return nil }
            let shortEdge = min(width, height)
            let longEdge = max(width, height)
            let target = min(CGFloat(pixelSide), shortEdge)

            func thumbnail(forShortEdge side: CGFloat) -> CGImage? {
                let limit = Int(ceil(longEdge * side / shortEdge))
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: limit
                ] as CFDictionary)
            }

            guard let image = thumbnail(forShortEdge: target) else { return nil }
            if target < shortEdge, min(image.width, image.height) < pixelSide {
                return thumbnail(forShortEdge: target + 1) ?? image
            }
            return image
        }
    }
}

@MainActor
public final class CollectionCoverImageCache {
    public static let shared = CollectionCoverImageCache()

    private let cache: PersistentCollectionCoverCache
    private let waitForResize: @MainActor () async throws -> Void
    private var prefetchTasks = [CollectionCoverRequest: (id: UUID, task: Task<Void, Never>)]()

    public init(
        cache: PersistentCollectionCoverCache = .shared,
        waitForResize: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(100))
        }
    ) {
        self.cache = cache
        self.waitForResize = waitForResize
    }

    public func cachedImage(for request: CollectionCoverRequest) -> CGImage? {
        cache.decoder.cachedImage(for: request)
    }

    public func image(
        for request: CollectionCoverRequest,
        replacing displayed: CollectionCoverRequest? = nil,
        priority: PersistentCollectionCoverCache.Priority = .visible
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let image = cachedImage(for: request) { return image }
        if let displayed, displayed.assetName == request.assetName, displayed.pixelSide != request.pixelSide {
            do { try await waitForResize() }
            catch { return nil }
        }

        return await loadImageWithRecovery {
            try await cache.imageForDisplay(for: request, priority: priority)
        }
    }

    public func loadImageWithRecovery(_ load: () async throws -> CGImage?) async -> CGImage? {
        while !Task.isCancelled {
            do { return try await load() }
            catch { guard cache.shouldRetryAfterRecovery(error) else { return nil } }
        }
        return nil
    }

    public func prefetch(assetNames: [String], targetSize: CGSize, displayScale: CGFloat) {
        for name in assetNames {
            guard let request = CollectionCoverRequest(assetName: name, targetSize: targetSize, displayScale: displayScale),
                  cachedImage(for: request) == nil, prefetchTasks[request] == nil else { continue }
            let id = UUID()
            let task = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                _ = await image(for: request, priority: .prefetch)
                if prefetchTasks[request]?.id == id { prefetchTasks.removeValue(forKey: request) }
            }
            prefetchTasks[request] = (id, task)
        }
    }

    public func cancelPrefetch(assetNames: [String], targetSize: CGSize, displayScale: CGFloat) {
        for name in assetNames {
            guard let request = CollectionCoverRequest(assetName: name, targetSize: targetSize, displayScale: displayScale) else { continue }
            prefetchTasks.removeValue(forKey: request)?.task.cancel()
        }
    }
}
