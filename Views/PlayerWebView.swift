// ∅ 2026 lil org

import AppKit
import WebKit
import PlayerMedia

final class PlayerWebView: WebViewWithMenu, PlayerVideoObserving {

    enum ArtworkPresentation {
        case pending, ready, failed
    }

    @MainActor
    private final class Presentation {
        let readiness = PlayerMediaPresentation()
        let retry: () -> Void
        var confirmMedia: (@MainActor (PlayerMediaPresentation.Outcome) async -> Bool)?
        var imageRetryURL: String?
        var timeout: Task<Void, Never>?
        var visibleSince: SuspendingClock.Instant?
        var visibleDuration = Duration.zero

        init(retry: @escaping () -> Void) {
            self.retry = retry
        }

        func pause() {
            timeout?.cancel()
            timeout = nil
            if let visibleSince {
                visibleDuration += visibleSince.duration(to: .now)
                self.visibleSince = nil
            }
        }
    }

    private static var prewarmTimer: Timer?
    private static var prewarmedWebView: PlayerWebView?
    private static var didSchedulePrewarm = false

    var passesPlayerGesturesThrough = false {
        didSet {
            updateLockedCursorTrackingArea()
            invalidateCursorRects()
        }
    }

    private var lockedCursorTrackingArea: NSTrackingArea?

    var artworkDependencyCache: PersistentArtworkDependencyCache {
        get { dependencyLoader.cache }
        set { dependencyLoader.cache = newValue }
    }

    var allowsDependencyDownloads: Bool {
        get { dependencyLoader.allowsDownloads }
        set { dependencyLoader.allowsDownloads = newValue }
    }

    private lazy var dependencyLoader = PlayerWebDependencyLoader(
        coordinator: contentLoadCoordinator,
        updateStatus: { [weak self] in self?.updateDependencyStatus($0) }
    )
    private var artworkErrorView: NSView?
    private var retryArtwork: (() -> Void)?
    private(set) var presentedMediaSize: CGSize?
    private var videoFailureObservation: UUID?
    var onArtworkPresentation: ((ArtworkPresentation) -> Void)? {
        didSet {
            if artworkErrorView != nil { onArtworkPresentation?(.failed) }
        }
    }
    private var presentation: Presentation?
    private var artBlocks: MacArtBlocksPlayback?
    private var occlusionObservation: NSObjectProtocol?
#if DEBUG
    var videoStallCheckForTesting: ((TimeInterval, @escaping @MainActor (TimeInterval?) -> Void) -> Void)?
    var presentationTimeoutForTesting: Duration? {
        didSet {
            presentation?.pause()
            updatePresentationTimeout()
        }
    }
#endif

    private lazy var contentLoadCoordinator = PlayerWebContentLoadCoordinator(
        hasVisibleSize: { [weak self] in self?.hasVisibleSize == true },
        stopLoading: { [weak self] in self?.performSuperStopLoading() },
        loadHTMLString: { [weak self] string, baseURL in
            self?.performSuperLoadHTMLString(string, baseURL: baseURL)
        },
        loadFileURL: { [weak self] fileURL, readAccessURL in
            self?.performSuperLoadFileURL(fileURL, allowingReadAccessTo: readAccessURL)
        }
    )

    isolated deinit {
        if let occlusionObservation {
            NotificationCenter.default.removeObserver(occlusionObservation)
        }
        presentation?.pause()
    }

    static func make(playerMenuDelegate: PlayerMenuDelegate?) -> PlayerWebView {
        let webView = takePrewarmedWebView(playerMenuDelegate: playerMenuDelegate)
            ?? PlayerWebView(frame: .zero, configuration: webConfiguration(), playerMenuDelegate: playerMenuDelegate)
        webView.applyPlayerDefaults()
        webView.isHidden = false
        return webView
    }

    static func scheduleFirstUsePrewarm() {
        guard !didSchedulePrewarm, prewarmedWebView == nil else { return }
        didSchedulePrewarm = true

        let timer = Timer(timeInterval: 1.15, repeats: false) { _ in
            MainActor.assumeIsolated {
                prewarmTimer = nil
                prewarmForFirstUseIfNeeded()
            }
        }
        prewarmTimer = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    private static func prewarmForFirstUseIfNeeded() {
        guard prewarmedWebView == nil else { return }
        guard NSApplication.shared.isActive else {
            didSchedulePrewarm = false
            return
        }

        let webView = PlayerWebView(
            frame: NSRect(x: 0, y: 0, width: 8, height: 8),
            configuration: webConfiguration(),
            playerMenuDelegate: nil
        )
        webView.isHidden = true
        webView.applyPlayerDefaults()
        webView.loadHTMLString("<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>", baseURL: nil)
        prewarmedWebView = webView
    }

    private static func takePrewarmedWebView(playerMenuDelegate: PlayerMenuDelegate?) -> PlayerWebView? {
        guard Thread.isMainThread else { return nil }

        let webView = prewarmedWebView
        prewarmedWebView = nil
        prewarmTimer?.invalidate()
        prewarmTimer = nil
        webView?.frame = .zero
        webView?.updatePlayerMenuDelegate(playerMenuDelegate)
        webView?.invalidateRequestedContent()
        return webView
    }

    private static func webConfiguration() -> WKWebViewConfiguration {
        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.suppressesIncrementalRendering = true
        webConfiguration.allowsAirPlayForMediaPlayback = true
        webConfiguration.mediaTypesRequiringUserActionForPlayback = []
        webConfiguration.userContentController.addUserScript(
            WKUserScript(
                source: "document.addEventListener('contextmenu', function(e) { e.preventDefault(); }, false);",
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )
        webConfiguration.userContentController.addUserScript(
            WKUserScript(
                source: """
                \(RawHtmlGenerator.artworkPresentationScript)
                if (window !== window.top) {
                    window.__nftPlayerArtworkPresented.then(() => {
                        const frame = window.frameElement;
                        if (frame?.id !== "\(PlayerMediaHTML.htmlDocumentElementId)") return;
                        frame.dataset.artworkPresented = "true";
                        frame.dispatchEvent(new Event("artworkPresented"));
                    });
                }
                """,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        return webConfiguration
    }

    private func applyPlayerDefaults() {
        navigationDelegate = dependencyLoader
        dependencyLoader.onDocumentChange = { [weak self] prepared in
            guard let self else { return }
            self.artBlocks?.stop()
            self.artBlocks = prepared.flatMap {
                MacArtBlocksPlayback(webView: self, source: $0.source, document: $0.document)
            }
            self.navigationDelegate = self.artBlocks == nil ? self.dependencyLoader : self
        }
        contentLoadCoordinator.onContentLoaded = { [weak self] in self?.waitForArtworkPresentation() }
        allowsBackForwardNavigationGestures = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        setValue(true, forKey: "drawsTransparentBackground")
        updateLockedCursorTrackingArea()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        if let occlusionObservation {
            center.removeObserver(occlusionObservation)
            self.occlusionObservation = nil
        }
        if let window {
            occlusionObservation = center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePresentationTimeout() }
            }
        }
        updatePresentationTimeout()
        artBlocks?.viewportChanged()
        updateLockedCursorTrackingArea()
        invalidateCursorRects()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        artBlocks?.viewportChanged()
    }

    override func viewWillStartLiveResize() {
        artBlocks?.viewportWillChange()
        super.viewWillStartLiveResize()
    }

    override func viewDidHide() {
        super.viewDidHide()
        presentation?.pause()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updatePresentationTimeout()
    }

    override var mouseDownCanMoveWindow: Bool {
        passesPlayerGesturesThrough || super.mouseDownCanMoveWindow
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let artworkErrorView,
           let hit = artworkErrorView.hitTest(convert(point, from: superview)) {
            return hit
        }
        guard passesPlayerGesturesThrough else {
            return super.hitTest(point)
        }

        return bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard passesPlayerGesturesThrough else {
            super.mouseDown(with: event)
            return
        }

        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard passesPlayerGesturesThrough else {
            super.scrollWheel(with: event)
            return
        }

        nextResponder?.scrollWheel(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        guard passesPlayerGesturesThrough else {
            super.smartMagnify(with: event)
            return
        }

        nextResponder?.smartMagnify(with: event)
    }

    override func magnify(with event: NSEvent) {
        guard passesPlayerGesturesThrough else {
            super.magnify(with: event)
            return
        }

        nextResponder?.magnify(with: event)
    }

    override func swipe(with event: NSEvent) {
        guard passesPlayerGesturesThrough else {
            super.swipe(with: event)
            return
        }

        nextResponder?.swipe(with: event)
    }

    override func cursorUpdate(with event: NSEvent) {
        guard locksPlayedContentCursor else {
            super.cursorUpdate(with: event)
            return
        }

        super.cursorUpdate(with: event)
        setLockedCursor()
    }

    override func mouseEntered(with event: NSEvent) {
        guard locksPlayedContentCursor else {
            super.mouseEntered(with: event)
            return
        }

        super.mouseEntered(with: event)
        setLockedCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        guard locksPlayedContentCursor else {
            super.mouseMoved(with: event)
            return
        }

        super.mouseMoved(with: event)
        setLockedCursor()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard locksPlayedContentCursor else { return }
        addCursorRect(bounds, cursor: .arrow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateLockedCursorTrackingArea()
    }

    override var bounds: NSRect {
        willSet {
            if newValue.size != bounds.size { artBlocks?.viewportWillChange() }
        }
        didSet {
            loadPendingContentIfNeeded(oldRect: oldValue)
        }
    }

    override var frame: NSRect {
        willSet {
            if newValue.size != frame.size { artBlocks?.viewportWillChange() }
        }
        didSet {
            loadPendingContentIfNeeded(oldRect: oldValue)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldBounds = bounds
        if newSize != frame.size { artBlocks?.viewportWillChange() }
        super.setFrameSize(newSize)
        loadPendingContentIfNeeded(oldRect: oldBounds)
    }

    @discardableResult override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        dependencyLoader.loadHTMLString(string, baseURL: baseURL)
    }

    func loadArtwork(_ source: ArtworkSource) {
        dependencyLoader.load(source, baseURL: nil)
    }

    func loadMediaFallback(
        _ fallback: PlayerMediaPresentation.Fallback,
        onPresentationRetry: @escaping () -> Void,
        onFailure: @escaping () -> Void
    ) {
        let html: String
        switch fallback {
        case let .image(url, _):
            html = PlayerMediaHTML.createImageHTML(imageURL: url.absoluteString)
        case .video:
            html = fallback.html
        case .unavailable:
            return
        }
        loadWebMedia(
            html, fileAccess: nil, onPresentationRetry: onPresentationRetry,
            confirmPresentation: { outcome in
                if !outcome.isPresented { onFailure() }
                return outcome.isPresented
            },
            onNavigationFailure: onFailure
        )
        if case let .image(_, next) = fallback { updateImageFallbackPreload(next) }
    }

    func showImageFallback(_ request: PlayerMediaSelection, retryIfFailed: Bool = false) {
        let url = request.descriptor.url.absoluteString
        dependencyLoader.ensureImageFallback(PlayerMediaHTML.createImageHTML(imageURL: url))
        if retryIfFailed {
            contentLoadCoordinator.whenCurrentHTMLCommits { [weak self] in
                self?.retryFailedImageFallback(expectedURL: url)
            }
        }
        updateImageFallbackPreload(request.adjacentImage?.url)
    }

    func updateImageFallbackPreload(_ adjacent: URL?) {
        guard let adjacent else {
            contentLoadCoordinator.whenCurrentContentLoads(nil)
            return
        }
        contentLoadCoordinator.whenCurrentContentLoads { [weak self] in
            self?.preloadPlayerImage(adjacent)
        }
    }

    func ensureImageFallback(_ html: String, onCommit: (() -> Void)? = nil) {
        dependencyLoader.ensureImageFallback(html, onCommit: onCommit)
    }

    func retryFailedImageFallback(expectedURL: String) {
        if let presentation {
            presentation.imageRetryURL = expectedURL
        } else if artworkErrorView != nil {
            retryImageInPlace(expectedURL: expectedURL)
        }
    }

    private func retryImageInPlace(expectedURL: String) {
        updateDependencyStatus(nil)
        beginPresentation()
        guard let presentation else { return }
        callAsyncJavaScript(
            PlayerMediaHTML.retryFailedImageJavaScript,
            arguments: ["expectedURL": expectedURL],
            in: nil,
            in: .page
        ) { [weak self, weak presentation] _ in
            guard let self, let presentation, self.presentation === presentation else { return }
            self.waitForArtworkPresentation()
        }
    }

    func loadWebMedia(
        _ html: String,
        fileAccess: (directory: URL, readAccess: URL)?,
        onPresentationRetry: @escaping () -> Void,
        confirmPresentation: @escaping @MainActor (PlayerMediaPresentation.Outcome) async -> Bool,
        onNavigationFailure: @escaping () -> Void
    ) {
        invalidateRequestedContent()
        let loaded: () -> Void = { [weak self] in
            self?.presentation?.confirmMedia = confirmPresentation
        }
        if let fileAccess {
            contentLoadCoordinator.loadLocalHTMLString(
                html, htmlDirectoryURL: fileAccess.directory, allowingReadAccessTo: fileAccess.readAccess,
                onPresentationRetry: onPresentationRetry, onSuccess: loaded, onFailure: onNavigationFailure
            )
        } else {
            contentLoadCoordinator.loadHTMLString(
                html, baseURL: nil, onPresentationRetry: onPresentationRetry,
                onSuccess: loaded, onFailure: onNavigationFailure
            )
        }
    }

    func retireLocalImage() {
        let document = url
        invalidateRequestedContent()
        guard let document, document.isFileURL else { return }
        callAsyncJavaScript(
            """
            if (document.URL !== retiredDocument) return;
            document.getElementById("\(PlayerMediaHTML.imageElementId)")?.removeAttribute("src");
            for (const entry of window.__downloadableTokenImagePreloads ?? []) {
                entry.cancel?.();
                entry.image.removeAttribute("src");
            }
            window.__downloadableTokenImagePreloads = [];
            """,
            arguments: ["retiredDocument": document.absoluteString],
            in: nil, in: .page, completionHandler: nil
        )
    }

    func invalidateRequestedContent() {
        dependencyLoader.reset()
        contentLoadCoordinator.invalidateRequestedContent()
    }

    func unloadContent() {
        dependencyLoader.reset()
        contentLoadCoordinator.unloadContent()
    }

    func showMediaError(preservingDocument: Bool, retry: @escaping () -> Void) {
        if preservingDocument {
            invalidateRequestedContent()
            showArtworkError("The artwork could not be displayed.", retry: retry)
        } else {
            unloadContent()
            showArtworkError("The artwork could not be downloaded.", retry: retry)
        }
    }

    override func stopLoading() {
        cancelPresentation()
        dependencyLoader.reset()
        contentLoadCoordinator.prepareForStopLoading()
        super.stopLoading()
    }

    private func updateDependencyStatus(_ status: PlayerWebDependencyLoader.Status?) {
        artworkErrorView?.removeFromSuperview()
        artworkErrorView = nil
        retryArtwork = nil
        guard status == .failed, let message = status?.message else {
            if status == .loading { onArtworkPresentation?(.pending) }
            return
        }
        cancelPresentation()
        showArtworkError(message) { [weak self] in self?.dependencyLoader.retry() }
    }

    private func showArtworkError(_ message: String, retry: @escaping () -> Void) {
        retryArtwork = retry
        onArtworkPresentation?(.failed)
        let overlay = NSView(frame: bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.black.cgColor
        addSubview(overlay)
        artworkErrorView = overlay
        let label = NSTextField(wrappingLabelWithString: message)
        label.textColor = .white
        label.alignment = .center
        let stack = NSStackView(views: [label])
        stack.orientation = .vertical
        stack.spacing = 14
        let button = NSButton(title: Strings.retry, target: self, action: #selector(retryPresentation))
        stack.addArrangedSubview(button)
        overlay.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, multiplier: 0.85)
        ])
    }

    func artBlocksFailed(retry: @escaping () -> Void) {
        guard artworkErrorView == nil else { return }
        cancelPresentation()
        showArtworkError("The artwork could not be displayed.", retry: retry)
    }

    private func cancelPresentation() {
        presentation?.pause()
        presentation?.readiness.cancel()
        presentation = nil
        presentedMediaSize = nil
        videoFailureObservation = nil
    }

    func checkVideoStall(at position: TimeInterval, completion: @escaping @MainActor (TimeInterval?) -> Void) {
#if DEBUG
        if let videoStallCheckForTesting { return videoStallCheckForTesting(position, completion) }
#endif
        checkPlayerVideoStall(at: position, completion: completion)
    }

    func observeVideoFailure(includingStalls: Bool, _ onFailure: @escaping @MainActor (PlayerVideoInterruption) -> Void) {
        let id = UUID()
        videoFailureObservation = id
        observePlayerVideoFailure(includingStalls: includingStalls) { [weak self] interruption in
            guard let self, self.videoFailureObservation == id else { return }
            self.videoFailureObservation = nil
            guard let interruption else { return }
            if !interruption.isStall { self.presentedMediaSize = nil }
            onFailure(interruption)
        }
    }

    private func beginPresentation() {
        cancelPresentation()
        guard let retry = contentLoadCoordinator.retryActionForCurrentContent() else { return }
        presentation = Presentation(retry: retry)
        onArtworkPresentation?(.pending)
        updatePresentationTimeout()
    }

    private var canPresentArtwork: Bool {
        guard let window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible) && !isHiddenOrHasHiddenAncestor
    }

    private func updatePresentationTimeout() {
        guard let presentation, artworkErrorView == nil else { return }
        guard canPresentArtwork else {
            presentation.pause()
            return
        }
        guard presentation.timeout == nil else { return }
        var timeout: Duration = .seconds(60)
#if DEBUG
        if let presentationTimeoutForTesting { timeout = presentationTimeoutForTesting }
#endif
        let remaining = max(.zero, timeout - presentation.visibleDuration)
        presentation.visibleSince = .now
        presentation.timeout = Task { @MainActor [weak self, weak presentation] in
            do {
                try await Task.sleep(for: remaining, clock: .suspending)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, let presentation, self.presentation === presentation else { return }
            presentation.pause()
            guard self.canPresentArtwork else { return }
            if let artBlocks = self.artBlocks {
                artBlocks.fail()
                return
            }
            self.showArtworkError("The artwork could not finish loading.", retry: presentation.retry)
        }
    }

    @objc private func retryPresentation() {
        guard let retryArtwork else { return }
        updateDependencyStatus(.loading)
        retryArtwork()
    }

    private func waitForArtworkPresentation() {
        guard let presentation else { return }
        presentation.readiness.check(probe: { [weak self] in
            guard let self else { return .stale }
            return await PlayerMediaPresentation.probe(self, kind: nil)
        }) { [weak self, weak presentation] outcome in
            guard let self, let presentation, self.presentation === presentation else { return }
            if let confirm = presentation.confirmMedia {
                guard await confirm(outcome), self.presentation === presentation else { return }
            }
            guard case let .presented(size) = outcome else {
                self.cancelPresentation()
                if let expectedURL = presentation.imageRetryURL {
                    self.retryImageInPlace(expectedURL: expectedURL)
                } else if self.artworkErrorView == nil {
                    self.showArtworkError("The artwork could not be displayed.", retry: presentation.retry)
                }
                return
            }
            self.cancelPresentation()
            self.updateDependencyStatus(nil)
            self.presentedMediaSize = size
            if let artBlocks = self.artBlocks {
                artBlocks.whenStable { [weak self] in self?.onArtworkPresentation?(.ready) }
            } else {
                self.onArtworkPresentation?(.ready)
            }
        }
    }

    private func performSuperLoadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        if !string.isEmpty {
            beginPresentation()
            if let artBlocks, let presentation {
                let html = artBlocks.start(in: self, reload: presentation.retry)
                return super.loadHTMLString(html, baseURL: baseURL ?? URL(string: "https://preview.artblocks.invalid/"))
            }
        }
        return super.loadHTMLString(string, baseURL: baseURL)
    }

    private func performSuperLoadFileURL(_ fileURL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
        beginPresentation()
        return super.loadFileURL(fileURL, allowingReadAccessTo: readAccessURL)
    }

    private func performSuperStopLoading() {
        cancelPresentation()
        super.stopLoading()
    }

    private var hasVisibleSize: Bool {
        hasVisibleSize(bounds)
    }

    private func loadPendingContentIfNeeded(oldRect: NSRect) {
        if oldRect.size != bounds.size { artBlocks?.viewportChanged() }
        contentLoadCoordinator.loadPendingContentIfNeeded(
            wasVisible: hasVisibleSize(oldRect),
            isVisible: hasVisibleSize
        )
    }

    private func hasVisibleSize(_ rect: NSRect) -> Bool {
        rect.size.width > 5 && rect.size.height > 5
    }

    private var locksPlayedContentCursor: Bool {
        passesPlayerGesturesThrough
    }

    private func updateLockedCursorTrackingArea() {
        if let lockedCursorTrackingArea {
            removeTrackingArea(lockedCursorTrackingArea)
            self.lockedCursorTrackingArea = nil
        }

        guard locksPlayedContentCursor else { return }

        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate],
            owner: self
        )
        addTrackingArea(trackingArea)
        lockedCursorTrackingArea = trackingArea
    }

    private func invalidateCursorRects() {
        guard let window else { return }
        window.invalidateCursorRects(for: self)
    }

    private func setLockedCursor() {
        NSCursor.arrow.set()
    }
}

extension PlayerWebView: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        contentLoadCoordinator.didCommit(navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        contentLoadCoordinator.didFinish(navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if contentLoadCoordinator.didFail(navigation, error: error) { artBlocks?.fail() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        artBlocks?.fail()
    }
}
