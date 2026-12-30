import PlayerMedia
import PlayerMediaCache
import UIKit

enum PlayerMediaHTMLLocation: Equatable {
    case inline
    case file(directory: URL, readAccess: URL)
}

@MainActor
protocol PlayerPageMediaRendering: PlayerVideoObserving {
    func clearContent()
    func showMediaUnavailable(retry: @escaping () -> Void)
    func hideArtworkError()
    func observeVideoProgress(after position: TimeInterval, _ resumed: @escaping @MainActor () -> Void)
    func displayLoadedImage(_ image: UIImage?, key: PlayerMediaDescriptor, animated: Bool)
    func displayProvisionalImageOverLoadingWebContent(_ image: UIImage)
    func invalidateWebMediaLoad()
    func observeVideoStartupStall(_ onStall: @escaping @MainActor () -> Void)
    func renderWebContent(
        _ source: ArtworkSource,
        hidesEmptyWebContent: Bool,
        onBegin: (() -> Void)?
    )
    func renderWebMedia(
        _ html: String,
        contentKind: PlayerMediaDescriptor.WebMediaKind,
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
        case downloadable(PlayerMediaSelection, cached: DownloadableMediaImageEntry? = nil)
        case nativeCard(
            tokenId: String,
            kind: NativeMetalCardRenderKind,
            descriptor: PlayerMediaDescriptor?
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
        var thumbnailDescriptor: (PlayerMediaDescriptor) -> PlayerMediaDescriptor?
        var cachedImage: (PlayerMediaDescriptor) -> UIImage?
        var image: (PlayerMediaDescriptor, DownloadableMediaImagePolicy) async -> UIImage?
        var imageSize: (URL) async -> CGSize?
        let media: PlayerLocalMedia.Sources

        static func live(cache: DownloadableMediaCache = .shared, fitsHTMLToViewport: Bool = false) -> Self {
            Self(
                thumbnailDescriptor: { CollectionCatalog.collectionBrowseThumbnailDescriptor(for: $0) },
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
        localMedia = PlayerLocalMedia(sources: dependencies.media, mode: surface == .player ? .pager : .externalDisplay)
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
            recovery.select(PlayerMediaSelection(media.descriptor))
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

    func cachedPlaybackImage(for descriptor: PlayerMediaDescriptor) -> DownloadableMediaImageEntry? {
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

    private var recovery: PlayerMediaRecoverySession { localMedia.recovery }
    private var state: PlayerMediaRecoverySession.Playback { recovery.playback }

    private final class WebPlayback {
        var request: PlayerMediaSelection
        var preview: UIImage?
        var descriptor: PlayerMediaDescriptor { request.descriptor }
        var kind: PlayerMediaDescriptor.WebMediaKind { request.mediaKind }

        init(_ request: PlayerMediaSelection) { self.request = request }
    }

    private var playback: WebPlayback?
    private var imageSizeTask: Task<Void, Never>?
    var isShowingLocalMedia: Bool { localMedia.current != nil }

    func updateAdjacentImage(_ adjacent: PlayerMediaDescriptor?) {
        guard let playback, playback.request.adjacentImage != adjacent else { return }
        playback.request = PlayerMediaSelection(playback.descriptor, adjacent: adjacent)
        if surface == .player, state.isPlayingRemote, playback.kind == .image {
            renderer.updateImageFallbackPreload(playback.request.adjacentImage?.url)
        } else {
            localMedia.refreshPreload(playback.request.adjacentImage)
        }
    }

    private func standardThumbnailDescriptor(
        matching descriptor: PlayerMediaDescriptor
    ) -> PlayerMediaDescriptor? {
        let thumbnailDescriptor = dependencies.thumbnailDescriptor(descriptor)
        return thumbnailDescriptor == descriptor ? nil : thumbnailDescriptor
    }

    private func observeDecodedImages(
        for descriptor: PlayerMediaDescriptor, onChange: @escaping @MainActor () -> Void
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

    private func renderImage(_ request: PlayerMediaSelection, cached: DownloadableMediaImageEntry?) {
        let descriptor = request.descriptor
        if let cached, cached.variant == .full {
            showImage(cached.image, for: descriptor, original: true)
            return
        }
        playback = WebPlayback(request)
        let dependencies = self.dependencies
        let thumbnail = standardThumbnailDescriptor(matching: descriptor)
        let alternatives = thumbnail.map {
            CollectionCatalog.collectionBrowseImageSources(for: $0, primaryDescriptor: descriptor)
                .descriptorsByDescendingQuality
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
            let imageRecovery = PlayerStaticImageRecovery(cache: dependencies.media.cache)
            self?.staticImageRecovery = imageRecovery
            imageRecovery.start(for: descriptor) { [weak self] image in
                self?.showImage(image, for: descriptor, original: true)
            }
            let pending = self?.thumbnailTask
            await pending?.value
            guard !Task.isCancelled, let self, playback != nil, displayedWidth == 0 else { return }
            cancelThumbnailLoad()
            recovery.fileUnavailable()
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

    private func bestPreview(_ image: UIImage?, alternatives: [PlayerMediaDescriptor]) -> UIImage? {
        var best = image
        for descriptor in alternatives {
            guard let next = cachedPlaybackImage(for: descriptor)?.image else { continue }
            if let best, best.size.width * best.scale >= next.size.width * next.scale { continue }
            best = next
        }
        return best
    }

    private func showImage(_ image: UIImage, for descriptor: PlayerMediaDescriptor, original: Bool = false) {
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
        descriptor: PlayerMediaDescriptor?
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

    private func renderDownloadableWebMedia(_ request: PlayerMediaSelection) {
        let item = WebPlayback(request)
        playback = item
        if request.descriptor.url.scheme == "data", request.mediaKind != .htmlDocument {
            recovery.fileUnavailable()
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
                guard let descriptor = notification.object as? PlayerMediaDescriptor else { return }
                MainActor.assumeIsolated {
                    guard let self, let item, self.playback === item, item.descriptor == descriptor,
                          self.recovery.canStartFileLookup, self.localMedia.current == nil else { return }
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
                ? CollectionCatalog.collectionBrowseImageSources(for: thumbnail, primaryDescriptor: item.descriptor)
                    .descriptorsByDescendingQuality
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
        if state.source == .local || state.source == .retryingFile,
           dependencies.media.knownFile(item.descriptor) == nil {
            publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom)
            renderer.displayLoadedImage(image, key: item.descriptor, animated: false)
        } else {
            if case .failed = state.source {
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
        recovery.refreshPlaybackFile(onMissing: { needsPreview in
            localMedia.clearPresentation()
            guard needsPreview else { return }
            if let image = item.preview { publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom) }
            showPreview(item)
        }, beforeLookup: {
            if item.preview == nil, localMedia.current == nil { onWaitingForFile() }
        })
    }

    func prepareMediaFile(_ revision: PlayerMediaFileRevision, replacingFailed: Bool) {
        guard let item = playback else { return }
        if replacingFailed { renderer.invalidateWebMediaLoad() }
        localMedia.prepare(item.descriptor, at: revision)
    }

    func resolveMediaInterruption() {
        localMedia.resolveReplacement(nil)
    }

    func waitForMediaFile() {
        renderer.hideArtworkError()
    }

    func showMediaRetry(_ attempt: UUID, presentation: PlayerMediaRecoverySession.RetryPresentation) {
        guard let item = playback else { return }
        if presentation == .restorePreview, let image = item.preview {
            if surface == .player { publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom) }
            showPreview(item)
        }
        guard surface == .player else {
            if item.preview == nil { onMediaUnavailable() }
            return
        }
        renderer.showMediaUnavailable { [weak self, weak item] in
            guard let self, let item, playback === item else { return }
            recovery.retry(attempt)
        }
        if state.isStalled {
            renderer.observeVideoProgress(after: state.startTime) { [weak self, weak item] in
                guard let self, let item, playback === item,
                      state.resumeStream(insteadOfRetrying: attempt) else { return }
                keepRemoteMedia(item)
            }
        }
    }

    func mediaWillRetry() {
        guard let item = playback else { return }
        if state.source == .retryingFile {
            localMedia.clearPresentation()
            showPreview(item)
        } else {
            renderer.invalidateWebMediaLoad()
            if item.kind == .video { return recovery.fileUnavailable() }
            render(.downloadable(item.request))
        }
    }

    func showMediaFallback(_ fallback: PlayerMediaPresentation.Fallback, id: UUID) {
        guard let item = playback else { return }
        renderer.renderWebMedia(fallback.html, contentKind: item.kind, location: .inline, provisionalImage: item.preview) {
            [weak self, weak item] outcome in
            guard let self, let item, playback === item else { return false }
            guard outcome.isPresented else {
                recovery.fallbackFailed(id)
                return false
            }
            guard recovery.fallbackPresented(id) else { return false }
            keepRemoteMedia(item)
            if surface == .player, item.kind == .image {
                renderer.updateImageFallbackPreload(item.request.adjacentImage?.url)
            }
            publishContentMetrics(.viewport, policy: .preserveActiveZoom)
            return true
        }
        if surface == .player, item.kind == .video {
            renderer.observeVideoStartupStall { [weak self, weak item] in
                guard let self, let item, playback === item else { return }
                recovery.fallbackStalled(id)
            }
        }
    }

    private func keepRemoteMedia(_ item: WebPlayback) {
        localMedia.cancel()
        renderer.hideArtworkError()
        finishPresentation(item)
        guard item.kind == .video else { return }
        state.observeVideo(on: renderer) { [weak self, weak item] interruption in
            guard let self, let item, playback === item else { return }
            if interruption.isStall {
                if surface == .player, item.descriptor.url.scheme != "data" {
                    recovery.resolve(recheckingDisk: true)
                    return
                }
            } else {
                preparePreview(for: item)
                if let load = localMedia.preparedReplacement() {
                    return localMedia.resolveReplacement(load)
                }
                if surface == .player, recovery.filePending, item.preview != nil {
                    showPreview(item)
                }
            }
            resolveMedia(item)
        }
    }

    private func finishPresentation(_ item: WebPlayback) {
        item.preview = nil
        cancelThumbnailLoad()
    }

    func localMediaDidChange() {
        guard let playback else { return }
        recovery.invalidatePresentation()
        if state.source == .local { renderer.invalidateWebMediaLoad() }
        resolveMedia(playback)
    }

    func preloadLocalImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void) {
        renderer.preloadWebImage(version, completion: completion)
    }

    func resumeRemoteMedia() {
        if let playback { keepRemoteMedia(playback) }
    }

    func presentLocalMedia(_ load: PlayerLocalMedia.Load, replacing source: PlayerMediaRecoverySession.Playback.Source) {
        guard let item = playback else { return localMedia.cancel() }
        if case let .interrupted(_, interruption) = source {
            if interruption.isStall { preparePreview(for: item) }
            if item.preview == nil { onWaitingForFile() }
        }
        switch item.kind {
        case .image:
            if surface == .player { loadImageSizeIfNeeded(for: load) }
            renderLocal(load.imageHTML, load: load, for: item)
        case .video:
            if surface == .player { localMedia.loadVideoSize(load) }
            let html = PlayerMediaHTML.createVideoHTML(
                videoURL: load.version.fileURL.absoluteString, startTime: state.startTime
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
            if let failure = outcome.failure {
                localFailure(load, for: item, failure: failure)
                return false
            }
            finishPresentation(item)
            if surface == .externalDisplay { publishContentMetrics(.viewport) }
            localMedia.refreshPreload(item.request.adjacentImage)
            if item.kind == .video {
                state.observeVideo(on: renderer) { [weak self, weak item] interruption in
                    guard let self, let item, localMedia.current == load else { return }
                    preparePreview(for: item)
                    if item.preview == nil { onWaitingForFile() }
                    localFailure(load, for: item, failure: .media(position: interruption.position))
                }
            }
            return true
        }
    }

    private func localFailure(
        _ load: PlayerLocalMedia.Load, for item: WebPlayback,
        failure: PlayerMediaFailure = .media()
    ) {
        localMedia.recover(load, failure: failure, policy: surface == .player && item.preview != nil ? .preferPreview : .allowFallback)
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
