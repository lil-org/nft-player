import UIKit
import XCTest
@testable import nft_player_vision

nonisolated final class DownloadableMediaMemoryCacheTests: XCTestCase {}

@MainActor
extension DownloadableMediaMemoryCacheTests {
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
