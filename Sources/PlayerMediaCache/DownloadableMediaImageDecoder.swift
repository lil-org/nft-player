// ∅ 2026 lil org

import CoreGraphics
import Foundation
import ImageIO

#if os(macOS)
import AppKit
#else
import UIKit
#endif

@_spi(Testing) public actor DownloadableMediaImageDecoder: DownloadableMediaVariantImageDecoding {
    private static let previewPixelBudget: CGFloat = 1_572_864
    private static let previewMaximumDimension: CGFloat = 2_560

    public init() {}

    public func decode(
        at fileURL: URL,
        variant: DownloadableMediaImageDecodeVariant = .full,
        generation: DownloadableMediaImageDecodeGeneration
    ) async -> DownloadableMediaDecodedImageTransfer? {
        guard generation.beginIfCurrent() else { return nil }

        return autoreleasepool {
            guard let decoded = Self.decodeImage(at: fileURL, variant: variant.normalized) else {
                return DownloadableMediaDecodedImageTransfer(image: nil)
            }
            return DownloadableMediaDecodedImageTransfer(
                image: decoded.image,
                variant: decoded.variant
            )
        }
    }

    nonisolated private static func decodeImage(
        at fileURL: URL,
        variant: DownloadableMediaImageDecodeVariant,
        createThumbnail: (CGImageSource, CFDictionary) -> CGImage? = { source, options in
            CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        }
    ) -> DownloadableMediaImageEntry? {
        guard variant != .full else { return decodeFullImage(at: fileURL) }
        let sourceOptions = [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(
            fileURL as CFURL,
            sourceOptions
        ),
        let properties = CGImageSourceCopyPropertiesAtIndex(
            source,
            0,
            sourceOptions
        ) as? [CFString: Any],
        let pixelWidth = properties[kCGImagePropertyPixelWidth] as? CGFloat,
        let pixelHeight = properties[kCGImagePropertyPixelHeight] as? CGFloat,
        pixelWidth > 0,
        pixelHeight > 0 else {
            return decodeFullImage(at: fileURL)
        }
        let longestSide = max(pixelWidth, pixelHeight)
        let maximumPixelSize: Int
        switch variant {
        case .full:
            return decodeFullImage(at: fileURL)
        case .playbackPreview:
            let scale = (previewPixelBudget / (pixelWidth * pixelHeight)).squareRoot()
            maximumPixelSize = Int(min(previewMaximumDimension, longestSide * scale))
        case let .downsampled(maxPixelWidth):
            let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
            let displayedWidth = (5...8).contains(orientation) ? pixelHeight : pixelWidth
            guard displayedWidth > CGFloat(maxPixelWidth) else {
                return decodeFullImage(at: fileURL)
            }
            maximumPixelSize = Int((longestSide * CGFloat(maxPixelWidth) / displayedWidth).rounded(.up))
        }
        guard CGFloat(maximumPixelSize) < longestSide else { return decodeFullImage(at: fileURL) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        ]
        guard let image = createThumbnail(
            source,
            options as CFDictionary
        ) else {
            return decodeFullImage(at: fileURL)
        }
#if os(macOS)
        return DownloadableMediaImageEntry(
            image: NSImage(cgImage: image, size: NSSize(
                width: CGFloat(image.width),
                height: CGFloat(image.height)
            )),
            variant: variant
        )
#else
        return DownloadableMediaImageEntry(
            image: UIImage(cgImage: image, scale: 1, orientation: .up),
            variant: variant
        )
#endif
    }

#if DEBUG
    nonisolated static func decodeDownsampledImageWithFailedThumbnailForTesting(
        at fileURL: URL,
        maxPixelWidth: Int
    ) -> DownloadableMediaImageEntry? {
        decodeImage(
            at: fileURL,
            variant: .downsampled(maxPixelWidth: maxPixelWidth)
        ) { _, _ in nil }
    }
#endif

    nonisolated private static func decodeFullImage(
        at fileURL: URL
    ) -> DownloadableMediaImageEntry? {
        guard let image = DownloadableMediaImage(
            contentsOfFile: fileURL.path
        ) else { return nil }
        return DownloadableMediaImageEntry(
            image: image.downloadableMediaDecodedForDisplay(),
            variant: .full
        )
    }
}

#if os(macOS)
private extension NSImage {
    nonisolated func downloadableMediaDecodedForDisplay() -> NSImage {
        guard isValid, size.width > 0, size.height > 0 else { return self }

        guard let cgImage = cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        ),
        let context = CGContext(
            data: nil,
            width: max(cgImage.width, 1),
            height: max(cgImage.height, 1),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return self
        }

        context.draw(
            cgImage,
            in: CGRect(
                x: 0,
                y: 0,
                width: cgImage.width,
                height: cgImage.height
            )
        )
        guard let decodedImage = context.makeImage() else { return self }

        let image = NSImage(size: size)
        let representation = NSBitmapImageRep(cgImage: decodedImage)
        representation.size = size
        image.addRepresentation(representation)
        return image
    }
}
#else
private extension UIImage {
    nonisolated func downloadableMediaDecodedForDisplay() -> UIImage {
        guard images == nil, size.width > 0, size.height > 0 else {
            return self
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false

        return UIGraphicsImageRenderer(
            size: size,
            format: format
        ).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
#endif
