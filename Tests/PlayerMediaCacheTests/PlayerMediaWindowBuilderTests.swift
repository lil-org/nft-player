import Foundation
import PlayerMedia
@_spi(Testing) import PlayerMediaCache
import XCTest

final class PlayerMediaWindowBuilderTests: XCTestCase {
    private typealias Builder = PlayerMediaWindowBuilder

    @MainActor
    private func resolver(source: String) -> Builder.Resolver {
        { collection, index in
            let url = URL(string: "https://cdn.lil.org/\(source)/\(index).webp")!
            return PlayerMediaDescriptor(
                collectionId: collection, tokenId: String(index), tokenIndex: index,
                media: .staticImage(url: url, fileExtension: "webp")
            )
        }
    }

    @MainActor
    private func builder(source: String) -> Builder {
        Builder(resolve: resolver(source: source))
    }

    @MainActor
    func testBuildersTrackMovementAndReuseOverlappingLookupsIndependently() throws {
        var resolved = [Int]()
        let lookup = resolver(source: "one")
        let resolve: Builder.Resolver = { collection, index in
            resolved.append(index)
            return lookup(collection, index)
        }
        let first = Builder(resolve: resolve)
        let other = Builder(resolve: resolve)
        func prepare(_ builder: Builder, _ index: Int, now: TimeInterval) throws -> [Int] {
            resolved.removeAll()
            let window = try XCTUnwrap(builder.makeWindow(
                at: .init(collectionId: "photos", tokenIndex: index, tokenCount: 100),
                direction: .forward, capacity: .limited, now: now
            ))
            return window.descriptors.map(\.tokenIndex)
        }

        XCTAssertEqual(try prepare(first, 20, now: 0), [20, 21, 22, 19])
        let initialLookups = resolved
        let edge = try XCTUnwrap(resolved.max())
        XCTAssertEqual(try prepare(first, 21, now: 1), [21, 22, 23, 20])
        XCTAssertEqual(resolved, [edge + 1])
        XCTAssertEqual(try prepare(other, 20, now: 1), [20, 21, 22, 19])
        XCTAssertEqual(resolved, initialLookups)
        XCTAssertEqual(try prepare(first, 22, now: 1.1), [22, 23, 24, 25, 26, 21])
        XCTAssertEqual(resolved.first, edge + 2)
        XCTAssertEqual(try prepare(first, 22, now: 2), [22, 23, 24, 21])
        XCTAssertTrue(resolved.isEmpty)
    }

    @MainActor
    func testCacheResizesAnIncomingSessionWindowWithItsOwnResolver() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = DownloadableMediaCache(
            layout: .init(cacheRoot: directory, stagingRoot: directory.appendingPathComponent("staging")),
            downloader: DownloadableMediaDownloader(), observesMemoryWarnings: false, network: PlayerMediaNetwork()
        )
        defer {
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: directory)
        }
        let item = try XCTUnwrap(resolver(source: "one")("photos", 0))
        let cached = await cache.existingFileURL(for: item)
        XCTAssertNil(cached)
        let position = Builder.Position(collectionId: "photos", tokenIndex: 0, tokenCount: 20)
        let owner = UUID()
        let catalog = builder(source: "one")
        let first = try XCTUnwrap(cache.prepareWindow(at: position, ownerId: owner, direction: .forward, using: catalog))
        XCTAssertEqual(first.currentDescriptor.url.path, "/one/0.webp")
        let incoming = try XCTUnwrap(builder(source: "two").makeWindow(
            at: position, direction: .forward, capacity: .high
        ))
        let second = cache.prepareWindow(incoming, ownerId: owner)
        XCTAssertEqual(second.descriptors.map(\.tokenIndex), [0, 1, 2])
        XCTAssertEqual(second.currentDescriptor.url.path, "/two/0.webp")
        XCTAssertEqual(second.adjacentDescriptor?.url.path, "/two/1.webp")
        XCTAssertEqual(cache.prepareWindow(at: position, ownerId: owner, direction: .forward, using: catalog), first)
        XCTAssertNil(cache.prepareWindow(at: position, ownerId: owner, direction: .forward, using: Builder { _, _ in nil }))
    }

    @MainActor
    func testResizeUsesEachWindowResolverAndPreservesInsertion() throws {
        let planner = DownloadableMediaWindowPlanner(layout: .live)
        let inserted = Builder.Insertion(insertedIndex: 3, anchorIndex: 70)
        let first = try XCTUnwrap(builder(source: "one").makeWindow(
            at: .init(collectionId: "photos", tokenIndex: 3, tokenCount: 100, insertion: inserted),
            direction: .forward, capacity: .limited
        ))
        let second = try XCTUnwrap(builder(source: "two").makeWindow(
            at: .init(collectionId: "photos", tokenIndex: 30, tokenCount: 100),
            direction: .backward, capacity: .limited
        ))
        let secondOwner = UUID()
        planner.install(first, ownerId: UUID(), ownership: .cooperative(.macPlayerPager))
        planner.install(second, ownerId: secondOwner, ownership: .cooperative(.macCollectionBrowser))
        XCTAssertTrue(planner.resizePlayback(for: .high))
        let downloads = try XCTUnwrap(planner.work?.downloadDescriptors)
        XCTAssertTrue(downloads.contains { $0.url.path == "/one/74.webp" })
        XCTAssertTrue(downloads.contains { $0.url.path == "/two/25.webp" })
        XCTAssertTrue(planner.remove(ownerId: secondOwner))
        XCTAssertEqual(planner.foreground?.adjacentDescriptor?.tokenIndex, 70)
        XCTAssertTrue(planner.resizePlayback(for: .limited))
        XCTAssertEqual(planner.foreground?.descriptors.map(\.tokenIndex), [3, 70, 71, 69])
    }

    @MainActor
    func testWindowEqualityUsesPlaybackValuesAndIgnoresResolverIdentity() throws {
        func window(anchor: Int) throws -> PlayerDownloadableMediaWindow {
            try XCTUnwrap(builder(source: "one").makeWindow(
                at: .init(
                    collectionId: "photos", tokenIndex: 3, tokenCount: 100,
                    insertion: .init(insertedIndex: 3, anchorIndex: anchor)
                ),
                direction: .backward, capacity: .limited
            ))
        }
        let a = try window(anchor: 50)
        let b = try window(anchor: 50)
        let c = try window(anchor: 51)
        XCTAssertEqual(Set([a, b, c]).count, 2)
        XCTAssertEqual(a.adjacentDescriptor?.tokenIndex, 49)
    }

    func testInsertionRetainsOriginalPageEvenWhenItDuplicatesTheAnchor() {
        let insertion = Builder.Insertion(insertedIndex: 9, anchorIndex: 9)
        XCTAssertEqual(insertion.tokenIndex(for: 0), 9)
        XCTAssertEqual(insertion.page(for: 9), 1)
        for index in 0..<20 {
            XCTAssertEqual(insertion.tokenIndex(for: insertion.page(for: index)), index)
        }
        XCTAssertNil(insertion.tokenIndex(for: Int.max))
    }
}
