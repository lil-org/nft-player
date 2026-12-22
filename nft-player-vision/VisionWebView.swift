// ∅ 2026 lil org

import SwiftUI
import WebKit
import PlayerMedia

enum VisionWebContent {
    case artwork(ArtworkSource, preload: PlayerMediaLoader.ImagePreload? = nil)
    case localHTML(
        string: String, htmlDirectoryURL: URL, readAccessURL: URL,
        imageURL: URL? = nil, preload: PlayerMediaLoader.ImagePreload? = nil
    )
}

struct VisionWebView: UIViewRepresentable {
    let content: VisionWebContent
    let onLocalImagePresented: (() -> Void)?
    let onLocalLoadFailure: (@MainActor () async -> Void)?
    let allowsDependencyDownloads: Bool

    init(
        source: ArtworkSource,
        allowsDependencyDownloads: Bool = true,
        imagePreload: PlayerMediaLoader.ImagePreload? = nil
    ) {
        self.content = .artwork(source, preload: imagePreload)
        self.onLocalImagePresented = nil
        self.onLocalLoadFailure = nil
        self.allowsDependencyDownloads = allowsDependencyDownloads
    }

    init(
        content: VisionWebContent,
        onLocalImagePresented: (() -> Void)? = nil,
        onLocalLoadFailure: (@MainActor () async -> Void)? = nil
    ) {
        self.content = content
        self.onLocalImagePresented = onLocalImagePresented
        self.onLocalLoadFailure = onLocalLoadFailure
        self.allowsDependencyDownloads = true
    }

    func makeUIView(context: Context) -> VisionPlayerWebView {
        VisionPlayerWebView.make()
    }
    
    func updateUIView(_ uiView: VisionPlayerWebView, context: Context) {
        uiView.allowsDependencyDownloads = allowsDependencyDownloads
        uiView.load(
            content,
            onLocalImagePresented: onLocalImagePresented,
            onLocalLoadFailure: deferred(onLocalLoadFailure)
        )
    }

    static func dismantleUIView(_ uiView: VisionPlayerWebView, coordinator: ()) {
        uiView.unloadContent()
    }

    private func deferred(_ callback: (@MainActor () async -> Void)?) -> (() -> Void)? {
        guard let callback else { return nil }
        return {
            Task { @MainActor in await callback() }
        }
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
    private var imageCheck: (url: URL, readiness: PlayerImageReadiness)?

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
        onLocalImagePresented: (() -> Void)? = nil,
        onLocalLoadFailure: (() -> Void)? = nil
    ) {
        switch content {
        case let .artwork(source, preload):
            imageCheck = nil
            contentLoadCoordinator.onContentLoaded = nil
            dependencyLoader.load(source, baseURL: nil)
            updatePreload(preload)
        case let .localHTML(htmlString, htmlDirectoryURL, readAccessURL, imageURL, preload):
            if imageCheck?.url != imageURL { imageCheck = nil }
            contentLoadCoordinator.onContentLoaded = imageURL.map { url in
                { [weak self] in
                    self?.checkLocalImage(url, onPresented: onLocalImagePresented, onFailure: onLocalLoadFailure)
                }
            }
            loadLocalHTMLString(
                htmlString,
                htmlDirectoryURL: htmlDirectoryURL,
                allowingReadAccessTo: readAccessURL,
                onFailure: onLocalLoadFailure
            )
            updatePreload(preload)
        }
    }

    private func checkLocalImage(_ url: URL, onPresented: (() -> Void)?, onFailure: (() -> Void)?) {
        let readiness = PlayerImageReadiness()
        imageCheck = (url, readiness)
        readiness.check(url, evaluate: { [weak self] script in
            try? await self?.evaluateJavaScript(script) as? String
        }) { loaded in
            if loaded { onPresented?() } else { onFailure?() }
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
        dependencyLoader.loadHTMLString(string, baseURL: baseURL)
    }

    func loadLocalHTMLString(
        _ string: String,
        htmlDirectoryURL: URL,
        allowingReadAccessTo readAccessURL: URL,
        onSuccess: (() -> Void)? = nil,
        onFailure: (() -> Void)? = nil
    ) {
        dependencyLoader.reset()
        contentLoadCoordinator.loadLocalHTMLString(
            string,
            htmlDirectoryURL: htmlDirectoryURL,
            allowingReadAccessTo: readAccessURL,
            onSuccess: onSuccess,
            onFailure: onFailure
        )
    }

    func unloadContent() {
        contentLoadCoordinator.onContentLoaded = nil
        dependencyLoader.reset()
        contentLoadCoordinator.unloadContent()
    }

    override func stopLoading() {
        imageCheck = nil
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
        imageCheck = nil
        return super.loadHTMLString(string, baseURL: baseURL)
    }

    private func performSuperLoadFileURL(_ fileURL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation? {
        imageCheck = nil
        return super.loadFileURL(fileURL, allowingReadAccessTo: readAccessURL)
    }

    private func performSuperStopLoading() {
        imageCheck = nil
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
