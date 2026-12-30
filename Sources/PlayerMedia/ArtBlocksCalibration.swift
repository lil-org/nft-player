import Foundation

public nonisolated struct ArtBlocksCalibration: Sendable {
    public struct Key: Hashable, Sendable {
        public let collectionId: String
        public let tokenId: String
        public let screenScale: CGFloat
        public let viewportSize: CGSize

        public init(collectionId: String, tokenId: String, screenScale: CGFloat, viewportSize: CGSize) {
            self.collectionId = collectionId
            self.tokenId = tokenId
            self.screenScale = screenScale.isFinite ? max(1, screenScale) : 1
            self.viewportSize = viewportSize
        }
    }

    public struct Saved: Codable, Equatable, Sendable {
        public let zoom: CGFloat
        public let ignoresReports: Bool

        public init(zoom: CGFloat, ignoresReports: Bool) {
            self.zoom = zoom
            self.ignoresReports = ignoresReports
        }
    }

    public struct Cache: Sendable {
        public static let capacity = 256
        private var zooms = [Key: CGFloat]()
        private var order = [Key]()

        public init() {}

        public subscript(key: Key) -> CGFloat? {
            get { zooms[key] }
            set {
                order.removeAll { $0 == key }
                zooms[key] = newValue
                guard newValue != nil else { return }
                order.append(key)
                if order.count > Self.capacity {
                    zooms.removeValue(forKey: order.removeFirst())
                }
            }
        }
    }

    public enum Decision: Equatable, Sendable {
        case ignore
        case accept
        case reload(CGFloat)
        case revert
    }

    private struct Surface: Sendable {
        let bitmap: CGSize
        let displayed: CGSize

        init?(_ values: [String: Any], scale: CGFloat) {
            guard let width = values["canvasWidth"] as? Double, let height = values["canvasHeight"] as? Double,
                  let cssWidth = values["cssWidth"] as? Double, let cssHeight = values["cssHeight"] as? Double else { return nil }
            bitmap = CGSize(width: width, height: height)
            displayed = CGSize(width: cssWidth * scale, height: cssHeight * scale)
            guard bitmap.isPositiveAndFinite, displayed.isPositiveAndFinite else { return nil }
        }

        func improves(on previous: Surface) -> Bool {
            abs(displayed.width - previous.displayed.width) <= max(2, previous.displayed.width * 0.025)
                && abs(displayed.height - previous.displayed.height) <= max(2, previous.displayed.height * 0.025)
                && (bitmap.width > previous.bitmap.width + 1 || bitmap.height > previous.bitmap.height + 1)
        }
    }

    private struct Measurement: Sendable {
        let factor: Double
        let surface: Surface
        let surfaceKey: String?

        init?(_ body: [String: Any], scale: CGFloat) {
            guard let factor = body["factor"] as? Double, factor.isFinite, factor > 0,
                  let surface = Surface(body, scale: scale) else { return nil }
            self.factor = factor
            self.surface = surface
            surfaceKey = body["measuredSurfaceKey"] as? String
        }
    }

    public let key: Key
    public let initialZoom: CGFloat
    public let preferredZoom: CGFloat
    public private(set) var ignoresReports: Bool
    private let minimumZoom: CGFloat
    private var attempts = 0
    private var correction: Measurement?

    public init(
        key: Key, logicalRenderSize: CGSize? = nil, pixelDensity: Double? = nil,
        maximumLogicalDimension: Double? = nil, fixedResolution: Bool = false, saved: Saved? = nil
    ) {
        self.key = key
        let size = key.viewportSize
        if let logicalRenderSize, logicalRenderSize.isPositiveAndFinite, size.isPositiveAndFinite {
            preferredZoom = min(1, size.width / logicalRenderSize.width, size.height / logicalRenderSize.height)
        } else {
            preferredZoom = 1
        }
        minimumZoom = min(1 / key.screenScale, preferredZoom)
        ignoresReports = fixedResolution || saved?.ignoresReports == true

        if fixedResolution {
            initialZoom = preferredZoom
        } else if let saved, saved.zoom.isFinite, saved.zoom > 0 {
            initialZoom = min(preferredZoom, max(minimumZoom, saved.zoom))
        } else if let density = pixelDensity, density.isFinite, density > 0 {
            let zoom = min(preferredZoom, max(minimumZoom, CGFloat(density) / key.screenScale))
            let dimension = max(size.width, size.height) / zoom
            initialZoom = dimension > (maximumLogicalDimension ?? .infinity) ? preferredZoom : zoom
        } else {
            initialZoom = preferredZoom
        }
    }

    public mutating func evaluate(_ body: [String: Any], pageZoom: CGFloat) -> Decision {
        guard !ignoresReports, pageZoom.isFinite, pageZoom > 0 else { return .ignore }
        let viewportScale = (body["viewportScale"] as? Double) ?? 1
        let scale = pageZoom * CGFloat(viewportScale)
        guard scale.isFinite, scale > 0, let measurement = Measurement(body, scale: scale) else { return .ignore }

        if let correction {
            // The most undersampled canvas may change after a reload. Compare the original layer.
            let measured: Surface
            if let key = correction.surfaceKey {
                guard let surfaces = body["surfaces"] as? [[String: Any]],
                      let values = surfaces.first(where: { $0["key"] as? String == key }),
                      let previousLayer = Surface(values, scale: scale) else { return .ignore }
                measured = previousLayer
            } else {
                measured = measurement.surface
            }
            guard measured.improves(on: correction.surface) else { return revert() }
        }

        if measurement.factor <= 1.02 {
            correction = nil
            return .accept
        }

        let stoppedImproving = correction.map { measurement.factor >= $0.factor * 0.98 } ?? false
        guard !stoppedImproving, pageZoom > minimumZoom + 0.000001, attempts < 2 else { return revert() }
        attempts += 1
        correction = measurement
        return .reload(max(minimumZoom, pageZoom / CGFloat(measurement.factor)))
    }

    private mutating func revert() -> Decision {
        ignoresReports = true
        correction = nil
        return .revert
    }
}

private extension CGSize {
    var isPositiveAndFinite: Bool {
        width.isFinite && width > 0 && height.isFinite && height > 0
    }
}
