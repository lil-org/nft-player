import Foundation
import Network
import UIKit
import XCTest
import PlayerSync
@testable import nft_player_ios

nonisolated final class PlayerMediaWindowTests: XCTestCase {}

@MainActor
extension PlayerMediaWindowTests {
    private func context(_ index: Int, collection: String = "pictures") -> PlayerTokenContext {
        PlayerTokenContext(collectionId: collection, tokenIndex: index, tokenCount: 1_000)
    }

    private func descriptor(
        _ collection: String, _ index: Int, video: Bool = false, source: String = "original"
    ) -> CollectionCatalogDownloadableMediaDescriptor {
        let ext = video ? "mp4" : "webp"
        let url = URL(string: "https://cdn.lil.org/player/\(collection)/\(source)/\(index).\(ext)")!
        return CollectionCatalogDownloadableMediaDescriptor(
            collectionId: collection, tokenId: String(index), tokenIndex: index,
            media: video ? .video(url: url, fileExtension: ext) : .staticImage(url: url, fileExtension: ext)
        )
    }

    func testSteadyPagingResolvesOneNewDescriptorAndReusesTheRest() throws {
        var resolved = [Int]()
        let builder = PlayerMediaWindowBuilder { id, index in
            resolved.append(index)
            return self.descriptor(id, index)
        }
        let first = try XCTUnwrap(builder.makeWindow(
            context: context(200), direction: .forward, capacity: .standard, now: 0
        ))
        XCTAssertEqual(resolved.count, first.descriptors.count)
        resolved.removeAll()
        let second = try XCTUnwrap(builder.makeWindow(
            context: context(201), direction: .forward, capacity: .standard, now: 2
        ))
        XCTAssertEqual(resolved, [217])
        XCTAssertEqual(second.adjacentDescriptor?.tokenIndex, 202)
        XCTAssertEqual(second.decodedDescriptors.map(\.tokenIndex), Array(201...213) + [200, 199, 198, 197])
        let reversed = try XCTUnwrap(builder.makeWindow(
            context: context(200), direction: .backward, capacity: .standard, now: 2.1
        ))
        XCTAssertEqual(reversed.adjacentDescriptor?.tokenIndex, 199)
        XCTAssertEqual(reversed.descriptors.count, first.descriptors.count)
        let changed = try XCTUnwrap(builder.makeWindow(
            context: context(200, collection: "other"), direction: .forward, capacity: .standard, now: 2.2
        ))
        XCTAssertTrue(changed.descriptors.allSatisfy { $0.collectionId == "other" })
    }

    func testUnconfirmedPathsStayLimitedEvenWithAFastPreviousTransfer() {
        typealias Capacity = PlayerMediaWindowBuilder.Capacity
        for status in [NWPath.Status.unsatisfied, .requiresConnection] {
            XCTAssertEqual(Capacity.estimate(
                status: status, restricted: false, bytesPerSecond: nil, sampleAge: 0
            ), .limited)
            XCTAssertEqual(Capacity.estimate(
                status: status, restricted: false, bytesPerSecond: 8_000_000, sampleAge: 1
            ), .limited)
        }
    }

    func testPlaybackPromotesOnlyFocusedImageAndKeepsBrowserSizing() throws {
        let builder = PlayerMediaWindowBuilder { self.descriptor($0, $1) }
        let planner = DownloadableMediaWindowPlanner(layout: .live)
        let owner = UUID()
        for index in [200, 201, 200] {
            let window = try XCTUnwrap(builder.makeWindow(
                context: context(index), direction: .forward, capacity: .standard
            ))
            planner.install(window, ownerId: owner, ownership: .exclusive)
            let work = try XCTUnwrap(planner.work)
            XCTAssertEqual(work.foregroundDecodeVariant, .full)
            XCTAssertEqual(work.decodedRequests.count, 17)
            XCTAssertEqual(work.decodedRequests.filter { $0.variant == .full }.map(\.descriptor.tokenIndex), [index])
            XCTAssertEqual(work.decodedRequests.filter { $0.variant == .playbackPreview }.count, 16)
        }
        XCTAssertTrue(planner.resizePlayback(for: .limited, using: builder))
        let resized = try XCTUnwrap(planner.work)
        XCTAssertEqual(resized.decodedRequests.map(\.variant), [.full, .playbackPreview, .playbackPreview, .playbackPreview])

        let grid = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 416)
        let items = [descriptor("pictures", 200), descriptor("pictures", 201)]
        planner.install(PlayerDownloadableMediaWindow(
            currentDescriptor: items[0], descriptors: items, decodedDescriptors: items,
            adjacentDescriptor: items[1], decodeVariant: grid
        ), ownerId: owner, ownership: .exclusive)
        XCTAssertEqual(planner.work?.foregroundDecodeVariant, grid)
        XCTAssertEqual(planner.work?.decodedRequests.map(\.variant), [grid, grid])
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

#if DEBUG
    func testFullImageRetiresOnlyThePlaybackPreviewAfterAdmission() {
        let cache = DownloadableMediaMemoryCache()
        let grid = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 416)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        let preview = renderer.image { _ in }
        let thumbnail = renderer.image { _ in }
        let full = renderer.image { _ in }
        XCTAssertTrue(cache.insert(thumbnail, forKey: "a", collectionId: "pictures", variant: grid))
        XCTAssertTrue(cache.insert(preview, forKey: "a", collectionId: "pictures", variant: .playbackPreview))
        cache.setAcceptsInsertionsForTesting(false)
        XCTAssertFalse(cache.insert(full, forKey: "a", collectionId: "pictures"))
        XCTAssertTrue(cache.image(forKey: "a", variant: .playbackPreview) === preview)
        cache.setAcceptsInsertionsForTesting(true)
        XCTAssertTrue(cache.insert(full, forKey: "a", collectionId: "pictures"))
        XCTAssertTrue(cache.image(forKey: "a", variant: .playbackPreview) === full)
        XCTAssertTrue(cache.image(forKey: "a", variant: grid) === thumbnail)
    }
#endif

    func testPlaybackPreviewLimitsActualPixelCountAndLongEdgeWithoutUpsampling() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let decoder = DownloadableMediaImageDecoder()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for (width, height, expectedWidth, expectedHeight) in [
            (2048, 2048, 1254, 1254),
            (500, 5000, 256, 2560),
            (5000, 500, 2560, 256),
            (300, 200, 300, 200)
        ] {
            let size = CGSize(width: width, height: height)
            let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
                context.fill(CGRect(origin: .zero, size: size))
            }
            try XCTUnwrap(image.pngData()).write(to: url)
            let transfer = await decoder.decode(
                at: url, variant: .playbackPreview, generation: DownloadableMediaImageDecodeGeneration()
            )
            let decoded = try XCTUnwrap(transfer?.image?.cgImage)
            XCTAssertEqual(decoded.width, expectedWidth, accuracy: 1)
            XCTAssertEqual(decoded.height, expectedHeight, accuracy: 1)
            XCTAssertEqual(transfer?.variant, width == expectedWidth ? .full : .playbackPreview)
        }
    }

    func testNetworkBudgetLimitsMeteredAndSlowLinksAndExpiresOldMeasurements() {
        typealias Capacity = PlayerMediaWindowBuilder.Capacity
        func estimate(_ rate: Double?, restricted: Bool = false, age: TimeInterval = 1) -> Capacity {
            .estimate(status: .satisfied, restricted: restricted, bytesPerSecond: rate, sampleAge: age)
        }
        XCTAssertEqual(estimate(8_000_000, restricted: true), .limited)
        XCTAssertEqual(estimate(250_000), .limited)
        XCTAssertEqual(estimate(8_000_000), .high)
        XCTAssertEqual(estimate(8_000_000, age: 31), .standard)
        XCTAssertEqual(estimate(nil), .standard)
    }

    func testVideoBudgetTracksBandwidthAndActualMovement() throws {
        let builder = PlayerMediaWindowBuilder { id, index in self.descriptor(id, index, video: true) }
        func indices(_ index: Int, _ capacity: PlayerMediaWindowBuilder.Capacity, _ now: Double) throws -> [Int] {
            let window = try XCTUnwrap(builder.makeWindow(
                context: context(index), direction: .forward, capacity: capacity, now: now
            ))
            XCTAssertTrue(window.decodedDescriptors.isEmpty)
            return window.descriptors.map(\.tokenIndex)
        }
        XCTAssertEqual(try indices(50, .standard, 0), [50, 51])
        XCTAssertEqual(try indices(50, .standard, 0.1), [50, 51])
        XCTAssertEqual(try indices(51, .standard, 0.2), [51, 52, 53])
        XCTAssertEqual(try indices(52, .limited, 0.3), [52, 53])
        XCTAssertEqual(try indices(53, .high, 0.4), [53, 54, 55, 56])
        XCTAssertEqual(try indices(100, .high, 0.45), [100, 101, 102])
        XCTAssertEqual(try indices(999, .standard, 2), [999, 998])
    }

    func testConstrainedMixedCollectionHonorsGapsAndVideoLimit() throws {
        let builder = PlayerMediaWindowBuilder { id, index in
            guard index != 7 else { return nil }
            return self.descriptor(id, index, video: index != 6)
        }
        let window = try XCTUnwrap(builder.makeWindow(
            context: context(6), direction: .forward, capacity: .limited, now: 0
        ))
        XCTAssertNil(window.adjacentDescriptor)
        XCTAssertEqual(window.descriptors.map(\.tokenIndex), [6, 8])
        XCTAssertNil(builder.makeWindow(context: context(7), direction: .forward, capacity: .limited, now: 1))
    }

    func testExhaustingVideoBudgetKeepsImagesInBothDirections() throws {
        let builder = PlayerMediaWindowBuilder { id, index in
            guard (28...33).contains(index) else { return nil }
            return self.descriptor(id, index, video: index != 29 && index != 32)
        }
        let forward = try XCTUnwrap(builder.makeWindow(
            context: context(30), direction: .forward, capacity: .standard, now: 0
        ))
        XCTAssertEqual(forward.descriptors.map(\.tokenIndex), [30, 31, 32, 29])
        XCTAssertEqual(forward.decodedDescriptors.map(\.tokenIndex), [32, 29])
        let backward = try XCTUnwrap(builder.makeWindow(
            context: context(31), direction: .backward, capacity: .standard, now: 2
        ))
        XCTAssertEqual(backward.descriptors.map(\.tokenIndex), [31, 30, 29, 32])
        XCTAssertEqual(backward.decodedDescriptors.map(\.tokenIndex), [29, 32])
    }

    func testPlanningInvalidatesReplacedSourceAndSuspendsWithoutDroppingProtection() throws {
        let planner = DownloadableMediaWindowPlanner(layout: .live)
        let owner = UUID()
        func install(_ source: String) -> CollectionCatalogDownloadableMediaDescriptor {
            let item = descriptor("photos", 1, source: source)
            planner.install(PlayerDownloadableMediaWindow(
                currentDescriptor: item, descriptors: [item], decodedDescriptors: [item], adjacentDescriptor: nil
            ), ownerId: owner, ownership: .exclusive)
            return item
        }
        let old = install("old")
        let updated = install("new")
        let active = try XCTUnwrap(planner.activeWindow)
        XCTAssertEqual(active.allowedKeys, [planner.key(for: updated)])
        XCTAssertFalse(active.allowedKeys.contains(planner.key(for: old)))
        XCTAssertEqual(active.protectedPaths, Set(DownloadableMediaCacheLayout.live.diskPaths(for: updated)))
        XCTAssertTrue(planner.suspend(ownerId: owner))
        XCTAssertNil(planner.work)
        XCTAssertEqual(planner.activeWindow?.protectedPaths, active.protectedPaths)
        XCTAssertEqual(planner.activeWindow?.allowedKeys, [])
        XCTAssertTrue(planner.remove(ownerId: owner))
        XCTAssertNil(planner.activeWindow)
    }

    func testCachedBrowserProtectsFilesWithoutTakingForegroundFromPager() throws {
        let planner = DownloadableMediaWindowPlanner(layout: .live)
        let pagerID = UUID()
        let browserID = UUID()
        let page = descriptor("photos", 1)
        let thumbnail = descriptor("photos", 2, source: "260")
        let browser = try XCTUnwrap(PlayerDownloadableMediaWindow(
            browsing: [], decodeCount: 0, retaining: [thumbnail], decodeVariant: .full
        ))
        let pager = PlayerDownloadableMediaWindow(
            currentDescriptor: page, descriptors: [page], decodedDescriptors: [page], adjacentDescriptor: nil
        )
        planner.install(pager, ownerId: pagerID, ownership: .cooperative(.macPlayerPager))
        planner.install(browser, ownerId: browserID, ownership: .cooperative(.macCollectionBrowser))
        XCTAssertEqual(planner.foreground, pager)
        XCTAssertEqual(planner.work?.downloadDescriptors, [page])
        XCTAssertEqual(planner.work?.decodedRequests.map(\.descriptor), [page])
        XCTAssertEqual(planner.activeWindow?.allowedKeys, [planner.key(for: page)])
        XCTAssertEqual(planner.activeWindow?.protectedPaths, Set([page, thumbnail].flatMap(planner.paths(for:))))

        XCTAssertTrue(planner.remove(ownerId: pagerID))
        XCTAssertNil(planner.foreground)
        XCTAssertNil(planner.work)
        XCTAssertEqual(planner.activeWindow?.allowedKeys, [])
        XCTAssertEqual(planner.activeWindow?.protectedPaths, Set(planner.paths(for: thumbnail)))
        XCTAssertTrue(planner.remove(ownerId: browserID))
        XCTAssertNil(planner.activeWindow)
    }

    func testNetworkResizePreservesWidgetNeighborsAndCooperativeBrowserOwnership() throws {
        let builder = PlayerMediaWindowBuilder { self.descriptor($0, $1) }
        let insertion = PlayerWidgetTokenInsertion(
            insertedToken: .empty,
            insertedTokenIndex: 300,
            anchorProgress: PlayerViewingPosition(
                collectionId: "pictures", collectionName: "Pictures", tokenId: "499",
                tokenIndex: 499, tokenCount: 1_000, hasViewedToEnd: false
            ),
            isAnchorProgressResolved: true
        )
        let playback = try XCTUnwrap(builder.makeWindow(
            context: context(300), direction: .forward, insertion: insertion, capacity: .high
        ))
        let cover = descriptor("pictures", 700)
        let browser = PlayerDownloadableMediaWindow(
            currentDescriptor: cover, descriptors: [cover], decodedDescriptors: [], adjacentDescriptor: nil
        )
        let planner = DownloadableMediaWindowPlanner(layout: .live)
        let pagerID = UUID(), browserID = UUID()
        planner.install(playback, ownerId: pagerID, ownership: .cooperative(.macPlayerPager))
        planner.install(browser, ownerId: browserID, ownership: .cooperative(.macCollectionBrowser))
        XCTAssertTrue(planner.resizePlayback(for: .limited, using: builder))
        XCTAssertEqual(planner.foreground, browser)
        XCTAssertEqual(planner.work?.downloadDescriptors.map(\.tokenIndex), [700, 300, 499, 500, 498])
        XCTAssertTrue(planner.remove(ownerId: browserID))
        XCTAssertEqual(planner.foreground?.adjacentDescriptor?.tokenIndex, 499)
        XCTAssertFalse(planner.resizePlayback(for: .limited, using: builder))
        XCTAssertTrue(planner.suspend(ownerId: pagerID))
        XCTAssertFalse(planner.resizePlayback(for: .high, using: builder))
        XCTAssertNil(planner.work)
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
        store.acknowledgeUnavailablePaths(first.unavailablePathClaims)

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
        let first = await store.availabilitySnapshot(for: files, windowForegroundKey: files[0].key, now: 1)
        store.acknowledgeUnavailablePaths(first.unavailablePathClaims)

        let staged = directory.appendingPathComponent("staged")
        try Data([1]).write(to: staged)
        let result = await store.finalizeDownload(
            at: staged, location: files[1], sourceURL: files[1].descriptor.url
        )
        XCTAssertTrue(result.succeeded)
        for file in files.suffix(2) { try Data([1]).write(to: file.mediaURL) }
        let direct = await store.existingFileURL(at: files[2], recordsAccess: false)
        let standalone = await store.availability(for: [files[3]])
        XCTAssertEqual(direct, files[2].mediaURL)
        XCTAssertEqual(standalone.availableKeys, [files[3].key])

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
