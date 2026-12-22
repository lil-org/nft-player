import CoreGraphics

public nonisolated struct PlayerZoomGeometry: Sendable {
    private let viewportSize: CGSize
    public let xRange: ClosedRange<CGFloat>
    let yRange: ClosedRange<CGFloat>

    public init(viewportSize: CGSize, allowedContentRect: CGRect, contentScale: CGFloat = 1) {
        self.viewportSize = viewportSize
        guard viewportSize.width > 0, viewportSize.height > 0 else {
            xRange = 0...0
            yRange = 0...0
            return
        }

        xRange = Self.offsetRange(
            allowedMin: allowedContentRect.minX * contentScale,
            allowedMax: allowedContentRect.maxX * contentScale,
            viewportLength: viewportSize.width
        )
        yRange = Self.offsetRange(
            allowedMin: allowedContentRect.minY * contentScale,
            allowedMax: allowedContentRect.maxY * contentScale,
            viewportLength: viewportSize.height
        )
    }

    public var resetOffset: CGPoint {
        CGPoint(x: xRange.lowerBound, y: yRange.lowerBound)
    }

    public func contentInsets(for contentSize: CGSize) -> (top: CGFloat, left: CGFloat, bottom: CGFloat, right: CGFloat)? {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        return (
            top: -yRange.lowerBound,
            left: -xRange.lowerBound,
            bottom: yRange.upperBound - (contentSize.height - viewportSize.height),
            right: xRange.upperBound - (contentSize.width - viewportSize.width)
        )
    }

    public func clampedOffset(_ offset: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(offset.x, xRange.lowerBound), xRange.upperBound),
            y: min(max(offset.y, yRange.lowerBound), yRange.upperBound)
        )
    }

    public func boundedRect(centeredAt point: CGPoint) -> CGRect {
        let origin = CGPoint(
            x: point.x - viewportSize.width / 2,
            y: point.y - viewportSize.height / 2
        )
        return CGRect(origin: clampedOffset(origin), size: viewportSize)
    }

    private static func offsetRange(
        allowedMin: CGFloat,
        allowedMax: CGFloat,
        viewportLength: CGFloat
    ) -> ClosedRange<CGFloat> {
        guard allowedMax - allowedMin > viewportLength else {
            let centeredOffset = (allowedMin + allowedMax - viewportLength) / 2
            return centeredOffset...centeredOffset
        }
        return allowedMin...(allowedMax - viewportLength)
    }
}
