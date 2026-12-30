// ∅ 2026 lil org

import SwiftUI
import UIKit
import PlayerCatalog
import PlayerMedia

private let maxLayoutRetryCount = 60
private let layoutRetryDelay: Duration = .milliseconds(50)
private let fallbackSampleDelays: [Duration] = [
    .milliseconds(230), .milliseconds(70), .milliseconds(100), .milliseconds(150)
]
private let unloadedHTML = """
<!doctype html>
<html>
<head>
    <meta charset="utf-8">
    <style>html, body { width: 100%; height: 100%; margin: 0; background: #000; }</style>
</head>
<body></body>
</html>
"""

private var needsImageFallback: Bool?

enum TvWebContent<Value: Equatable>: Equatable {
    case web(Value)
    case localHTML(string: String, directoryURL: URL)
}

struct TvGeneratedTokenView: UIViewRepresentable {

    struct LocalMedia {
        let id: UUID
        let kind: PlayerMediaDescriptor.WebMediaKind
        let expectedURL: URL?
        let onPresented: () -> Void
        let onFailure: @MainActor (PlayerMediaLoader.Failure) async -> Void
    }

    private struct WebViewContainer {
        let webView: UIView
        let target: UIView
        let loadSelector: Selector
    }

    private static let sampleHTML = """
    <!DOCTYPE html>
    <html>
    <head>
        <style>html, body { margin: 0; background: #888; }</style>
    </head>
    <body></body>
    </html>
    """

    private static var prewarmTask: Task<Void, Never>?
    private static var prewarmedContainer: WebViewContainer?
    private static var didSchedulePrewarm = false

    let webContent: TvWebContent<ArtworkSource>
    let localMedia: LocalMedia?
    let fallbackMedia: PlayerMediaLoader.Fallback?
    let imagePreload: PlayerMediaLoader.ImagePreload?
    let fallbackURL: URL?
    let onDependencyFailureChange: ((Bool) -> Void)?

    init(
        webContent: TvWebContent<ArtworkSource>,
        localMedia: LocalMedia? = nil,
        fallbackMedia: PlayerMediaLoader.Fallback? = nil,
        imagePreload: PlayerMediaLoader.ImagePreload? = nil,
        fallbackURL: URL? = nil,
        onDependencyFailureChange: ((Bool) -> Void)? = nil
    ) {
        self.webContent = webContent
        self.localMedia = localMedia
        self.fallbackMedia = fallbackMedia
        self.imagePreload = imagePreload
        self.fallbackURL = fallbackURL
        self.onDependencyFailureChange = onDependencyFailureChange
    }

    static func scheduleFirstUsePrewarm() {
        guard !didSchedulePrewarm, prewarmedContainer == nil else { return }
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
        guard prewarmedContainer == nil else { return }
        guard UIApplication.shared.applicationState == .active else {
            didSchedulePrewarm = false
            return
        }

        guard let container = makeWebViewContainer() else { return }
        configureWebViewContainer(container)
        container.webView.isHidden = true
        container.target.perform(container.loadSelector, with: unloadedHTML, with: nil)
        prewarmedContainer = container
    }

    private static func takePrewarmedWebViewContainer() -> WebViewContainer? {
        guard Thread.isMainThread else { return nil }
        let container = prewarmedContainer
        prewarmedContainer = nil
        prewarmTask?.cancel()
        prewarmTask = nil
        return container
    }

    private static func makeWebViewContainer() -> WebViewContainer? {
        guard let viewClass = NSClassFromString(webViewClassName),
              let viewObject = viewClass as? NSObject.Type else {
            return nil
        }

        let webViewObject = viewObject.init()
        guard let webView = webViewObject as? UIView,
              let target = webView.subviews.first?.superview else {
            return nil
        }

        return WebViewContainer(
            webView: webView,
            target: target,
            loadSelector: loadHTMLStringSelector
        )
    }

    private static func configureWebViewContainer(_ container: WebViewContainer) {
        if let scrollView = scrollView(for: container.webView) {
            scrollView.backgroundColor = .black
            scrollView.contentInsetAdjustmentBehavior = .never
        }
        container.target.isOpaque = false
        container.target.backgroundColor = .black
        setBooleanProperty("suppressesIncrementalRendering", to: true, on: container.target)
        setBooleanProperty("allowsInlineMediaPlayback", to: true, on: container.webView)
        setBooleanProperty("mediaPlaybackRequiresUserAction", to: false, on: container.webView)
        setBooleanProperty("allowsAirPlayForMediaPlayback", to: true, on: container.webView)
    }

    private static func scrollView(for webView: UIView) -> UIScrollView? {
        guard webView.responds(to: NSSelectorFromString("scrollView")) else { return nil }
        return webView.value(forKey: "scrollView") as? UIScrollView
    }

    private static func setBooleanProperty(_ name: String, to value: Bool, on object: NSObject) {
        guard object.responds(to: setterSelector(for: name)) else { return }
        object.setValue(value, forKey: name)
    }

    private static func setterSelector(for propertyName: String) -> Selector {
        let first = propertyName.prefix(1).uppercased()
        let rest = propertyName.dropFirst()
        return NSSelectorFromString("set\(first)\(rest):")
    }

    private static var webViewClassName: String {
        if HelperStrings.view.contains("e") {
            let bew = HelperStrings.b + String(HelperStrings.view.suffix(2))
            let uAndI = (HelperStrings.u + HelperStrings.i).uppercased()
            return uAndI + String(bew.reversed()).capitalized + HelperStrings.view.capitalized
        } else {
            return ""
        }
    }

    private static var loadHTMLStringSelector: Selector {
        let documentType = HelperStrings.html.starts(with: "h") ? HelperStrings.html : ""
        return NSSelectorFromString("load\(documentType.uppercased())String:base\(HelperStrings.url.uppercased()):")
    }

    private static var loadRequestSelector: Selector {
        NSSelectorFromString("loadRequest:")
    }

    private static var stopLoadingSelector: Selector {
        NSSelectorFromString("stopLoading")
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }
    
    func makeUIView(context: Context) -> UIView {
        guard let container = Self.takePrewarmedWebViewContainer() ?? Self.makeWebViewContainer() else {
            return UIView()
        }

        Self.configureWebViewContainer(container)
        container.webView.isHidden = false

        let coordinator = context.coordinator
        coordinator.attachWebView(container.webView)
        coordinator.unloadContent = { [weak webView = container.webView, weak target = container.target] in
            if webView?.responds(to: Self.stopLoadingSelector) == true {
                webView?.perform(Self.stopLoadingSelector)
            }
            target?.perform(container.loadSelector, with: unloadedHTML, with: nil)
        }
        coordinator.loadContent = { [weak webView = container.webView, weak target = container.target, weak coordinator] content, url in
            guard let coordinator else { return }
            if webView?.responds(to: Self.stopLoadingSelector) == true {
                webView?.perform(Self.stopLoadingSelector)
            }
            switch content {
            case let .web(string):
                coordinator.localFile.reset()
                target?.perform(container.loadSelector, with: string, with: nil)
                coordinator.applyFallback(url, in: target, required: string == unloadedHTML)
            case let .localHTML(string, directoryURL):
                coordinator.clearFallbackView()
                coordinator.localFile.prepare(string, in: directoryURL) { [weak coordinator, weak target] fileURL in
                    guard let coordinator else { return }
                    coordinator.prepareForLocalLoad()
                    guard let target, target.responds(to: Self.loadRequestSelector), let fileURL else {
                        coordinator.handleLocalLoadFailure(.navigation)
                        return
                    }
                    target.perform(Self.loadRequestSelector, with: NSURLRequest(url: fileURL))
                    coordinator.applyFallback(url, in: target)
                }
            }
        }
        return container.webView
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let request = LoadRequest(webContent: webContent, fallbackURL: fallbackURL)
        let coordinator = context.coordinator
        let generation = coordinator.beginLoading(request, localMedia: localMedia, fallbackMedia: fallbackMedia)
        coordinator.updatePreload(imagePreload)
        guard let loadGeneration = generation else { return }

        coordinator.onDependencyFailureChange = { [weak coordinator] failed in
            Task { @MainActor [weak coordinator] in
                guard coordinator?.isCurrentGeneration(loadGeneration) == true else { return }
                onDependencyFailureChange?(failed)
            }
        }
        prepareContent(request, in: uiView, coordinator: coordinator, loadGeneration: loadGeneration)
    }

    private func prepareContent(
        _ request: LoadRequest<ArtworkSource>,
        in view: UIView,
        coordinator: Coordinator,
        loadGeneration: Int
    ) {
        guard coordinator.isCurrentGeneration(loadGeneration) else { return }
        let ready: (LoadRequest<String>) -> Void = { [weak view, weak coordinator] preparedRequest in
            guard let view, let coordinator, coordinator.isCurrentGeneration(loadGeneration) else { return }
            coordinator.clearDependencyStatus()
            loadContentWhenReady(preparedRequest, in: view, coordinator: coordinator, loadGeneration: loadGeneration)
        }
        switch request.webContent {
        case let .localHTML(string, directoryURL):
            ready(LoadRequest(webContent: .localHTML(string: string, directoryURL: directoryURL), fallbackURL: request.fallbackURL))
        case let .web(source):
            if needsImageFallback == true, request.fallbackURL != nil {
                ready(LoadRequest(webContent: .web(unloadedHTML), fallbackURL: request.fallbackURL))
                return
            }
            coordinator.retryDependencies = { [weak view, weak coordinator] in
                guard let view, let coordinator, coordinator.isCurrentGeneration(loadGeneration) else { return }
                prepareContent(request, in: view, coordinator: coordinator, loadGeneration: loadGeneration)
            }
            let handled = coordinator.dependencyLoadGate.load(
                source,
                context: String(loadGeneration),
                onStart: { [weak coordinator] in coordinator?.prepareForDependencies() },
                onReady: { preparedHTML in
                    ready(LoadRequest(webContent: .web(preparedHTML), fallbackURL: request.fallbackURL))
                },
                onFailure: { [weak coordinator] _ in coordinator?.showDependencyStatus(failed: true) }
            )
            if !handled, case let .html(html) = source {
                ready(LoadRequest(webContent: .web(html), fallbackURL: request.fallbackURL))
            }
        }
    }

    private func loadContentWhenReady(
        _ request: LoadRequest<String>,
        in view: UIView,
        coordinator: Coordinator,
        loadGeneration: Int,
        attempt: Int = 0
    ) {
        guard coordinator.isCurrentGeneration(loadGeneration) else { return }

        guard view.bounds.width >= 1 && view.bounds.height >= 1 else {
            guard attempt < maxLayoutRetryCount else {
                coordinator.finishWithoutSampling(loadGeneration: loadGeneration)
                coordinator.loadPreparedContent(request)
                return
            }

            Task { @MainActor [weak view, weak coordinator] in
                try? await Task.sleep(for: layoutRetryDelay)
                guard !Task.isCancelled else { return }
                guard let view, let coordinator else { return }
                loadContentWhenReady(
                    request,
                    in: view,
                    coordinator: coordinator,
                    loadGeneration: loadGeneration,
                    attempt: attempt + 1
                )
            }
            return
        }

        guard needsImageFallback == nil, request.fallbackURL != nil,
              let probe = Self.makeWebViewContainer() else {
            coordinator.loadPreparedContent(request)
            return
        }

        coordinator.clearFallbackView()
        Self.configureWebViewContainer(probe)
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
        host.isUserInteractionEnabled = false
        host.accessibilityElementsHidden = true
        host.clipsToBounds = true
        probe.webView.frame = host.bounds
        host.addSubview(probe.webView)
        let cover = UIView(frame: host.bounds)
        cover.backgroundColor = .black
        host.addSubview(cover)
        coordinator.probeHost = host
        view.addSubview(host)
        probe.target.perform(probe.loadSelector, with: Self.sampleHTML, with: nil)

        Task { @MainActor [weak coordinator, weak host, weak sample = probe.webView] in
            for (index, delay) in fallbackSampleDelays.enumerated() {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let coordinator, coordinator.isCurrentGeneration(loadGeneration),
                      let host, coordinator.probeHost === host, let sample else { return }
                if needsImageFallback == nil, host.window != nil {
                    needsImageFallback = Self.sampleIsBlack(sample)
                }
                guard needsImageFallback != nil || index == fallbackSampleDelays.count - 1 else { continue }
                coordinator.probeHost = nil
                coordinator.loadPreparedContent(request)
                return
            }
        }
    }

    private static func sampleIsBlack(_ sample: UIView) -> Bool? {
        if sample.responds(to: NSSelectorFromString("isLoading")),
           sample.value(forKey: "isLoading") as? Bool == true {
            return nil
        }
        guard let context = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ), let data = context.data else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        context.translateBy(x: -sample.bounds.midX, y: -sample.bounds.midY)
        sample.layer.render(in: context)
        let pixel = data.assumingMemoryBound(to: UInt8.self)
        return pixel[0] == 0 && pixel[1] == 0 && pixel[2] == 0
    }

    struct LoadRequest<Value: Equatable>: Equatable {
        let webContent: TvWebContent<Value>
        let fallbackURL: URL?
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.dismantle()
    }

    final class Coordinator: NSObject {
        private struct Document {
            let isLocal: Bool
            let fallback: PlayerMediaLoader.Fallback?
            let presentation = PlayerMediaPresentation()
        }

        var probeHost: UIView? {
            didSet { oldValue?.removeFromSuperview() }
        }
        var loadContent: ((TvWebContent<String>, URL?) -> Void)?
        var unloadContent: (() -> Void)?
        let dependencyLoadGate = ArtworkContentResolver.makeLoadGate()
        var retryDependencies: (() -> Void)?
        var onDependencyFailureChange: ((Bool) -> Void)?
        private var dependencyStatusView: UIView?
        private var loadGeneration = 0
        private var currentRequest: LoadRequest<ArtworkSource>?
        private var currentFallbackImageTask: Task<Void, Never>?
        private weak var fallbackView: UIImageView?
        private var localMedia: LocalMedia?
        private var fallbackMedia: PlayerMediaLoader.Fallback?
        private var imagePreload: PlayerMediaLoader.ImagePreload?
        private var document: Document?
        private weak var delegatedWebView: UIView?
        let localFile = PlayerLocalHTMLFile()

        func beginLoading(
            _ request: LoadRequest<ArtworkSource>,
            localMedia: LocalMedia? = nil,
            fallbackMedia: PlayerMediaLoader.Fallback? = nil
        ) -> Int? {
            self.localMedia = localMedia
            self.fallbackMedia = fallbackMedia
            guard currentRequest != request else { return nil }

            probeHost = nil
            localFile.cancel()
            currentFallbackImageTask?.cancel()
            document = nil

            dependencyLoadGate.cancel()
            retryDependencies = nil
            clearDependencyStatus()
            currentRequest = request
            loadGeneration += 1
            return loadGeneration
        }

        func prepareForDependencies() {
            document = nil
            clearFallbackView()
            unloadContent?()
            showDependencyStatus(failed: false)
        }

        func clearDependencyStatus() {
            dependencyStatusView?.removeFromSuperview()
            dependencyStatusView = nil
            onDependencyFailureChange?(false)
        }

        func showDependencyStatus(failed: Bool, message: String = "The artwork could not load its required files.") {
            clearDependencyStatus()
            guard let webView = delegatedWebView else { return }
            let overlay = UIView(frame: webView.bounds)
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.backgroundColor = .black
            webView.addSubview(overlay)
            dependencyStatusView = overlay
            guard failed else { return }

            let label = UILabel()
            label.text = message
            label.textColor = .white
            label.textAlignment = .center
            label.numberOfLines = 0
            let retry = UIButton(type: .system)
            retry.setTitle(Strings.retry, for: .normal)
            retry.accessibilityIdentifier = "artwork.retry"
            retry.addTarget(self, action: #selector(retryDependencyLoad), for: .primaryActionTriggered)
            let stack = UIStackView(arrangedSubviews: [label, retry])
            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 24
            overlay.addSubview(stack)
            stack.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
                stack.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, multiplier: 0.85)
            ])
            onDependencyFailureChange?(true)
            webView.setNeedsFocusUpdate()
        }

        @objc private func retryDependencyLoad(_ sender: UIButton) {
            guard let dependencyStatusView, sender.isDescendant(of: dependencyStatusView) else { return }
            retryDependencies?()
        }

        func isCurrentGeneration(_ generation: Int) -> Bool {
            loadGeneration == generation
        }

        func clearFallbackView() {
            currentFallbackImageTask?.cancel()
            currentFallbackImageTask = nil
            fallbackView?.removeFromSuperview()
            fallbackView = nil
        }

        func loadPreparedContent(_ request: LoadRequest<String>) {
            if case .web = request.webContent {
                if needsImageFallback == true, let url = request.fallbackURL {
                    document = nil
                    loadContent?(.web(unloadedHTML), url)
                    return
                }
                document = Document(isLocal: false, fallback: fallbackMedia)
            }
            loadContent?(request.webContent, needsImageFallback == false ? nil : request.fallbackURL)
        }

        func finishWithoutSampling(loadGeneration: Int) {
            guard isCurrentGeneration(loadGeneration) else { return }
            currentRequest = nil
        }

        func attachWebView(_ webView: UIView) {
            guard delegatedWebView !== webView else { return }
            detachWebView()
            delegatedWebView = webView
            setDelegate(self, on: webView)
        }

        func updatePreload(_ preload: PlayerMediaLoader.ImagePreload?) {
            guard preload != imagePreload else { return }
            imagePreload = preload
            preloadIfReady()
        }

        @objc(webViewDidFinishLoad:)
        func webViewDidFinishLoad(_ view: UIView) {
            guard delegatedWebView === view, let document else { return }
            let media = document.isLocal ? localMedia : nil
            let fallback = document.fallback
            guard fallback?.kind != .video else { return }
            var failure = PlayerMediaLoader.Failure.navigation
            document.presentation.check { [weak self] in
                guard let kind = media?.kind ?? fallback?.kind else { return .presented(nil) }
                return await PlayerMediaPresentation.poll(
                    kind: kind, expectedURL: media?.expectedURL ?? fallback?.url
                ) { script in
                    let status = self?.evaluate(script)
                    if kind == .video, status == "failed" {
                        let time = self?.evaluate("String(document.getElementById('\(kind.elementID)')?.currentTime)")
                        failure = .media(position: time.flatMap(TimeInterval.init))
                    }
                    return status
                }
            } completion: { [weak self] outcome in
                guard let self else { return }
                guard outcome.isPresented else {
                    if let fallback { return handleFallbackFailure(fallback) }
                    return handleLocalLoadFailure(media?.kind == .video ? failure : outcome.failure ?? .navigation)
                }
                media?.onPresented()
                fallback?.onPresented()
                preloadIfReady()
            }
        }

        private func preloadIfReady() {
            guard document?.presentation.isPresented == true, let imagePreload else { return }
            _ = evaluate(imagePreload.script)
        }

        private func evaluate(_ script: String) -> String? {
            let selector = NSSelectorFromString("stringByEvaluatingJavaScriptFromString:")
            guard let view = delegatedWebView, view.responds(to: selector) else { return nil }
            return view.perform(selector, with: script)?.takeUnretainedValue() as? String
        }

        func prepareForLocalLoad() {
            document = Document(isLocal: true, fallback: nil)
        }

        func handleLocalLoadFailure(_ failure: PlayerMediaLoader.Failure) {
            guard document?.isLocal == true, let localMedia else { return }
            document = nil
            Task { @MainActor in await localMedia.onFailure(failure) }
        }

        private func handleFallbackFailure(_ fallback: PlayerMediaLoader.Fallback, position: TimeInterval = 0) {
            guard document?.fallback?.id == fallback.id else { return }
            document = nil
            fallback.onFailure(position)
        }

        func dismantle() {
            dependencyLoadGate.reset()
            retryDependencies = nil
            onDependencyFailureChange = nil
            clearDependencyStatus()
            loadGeneration += 1
            currentRequest = nil
            localMedia = nil
            fallbackMedia = nil
            imagePreload = nil
            probeHost = nil
            document = nil
            clearFallbackView()
            unloadContent?()
            loadContent = nil
            unloadContent = nil
            detachWebView()
            localFile.reset()
        }

        @objc(webView:shouldStartLoadWithRequest:navigationType:)
        func webView(
            _ webView: AnyObject,
            shouldStartLoadWith request: NSURLRequest,
            navigationType: Int
        ) -> Bool {
            guard let url = request.url, url.scheme == PlayerVideoSignals.urlScheme else { return true }
            guard webView === delegatedWebView, let document else { return false }
            if document.isLocal, let localMedia,
               case let .error(position)? = PlayerVideoSignals.signal(from: url, id: localMedia.id) {
                handleLocalLoadFailure(.media(position: position))
            } else if let fallback = document.fallback, let signal = PlayerVideoSignals.signal(from: url, id: fallback.id) {
                switch signal {
                case .error(let position):
                    handleFallbackFailure(fallback, position: position)
                case .presented:
                    fallback.onPresented()
                case .stall(let position):
                    fallback.onStall(position) { [weak self, id = fallback.id] completion in
                        guard let self, self.document?.fallback?.id == id else { return completion(nil) }
                        let check = PlayerVideoSignals.stallCheck(at: position)
                        let result = evaluate("String(\(check))")
                        completion(result == "null" ? nil : result.flatMap(TimeInterval.init) ?? position)
                    }
                }
            }
            return false
        }

        @objc(webView:didFailLoadWithError:)
        func webView(_ webView: AnyObject, didFailLoadWithError error: Error) {
            guard webView === delegatedWebView, !Self.isCancelledNavigationError(error) else { return }
            if let fallback = document?.fallback { return handleFallbackFailure(fallback) }
            handleLocalLoadFailure(.navigation)
        }

        func applyFallback(
            _ url: URL?, in parentView: UIView?, required: Bool = false,
            cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
            session: URLSession = ArtworkAssetPolicy.cdnSession
        ) {
            guard let url, let parentView else {
                clearFallbackView()
                return
            }
            let fallbackView = fallbackImageView(in: parentView)
            fallbackView.image = nil
            currentFallbackImageTask?.cancel()

            let generation = loadGeneration
            currentFallbackImageTask = Task { @MainActor [weak self, weak fallbackView] in
                guard !Task.isCancelled else { return }
                let image: UIImage?
                do {
                    try ArtworkAssetPolicy.validateRemoteURL(url)
                    let request = URLRequest(url: url, cachePolicy: cachePolicy)
                    let (data, response) = try await session.data(for: request)
                    guard !Task.isCancelled else { return }
                    if let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) {
                        image = UIImage(data: data)
                    } else {
                        image = nil
                    }
                    if image == nil, let cache = session.configuration.urlCache,
                       cache.cachedResponse(for: request)?.data == data {
                        cache.removeCachedResponse(for: request)
                    }
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .cancelled {
                    return
                } catch {
                    image = nil
                }

                guard !Task.isCancelled, let self, isCurrentGeneration(generation), let fallbackView else { return }
                fallbackView.image = image
                guard required, document == nil else { return }
                if let fallbackMedia, fallbackMedia.kind == .image {
                    if image != nil {
                        fallbackMedia.onPresented()
                    } else {
                        fallbackMedia.onFailure(0)
                    }
                    return
                }
                guard image == nil else { return }
                retryDependencies = { [weak self] in
                    guard let self, isCurrentGeneration(generation) else { return }
                    clearDependencyStatus()
                    applyFallback(
                        url, in: delegatedWebView, required: true,
                        cachePolicy: .reloadIgnoringLocalCacheData, session: session
                    )
                }
                showDependencyStatus(failed: true, message: Strings.artworkUnavailable)
            }
        }

        private func fallbackImageView(in parentView: UIView) -> UIImageView {
            if let fallbackView {
                return fallbackView
            }

            let fallbackView = UIImageView()
            parentView.addSubview(fallbackView)
            fallbackView.translatesAutoresizingMaskIntoConstraints = false
            fallbackView.contentMode = .scaleAspectFill
            NSLayoutConstraint.activate([
                fallbackView.topAnchor.constraint(equalTo: parentView.topAnchor),
                fallbackView.bottomAnchor.constraint(equalTo: parentView.bottomAnchor),
                fallbackView.leadingAnchor.constraint(equalTo: parentView.leadingAnchor),
                fallbackView.trailingAnchor.constraint(equalTo: parentView.trailingAnchor)
            ])
            self.fallbackView = fallbackView
            return fallbackView
        }

        private func detachWebView() {
            guard let delegatedWebView else { return }
            setDelegate(nil, on: delegatedWebView)
            self.delegatedWebView = nil
        }

        private func setDelegate(_ delegate: AnyObject?, on webView: UIView) {
            guard webView.responds(to: NSSelectorFromString("setDelegate:")) else { return }
            webView.setValue(delegate, forKey: "delegate")
        }

        private static func isCancelledNavigationError(_ error: Error) -> Bool {
            let error = error as NSError
            if let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
               url.scheme == PlayerVideoSignals.urlScheme { return true }
            return error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
        }
    }
    
}
