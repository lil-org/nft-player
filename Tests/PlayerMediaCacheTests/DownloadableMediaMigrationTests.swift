import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

nonisolated final class DownloadableMediaMigrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let html = Data("<img src=\"art.webp\">".utf8)
    private let redirect = URL(string: "https://example.com/legacy/index.html")!
    private var legacyRoot: URL { root.appendingPathComponent("legacy") }
    private var layout: DownloadableMediaCacheLayout {
        .init(cacheRoot: root.appendingPathComponent("current"), stagingRoot: root, legacyRoot: legacyRoot)
    }

    private func legacyFile(_ token: String = "Token") -> URL {
        legacyRoot.appendingPathComponent("MixedCase/000042-\(token)-a430d84680aabd0b.html")
    }

    private func location(_ token: String = "Token", collection: String = "MixedCase") -> DownloadableMediaDiskLocation {
        layout.location(for: PlayerMediaDescriptor(
            collectionId: collection, tokenId: token, tokenIndex: 42,
            media: .html(url: URL(string: "hello")!, fileExtension: "html")
        ))
    }

    override func setUpWithError() throws {
        addTeardownBlock { [root] in try? FileManager.default.removeItem(at: root) }
        let directory = legacyFile().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try html.write(to: legacyFile())
    }

    func testLookupMovesOnlyTheRequestedLegacyPair() async throws {
        let metadata = try JSONEncoder().encode(["sourceURL": redirect])
        let sidecar = legacyFile().appendingPathExtension("metadata.json")
        try metadata.write(to: sidecar)
        let other = legacyFile("Other")
        try Data([1]).write(to: other)
        try Data([2]).write(to: other.appendingPathExtension("metadata.json"))

        let store = DownloadableMediaDiskStore(layout: layout)
        let page = location()
        let snapshot = await store.availabilitySnapshot(for: [page])
        XCTAssertEqual(snapshot.availability.availableKeys, [page.key])
        XCTAssertEqual(try Data(contentsOf: page.mediaURL), html)
        let source = await store.sourceURL(at: page)
        XCTAssertEqual(source, redirect)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFile().path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try Data(contentsOf: other), Data([1]))
        XCTAssertEqual(try Data(contentsOf: other.appendingPathExtension("metadata.json")), Data([2]))
    }

    func testMissingAmbiguousAndCaseMismatchedPathsAreCacheMisses() async throws {
        let store = DownloadableMediaDiskStore(layout: layout)
        try html.write(to: legacyFile("a-b"))
        let pages = [location("Missing"), location("a-b"), location("a/b"), location("token"), location(collection: "mixedcase")]
        let snapshot = await store.availabilitySnapshot(for: pages)
        XCTAssertEqual(snapshot.availability.checkedKeys, Set(pages.map(\.key)))
        XCTAssertTrue(snapshot.availability.availableKeys.isEmpty)
        XCTAssertEqual(try Data(contentsOf: legacyFile()), html)
    }

#if DEBUG && (os(iOS) || os(macOS))
    func testAfterOneWeekStartupCleansUpInsteadOfImporting() async throws {
        try FileManager.default.createDirectory(at: layout.cacheRoot, withIntermediateDirectories: true)
        let created = try XCTUnwrap(layout.cacheRoot.resourceValues(forKeys: [.creationDateKey]).creationDate)
        let cutoff = created.addingTimeInterval(7 * 24 * 60 * 60)
        XCTAssertNotNil(DownloadableMediaLegacyCache(layout: layout, now: cutoff.addingTimeInterval(-1)))
        XCTAssertNil(DownloadableMediaLegacyCache(layout: layout, now: cutoff))
        try await waitForControlledEvent("legacy cleanup") { [legacyRoot] in
            while FileManager.default.fileExists(atPath: legacyRoot.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
#endif

    func testLegacyCleanupIsBoundedAndLeavesCurrentFilesAlone() throws {
        let manager = FileManager.default
        let folder = legacyFile().deletingLastPathComponent()
        for index in 1...6 { try html.write(to: legacyFile("Token\(index)")) }
        let page = location()
        try manager.createDirectory(at: page.collectionDirectoryURL, withIntermediateDirectories: true)
        try html.write(to: page.mediaURL)

        DownloadableMediaLegacyCache.trim(legacyRoot, limit: 3)
        let remaining = try manager.contentsOfDirectory(atPath: folder.path).count
        XCTAssertTrue((4...6).contains(remaining))
        DownloadableMediaLegacyCache.trim(legacyRoot)
        XCTAssertFalse(manager.fileExists(atPath: legacyRoot.path))
        XCTAssertEqual(try Data(contentsOf: page.mediaURL), html)
    }

    func testUnavailableDestinationIsACacheMiss() async throws {
        try Data([1]).write(to: layout.cacheRoot)
        let store = DownloadableMediaDiskStore(layout: layout)
        let page = location()
        let snapshot = await store.availabilitySnapshot(for: [page])
        XCTAssertEqual(snapshot.availability.hasFile(forKey: page.key), false)
    }

    func testCurrentPairWinsOverLegacyPair() async throws {
        let page = location()
        try FileManager.default.createDirectory(at: page.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: page.mediaURL)
        try Data([2]).write(to: page.metadataURL)
        try Data([3]).write(to: legacyFile().appendingPathExtension("metadata.json"))

        let snapshot = await DownloadableMediaDiskStore(layout: layout).availabilitySnapshot(for: [page])
        XCTAssertEqual(snapshot.availability.availableKeys, [page.key])
        XCTAssertEqual(try Data(contentsOf: page.mediaURL), Data([1]))
        XCTAssertEqual(try Data(contentsOf: page.metadataURL), Data([2]))
    }

    func testLegacyImportAfterCurrentFileDisappearsGetsNewGeneration() async throws {
        let store = DownloadableMediaDiskStore(layout: layout)
        let page = location()
        try FileManager.default.createDirectory(at: page.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: page.mediaURL)
        _ = await store.availabilitySnapshot(for: [page])
        let original = try XCTUnwrap(store.fileGeneration(for: page.mediaURL))

        try FileManager.default.removeItem(at: page.mediaURL)
        _ = await store.availabilitySnapshot(for: [page])
        XCTAssertEqual(try Data(contentsOf: page.mediaURL), html)
        XCTAssertNotEqual(try XCTUnwrap(store.fileGeneration(for: page.mediaURL)), original)

        let removal = await store.removePair(at: page, ifGeneration: original, token: DownloadableMediaFileRemovalToken())
        XCTAssertNil(removal)
        XCTAssertEqual(try Data(contentsOf: page.mediaURL), html)
    }

    func testLegacyHTMLWithoutMetadataDiscardsOrphanedRedirect() async throws {
        let page = location()
        try FileManager.default.createDirectory(at: page.collectionDirectoryURL, withIntermediateDirectories: true)
        try JSONEncoder().encode(["sourceURL": redirect]).write(to: page.metadataURL)

        let store = DownloadableMediaDiskStore(layout: layout)
        _ = await store.availabilitySnapshot(for: [page])
        let source = await store.sourceURL(at: page)
        XCTAssertNil(source)
        XCTAssertEqual(try Data(contentsOf: page.mediaURL), html)
        XCTAssertFalse(FileManager.default.fileExists(atPath: page.metadataURL.path))
    }
}
