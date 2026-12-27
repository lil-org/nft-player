import Foundation
import os
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

nonisolated final class DownloadableMediaWindowTests: XCTestCase {
    private func descriptor(
        _ collection: String, _ index: Int, video: Bool = false, source: String = "original"
    ) -> PlayerMediaDescriptor {
        let ext = video ? "mp4" : "webp"
        let url = URL(string: "https://cdn.lil.org/player/\(collection)/\(source)/\(index).\(ext)")!
        return PlayerMediaDescriptor(
            collectionId: collection, tokenId: String(index), tokenIndex: index,
            media: video ? .video(url: url, fileExtension: ext) : .staticImage(url: url, fileExtension: ext)
        )
    }

    func testPlaybackPreviewIsDistinctFromGridAndFullDecodes() {
        typealias Variant = DownloadableMediaImageDecodeVariant
        let grid = Variant.downsampled(maxPixelWidth: 416)
        let dense = Variant.downsampled(maxPixelWidth: 160)
        let variants: [Variant] = [dense, .full, grid, .playbackPreview]
        XCTAssertEqual(variants.sorted(by: Variant.higherPriority), [.full, .playbackPreview, grid, dense])
        XCTAssertEqual(Set(variants.map(\.cacheKeyComponent)).count, variants.count)
        XCTAssertTrue(Variant.full.satisfies(.playbackPreview))
        XCTAssertTrue(Variant.playbackPreview.satisfies(.playbackPreview))
        XCTAssertFalse(Variant.playbackPreview.satisfies(.full))
        XCTAssertFalse(Variant.playbackPreview.satisfies(grid))
        XCTAssertFalse(grid.satisfies(.playbackPreview))
    }

    func testColdWindowRechecksOnlyForegroundAndNewNeighborsUntilMissesExpire() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let layout = DownloadableMediaCacheLayout(cacheRoot: directory, stagingRoot: directory)
        let store = DownloadableMediaDiskStore(layout: layout)
        let files = (0..<70).map { layout.location(for: descriptor("photos", $0)) }
        let first = await store.availabilitySnapshot(
            for: Array(files.dropLast()), windowForegroundKey: files[8].key, now: 1
        )
        XCTAssertTrue(first.availability.availableKeys.isEmpty)

        try FileManager.default.createDirectory(at: files[0].collectionDirectoryURL, withIntermediateDirectories: true)
        for index in [9, 10, 69] { try Data([1]).write(to: files[index].mediaURL) }
        let shifted = Array(files.dropFirst())
        let next = await store.availabilitySnapshot(for: shifted, windowForegroundKey: files[9].key, now: 1.1)
        XCTAssertEqual(next.availability.availableKeys, [files[9].key, files[69].key])
        XCTAssertEqual(next.availability.hasFile(forKey: files[10].key), false)
#if DEBUG
        let probes = await store.windowProbesForTesting
        XCTAssertEqual(probes, 69 + 2)
#endif
        let refreshed = await store.availabilitySnapshot(for: shifted, windowForegroundKey: files[9].key, now: 2)
        XCTAssertEqual(refreshed.availability.hasFile(forKey: files[10].key), true)
    }

    func testNewFilesInvalidateCachedWindowMissesImmediately() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let layout = DownloadableMediaCacheLayout(cacheRoot: directory, stagingRoot: directory)
        let store = DownloadableMediaDiskStore(layout: layout)
        let files = (0..<4).map { layout.location(for: descriptor("photos", $0)) }
        _ = await store.availabilitySnapshot(for: files, windowForegroundKey: files[0].key, now: 1)

        let staged = directory.appendingPathComponent("staged")
        try Data([1]).write(to: staged)
        let result = await store.finalizeDownload(
            at: staged, location: files[1], sourceURL: files[1].descriptor.url
        )
        XCTAssertTrue(result.succeeded)
        for file in files.suffix(2) { try Data([1]).write(to: file.mediaURL) }
        let standalone = await store.availabilitySnapshot(for: Array(files.suffix(2)))
        XCTAssertEqual(standalone.availability.availableKeys, [files[2].key, files[3].key])

        let next = await store.availabilitySnapshot(for: files, windowForegroundKey: files[0].key, now: 1.1)
        XCTAssertEqual(next.availability.availableKeys, Set(files.dropFirst().map(\.key)))
    }

    func testWindowRechecksForegroundNewAndInvalidatedFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let layout = DownloadableMediaCacheLayout(cacheRoot: directory, stagingRoot: directory)
        let store = DownloadableMediaDiskStore(layout: layout)
        let files = (0..<4).map { layout.location(for: descriptor("photos", $0)) }
        try FileManager.default.createDirectory(at: files[0].collectionDirectoryURL, withIntermediateDirectories: true)
        for file in files { try Data([1]).write(to: file.mediaURL) }
        _ = await store.availabilitySnapshot(for: Array(files.prefix(3)), windowForegroundKey: files[0].key)
        let next = await store.availabilitySnapshot(for: Array(files.suffix(3)), windowForegroundKey: files[1].key)
#if DEBUG
        let probes = await store.windowProbesForTesting
        XCTAssertEqual(probes, 5)
#endif
        XCTAssertEqual(next.availability.availableKeys, Set(files.suffix(3).map(\.key)))
        _ = await store.removePair(at: files[1])
        let afterRemoval = await store.availabilitySnapshot(for: Array(files.suffix(3)), windowForegroundKey: files[3].key)
        XCTAssertEqual(afterRemoval.availability.hasFile(forKey: files[1].key), false)
        try FileManager.default.removeItem(at: files[2].mediaURL)
        let fresh = await store.availabilitySnapshot(for: Array(files.suffix(2)), windowForegroundKey: files[2].key)
        XCTAssertEqual(fresh.availability.hasFile(forKey: files[2].key), false)
        let refreshed = await store.availabilitySnapshot(for: [files[2]], windowForegroundKey: files[3].key)
        XCTAssertEqual(refreshed.availability.hasFile(forKey: files[2].key), false)
    }
}
