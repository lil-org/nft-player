import UIKit
import PlayerMedia
@_spi(Testing) import PlayerMediaCache
import XCTest
@testable import nft_player_vision

nonisolated final class DownloadableMediaMemoryCacheTests: XCTestCase {}

@MainActor
extension DownloadableMediaMemoryCacheTests {
    private func imageDescriptor(_ id: String, _ index: Int) -> PlayerMediaDescriptor {
        PlayerMediaDescriptor(
            collectionId: id, tokenId: String(index), tokenIndex: index,
            media: .staticImage(url: URL(string: "https://cdn.lil.org/player/images/\(index).webp")!, fileExtension: "webp")
        )
    }

    func testPlaybackOnlyDecodesTheSelectionAtFullSize() throws {
        let builder = PlayerMediaWindowBuilder { self.imageDescriptor($0, $1) }
        let planner = DownloadableMediaWindowPlanner(layout: .live)
        let owner = UUID()
        for index in [20, 21, 20] {
            let window = try XCTUnwrap(builder.makeWindow(
                context: PlayerTokenContext(collectionId: "images", tokenIndex: index, tokenCount: 100),
                direction: .forward, capacity: .standard
            ))
            planner.install(window, ownerId: owner, ownership: .exclusive)
            let work = try XCTUnwrap(planner.work)
            XCTAssertEqual(work.foregroundDecodeVariant, .full)
            XCTAssertEqual(work.decodedRequests.filter { $0.variant == .full }.map(\.descriptor.tokenIndex), [index])
            XCTAssertEqual(work.decodedRequests.filter { $0.variant == .playbackPreview }.count, 4)
        }
    }

    func testPlaybackPreviewIsProvisionalAndRetiredOnUpgrade() {
        let cache = DownloadableMediaMemoryCache()
        let key = DownloadableMediaKey(imageDescriptor("images", 0))
        let preview = UIImage()
        let original = UIImage()
        cache.insert(preview, forKey: key, variant: .playbackPreview)
        XCTAssertNil(cache.image(forKey: key))
        XCTAssertTrue(cache.sharpestLookup(forKey: key)?.entry.image === preview)
        cache.insert(original, forKey: key)
        XCTAssertTrue(cache.sharpestLookup(forKey: key)?.entry.image === original)
        XCTAssertTrue(cache.image(forKey: key, variant: .playbackPreview) === original)
    }

    func testVideoPrefetchLimitsDoNotEvictCachedNeighbors() throws {
        let builder = PlayerMediaWindowBuilder { id, index in
            PlayerMediaDescriptor(
                collectionId: id, tokenId: String(index), tokenIndex: index,
                media: .video(url: URL(string: "https://cdn.lil.org/player/videos/\(index).mp4")!, fileExtension: "mp4")
            )
        }
        let window = try XCTUnwrap(builder.makeWindow(
            context: PlayerTokenContext(collectionId: "videos", tokenIndex: 20, tokenCount: 100),
            direction: .forward, capacity: .limited
        ))
        let previous = try XCTUnwrap(window.retainedOnly.first { $0.tokenIndex == 19 })
        let planner = DownloadableMediaWindowPlanner(layout: .live)
        planner.install(window, ownerId: UUID(), ownership: .exclusive)
        let active = try XCTUnwrap(planner.activeWindow)
        XCTAssertEqual(planner.work?.downloadDescriptors.map(\.tokenIndex), [20, 21])
        XCTAssertFalse(active.allowedKeys.contains(planner.key(for: previous)))
        XCTAssertTrue(active.fileNames.isSuperset(of: planner.fileNames(for: previous)))
    }

    func testWindowAndCollectionChangesEvictAllSizesOfOnlyDiscardedMedia() {
        let cache = DownloadableMediaMemoryCache(decodedDescriptorCount: 8)
        let small = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 160)
        let image = UIImage()
        let keep = DownloadableMediaKey(imageDescriptor("a", 0))
        let discard = DownloadableMediaKey(imageDescriptor("a", 1))
        let other = DownloadableMediaKey(imageDescriptor("b", 0))
        for key in [keep, discard, other] {
            cache.insert(image, forKey: key, variant: small)
            cache.insert(image, forKey: key)
        }

        cache.evictOutsideWindow(collectionId: "a", allowedMediaKeys: [keep])
        XCTAssertNil(cache.lookup(forKey: discard, variant: nil))
        XCTAssertNil(cache.image(forKey: discard, variant: small))
        XCTAssertNil(cache.image(forKey: discard))
        for key in [keep, other] {
            XCTAssertEqual(cache.lookup(forKey: key, variant: nil)?.entry.variant, small)
            XCTAssertTrue(cache.image(forKey: key) === image)
        }

        cache.evictOutsideActiveCollection("b")
        XCTAssertNil(cache.image(forKey: keep, variant: small))
        XCTAssertNil(cache.image(forKey: keep))
        XCTAssertTrue(cache.image(forKey: other) === image)
        XCTAssertEqual(cache.lookup(forKey: other, variant: nil)?.entry.variant, small)
    }
}
