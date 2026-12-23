import PlayerMedia
import UIKit

enum PlayerMediaHTMLLocation: Equatable {
    case inline
    case file(directory: URL, readAccess: URL)
}

@MainActor
protocol PlayerPageMediaRendering: AnyObject {
    func clearContent()
    func displayLoadedImage(_ image: UIImage?, key: DownloadableMediaDescriptor, animated: Bool)
    func displayProvisionalImageOverLoadingWebContent(_ image: UIImage)
    func invalidateWebMediaLoad()
    func observeVideoFailure(includingStalls: Bool, _ onFailure: @escaping @MainActor (PlayerVideoInterruption) -> Void)
    func checkVideoStall(at position: TimeInterval, completion: @escaping @MainActor (TimeInterval?) -> Void)
    func renderWebContent(
        _ source: ArtworkSource,
        hidesEmptyWebContent: Bool,
        onBegin: (() -> Void)?
    )
    func renderWebMedia(
        _ html: String,
        contentKind: DownloadableWebMediaKind,
        location: PlayerMediaHTMLLocation,
        provisionalImage: UIImage?,
        complete: @escaping (PlayerMediaPresentation.Outcome) async -> Bool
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
    enum Surface {
        case player
        case externalDisplay
    }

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
        var imageSize: (URL) async -> CGSize?
        let media: PlayerLocalMedia.Sources

        static func live(cache: DownloadableMediaCache = .shared, fitsHTMLToViewport: Bool = false) -> Self {
            Self(
                thumbnailDescriptor: { MobileCollectionCatalog.collectionBrowseThumbnailDescriptor(for: $0) },
                cachedImage: { cache.cachedDecodedImage(for: $0) },
                image: { await cache.image(for: $0, policy: $1) },
                imageSize: { await PlayerMediaMetadata.imageSize(at: $0, allowSVGFallback: false) },
                media: .live(cache: cache, fitsHTMLToViewport: fitsHTMLToViewport)
            )
        }
    }

    private let surface: Surface
    private var cache: DownloadableMediaCache { dependencies.media.cache }
    private let localMedia: PlayerLocalMedia
    private let renderer: any PlayerPageMediaRendering
    private let dependencies: Dependencies
    private let notificationCenter: NotificationCenter
    private let onWaitingForFile: () -> Void
    private let onMediaUnavailable: () -> Void
    private let onContentMetrics: (ContentMetrics, ReplacementPolicy) -> Void
    private let hasActiveZoomTransform: () -> Bool
    private var imageTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var imageObserver: NSObjectProtocol?
    private var fileObserver: NSObjectProtocol?
    private var displayedWidth: CGFloat = 0
    private var staticImageRecovery: PlayerStaticImageRecovery?

    init(
        renderer: any PlayerPageMediaRendering,
        dependencies: Dependencies = .live(),
        notificationCenter: NotificationCenter? = nil,
        surface: Surface = .player,
        onWaitingForFile: @escaping () -> Void = {},
        onMediaUnavailable: @escaping () -> Void = {},
        onContentMetrics: @escaping (ContentMetrics, ReplacementPolicy) -> Void,
        hasActiveZoomTransform: @escaping () -> Bool
    ) {
        self.surface = surface
        self.onWaitingForFile = onWaitingForFile
        self.onMediaUnavailable = onMediaUnavailable
        self.renderer = renderer
        self.dependencies = dependencies
        self.notificationCenter = notificationCenter ?? dependencies.media.cache.notificationCenter
        self.onContentMetrics = onContentMetrics
        self.hasActiveZoomTransform = hasActiveZoomTransform
        localMedia = PlayerLocalMedia(sources: dependencies.media, leaseFiles: surface == .externalDisplay)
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
        if let fileObserver { notificationCenter.removeObserver(fileObserver) }
        fileObserver = nil
        playback = nil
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
        cache.sharpestCachedDecodedImageEntry(for: descriptor)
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

    private final class WebPlayback {
        enum Source: Equatable {
            case local
            case fallback(UUID)
            case remote(UUID)
            case interrupted(PlayerVideoInterruption)
        }

        var request: PlayerMediaRequest
        var source = Source.local
        var preview: UIImage?
        var failedVersion: PlayerLocalMedia.Version?
        var startTime: TimeInterval = 0

        var descriptor: DownloadableMediaDescriptor { request.descriptor }
        var kind: DownloadableWebMediaKind { request.mediaKind }

        init(_ request: PlayerMediaRequest) { self.request = request }

        func videoHTML(_ url: URL) -> String {
            DownloadableTokenHTML.createVideoHTML(videoURL: url.absoluteString, startTime: startTime)
        }
    }

    private var playback: WebPlayback?
    private var imageSizeTask: Task<Void, Never>?
    var isShowingLocalMedia: Bool { localMedia.current != nil }

    func updateAdjacentImage(_ adjacent: DownloadableMediaDescriptor?) {
        guard let playback, playback.request.adjacentImage != adjacent else { return }
        playback.request = PlayerMediaRequest(playback.descriptor, adjacent: adjacent)
        localMedia.refreshPreload(playback.request.adjacentImage)
    }

    private func standardThumbnailDescriptor(
        matching descriptor: DownloadableMediaDescriptor
    ) -> DownloadableMediaDescriptor? {
        let thumbnailDescriptor = dependencies.thumbnailDescriptor(descriptor)
        return thumbnailDescriptor == descriptor ? nil : thumbnailDescriptor
    }

    private func observeDecodedImages(
        for descriptor: DownloadableMediaDescriptor, onChange: @escaping @MainActor () -> Void
    ) {
        imageObserver = notificationCenter.addObserver(
            forName: .downloadableMediaCacheDecodedImageDidBecomeAvailable, object: nil, queue: .main
        ) { notification in
            guard let change = notification.object as? DownloadableMediaCacheDecodedImageAvailability,
                  change.collectionId == descriptor.collectionId,
                  change.tokenIndex == descriptor.tokenIndex else { return }
            MainActor.assumeIsolated { onChange() }
        }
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

        observeDecodedImages(for: descriptor) { [weak self] in
            guard let self else { return }
            let entry = cachedPlaybackImage(for: descriptor)
            guard entry?.variant != .full,
                  let image = bestPreview(entry?.image, alternatives: alternatives) else { return }
            showImage(image, for: descriptor)
        }

        imageTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let image = await dependencies.image(descriptor, .foreground)
            guard !Task.isCancelled else { return }
            if let image {
                self?.showImage(image, for: descriptor, original: true)
                return
            }
            let recovery = PlayerStaticImageRecovery(cache: dependencies.media.cache)
            self?.staticImageRecovery = recovery
            recovery.start(for: descriptor) { [weak self] image in
                self?.showImage(image, for: descriptor, original: true)
            }
            let pending = self?.thumbnailTask
            await pending?.value
            guard !Task.isCancelled, let self, displayedWidth == 0 else { return }
            cancelThumbnailLoad()
            if surface == .externalDisplay {
                let item = WebPlayback(request)
                playback = item
                showExternalFallback(item)
                onWaitingForFile()
            } else {
                renderFallback(request)
            }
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

    private func renderFallback(_ request: PlayerMediaRequest) {
        let html = surface == .externalDisplay ? PlayerMediaRequest(request.descriptor).fallbackHTML : request.fallbackHTML
        publishContentMetrics(.viewport)
        renderer.renderWebContent(.html(html), hidesEmptyWebContent: false, onBegin: nil)
    }

    private func renderDownloadableWebMedia(_ request: PlayerMediaRequest) {
        if request.descriptor.url.scheme == "data", request.mediaKind != .htmlDocument {
            renderFallback(request)
            return
        }
        let item = WebPlayback(request)
        playback = item
        fileObserver = notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: .main
        ) { [weak self, weak item, cache] notification in
            guard let request = MainActor.assumeIsolated({ item?.request }) else { return }
            let changes = request.changes(in: notification, cache: cache)
            guard changes.current || changes.adjacent else { return }
            MainActor.assumeIsolated {
                guard let self, let item, self.playback === item else { return }
                if changes.current {
                    self.localMedia.cancelPreparation()
                    self.resolveMedia(item)
                }
                if changes.adjacent { self.localMedia.refreshPreload(item.request.adjacentImage) }
            }
        }
        preparePreview(for: item)
        resolveMedia(item)
    }

    private func preparePreview(for item: WebPlayback) {
        let thumbnail = surface == .externalDisplay && item.kind == .htmlDocument
            ? nil : standardThumbnailDescriptor(matching: item.descriptor)
        let full = thumbnail.flatMap(dependencies.cachedImage)
        if let thumbnail {
            let alternatives = surface == .externalDisplay
                ? CollectionCatalog.collectionBrowseImageSources(for: thumbnail).descriptorsByDescendingQuality
                : [thumbnail]
            item.preview = bestPreview(full, alternatives: alternatives)
            if surface == .externalDisplay, item.preview == nil {
                observeDecodedImages(for: thumbnail) { [weak self, weak item] in
                    guard let self, let item, playback === item else { return }
                    guard let image = bestPreview(dependencies.cachedImage(thumbnail), alternatives: alternatives) else { return }
                    displayLatePreview(image, for: item)
                }
            }
        }
        if let preview = item.preview {
            publishContentMetrics(.staticImage(preview.size))
            if surface == .externalDisplay, dependencies.media.knownFile(item.descriptor) != nil {
                renderer.displayProvisionalImageOverLoadingWebContent(preview)
            }
        } else if surface == .player {
            publishContentMetrics(.viewport)
        }
        guard let thumbnail, full == nil, surface == .player || item.preview == nil else { return }
        let policy: DownloadableMediaImagePolicy = surface == .externalDisplay ? .localOnly : .preservingPrefetch
        thumbnailTask = Task { [weak self, weak item, dependencies] in
            guard !Task.isCancelled, let image = await dependencies.image(thumbnail, policy),
                  !Task.isCancelled, let self, let item, playback === item, !localMedia.isDisplayed else { return }
            thumbnailTask = nil
            displayLatePreview(image, for: item)
        }
    }

    private func displayLatePreview(_ image: UIImage, for item: WebPlayback) {
        if surface == .externalDisplay { cancelThumbnailLoad() }
        item.preview = image
        if item.source == .local, dependencies.media.knownFile(item.descriptor) == nil {
            publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom)
            renderer.displayLoadedImage(image, key: item.descriptor, animated: false)
        } else {
            if surface == .externalDisplay { publishContentMetrics(.staticImage(image.size)) }
            renderer.displayProvisionalImageOverLoadingWebContent(image)
        }
    }

    private func showPreview(_ item: WebPlayback) {
        if let image = item.preview {
            renderer.displayLoadedImage(image, key: item.descriptor, animated: false)
        } else {
            renderer.clearContent()
        }
    }

    private func resolveMedia(_ item: WebPlayback) {
        if case .remote = item.source { return }
        if dependencies.media.knownFile(item.descriptor) == nil {
            guard item.source == .local else { return cancelReplacement(for: item) }
            localMedia.clearPresentation()
            item.failedVersion = nil
            if let image = item.preview { publishContentMetrics(.staticImage(image.size)) }
            showPreview(item)
        }
        if item.source == .local, item.preview == nil, localMedia.current == nil {
            onWaitingForFile()
        }
        let policy: PlayerMediaFileResolver.Policy = surface == .player ? .cacheOnly : .download
        localMedia.files.resolve(item.descriptor, policy: policy) { [weak self, weak item] url in
            guard let self, let item, playback === item else { return }
            if let url { localMedia.prepare(item.descriptor, at: url) }
            else if surface == .externalDisplay { showExternalFallback(item) }
        }
    }

    private func showExternalFallback(_ item: WebPlayback) {
        localMedia.cancel()
        let id = UUID()
        item.source = .fallback(id)
        let fallback = PlayerMediaPresentation.Fallback(.init(item.descriptor), startTime: item.startTime)
        guard fallback != .unavailable else { return onMediaUnavailable() }
        renderer.renderWebMedia(fallback.html, contentKind: item.kind, location: .inline, provisionalImage: item.preview) {
            [weak self, weak item] outcome in
            guard let self, let item, playback === item, item.source == .fallback(id) else { return false }
            guard outcome.isPresented else {
                if item.preview == nil { onMediaUnavailable() }
                if item.failedVersion != nil { resolveMedia(item) }
                return false
            }
            keepRemoteMedia(item)
            publishContentMetrics(.viewport)
            return true
        }
    }

    private func keepRemoteMedia(_ item: WebPlayback) {
        localMedia.cancel()
        finishPresentation(item)
        item.source = .remote(UUID())
        if item.kind == .video { observeStream(item, includingStalls: true) }
    }

    private func observeStream(_ item: WebPlayback, includingStalls: Bool) {
        let source = item.source
        renderer.observeVideoFailure(includingStalls: includingStalls) { [weak self, weak item] interruption in
            guard let self, let item, playback === item, item.source == source else { return }
            item.source = .interrupted(interruption)
            if interruption.isStall {
                observeStream(item, includingStalls: false)
            } else {
                preparePreview(for: item)
            }
            resolveMedia(item)
        }
    }

    private func cancelReplacement(for item: WebPlayback) {
        localMedia.cancel()
        if case let .interrupted(interruption) = item.source, !interruption.isStall {
            if item.preview == nil { onMediaUnavailable() }
            else { showPreview(item) }
        }
    }

    private func finishPresentation(_ item: WebPlayback) {
        item.startTime = 0
        item.preview = nil
        cancelThumbnailLoad()
    }

    func localMediaDidChange() {
        guard let playback else { return }
        playback.failedVersion = nil
        if playback.source == .local { renderer.invalidateWebMediaLoad() }
        resolveMedia(playback)
    }

    func preloadLocalImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void) {
        renderer.preloadWebImage(version, completion: completion)
    }

    func presentLocalMedia(_ load: PlayerLocalMedia.Load) {
        guard let item = playback else { return localMedia.cancel() }
        guard item.failedVersion != load.version else { return cancelReplacement(for: item) }
        if case let .interrupted(interruption) = item.source {
            if interruption.isStall {
                renderer.checkVideoStall(at: interruption.position) { [weak self, weak item] position in
                    guard let self, let item, localMedia.current == load,
                          case let .interrupted(latest) = item.source else { return }
                    guard let resumeAt = latest.isStall ? position : latest.position else { return keepRemoteMedia(item) }
                    item.startTime = resumeAt
                    presentFile(load, for: item)
                }
                return
            }
            item.startTime = interruption.position
        }
        presentFile(load, for: item)
    }

    private func presentFile(_ load: PlayerLocalMedia.Load, for item: WebPlayback) {
        if case let .interrupted(interruption) = item.source {
            if interruption.isStall { preparePreview(for: item) }
            if item.preview == nil { onWaitingForFile() }
        }
        item.source = .local
        item.failedVersion = nil
        switch item.kind {
        case .image:
            if surface == .player { loadImageSizeIfNeeded(for: load) }
            renderLocal(load.imageHTML, load: load, for: item)
        case .video:
            if surface == .player { localMedia.loadVideoSize(load) }
            renderLocal(item.videoHTML(load.version.fileURL), load: load, for: item)
        case .htmlDocument:
            showPreview(item)
            localMedia.renderDocument(load) { [weak self] document in
                guard let self else { return }
                guard let document else { return localFailure(load, for: item) }
                if surface == .player {
                    if let size = document.viewportSize {
                        publishContentMetrics(.staticImage(size), policy: .preserveActiveZoom)
                    } else {
                        publishContentMetrics(.viewport)
                    }
                }
                renderLocal(document.html, load: load, for: item)
            }
        }
    }

    private func renderLocal(_ html: String, load: PlayerLocalMedia.Load, for item: WebPlayback) {
        let directory = cache.webViewHTMLDirectoryURL
        let location: PlayerMediaHTMLLocation = item.kind == .htmlDocument && surface == .externalDisplay
            ? .inline
            : .file(directory: directory, readAccess: item.kind == .htmlDocument ? directory : cache.webViewReadAccessURL)
        renderer.renderWebMedia(html, contentKind: item.kind, location: location, provisionalImage: item.preview) {
            [weak self, weak item] outcome in
            guard let self, let item, await localMedia.validate(load, outcome: outcome) else { return false }
            guard outcome.isPresented else {
                localFailure(load, for: item)
                return false
            }
            finishPresentation(item)
            if surface == .externalDisplay { publishContentMetrics(.viewport) }
            localMedia.refreshPreload(item.request.adjacentImage)
            if surface == .externalDisplay, item.kind == .video {
                renderer.observeVideoFailure(includingStalls: false) { [weak self, weak item] interruption in
                    guard let self, let item, localMedia.current == load else { return }
                    item.startTime = interruption.position
                    preparePreview(for: item)
                    if item.preview == nil { onWaitingForFile() }
                    localFailure(load, for: item)
                }
            }
            return true
        }
    }

    private func localFailure(_ load: PlayerLocalMedia.Load, for item: WebPlayback) {
        item.failedVersion = load.version
        if surface == .externalDisplay {
            showExternalFallback(item)
        } else if let image = item.preview {
            localMedia.cancel()
            publishContentMetrics(.staticImage(image.size))
            showPreview(item)
        } else {
            cancelPresentation()
            renderFallback(item.request)
        }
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
        if let imageObserver { notificationCenter.removeObserver(imageObserver) }
        imageObserver = nil
    }

}
