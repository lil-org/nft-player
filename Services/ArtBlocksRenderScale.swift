#if os(iOS) || os(macOS)
import PlayerMedia
import WebKit

@MainActor
struct ArtBlocksRenderScale {
    enum Update {
        case ignore
        case settled
        case reload(CGFloat)
    }

    private static var zooms = ArtBlocksCalibration.Cache()
    private var calibration: ArtBlocksCalibration
    private let calibrated: Bool
    private let saveStartup: (@MainActor (ArtBlocksCalibration.Saved) -> Void)?

    var initialZoom: CGFloat { calibration.initialZoom }
    var viewportSize: CGSize { calibration.key.viewportSize }

    init(collectionId: String, tokenId: String, document: ArtworkDocument, webView: WKWebView) {
        let key = ArtBlocksCalibration.Key(
            collectionId: collectionId, tokenId: tokenId,
            screenScale: webView.artworkScreenScale, viewportSize: webView.bounds.size
        )
        let profile = document.startupProfile(collectionId: collectionId, tokenId: tokenId)
        calibrated = profile != nil
        let saved: ArtBlocksCalibration.Saved?
        func cachedZoom() -> ArtBlocksCalibration.Saved? {
            Self.zooms[key].map { .init(zoom: $0, ignoresReports: false) }
        }
#if os(iOS)
        let idiom = webView.traitCollection.userInterfaceIdiom
        let idiomDensity = idiom == .pad ? profile?.iPadPixelDensity : profile?.phonePixelDensity
        let density = idiomDensity ?? profile?.coarsePointerPixelDensity ?? profile?.authoredPixelDensity
        let logicalSize = document.logicalRenderSize
        let fixed = profile?.fixedResolution == true
        if let profile {
            let startup = ArtBlocksStartupCalibration(artwork: key, revision: profile.revision, idiom: idiom)
            saved = startup.saved
            saveStartup = startup.save
        } else {
            saved = cachedZoom()
            saveStartup = nil
        }
#else
        let density = profile?.authoredPixelDensity
        let logicalSize: CGSize? = nil
        let fixed = profile?.fixedResolution ?? ArtBlocksRenderingStartupProfiles.hasFixedDirectCanvas(collectionId: collectionId)
        saved = cachedZoom()
        saveStartup = nil
#endif
        calibration = ArtBlocksCalibration(
            key: key, logicalRenderSize: logicalSize, pixelDensity: density,
            maximumLogicalDimension: profile?.maximumLogicalDimension, fixedResolution: fixed, saved: saved
        )
    }

    func matchesViewport(in webView: WKWebView) -> Bool {
        calibration.key.screenScale == webView.artworkScreenScale && matchesSize(in: webView)
    }

    func matchesSize(in webView: WKWebView) -> Bool {
        let size = webView.bounds.size
#if os(iOS)
        if calibrated {
            let pixel = 1 / webView.artworkScreenScale
            return abs(viewportSize.width - size.width) <= pixel && abs(viewportSize.height - size.height) <= pixel
        }
#endif
        return viewportSize == size
    }

    func html(for document: ArtworkDocument, generation: String, in webView: WKWebView) -> String {
        let zoom = webView.pageZoom
        let size = viewportSize
        var marker = "<script>window.__artBlocksPreviewGeneration='\(generation)';</script>"
        if calibrated {
            let width = size.width / zoom
            let height = size.height / zoom
            marker += "<style>html, body { position: relative; width: \(width)px !important; min-width: \(width)px !important; height: \(height)px !important; min-height: \(height)px !important; }</style>"
        } else if zoom < 1 {
#if os(iOS)
            let height = "\(size.height / zoom)px"
#else
            let height = "100vh"
#endif
            marker += "<style>html, body { position: relative; height: \(height) !important; min-height: \(height) !important; }</style>"
        }
        return document.insertingInHead(marker)
    }

    func didLoad(pageZoom: CGFloat) {
        if calibration.ignoresReports { saveStartup?(.init(zoom: pageZoom, ignoresReports: true)) }
    }

    mutating func update(for body: [String: Any], pageZoom: CGFloat) -> Update {
        switch calibration.evaluate(body, pageZoom: pageZoom) {
        case .ignore:
            return .ignore
        case let .reload(zoom):
            return .reload(zoom)
        case .revert:
            if saveStartup == nil { Self.zooms[calibration.key] = nil }
            if pageZoom != calibration.preferredZoom { return .reload(calibration.preferredZoom) }
        case .accept:
            if saveStartup == nil { Self.zooms[calibration.key] = pageZoom }
        }
        saveStartup?(.init(zoom: pageZoom, ignoresReports: calibration.ignoresReports))
        return .settled
    }
}

extension WKWebView {
    var artworkScreenScale: CGFloat {
#if os(macOS)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
#else
        let scale = window?.screen.scale ?? traitCollection.displayScale
#endif
        return scale.isFinite ? max(scale, 1) : 1
    }
}
#endif
