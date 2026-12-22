#if os(macOS) || os(visionOS)
import WebKit
import PlayerMedia

@MainActor
final class PlayerWebDependencyLoader: NSObject, WKNavigationDelegate {
    enum Status {
        case preview, loading, failed

        var message: String? {
            switch self {
            case .preview, .loading: nil
            case .failed: "The artwork could not load its required files."
            }
        }
    }

    private struct Request: Equatable {
        let source: ArtworkSource
        let baseURL: URL?
        let allowsDownloads: Bool
    }

    private let coordinator: PlayerWebContentLoadCoordinator
    private let gate: PersistentWebContentLoadGate<ArtworkSource, ArtworkDocument>
    private let updateStatus: (Status?) -> Void
    private var request: Request?

    var onDocumentChange: (((source: ArtworkSource, document: ArtworkDocument)?) -> Void)?
    var allowsDownloads = true
    var cache: PersistentArtworkDependencyCache {
        get { gate.cache }
        set { gate.cache = newValue }
    }

    init(
        coordinator: PlayerWebContentLoadCoordinator,
        gate: PersistentWebContentLoadGate<ArtworkSource, ArtworkDocument> = ArtworkContentResolver.makeDocumentLoadGate(),
        updateStatus: @escaping (Status?) -> Void
    ) {
        self.coordinator = coordinator
        self.gate = gate
        self.updateStatus = updateStatus
    }

    @discardableResult
    func loadHTMLString(_ html: String, baseURL: URL?) -> WKNavigation? {
        load(.html(html), baseURL: baseURL)
    }

    @discardableResult
    func load(_ source: ArtworkSource, baseURL: URL?) -> WKNavigation? {
        let request = Request(source: source, baseURL: baseURL, allowsDownloads: allowsDownloads)
        guard self.request != request else { return nil }
        self.request = request
        onDocumentChange?(nil)

        let handled = gate.load(
            source,
            context: baseURL?.absoluteString ?? "",
            allowsDownloads: request.allowsDownloads,
            onStart: {
                coordinator.unloadContent()
                updateStatus(request.allowsDownloads ? .loading : .preview)
            },
            onReady: { [weak self] document in
                self?.updateStatus(nil)
                self?.onDocumentChange?((source, document))
                self?.coordinator.loadHTMLString(document.html, baseURL: baseURL)
            },
            onFailure: { [weak self] _ in
                if !request.allowsDownloads { self?.request = nil }
                self?.updateStatus(request.allowsDownloads ? .failed : .preview)
            }
        )
        guard !handled, case let .html(html) = source else { return nil }
        self.request = nil
        updateStatus(nil)
        return coordinator.loadHTMLString(html, baseURL: baseURL)
    }

    func ensureImageFallback(_ html: String, onCommit: (() -> Void)? = nil) {
        if !coordinator.hasHTMLRequest(html, baseURL: nil) {
            loadHTMLString(html, baseURL: nil)
        }
        if let onCommit { coordinator.whenCurrentHTMLCommits(onCommit) }
    }

    @objc func retry() {
        guard let request else { return }
        self.request = nil
        gate.cancel()
        load(request.source, baseURL: request.baseURL)
    }

    func reset() {
        gate.reset()
        request = nil
        onDocumentChange?(nil)
        updateStatus(nil)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        coordinator.didCommit(navigation)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        coordinator.didFinish(navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if coordinator.didFail(navigation, error: error) {
            request = nil
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }
}
#endif
