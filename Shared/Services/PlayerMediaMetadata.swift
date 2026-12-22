import CoreGraphics
import Foundation
import ImageIO

nonisolated enum PlayerMediaMetadata {
    nonisolated struct FileVersion: Hashable, Sendable {
        let fileURL: URL
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        let fileSize: Int?
        let contentModificationDate: Date?

        var imageURL: URL {
            guard fileURL.isFileURL, fileSize != nil || contentModificationDate != nil else { return fileURL }
            let time = contentModificationDate.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "none"
            return fileURL.appending(queryItems: [URLQueryItem(name: "v", value: "\(fileSize ?? -1)-\(time)")])
        }

        @concurrent
        static func load(
            fileURL: URL,
            descriptor: CollectionCatalogDownloadableMediaDescriptor
        ) async -> Self {
            var fileURL = fileURL
            fileURL.removeAllCachedResourceValues()
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return Self(
                fileURL: fileURL,
                descriptor: descriptor,
                fileSize: values?.fileSize,
                contentModificationDate: values?.contentModificationDate
            )
        }
    }

    @concurrent
    static func imageSize(at fileURL: URL, allowSVGFallback: Bool) async -> CGSize? {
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
        return DownloadableTokenHTMLLayout.rootSVGViewBoxSize(in: document)
    }

    nonisolated struct VideoSizeCache {
        private static let capacity = 24
        private var sizes = [FileVersion: CGSize]()
        private var insertionOrder = [FileVersion]()

        subscript(version: FileVersion) -> CGSize? {
            sizes[version]
        }

        mutating func insert(_ size: CGSize, for version: FileVersion) {
            guard sizes.updateValue(size, forKey: version) == nil else { return }
            insertionOrder.append(version)
            if insertionOrder.count > Self.capacity {
                sizes.removeValue(forKey: insertionOrder.removeFirst())
            }
        }
    }
}
