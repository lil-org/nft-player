// ∅ 2026 lil org

import SwiftUI
import WebKit
import PlayerMedia

enum VisionWebContent {
    case artwork(ArtworkSource, preload: PlayerMediaLoader.ImagePreload? = nil)
    case fallback(String, media: PlayerMediaLoader.Fallback, preload: PlayerMediaLoader.ImagePreload?)
    case localHTML(
        page: PlayerMediaLoader.WebPage, kind: PlayerMediaDescriptor.WebMediaKind,
        htmlDirectoryURL: URL, readAccessURL: URL
    )
}

struct VisionWebView: UIViewRepresentable {
    let content: VisionWebContent
    let onLocalMediaPresented: (@MainActor () -> Void)?
    let onLocalFailure: (@MainActor (PlayerMediaLoader.Failure) -> Void)?
    let allowsDependencyDownloads: Bool

    init(
        source: ArtworkSource,
        allowsDependencyDownloads: Bool = true,
        imagePreload: PlayerMediaLoader.ImagePreload? = nil
    ) {
        self.content = .artwork(source, preload: imagePreload)
        self.onLocalMediaPresented = nil
        self.onLocalFailure = nil
        self.allowsDependencyDownloads = allowsDependencyDownloads
    }

    init(
        content: VisionWebContent,
        onLocalMediaPresented: (@MainActor () -> Void)? = nil,
        onLocalFailure: (@MainActor (PlayerMediaLoader.Failure) -> Void)? = nil
    ) {
        self.content = content
        self.onLocalMediaPresented = onLocalMediaPresented
        self.onLocalFailure = onLocalFailure
        self.allowsDependencyDownloads = true
    }

    func makeUIView(context: Context) -> VisionPlayerWebView {
        VisionPlayerWebView.make()
    }
    
    func updateUIView(_ uiView: VisionPlayerWebView, context: Context) {
        uiView.allowsDependencyDownloads = allowsDependencyDownloads
        uiView.load(
            content,
            onLocalMediaPresented: onLocalMediaPresented,
            onLocalFailure: onLocalFailure
        )
    }

    static func dismantleUIView(_ uiView: VisionPlayerWebView, coordinator: ()) {
        uiView.unloadContent()
    }
}

final class VisionPlayerWebView: WKWebView {

    private static var prewarmTask: Task<Void, Never>?
    private static var prewarmedWebView: VisionPlayerWebView?
    private static var didSchedulePrewarm = false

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
    private var dependencyStatusView: UIView?
    private struct MediaDocument {
        let id: UUID
        let presentation = PlayerMediaPresentation()
        var preload: PlayerMediaLoader.ImagePreload?
        var onImageFailure: (@MainActor () -> Void)?
    }

    private var mediaDocument: MediaDocument? {
        didSet {
            guard let oldValue, oldValue.onImageFailure != nil,
                  oldValue.presentation !== mediaDocument?.presentation else { return }
            evaluateJavaScript("window.cancelImageFailureObservation?.()", in: nil, in: .defaultClient, completionHandler: nil)
        }
    }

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

    static func make() -> VisionPlayerWebView {
        let webView = takePrewarmedWebView()
            ?? VisionPlayerWebView(frame: .zero, configuration: webConfiguration())
        webView.frame = .zero
        webView.isHidden = false
        webView.applyPlayerDefaults()
        return webView
    }

    static func scheduleFirstUsePrewarm() {
        guard !didSchedulePrewarm, prewarmedWebView == nil else { return }
        didSchedulePrewarm = true

        prewarmTask = Task {
            do {
                try await Task.sleep(for: .seconds(1.15))
                try Task.checkCancellation()
            } catch {
                return
            }
            prewarmTask = nil
            prewarmForFirstUseIfNeeded()
        }
    }

    private static func prewarmForFirstUseIfNeeded() {
        guard prewarmedWebView == nil else { return }
        guard UIApplication.shared.applicationState == .active else {
            didSchedulePrewarm = false
            return
        }

        let webView = VisionPlayerWebView(
            frame: CGRect(x: 0, y: 0, width: 8, height: 8),
            configuration: webConfiguration()
        )
        webView.isHidden = true
        webView.applyPlayerDefaults()
        webView.loadHTMLString("<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>", baseURL: nil)
        prewarmedWebView = webView
    }

    private static func takePrewarmedWebView() -> VisionPlayerWebView? {
        guard Thread.isMainThread else { return nil }
        let webView = prewarmedWebView
        prewarmedWebView = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        return webView
    }

    private static func webConfiguration() -> WKWebViewConfiguration {
        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.suppressesIncrementalRendering = true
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
        navigationDelegate = dependencyLoader
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .black
        scrollView.backgroundColor = .black
        scrollView.contentInsetAdjustmentBehavior = .never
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

    func load(
        _ content: VisionWebContent,
        onLocalMediaPresented: (@MainActor () -> Void)? = nil,
        onLocalFailure: (@MainActor (PlayerMediaLoader.Failure) -> Void)? = nil
    ) {
        switch content {
        case let .artwork(source, preload):
            mediaDocument = nil
            contentLoadCoordinator.onContentLoaded = nil
            dependencyLoader.load(source, baseURL: nil)
            updatePreload(preload)
        case let .fallback(html, media, preload):
            if let mediaDocument, mediaDocument.id != media.id {
                contentLoadCoordinator.invalidateRequestedContent()
            }
            let check: () -> Void = { [weak self] in
                self?.checkMedia(
                    id: media.id, kind: media.kind, expectedURL: media.kind == .video ? media.url : nil,
                    preload: preload, onPresented: media.onPresented, fallback: media
                )
            }
            contentLoadCoordinator.onContentLoaded = media.kind == .video ? nil : check
            if !contentLoadCoordinator.hasHTMLRequest(html, baseURL: nil) {
                dependencyLoader.reset()
                contentLoadCoordinator.loadHTMLString(html, baseURL: nil, onFailure: { [weak self] in
                    self?.mediaDocument = nil
                    media.onFailure(0)
                })
                if media.kind == .video { contentLoadCoordinator.whenCurrentHTMLCommits(check) }
            }
            mediaDocument?.preload = preload
            if mediaDocument?.presentation.isPresented == true { updatePreload(preload) }
        case let .localHTML(page, kind, htmlDirectoryURL, readAccessURL):
            if let mediaDocument, mediaDocument.id != page.id {
                contentLoadCoordinator.invalidateRequestedContent()
            }
            contentLoadCoordinator.onContentLoaded = { [weak self] in
                self?.checkMedia(
                    id: page.id, kind: kind, expectedURL: kind == .video ? page.fileURL : page.imageURL,
                    preload: page.preload, onPresented: onLocalMediaPresented, onLocalFailure: onLocalFailure
                )
            }
            dependencyLoader.reset()
            contentLoadCoordinator.loadLocalHTMLString(
                page.html,
                htmlDirectoryURL: htmlDirectoryURL,
                allowingReadAccessTo: readAccessURL,
                onFailure: { onLocalFailure?(.navigation) }
            )
            mediaDocument?.preload = page.preload
            if mediaDocument?.presentation.isPresented == true { updatePreload(page.preload) }
        }
    }

    private func checkMedia(
        id: UUID,
        kind: PlayerMediaDescriptor.WebMediaKind,
        expectedURL: URL?,
        preload: PlayerMediaLoader.ImagePreload?,
        onPresented: (@MainActor () -> Void)?,
        onLocalFailure: (@MainActor (PlayerMediaLoader.Failure) -> Void)? = nil,
        fallback: PlayerMediaLoader.Fallback? = nil
    ) {
        let document = MediaDocument(id: id, preload: preload)
        mediaDocument = document
        let onMediaFailure: @MainActor (TimeInterval) -> Void = { [weak self] position in
            if let fallback {
                self?.mediaDocument = nil
                fallback.onFailure(position)
            } else {
                onLocalFailure?(.media(position: position))
            }
        }
        document.presentation.check { [weak self, weak presentation = document.presentation] in
            guard let self else { return .stale }
            if kind == .video, let fallback {
                _ = try? await callAsyncJavaScript("""
                    if (document.readyState === "loading") {
                        await new Promise(resolve => document.addEventListener("DOMContentLoaded", () => resolve(), { once: true }));
                    }
                    """, contentWorld: .page)
                guard !Task.isCancelled, let presentation, mediaDocument?.presentation === presentation else { return .stale }
                observeVideo(presentation, onFailure: onMediaFailure, onStall: fallback.onStall)
            }
            return await PlayerMediaPresentation.probe(
                self, kind: kind, expectedURL: expectedURL, requiresVideoProgress: kind == .video && fallback != nil
            )
        } completion: { [weak self, weak presentation = document.presentation] outcome in
            guard let self, let presentation, mediaDocument?.presentation === presentation else { return }
            guard outcome.isPresented else {
                if let onLocalFailure, let failure = outcome.failure, kind == .image || failure == .navigation {
                    onLocalFailure(failure)
                    return
                }
                guard kind == .video else {
                    onMediaFailure(0)
                    return
                }
                let failure = await videoFailure()
                guard mediaDocument?.presentation === presentation else { return }
                if fallback == nil, !failure.isMediaError {
                    onLocalFailure?(.navigation)
                } else {
                    onMediaFailure(failure.position)
                }
                return
            }
            if kind == .video, fallback == nil {
                observeVideo(presentation, onFailure: onMediaFailure, onStall: nil)
            } else if kind == .image, let fallback {
                observeImageFailure(presentation, url: fallback.url) { onMediaFailure(0) }
            }
            updatePreload(mediaDocument?.preload)
            onPresented?()
        }
    }

    private func observeImageFailure(
        _ presentation: PlayerMediaPresentation, url: URL, onFailure: @escaping @MainActor () -> Void
    ) {
        mediaDocument?.onImageFailure = onFailure
        callAsyncJavaScript(
            """
            const id = "\(PlayerMediaHTML.imageElementId)";
            const image = document.getElementById(id);
            const isCurrent = () => document.getElementById(id) === image && image.getAttribute("src") === expectedURL;
            if (!(image instanceof HTMLImageElement) || !isCurrent()) return false;
            if (image.complete && (!image.naturalWidth || !image.naturalHeight)) return true;
            return await new Promise(resolve => {
                const listeners = new AbortController();
                const options = { signal: listeners.signal };
                function finish(failed) {
                    listeners.abort();
                    delete window.cancelImageFailureObservation;
                    resolve(failed);
                }
                window.cancelImageFailureObservation = () => finish(false);
                window.addEventListener("pagehide", window.cancelImageFailureObservation, options);
                image.addEventListener("error", event => {
                    if (event.target === image && isCurrent()) finish(true);
                }, options);
            });
            """,
            arguments: ["expectedURL": url.absoluteString], in: nil, in: .defaultClient
        ) { [weak self, weak presentation] result in
            guard let self, let presentation, mediaDocument?.presentation === presentation,
                  (try? result.get()) as? Bool == true else { return }
            mediaDocument?.onImageFailure?()
        }
    }

    private func videoFailure() async -> (position: TimeInterval, isMediaError: Bool) {
        let result = try? await evaluateJavaScript("""
            (() => {
                const video = document.getElementById("\(PlayerMediaHTML.videoElementId)");
                if (!(video instanceof HTMLVideoElement)) return null;
                const invalidSize = video.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA
                    && (!video.videoWidth || !video.videoHeight);
                return { position: video.currentTime, isMediaError: !!video.error || invalidSize };
            })()
            """) as? [String: Any]
        return (result?["position"] as? TimeInterval ?? 0, result?["isMediaError"] as? Bool ?? false)
    }

    private func observeVideo(
        _ presentation: PlayerMediaPresentation,
        onFailure: @escaping @MainActor (TimeInterval) -> Void,
        onStall: (@MainActor (TimeInterval, @escaping PlayerMediaLoader.StallCheck) -> Void)?
    ) {
        guard mediaDocument?.presentation === presentation else { return }
        observePlayerVideoFailure(includingStalls: onStall != nil) { [weak self, weak presentation] interruption in
            guard let self, let presentation, let interruption, mediaDocument?.presentation === presentation else { return }
            guard interruption.isStall, let onStall else {
                presentation.cancel()
                onFailure(interruption.position)
                return
            }
            observeVideo(presentation, onFailure: onFailure, onStall: onStall)
            onStall(interruption.position) { [weak self, weak presentation] completion in
                guard let self, let presentation, mediaDocument?.presentation === presentation else { return completion(nil) }
                checkPlayerVideoStall(at: interruption.position) { [weak self] position in
                    guard let self, mediaDocument?.presentation === presentation else { return completion(nil) }
                    completion(position)
                }
            }
        }
    }

    private func updatePreload(_ preload: PlayerMediaLoader.ImagePreload?) {
        guard let preload else {
            contentLoadCoordinator.whenCurrentContentLoads(nil)
            return
        }
        contentLoadCoordinator.whenCurrentContentLoads(key: preload.next) { [weak self] in
            self?.evaluateJavaScript(preload.script, completionHandler: nil)
        }
    }

    @discardableResult override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        mediaDocument = nil
        contentLoadCoordinator.onContentLoaded = nil
        return dependencyLoader.loadHTMLString(string, baseURL: baseURL)
    }

    func unloadContent() {
        contentLoadCoordinator.onContentLoaded = nil
        dependencyLoader.reset()
        contentLoadCoordinator.unloadContent()
    }

    override func stopLoading() {
        mediaDocument = nil
        dependencyLoader.reset()
        contentLoadCoordinator.prepareForStopLoading()
        super.stopLoading()
    }

    private func updateDependencyStatus(_ status: PlayerWebDependencyLoader.Status?) {
        dependencyStatusView?.removeFromSuperview()
        dependencyStatusView = nil
        isUserInteractionEnabled = status == .failed
        guard let status else { return }
        let overlay = UIView(frame: bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = .black
        addSubview(overlay)
        dependencyStatusView = overlay
        guard let message = status.message else { return }
        let label = UILabel()
        label.text = message
        label.textColor = .white
        label.textAlignment = .center
        label.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        let retry = UIButton(type: .system)
        retry.setTitle(Strings.retry, for: .normal)
        retry.addTarget(dependencyLoader, action: #selector(PlayerWebDependencyLoader.retry), for: .touchUpInside)
        stack.addArrangedSubview(retry)
        overlay.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, multiplier: 0.85)
        ])
    }

    private func performSuperLoadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        mediaDocument = nil
        return super.loadHTMLString(string, baseURL: baseURL)
    }

    private func performSuperLoadFileURL(_ fileURL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
        mediaDocument = nil
        return super.loadFileURL(fileURL, allowingReadAccessTo: readAccessURL)
    }

    private func performSuperStopLoading() {
        mediaDocument = nil
        super.stopLoading()
    }

    private var hasVisibleSize: Bool {
        hasVisibleSize(bounds)
    }

    private func loadPendingContentIfNeeded(oldRect: CGRect) {
        contentLoadCoordinator.loadPendingContentIfNeeded(
            wasVisible: hasVisibleSize(oldRect),
            isVisible: hasVisibleSize
        )
    }

    private func hasVisibleSize(_ rect: CGRect) -> Bool {
        rect.size.width > 5 && rect.size.height > 5
    }
}
