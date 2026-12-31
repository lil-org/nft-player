import CryptoKit
import Foundation
import PlayerMedia

@_spi(Testing) public nonisolated struct DownloadableMediaKey: Hashable, Sendable {
    let directoryName: String
    let fileName: String

    public init(_ descriptor: PlayerMediaDescriptor) {
        directoryName = Self.component(descriptor.collectionId)
        fileName = Self.fileName(
            descriptor, token: Self.component(descriptor.tokenId), ext: Self.component(descriptor.fileExtension)
        )
    }

    private static func fileName(_ descriptor: PlayerMediaDescriptor, token: String, ext: String) -> String {
        let index = String(descriptor.tokenIndex)
        let padding = descriptor.tokenIndex < 0 ? 0 : max(0, 6 - index.count)
        let paddedIndex = String(repeating: "0", count: padding) + index
        let source = Self.sourceURLHash(descriptor.url)
        return "\(paddedIndex)-\(token)-\(source).\(ext)"
    }

    init(mediaURL: URL) {
        directoryName = mediaURL.deletingLastPathComponent().lastPathComponent
        fileName = mediaURL.lastPathComponent
    }

    var metadataFileName: String {
        fileName + DownloadableMediaCacheLayout.downloadedMediaMetadataFileSuffix
    }

    static func legacyFileName(for descriptor: PlayerMediaDescriptor) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        guard [descriptor.collectionId, descriptor.tokenId, descriptor.fileExtension].allSatisfy({
            !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains)
        }) else { return nil }
        return fileName(descriptor, token: descriptor.tokenId, ext: descriptor.fileExtension)
    }

    private static let hex = Array("0123456789abcdef".utf8)

    private static func isPlain(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 96 && !value.hasPrefix("_") &&
            value.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }

    static func component(_ value: String) -> String {
        if isPlain(value) { return value }
        let digest = SHA256.hash(data: Data(value.precomposedStringWithCanonicalMapping.utf8))
        var bytes = [UInt8(ascii: "~")]
        bytes.reserveCapacity(1 + SHA256.Digest.byteCount * 2)
        for byte in digest {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func sourceURLHash(_ url: URL) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
