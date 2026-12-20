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
    func preloadWebImage(_ imageURL: URL, completion: ((Bool) -> Void)?)
}

extension FullscreenTokenMediaRenderer: PlayerPageMediaRendering {}

@MainActor
final class PlayerPageMediaCoordinator {
    enum Request {
        case image(DownloadableMediaDescriptor, cached: DownloadableMediaImageEntry? = nil)
        case downloadableWebMedia(
            DownloadableMediaDescriptor,
            adjacentDescriptor: DownloadableMediaDescriptor?,
            kind: DownloadableWebMediaKind
        )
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
        cancelVideoSizeLoad()
        cancelLocalMediaMetadataTasks()
        removeMediaObserver()
        animatedRenderContext = nil
        provisionalAnimatedMediaImage = nil
        failedAnimatedLocalContentVersion = nil
        clearAnimatedImageURLState()
    }

    func render(_ request: Request) {
        cancelPresentation()
        switch request {
        case let .image(descriptor, cached):
            renderImage(descriptor, cached: cached ?? cachedPlaybackImage(for: descriptor))
        case let .downloadableWebMedia(descriptor, adjacentDescriptor, kind):
            renderDownloadableWebMedia(
                descriptor,
                adjacentDescriptor: adjacentDescriptor,
                mediaKind: kind
            )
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
        let descriptor: DownloadableMediaDescriptor
        let adjacentDescriptor: DownloadableMediaDescriptor?
        let mediaKind: DownloadableWebMediaKind
    }

    nonisolated private struct LocalMediaFileIdentity: Equatable, Hashable, Sendable {
        let descriptor: DownloadableMediaDescriptor
        let fileURL: URL
    }

    typealias LocalMediaFileVersion = PlayerMediaMetadata.FileVersion

    private struct VideoSizeLoad {
        let request: LocalMediaFileVersion
        let task: Task<Void, Never>
    }

    private struct LocalMediaFileVersionLoad {
        let identity: LocalMediaFileIdentity
        let task: Task<Void, Never>
    }

    private var animatedRenderContext: AnimatedRenderContext?
    private var pendingAnimatedImageURL: URL?
    private var renderedAnimatedImageURL: URL?
    private var renderedAnimatedNextImageURL: URL?
    private var pendingAnimatedNextImageURL: URL?
    private var failedAnimatedLocalContentVersion: LocalMediaFileVersion?
    private var activeAnimatedLocalContentVersion: LocalMediaFileVersion?
    private var provisionalAnimatedMediaImage: UIImage?
    private var videoSizeLoad: VideoSizeLoad?
    private var localMediaFileVersionLoad: LocalMediaFileVersionLoad?
    private var htmlDocumentRenderTask: Task<Void, Never>?
    private var imageSizeTask: Task<Void, Never>?
    private var existingAnimatedMediaFileTask: Task<Void, Never>?
    private var checkedAnimatedMediaFileDescriptor: DownloadableMediaDescriptor?
    private var cachedVideoSizes = PlayerMediaMetadata.VideoSizeCache()

    private func standardThumbnailDescriptor(
        matching descriptor: DownloadableMediaDescriptor
    ) -> DownloadableMediaDescriptor? {
        let thumbnailDescriptor = dependencies.thumbnailDescriptor(descriptor)
        return thumbnailDescriptor == descriptor ? nil : thumbnailDescriptor
    }

    private func renderImage(
        _ descriptor: DownloadableMediaDescriptor,
        cached: DownloadableMediaImageEntry?
    ) {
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
            renderFallback(descriptor)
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

    private func renderFallback(_ descriptor: DownloadableMediaDescriptor) {
        publishContentMetrics(.viewport)
        renderer.renderWebContent(.html(descriptor.fallbackHTML), hidesEmptyWebContent: false, onBegin: nil)
    }

    private func renderDownloadableWebMedia(
        _ descriptor: DownloadableMediaDescriptor,
        adjacentDescriptor: DownloadableMediaDescriptor? = nil,
        mediaKind: DownloadableWebMediaKind
    ) {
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
        let context = AnimatedRenderContext(
            descriptor: descriptor,
            adjacentDescriptor: adjacentDescriptor,
            mediaKind: mediaKind
        )
        animatedRenderContext = context
        provisionalAnimatedMediaImage = provisionalImage
        mediaObserver = notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: .main
        ) { [weak self, cache = dependencies.cache] notification in
            guard cache.fileAvailabilityChange(notification, affects: descriptor, or: adjacentDescriptor) else { return }
            MainActor.assumeIsolated {
                guard self?.animatedRenderContext == context else { return }
                self?.renderAvailableAnimatedLocalContent()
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
                  self.renderedAnimatedImageURL == nil else {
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

        let dependencies = self.dependencies
        guard let localFileURL = dependencies.knownLocalFileURL(context.descriptor) else {
            resolveExistingAnimatedMediaFileIfNeeded(for: context)
            cancelVideoSizeLoad()
            failedAnimatedLocalContentVersion = nil
            clearAnimatedImageURLState()
            if let provisionalAnimatedMediaImage {
                publishContentMetrics(.staticImage(provisionalAnimatedMediaImage.size))
            }
            displayProvisionalAnimatedMediaImageOrClearContent(for: context)
            return
        }

        let nextLocalFileURL = context.adjacentDescriptor.flatMap {
            dependencies.knownLocalFileURL($0)
        }
        if pendingAnimatedImageURL == localFileURL {
            return
        }
        if renderedAnimatedImageURL == localFileURL {
            guard renderedAnimatedNextImageURL != nextLocalFileURL else { return }
            guard pendingAnimatedNextImageURL != nextLocalFileURL else { return }
            guard let nextLocalFileURL else {
                pendingAnimatedNextImageURL = nil
                renderedAnimatedNextImageURL = nil
                return
            }

            pendingAnimatedNextImageURL = nextLocalFileURL
            renderer.preloadWebImage(nextLocalFileURL) { [weak self] didPreload in
                guard let self,
                      self.animatedRenderContext == context,
                      self.renderedAnimatedImageURL == localFileURL else {
                    return
                }

                if self.pendingAnimatedNextImageURL == nextLocalFileURL {
                    self.pendingAnimatedNextImageURL = nil
                }
                guard didPreload else { return }

                self.renderedAnimatedNextImageURL = nextLocalFileURL
            }
            return
        }

        let identity = LocalMediaFileIdentity(
            descriptor: context.descriptor,
            fileURL: localFileURL
        )
        guard localMediaFileVersionLoad?.identity != identity else { return }
        localMediaFileVersionLoad?.task.cancel()
        let task = Task { [weak self] in
            let localContentVersion = await dependencies.fileVersion(localFileURL, context.descriptor)
            guard !Task.isCancelled,
                  let self,
                  self.localMediaFileVersionLoad?.identity == identity else {
                return
            }
            self.localMediaFileVersionLoad = nil
            guard self.animatedRenderContext == context,
                  self.dependencies.knownLocalFileURL(context.descriptor) == localFileURL else {
                return
            }

            self.renderAvailableAnimatedLocalContent(
                context: context,
                localContentVersion: localContentVersion,
                nextLocalFileURL: nextLocalFileURL
            )
        }
        localMediaFileVersionLoad = LocalMediaFileVersionLoad(
            identity: identity,
            task: task
        )
    }

    private func renderAvailableAnimatedLocalContent(
        context: AnimatedRenderContext,
        localContentVersion: LocalMediaFileVersion,
        nextLocalFileURL: URL?
    ) {
        guard failedAnimatedLocalContentVersion != localContentVersion else { return }
        failedAnimatedLocalContentVersion = nil
        activeAnimatedLocalContentVersion = localContentVersion
        let localFileURL = localContentVersion.fileURL

        let html: String
        switch context.mediaKind {
        case .image:
            loadImageSizeIfNeeded(at: localFileURL, context: context)
            html = DownloadableTokenHTML.createImageHTML(
                imageURL: localFileURL.absoluteString,
                nextImageURL: nextLocalFileURL?.absoluteString
            )
        case .video:
            loadVideoSizeIfNeeded(
                request: localContentVersion,
                context: context
            )
            html = DownloadableTokenHTML.createVideoHTML(videoURL: localFileURL.absoluteString)
        case .htmlDocument:
            renderCachedHTMLDocument(
                context: context,
                localContentVersion: localContentVersion
            )
            return
        }

        renderAnimatedLocalWebContent(
            html,
            context: context,
            localContentVersion: localContentVersion,
            htmlDirectoryURL: dependencies.htmlDirectoryURL,
            readAccessURL: dependencies.readAccessURL
        )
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
        localContentVersion: LocalMediaFileVersion,
        htmlDirectoryURL: URL,
        readAccessURL: URL
    ) {
        let fileURL = localContentVersion.fileURL
        pendingAnimatedImageURL = fileURL
        renderer.renderLocalWebContent(
            html,
            contentKind: context.mediaKind,
            htmlDirectoryURL: htmlDirectoryURL,
            readAccessURL: readAccessURL,
            hidesEmptyWebContent: false,
            provisionalImage: provisionalAnimatedMediaImage,
            onBegin: nil,
            onLoadSuccess: { [weak self] in
                guard let self,
                      await self.validateAnimatedLocalContentResult(
                        localContentVersion,
                        context: context
                      ) else { return false }

                self.cancelThumbnailLoad()
                self.provisionalAnimatedMediaImage = nil
                self.failedAnimatedLocalContentVersion = nil
                self.clearAnimatedImageURLState()
                self.renderedAnimatedImageURL = fileURL
                self.activeAnimatedLocalContentVersion = localContentVersion
                self.renderAvailableAnimatedLocalContent()
                return true
            },
            onLoadFailure: { [weak self] in
                guard let self,
                      await self.validateAnimatedLocalContentResult(
                        localContentVersion,
                        context: context
                      ) else { return }

                self.handleAnimatedLocalContentFailure(
                    context,
                    localContentVersion: localContentVersion
                )
            }
        )
    }

    private func renderCachedHTMLDocument(
        context: AnimatedRenderContext,
        localContentVersion: LocalMediaFileVersion
    ) {
        let fileURL = localContentVersion.fileURL
        displayProvisionalAnimatedMediaImageOrClearContent(for: context)
        pendingAnimatedImageURL = fileURL
        htmlDocumentRenderTask?.cancel()
        let dependencies = self.dependencies
        htmlDocumentRenderTask = Task { [weak self] in
            let downloadedSourceURLString = await dependencies.downloadedSourceURL(context.descriptor).absoluteString
            guard !Task.isCancelled else { return }
            let renderedDocument = await dependencies.renderDocument(
                fileURL,
                downloadedSourceURLString
            )
            guard let self,
                  !Task.isCancelled,
                  await validateAnimatedLocalContentResult(
                    localContentVersion,
                    context: context
                  ) else { return }

            htmlDocumentRenderTask = nil
            guard let renderedDocument else {
                handleAnimatedLocalContentFailure(
                    context,
                    localContentVersion: localContentVersion
                )
                return
            }

            if let viewportSize = renderedDocument.viewportSize {
                publishContentMetrics(
                    .staticImage(viewportSize),
                    policy: .preserveActiveZoom
                )
            } else {
                publishContentMetrics(.viewport)
            }
            renderAnimatedLocalWebContent(
                renderedDocument.html,
                context: context,
                localContentVersion: localContentVersion,
                htmlDirectoryURL: dependencies.htmlDirectoryURL,
                readAccessURL: dependencies.htmlDirectoryURL
            )
        }
    }

    private func validateAnimatedLocalContentResult(
        _ localContentVersion: LocalMediaFileVersion,
        context: AnimatedRenderContext
    ) async -> Bool {
        guard animatedRenderContext == context,
              pendingAnimatedImageURL == localContentVersion.fileURL else {
            return false
        }

        let currentVersion: LocalMediaFileVersion?
        if let currentFileURL = dependencies.knownLocalFileURL(context.descriptor) {
            currentVersion = await dependencies.fileVersion(currentFileURL, context.descriptor)
        } else {
            currentVersion = nil
        }
        guard !Task.isCancelled,
              animatedRenderContext == context,
              pendingAnimatedImageURL == localContentVersion.fileURL else {
            return false
        }
        guard currentVersion != localContentVersion else { return true }

        failedAnimatedLocalContentVersion = nil
        clearAnimatedImageURLState()
        renderer.invalidateLocalWebContentLoad()
        renderAvailableAnimatedLocalContent()
        return false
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
            cancelVideoSizeLoad()
            publishContentMetrics(.staticImage(provisionalAnimatedMediaImage.size))
            failedAnimatedLocalContentVersion = localContentVersion
            clearAnimatedImageURLState()
            displayProvisionalAnimatedMediaImageOrClearContent(for: context)
            return
        }

        cancelPresentation()
        renderFallback(context.descriptor)
    }

    private func loadImageSizeIfNeeded(
        at fileURL: URL,
        context: AnimatedRenderContext
    ) {
        imageSizeTask?.cancel()
        let dependencies = self.dependencies
        imageSizeTask = Task { [weak self] in
            let size = await dependencies.imageSize(fileURL)
            guard let self,
                  !Task.isCancelled,
                  animatedRenderContext == context,
                  (pendingAnimatedImageURL == fileURL
                    || renderedAnimatedImageURL == fileURL) else {
                return
            }
            imageSizeTask = nil
            guard let size else { return }
            publishContentMetrics(
                .staticImage(size),
                policy: .preserveActiveZoom
            )
        }
    }

    private func loadVideoSizeIfNeeded(
        request: LocalMediaFileVersion,
        context: AnimatedRenderContext
    ) {
        if let videoSizeLoad, videoSizeLoad.request != request {
            cancelVideoSizeLoad()
        }

        if let cachedSize = cachedVideoSizes[request] {
            applyVideoSizeIfCurrent(cachedSize, for: request)
            return
        }

        guard videoSizeLoad == nil else { return }

        let fileURL = request.fileURL
        let dependencies = self.dependencies
        let task = Task { [weak self, fileURL, request] in
            let size = await dependencies.videoSize(fileURL)
            guard !Task.isCancelled,
                  let self,
                  videoSizeLoad?.request == request else {
                return
            }

            let currentVersion = await dependencies.fileVersion(fileURL, request.descriptor)
            guard !Task.isCancelled,
                  videoSizeLoad?.request == request else { return }
            videoSizeLoad = nil
            guard currentVersion == request else {
                failedAnimatedLocalContentVersion = nil
                clearAnimatedImageURLState()
                renderer.invalidateLocalWebContentLoad()
                renderAvailableAnimatedLocalContent()
                return
            }
            guard let size else { return }

            cachedVideoSizes.insert(size, for: request)
            applyVideoSizeIfCurrent(size, for: request)
        }

        videoSizeLoad = VideoSizeLoad(request: request, task: task)
    }

    func reapplyCurrentVideoMetrics() {
        guard let context = animatedRenderContext,
              context.mediaKind == .video,
              let request = activeAnimatedLocalContentVersion,
              request.descriptor == context.descriptor else {
            return
        }

        guard let cachedSize = cachedVideoSizes[request] else { return }

        applyVideoSizeIfCurrent(cachedSize, for: request)
    }

    private func applyVideoSizeIfCurrent(_ size: CGSize, for request: LocalMediaFileVersion) {
        guard let context = animatedRenderContext,
              context.mediaKind == .video,
              context.descriptor == request.descriptor,
              dependencies.knownLocalFileURL(request.descriptor) == request.fileURL,
              activeAnimatedLocalContentVersion == request else {
            return
        }

        publishContentMetrics(.staticImage(size), policy: .deferWhileZooming)
    }

    private func cancelVideoSizeLoad() {
        videoSizeLoad?.task.cancel()
        videoSizeLoad = nil
    }

    private func cancelThumbnailLoad() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
    }

    private func cancelLocalMediaMetadataTasks() {
        htmlDocumentRenderTask?.cancel()
        htmlDocumentRenderTask = nil
        imageSizeTask?.cancel()
        imageSizeTask = nil
        localMediaFileVersionLoad?.task.cancel()
        localMediaFileVersionLoad = nil
        existingAnimatedMediaFileTask?.cancel()
        existingAnimatedMediaFileTask = nil
        checkedAnimatedMediaFileDescriptor = nil
    }

    private func clearAnimatedImageURLState() {
        pendingAnimatedImageURL = nil
        renderedAnimatedImageURL = nil
        renderedAnimatedNextImageURL = nil
        pendingAnimatedNextImageURL = nil
        activeAnimatedLocalContentVersion = nil
    }

    private func removeMediaObserver() {
        guard let mediaObserver else { return }

        notificationCenter.removeObserver(mediaObserver)
        self.mediaObserver = nil
    }

}
