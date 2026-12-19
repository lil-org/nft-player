import UIKit
import XCTest
@testable import nft_player_vision

nonisolated final class DownloadableMediaMemoryCacheTests: XCTestCase {}

@MainActor
extension DownloadableMediaMemoryCacheTests {
    func testVideoPrefetchLimitsDoNotEvictCachedNeighbors() throws {
        let builder = PlayerMediaWindowBuilder { id, index in
            CollectionCatalogDownloadableMediaDescriptor(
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
        for key in ["keep", "discard", "other"] {
            let collection = key == "other" ? "b" : "a"
            cache.insert(image, forKey: key, collectionId: collection, variant: small)
            cache.insert(image, forKey: key, collectionId: collection)
        }

        cache.evictOutsideWindow(collectionId: "a", allowedMediaKeys: ["keep"])
        XCTAssertNil(cache.lookup(forKey: "discard", variant: nil))
        XCTAssertNil(cache.image(forKey: "discard", variant: small))
        XCTAssertNil(cache.image(forKey: "discard"))
        for key in ["keep", "other"] {
            XCTAssertEqual(cache.lookup(forKey: key, variant: nil)?.entry.variant, small)
            XCTAssertTrue(cache.image(forKey: key) === image)
        }

        cache.evictOutsideActiveCollection("b")
        XCTAssertNil(cache.image(forKey: "keep", variant: small))
        XCTAssertNil(cache.image(forKey: "keep"))
        XCTAssertTrue(cache.image(forKey: "other") === image)
        XCTAssertEqual(cache.lookup(forKey: "other", variant: nil)?.entry.variant, small)
    }
}
