import Foundation
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif

nonisolated class MediaCacheTestCase: XCTestCase {}

nonisolated func makeMediaCacheTestDirectory() throws -> URL {
    let url = URL.cachesDirectory.appendingPathComponent("MediaCacheTests-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(
        at: url,
        withIntermediateDirectories: true
    )
    return url
}

#if os(macOS)
@MainActor
extension MediaCacheTestCase {
    func makeImage(_ color: NSColor) -> NSImage {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        for x in 0..<2 {
            for y in 0..<2 { bitmap.setColor(color, atX: x, y: y) }
        }
        let image = NSImage(size: bitmap.size)
        image.addRepresentation(bitmap)
        return image
    }
}

extension NSImage {
    func pngData() -> Data? {
        (representations.first as? NSBitmapImageRep)?.representation(using: .png, properties: [:])
    }
}
#else
@MainActor
extension MediaCacheTestCase {
    func makeImage(
        _ color: UIColor,
        size: CGSize = CGSize(width: 2, height: 2)
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image {
            color.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        }
    }
}
#endif
