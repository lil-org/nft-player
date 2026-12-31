import Foundation
import PlayerMedia
import PlayerPlayback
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
    func testImagePreloadFollowsPlayablePagesWithinTheDirectionalBudget() throws {
        let builder = Builder { collection, index in
            guard [0, 2, 3, 6].contains(index) else { return nil }
            let url = URL(string: "https://cdn.lil.org/\(index).gif")!
            return PlayerMediaDescriptor(
                collectionId: collection, tokenId: String(index), tokenIndex: index,
                media: .animatedImage(url: url, fileExtension: "gif")
            )
        }
        func preload(
            _ index: Int, _ direction: PlayerMediaPrefetchDirection, order: PlayerPageOrder = .init(anchorIndex: 0)
        ) throws -> Int? {
            let position = Builder.Position(
                collectionId: "art", tokenCount: 7, order: order, page: try XCTUnwrap(order.position(forTokenIndex: index))
            )
            let preview = builder.previewNeighbor(at: position, direction: direction, capacity: .limited, now: 0)
            let window = try XCTUnwrap(builder.makeWindow(at: position, direction: direction, capacity: .limited, now: 0))
            XCTAssertEqual(preview, window.adjacentDescriptor)
            return PlayerMediaSelection(window.currentDescriptor, adjacent: window.adjacentDescriptor).adjacentImage?.tokenIndex
        }

        XCTAssertEqual(try preload(0, .forward), 2)
        XCTAssertEqual(try preload(2, .backward), 0)
        XCTAssertNil(try preload(3, .forward))
        let order = PlayerPageOrder(anchorIndex: 2, insertedIndex: 6)
        XCTAssertEqual(try preload(0, .forward, order: order), 6)
    }

    @MainActor
    func testPreviewSearchRespectsTheCurrentBudgetWithoutChangingPagingSpeed() throws {
        let images = resolver(source: "art")
        var resolved = [Int]()
        let builder = Builder { collection, index in
            resolved.append(index)
            return [0, 1, 5].contains(index) ? images(collection, index) : nil
        }
        let start = Builder.Position(collectionId: "art", tokenIndex: 0, tokenCount: 1000)
        let next = Builder.Position(collectionId: "art", tokenIndex: 1, tokenCount: 1000)
        _ = builder.makeWindow(at: start, direction: .forward, capacity: .limited, now: 0)
        resolved.removeAll()
        XCTAssertNil(builder.previewNeighbor(at: next, direction: .forward, capacity: .limited, now: 0.1))
        XCTAssertEqual(resolved, [2, 3])

        let rapid = try XCTUnwrap(builder.makeWindow(at: next, direction: .forward, capacity: .limited, now: 0.2))
        XCTAssertEqual(rapid.adjacentDescriptor?.tokenIndex, 5)
        XCTAssertEqual(builder.previewNeighbor(at: next, direction: .forward, capacity: .limited, now: 0.3), rapid.adjacentDescriptor)
        XCTAssertNil(builder.previewNeighbor(at: next, direction: .forward, capacity: .limited, now: 1))
    }

    @MainActor
    func testImagePreloadDoesNotSkipPlayableVideosOrHTMLAfterAGap() throws {
        let images = resolver(source: "art")
        for media in [
            PlayerMediaDescriptor.Media.video(url: URL(string: "https://cdn.lil.org/2.mp4")!, fileExtension: "mp4"),
            .html(url: URL(string: "https://cdn.lil.org/2.html")!, fileExtension: "html")
        ] {
            let builder = Builder { collection, index in
                if index == 1 { return nil }
                guard index == 2 else { return images(collection, index) }
                return PlayerMediaDescriptor(collectionId: collection, tokenId: "2", tokenIndex: index, media: media)
            }
            let window = try XCTUnwrap(builder.makeWindow(
                at: .init(collectionId: "art", tokenIndex: 0, tokenCount: 4), direction: .forward, capacity: .standard
            ))
            XCTAssertEqual(window.descriptors.map(\.tokenIndex), [0, 2, 3])
            XCTAssertNil(PlayerMediaSelection(window.currentDescriptor, adjacent: window.adjacentDescriptor).adjacentImage)
        }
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
        let order = PlayerPageOrder(anchorIndex: 70, insertedIndex: 3)
        let first = try XCTUnwrap(builder(source: "one").makeWindow(
            at: .init(collectionId: "photos", tokenCount: 100, order: order, page: .initial),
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
                    collectionId: "photos", tokenCount: 100,
                    order: .init(anchorIndex: anchor, insertedIndex: 3), page: .initial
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

    @MainActor
    func testRebasingPagesResetsPagingSpeedAndPreservesThePreviousWindow() throws {
        let builder = builder(source: "one")
        let order = PlayerPageOrder(anchorIndex: 70, insertedIndex: 3)
        func prepare(page: Int, order: PlayerPageOrder, time: TimeInterval) throws -> PlayerDownloadableMediaWindow {
            try XCTUnwrap(builder.makeWindow(
                at: .init(collectionId: "photos", tokenCount: 100, order: order, page: .init(position: page)),
                direction: .forward, capacity: .limited, now: time
            ))
        }

        let inserted = try prepare(page: 0, order: order, time: 0)
        let rapid = try prepare(page: 1, order: order, time: 0.1)
        XCTAssertEqual(rapid.descriptors.map(\.tokenIndex), [70, 71, 72, 73, 74, 3])
        let rebased = try prepare(page: 2, order: .init(anchorIndex: 70), time: 0.2)
        XCTAssertEqual(rebased.descriptors.map(\.tokenIndex), [72, 73, 74, 71])
        XCTAssertEqual(inserted.adjacentDescriptor?.tokenIndex, 70)
    }
}
