import AppKit
import WebKit

@MainActor
final class MacArtBlocksPlayback: NSObject, WKScriptMessageHandler {
    private enum Reload: Equatable {
        case resize
        case correction(CGFloat)
    }

    private weak var webView: PlayerWebView?
    private let collectionId: String
    private let tokenId: String
    private let document: ArtworkDocument
    private var generation: String?
    private var scale: ArtBlocksRenderScale?
    private var pendingReload: Reload?
    private var reloadTask: Task<Void, Never>?
    private var reload: (() -> Void)?
    private var cover: NSImageView?
    private var lastFrame: NSImage?
    private var snapshotInFlight = false
    private var pendingPresentation: (() -> Void)?

    init?(webView: PlayerWebView, source: ArtworkSource, document: ArtworkDocument) {
        guard case let .generative(artwork) = source,
              TokenGenerator.usesArtBlocksRenderer(collectionId: artwork.collectionId) else { return nil }
        self.webView = webView
        self.collectionId = artwork.collectionId
        self.tokenId = artwork.tokenId
        self.document = document
        super.init()
        let controller = webView.configuration.userContentController
        controller.add(self, name: "artBlocksPreviewResolution")
        controller.add(self, name: "artBlocksPreviewError")
    }

    func stop() {
        reloadTask?.cancel()
        generation = nil
        cover?.removeFromSuperview()
        guard let webView else { return }
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "artBlocksPreviewResolution")
        controller.removeScriptMessageHandler(forName: "artBlocksPreviewError")
        webView.pageZoom = 1
        self.webView = nil
    }

    func start(in webView: PlayerWebView, reload: @escaping () -> Void) -> String {
        self.reload = reload
        reloadTask?.cancel()
        reloadTask = nil
        pendingPresentation = nil
        let generation = UUID().uuidString
        self.generation = generation
        snapshotInFlight = false
        let renderScale: ArtBlocksRenderScale
        let reason = pendingReload
        pendingReload = nil
        if case let .correction(zoom) = reason, let scale, scale.matchesViewport(in: webView) {
            renderScale = scale
            webView.pageZoom = zoom
        } else {
            renderScale = ArtBlocksRenderScale(
                collectionId: collectionId, tokenId: tokenId, document: document, webView: webView
            )
            scale = renderScale
            webView.pageZoom = renderScale.initialZoom
        }
        showCover(in: webView)
        return renderScale.html(for: document, generation: generation, in: webView)
    }

    func whenStable(_ present: @escaping () -> Void) {
        pendingPresentation = present
        revealIfReady()
    }

    private func revealIfReady() {
        guard let present = pendingPresentation, let webView, let scale, generation != nil,
              pendingReload == nil, scale.matchesViewport(in: webView) else { return }
        pendingPresentation = nil
        cover?.removeFromSuperview()
        cover = nil
        captureFrame(afterScreenUpdates: true)
        present()
    }

    func viewportWillChange() {
        captureFrame(afterScreenUpdates: false)
    }

    private func captureFrame(afterScreenUpdates: Bool) {
        guard let webView, let generation, cover == nil, pendingReload == nil,
              !snapshotInFlight, scale?.matchesViewport(in: webView) == true else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        configuration.afterScreenUpdates = afterScreenUpdates
        let size = webView.bounds.size
        let ratio = min(1, 1024 / max(size.width, size.height))
        configuration.snapshotWidth = NSNumber(value: Double(size.width * ratio))
        snapshotInFlight = true
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            guard let self, self.generation == generation else { return }
            self.snapshotInFlight = false
            if let image { self.lastFrame = image }
            self.cover?.image = self.lastFrame
            self.cover?.isHidden = self.lastFrame == nil
        }
    }

    func fail() {
        guard generation != nil, let reload else { return }
        generation = nil
        pendingReload = nil
        pendingPresentation = nil
        reloadTask?.cancel()
        reloadTask = nil
        webView?.artBlocksFailed(retry: reload)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard pendingReload == nil, message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let generation, body["generation"] as? String == generation,
              body["collectionId"] as? String == collectionId,
              body["tokenId"] as? String == tokenId else { return }
        if message.name == "artBlocksPreviewError" {
            fail()
        } else if let webView, scale?.matchesViewport(in: webView) == true,
                  case let .reload(zoom) = scale?.update(for: body, pageZoom: webView.pageZoom) {
            scheduleReload(.correction(zoom))
        }
    }

    func viewportChanged() {
        guard let webView, let scale, generation != nil else { return }
        if pendingReload == .resize || !scale.matchesViewport(in: webView) {
            scheduleReload(.resize)
        } else {
            revealIfReady()
        }
    }

    private func scheduleReload(_ reason: Reload) {
        guard let webView else { return }
        reloadTask?.cancel()
        pendingReload = reason
        showCover(in: webView)
        reloadTask = Task { @MainActor [weak self] in
            if case .resize = reason {
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard !Task.isCancelled, let self, let webView = self.webView,
                  webView.bounds.width > 5, webView.bounds.height > 5 else { return }
            reload?()
        }
    }

    private func showCover(in webView: PlayerWebView) {
        if let cover {
            cover.frame = webView.bounds
            if pendingReload == nil { cover.isHidden = false }
            return
        }
        let cover = NSImageView(frame: webView.bounds)
        cover.wantsLayer = true
        cover.layer?.backgroundColor = NSColor.black.cgColor
        cover.autoresizingMask = [.width, .height]
        cover.imageScaling = .scaleProportionallyUpOrDown
        cover.image = lastFrame
        cover.isHidden = pendingReload == .resize && snapshotInFlight
        webView.addSubview(cover)
        self.cover = cover
    }
}
