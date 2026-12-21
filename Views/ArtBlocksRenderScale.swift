import WebKit

@MainActor
struct ArtBlocksRenderScale {
    private struct Key: Hashable {
        let collectionId: String
        let tokenId: String
        let screenScale: CGFloat
        let viewportSize: CGSize
    }

    private struct Surface {
        let bitmap: CGSize
        let displayed: CGSize

        init?(_ values: [String: Any], scale: CGFloat) {
            guard let width = values["canvasWidth"] as? Double, let height = values["canvasHeight"] as? Double,
                  let cssWidth = values["cssWidth"] as? Double, let cssHeight = values["cssHeight"] as? Double,
                  [width, height, cssWidth, cssHeight].allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
            bitmap = CGSize(width: width, height: height)
            displayed = CGSize(width: cssWidth * scale, height: cssHeight * scale)
        }

        func improves(on previous: Surface) -> Bool {
            abs(displayed.width - previous.displayed.width) <= max(2, previous.displayed.width * 0.025)
                && abs(displayed.height - previous.displayed.height) <= max(2, previous.displayed.height * 0.025)
                && (bitmap.width > previous.bitmap.width + 1 || bitmap.height > previous.bitmap.height + 1)
        }
    }

    private static var zooms: [Key: CGFloat] = [:]
    private static var cacheOrder: [Key] = []

    private let key: Key
    private let calibrated: Bool
    private var ignoresReports: Bool
    private var attempts = 0
    private var correction: (factor: Double, surface: Surface, surfaceKey: String?)?

    let initialZoom: CGFloat

    init(collectionId: String, tokenId: String, document: ArtworkDocument, webView: WKWebView) {
        let size = webView.bounds.size
        let scale = webView.artworkScreenScale
        key = Key(collectionId: collectionId, tokenId: tokenId, screenScale: scale, viewportSize: size)
        let profile = document.startupProfile(collectionId: collectionId, tokenId: tokenId)
        calibrated = profile != nil
        ignoresReports = profile?.fixedResolution ?? ArtBlocksRenderingStartupProfiles.hasFixedDirectCanvas(collectionId: collectionId)

        if ignoresReports {
            initialZoom = 1
        } else if let zoom = Self.zooms[key] {
            initialZoom = zoom
        } else if let density = profile?.authoredPixelDensity, density.isFinite, density > 0 {
            let zoom = min(1, max(1 / scale, CGFloat(density) / scale))
            let maximum = profile?.maximumLogicalDimension ?? .infinity
            initialZoom = max(size.width, size.height) / zoom > maximum ? 1 : zoom
        } else {
            initialZoom = 1
        }
    }

    func matchesViewport(in webView: WKWebView) -> Bool {
        key.screenScale == webView.artworkScreenScale && key.viewportSize == webView.bounds.size
    }

    func html(for document: ArtworkDocument, generation: String, in webView: WKWebView) -> String {
        let zoom = webView.pageZoom
        var marker = "<script>window.__artBlocksPreviewGeneration='\(generation)';</script>"
        if calibrated {
            let width = key.viewportSize.width / zoom
            let height = key.viewportSize.height / zoom
            marker += "<style>html, body { position: relative; width: \(width)px !important; min-width: \(width)px !important; height: \(height)px !important; min-height: \(height)px !important; }</style>"
        } else if zoom < 1 {
            marker += "<style>html, body { position: relative; height: 100vh !important; min-height: 100vh !important; }</style>"
        }
        return document.insertingInHead(marker)
    }

    mutating func correctedZoom(for body: [String: Any], pageZoom: CGFloat) -> CGFloat? {
        guard !ignoresReports, let factor = body["factor"] as? Double, factor.isFinite, factor > 0 else { return nil }
        let scale = pageZoom * ((body["viewportScale"] as? Double) ?? 1)
        guard scale.isFinite, scale > 0, let surface = Surface(body, scale: scale) else { return nil }

        if let correction {
            var measured = surface
            if let surfaceKey = correction.surfaceKey {
                guard let surfaces = body["surfaces"] as? [[String: Any]],
                      let values = surfaces.first(where: { $0["key"] as? String == surfaceKey }),
                      let previousLayer = Surface(values, scale: scale) else { return nil }
                measured = previousLayer
            }
            guard measured.improves(on: correction.surface) else { return revertZoom(from: pageZoom) }
        }

        if factor <= 1.02 {
            correction = nil
            Self.zooms[key] = pageZoom
            Self.cacheOrder.removeAll { $0 == key }
            Self.cacheOrder.append(key)
            if Self.cacheOrder.count > 256 {
                Self.zooms.removeValue(forKey: Self.cacheOrder.removeFirst())
            }
            return nil
        }

        let minimumZoom = 1 / key.screenScale
        let stoppedImproving = correction.map { factor >= $0.factor * 0.98 } ?? false
        if stoppedImproving || pageZoom <= minimumZoom + 0.000001 || attempts >= 2 {
            return revertZoom(from: pageZoom)
        }
        attempts += 1
        correction = (factor, surface, body["measuredSurfaceKey"] as? String)
        return max(minimumZoom, pageZoom / CGFloat(factor))
    }

    private mutating func revertZoom(from pageZoom: CGFloat) -> CGFloat? {
        ignoresReports = true
        Self.zooms.removeValue(forKey: key)
        Self.cacheOrder.removeAll { $0 == key }
        return pageZoom == 1 ? nil : 1
    }
}

extension WKWebView {
    var artworkScreenScale: CGFloat {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        return scale.isFinite ? max(scale, 1) : 1
    }
}
