import PlayerMedia
import UIKit

enum PlayerMediaHTMLLocation: Equatable {
    case inline
    case file(directory: URL, readAccess: URL)
}

@MainActor
protocol PlayerPageMediaRendering: AnyObject {
    func clearContent()
    func showMediaUnavailable(retry: @escaping () -> Void)
    func hideArtworkError()
    func observeVideoProgress(after position: TimeInterval, _ resumed: @escaping @MainActor () -> Void)
    func displayLoadedImage(_ image: UIImage?, key: DownloadableMediaDescriptor, animated: Bool)
    func displayProvisionalImageOverLoadingWebContent(_ image: UIImage)
    func invalidateWebMediaLoad()
    func observeVideoStartupStall(_ onStall: @escaping @MainActor () -> Void)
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
    func updateImageFallbackPreload(_ url: URL?)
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
    private var failureObserver: NSObjectProtocol?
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
        if let failureObserver { notificationCenter.removeObserver(failureObserver) }
        failureObserver = nil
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
        enum FileLoad {
            case fetching
            case preparing
            case preparingReplacement
        }

        var request: PlayerMediaRequest
        var state = PlayerMediaPlayback<PlayerMediaFileVersion>()
        var preview: UIImage?
        var fileLoad: FileLoad?

        var descriptor: DownloadableMediaDescriptor { request.descriptor }
        var kind: DownloadableWebMediaKind { request.mediaKind }

        var needsLocalPlayback: Bool {
            switch state.source {
            case .local: true
            case let .interrupted(_, interruption): !interruption.isStall
            default: false
            }
        }

        init(_ request: PlayerMediaRequest) { self.request = request }
    }

    private var playback: WebPlayback?
    private var imageSizeTask: Task<Void, Never>?
    var isShowingLocalMedia: Bool { localMedia.current != nil }

    func updateAdjacentImage(_ adjacent: DownloadableMediaDescriptor?) {
        guard let playback, playback.request.adjacentImage != adjacent else { return }
        playback.request = PlayerMediaRequest(playback.descriptor, adjacent: adjacent)
        if surface == .player, playback.state.isPlayingRemote, playback.kind == .image {
            renderer.updateImageFallbackPreload(playback.request.adjacentImage?.url)
        } else {
            localMedia.refreshPreload(playback.request.adjacentImage)
        }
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
        playback = WebPlayback(request)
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
            guard !Task.isCancelled, let self, let playback, displayedWidth == 0 else { return }
            cancelThumbnailLoad()
            showFallback(playback)
            onWaitingForFile()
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

    private func renderDownloadableWebMedia(_ request: PlayerMediaRequest) {
        let item = WebPlayback(request)
        playback = item
        if request.descriptor.url.scheme == "data", request.mediaKind != .htmlDocument {
            showFallback(item)
            return
        }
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
        if surface == .player {
            failureObserver = notificationCenter.addObserver(
                forName: .downloadableMediaWindowDownloadDidFail, object: nil, queue: .main
            ) { [weak self, weak item] notification in
                guard let descriptor = notification.object as? DownloadableMediaDescriptor else { return }
                MainActor.assumeIsolated {
                    guard let self, let item, self.playback === item, item.descriptor == descriptor,
                          item.state.source == .local, self.localMedia.current == nil else { return }
                    self.resolveMedia(item)
                }
            }
        }
        preparePreview(for: item, policy: .reset)
        resolveMedia(item)
    }

    private func preparePreview(for item: WebPlayback, policy: ReplacementPolicy = .preserveActiveZoom) {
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
            publishContentMetrics(.staticImage(preview.size), policy: policy)
            if surface == .externalDisplay, dependencies.media.knownFile(item.descriptor) != nil {
                renderer.displayProvisionalImageOverLoadingWebContent(preview)
            }
        } else if surface == .player {
            publishContentMetrics(.viewport, policy: policy)
        }
        guard let thumbnail, full == nil, surface == .player || item.preview == nil else { return }
        let imagePolicy: DownloadableMediaImagePolicy = surface == .externalDisplay ? .localOnly : .preservingPrefetch
        thumbnailTask = Task { [weak self, weak item, dependencies] in
            guard !Task.isCancelled, let image = await dependencies.image(thumbnail, imagePolicy),
                  !Task.isCancelled, let self, let item, playback === item, !localMedia.isDisplayed else { return }
            thumbnailTask = nil
            displayLatePreview(image, for: item)
        }
    }

    private func displayLatePreview(_ image: UIImage, for item: WebPlayback) {
        if surface == .externalDisplay { cancelThumbnailLoad() }
        item.preview = image
        if item.state.source == .local, dependencies.media.knownFile(item.descriptor) == nil {
            publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom)
            renderer.displayLoadedImage(image, key: item.descriptor, animated: false)
        } else {
            if case .failed = item.state.source {
                publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom)
            } else if surface == .externalDisplay {
                publishContentMetrics(.staticImage(image.size))
            }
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
        if item.state.isPlayingRemote || item.fileLoad == .fetching { return }
        if dependencies.media.knownFile(item.descriptor) == nil {
            let local = item.state.source == .local
            guard local || item.fileLoad != nil else { return cancelReplacement(for: item) }
            localMedia.clearPresentation()
            if local { item.state.invalidateFailedVersion() }
            if item.needsLocalPlayback {
                if let image = item.preview { publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom) }
                showPreview(item)
            }
            if item.fileLoad == .preparingReplacement { return fileRequestFailed(item) }
            if item.fileLoad == .preparing { return requestFile(item, directly: true) }
        }
        if item.state.source == .local, item.preview == nil, localMedia.current == nil {
            onWaitingForFile()
        }
        requestFile(item)
    }

    private func requestFile(
        _ item: WebPlayback, directly: Bool = false, discarding failed: PlayerMediaFileVersion? = nil
    ) {
        let isReplacement = item.fileLoad == .preparing
        if directly { item.fileLoad = .fetching }
        let discard: (@MainActor () async -> Void)?
        if let failed {
            discard = { [cache] in await cache.discardFailedWebMedia(failed) }
        } else {
            discard = nil
        }
        localMedia.files.resolve(
            item.descriptor, policy: directly || surface == .externalDisplay ? .download : .playbackWindow,
            recheckingDisk: directly, discard: discard
        ) { [weak self, weak item] outcome in
            guard let self, let item, playback === item else { return }
            switch outcome {
            case let .ready(revision):
                if directly {
                    item.fileLoad = isReplacement ? .preparingReplacement : .preparing
                } else if surface == .player, item.fileLoad == nil, !localMedia.isDisplayed {
                    let newRevision = item.state.failedVersion?.revision != revision
                    if newRevision, case let .failed(attempt) = item.state.source, item.state.retry(attempt) {
                        renderer.hideArtworkError()
                    }
                    if item.needsLocalPlayback || (newRevision && item.state.isRemote) {
                        item.fileLoad = .preparing
                    }
                }
                localMedia.prepare(item.descriptor, at: revision)
            case .waiting: break
            case .failed: fileRequestFailed(item)
            }
        }
    }

    private func fileRequestFailed(_ item: WebPlayback) {
        switch (surface, item.state.source) {
        case (_, .interrupted), (.player, .fallback):
            cancelReplacement(for: item)
        case (.player, .waitingForFile):
            cancelReplacement(for: item)
            showUnavailable(item)
        default:
            showFallback(item)
        }
    }

    private func showUnavailable(_ item: WebPlayback) {
        guard surface == .player else {
            if item.preview == nil { onMediaUnavailable() }
            return
        }
        let attempt = item.state.offerRetry()
        let failed = item.state.versionToDiscard
        renderer.showMediaUnavailable { [weak self, weak item] in
            guard let self, let item, playback === item, item.state.retry(attempt) else { return }
            retry(item, discarding: failed)
        }
    }

    private func retry(_ item: WebPlayback, discarding failed: PlayerMediaFileVersion?) {
        if item.descriptor.isStaticImage || item.descriptor.url.scheme == "data" {
            renderer.invalidateWebMediaLoad()
            if item.kind == .video { return showFallback(item) }
            return render(.downloadable(item.request))
        }
        localMedia.reset()
        item.fileLoad = nil
        showPreview(item)
        requestFile(item, directly: true, discarding: failed)
    }

    private func showFallback(_ item: WebPlayback) {
        item.fileLoad = nil
        localMedia.cancel()
        let fallback = item.state.beginFallback(.init(item.descriptor))
        guard let id = item.state.remoteID else { return showUnavailable(item) }
        renderer.renderWebMedia(fallback.html, contentKind: item.kind, location: .inline, provisionalImage: item.preview) {
            [weak self, weak item] outcome in
            guard let self, let item, playback === item, item.state.source == .fallback(id) else { return false }
            guard outcome.isPresented else {
                item.state.waitForFile()
                if surface == .player, item.fileLoad != nil {
                    renderer.hideArtworkError()
                    return false
                }
                showUnavailable(item)
                if item.state.failedVersion != nil { resolveMedia(item) }
                return false
            }
            item.state.fallbackPresented(id)
            keepRemoteMedia(item)
            if surface == .player, item.kind == .image {
                renderer.updateImageFallbackPreload(item.request.adjacentImage?.url)
            }
            publishContentMetrics(.viewport, policy: .preserveActiveZoom)
            return true
        }
        if surface == .player, item.kind == .video {
            renderer.observeVideoStartupStall { [weak self, weak item] in
                guard let self, let item, playback === item, item.state.source == .fallback(id) else { return }
                renderer.showMediaUnavailable { [weak self, weak item] in
                    guard let self, let item, playback === item, item.state.source == .fallback(id) else { return }
                    let failed = item.state.versionToDiscard
                    _ = item.state.beginLocal()
                    retry(item, discarding: failed)
                }
            }
        }
    }

    private func keepRemoteMedia(_ item: WebPlayback) {
        localMedia.cancel()
        renderer.hideArtworkError()
        finishPresentation(item)
        if item.kind == .video { observeStream(item, includingStalls: true) }
    }

    private func observeStream(_ item: WebPlayback, includingStalls: Bool) {
        guard let id = item.state.remoteID else { return }
        renderer.observeVideoFailure(includingStalls: includingStalls) { [weak self, weak item] interruption in
            guard let self, let item, playback === item,
                  !interruption.isStall || item.state.isPlayingRemote,
                  item.state.interrupt(interruption, for: id) else { return }
            if interruption.isStall {
                observeStream(item, includingStalls: false)
                if surface == .player, item.descriptor.url.scheme != "data" {
                    requestFile(item, directly: true)
                    return
                }
            } else {
                preparePreview(for: item)
                if surface == .player, item.fileLoad != nil, item.preview != nil {
                    showPreview(item)
                }
            }
            resolveMedia(item)
        }
    }

    private func cancelReplacement(for item: WebPlayback) {
        item.fileLoad = nil
        localMedia.cancel()
        let source = item.state.source
        guard case let .interrupted(_, interruption) = source else { return }
        if !interruption.isStall {
            if item.preview != nil { showPreview(item) }
            showUnavailable(item)
            return
        }
        guard surface == .player else { return }
        renderer.checkVideoStall(at: interruption.position) { [weak self, weak item] position in
            guard let self, let item, playback === item, item.state.source == source, localMedia.current == nil else { return }
            guard let position else {
                _ = item.state.resolveStall(at: nil)
                return keepRemoteMedia(item)
            }
            renderer.showMediaUnavailable { [weak self, weak item] in
                guard let self, let item, playback === item, item.state.source == source else { return }
                let failed = item.state.versionToDiscard
                _ = item.state.resolveStall(at: position)
                retry(item, discarding: failed)
            }
            renderer.observeVideoProgress(after: position) { [weak self, weak item] in
                guard let self, let item, playback === item, item.state.source == source else { return }
                _ = item.state.resolveStall(at: nil)
                keepRemoteMedia(item)
            }
        }
    }

    private func finishPresentation(_ item: WebPlayback) {
        item.fileLoad = nil
        item.preview = nil
        cancelThumbnailLoad()
    }

    func localMediaDidChange() {
        guard let playback else { return }
        playback.state.invalidateFailedVersion()
        if playback.state.source == .local { renderer.invalidateWebMediaLoad() }
        resolveMedia(playback)
    }

    func preloadLocalImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void) {
        renderer.preloadWebImage(version, completion: completion)
    }

    func presentLocalMedia(_ load: PlayerLocalMedia.Load) {
        guard let item = playback else { return localMedia.cancel() }
        let previous = item.state.source
        switch item.state.beginLocal(load.version) {
        case .keepRemote, .skipFailedVersion:
            cancelReplacement(for: item)
        case let .checkStall(position):
            renderer.checkVideoStall(at: position) { [weak self, weak item] position in
                guard let self, let item, localMedia.current == load,
                      case let .interrupted(_, latest) = item.state.source else { return }
                guard item.state.resolveStall(at: position) == .play else { return keepRemoteMedia(item) }
                if latest.isStall { preparePreview(for: item) }
                if item.preview == nil { onWaitingForFile() }
                presentFile(load, for: item)
            }
        case .play:
            if case .interrupted = previous, item.preview == nil { onWaitingForFile() }
            presentFile(load, for: item)
        }
    }

    private func presentFile(_ load: PlayerLocalMedia.Load, for item: WebPlayback) {
        if surface == .player, item.fileLoad == nil { item.fileLoad = .preparing }
        switch item.kind {
        case .image:
            if surface == .player { loadImageSizeIfNeeded(for: load) }
            renderLocal(load.imageHTML, load: load, for: item)
        case .video:
            if surface == .player { localMedia.loadVideoSize(load) }
            let html = DownloadableTokenHTML.createVideoHTML(
                videoURL: load.version.fileURL.absoluteString, startTime: item.state.startTime
            )
            renderLocal(html, load: load, for: item)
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
                localFailure(load, for: item, outcome: outcome)
                return false
            }
            item.state.localPresented()
            finishPresentation(item)
            if surface == .externalDisplay { publishContentMetrics(.viewport) }
            localMedia.refreshPreload(item.request.adjacentImage)
            if item.kind == .video {
                renderer.observeVideoFailure(includingStalls: false) { [weak self, weak item] interruption in
                    guard let self, let item, localMedia.current == load else { return }
                    preparePreview(for: item)
                    if item.preview == nil { onWaitingForFile() }
                    localFailure(load, for: item, at: interruption.position)
                }
            }
            return true
        }
    }

    private func localFailure(
        _ load: PlayerLocalMedia.Load, for item: WebPlayback,
        outcome: PlayerMediaPresentation.Outcome = .failed, at position: TimeInterval? = nil
    ) {
        if outcome == .navigationFailed {
            item.state.navigationFailed(load.version)
        } else {
            item.state.localFailed(load.version, at: position)
        }
        if position != nil, let replacement = localMedia.versions.knownRevision(for: item.descriptor),
           replacement != load.version.revision {
            localMedia.clearPresentation(keepingPreparation: true)
            renderer.invalidateWebMediaLoad()
            if surface == .player { item.fileLoad = .preparing }
            localMedia.prepare(item.descriptor, at: replacement)
            return
        }
        if surface == .player, let image = item.preview {
            item.fileLoad = nil
            localMedia.cancel()
            publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom)
            showPreview(item)
            showUnavailable(item)
            if position != nil { resolveMedia(item) }
        } else {
            showFallback(item)
        }
    }

    private func loadImageSizeIfNeeded(for load: PlayerLocalMedia.Load) {
        imageSizeTask?.cancel()
        imageSizeTask = Task { [weak self, dependencies] in
            let size = await dependencies.imageSize(load.version.fileURL)
            guard !Task.isCancelled, let self, localMedia.current == load,
                  localMedia.versions.knownRevision(for: load.version.descriptor) == load.version.revision else { return }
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
