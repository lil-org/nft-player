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

    private typealias Playback = PlayerMediaPlayback<PlayerMediaFileVersion>

    private final class WebPlayback {
        enum FileLoad {
            case fetching
            case preparing
            case preparingReplacement
        }

        var request: PlayerMediaSelection
        let state = Playback()
        var preview: UIImage?
        var fileLoad: FileLoad?

        var descriptor: PlayerMediaDescriptor { request.descriptor }
        var kind: PlayerMediaDescriptor.WebMediaKind { request.mediaKind }
        var fallbackSelection: PlayerMediaSelection { .init(descriptor) }
        var retriesWithFile: Bool { !descriptor.isStaticImage && descriptor.url.scheme != "data" }

        init(_ request: PlayerMediaSelection) { self.request = request }
    }

    private var playback: WebPlayback?
    private var imageSizeTask: Task<Void, Never>?
    var isShowingLocalMedia: Bool { localMedia.current != nil }

    func updateAdjacentImage(_ adjacent: PlayerMediaDescriptor?) {
        guard let playback, playback.request.adjacentImage != adjacent else { return }
        playback.request = PlayerMediaSelection(playback.descriptor, adjacent: adjacent)
        if surface == .player, playback.state.isPlayingRemote, playback.kind == .image {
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
            let recovery = PlayerStaticImageRecovery(cache: dependencies.media.cache)
            self?.staticImageRecovery = recovery
            recovery.start(for: descriptor) { [weak self] image in
                self?.showImage(image, for: descriptor, original: true)
            }
            let pending = self?.thumbnailTask
            await pending?.value
            guard !Task.isCancelled, let self, let playback, displayedWidth == 0 else { return }
            cancelThumbnailLoad()
            fileUnavailable(playback)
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
            fileUnavailable(item)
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
        if item.state.source == .local || item.state.source == .retryingFile,
           dependencies.media.knownFile(item.descriptor) == nil {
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
            guard local || item.fileLoad != nil else { return fileUnavailable(item) }
            localMedia.clearPresentation()
            if local { item.state.invalidateFailedVersion() }
            if item.state.needsLocalPlayback {
                if let image = item.preview { publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom) }
                showPreview(item)
            }
            if item.fileLoad == .preparingReplacement { return fileUnavailable(item) }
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
        localMedia.files.resolve(
            item.descriptor, policy: directly || surface == .externalDisplay ? .download : .playbackWindow,
            recheckingDisk: directly, discarding: failed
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
                    if item.state.needsLocalPlayback || (newRevision && item.state.isRemote) {
                        item.fileLoad = .preparing
                    }
                }
                localMedia.prepare(item.descriptor, at: revision)
            case .waiting: break
            case .failed: fileUnavailable(item)
            }
        }
    }

    private func fileUnavailable(_ item: WebPlayback) {
        item.fileLoad = nil
        localMedia.cancel()
        apply(item.state.recover(.fileUnavailable, for: item.fallbackSelection), to: item)
    }

    private func apply(_ recovery: Playback.Recovery, to item: WebPlayback) {
        switch recovery {
        case .ignore:
            break
        case .resolveInterruption:
            resolveReplacement(nil, for: item)
        case .waitForFile:
            renderer.hideArtworkError()
        case let .replacement(revision):
            renderer.invalidateWebMediaLoad()
            if surface == .player { item.fileLoad = .preparing }
            localMedia.prepare(item.descriptor, at: revision)
        case let .fallback(id, fallback):
            showFallback(fallback, id: id, for: item)
        case let .retry(attempt):
            showUnavailable(item, attempt: attempt)
        }
    }

    private func showUnavailable(_ item: WebPlayback, attempt: UUID) {
        guard surface == .player else {
            if item.preview == nil { onMediaUnavailable() }
            return
        }
        renderer.showMediaUnavailable { [weak self, weak item] in
            guard let self, let item, playback === item else { return }
            item.state.retry(attempt, waitingForFile: item.retriesWithFile) { retry(item, discarding: $0) }
        }
        if item.state.isStalled {
            renderer.observeVideoProgress(after: item.state.startTime) { [weak self, weak item] in
                guard let self, let item, playback === item,
                      item.state.resumeStream(insteadOfRetrying: attempt) else { return }
                keepRemoteMedia(item)
            }
        }
    }

    private func retry(_ item: WebPlayback, discarding failed: PlayerMediaFileVersion?) {
        if !item.retriesWithFile {
            renderer.invalidateWebMediaLoad()
            if item.kind == .video { return fileUnavailable(item) }
            return render(.downloadable(item.request))
        }
        localMedia.reset()
        item.fileLoad = nil
        showPreview(item)
        requestFile(item, directly: true, discarding: failed)
    }

    private func showFallback(_ fallback: PlayerMediaPresentation.Fallback, id: UUID, for item: WebPlayback) {
        renderer.renderWebMedia(fallback.html, contentKind: item.kind, location: .inline, provisionalImage: item.preview) {
            [weak self, weak item] outcome in
            guard let self, let item, playback === item else { return false }
            guard outcome.isPresented else {
                let recovery = item.state.recover(
                    .fallbackFailed(id, filePending: surface == .player && item.fileLoad != nil),
                    for: item.fallbackSelection
                )
                apply(recovery, to: item)
                if case .retry = recovery, item.state.failedVersion != nil { resolveMedia(item) }
                return false
            }
            guard item.state.fallbackPresented(id) else { return false }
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
                apply(item.state.recover(.fallbackStalled(id), for: item.fallbackSelection), to: item)
            }
        }
    }

    private func keepRemoteMedia(_ item: WebPlayback) {
        localMedia.cancel()
        renderer.hideArtworkError()
        finishPresentation(item)
        guard item.kind == .video else { return }
        item.state.observeVideo(on: renderer) { [weak self, weak item] interruption in
            guard let self, let item, playback === item else { return }
            if interruption.isStall {
                if surface == .player, item.descriptor.url.scheme != "data" {
                    requestFile(item, directly: true)
                    return
                }
            } else {
                preparePreview(for: item)
                if let load = localMedia.preparedReplacement() {
                    return presentLocalMedia(load)
                }
                if surface == .player, item.fileLoad != nil, item.preview != nil {
                    showPreview(item)
                }
            }
            resolveMedia(item)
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
        if load.version == item.state.failedVersion, item.state.isStalled {
            return fileUnavailable(item)
        }
        resolveReplacement(load, for: item)
    }

    private func resolveReplacement(_ load: PlayerLocalMedia.Load?, for item: WebPlayback) {
        let previous = item.state.source
        localMedia.resolveReplacement(
            load, using: item.state, waitForFileOnStall: surface == .externalDisplay
        ) { [weak self, weak item] result in
            guard let self, let item, playback === item else { return }
            switch result {
            case .play:
                guard let load else { return }
                if case let .interrupted(_, interruption) = previous {
                    if interruption.isStall { preparePreview(for: item) }
                    if item.preview == nil { onWaitingForFile() }
                }
                presentFile(load, for: item)
            case .resumed:
                keepRemoteMedia(item)
            case .ignore, .unavailable:
                if load != nil {
                    item.fileLoad = nil
                    localMedia.cancel()
                }
                guard result == .unavailable else { return }
                if !item.state.isStalled, item.preview != nil { showPreview(item) }
                let event = Playback.RecoveryEvent.replacementUnavailable(keepStream: surface == .player)
                apply(item.state.recover(event, for: item.fallbackSelection), to: item)
            }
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
            let html = PlayerMediaHTML.createVideoHTML(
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
            if let failure = outcome.failure {
                localFailure(load, for: item, failure: failure)
                return false
            }
            item.state.localPresented()
            finishPresentation(item)
            if surface == .externalDisplay { publishContentMetrics(.viewport) }
            localMedia.refreshPreload(item.request.adjacentImage)
            if item.kind == .video {
                item.state.observeVideo(on: renderer) { [weak self, weak item] interruption in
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
        let recovery = localMedia.recover(
            load, failure: failure, using: item.state, for: item.fallbackSelection,
            policy: surface == .player && item.preview != nil ? .preferRetry : .allowFallback
        )
        if case .ignore = recovery { return }
        if case .replacement = recovery { return apply(recovery, to: item) }
        item.fileLoad = nil
        localMedia.cancel()
        if case .retry = recovery, let image = item.preview {
            publishContentMetrics(.staticImage(image.size), policy: .preserveActiveZoom)
            showPreview(item)
        }
        apply(recovery, to: item)
        if case .retry = recovery, case .media(.some) = failure { resolveMedia(item) }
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
