// ∅ 2026 lil org

import AppKit
import WebKit

enum MacPlayerMediaRenderMode {
    case active
    case transitionDestination
    case preview

    var canDemandLoad: Bool {
        self != .preview
    }

    var managesDownloadWindow: Bool {
        self == .active
    }
}

final class MacPlayerMediaContainerView: NSView {

    private enum ZoomTuning {
        static let minimumScale: CGFloat = 1
        static let maximumScale: CGFloat = 4
        static let doubleTapScale: CGFloat = 2.5
        static let resetTolerance: CGFloat = 0.01
        static let edgePaginationTolerance: CGFloat = 2
        static let horizontalIntentRatio: CGFloat = 1.15
    }

    nonisolated private enum WebMediaKind: Hashable, Sendable {
        case image, video, html
    }

    private enum WebMediaFallback: Equatable {
        case remote, waitingForFile
        case resumingVideo(at: TimeInterval)
    }

    private enum ZoomContentLayout: Equatable {
        case viewport
        case staticImage(CGSize)
        /// A web page composed at a fixed aspect ratio and letterboxed, rather than
        /// stretched to the viewport. Web generative pieces are authored for a
        /// specific shape, so this is how iOS presents them.
        case fittedWebContent(CGSize)
    }

    private enum ZoomAllowedContent: Equatable {
        case fullContent
        case nativeMetalCard
    }

    private typealias LocalMediaFileVersion = PlayerMediaMetadata.FileVersion

    nonisolated private struct LocalWebPreparationIdentity: Hashable, Sendable {
        let context: WebMediaContext
        let fileURL: URL
        let nextFileURL: URL?
        let generation: UInt
    }

    private struct VideoSizeLoad {
        let request: LocalMediaFileVersion
        let task: Task<Void, Never>
    }

    private struct LocalWebPreparationLoad {
        let identity: LocalWebPreparationIdentity
        let task: Task<Void, Never>
    }

    nonisolated private struct WebMediaContext: Hashable, Sendable {
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        let adjacentDescriptor: CollectionCatalogDownloadableMediaDescriptor?
        let mediaKind: WebMediaKind
    }

    private weak var playerMenuDelegate: PlayerMenuDelegate?
    private let mediaCache: DownloadableMediaCache
    private let zoomScrollView = MacPlayerZoomScrollView()
    private let zoomContentView = MacPlayerZoomContentView()
    private var openingThumbnail: MacPlayerCardTransitionCanvas?
    private var imageView: AspectFitImageView?
    private var webView: PlayerWebView?
    private var webViewWidthConstraint: NSLayoutConstraint?
    private var webViewHeightConstraint: NSLayoutConstraint?
    private var nativeMetalCardView: NativeMetalCardView?
    private var currentToken: GeneratedToken?
    private var currentTokenContext: PlayerTokenContext?
    private var currentDownloadableMediaWindow: PlayerDownloadableMediaWindow?
    private var renderMode: MacPlayerMediaRenderMode?
    private var representedImageDescriptor: CollectionCatalogDownloadableMediaDescriptor?
    private var displayedImageVariant: DownloadableMediaImageDecodeVariant?
    private var activeImageLoadTask: Task<Void, Never>?
    private var staticImageRecovery: PlayerStaticImageRecovery?
    private var activeFileLoadId: UUID?
    private var activeFileLoadTask: Task<Void, Never>?
    private var htmlDocumentRenderId: UUID?
    private var htmlDocumentRenderTask: Task<Void, Never>?
    private var localWebPreparationLoad: LocalWebPreparationLoad?
    private var localWebGeneration: UInt = 0
    private var webMediaContext: WebMediaContext?
    private var webMediaFallback: WebMediaFallback?
    private var isDownloadableMediaCacheObserverInstalled = false
    private var pendingLocalWebVersion: LocalMediaFileVersion?
    private var renderedLocalWebVersion: LocalMediaFileVersion?
    private var renderedNextLocalWebVersion: LocalMediaFileVersion?
    private var pendingNextLocalWebVersion: LocalMediaFileVersion?
    private var webViewMayContainContent = false
    private var laidOutZoomViewportSize: CGSize = .zero
    private var videoSizeLoad: VideoSizeLoad?
    private var cachedVideoSizes = PlayerMediaMetadata.VideoSizeCache()
    private var isNativeMagnifyGestureActive = false
    private var isContentSuspended = false
    private var activeZoomAnimationCount = 0
    private var zoomContentLayout: ZoomContentLayout = .viewport
    private var zoomAllowedContent: ZoomAllowedContent = .fullContent
    private var lastPlayerMenuEventNumber: Int?
    private var lastZoomToggleEventNumber: Int?
    private let downloadableMediaWindowOwnerId = UUID()
    init(playerMenuDelegate: PlayerMenuDelegate?, mediaCache: DownloadableMediaCache = .shared) {
        self.playerMenuDelegate = playerMenuDelegate
        self.mediaCache = mediaCache
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        zoomScrollView.eventDelegate = self
        zoomScrollView.constrainVisibleRect = { [weak self] proposedRect in
            self?.constrainedZoomVisibleRect(proposedRect) ?? proposedRect
        }
        zoomScrollView.automaticallyAdjustsContentInsets = false
        zoomScrollView.drawsBackground = false
        zoomScrollView.hasHorizontalScroller = false
        zoomScrollView.hasVerticalScroller = false
        zoomScrollView.autohidesScrollers = true
        zoomScrollView.borderType = .noBorder
        zoomScrollView.horizontalScrollElasticity = .none
        zoomScrollView.verticalScrollElasticity = .none
        zoomScrollView.allowsMagnification = true
        zoomScrollView.minMagnification = ZoomTuning.minimumScale
        zoomScrollView.maxMagnification = ZoomTuning.maximumScale
        zoomContentView.wantsLayer = true
        zoomContentView.layer?.backgroundColor = NSColor.clear.cgColor
        zoomScrollView.documentView = zoomContentView
        addSubview(zoomScrollView)
        installPlayerMenuGesture(on: self)
        installPlayerMenuGesture(on: zoomScrollView)
        installPlayerMenuGesture(on: zoomContentView)
        installPlayerZoomGestures(on: self)
        installPlayerZoomGestures(on: zoomScrollView)
        installPlayerZoomGestures(on: zoomContentView)
    }

    required init?(coder: NSCoder) {
        fatalError("yo")
    }

    isolated deinit {
        cleanup()
    }

    override var bounds: NSRect {
        didSet {
            updateZoomViewportLayoutIfNeeded()
        }
    }

    override var frame: NSRect {
        didSet {
            updateZoomViewportLayoutIfNeeded()
        }
    }

    override func layout() {
        super.layout()
        updateZoomViewportLayoutIfNeeded()
    }

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        handleNativeSmartMagnify(event)
    }

    override func magnify(with event: NSEvent) {
        zoomScrollView.magnify(with: event)
    }

    override func swipe(with event: NSEvent) {
        nextResponder?.swipe(with: event)
    }

    func updatePlayerMenuDelegate(_ playerMenuDelegate: PlayerMenuDelegate?) {
        self.playerMenuDelegate = playerMenuDelegate
        webView?.updatePlayerMenuDelegate(playerMenuDelegate)
    }

    func showOpeningThumbnail(_ image: NSImage?, for token: GeneratedToken) {
        guard currentToken == token, displayedImageVariant == nil else { return }
        removeOpeningThumbnail()
        let preview = MacPlayerCardTransitionCanvas(frame: zoomContentView.bounds)
        preview.setAccessibilityHidden(true)
        preview.setBackdropColor(MacPlayerBackgroundColor.color(forCollectionId: token.fullCollectionId))
        zoomContentView.addSubview(preview)
        preview.begin(
            image: image,
            usesNativeMetalCardCornerMask: token.nativeMetalCardRenderKind != nil,
            backdropAlpha: 1
        )
        openingThumbnail = preview
        if token.nativeMetalCardRenderKind != nil {
            waitForCardPresentation()
        } else if let webView, !webView.isHidden {
            waitForWebPresentation(webView)
        }
    }

    private func waitForCardPresentation() {
        guard let preview = openingThumbnail else { return }
        nativeMetalCardView?.whenContentPresented { [weak self, weak preview] in
            guard let self, let preview, self.openingThumbnail === preview else { return }
            self.removeOpeningThumbnail()
        }
    }

    private func waitForWebPresentation(_ webView: PlayerWebView) {
        let preview = openingThumbnail
        guard preview != nil || webMediaFallback == .remote else { return }
        webView.onArtworkPresentation = { [weak self, weak preview] state in
            guard let self, self.openingThumbnail === preview else { return }
            switch state {
            case .pending:
                preview?.isHidden = false
            case .ready:
                if let size = self.presentedRemoteMediaSize {
                    self.setZoomContentLayout(.staticImage(size))
                }
                self.removeOpeningThumbnail()
            case .failed:
                preview?.isHidden = true
            }
        }
    }

    private func removeOpeningThumbnail() {
        webView?.onArtworkPresentation = nil
        openingThumbnail?.removeFromSuperview()
        self.openingThumbnail = nil
    }

    func render(
        _ token: GeneratedToken,
        mode: MacPlayerMediaRenderMode,
        downloadableMediaWindow: PlayerDownloadableMediaWindow?,
        adjacentDescriptor: CollectionCatalogDownloadableMediaDescriptor?
    ) {
        isContentSuspended = false
        let tokenChanged = currentToken != token
        let modeChanged = renderMode != mode
        let mediaWindowChanged = currentDownloadableMediaWindow != downloadableMediaWindow
        let previewChanged = !mode.managesDownloadWindow && webMediaContext?.adjacentDescriptor != adjacentDescriptor
        guard tokenChanged || modeChanged || mediaWindowChanged || previewChanged else { return }

        if tokenChanged {
            removeOpeningThumbnail()
            webMediaFallback = nil
        }
        staticImageRecovery = nil
        currentToken = token
        renderMode = mode
        currentDownloadableMediaWindow = downloadableMediaWindow

        if tokenChanged || modeChanged {
            cancelImageLoad()
            resetZoom(animated: false)
        }

        if tokenChanged || !mode.canDemandLoad {
            if isShowingStaticImageFallback {
                hideWebView()
                representedImageDescriptor = nil
            }
            activeFileLoadId = nil
            activeFileLoadTask?.cancel()
            activeFileLoadTask = nil
        }

        if !mode.managesDownloadWindow {
            clearManagedDownloadableMediaWindow()
        }

        let previousContext = currentTokenContext
        let tokenContext = CollectionCatalog.tokenContext(for: token)
        currentTokenContext = tokenContext
        if tokenChanged, mode == .transitionDestination,
           token.nativeMetalCardRenderKind == nil, token.media?.isStaticImage != true {
            // A queued slide can reuse the outgoing WebKit surface before its blank load commits.
            hideImageView()
            hideWebView()
            clearWebMediaContext()
            let thumbnail = tokenContext.flatMap {
                CollectionCatalog.collectionBrowseThumbnailDescriptor(
                    specificCollectionId: $0.collectionId, tokenIndex: $0.tokenIndex
                )
            }.flatMap { mediaCache.sharpestCachedDecodedImageEntry(for: $0)?.image }
            showOpeningThumbnail(thumbnail, for: token)
        }
        let direction = Self.prefetchDirection(from: previousContext, to: tokenContext)
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        switch token.content {
        case let .nativeCard(kind):
            clearWebMediaContext()
            clearManagedDownloadableMediaWindow()
            renderNativeMetalCard(token, renderKind: kind)
            return
        case let .web(source):
            clearManagedDownloadableMediaWindow()
            renderWebContent(source, layout: webGenerativeWebContentLayout(for: token, context: tokenContext))
            return
        case let .downloadable(media):
            descriptor = media
        }

        if mode.managesDownloadWindow {
            if let downloadableMediaWindow {
                prepareDownloadableMediaWindow(downloadableMediaWindow)
            } else {
                prepareDownloadableMediaWindow(context: tokenContext, direction: direction)
            }
        }

        switch descriptor.media {
        case .staticImage:
            clearWebMediaContext()
            renderImage(descriptor, mode: mode)
            if modeChanged, mode == .active, isShowingStaticImageFallback {
                webView?.ensureImageFallback(descriptor.fallbackHTML) { [weak self] in
                    guard let self, self.renderMode == .active, self.isShowingStaticImageFallback,
                          self.representedImageDescriptor == descriptor else { return }
                    self.webView?.retryFailedImageFallback(expectedURL: descriptor.url.absoluteString)
                }
            }
        case .animatedImage:
            renderDownloadableWebMedia(
                descriptor,
                adjacentDescriptor: mode.managesDownloadWindow && downloadableMediaWindow == nil
                    ? DownloadableMediaCache.adjacentDescriptor(for: tokenContext, direction: direction)
                    : adjacentDescriptor,
                mediaKind: .image,
                mode: mode
            )
        case .video:
            renderDownloadableWebMedia(descriptor, mediaKind: .video, mode: mode)
        case .html:
            renderDownloadableWebMedia(descriptor, mediaKind: .html, mode: mode)
        }
    }

    func suspendContent(keepingCardDownloads: Bool = false) {
        guard !isContentSuspended else { return }
        isContentSuspended = true
        tearDownRenderedContent(keepingCardDownloads: keepingCardDownloads)
        mediaCache.suspendActiveWindow(ownerId: downloadableMediaWindowOwnerId)
    }

    func cleanup() {
        if !isContentSuspended {
            tearDownRenderedContent()
        }
        isContentSuspended = true
        clearManagedDownloadableMediaWindow()
    }

    private func tearDownRenderedContent(keepingCardDownloads: Bool = false) {
        removeOpeningThumbnail()
        staticImageRecovery = nil
        hideImageView()
        activeFileLoadTask?.cancel()
        activeFileLoadTask = nil
        activeFileLoadId = nil
        cancelVideoSizeLoad()
        isNativeMagnifyGestureActive = false
        activeZoomAnimationCount = 0
        clearWebMediaContext()
        nativeMetalCardView?.stop(keepingSharedDownloads: keepingCardDownloads)
        unloadWebContentIfNeeded()
        webView?.isHidden = true
        clearZoomContentLayout()
        currentToken = nil
        renderMode = nil
        currentDownloadableMediaWindow = nil
    }

    func resetZoomForReuse() {
        resetZoom(animated: false)
    }

    /// Animates back to fit. Used before a chrome-driven minimize, since the hero has
    /// to fly from the artwork's fitted rect, not from a magnified one hanging off
    /// the edges of the window.
    func resetZoomAnimated(completion: @MainActor @Sendable @escaping () -> Void) {
        guard isZoomed else {
            completion()
            return
        }
        resetZoom(animated: true, completion: completion)
    }

    /// True while the page is magnified, so the browser card gestures stay out of the way.
    var isZoomedIn: Bool {
        isZoomed
    }

    func relinquishNativeMagnifyGesture() {
        isNativeMagnifyGestureActive = false
    }

    /// The rect the media currently occupies on screen, in window coordinates —
    /// the macOS twin of iOS's `onePerPageCardFrame`. The hero card starts and lands
    /// here, so it has to be the artwork's rect, not the whole page.
    var displayedMediaFrameInWindow: CGRect? {
        guard window != nil else { return nil }
        if let openingThumbnail, !openingThumbnail.isHidden, let frame = openingThumbnail.cardFrameInWindow {
            return frame
        }
        if let imageView, !imageView.isHidden, let imageFrame = imageView.displayedImageFrame {
            return imageView.convert(imageFrame, to: nil)
        }

        guard bounds.width > 0, bounds.height > 0 else { return convert(bounds, to: nil) }

        let mediaRect: CGRect
        switch zoomAllowedContent {
        case .nativeMetalCard:
            // The card is drawn inset inside its viewport.
            mediaRect = NativeMetalCardLayout.cardContentRect(in: bounds.size)
        case .fullContent:
            switch zoomContentLayout {
            case .viewport:
                mediaRect = bounds
            case let .staticImage(size), let .fittedWebContent(size):
                mediaRect = MacPlayerCardGeometry.expandedFrame(for: size, in: bounds)
            }
        }

        let clamped = mediaRect.intersection(bounds)
        guard !clamped.isNull, !clamped.isEmpty else { return convert(bounds, to: nil) }
        return convert(clamped, to: nil)
    }

    private var isShowingStaticImageFallback: Bool {
        representedImageDescriptor != nil && webViewMayContainContent
    }

    private func renderImage(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        mode: MacPlayerMediaRenderMode
    ) {
        if representedImageDescriptor != descriptor {
            hideImageView()
        }

        let cache = mediaCache
        if displayedImageVariant != .full,
           let cached = cache.sharpestCachedDecodedImageEntry(for: descriptor),
           displayedImageVariant == nil || cached.variant == .full {
            displayLoadedImage(cached, for: descriptor)
        } else if representedImageDescriptor == nil {
            hideWebView()
            hideNativeMetalCardView()
            representedImageDescriptor = descriptor
            ensureImageView().isHidden = false
            let provisionalSize = PlayerCollectionBrowserSupport.fallbackImageSize(for: descriptor)
            if provisionalSize.width > 0,
               provisionalSize.height > 0,
               provisionalSize.width.isFinite,
               provisionalSize.height.isFinite {
                setZoomContentLayout(.staticImage(provisionalSize))
            }
        }

        let variant: DownloadableMediaImageDecodeVariant = mode == .active ? .full : .playbackPreview
        guard mode.canDemandLoad, displayedImageVariant?.satisfies(variant) != true else {
            cancelImageLoad()
            return
        }
        guard activeImageLoadTask == nil else { return }

        activeImageLoadTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let entry = await cache.imageEntry(
                for: descriptor,
                policy: mode == .active ? .foreground : .preservingPrefetch,
                variant: variant
            ) { [weak self] preview in
                guard let self, self.representedImageDescriptor == descriptor,
                      self.renderMode == .active, self.displayedImageVariant == nil else { return }
                self.displayLoadedImage(preview, for: descriptor)
            }
            guard !Task.isCancelled,
                  let self,
                  self.representedImageDescriptor == descriptor,
                  self.renderMode == mode else {
                return
            }

            self.activeImageLoadTask = nil
            if let entry {
                self.displayLoadedImage(entry, for: descriptor)
                return
            }

            if self.displayedImageVariant == nil {
                if self.isShowingStaticImageFallback {
                    self.webView?.ensureImageFallback(descriptor.fallbackHTML)
                } else {
                    self.renderWebContent(.html(descriptor.fallbackHTML))
                    self.representedImageDescriptor = descriptor
                }
            }
            guard mode == .active else { return }
            let recovery = PlayerStaticImageRecovery(cache: cache)
            self.staticImageRecovery = recovery
            recovery.start(for: descriptor) { [weak self, weak recovery] image in
                guard let self, let recovery, self.staticImageRecovery === recovery else { return }
                self.displayLoadedImage(.init(image: image, variant: .full), for: descriptor)
                self.staticImageRecovery = nil
            }
        }
    }

    private func cancelImageLoad() {
        activeImageLoadTask?.cancel()
        activeImageLoadTask = nil
    }

    private func displayLoadedImage(
        _ entry: DownloadableMediaImageEntry,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) {
        let preservingZoom = representedImageDescriptor == descriptor
        hideWebView()
        hideNativeMetalCardView()
        representedImageDescriptor = descriptor
        displayedImageVariant = entry.variant
        let imageView = ensureImageView()
        imageView.image = entry.image
        imageView.isHidden = false
        removeOpeningThumbnail()
        setZoomContentLayout(.staticImage(imageView.imageSize ?? entry.image.size), preservingZoom: preservingZoom)
    }

    private func renderDownloadableWebMedia(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        adjacentDescriptor: CollectionCatalogDownloadableMediaDescriptor? = nil,
        mediaKind: WebMediaKind,
        mode: MacPlayerMediaRenderMode
    ) {
        let context = WebMediaContext(
            descriptor: descriptor,
            adjacentDescriptor: adjacentDescriptor,
            mediaKind: mediaKind
        )
        if webMediaContext != context {
            activeFileLoadTask?.cancel()
            activeFileLoadTask = nil
            activeFileLoadId = nil
            cancelVideoSizeLoad()
            advanceLocalWebGeneration()
        }
        webMediaContext = context
        if mode.managesDownloadWindow {
            installDownloadableMediaCacheObserverIfNeeded()
        } else {
            removeDownloadableMediaCacheObserver()
        }
        renderAvailableLocalWebContent()
        requestLocalWebContentIfNeeded()
    }

    private var presentedRemoteMediaSize: CGSize? {
        webMediaFallback == .remote ? webView?.presentedMediaSize : nil
    }

    private func keepPlayingRemoteMedia(for context: WebMediaContext) -> Bool {
        guard presentedRemoteMediaSize != nil else { return false }
        if context.mediaKind == .video {
            webView?.observeVideoFailure { [weak self] position in
                guard let self, self.webMediaContext == context, self.webMediaFallback == .remote else { return }
                self.webMediaFallback = .resumingVideo(at: position)
                self.requestLocalWebContentIfNeeded()
            }
        }
        return true
    }

    private func renderAvailableLocalWebContent() {
        guard let context = webMediaContext else { return }

        let imageCache = mediaCache
        guard let localFileURL = imageCache.knownLocalFileURL(
            for: context.descriptor
        ) else {
            guard webMediaFallback != .remote else { return }
            cancelVideoSizeLoad()
            clearLocalWebLoadState()
            clearVisibleContentForPendingDownload()
            return
        }
        activeFileLoadTask?.cancel()
        activeFileLoadTask = nil
        activeFileLoadId = nil
        if keepPlayingRemoteMedia(for: context) { return }

        let nextLocalFileURL = context.adjacentDescriptor.flatMap {
            imageCache.knownLocalFileURL(for: $0)
        }
        let identity = LocalWebPreparationIdentity(
            context: context,
            fileURL: localFileURL,
            nextFileURL: nextLocalFileURL,
            generation: localWebGeneration
        )
        guard localWebPreparationLoad?.identity != identity else { return }

        localWebPreparationLoad?.task.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self,
                  self.localWebGeneration == identity.generation,
                  self.localWebPreparationLoad?.identity == identity,
                  self.webMediaContext == context else {
                return
            }
            async let currentVersion = LocalMediaFileVersion.load(
                fileURL: localFileURL,
                descriptor: context.descriptor
            )
            async let nextVersion = Self.localMediaFileVersion(
                fileURL: nextLocalFileURL,
                descriptor: context.adjacentDescriptor
            )
            async let imageSize = context.mediaKind == .image
                ? PlayerMediaMetadata.imageSize(at: localFileURL, allowSVGFallback: true)
                : nil
            let preparation = await (currentVersion, nextVersion, imageSize)
            guard !Task.isCancelled,
                  self.localWebGeneration == identity.generation,
                  self.localWebPreparationLoad?.identity == identity else {
                return
            }
            self.localWebPreparationLoad = nil
            guard self.webMediaContext == context,
                  imageCache.knownLocalFileURL(
                    for: context.descriptor
                  ) == localFileURL else {
                self.renderAvailableLocalWebContent()
                self.requestLocalWebContentIfNeeded()
                return
            }
            if self.keepPlayingRemoteMedia(for: context) { return }

            self.applyAvailableLocalWebContent(
                context: context,
                localContentVersion: preparation.0,
                nextLocalContentVersion: preparation.1,
                imageSize: preparation.2,
                imageCache: imageCache
            )
        }
        localWebPreparationLoad = LocalWebPreparationLoad(
            identity: identity,
            task: task
        )
    }

    private func applyAvailableLocalWebContent(
        context: WebMediaContext,
        localContentVersion: LocalMediaFileVersion,
        nextLocalContentVersion: LocalMediaFileVersion?,
        imageSize: CGSize?,
        imageCache: DownloadableMediaCache
    ) {
        let localFileURL = localContentVersion.fileURL
        let nextLocalFileURL = nextLocalContentVersion?.fileURL

        if pendingLocalWebVersion == localContentVersion { return }

        if renderedLocalWebVersion == localContentVersion {
            guard let nextLocalContentVersion else {
                pendingNextLocalWebVersion = nil
                renderedNextLocalWebVersion = nil
                return
            }
            guard renderedNextLocalWebVersion != nextLocalContentVersion else { return }
            guard pendingNextLocalWebVersion != nextLocalContentVersion else { return }

            let generation = localWebGeneration
            pendingNextLocalWebVersion = nextLocalContentVersion
            preloadWebImage(nextLocalContentVersion.fileURL) { [weak self] didPreload in
                Task { @MainActor [weak self] in
                    guard !Task.isCancelled,
                          let self,
                          self.localWebGeneration == generation,
                          self.webMediaContext == context,
                          self.renderedLocalWebVersion == localContentVersion,
                          self.pendingNextLocalWebVersion == nextLocalContentVersion else {
                        return
                    }
                    let currentNextVersion = await LocalMediaFileVersion.load(
                        fileURL: nextLocalContentVersion.fileURL,
                        descriptor: nextLocalContentVersion.descriptor
                    )
                    guard !Task.isCancelled,
                          self.localWebGeneration == generation,
                          self.webMediaContext == context,
                          self.renderedLocalWebVersion == localContentVersion,
                          self.pendingNextLocalWebVersion == nextLocalContentVersion else {
                        return
                    }

                    self.pendingNextLocalWebVersion = nil
                    guard currentNextVersion == nextLocalContentVersion else {
                        self.renderAvailableLocalWebContent()
                        return
                    }
                    guard didPreload else { return }

                    self.renderedNextLocalWebVersion = nextLocalContentVersion
                }
            }
            return
        }

        if pendingLocalWebVersion != nil || renderedLocalWebVersion != nil {
            clearLocalWebLoadState()
            webView?.invalidateRequestedContent()
        }

        let html: String
        switch context.mediaKind {
        case .image:
            if let imageSize {
                setZoomContentLayout(.staticImage(imageSize))
            } else {
                setZoomContentLayout(.viewport)
            }
            html = DownloadableTokenHTML.createImageHTML(
                imageURL: localFileURL.absoluteString,
                nextImageURL: nextLocalFileURL?.absoluteString
            )
        case .video:
            let position = if case let .resumingVideo(time) = webMediaFallback { time } else { 0.0 }
            html = DownloadableTokenHTML.createVideoHTML(videoURL: localFileURL.absoluteString, startTime: position)
        case .html:
            renderCachedHTMLDocument(
                context: context,
                imageCache: imageCache,
                localContentVersion: localContentVersion
            )
            return
        }

        renderLocalWebContent(
            html,
            context: context,
            localContentVersion: localContentVersion
        )
    }

    private func renderCachedHTMLDocument(
        context: WebMediaContext,
        imageCache: DownloadableMediaCache,
        localContentVersion: LocalMediaFileVersion
    ) {
        let fileURL = localContentVersion.fileURL
        clearVisibleContentForPendingDownload()
        pendingLocalWebVersion = localContentVersion
        cancelHTMLDocumentRender()
        let generation = localWebGeneration
        let renderId = UUID()
        htmlDocumentRenderId = renderId
        htmlDocumentRenderTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled,
                  self?.localWebGeneration == generation,
                  self?.htmlDocumentRenderId == renderId,
                  self?.webMediaContext == context,
                  self?.pendingLocalWebVersion == localContentVersion else {
                return
            }
            let baseURL = await imageCache.downloadedSourceURL(
                for: context.descriptor
            ).absoluteString
            guard !Task.isCancelled,
                  self?.localWebGeneration == generation,
                  self?.htmlDocumentRenderId == renderId,
                  self?.webMediaContext == context,
                  self?.pendingLocalWebVersion == localContentVersion else {
                return
            }
            let renderedDocument = await DownloadableTokenHTML.renderDocument(
                at: fileURL,
                baseURL: baseURL
            )
            guard !Task.isCancelled,
                  let self,
                  self.localWebGeneration == generation,
                  self.htmlDocumentRenderId == renderId,
                  await self.validateLocalWebContentResult(
                    localContentVersion,
                    context: context,
                    generation: generation
                  ) else { return }

            self.htmlDocumentRenderId = nil
            self.htmlDocumentRenderTask = nil

            guard let renderedDocument else {
                self.showHTMLDownloadError(for: context, unreadableVersion: localContentVersion)
                return
            }

            if let viewportSize = renderedDocument.viewportSize {
                self.setZoomContentLayout(.staticImage(viewportSize))
            } else {
                self.setZoomContentLayout(.viewport)
            }
            self.renderLocalWebContent(
                renderedDocument.html,
                context: context,
                localContentVersion: localContentVersion
            )
        }
    }

    private func renderLocalWebContent(
        _ html: String,
        context: WebMediaContext,
        localContentVersion: LocalMediaFileVersion
    ) {
        webMediaFallback = nil
        let generation = localWebGeneration
        pendingLocalWebVersion = localContentVersion
        if context.mediaKind == .video {
            loadVideoSizeIfNeeded(request: localContentVersion)
        }
        let webView = prepareWebView(isEmpty: html.isEmpty)
        let finish: (Bool) -> Void = { [weak self] succeeded in
            Task { @MainActor [weak self] in
                guard let self,
                      await self.validateLocalWebContentResult(
                        localContentVersion,
                        context: context,
                        generation: generation
                      ) else { return }

                if succeeded {
                    self.clearLocalWebLoadState()
                    self.renderedLocalWebVersion = localContentVersion
                    self.renderAvailableLocalWebContent()
                } else if context.mediaKind == .html {
                    self.showHTMLDownloadError(for: context)
                } else {
                    self.clearLocalWebLoadState()
                    self.showRemoteWebMedia(for: context)
                }
            }
        }

        let retry: () -> Void = { [weak self] in
            guard let self, self.webMediaContext?.descriptor == localContentVersion.descriptor,
                  self.pendingLocalWebVersion == localContentVersion
                    || self.renderedLocalWebVersion == localContentVersion else { return }
            self.cancelVideoSizeLoad()
            self.clearLocalWebLoadState()
            self.webMediaFallback = .waitingForFile
            self.requestLocalWebContentIfNeeded(discarding: localContentVersion)
        }
        if context.mediaKind == .html {
            webView.loadInlineArtwork(
                html,
                onPresentationRetry: retry,
                onSuccess: { finish(true) },
                onFailure: { finish(false) }
            )
        } else {
            webView.loadLocalHTMLString(
                html,
                htmlDirectoryURL: mediaCache.webViewHTMLDirectoryURL,
                allowingReadAccessTo: mediaCache.webViewReadAccessURL,
                onPresentationRetry: retry,
                onSuccess: { finish(true) },
                onFailure: { finish(false) }
            )
        }
    }

    @concurrent
    nonisolated private static func localMediaFileVersion(
        fileURL: URL?,
        descriptor: CollectionCatalogDownloadableMediaDescriptor?
    ) async -> LocalMediaFileVersion? {
        guard let fileURL, let descriptor else { return nil }
        return await LocalMediaFileVersion.load(
            fileURL: fileURL,
            descriptor: descriptor
        )
    }

    private func validateLocalWebContentResult(
        _ localContentVersion: LocalMediaFileVersion,
        context: WebMediaContext,
        generation: UInt
    ) async -> Bool {
        guard localWebGeneration == generation,
              webMediaContext == context,
              pendingLocalWebVersion == localContentVersion else {
            return false
        }

        let currentVersion = await Self.localMediaFileVersion(
            fileURL: mediaCache.knownLocalFileURL(
                for: context.descriptor
            ),
            descriptor: context.descriptor
        )
        guard !Task.isCancelled,
              localWebGeneration == generation,
              webMediaContext == context,
              pendingLocalWebVersion == localContentVersion else {
            return false
        }
        guard currentVersion != localContentVersion else { return true }

        clearLocalWebLoadState()
        webView?.invalidateRequestedContent()
        renderAvailableLocalWebContent()
        requestLocalWebContentIfNeeded()
        return false
    }

    private func requestLocalWebContentIfNeeded(discarding failedVersion: LocalMediaFileVersion? = nil) {
        guard let context = webMediaContext else {
            return
        }
        if failedVersion == nil, mediaCache.knownLocalFileURL(for: context.descriptor) != nil {
            renderAvailableLocalWebContent()
            return
        }
        guard activeFileLoadId == nil else { return }

        let fileLoadId = UUID()
        activeFileLoadId = fileLoadId
        activeFileLoadTask = Task { @MainActor [weak self, mediaCache] in
            if let failedVersion, self?.renderMode?.canDemandLoad == true {
                await mediaCache.discardFailedWebMedia(failedVersion)
            }
            let existingFileURL = await mediaCache.existingFileURL(
                for: context.descriptor
            )
            guard !Task.isCancelled,
                  self?.webMediaContext == context,
                  self?.activeFileLoadId == fileLoadId else {
                return
            }

            if existingFileURL != nil {
                guard let self else { return }
                self.activeFileLoadTask = nil
                self.activeFileLoadId = nil
                self.renderAvailableLocalWebContent()
                return
            }

            guard self?.renderMode?.canDemandLoad == true else {
                self?.activeFileLoadTask = nil
                self?.activeFileLoadId = nil
                return
            }

            let fileURL = await mediaCache.file(for: context.descriptor)
            guard !Task.isCancelled,
                  let self,
                  self.webMediaContext == context,
                  self.activeFileLoadId == fileLoadId else {
                return
            }

            self.activeFileLoadTask = nil
            self.activeFileLoadId = nil
            guard fileURL != nil else {
                self.renderWebMediaFallback(for: context)
                return
            }

            self.renderAvailableLocalWebContent()
        }
    }

    private func renderWebMediaFallback(for context: WebMediaContext) {
        guard webMediaContext == context else { return }
        if context.mediaKind == .html {
            showHTMLDownloadError(for: context)
            return
        }
        if mediaCache.knownLocalFileURL(for: context.descriptor) != nil {
            renderAvailableLocalWebContent()
            return
        }
        showRemoteWebMedia(for: context)
    }

    private func showRemoteWebMedia(for context: WebMediaContext) {
        guard webMediaFallback != .remote else { return }
        webMediaFallback = .remote
        setZoomContentLayout(.viewport)
        displayWebContent(.html(context.descriptor.fallbackHTML))
    }

    private func showHTMLDownloadError(for context: WebMediaContext, unreadableVersion: LocalMediaFileVersion? = nil) {
        clearLocalWebLoadState()
        webMediaFallback = .waitingForFile
        setZoomContentLayout(.viewport)
        prepareWebView(isEmpty: true).showArtworkDownloadError { [weak self] in
            guard let self, self.webMediaContext == context else { return }
            self.requestLocalWebContentIfNeeded(discarding: unreadableVersion)
        }
    }

    private func preloadWebImage(_ imageURL: URL, completion: ((Bool) -> Void)? = nil) {
        guard let webView else {
            completion?(false)
            return
        }

        webView.callAsyncJavaScript(
            DownloadableTokenHTML.preloadImageJavaScript(imageURL: imageURL),
            arguments: [:],
            in: nil,
            in: .page
        ) { result in
            switch result {
            case .success(let value):
                completion?((value as? Bool) == true)
            case .failure:
                completion?(false)
            }
        }
    }

    private func renderWebContent(_ source: ArtworkSource, layout: ZoomContentLayout = .viewport) {
        clearWebMediaContext()
        setZoomContentLayout(layout)
        displayWebContent(source)
    }

    /// Web generative pieces are authored for a specific aspect ratio; iOS
    /// letterboxes them rather than stretching them to the viewport. Everything else —
    /// including the fallback HTML a downloadable token falls back to — fills the
    /// viewport as before.
    private func webGenerativeWebContentLayout(
        for token: GeneratedToken,
        context: PlayerTokenContext?
    ) -> ZoomContentLayout {
        guard let context,
              token.isWebGenerative,
              let aspectRatio = CollectionCatalog.collectionBrowseThumbnailDescriptor(
                specificCollectionId: context.collectionId,
                tokenIndex: context.tokenIndex
              )?.aspectRatio else {
            return .viewport
        }

        let size = aspectRatio.size
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
            return .viewport
        }
        return .fittedWebContent(size)
    }

    private func displayWebContent(_ source: ArtworkSource) {
        prepareWebView(isEmpty: source.isEmpty).loadArtwork(source)
    }

    private func prepareWebView(isEmpty: Bool) -> PlayerWebView {
        hideImageView()
        hideNativeMetalCardView()
        let webView = ensureWebView()
        webView.allowsDependencyDownloads = renderMode?.canDemandLoad == true
            || currentToken?.fullCollectionId == MacNavigationModel.shared.session?.playerModel.currentToken.fullCollectionId
        webViewMayContainContent = !isEmpty
        webView.isHidden = false
        waitForWebPresentation(webView)
        return webView
    }

    private func renderNativeMetalCard(_ token: GeneratedToken, renderKind: NativeMetalCardRenderKind) {
        hideImageView()
        hideWebView()
        let cardView = ensureNativeMetalCardView()
        setZoomContentLayout(.viewport, allowedContent: .nativeMetalCard)
        cardView.display(tokenId: token.id, renderKind: renderKind, prefetch: renderMode == .active)
        waitForCardPresentation()
    }

    private func prepareDownloadableMediaWindow(
        context: PlayerTokenContext?,
        direction: DownloadableMediaCache.PrefetchDirection
    ) {
        guard let context else { return }

        mediaCache.prepareWindow(
            for: context,
            ownerId: downloadableMediaWindowOwnerId,
            direction: direction,
            ownership: .cooperative(.macPlayerPager)
        )
    }

    private func prepareDownloadableMediaWindow(_ window: PlayerDownloadableMediaWindow) {
        mediaCache.prepareWindow(
            window,
            ownerId: downloadableMediaWindowOwnerId,
            ownership: .cooperative(.macPlayerPager)
        )
    }

    private func clearManagedDownloadableMediaWindow() {
        mediaCache.clearActiveWindow(ownerId: downloadableMediaWindowOwnerId)
    }

    private func ensureImageView() -> AspectFitImageView {
        if let imageView {
            return imageView
        }

        let imageView = AspectFitImageView()
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.clear.cgColor
        imageView.translatesAutoresizingMaskIntoConstraints = false
        installPlayerMenuGesture(on: imageView)
        installPlayerZoomGestures(on: imageView)
        addSubviewFillingZoomContent(imageView)
        self.imageView = imageView
        return imageView
    }

    private func ensureWebView() -> PlayerWebView {
        if let webView {
            updateZoomViewportLayoutIfNeeded()
            return webView
        }

        let webView = PlayerWebView.make(playerMenuDelegate: playerMenuDelegate)
        webView.passesPlayerGesturesThrough = true
        webView.translatesAutoresizingMaskIntoConstraints = false
        installPlayerZoomGestures(on: webView)
        zoomContentView.addSubview(webView, positioned: .below, relativeTo: openingThumbnail)
        let widthConstraint = webView.widthAnchor.constraint(equalToConstant: 0)
        let heightConstraint = webView.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            webView.centerXAnchor.constraint(equalTo: zoomContentView.centerXAnchor),
            webView.centerYAnchor.constraint(equalTo: zoomContentView.centerYAnchor),
            widthConstraint,
            heightConstraint
        ])
        webViewWidthConstraint = widthConstraint
        webViewHeightConstraint = heightConstraint
        self.webView = webView
        updateZoomViewportLayoutIfNeeded()
        return webView
    }

    private func ensureNativeMetalCardView() -> NativeMetalCardView {
        if let nativeMetalCardView {
            return nativeMetalCardView
        }

        let cardView = NativeMetalCardView()
        cardView.isHidden = true
        cardView.translatesAutoresizingMaskIntoConstraints = false
        installPlayerMenuGesture(on: cardView)
        installPlayerZoomGestures(on: cardView)
        cardView.subviews.forEach(installPlayerMenuGesture)
        cardView.subviews.forEach(installPlayerZoomGestures)
        addSubviewFillingZoomContent(cardView)
        nativeMetalCardView = cardView
        return cardView
    }

    private func installPlayerMenuGesture(on view: NSView) {
        let rightClickGestureRecognizer = NSClickGestureRecognizer(target: self, action: #selector(handleRightClick(_:)))
        rightClickGestureRecognizer.buttonMask = 0x2
        view.addGestureRecognizer(rightClickGestureRecognizer)
    }

    private func installPlayerZoomGestures(on view: NSView) {
        let doubleClickGestureRecognizer = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
        doubleClickGestureRecognizer.buttonMask = 0x1
        doubleClickGestureRecognizer.numberOfClicksRequired = 2
        view.addGestureRecognizer(doubleClickGestureRecognizer)
    }

    @objc private func handleRightClick(_ gestureRecognizer: NSClickGestureRecognizer) {
        guard gestureRecognizer.state == .ended else { return }
        guard shouldHandleCurrentMouseEvent(lastHandledEventNumber: &lastPlayerMenuEventNumber) else { return }
        playerMenuDelegate?.popUpMenu(view: gestureRecognizer.view ?? self)
    }

    @objc private func handleDoubleClick(_ gestureRecognizer: NSClickGestureRecognizer) {
        guard gestureRecognizer.state == .ended else { return }
        guard shouldHandleCurrentMouseEvent(lastHandledEventNumber: &lastZoomToggleEventNumber) else { return }

        toggleZoom(at: gestureRecognizer.location(in: self), animated: true)
    }

    private func addSubviewFillingZoomContent(_ subview: NSView) {
        zoomContentView.addSubview(subview)
        NSLayoutConstraint.activate([
            subview.topAnchor.constraint(equalTo: zoomContentView.topAnchor),
            subview.leadingAnchor.constraint(equalTo: zoomContentView.leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: zoomContentView.trailingAnchor),
            subview.bottomAnchor.constraint(equalTo: zoomContentView.bottomAnchor)
        ])
    }

    private func hideImageView() {
        cancelImageLoad()
        representedImageDescriptor = nil
        displayedImageVariant = nil
        imageView?.isHidden = true
        imageView?.image = nil
    }

    private func hideWebView() {
        unloadWebContentIfNeeded()
        webView?.isHidden = true
    }

    private func hideNativeMetalCardView() {
        nativeMetalCardView?.stop()
        nativeMetalCardView?.isHidden = true
    }

    private func clearWebMediaContext() {
        webMediaFallback = nil
        activeFileLoadTask?.cancel()
        activeFileLoadTask = nil
        activeFileLoadId = nil
        cancelVideoSizeLoad()
        webMediaContext = nil
        clearLocalWebLoadState()
        removeDownloadableMediaCacheObserver()
    }

    private func clearLocalWebLoadState() {
        advanceLocalWebGeneration()
        cancelHTMLDocumentRender()
        pendingLocalWebVersion = nil
        renderedLocalWebVersion = nil
        renderedNextLocalWebVersion = nil
        pendingNextLocalWebVersion = nil
    }

    private func cancelHTMLDocumentRender() {
        htmlDocumentRenderId = nil
        htmlDocumentRenderTask?.cancel()
        htmlDocumentRenderTask = nil
    }

    private func advanceLocalWebGeneration() {
        localWebGeneration &+= 1
        localWebPreparationLoad?.task.cancel()
        localWebPreparationLoad = nil
    }

    private func clearVisibleContentForPendingDownload() {
        hideImageView()
        hideNativeMetalCardView()
        hideWebView()
        setZoomContentLayout(.viewport)
    }

    private func unloadWebContentIfNeeded() {
        guard webViewMayContainContent else {
            webView?.invalidateRequestedContent()
            return
        }

        webView?.unloadContent()
        webViewMayContainContent = false
    }

    private func installDownloadableMediaCacheObserverIfNeeded() {
        guard !isDownloadableMediaCacheObserverInstalled else { return }

        mediaCache.notificationCenter.addObserver(
            self,
            selector: #selector(downloadableMediaCacheFileAvailabilityDidChange(_:)),
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
        )
        isDownloadableMediaCacheObserverInstalled = true
    }

    @objc private func downloadableMediaCacheFileAvailabilityDidChange(_ notification: Notification) {
        guard !isContentSuspended, renderMode?.managesDownloadWindow == true,
              let context = webMediaContext else { return }
        if webMediaFallback != nil {
            guard notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable,
                  mediaCache.fileAvailabilityChange(notification, affects: context.descriptor),
                  mediaCache.knownLocalFileURL(for: context.descriptor) != nil else { return }
            renderAvailableLocalWebContent()
            return
        }
        guard mediaCache.fileAvailabilityChange(
            notification, affects: context.descriptor, or: context.adjacentDescriptor
        ) else { return }
        if pendingLocalWebVersion == nil,
           pendingNextLocalWebVersion == nil {
            advanceLocalWebGeneration()
        } else {
            localWebPreparationLoad?.task.cancel()
            localWebPreparationLoad = nil
        }
        renderAvailableLocalWebContent()
        requestLocalWebContentIfNeeded()
    }

    private func removeDownloadableMediaCacheObserver() {
        guard isDownloadableMediaCacheObserverInstalled else { return }

        mediaCache.notificationCenter.removeObserver(
            self,
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil
        )
        isDownloadableMediaCacheObserverInstalled = false
    }

    private static func prefetchDirection(
        from previousContext: PlayerTokenContext?,
        to newContext: PlayerTokenContext?
    ) -> DownloadableMediaCache.PrefetchDirection {
        guard let previousContext,
              let newContext,
              previousContext.collectionId == newContext.collectionId,
              newContext.tokenIndex < previousContext.tokenIndex else {
            return .forward
        }
        return .backward
    }

    private func loadVideoSizeIfNeeded(request: LocalMediaFileVersion) {
        if let videoSizeLoad, videoSizeLoad.request != request {
            cancelVideoSizeLoad()
        }

        if let cachedSize = cachedVideoSizes[request] {
            applyVideoSizeIfCurrent(cachedSize, for: request)
            return
        }

        setZoomContentLayout(.viewport)
        guard videoSizeLoad == nil else { return }

        let fileURL = request.fileURL
        let task = Task(priority: .utility) { @MainActor [weak self, fileURL, request] in
            let size = await DownloadableMediaVideoLayout.displaySize(at: fileURL)
            guard !Task.isCancelled,
                  let self,
                  self.videoSizeLoad?.request == request else {
                return
            }

            let currentVersion = await LocalMediaFileVersion.load(
                fileURL: fileURL,
                descriptor: request.descriptor
            )
            guard !Task.isCancelled,
                  self.videoSizeLoad?.request == request else { return }
            self.videoSizeLoad = nil
            guard currentVersion == request else {
                self.clearLocalWebLoadState()
                self.webView?.invalidateRequestedContent()
                self.renderAvailableLocalWebContent()
                return
            }
            guard let size else { return }

            self.cachedVideoSizes.insert(size, for: request)
            self.applyVideoSizeIfCurrent(size, for: request)
        }

        videoSizeLoad = VideoSizeLoad(request: request, task: task)
    }

    private func applyCachedCurrentVideoSizeIfAvailable() {
        guard let context = webMediaContext,
              context.mediaKind == .video,
              let request = renderedLocalWebVersion ?? pendingLocalWebVersion,
              request.descriptor == context.descriptor else {
            return
        }

        guard let cachedSize = cachedVideoSizes[request] else { return }

        applyVideoSizeIfCurrent(cachedSize, for: request)
    }

    private func applyVideoSizeIfCurrent(_ size: CGSize, for request: LocalMediaFileVersion) {
        guard let context = webMediaContext,
              context.mediaKind == .video,
              context.descriptor == request.descriptor,
              mediaCache.knownLocalFileURL(
                for: request.descriptor
              ) == request.fileURL,
              (renderedLocalWebVersion == request || pendingLocalWebVersion == request),
              !isZoomed,
              !isNativeMagnifyGestureActive,
              activeZoomAnimationCount == 0 else {
            return
        }

        setZoomContentLayout(.staticImage(size))
    }

    private func cancelVideoSizeLoad() {
        videoSizeLoad?.task.cancel()
        videoSizeLoad = nil
    }

    private func shouldHandleCurrentMouseEvent(lastHandledEventNumber: inout Int?) -> Bool {
        guard let event = NSApp.currentEvent,
              event.hasMouseEventNumber else {
            return true
        }

        let eventNumber = event.eventNumber
        guard lastHandledEventNumber != eventNumber else { return false }

        lastHandledEventNumber = eventNumber
        return true
    }

    private var isZoomed: Bool {
        zoomScrollView.magnification > ZoomTuning.minimumScale + ZoomTuning.resetTolerance
    }

    private var isProgrammaticZoomAnimationActive: Bool {
        activeZoomAnimationCount > 0 && !isNativeMagnifyGestureActive
    }

    private func updateZoomViewportLayoutIfNeeded() {
        let viewportSize = bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }

        if zoomScrollView.frame != bounds {
            zoomScrollView.frame = bounds
        }

        if laidOutZoomViewportSize != viewportSize {
            laidOutZoomViewportSize = viewportSize
            if isZoomed {
                resetZoom(animated: false)
            }
        }

        let documentFrame = CGRect(origin: .zero, size: viewportSize)
        let documentLayoutChanged = zoomContentView.frame != documentFrame
            || zoomContentView.bounds.size != viewportSize
        withoutLayerAnimations {
            if documentLayoutChanged {
                zoomContentView.frame = documentFrame
                zoomContentView.bounds = documentFrame
                openingThumbnail?.frame = documentFrame
                openingThumbnail?.fitCardToBounds()
            }
            if updateWebViewLayoutIfNeeded() || documentLayoutChanged {
                zoomContentView.layoutSubtreeIfNeeded()
            }
        }
        if documentLayoutChanged {
            scrollDocumentToOrigin()
        }
    }

    private func setZoomContentLayout(
        _ layout: ZoomContentLayout,
        allowedContent: ZoomAllowedContent = .fullContent,
        preservingZoom: Bool = false
    ) {
        guard zoomContentLayout != layout || zoomAllowedContent != allowedContent else {
            clampZoomDocumentOffsetIfNeeded()
            return
        }

        zoomContentLayout = layout
        zoomAllowedContent = allowedContent
        if preservingZoom || staticImageRecovery != nil || webMediaFallback != nil {
            clampZoomDocumentOffsetIfNeeded()
        } else {
            resetZoom(animated: false)
        }
        updateZoomViewportLayoutIfNeeded()
    }

    private func updateWebViewLayoutIfNeeded() -> Bool {
        guard webView != nil,
              let webViewWidthConstraint,
              let webViewHeightConstraint else {
            return false
        }

        let viewportSize = zoomContentView.bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return false }

        let contentSize: CGSize
        if case let .fittedWebContent(sourceSize) = zoomContentLayout {
            contentSize = MacPlayerCardGeometry.expandedFrame(
                for: sourceSize,
                in: CGRect(origin: .zero, size: viewportSize)
            ).size
        } else {
            contentSize = viewportSize
        }

        guard webViewWidthConstraint.constant != contentSize.width
                || webViewHeightConstraint.constant != contentSize.height else {
            return false
        }
        webViewWidthConstraint.constant = contentSize.width
        webViewHeightConstraint.constant = contentSize.height
        return true
    }

    private func clearZoomContentLayout() {
        zoomContentLayout = .viewport
        zoomAllowedContent = .fullContent
    }

    private func toggleZoom(at locationInContainer: CGPoint, animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        if isZoomed {
            resetZoom(animated: animated)
            return
        }

        applyCachedCurrentVideoSizeIfAvailable()

        let targetScale = min(ZoomTuning.doubleTapScale, ZoomTuning.maximumScale)
        let documentPoint = zoomContentView.convert(locationInContainer, from: self)
        setZoomMagnification(targetScale, centeredAt: documentPoint, animated: animated)
    }

    private func resetZoom(
        animated: Bool,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard animated else {
            setZoomMagnification(ZoomTuning.minimumScale, centeredAt: .zero, animated: false)
            scrollDocumentToOrigin()
            completion?()
            return
        }

        setZoomMagnification(
            ZoomTuning.minimumScale,
            centeredAt: .zero,
            animated: animated
        ) { [weak self] in
            self?.scrollDocumentToOrigin()
            completion?()
        }
    }

    private func setZoomMagnification(
        _ magnification: CGFloat,
        centeredAt documentPoint: CGPoint,
        animated: Bool,
        completion: (() -> Void)? = nil
    ) {
        let clampedMagnification = min(
            max(magnification, ZoomTuning.minimumScale),
            ZoomTuning.maximumScale
        )
        let centeredAt = clampedZoomCenter(for: clampedMagnification, centeredAt: documentPoint)

        let finish: @MainActor @Sendable () -> Void = { [weak self] in
            self?.clampZoomDocumentOffsetIfNeeded()
            completion?()
        }

        if animated {
            activeZoomAnimationCount += 1
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                zoomScrollView.animator().setMagnification(clampedMagnification, centeredAt: centeredAt)
            } completionHandler: { [weak self] in
                Task { @MainActor in
                    if let self {
                        self.activeZoomAnimationCount = max(0, self.activeZoomAnimationCount - 1)
                    }
                    finish()
                }
            }
        } else {
            withoutLayerAnimations {
                zoomScrollView.setMagnification(clampedMagnification, centeredAt: centeredAt)
            }
            finish()
        }
    }

    private func settleNativeMagnification() {
        if zoomScrollView.magnification <= ZoomTuning.minimumScale + ZoomTuning.resetTolerance {
            resetZoom(animated: true)
        }
    }

    private func clampedZoomCenter(for magnification: CGFloat, centeredAt point: CGPoint) -> CGPoint {
        let scale = max(magnification, ZoomTuning.minimumScale)
        let visibleSize = CGSize(
            width: bounds.width / scale,
            height: bounds.height / scale
        )
        let allowedRect = zoomAllowedDocumentRect()
        guard visibleSize.width > 0,
              visibleSize.height > 0,
              allowedRect.width > 0,
              allowedRect.height > 0 else {
            return CGPoint(x: visibleSize.width / 2, y: visibleSize.height / 2)
        }

        let visibleRect = PlayerZoomGeometry(
            viewportSize: visibleSize,
            allowedContentRect: allowedRect
        ).boundedRect(centeredAt: point)
        return CGPoint(x: visibleRect.midX, y: visibleRect.midY)
    }

    private func clampZoomDocumentOffsetIfNeeded() {
        guard isZoomed else { return }

        let visibleRect = zoomScrollView.documentVisibleRect
        guard visibleRect.width > 0, visibleRect.height > 0 else { return }

        let constrainedRect = constrainedZoomVisibleRect(visibleRect)
        let clampedOrigin = constrainedRect.origin

        guard clampedOrigin != visibleRect.origin else { return }

        zoomScrollView.contentView.scroll(to: clampedOrigin)
        zoomScrollView.reflectScrolledClipView(zoomScrollView.contentView)
    }

    private func scrollDocumentToOrigin() {
        zoomScrollView.contentView.scroll(to: .zero)
        zoomScrollView.reflectScrolledClipView(zoomScrollView.contentView)
    }

    private func shouldForwardZoomScrollWheel(_ event: NSEvent) -> Bool {
        guard isZoomed else { return true }
        return shouldHandOffZoomedHorizontalScroll(event)
    }

    private func shouldForwardZoomSwipe(_ event: NSEvent) -> Bool {
        guard isZoomed else { return true }
        return shouldHandOffZoomedHorizontalSwipe(event)
    }

    private func handleNativeSmartMagnify(_ event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        toggleZoom(at: location, animated: true)
    }

    private func isAtLeadingZoomEdge() -> Bool {
        let visibleRect = zoomScrollView.documentVisibleRect
        let allowedRect = zoomAllowedDocumentRect()
        return visibleRect.minX <= allowedRect.minX + zoomEdgeToleranceInDocumentCoordinates
    }

    private func isAtTrailingZoomEdge() -> Bool {
        let visibleRect = zoomScrollView.documentVisibleRect
        let allowedRect = zoomAllowedDocumentRect()
        return visibleRect.maxX >= allowedRect.maxX - zoomEdgeToleranceInDocumentCoordinates
    }

    private var zoomEdgeToleranceInDocumentCoordinates: CGFloat {
        ZoomTuning.edgePaginationTolerance / max(zoomScrollView.magnification, ZoomTuning.minimumScale)
    }

    private func shouldHandOffZoomedHorizontalScroll(_ event: NSEvent) -> Bool {
        let deltaX = event.scrollingDeltaX
        let deltaY = event.scrollingDeltaY
        guard deltaX != 0,
              abs(deltaX) > abs(deltaY) * ZoomTuning.horizontalIntentRatio else {
            return false
        }

        if deltaX > 0 {
            return isAtLeadingZoomEdge()
        }

        return isAtTrailingZoomEdge()
    }

    private func shouldHandOffZoomedHorizontalSwipe(_ event: NSEvent) -> Bool {
        let deltaX = event.deltaX
        let deltaY = event.deltaY
        guard deltaX != 0,
              abs(deltaX) > abs(deltaY) * ZoomTuning.horizontalIntentRatio else {
            return false
        }

        if deltaX > 0 {
            return isAtLeadingZoomEdge()
        }

        return isAtTrailingZoomEdge()
    }

    private func constrainedZoomVisibleRect(_ proposedRect: CGRect) -> CGRect {
        guard isZoomed,
              !isProgrammaticZoomAnimationActive,
              proposedRect.width > 0,
              proposedRect.height > 0 else {
            return proposedRect
        }

        let allowedRect = zoomAllowedDocumentRect()
        guard allowedRect.width > 0, allowedRect.height > 0 else { return proposedRect }

        return PlayerZoomGeometry(
            viewportSize: proposedRect.size,
            allowedContentRect: allowedRect
        ).boundedRect(centeredAt: CGPoint(x: proposedRect.midX, y: proposedRect.midY))
    }

    private func zoomAllowedDocumentRect() -> CGRect {
        let contentBounds = CGRect(origin: .zero, size: zoomContentView.bounds.size)
        guard contentBounds.width > 0, contentBounds.height > 0 else { return .zero }

        let layoutRect: CGRect
        switch zoomContentLayout {
        case .viewport:
            layoutRect = contentBounds
        case let .staticImage(imageSize), let .fittedWebContent(imageSize):
            layoutRect = MacPlayerCardGeometry.expandedFrame(for: imageSize, in: contentBounds)
        }

        let allowedRect: CGRect
        switch zoomAllowedContent {
        case .fullContent:
            allowedRect = layoutRect
        case .nativeMetalCard:
            allowedRect = NativeMetalCardLayout.cardContentRect(in: contentBounds.size)
        }

        let clippedRect = allowedRect.intersection(contentBounds)
        guard !clippedRect.isNull, !clippedRect.isEmpty else { return contentBounds }
        return clippedRect
    }

    private func withoutLayerAnimations(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updates()
        CATransaction.commit()
    }
}

private protocol MacPlayerZoomScrollViewEventDelegate: AnyObject {
    func zoomScrollViewShouldForwardScrollWheel(_ scrollView: MacPlayerZoomScrollView, event: NSEvent) -> Bool
    func zoomScrollViewShouldForwardSwipe(_ scrollView: MacPlayerZoomScrollView, event: NSEvent) -> Bool
    func zoomScrollViewSmartMagnify(_ scrollView: MacPlayerZoomScrollView, event: NSEvent)
    func zoomScrollViewDidBeginMagnify(_ scrollView: MacPlayerZoomScrollView)
    func zoomScrollViewDidEndMagnify(_ scrollView: MacPlayerZoomScrollView)
}

private final class MacPlayerZoomScrollView: NSScrollView {

    weak var eventDelegate: MacPlayerZoomScrollViewEventDelegate?
    var constrainVisibleRect: ((CGRect) -> CGRect)? {
        didSet {
            (contentView as? MacPlayerZoomClipView)?.constrainVisibleRect = constrainVisibleRect
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = MacPlayerZoomClipView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        contentView = MacPlayerZoomClipView()
    }

    override func scrollWheel(with event: NSEvent) {
        guard eventDelegate?.zoomScrollViewShouldForwardScrollWheel(self, event: event) != true else {
            nextResponder?.scrollWheel(with: event)
            return
        }

        super.scrollWheel(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        eventDelegate?.zoomScrollViewSmartMagnify(self, event: event)
    }

    override func magnify(with event: NSEvent) {
        let phase = event.phase
        if phase.contains(.began) || phase.contains(.changed) || phase.contains(.stationary) {
            eventDelegate?.zoomScrollViewDidBeginMagnify(self)
        }

        super.magnify(with: event)

        if phase.contains(.ended) || phase.contains(.cancelled) {
            eventDelegate?.zoomScrollViewDidEndMagnify(self)
        }
    }

    override func swipe(with event: NSEvent) {
        guard eventDelegate?.zoomScrollViewShouldForwardSwipe(self, event: event) != true else {
            nextResponder?.swipe(with: event)
            return
        }
    }
}

private final class MacPlayerZoomClipView: NSClipView {

    var constrainVisibleRect: ((CGRect) -> CGRect)?

    override func scroll(to newOrigin: NSPoint) {
        let proposedBounds = NSRect(origin: newOrigin, size: bounds.size)
        super.scroll(to: constrainBoundsRect(proposedBounds).origin)
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        let proposedBounds = NSRect(origin: newOrigin, size: bounds.size)
        super.setBoundsOrigin(constrainBoundsRect(proposedBounds).origin)
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        let constrainedBounds = super.constrainBoundsRect(proposedBounds)
        return constrainVisibleRect?(constrainedBounds) ?? constrainedBounds
    }
}

private final class MacPlayerZoomContentView: NSView {

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        nextResponder?.smartMagnify(with: event)
    }

    override func magnify(with event: NSEvent) {
        nextResponder?.magnify(with: event)
    }

    override func swipe(with event: NSEvent) {
        nextResponder?.swipe(with: event)
    }
}

extension MacPlayerMediaContainerView: MacPlayerZoomScrollViewEventDelegate {

    fileprivate func zoomScrollViewShouldForwardScrollWheel(
        _ scrollView: MacPlayerZoomScrollView,
        event: NSEvent
    ) -> Bool {
        shouldForwardZoomScrollWheel(event)
    }

    fileprivate func zoomScrollViewShouldForwardSwipe(
        _ scrollView: MacPlayerZoomScrollView,
        event: NSEvent
    ) -> Bool {
        shouldForwardZoomSwipe(event)
    }

    fileprivate func zoomScrollViewSmartMagnify(_ scrollView: MacPlayerZoomScrollView, event: NSEvent) {
        handleNativeSmartMagnify(event)
    }

    fileprivate func zoomScrollViewDidBeginMagnify(_ scrollView: MacPlayerZoomScrollView) {
        isNativeMagnifyGestureActive = true
    }

    fileprivate func zoomScrollViewDidEndMagnify(_ scrollView: MacPlayerZoomScrollView) {
        isNativeMagnifyGestureActive = false
        settleNativeMagnification()
    }
}

private extension NSEvent {
    var hasMouseEventNumber: Bool {
        switch type {
        case .leftMouseDown,
             .leftMouseUp,
             .rightMouseDown,
             .rightMouseUp,
             .otherMouseDown,
             .otherMouseUp,
             .leftMouseDragged,
             .rightMouseDragged,
             .otherMouseDragged,
             .mouseMoved,
             .mouseEntered,
             .mouseExited:
            return true
        default:
            return false
        }
    }
}

private final class AspectFitImageView: NSView {

    private let imageLayer = CALayer()
    private(set) var imageSize: CGSize?

    var image: NSImage? {
        didSet {
            withoutLayerAnimations {
                updateLayerContents()
                updateImageLayerFrame()
            }
        }
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        layer.backgroundColor = NSColor.clear.cgColor
        layer.masksToBounds = true
        imageLayer.contentsGravity = .resize
        imageLayer.masksToBounds = true
        layer.minificationFilter = .linear
        layer.magnificationFilter = .linear
        imageLayer.minificationFilter = .linear
        imageLayer.magnificationFilter = .linear
        layer.actions = Self.disabledLayerActions
        imageLayer.actions = Self.disabledLayerActions
        layer.addSublayer(imageLayer)
        return layer
    }

    override var bounds: NSRect {
        didSet {
            withoutLayerAnimations(updateImageLayerFrame)
        }
    }

    override var frame: NSRect {
        didSet {
            withoutLayerAnimations(updateImageLayerFrame)
        }
    }

    override func layout() {
        super.layout()
        withoutLayerAnimations(updateImageLayerFrame)
    }

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        nextResponder?.smartMagnify(with: event)
    }

    override func magnify(with event: NSEvent) {
        nextResponder?.magnify(with: event)
    }

    override func swipe(with event: NSEvent) {
        nextResponder?.swipe(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        withoutLayerAnimations {
            updateLayerContents()
            updateImageLayerFrame()
        }
    }

    private func updateLayerContents() {
        let contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = contentsScale
        imageLayer.contentsScale = contentsScale
        guard let image,
              image.isValid,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            imageSize = nil
            imageLayer.contents = nil
            return
        }

        imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        imageLayer.contents = cgImage
    }

    /// Where the image actually sits inside this view once aspect fit is applied.
    var displayedImageFrame: CGRect? {
        guard let imageSize,
              imageSize.width > 0,
              imageSize.height > 0,
              bounds.width > 0,
              bounds.height > 0 else {
            return nil
        }
        return MacPlayerCardGeometry.expandedFrame(
            for: imageSize,
            in: CGRect(origin: .zero, size: bounds.size)
        )
    }

    private func updateImageLayerFrame() {
        guard let imageSize,
              imageSize.width > 0,
              imageSize.height > 0,
              bounds.width > 0,
              bounds.height > 0 else {
            imageLayer.frame = .zero
            return
        }

        imageLayer.frame = MacPlayerCardGeometry.expandedFrame(
            for: imageSize,
            in: CGRect(origin: .zero, size: bounds.size)
        )
    }

    private func withoutLayerAnimations(_ updates: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updates()
        CATransaction.commit()
    }

    private static let disabledLayerActions: [String: CAAction] = [
        "backgroundColor": NSNull(),
        "bounds": NSNull(),
        "contents": NSNull(),
        "contentsScale": NSNull(),
        "frame": NSNull(),
        "position": NSNull()
    ]
}
