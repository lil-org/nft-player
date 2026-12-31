import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

public nonisolated enum PlayerMediaMetadata {
    @concurrent
    public static func imageSize(at fileURL: URL, allowSVGFallback: Bool) async -> CGSize? {
        if let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
           let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
           width.doubleValue > 0, height.doubleValue > 0 {
            return CGSize(width: width.doubleValue, height: height.doubleValue)
        }

        guard allowSVGFallback,
              let document = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        return PlayerMediaHTML.rootSVGViewBoxSize(in: document)
    }

    @concurrent
    public static func videoSize(at fileURL: URL) async -> CGSize? {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (naturalSize, preferredTransform) = try? await track.load(
                .naturalSize,
                .preferredTransform
              ) else {
            return nil
        }

        let transformedSize = naturalSize.applying(preferredTransform)
        let size = CGSize(
            width: abs(transformedSize.width),
            height: abs(transformedSize.height)
        )
        guard size.width > 0, size.height > 0 else { return nil }
        return size
    }

    public struct VideoSizeCache {
        private static let capacity = 24
        private var sizes = [PlayerMediaFileVersion: CGSize]()
        private var insertionOrder = [PlayerMediaFileVersion]()

        public init() {}

        public subscript(version: PlayerMediaFileVersion) -> CGSize? {
            sizes[version]
        }

        public mutating func insert(_ size: CGSize, for version: PlayerMediaFileVersion) {
            guard sizes.updateValue(size, forKey: version) == nil else { return }
            insertionOrder.append(version)
            if insertionOrder.count > Self.capacity {
                sizes.removeValue(forKey: insertionOrder.removeFirst())
            }
        }
    }
}
