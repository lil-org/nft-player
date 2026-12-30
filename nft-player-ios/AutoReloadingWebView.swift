// ∅ 2026 lil org

import UIKit
import WebKit
import PlayerMedia

private final class ArtBlocksRenderingMessageHandler: NSObject, WKScriptMessageHandler {
    weak var webView: AutoReloadingWebView?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        webView?.receiveArtBlocksRenderingMessage(message)
    }

    @objc func startupDisplayFrame(_ displayLink: CADisplayLink) {
        guard let webView else { displayLink.invalidate(); return }
        webView.loadArtworkOnDisplayFrame(displayLink)
    }
}

class AutoReloadingWebView: WKWebView, WKNavigationDelegate {

    private enum ArtworkPresentation {
        case waiting, ready, presented
    }

    private static var prewarmTimer: Timer?
    private static var prewarmedWebView: AutoReloadingWebView?
    private static var didSchedulePrewarm = false

    private var artworkCollectionId: String?
    private var artworkTokenId: String?
    private var artworkErrorHandler: ((String) -> Void)?
    private var artworkSource: ArtworkSource?
    private var preparedArtwork: ArtworkDocument?
    private let dependencyLoadGate = ArtworkContentResolver.makeDocumentLoadGate()
    private var dependencyRequest: (source: ArtworkSource, baseURL: URL?)?
    private var dependencyNavigation: WKNavigation?
    private var didReportDependencyError = false
    private var artworkDependencyCover: UIView?
    var dependencyErrorHandler: ((String) -> Void)?
    var hasPersistentDependencyContent: Bool { dependencyRequest != nil }
    var artworkDependencyCache: PersistentArtworkDependencyCache {
        get { dependencyLoadGate.cache }
        set { dependencyLoadGate.cache = newValue }
    }
    private var artworkBaseURL: URL?
    private var hasArtworkPresentationHandler = false
    private var artworkStartupDisplayLink: CADisplayLink?
    private var pendingArtworkSize: CGSize?
    private var artworkRevealTask: Task<Void, Never>?
    private var artworkPresentation = ArtworkPresentation.waiting
    private var artworkCover: UIImageView?
    private var artworkLastPresentedImage: UIImage?
    var artworkRenderedSize: CGSize? { usesStableArtworkPresentation ? artworkScale?.viewportSize : nil }
    var usesStableArtworkPresentation: Bool {
        preparedArtwork?.startupProfile(collectionId: artworkCollectionId, tokenId: artworkTokenId) != nil
    }
    var artworkIsPresented: Bool { usesStableArtworkPresentation && artworkCover?.isHidden == true }
#if DEBUG || targetEnvironment(simulator)
    var startupTimeoutForTesting: Duration?

    static func resetStartupCalibrationsForTesting() {
        ArtBlocksStartupCalibration.resetForTesting()
    }

    static func reloadStartupCalibrationsForTesting() {
        ArtBlocksStartupCalibration.reloadForTesting()
    }
#endif
    private var artworkGeneration: String?
    private var artworkNavigation: WKNavigation?
    private var artworkLoadTimeout: Task<Void, Never>?
    private var artworkResolutionReloadTask: Task<Void, Never>?
    private var artworkScale: ArtBlocksRenderScale?
    private var artworkCorrection: (scale: ArtBlocksRenderScale, zoom: CGFloat)?
    private var didReportArtworkError = false
    private let artworkMessageHandler = ArtBlocksRenderingMessageHandler()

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

    static var new: AutoReloadingWebView {
        let wkWebView = takePrewarmedWebView() ?? AutoReloadingWebView(frame: .zero, configuration: webConfiguration())
        wkWebView.frame = .zero
        wkWebView.applyPlayerDefaults()
        wkWebView.isHidden = false
        return wkWebView
    }

    static func newArtBlocksRenderer() -> AutoReloadingWebView {
        let webView = AutoReloadingWebView(
            frame: .zero,
            configuration: webConfiguration(suppressesIncrementalRendering: false)
        )
        webView.applyPlayerDefaults()
        return webView
    }

    isolated deinit {
        dependencyLoadGate.cancel()
        artworkLoadTimeout?.cancel()
        artworkResolutionReloadTask?.cancel()
        artworkStartupDisplayLink?.invalidate()
        artworkRevealTask?.cancel()
    }

    func configureArtBlocksRendering(
        collectionId: String,
        tokenId: String,
        onError: @escaping (String) -> Void
    ) {
        clearArtBlocksRendering()
        artworkCollectionId = collectionId
        artworkTokenId = tokenId
        pageZoom = 1
        artworkErrorHandler = onError
        artworkMessageHandler.webView = self
        configuration.userContentController.add(artworkMessageHandler, name: "artBlocksPreviewError")
        configuration.userContentController.add(artworkMessageHandler, name: "artBlocksPreviewReady")
        configuration.userContentController.add(artworkMessageHandler, name: "artBlocksPreviewResolution")
    }

    func clearArtBlocksRendering() {
        let wasArtBlocksRendering = artworkCollectionId != nil
        cancelArtworkLoad()
        if wasArtBlocksRendering {
            pageZoom = 1
        }
        artworkCollectionId = nil
        artworkTokenId = nil
        artworkErrorHandler = nil
        artworkSource = nil
        preparedArtwork = nil
        dependencyLoadGate.reset()
        dependencyRequest = nil
        dependencyNavigation = nil
        didReportDependencyError = false
        removeArtworkDependencyCover()
        artworkBaseURL = nil
        artworkCover?.removeFromSuperview()
        artworkCover = nil
        artworkLastPresentedImage = nil
        configuration.userContentController.removeScriptMessageHandler(forName: "artBlocksPreviewError")
        configuration.userContentController.removeScriptMessageHandler(forName: "artBlocksPreviewReady")
        configuration.userContentController.removeScriptMessageHandler(forName: "artBlocksPreviewResolution")
        configuration.userContentController.removeScriptMessageHandler(forName: "artBlocksPreviewPresentation")
        hasArtworkPresentationHandler = false
    }

    func retryArtwork() {
        if let request = dependencyRequest {
            invalidateRequestedContent()
            loadArtwork(request.source, baseURL: request.baseURL)
            return
        }
        guard artworkCollectionId != nil, let artworkSource else { return }
        let baseURL = artworkBaseURL
        invalidateRequestedContent()
        loadArtwork(artworkSource, baseURL: baseURL)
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
        guard UIApplication.shared.applicationState == .active else {
            didSchedulePrewarm = false
            return
        }

        let webView = AutoReloadingWebView(frame: CGRect(x: 0, y: 0, width: 8, height: 8), configuration: webConfiguration())
        webView.isHidden = true
        webView.isUserInteractionEnabled = false
        webView.applyPlayerDefaults()
        webView.loadHTMLString("<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>", baseURL: nil)
        prewarmedWebView = webView
    }

    private static func takePrewarmedWebView() -> AutoReloadingWebView? {
        let webView = prewarmedWebView
        prewarmedWebView = nil
        prewarmTimer?.invalidate()
        prewarmTimer = nil
        return webView
    }

    private static func webConfiguration(suppressesIncrementalRendering: Bool = true) -> WKWebViewConfiguration {
        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.suppressesIncrementalRendering = suppressesIncrementalRendering
        webConfiguration.allowsInlineMediaPlayback = true
        webConfiguration.mediaTypesRequiringUserActionForPlayback = []
        webConfiguration.userContentController.addUserScript(
            WKUserScript(
                source: "document.addEventListener('contextmenu', function(e) { e.preventDefault(); }, false);",
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )
        return webConfiguration
    }

    private func applyPlayerDefaults() {
        navigationDelegate = self
        isOpaque = false
        backgroundColor = .black
        underPageBackgroundColor = .black
        scrollView.backgroundColor = .black
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.hideAutomaticScrollEdgeEffects()
    }

    func makePlayerBackgroundTransparent() {
        makeBackgroundTransparent()
        underPageBackgroundColor = .clear
        scrollView.makeBackgroundTransparent()
    }
    
    override var bounds: CGRect {
        didSet {
            loadPendingContentIfNeeded(oldRect: oldValue)
        }
    }
    
    override var frame: CGRect {
        didSet {
            loadPendingContentIfNeeded(oldRect: oldValue)
        }
    }
    
    @discardableResult override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        loadArtwork(.html(string), baseURL: baseURL)
    }

    func updateImageFallbackPreload(_ url: URL?) {
        guard let url else {
            contentLoadCoordinator.whenCurrentContentLoads(nil)
            return
        }
        contentLoadCoordinator.whenCurrentContentLoads(key: url) { [weak self] in
            self?.preloadPlayerImage(url)
        }
    }

    @discardableResult
    func loadArtwork(_ source: ArtworkSource, baseURL: URL?) -> WKNavigation? {
        let resolvedBaseURL = artworkCollectionId != nil
            ? (baseURL ?? URL(string: "https://preview.artblocks.invalid/"))
            : baseURL
        let context = [artworkCollectionId ?? "", artworkTokenId ?? "", resolvedBaseURL?.absoluteString ?? ""].joined(separator: "|")
        let handled = dependencyLoadGate.load(
            source, context: context, forcePreparation: artworkCollectionId != nil,
            onStart: { [weak self] in
                guard let self else { return }
                self.invalidateRequestedContent(preservingDependencyRequest: true)
                self.dependencyRequest = (source, resolvedBaseURL)
                self.didReportDependencyError = false
                self.artworkSource = self.artworkCollectionId == nil ? nil : source
                self.preparedArtwork = nil
                self.artworkBaseURL = resolvedBaseURL
                self.showArtworkDependencyCover()
                if self.url != nil { self.performSuperBlankLoad() }
            },
            onReady: { [weak self] document in
                guard let self else { return }
                self.dependencyRequest = (source, resolvedBaseURL)
                self.didReportDependencyError = false
                self.loadPreparedHTML(document, originalSource: source, baseURL: resolvedBaseURL)
            },
            onFailure: { [weak self] _ in self?.reportDependencyError() }
        )
        guard !handled, case let .html(string) = source else { return nil }
        dependencyRequest = nil
        dependencyNavigation = nil
        didReportDependencyError = false
        removeArtworkDependencyCover()
        return contentLoadCoordinator.loadHTMLString(string, baseURL: resolvedBaseURL)
    }

    private func loadPreparedHTML(
        _ document: ArtworkDocument,
        originalSource: ArtworkSource,
        baseURL resolvedBaseURL: URL?
    ) {
        if usesStableArtworkPresentation, artworkSource == originalSource, artworkBaseURL == resolvedBaseURL,
           artworkGeneration != nil, !didReportArtworkError, pendingArtworkSize == nil,
           artworkScale?.matchesViewport(in: self) == true {
            return
        }
        if artworkCollectionId != nil {
            artworkSource = originalSource
            preparedArtwork = document
            artworkBaseURL = resolvedBaseURL
            if usesStableArtworkPresentation {
                if !hasArtworkPresentationHandler {
                    configuration.userContentController.add(artworkMessageHandler, name: "artBlocksPreviewPresentation")
                    hasArtworkPresentationHandler = true
                }
                showArtworkCover()
                scheduleArtworkStartup()
                return
            }
        }
        contentLoadCoordinator.loadHTMLString(document.html, baseURL: resolvedBaseURL)
    }

    func loadMediaHTML(_ html: String, location: PlayerMediaHTMLLocation, completion: @escaping (Bool) -> Void) {
        dependencyLoadGate.reset()
        dependencyRequest = nil
        dependencyNavigation = nil
        removeArtworkDependencyCover()
        let success = { completion(true) }
        let failure = { completion(false) }
        switch location {
        case .inline:
            contentLoadCoordinator.loadHTMLString(html, baseURL: nil, onSuccess: success, onFailure: failure)
        case let .file(directory, readAccess):
            contentLoadCoordinator.loadLocalHTMLString(
                html, htmlDirectoryURL: directory, allowingReadAccessTo: readAccess,
                onSuccess: success, onFailure: failure
            )
        }
    }

    func observeVideoStartupStall(_ onStall: @escaping @MainActor () -> Void) {
        contentLoadCoordinator.whenCurrentHTMLCommits { [weak self] in
            self?.observePlayerVideoFailure { interruption in
                if interruption?.isStall == true { onStall() }
            }
        }
    }

    func invalidateRequestedContent() {
        invalidateRequestedContent(preservingDependencyRequest: false)
    }

    private func invalidateRequestedContent(preservingDependencyRequest: Bool) {
        if !preservingDependencyRequest { dependencyRequest = nil }
        cancelArtworkLoad(preservingDependencyRequest: preservingDependencyRequest)
        contentLoadCoordinator.invalidateRequestedContent()
    }

    func unloadContent() {
        clearArtBlocksRendering()
        contentLoadCoordinator.unloadContent()
    }

    override func stopLoading() {
        dependencyRequest = nil
        cancelArtworkLoad()
        contentLoadCoordinator.prepareForStopLoading()
        super.stopLoading()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        contentLoadCoordinator.didCommit(navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        contentLoadCoordinator.didFinish(navigation)
        if let navigation, navigation === dependencyNavigation {
            removeArtworkDependencyCover()
        }
        if let navigation, navigation === artworkNavigation, !usesStableArtworkPresentation {
            artworkLoadTimeout?.cancel()
            artworkLoadTimeout = nil
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        contentLoadCoordinator.didFail(navigation, error: error)
        reportArtworkNavigationFailure(navigation, error: error)
        reportDependencyNavigationFailure(navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        contentLoadCoordinator.didFail(navigation, error: error)
        reportArtworkNavigationFailure(navigation, error: error)
        reportDependencyNavigationFailure(navigation, error: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if artworkCollectionId == nil, dependencyNavigation != nil { reportDependencyError() }
        guard artworkGeneration != nil else { return }
        reportArtworkError("The artwork renderer stopped. Try again, or move to another item.")
    }

    private func performSuperLoadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        guard let artworkCollectionId, let artworkTokenId, let preparedArtwork else {
            let navigation = super.loadHTMLString(string, baseURL: baseURL)
            dependencyNavigation = dependencyRequest == nil ? nil : navigation
            return navigation
        }
        cancelArtworkLoad()
        let scale: ArtBlocksRenderScale
        if let correction = artworkCorrection, correction.scale.matchesViewport(in: self) {
            scale = correction.scale
            pageZoom = correction.zoom
        } else {
            scale = ArtBlocksRenderScale(
                collectionId: artworkCollectionId, tokenId: artworkTokenId, document: preparedArtwork, webView: self
            )
            pageZoom = scale.initialZoom
        }
        artworkScale = scale
        showArtworkCover()
        let generation = UUID().uuidString
        artworkGeneration = generation
        let document = scale.html(for: preparedArtwork, generation: generation, in: self)
        let navigation = super.loadHTMLString(document, baseURL: baseURL)
        artworkNavigation = navigation
        dependencyNavigation = dependencyRequest == nil ? nil : navigation
        scale.didLoad(pageZoom: pageZoom)
        var timeout: Duration = .seconds(60)
#if DEBUG || targetEnvironment(simulator)
        if usesStableArtworkPresentation, let startupTimeoutForTesting { timeout = startupTimeoutForTesting }
#endif
        artworkLoadTimeout = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard let self, self.artworkGeneration == generation else { return }
            self.reportArtworkError("The artwork could not finish loading. Retry or move to another item.")
        }
        return navigation
    }

    private func performSuperLoadFileURL(_ fileURL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
        super.loadFileURL(fileURL, allowingReadAccessTo: readAccessURL)
    }

    private func performSuperStopLoading() {
        super.stopLoading()
    }

    fileprivate func receiveArtBlocksRenderingMessage(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let generation = artworkGeneration,
              body["generation"] as? String == generation,
              body["collectionId"] as? String == artworkCollectionId,
              body["tokenId"] as? String == artworkTokenId else {
            return
        }
        if message.name == "artBlocksPreviewReady" {
            if !usesStableArtworkPresentation {
                artworkLoadTimeout?.cancel()
                artworkLoadTimeout = nil
            }
        } else if message.name == "artBlocksPreviewPresentation" {
            if artworkPresentation == .waiting { artworkPresentation = .ready }
            revealStableArtworkIfPossible(generation: generation)
        } else if message.name == "artBlocksPreviewResolution" {
            receiveArtworkResolution(body, generation: generation)
        } else if let message = body["message"] as? String {
            reportArtworkError(message)
        }
    }

    private func scheduleArtworkStartup() {
        cancelArtworkStartupFrame()
        pendingArtworkSize = bounds.size
        guard hasVisibleSize else { return }
        let displayLink = CADisplayLink(target: artworkMessageHandler,
                                      selector: #selector(ArtBlocksRenderingMessageHandler.startupDisplayFrame(_:)))
        artworkStartupDisplayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    private func cancelArtworkStartupFrame() {
        artworkStartupDisplayLink?.invalidate()
        artworkStartupDisplayLink = nil
        pendingArtworkSize = nil
    }

    fileprivate func loadArtworkOnDisplayFrame(_ displayLink: CADisplayLink) {
        guard displayLink === artworkStartupDisplayLink else { displayLink.invalidate(); return }
        superview?.layoutIfNeeded()
        guard displayLink === artworkStartupDisplayLink else { return }
        guard hasVisibleSize, pendingArtworkSize == bounds.size else {
            scheduleArtworkStartup()
            return
        }
        cancelArtworkStartupFrame()
        if let generation = artworkGeneration, artworkScale?.matchesViewport(in: self) == true {
            revealStableArtworkIfPossible(generation: generation)
        } else {
            reloadPreparedArtwork()
        }
    }

    private func showArtworkCover(image: UIImage? = nil) {
        guard usesStableArtworkPresentation else { return }
        artworkRevealTask?.cancel()
        artworkRevealTask = nil
        if artworkCover == nil {
            let cover = UIImageView(frame: bounds)
            cover.backgroundColor = .black
            cover.contentMode = .scaleAspectFit
            cover.isUserInteractionEnabled = false
            cover.isAccessibilityElement = false
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(cover)
            artworkCover = cover
        }
        if let image { artworkCover?.image = image }
        artworkCover?.isHidden = false
        if let artworkCover { bringSubviewToFront(artworkCover) }
    }

    private func revealStableArtworkIfPossible(generation: String) {
        guard usesStableArtworkPresentation, artworkPresentation != .waiting, !didReportArtworkError,
              artworkCover?.isHidden != true,
              artworkResolutionReloadTask == nil, artworkGeneration == generation,
              pendingArtworkSize == nil, let artworkScale, artworkScale.matchesSize(in: self) else { return }
        guard artworkScale.matchesViewport(in: self) else { scheduleArtworkStartup(); return }
        artworkPresentation = .presented
        artworkCover?.isHidden = true
        artworkCover?.image = nil
        artworkLoadTimeout?.cancel()
        artworkLoadTimeout = nil
        artworkRevealTask?.cancel()
        artworkRevealTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.artworkGeneration == generation, self.artworkResolutionReloadTask == nil,
                  self.pendingArtworkSize == nil,
                  self.artworkScale?.matchesSize(in: self) == true,
                  !self.didReportArtworkError else { return }
            let image = try? await self.takeSnapshot(configuration: nil)
            guard !Task.isCancelled, self.artworkGeneration == generation else { return }
            self.artworkRevealTask = nil
            self.artworkLastPresentedImage = image
        }
    }

    private func receiveArtworkResolution(_ body: [String: Any], generation: String) {
        guard !didReportArtworkError, artworkResolutionReloadTask == nil, pendingArtworkSize == nil,
              var scale = artworkScale, scale.matchesViewport(in: self) else { return }
        switch scale.update(for: body, pageZoom: pageZoom) {
        case .ignore:
            return
        case .settled:
            artworkScale = scale
            revealStableArtworkIfPossible(generation: generation)
        case let .reload(zoom):
            scheduleArtworkResolutionReload(zoom: zoom, generation: generation, scale: scale)
        }
    }

    private func scheduleArtworkResolutionReload(zoom: CGFloat, generation: String, scale: ArtBlocksRenderScale) {
        artworkResolutionReloadTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, self.artworkGeneration == generation else { return }
            let needsSnapshot = self.usesStableArtworkPresentation && self.artworkCover?.isHidden == true
                && scale.matchesViewport(in: self)
            let snapshot = needsSnapshot ? try? await self.takeSnapshot(configuration: nil) : nil
            guard !Task.isCancelled, self.artworkGeneration == generation else { return }
            self.artworkResolutionReloadTask = nil
            guard self.artworkScale != nil, scale.matchesViewport(in: self) else { return }
            self.showArtworkCover(image: snapshot)
            self.reloadPreparedArtwork(correction: (scale, zoom))
        }
    }

    private func reloadPreparedArtwork(correction: (scale: ArtBlocksRenderScale, zoom: CGFloat)? = nil) {
        guard let html = preparedArtwork?.html else { return }
        cancelArtworkLoad()
        artworkCorrection = correction
        defer { artworkCorrection = nil }
        contentLoadCoordinator.invalidateRequestedContent()
        contentLoadCoordinator.loadHTMLString(html, baseURL: artworkBaseURL)
    }

    private func reportArtworkNavigationFailure(_ navigation: WKNavigation?, error: Error) {
        guard let navigation, navigation === artworkNavigation else { return }
        let error = error as NSError
        guard error.domain != NSURLErrorDomain || error.code != NSURLErrorCancelled else { return }
        reportArtworkError(error.localizedDescription)
    }

    private func reportArtworkError(_ message: String) {
        guard let collectionId = artworkCollectionId,
              let tokenId = artworkTokenId,
              !didReportArtworkError else { return }
        guard artworkScale?.matchesSize(in: self) == true else {
            artworkScale = nil
            return
        }
        didReportArtworkError = true
        artworkResolutionReloadTask?.cancel()
        artworkResolutionReloadTask = nil
        artworkLoadTimeout?.cancel()
        artworkLoadTimeout = nil
        print("Art Blocks [\(collectionId)] token \(tokenId): \(message)")
        artworkErrorHandler?(message)
    }

    private func cancelArtworkLoad(preservingDependencyRequest: Bool = false) {
        if !preservingDependencyRequest { dependencyLoadGate.cancel() }
        cancelArtworkStartupFrame()
        dependencyNavigation = nil
        artworkGeneration = nil
        artworkScale = nil
        artworkPresentation = .waiting
        artworkNavigation = nil
        artworkLoadTimeout?.cancel()
        artworkLoadTimeout = nil
        artworkResolutionReloadTask?.cancel()
        artworkResolutionReloadTask = nil
        artworkRevealTask?.cancel()
        artworkRevealTask = nil
        didReportArtworkError = false
    }

    private func performSuperBlankLoad() {
        super.loadHTMLString("", baseURL: nil)
    }

    private func reportDependencyError() {
        guard dependencyRequest != nil, !didReportDependencyError else { return }
        didReportDependencyError = true
        let message = "The artwork dependencies could not be loaded. Retry or move to another item."
        if let dependencyErrorHandler { dependencyErrorHandler(message) }
        else { artworkErrorHandler?(message) }
    }

    private func reportDependencyNavigationFailure(_ navigation: WKNavigation?, error: Error) {
        let error = error as NSError
        guard artworkCollectionId == nil, let navigation, navigation === dependencyNavigation,
              error.domain != NSURLErrorDomain || error.code != NSURLErrorCancelled else { return }
        reportDependencyError()
    }

    private func showArtworkDependencyCover() {
        guard artworkDependencyCover == nil else { return }
        let cover = UIView(frame: bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = .black
        cover.isUserInteractionEnabled = false
        addSubview(cover)
        artworkDependencyCover = cover
        accessibilityElementsHidden = true
    }

    private func removeArtworkDependencyCover() {
        guard let artworkDependencyCover else { return }
        artworkDependencyCover.removeFromSuperview()
        self.artworkDependencyCover = nil
        accessibilityElementsHidden = false
    }

    func reloadArtworkAfterResize() {
        guard !didReportArtworkError, !didReportDependencyError,
              artworkGeneration != nil || pendingArtworkSize != nil else { return }
        if let generation = artworkGeneration, artworkScale?.matchesViewport(in: self) == true {
            cancelArtworkStartupFrame()
            revealStableArtworkIfPossible(generation: generation)
        } else if usesStableArtworkPresentation {
            showArtworkCover(image: artworkLastPresentedImage)
            scheduleArtworkStartup()
        } else if hasVisibleSize {
            reloadPreparedArtwork()
        }
    }

    private var hasVisibleSize: Bool {
        return bounds.size.width > 5 && bounds.size.height > 5
    }
    
    private func loadPendingContentIfNeeded(oldRect: CGRect) {
        if let scale = artworkScale, !scale.matchesSize(in: self) {
            artworkResolutionReloadTask?.cancel()
            artworkResolutionReloadTask = nil
            if artworkPresentation != .presented { artworkScale = nil }
            showArtworkCover(image: artworkLastPresentedImage)
        }
        if pendingArtworkSize != nil {
            if oldRect.size != bounds.size { scheduleArtworkStartup() }
            return
        }
        if artworkGeneration != nil, !hasVisibleSize(oldRect), hasVisibleSize {
            reloadArtworkAfterResize()
            return
        }
        contentLoadCoordinator.loadPendingContentIfNeeded(
            wasVisible: hasVisibleSize(oldRect),
            isVisible: hasVisibleSize
        )
    }
    
    private func hasVisibleSize(_ rect: CGRect) -> Bool {
        return rect.size.width > 5 && rect.size.height > 5
    }
    
}

extension UIScrollView {
    
    func hideAutomaticScrollEdgeEffects() {
        topEdgeEffect.isHidden = true
        bottomEdgeEffect.isHidden = true
        leftEdgeEffect.isHidden = true
        rightEdgeEffect.isHidden = true
    }
    
}
