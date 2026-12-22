import UIKit

@MainActor
protocol PlayerPageMediaRendering: AnyObject {
    func clearContent()
    func displayLoadedImage(_ image: UIImage?, key: DownloadableMediaDescriptor, animated: Bool)
    func displayProvisionalImageOverLoadingWebContent(_ image: UIImage)
    func invalidateLocalWebContentLoad()
    func renderWebContent(
        _ source: ArtworkSource,
        hidesEmptyWebContent: Bool,
        onBegin: (() -> Void)?
    )
    func renderLocalWebContent(
        _ html: String,
        contentKind: DownloadableWebMediaKind,
        htmlDirectoryURL: URL,
        readAccessURL: URL,
        hidesEmptyWebContent: Bool,
        provisionalImage: UIImage?,
        onBegin: (() -> Void)?,
        onLoadSuccess: (() async -> Bool)?,
        onLoadFailure: (() async -> Void)?
    )
    func renderNativeMetalCard(
        tokenId: String,
        renderKind: NativeMetalCardRenderKind,
        provisionalImage: UIImage?,
        loadProvisionalImage: ((@escaping (UIImage?) -> Void) -> (() -> Void)?)?
    )
    func preloadWebImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void)
}

extension FullscreenTokenMediaRenderer: PlayerPageMediaRendering {}

@MainActor
final class PlayerPageMediaCoordinator: PlayerLocalMediaPresenter {
    enum Request {
        case downloadable(PlayerMediaRequest, cached: DownloadableMediaImageEntry? = nil)
        case nativeCard(
            tokenId: String,
            kind: NativeMetalCardRenderKind,
            descriptor: DownloadableMediaDescriptor?
        )
        case web(ArtworkSource, onBegin: (() -> Void)? = nil)
    }

    enum ContentMetrics: Equatable {
        case viewport
        case staticImage(CGSize)
        case nativeCard
    }

    enum ReplacementPolicy: Equatable {
        case reset
        case preserveActiveZoom
        case deferWhileZooming
    }

    struct Dependencies {
        var thumbnailDescriptor: (DownloadableMediaDescriptor) -> DownloadableMediaDescriptor?
        var cachedImage: (DownloadableMediaDescriptor) -> UIImage?
        var image: (DownloadableMediaDescriptor, DownloadableMediaImagePolicy) async -> UIImage?
        var knownLocalFileURL: (DownloadableMediaDescriptor) -> URL?
        var existingFileURL: (DownloadableMediaDescriptor) async -> URL?
        var fileVersion: (URL, DownloadableMediaDescriptor) async -> LocalMediaFileVersion
        var imageSize: (URL) async -> CGSize?
        var videoSize: (URL) async -> CGSize?
        var downloadedSourceURL: (DownloadableMediaDescriptor) async -> URL
        var renderDocument: (URL, String) async -> DownloadableTokenHTMLDocument?
        var htmlDirectoryURL: URL
        var readAccessURL: URL
        var cache: DownloadableMediaCache = .shared

        static func live(cache: DownloadableMediaCache = .shared) -> Self {
            Self(
                thumbnailDescriptor: {
                    MobileCollectionCatalog.collectionBrowseThumbnailDescriptor(for: $0)
                },
                cachedImage: { cache.cachedDecodedImage(for: $0) },
                image: { await cache.image(for: $0, policy: $1) },
                knownLocalFileURL: { cache.knownLocalFileURL(for: $0) },
                existingFileURL: { await cache.existingFileURL(for: $0) },
                fileVersion: { await LocalMediaFileVersion.load(fileURL: $0, descriptor: $1) },
                imageSize: { await PlayerMediaMetadata.imageSize(at: $0, allowSVGFallback: false) },
                videoSize: { await DownloadableMediaVideoLayout.displaySize(at: $0) },
                downloadedSourceURL: { await cache.downloadedSourceURL(for: $0) },
                renderDocument: {
                    await DownloadableTokenHTML.renderDocument(
                        at: $0,
                        baseURL: $1,
                        includesViewportSizeInDocument: false
                    )
                },
                htmlDirectoryURL: cache.webViewHTMLDirectoryURL,
                readAccessURL: cache.webViewReadAccessURL,
                cache: cache
            )
        }
    }

    private let localMedia: PlayerLocalMedia
    private let renderer: any PlayerPageMediaRendering
    private let dependencies: Dependencies
    private let notificationCenter: NotificationCenter
    private let onContentMetrics: (ContentMetrics, ReplacementPolicy) -> Void
    private let hasActiveZoomTransform: () -> Bool
    private var imageTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var mediaObserver: NSObjectProtocol?
    private var displayedWidth: CGFloat = 0
    private var staticImageRecovery: PlayerStaticImageRecovery?

    init(
        renderer: any PlayerPageMediaRendering,
        dependencies: Dependencies = .live(),
        notificationCenter: NotificationCenter? = nil,
        onContentMetrics: @escaping (ContentMetrics, ReplacementPolicy) -> Void,
        hasActiveZoomTransform: @escaping () -> Bool
    ) {
        self.renderer = renderer
        self.dependencies = dependencies
        self.notificationCenter = notificationCenter ?? dependencies.cache.notificationCenter
        self.onContentMetrics = onContentMetrics
        self.hasActiveZoomTransform = hasActiveZoomTransform
        localMedia = PlayerLocalMedia(sources: .init(
            knownFile: dependencies.knownLocalFileURL,
            fileVersion: dependencies.fileVersion,
            videoSize: dependencies.videoSize,
            downloadedSourceURL: dependencies.downloadedSourceURL,
            renderDocument: dependencies.renderDocument
        ))
        localMedia.presenter = self
    }

    isolated deinit {
        cancelPresentation()
    }

    private func cancelPresentation() {
        imageTask?.cancel()
        imageTask = nil
        staticImageRecovery?.cancel()
        staticImageRecovery = nil
        displayedWidth = 0
        cancelThumbnailLoad()
        localMedia.reset()
        imageSizeTask?.cancel()
        imageSizeTask = nil
        existingAnimatedMediaFileTask?.cancel()
        existingAnimatedMediaFileTask = nil
        checkedAnimatedMediaFileDescriptor = nil
        removeMediaObserver()
        animatedRenderContext = nil
        provisionalAnimatedMediaImage = nil
        failedAnimatedLocalContentVersion = nil
    }

    func render(_ request: Request) {
        cancelPresentation()
        switch request {
        case let .downloadable(media, cached):
            if media.descriptor.isStaticImage {
                renderImage(media, cached: cached ?? cachedPlaybackImage(for: media.descriptor))
            } else {
                renderDownloadableWebMedia(media)
            }
        case let .nativeCard(tokenId, kind, descriptor):
            renderNativeMetalCard(tokenId: tokenId, renderKind: kind, descriptor: descriptor)
        case let .web(source, onBegin):
            renderer.renderWebContent(source, hidesEmptyWebContent: false, onBegin: onBegin)
        }
    }

    func cachedPlaybackImage(for descriptor: DownloadableMediaDescriptor) -> DownloadableMediaImageEntry? {
        dependencies.cache.sharpestCachedDecodedImageEntry(for: descriptor)
    }

    func clear() {
        cancelPresentation()
        renderer.clearContent()
    }

    private func publishContentMetrics(
        _ metrics: ContentMetrics,
        policy: ReplacementPolicy = .reset
    ) {
        onContentMetrics(metrics, policy)
    }

    private struct AnimatedRenderContext: Equatable {
        let id = UUID()
        let request: PlayerMediaRequest
        var mediaKind: DownloadableWebMediaKind { request.mediaKind }

        var descriptor: DownloadableMediaDescriptor { request.descriptor }
    }

    typealias LocalMediaFileVersion = PlayerMediaMetadata.FileVersion

    private var animatedRenderContext: AnimatedRenderContext?
    private var failedAnimatedLocalContentVersion: LocalMediaFileVersion?
    private var provisionalAnimatedMediaImage: UIImage?
    private var imageSizeTask: Task<Void, Never>?
    private var existingAnimatedMediaFileTask: Task<Void, Never>?
    private var checkedAnimatedMediaFileDescriptor: DownloadableMediaDescriptor?

    private func standardThumbnailDescriptor(
        matching descriptor: DownloadableMediaDescriptor
    ) -> DownloadableMediaDescriptor? {
        let thumbnailDescriptor = dependencies.thumbnailDescriptor(descriptor)
        return thumbnailDescriptor == descriptor ? nil : thumbnailDescriptor
    }

    private func renderImage(_ request: PlayerMediaRequest, cached: DownloadableMediaImageEntry?) {
        let descriptor = request.descriptor
        if let cached, cached.variant == .full {
            showImage(cached.image, for: descriptor, original: true)
            return
        }
        let dependencies = self.dependencies
        let thumbnail = standardThumbnailDescriptor(matching: descriptor)
        let alternatives = thumbnail.map {
            CollectionCatalog.collectionBrowseImageSources(for: $0).descriptorsByDescendingQuality
        } ?? []
        let preview = bestPreview(cached?.image, alternatives: alternatives)
        if let preview {
            showImage(preview, for: descriptor)
        } else {
            renderer.displayLoadedImage(nil, key: descriptor, animated: false)
        }

        mediaObserver = notificationCenter.addObserver(
            forName: .downloadableMediaCacheDecodedImageDidBecomeAvailable, object: nil, queue: .main
        ) { [weak self] notification in
            guard let change = notification.object as? DownloadableMediaCacheDecodedImageAvailability,
                  change.collectionId == descriptor.collectionId,
                  change.tokenIndex == descriptor.tokenIndex else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let entry = self.cachedPlaybackImage(for: descriptor)
                guard entry?.variant != .full,
                      let image = self.bestPreview(entry?.image, alternatives: alternatives) else { return }
                self.showImage(image, for: descriptor)
            }
        }

        imageTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let image = await dependencies.image(descriptor, .foreground)
            guard !Task.isCancelled else { return }
            if let image {
                self?.showImage(image, for: descriptor, original: true)
                return
            }
            let recovery = PlayerStaticImageRecovery(cache: dependencies.cache)
            self?.staticImageRecovery = recovery
            recovery.start(for: descriptor) { [weak self] image in
                self?.showImage(image, for: descriptor, original: true)
            }
            let pending = self?.thumbnailTask
            await pending?.value
            guard !Task.isCancelled, let self, displayedWidth == 0 else { return }
            removeMediaObserver()
            renderFallback(request.fallbackHTML)
        }

        guard let thumbnail, dependencies.cachedImage(thumbnail) == nil else { return }
        let policy: DownloadableMediaImagePolicy = preview == nil ? .preservingPrefetch : .localOnly
        thumbnailTask = Task { [weak self] in
            guard !Task.isCancelled, let image = await dependencies.image(thumbnail, policy),
                  !Task.isCancelled else { return }
            self?.showImage(image, for: descriptor)
        }
    }

    private func bestPreview(_ image: UIImage?, alternatives: [DownloadableMediaDescriptor]) -> UIImage? {
        var best = image
        for descriptor in alternatives {
            guard let next = cachedPlaybackImage(for: descriptor)?.image else { continue }
            if let best, best.size.width * best.scale >= next.size.width * next.scale { continue }
            best = next
        }
        return best
    }

    private func showImage(_ image: UIImage, for descriptor: DownloadableMediaDescriptor, original: Bool = false) {
        let width = image.size.width * image.scale
        guard original || width > displayedWidth else { return }
        let replacing = displayedWidth > 0 || staticImageRecovery != nil
        let preserveZoom = replacing || imageTask != nil
        if original { cancelPresentation() }
        displayedWidth = width
        renderer.displayLoadedImage(image, key: descriptor, animated: original && replacing && !hasActiveZoomTransform())
        publishContentMetrics(.staticImage(image.size), policy: preserveZoom ? .preserveActiveZoom : .reset)
    }

    private func renderNativeMetalCard(
        tokenId: String,
        renderKind: NativeMetalCardRenderKind,
        descriptor: DownloadableMediaDescriptor?
    ) {
        let dependencies = self.dependencies
        publishContentMetrics(.nativeCard)
        let thumbnailDescriptor = descriptor.flatMap(standardThumbnailDescriptor(matching:))
        let cached = thumbnailDescriptor.flatMap(cachedPlaybackImage(for:))
        let loadProvisionalImage: ((@escaping (UIImage?) -> Void) -> (() -> Void)?)? = {
            guard let thumbnailDescriptor, cached?.variant != .full else { return nil }
            let policy: DownloadableMediaImagePolicy = cached == nil ? .preservingPrefetch : .localOnly
            return { completion in
                let task = Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    let image = await dependencies.image(thumbnailDescriptor, policy)
                    guard !Task.isCancelled else { return }
                    completion(image)
                }
                return { task.cancel() }
            }
        }()

        renderer.renderNativeMetalCard(
            tokenId: tokenId,
            renderKind: renderKind,
            provisionalImage: cached?.image,
            loadProvisionalImage: loadProvisionalImage
        )
    }

    private func renderFallback(_ html: String) {
        publishContentMetrics(.viewport)
        renderer.renderWebContent(.html(html), hidesEmptyWebContent: false, onBegin: nil)
    }

    private func renderDownloadableWebMedia(_ request: PlayerMediaRequest) {
        let descriptor = request.descriptor
        let thumbnailDescriptor = standardThumbnailDescriptor(matching: descriptor)
        let fullThumbnail = thumbnailDescriptor.flatMap(dependencies.cachedImage)
        let provisionalImage = fullThumbnail ?? thumbnailDescriptor.flatMap {
            cachedPlaybackImage(for: $0)?.image
        }
        if let provisionalImage {
            publishContentMetrics(.staticImage(provisionalImage.size))
        } else {
            publishContentMetrics(.viewport)
        }
        let context = AnimatedRenderContext(request: request)
        animatedRenderContext = context
        provisionalAnimatedMediaImage = provisionalImage
        mediaObserver = notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: .main
        ) { [weak self, cache = dependencies.cache] notification in
            let changes = request.changes(in: notification, cache: cache)
            guard changes.current || changes.adjacent else { return }
            MainActor.assumeIsolated {
                guard let self, self.animatedRenderContext == context else { return }
                if changes.current {
                    self.localMedia.cancelPreparation()
                    self.renderAvailableAnimatedLocalContent()
                }
                if changes.adjacent { self.localMedia.refreshPreload(request.adjacentImage) }
            }
        }
        if fullThumbnail == nil, let thumbnailDescriptor {
            loadProvisionalAnimatedMediaImage(
                thumbnailDescriptor,
                context: context
            )
        }
        renderAvailableAnimatedLocalContent()
    }

    private func loadProvisionalAnimatedMediaImage(
        _ thumbnailDescriptor: DownloadableMediaDescriptor,
        context: AnimatedRenderContext
    ) {
        let dependencies = self.dependencies
        thumbnailTask = Task { @MainActor [weak self] in
            let image = await dependencies.image(thumbnailDescriptor, .preservingPrefetch)
            guard !Task.isCancelled,
                  let self,
                  self.animatedRenderContext == context else {
                return
            }

            self.thumbnailTask = nil
            guard let image,
                  !self.localMedia.isDisplayed else {
                return
            }

            self.provisionalAnimatedMediaImage = image
            if dependencies.knownLocalFileURL(context.descriptor) == nil {
                self.publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom)
                self.renderer.displayLoadedImage(image, key: context.descriptor, animated: false)
            } else {
                self.renderer.displayProvisionalImageOverLoadingWebContent(image)
            }
        }
    }

    private func renderAvailableAnimatedLocalContent() {
        guard let context = animatedRenderContext else { return }
        guard let fileURL = dependencies.knownLocalFileURL(context.descriptor) else {
            resolveExistingAnimatedMediaFileIfNeeded(for: context)
            localMedia.reset()
            failedAnimatedLocalContentVersion = nil
            if let provisionalAnimatedMediaImage {
                publishContentMetrics(.staticImage(provisionalAnimatedMediaImage.size))
            }
            displayProvisionalAnimatedMediaImageOrClearContent(for: context)
            return
        }

        localMedia.prepare(context.descriptor, at: fileURL)
    }

    func localMediaDidChange() {
        failedAnimatedLocalContentVersion = nil
        renderer.invalidateLocalWebContentLoad()
        renderAvailableAnimatedLocalContent()
    }

    func preloadLocalImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void) {
        renderer.preloadWebImage(version, completion: completion)
    }

    func presentLocalMedia(_ load: PlayerLocalMedia.Load) {
        guard let context = animatedRenderContext, failedAnimatedLocalContentVersion != load.version else {
            localMedia.reset()
            return
        }
        failedAnimatedLocalContentVersion = nil
        let fileURL = load.version.fileURL
        let html: String
        switch context.mediaKind {
        case .image:
            loadImageSizeIfNeeded(for: load)
            html = load.imageHTML
        case .video:
            localMedia.loadVideoSize(load)
            html = DownloadableTokenHTML.createVideoHTML(videoURL: fileURL.absoluteString)
        case .htmlDocument:
            displayProvisionalAnimatedMediaImageOrClearContent(for: context)
            localMedia.renderDocument(load) { [weak self] document in
                guard let self else { return }
                guard let document else {
                    handleAnimatedLocalContentFailure(context, localContentVersion: load.version)
                    return
                }
                if let size = document.viewportSize {
                    publishContentMetrics(.staticImage(size), policy: .preserveActiveZoom)
                } else {
                    publishContentMetrics(.viewport)
                }
                renderAnimatedLocalWebContent(document.html, context: context, load: load)
            }
            return
        }
        renderAnimatedLocalWebContent(html, context: context, load: load)
    }

    private func resolveExistingAnimatedMediaFileIfNeeded(
        for context: AnimatedRenderContext
    ) {
        guard existingAnimatedMediaFileTask == nil,
              checkedAnimatedMediaFileDescriptor != context.descriptor else {
            return
        }

        checkedAnimatedMediaFileDescriptor = context.descriptor
        let dependencies = self.dependencies
        existingAnimatedMediaFileTask = Task { @MainActor [weak self] in
            let fileURL = await dependencies.existingFileURL(context.descriptor)
            guard !Task.isCancelled,
                  let self,
                  self.animatedRenderContext == context else {
                return
            }
            self.existingAnimatedMediaFileTask = nil
            guard fileURL != nil else { return }
            self.renderAvailableAnimatedLocalContent()
        }
    }

    private func renderAnimatedLocalWebContent(
        _ html: String,
        context: AnimatedRenderContext,
        load: PlayerLocalMedia.Load
    ) {
        renderer.renderLocalWebContent(
            html,
            contentKind: context.mediaKind,
            htmlDirectoryURL: dependencies.htmlDirectoryURL,
            readAccessURL: context.mediaKind == .htmlDocument ? dependencies.htmlDirectoryURL : dependencies.readAccessURL,
            hidesEmptyWebContent: false,
            provisionalImage: provisionalAnimatedMediaImage,
            onBegin: nil,
            onLoadSuccess: { [weak self] in
                guard let self, await self.localMedia.didPresent(load) else { return false }
                self.cancelThumbnailLoad()
                self.provisionalAnimatedMediaImage = nil
                self.localMedia.refreshPreload(context.request.adjacentImage)
                return true
            },
            onLoadFailure: { [weak self] in
                guard let self, await self.localMedia.validate(load) else { return }
                self.handleAnimatedLocalContentFailure(context, localContentVersion: load.version)
            }
        )
    }

    private func displayProvisionalAnimatedMediaImageOrClearContent(
        for context: AnimatedRenderContext
    ) {
        if let provisionalAnimatedMediaImage {
            renderer.displayLoadedImage(
                provisionalAnimatedMediaImage,
                key: context.descriptor, animated: false
            )
        } else {
            renderer.clearContent()
        }
    }

    private func handleAnimatedLocalContentFailure(
        _ context: AnimatedRenderContext,
        localContentVersion: LocalMediaFileVersion
    ) {
        if let provisionalAnimatedMediaImage {
            localMedia.reset()
            publishContentMetrics(.staticImage(provisionalAnimatedMediaImage.size))
            failedAnimatedLocalContentVersion = localContentVersion
            displayProvisionalAnimatedMediaImageOrClearContent(for: context)
            return
        }

        cancelPresentation()
        renderFallback(context.request.fallbackHTML)
    }

    private func loadImageSizeIfNeeded(for load: PlayerLocalMedia.Load) {
        imageSizeTask?.cancel()
        imageSizeTask = Task { [weak self, dependencies] in
            let size = await dependencies.imageSize(load.version.fileURL)
            guard !Task.isCancelled, let self, localMedia.current == load else { return }
            imageSizeTask = nil
            guard let size else { return }
            publishContentMetrics(.staticImage(size), policy: .preserveActiveZoom)
        }
    }

    func reapplyCurrentVideoMetrics() {
        localMedia.reapplyVideoSize()
    }

    func applyVideoSize(_ size: CGSize) {
        publishContentMetrics(.staticImage(size), policy: .deferWhileZooming)
    }

    private func cancelThumbnailLoad() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
    }

    private func removeMediaObserver() {
        guard let mediaObserver else { return }

        notificationCenter.removeObserver(mediaObserver)
        self.mediaObserver = nil
    }

}
