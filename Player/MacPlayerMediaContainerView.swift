// ∅ 2026 lil org

import AppKit
import WebKit
import PlayerMedia
import PlayerMediaCache
import PlayerPlayback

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

final class MacPlayerMediaContainerView: NSView, PlayerLocalMediaPresenter {

    private enum ZoomTuning {
        static let minimumScale: CGFloat = 1
        static let maximumScale: CGFloat = 4
        static let doubleTapScale: CGFloat = 2.5
        static let resetTolerance: CGFloat = 0.01
        static let edgePaginationTolerance: CGFloat = 2
        static let horizontalIntentRatio: CGFloat = 1.15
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

    private typealias Playback = PlayerMediaPlayback<PlayerMediaFileVersion>

    private enum RetryPresentation {
        case download, display, requested
    }

    typealias FileVersionLoader = (URL, PlayerLocalMedia.Descriptor) async -> PlayerLocalMedia.Version

    private weak var playerMenuDelegate: PlayerMenuDelegate?
    private let mediaCache: DownloadableMediaCache
    private lazy var mediaWindowBuilder = PlayerMediaWindowBuilder()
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
    private var representedImage: PlayerMediaSelection?
    private var displayedImageVariant: DownloadableMediaImageDecodeVariant?
    private var activeImageLoadTask: Task<Void, Never>?
    private var staticImageRecovery: PlayerStaticImageRecovery?
    private let localMedia: PlayerLocalMedia
    private var webMediaContext: PlayerMediaSelection?
    private var playback = Playback()
    private var isDownloadableMediaCacheObserverInstalled = false
    private var webViewMayContainContent = false
    private var laidOutZoomViewportSize: CGSize = .zero
    private var isNativeMagnifyGestureActive = false
    private var isContentSuspended = false
    private var activeZoomAnimationCount = 0
    private var zoomContentLayout: ZoomContentLayout = .viewport
    private var zoomAllowedContent: ZoomAllowedContent = .fullContent
    private var lastPlayerMenuEventNumber: Int?
    private var lastZoomToggleEventNumber: Int?
    private let downloadableMediaWindowOwnerId = UUID()

#if DEBUG
    var imagePreloadForTesting: PlayerMediaDescriptor? { webMediaContext?.adjacentImage }
    var isResolvingMediaForTesting: Bool { localMedia.files.isResolving }

    func waitForMediaPreparationForTesting() async {
        await localMedia.versions.waitForPreparation()
    }
#endif

    init(
        playerMenuDelegate: PlayerMenuDelegate?,
        mediaCache: DownloadableMediaCache = .shared,
        fileVersion: @escaping FileVersionLoader = PlayerLocalMedia.Version.load
    ) {
        self.playerMenuDelegate = playerMenuDelegate
        self.mediaCache = mediaCache
        localMedia = PlayerLocalMedia(sources: .live(
            cache: mediaCache, fitsHTMLToViewport: true, fileVersion: fileVersion
        ))
        super.init(frame: .zero)
        localMedia.presenter = self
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
        let remoteID = playback.remoteID
        guard preview != nil || playback.isRemote || webMediaContext?.mediaKind == .video else { return }
        webView.onArtworkPresentation = { [weak self, weak preview] state in
            guard let self, self.openingThumbnail === preview, self.playback.remoteID == remoteID else { return }
            switch state {
            case .pending:
                preview?.isHidden = false
            case .ready:
                if let remoteID, let size = self.webView?.presentedMediaSize, self.playback.fallbackPresented(remoteID) {
                    self.setZoomContentLayout(.staticImage(size))
                }
                self.observeVideo()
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
        adjacentDescriptor: PlayerMediaDescriptor?,
        source: CollectionCatalog.Source? = nil
    ) {
        isContentSuspended = false
        let tokenChanged = currentToken != token
        let modeChanged = renderMode != mode
        let mediaWindowChanged = currentDownloadableMediaWindow != downloadableMediaWindow
        let previewChanged = !mode.managesDownloadWindow && (webMediaContext ?? representedImage).map {
            $0 != PlayerMediaSelection($0.descriptor, adjacent: adjacentDescriptor)
        } == true
        guard tokenChanged || modeChanged || mediaWindowChanged || previewChanged else { return }

        if tokenChanged {
            removeOpeningThumbnail()
            playback = .init()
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
                representedImage = nil
            }
            if tokenChanged || modeChanged { localMedia.files.reset() }
        }

        if !mode.managesDownloadWindow {
            clearManagedDownloadableMediaWindow()
        }

        let previousContext = currentTokenContext
        let tokenContext = (source ?? CollectionCatalog.Source(id: token.fullCollectionId)).context(for: token)
        currentTokenContext = tokenContext
        if tokenChanged, mode == .transitionDestination,
           token.nativeMetalCardRenderKind == nil, token.media?.isStaticImage != true {
            // A queued slide can reuse the outgoing WebKit surface before its blank load commits.
            hideImageView()
            hideWebView()
            clearWebMediaContext()
            let thumbnail = tokenContext.flatMap {
                CollectionCatalog.collectionBrowseThumbnailDescriptor(
                    specificCollectionId: $0.collectionId, tokenIndex: $0.tokenIndex, preparedCollection: source?.preparedCollection
                )
            }.flatMap { mediaCache.sharpestCachedDecodedImageEntry(for: $0)?.image }
            showOpeningThumbnail(thumbnail, for: token)
        }
        let direction = Self.prefetchDirection(from: previousContext, to: tokenContext)
        let descriptor: PlayerMediaDescriptor
        switch token.content {
        case let .nativeCard(kind):
            clearWebMediaContext()
            clearManagedDownloadableMediaWindow()
            renderNativeMetalCard(token, renderKind: kind)
            return
        case let .web(artwork):
            clearManagedDownloadableMediaWindow()
            renderWebContent(artwork, layout: webGenerativeWebContentLayout(
                for: token, context: tokenContext, preparedCollection: source?.preparedCollection
            ))
            return
        case let .downloadable(media):
            descriptor = media
        }

        var adjacent = adjacentDescriptor
        if mode.managesDownloadWindow {
            let ownership = DownloadableMediaCache.WindowOwnership.cooperative(.macPlayerPager)
            if let downloadableMediaWindow {
                mediaCache.prepareWindow(downloadableMediaWindow, ownerId: downloadableMediaWindowOwnerId, ownership: ownership)
            } else {
                adjacent = mediaCache.prepareWindow(
                    for: tokenContext, ownerId: downloadableMediaWindowOwnerId,
                    direction: direction, ownership: ownership, using: mediaWindowBuilder
                )?.adjacentDescriptor
            }
        }

        let request = PlayerMediaSelection(descriptor, adjacent: adjacent)
        if descriptor.isStaticImage {
            clearWebMediaContext()
            renderImage(request, mode: mode)
            if isShowingStaticImageFallback {
                webView?.showImageFallback(request, retryIfFailed: modeChanged && mode == .active)
            }
        } else {
            renderDownloadableWebMedia(request, mode: mode)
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
        isNativeMagnifyGestureActive = false
        activeZoomAnimationCount = 0
        let hasLocalImage = webMediaContext?.mediaKind == .image && localMedia.current != nil && playback.source == .local
        if hasLocalImage, localMedia.isDisplayed {
            webView?.retireLocalImage()
            webViewMayContainContent = false
            webView?.isHidden = true
        } else {
            hideWebView()
            if hasLocalImage {
                // A blank navigation racing the next file load can leave WebKit without local image access.
                webView?.removeFromSuperview()
                webView = nil
                webViewWidthConstraint = nil
                webViewHeightConstraint = nil
            }
        }
        clearWebMediaContext()
        nativeMetalCardView?.stop(keepingSharedDownloads: keepingCardDownloads)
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
        representedImage != nil && webViewMayContainContent
    }

    private func renderImage(_ request: PlayerMediaSelection, mode: MacPlayerMediaRenderMode) {
        let descriptor = request.descriptor
        let sameImage = representedImage?.descriptor == descriptor
        if !sameImage { hideImageView() }
        representedImage = request

        let cache = mediaCache
        if displayedImageVariant != .full,
           let cached = cache.sharpestCachedDecodedImageEntry(for: descriptor),
           displayedImageVariant == nil || cached.variant == .full {
            displayLoadedImage(cached, preservingZoom: sameImage)
        } else if !sameImage {
            hideWebView()
            hideNativeMetalCardView()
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
                guard let self, self.representedImage?.descriptor == descriptor,
                      self.renderMode == .active, self.displayedImageVariant == nil else { return }
                self.displayLoadedImage(preview)
            }
            guard !Task.isCancelled,
                  let self,
                  let current = self.representedImage, current.descriptor == descriptor,
                  self.renderMode == mode else {
                return
            }

            self.activeImageLoadTask = nil
            if let entry {
                self.displayLoadedImage(entry)
                return
            }

            if self.displayedImageVariant == nil {
                if !self.isShowingStaticImageFallback {
                    self.setZoomContentLayout(.viewport)
                    _ = self.prepareWebView(isEmpty: false)
                    self.representedImage = current
                }
                self.webView?.showImageFallback(current, retryIfFailed: false)
            }
            guard mode == .active else { return }
            let recovery = PlayerStaticImageRecovery(cache: cache)
            self.staticImageRecovery = recovery
            recovery.start(for: descriptor) { [weak self, weak recovery] image in
                guard let self, let recovery, self.staticImageRecovery === recovery else { return }
                self.displayLoadedImage(.init(image: image, variant: .full))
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
        preservingZoom: Bool = true
    ) {
        hideWebView()
        hideNativeMetalCardView()
        displayedImageVariant = entry.variant
        let imageView = ensureImageView()
        imageView.image = entry.image
        imageView.isHidden = false
        removeOpeningThumbnail()
        setZoomContentLayout(.staticImage(imageView.imageSize ?? entry.image.size), preservingZoom: preservingZoom)
    }

    private func renderDownloadableWebMedia(_ context: PlayerMediaSelection, mode: MacPlayerMediaRenderMode) {
        if webMediaContext?.descriptor != context.descriptor {
            if localMedia.current != nil { webView?.invalidateRequestedContent() }
            localMedia.reset()
        } else if webMediaContext != context, playback.isRemote, context.mediaKind == .image {
            webView?.updateImageFallbackPreload(context.adjacentImage?.url)
        }
        webMediaContext = context
        if mode.managesDownloadWindow {
            installDownloadableMediaCacheObserverIfNeeded()
        } else {
            removeDownloadableMediaCacheObserver()
        }
        requestLocalWebContentIfNeeded()
        localMedia.refreshPreload(context.adjacentImage)
    }

    private func observeVideo() {
        guard webMediaContext?.mediaKind == .video, let webView else { return }
        let local = playback.source == .local ? localMedia.current : nil
        playback.observeVideo(on: webView) { [weak self] interruption in
            guard let self else { return }
            if let local {
                localFailure(local, failure: .media(position: interruption.position))
            } else if !interruption.isStall, let load = localMedia.preparedReplacement() {
                resolveReplacement(load)
            } else {
                requestLocalWebContentIfNeeded()
            }
        }
    }

    private func localFailure(
        _ load: PlayerLocalMedia.Load, failure: PlayerMediaFailure, retry: RetryPresentation = .download
    ) {
        guard let context = webMediaContext, localMedia.current == load else { return }
        let preview = renderMode?.canDemandLoad != true
        let recovery = localMedia.recover(
            load, failure: failure, using: playback, for: context,
            policy: preview ? .cacheOnly : (retry == .download ? .allowFallback : .preferRetry)
        )
        if preview, case .ignore = recovery { return hideWebView() }
        applyRecovery(recovery, retry: retry)
    }

    func localMediaDidChange() {
        if playback.source == .local { webView?.invalidateRequestedContent() }
        requestLocalWebContentIfNeeded()
    }

    func presentLocalMedia(_ load: PlayerLocalMedia.Load) {
        resolveReplacement(load)
    }

    private func resolveReplacement(_ load: PlayerLocalMedia.Load?) {
        guard let context = webMediaContext else { return localMedia.clearPresentation() }
        let replacingFallback = playback.source != .local
        localMedia.resolveReplacement(load, using: playback) { [weak self] result in
            guard let self else { return }
            switch result {
            case .play:
                if let load { presentFile(load, context: context, replacingFallback: replacingFallback) }
            case .resumed:
                localMedia.clearPresentation()
                observeVideo()
            case .ignore, .unavailable:
                localMedia.clearPresentation()
                guard result == .unavailable || playback.source == .local else { return }
                guard renderMode?.canDemandLoad == true else { return hideWebView() }
                applyRecovery(playback.recover(.replacementUnavailable(keepStream: false), for: context))
            }
        }
    }

    private func presentFile(_ load: PlayerLocalMedia.Load, context: PlayerMediaSelection, replacingFallback: Bool) {
        let fileURL = load.version.fileURL
        let html: String
        switch context.mediaKind {
        case .image:
            setZoomContentLayout(
                load.imageSize.map(ZoomContentLayout.staticImage) ?? .viewport,
                preservingZoom: replacingFallback
            )
            html = load.imageHTML
        case .video:
            html = PlayerMediaHTML.createVideoHTML(videoURL: fileURL.absoluteString, startTime: playback.startTime)
        case .htmlDocument:
            clearVisibleContentForPendingDownload(preservingZoom: replacingFallback)
            localMedia.renderDocument(load) { [weak self] document in
                guard let self else { return }
                guard let document else { return localFailure(load, failure: .media()) }
                setZoomContentLayout(
                    document.viewportSize.map(ZoomContentLayout.staticImage) ?? .viewport,
                    preservingZoom: replacingFallback
                )
                renderLocalWebContent(document.html, context: context, load: load)
            }
            return
        }
        renderLocalWebContent(html, context: context, load: load)
    }

    private func renderLocalWebContent(_ html: String, context: PlayerMediaSelection, load: PlayerLocalMedia.Load) {
        if context.mediaKind == .video {
            localMedia.loadVideoSize(load, priority: .utility) {
                setZoomContentLayout(.viewport)
            }
        }
        prepareWebView(isEmpty: html.isEmpty).loadWebMedia(
            html,
            fileAccess: context.mediaKind == .htmlDocument ? nil
                : (mediaCache.webViewHTMLDirectoryURL, mediaCache.webViewReadAccessURL),
            onPresentationRetry: { [weak self] in
                self?.localFailure(load, failure: .navigation, retry: .requested)
            },
            confirmPresentation: { [weak self] outcome in
                guard let self, await localMedia.validate(load, outcome: outcome),
                      let current = webMediaContext else { return false }
                if let failure = outcome.failure {
                    localFailure(load, failure: failure, retry: .display)
                    return false
                }
                playback.localPresented()
                localMedia.refreshPreload(current.adjacentImage)
                return true
            },
            onNavigationFailure: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, await localMedia.validate(load, outcome: .navigationFailed) else { return }
                    localFailure(load, failure: .navigation)
                }
            }
        )
    }

    private func requestLocalWebContentIfNeeded(discarding failedVersion: PlayerMediaFileVersion? = nil) {
        guard let descriptor = webMediaContext?.descriptor, let renderMode else { return }
        if playback.source == .local, mediaCache.knownLocalFileURL(for: descriptor) == nil {
            localMedia.clearPresentation()
            clearVisibleContentForPendingDownload()
        }
        localMedia.files.resolve(
            descriptor,
            policy: renderMode.canDemandLoad ? .download : .cacheOnly,
            recheckingDisk: failedVersion != nil,
            discarding: failedVersion
        ) { [weak self] outcome in
            guard let self, let current = self.webMediaContext, current.descriptor == descriptor else { return }
            switch outcome {
            case let .ready(revision):
                if self.playback.isPlayingRemote { return }
                self.localMedia.prepare(descriptor, at: revision, measureImage: current.mediaKind == .image)
            case .waiting:
                break
            case .failed:
                guard self.renderMode?.canDemandLoad == true else { return self.hideWebView() }
                self.applyRecovery(self.playback.recover(.fileUnavailable, for: current))
            }
        }
    }

    private func fallbackFailed(_ id: UUID, retry: RetryPresentation) {
        guard let context = webMediaContext else { return }
        let pending = retry != .requested && renderMode?.canDemandLoad == true
            && (localMedia.files.isResolving || localMedia.versions.preparingRevision != nil)
        applyRecovery(playback.recover(.fallbackFailed(id, filePending: pending), for: context), retry: retry)
    }

    private func applyRecovery(_ recovery: Playback.Recovery, retry: RetryPresentation = .download) {
        guard let context = webMediaContext else { return }
        switch recovery {
        case .ignore:
            break
        case let .replacement(revision):
            webView?.invalidateRequestedContent()
            localMedia.prepare(context.descriptor, at: revision, measureImage: context.mediaKind == .image)
        case .resolveInterruption:
            resolveReplacement(nil)
        case .waitForFile:
            webView?.invalidateRequestedContent()
        case let .fallback(id, fallback):
            setZoomContentLayout(.viewport)
            prepareWebView(isEmpty: false).loadMediaFallback(
                fallback,
                onPresentationRetry: { [weak self] in self?.fallbackFailed(id, retry: .requested) },
                onFailure: { [weak self] in self?.fallbackFailed(id, retry: .display) }
            )
        case let .retry(attempt):
            if retry == .requested { return retryMedia(attempt) }
            let preserve = retry == .display
            if !preserve {
                localMedia.reset()
                setZoomContentLayout(.viewport)
            }
            prepareWebView(isEmpty: !preserve).showMediaError(preservingDocument: preserve) { [weak self] in
                self?.retryMedia(attempt)
            }
        }
    }

    private func retryMedia(_ attempt: UUID) {
        playback.retry(attempt, waitingForFile: true) { version in
            localMedia.reset()
            requestLocalWebContentIfNeeded(discarding: version)
        }
    }

    func preloadLocalImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void) {
        guard let webView else {
            completion(false)
            return
        }
        webView.preloadPlayerImage(version.imageURL, completion: completion)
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
        context: PlayerTokenContext?,
        preparedCollection: PreparedCollection?
    ) -> ZoomContentLayout {
        guard let context,
              token.isWebGenerative,
              let aspectRatio = CollectionCatalog.collectionBrowseThumbnailDescriptor(
                specificCollectionId: context.collectionId,
                tokenIndex: context.tokenIndex,
                preparedCollection: preparedCollection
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
        representedImage = nil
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
        playback = .init()
        webMediaContext = nil
        localMedia.reset()
        removeDownloadableMediaCacheObserver()
    }

    private func clearVisibleContentForPendingDownload(preservingZoom: Bool = false) {
        hideImageView()
        hideNativeMetalCardView()
        hideWebView()
        setZoomContentLayout(.viewport, preservingZoom: preservingZoom)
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
        let changes = context.changes(in: notification, cache: mediaCache)
        if playback.source != .local {
            guard notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable,
                  changes.current, mediaCache.knownLocalFileURL(for: context.descriptor) != nil else { return }
            requestLocalWebContentIfNeeded()
            return
        }
        if changes.current {
            localMedia.cancelPreparation()
            requestLocalWebContentIfNeeded()
        }
        if changes.adjacent { localMedia.refreshPreload(context.adjacentImage) }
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
    ) -> PlayerMediaPrefetchDirection {
        guard let previousContext,
              let newContext,
              previousContext.collectionId == newContext.collectionId,
              newContext.tokenIndex < previousContext.tokenIndex else {
            return .forward
        }
        return .backward
    }

    func applyVideoSize(_ size: CGSize) {
        guard !isZoomed, !isNativeMagnifyGestureActive, activeZoomAnimationCount == 0 else { return }
        setZoomContentLayout(.staticImage(size))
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
        if preservingZoom || staticImageRecovery != nil || playback.source != .local {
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

        localMedia.reapplyVideoSize()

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
