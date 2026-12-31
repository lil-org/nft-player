import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

nonisolated final class DownloadableMediaKeyTests: XCTestCase {
    private let layout = DownloadableMediaCacheLayout(
        cacheRoot: URL(filePath: "/cache", directoryHint: .isDirectory),
        stagingRoot: URL(filePath: "/staging", directoryHint: .isDirectory)
    )

    private func location(
        collection: String = "collection-1", token: String = "42", index: Int = 42,
        fileExtension: String = "webp"
    ) -> DownloadableMediaDiskLocation {
        layout.location(for: PlayerMediaDescriptor(
            collectionId: collection, tokenId: token, tokenIndex: index,
            media: .staticImage(url: URL(string: "hello")!, fileExtension: fileExtension)
        ))
    }

    func testLiveCacheUsesSeparateVersionedDirectory() throws {
        let live = DownloadableMediaCacheLayout.live
        let old = try XCTUnwrap(live.legacyRoot)
        XCTAssertEqual(old.lastPathComponent, "DownloadableTokenMedia")
        XCTAssertEqual(live.cacheRoot.lastPathComponent, "DownloadableTokenMedia-v2")
        XCTAssertEqual(live.cacheRoot.deletingLastPathComponent(), old.deletingLastPathComponent())
    }

    func testLowercaseMediaAndSidecarShareAStableBaseName() {
        let item = location()
        XCTAssertEqual(item.mediaURL.path, "/cache/collection-1/000042-42-a430d84680aabd0b.webp")
        XCTAssertEqual(item.metadataURL.path, item.mediaURL.path + ".metadata.json")
    }

    func testDistinctKeysStayDistinctOnCaseInsensitiveVolumes() {
        let items = [
            location(), location(collection: "Collection-1"), location(collection: "collection/1"),
            location(collection: "collection:1"), location(token: "Token"), location(token: "token"),
            location(token: "a/b"), location(token: "a:b"), location(token: "a-b"),
            location(fileExtension: "png"), location(fileExtension: "WEBP"),
            location(index: 42 + (1 << 32)), location(index: .max)
        ]
        XCTAssertEqual(Set(items.map(\.key)).count, items.count)
        let paths = items.flatMap { [$0.mediaURL, $0.metadataURL] }.map { $0.path.lowercased() }
        XCTAssertEqual(Set(paths).count, items.count * 2)
        for item in items {
            XCTAssertEqual(DownloadableMediaKey(mediaURL: item.mediaURL), item.key)
            XCTAssertEqual(layout.tokenIndex(forMediaURL: item.mediaURL), item.descriptor.tokenIndex)
        }
    }

    func testComponentsStayBoundedAndSeparateFromInternalDirectories() {
        for id in ["", ".", "..", "_WebViewHTML", "_webviewhtml", "~", "a/../b", String(repeating: "🇦🇺", count: 512)] {
            let item = location(collection: id, token: id, index: .max, fileExtension: id)
            XCTAssertEqual(item.collectionDirectoryURL.deletingLastPathComponent(), layout.cacheRoot)
            XCTAssertEqual(item.mediaURL.deletingLastPathComponent(), item.collectionDirectoryURL)
            XCTAssertEqual(item.metadataURL.deletingLastPathComponent(), item.collectionDirectoryURL)
            XCTAssertNotEqual(item.collectionDirectoryURL.path.lowercased(), layout.webViewHTMLDirectoryURL.path.lowercased())
            XCTAssertLessThanOrEqual(item.collectionDirectoryURL.lastPathComponent.utf8.count, 255)
            XCTAssertLessThanOrEqual(item.metadataURL.lastPathComponent.utf8.count, 255)
        }
        XCTAssertEqual(location(token: "é").key, location(token: "e\u{301}").key)
    }
}
