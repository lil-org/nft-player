#if DEBUG
import Foundation
import UIKit
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest
@testable import nft_player_ios

@MainActor
extension DownloadableMediaCacheTests {
    func memoryKey(_ name: String, collectionId: String = "collection") -> DownloadableMediaKey {
        DownloadableMediaKey(makeDescriptor(name: name, collectionId: collectionId, tokenIndex: 0))
    }

    func testMemoryCacheReservesGenerousThumbnailCapacityWithinExistingBudget() {
        let cache = DownloadableMediaMemoryCache()
        let limits = cache.limitsForTesting

        XCTAssertEqual(limits.thumbnailCount, 4_096)
        XCTAssertGreaterThanOrEqual(limits.thumbnailCost, 256 * 1024 * 1024)
        XCTAssertLessThanOrEqual(limits.thumbnailCost, 512 * 1024 * 1024)
        XCTAssertEqual(limits.mediaCount, 240)
        XCTAssertGreaterThan(limits.mediaCost, 0)
        XCTAssertEqual(
            limits.thumbnailCost + limits.mediaCost,
            limits.combinedCost
        )
    }

    func testMemoryCacheRetainsThumbnailsBeyondMediaCountLimit() {
        let cache = DownloadableMediaMemoryCache()
        let thumbnail = makeImage(.cyan, size: CGSize(width: 64, height: 64))
        let media = makeImage(.purple, size: CGSize(width: 1024, height: 768))
        let thumbnailKeys = (0..<512).map { memoryKey("thumbnail-\($0)") }
        let mediaKey = memoryKey("media")

        for key in thumbnailKeys {
            XCTAssertTrue(cache.insert(thumbnail, forKey: key))
        }
        XCTAssertTrue(cache.insert(media, forKey: mediaKey))

        for key in thumbnailKeys {
            XCTAssertTrue(cache.image(forKey: key) === thumbnail)
            XCTAssertTrue(cache.thumbnailImageForTesting(forKey: key) === thumbnail)
            XCTAssertNil(cache.mediaImageForTesting(forKey: key))
        }
        XCTAssertTrue(cache.mediaImageForTesting(forKey: mediaKey) === media)
        XCTAssertNil(cache.thumbnailImageForTesting(forKey: mediaKey))
    }

    func testMemoryCacheReplacementMovesSameKeyBetweenPools() {
        let cache = DownloadableMediaMemoryCache()
        let key = memoryKey("replacement")
        let thumbnail = makeImage(.cyan, size: CGSize(width: 64, height: 64))
        let media = makeImage(.purple, size: CGSize(width: 1024, height: 768))

        for image in [thumbnail, media, thumbnail] {
            XCTAssertTrue(cache.insert(image, forKey: key))
            XCTAssertTrue(cache.image(forKey: key) === image)
            if image === thumbnail {
                XCTAssertTrue(cache.thumbnailImageForTesting(forKey: key) === image)
                XCTAssertNil(cache.mediaImageForTesting(forKey: key))
            } else {
                XCTAssertTrue(cache.mediaImageForTesting(forKey: key) === image)
                XCTAssertNil(cache.thumbnailImageForTesting(forKey: key))
            }
        }
    }

    func testMemoryCacheChoosesTheSmallestSufficientResidentVariant() throws {
        let cache = DownloadableMediaMemoryCache()
        let small = makeImage(.red)
        let medium = makeImage(.green)
        let large = makeImage(.blue)
        let full = makeImage(.yellow)
        let key = memoryKey("variants")
        cache.insert(full, forKey: key)
        cache.insert(large, forKey: key, variant: .downsampled(maxPixelWidth: 480))
        cache.insert(small, forKey: key, variant: .downsampled(maxPixelWidth: 0))
        cache.insert(medium, forKey: key, variant: .downsampled(maxPixelWidth: 240))

        let smallest = try XCTUnwrap(cache.lookup(forKey: key, variant: nil))
        XCTAssertTrue(smallest.entry.image === small)
        XCTAssertEqual(smallest.entry.variant, .downsampled(maxPixelWidth: 1))
        XCTAssertTrue(cache.image(forKey: key, variant: .downsampled(maxPixelWidth: 120)) === medium)
        XCTAssertTrue(cache.image(forKey: key, variant: .downsampled(maxPixelWidth: 241)) === large)
        XCTAssertTrue(cache.image(forKey: key) === full)

        cache.removeImageForTesting(forKey: key, variant: .downsampled(maxPixelWidth: 240))
        let next = try XCTUnwrap(cache.lookup(forKey: key, variant: .downsampled(maxPixelWidth: 120)))
        XCTAssertTrue(next.entry.image === large)
        XCTAssertTrue(next.recordsDiskAccess)
        XCTAssertEqual(cache.metadataCountsForTesting.count, 3)
    }

    func testRemovingInjectedVariantRevealsItsCachedReplacement() throws {
        let cache = DownloadableMediaMemoryCache()
        let key = memoryKey("replacement")
        let variant = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 320)
        let injected = makeImage(.cyan)
        let replacement = makeImage(.magenta)
        cache.installInjectedImage(injected, forKey: key, variant: variant)
        cache.insert(replacement, forKey: key, variant: variant)
        let hit = try XCTUnwrap(cache.lookup(forKey: key, variant: nil))
        XCTAssertTrue(hit.entry.image === injected)
        XCTAssertFalse(hit.recordsDiskAccess)

        cache.removeInjectedImage(forKey: key, variant: variant)
        cache.configureLimits(decodedDescriptorCount: 1)
        let cached = try XCTUnwrap(cache.lookup(forKey: key, variant: nil))
        XCTAssertTrue(cached.entry.image === replacement)
        XCTAssertTrue(cached.recordsDiskAccess)
        XCTAssertEqual(cache.metadataCountsForTesting.count, 1)
    }

    func testMemoryCacheReplacementRetiresBothPoolsOffMainThread() async {
        let cache = DownloadableMediaMemoryCache(decodedDescriptorCount: 2)
        let retiredImage = makeImage(.orange)
        let retiredMedia = makeImage(.blue, size: CGSize(width: 1024, height: 768))
        let activeImage = makeImage(.green)
        let activeMedia = makeImage(.purple, size: CGSize(width: 1024, height: 768))
        let retiredImageKey = memoryKey("retired")
        let retiredMediaKey = memoryKey("retired-media")
        let activeImageKey = memoryKey("active")
        let activeMediaKey = memoryKey("active-media")
        cache.insert(retiredImage, forKey: retiredImageKey)
        cache.insert(retiredMedia, forKey: retiredMediaKey)

        cache.clear()
        cache.insert(activeImage, forKey: activeImageKey)
        cache.insert(activeMedia, forKey: activeMediaKey)
        let retirementRanOnMainThread = await cache.waitForRetirementForTesting()

        XCTAssertEqual(retirementRanOnMainThread, false)
        XCTAssertNil(cache.image(forKey: retiredImageKey))
        XCTAssertNil(cache.image(forKey: retiredMediaKey))
        XCTAssertTrue(cache.image(forKey: activeImageKey) === activeImage)
        XCTAssertTrue(cache.image(forKey: activeMediaKey) === activeMedia)
    }

    func testMemoryWarningClearsBothPoolsAndPreservesNewerCachedImages() async {
        let retiredDescriptor = makeDescriptor(name: "before-memory-warning")
        let descriptor = makeDescriptor(name: "post-memory-warning")
        let image = makeImage(.magenta)
        let media = makeImage(.purple, size: CGSize(width: 1024, height: 768))
        let thumbnailVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 128
        )
        let cache = DownloadableMediaCache.shared
        defer {
            cache.resetDecodedImagesForTesting()
            cache.cancelAllDownloads()
        }
        cache.installMemoryCachedImageForTesting(
            image,
            for: retiredDescriptor,
            variant: thumbnailVariant
        )
        cache.installMemoryCachedImageForTesting(media, for: retiredDescriptor)

        cache.handleMemoryWarningForTesting()
        cache.installMemoryCachedImageForTesting(
            image,
            for: descriptor,
            variant: thumbnailVariant
        )
        cache.installMemoryCachedImageForTesting(media, for: descriptor)
        _ = await cache.waitForDecodedImageRetirementForTesting()

        XCTAssertNil(cache.anyCachedDecodedImageEntry(for: retiredDescriptor))
        XCTAssertTrue(cache.cachedDecodedImage(
            for: descriptor,
            variant: thumbnailVariant
        ) === image)
        XCTAssertTrue(cache.cachedDecodedImage(for: descriptor) === media)
    }

    func testMemoryCachedVariantsFallbackAcrossPoolsAndPruneEvictedMetadata()
        throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "memory-variants")
        let triggerDescriptor = makeDescriptor(name: "metadata-prune-trigger")
        let thumbnail = makeImage(.cyan, size: CGSize(width: 128, height: 128))
        let media = makeImage(.purple, size: CGSize(width: 1024, height: 768))
        let variant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 128
        )
        fixture.cache.installMemoryCachedImageForTesting(
            thumbnail,
            for: descriptor,
            variant: variant
        )
        fixture.cache.installMemoryCachedImageForTesting(media, for: descriptor)

        let thumbnailEntry = fixture.cache.cachedDecodedImageEntry(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 64)
        )
        XCTAssertTrue(thumbnailEntry?.image === thumbnail)
        XCTAssertEqual(thumbnailEntry?.variant, variant)
        let mediaEntry = fixture.cache.cachedDecodedImageEntry(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 256)
        )
        XCTAssertTrue(mediaEntry?.image === media)
        XCTAssertEqual(mediaEntry?.variant, .full)

        fixture.cache.removeMemoryCachedImageForTesting(
            for: descriptor,
            variant: variant
        )
        fixture.cache.installMemoryCachedImageForTesting(
            thumbnail,
            for: triggerDescriptor
        )
        XCTAssertEqual(fixture.cache.decodedVariantMetadataCountsForTesting().count, 2)
        XCTAssertTrue(
            fixture.cache.anyCachedDecodedImageEntry(for: descriptor)?.image === media
        )

        fixture.cache.removeMemoryCachedImageForTesting(for: descriptor)
        fixture.cache.installMemoryCachedImageForTesting(
            thumbnail,
            for: triggerDescriptor
        )
        XCTAssertEqual(fixture.cache.decodedVariantMetadataCountsForTesting().count, 1)
        XCTAssertNil(fixture.cache.anyCachedDecodedImageEntry(for: descriptor))
    }

    func testRetiredCacheEvictionsPreserveReplacementVariantMetadata()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "retired-variant-replacement")
        let variant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 128
        )
        let replacement = makeImage(.cyan, size: CGSize(width: 128, height: 128))
        fixture.cache.installMemoryCachedImageForTesting(
            makeImage(.purple, size: CGSize(width: 1024, height: 768)),
            for: descriptor,
            variant: variant
        )

        fixture.cache.resetDecodedImagesForTesting()
        fixture.cache.installMemoryCachedImageForTesting(
            replacement,
            for: descriptor,
            variant: variant
        )
        _ = await fixture.cache.waitForDecodedImageRetirementForTesting()
        fixture.cache.installMemoryCachedImageForTesting(
            makeImage(.orange),
            for: makeDescriptor(name: "retirement-prune-trigger")
        )

        XCTAssertEqual(fixture.cache.decodedVariantMetadataCountsForTesting().count, 2)
        let entry = fixture.cache.cachedDecodedImageEntry(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 64)
        )
        XCTAssertTrue(entry?.image === replacement)
        XCTAssertEqual(entry?.variant, variant)
    }

    func testMemoryWarningPreservesActiveAnimatedMediaDownload() {
        let descriptor = PlayerMediaDescriptor(
            collectionId: "memory-warning-foreground-\(UUID())",
            tokenId: "0",
            tokenIndex: 0,
            media: .animatedImage(
                url: URL(fileURLWithPath: "/memory-warning-\(UUID()).gif"),
                fileExtension: "gif"
            )
        )
        let cache = DownloadableMediaCache.shared
        let ownerId = UUID()
        let window = PlayerDownloadableMediaWindow(
            currentDescriptor: descriptor,
            descriptors: [descriptor],
            decodedDescriptors: [],
            adjacentDescriptor: nil
        )
        defer {
            cache.clearActiveWindow(ownerId: ownerId)
            cache.cancelAllDownloads()
        }

        cache.prepareWindow(window, ownerId: ownerId)
        cache.handleMemoryWarningForTesting()

        XCTAssertTrue(cache.hasForegroundFileWorkForTesting(for: descriptor))
    }

    func testMemoryWarningKeepsForegroundDownloadAfterThumbnailLeaseEnds() async throws {
        let fixture = try makeControlledCacheFixture()
        let blocker = try await occupyDownloadSlots(in: fixture)
        let thumbnail = makeDescriptor(name: "shared", collectionId: "collection", tokenIndex: 0)
        let current = PlayerMediaDescriptor(
            collectionId: thumbnail.collectionId, tokenId: thumbnail.tokenId,
            tokenIndex: thumbnail.tokenIndex, media: thumbnail.media
        )
        let cache = fixture.cache
        let lease = cache.fileLease(for: thumbnail)
        cache.prepareWindow(.init(
            currentDescriptor: current, descriptors: [current], decodedDescriptors: [],
            adjacentDescriptor: nil, includesCurrentInDecodedDescriptors: false
        ), ownerId: UUID())
        cache.handleMemoryWarningForTesting()
        lease.release()
        try await waitForControlledEvent("thumbnail lease released") {
            await cache.waitForFileLeaseCountForTesting(for: current, expectedCount: 0)
        }
        XCTAssertTrue(cache.hasScheduledFileWorkForTesting(for: current))
        try await freeDownloadSlot(blocker, in: fixture)
        try await completeQueuedDownload(for: current, in: fixture, data: Data([1]))
        try await waitForDownloadToFinish(current, in: cache)
        XCTAssertEqual(cache.knownLocalFileURL(for: thumbnail), fixture.layout.location(for: current).mediaURL)
    }

    func testMemoryWarningDropsPendingVariantDuringRunningDecode()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "memory-warning-decode")
        let ownerID = UUID()
        let variant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 320
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        defer { fixture.cache.clearActiveWindow(ownerId: ownerID) }

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: variant
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("memory warning decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        XCTAssertTrue(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: variant
        ))

        fixture.cache.handleMemoryWarningForTesting()

        XCTAssertFalse(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: variant
        ))
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.cyan))
        )
        XCTAssertTrue(didComplete)
        try await waitForControlledEvent("memory warning decode completion") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertNil(fixture.cache.cachedDecodedImage(
            for: descriptor,
            variant: variant
        ))
    }

    func testDecodedVariantMetadataRetainsResidentImagesPastSoftCapacity() {
        let cache = DownloadableMediaCache.shared
        cache.resetDecodedImagesForTesting()
        defer { cache.resetDecodedImagesForTesting() }
        let capacity = cache.decodedVariantMetadataCountsForTesting().capacity
        let retainedDescriptor = makeDescriptor(name: "metadata-retained")
        let retainedImage = makeImage(.cyan)
        let variant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 320
        )

        cache.installDecodedImageForTesting(
            retainedImage,
            for: retainedDescriptor,
            variant: variant
        )

        for index in 0..<(capacity + 20) {
            cache.installDecodedImageForTesting(
                makeImage(.purple),
                for: makeDescriptor(name: "metadata-\(index)"),
                variant: variant
            )
        }

        let counts = cache.decodedVariantMetadataCountsForTesting()
        XCTAssertEqual(counts.count, counts.capacity + 21)
        let retainedEntry = cache.anyCachedDecodedImageEntry(
            for: retainedDescriptor
        )
        XCTAssertTrue(retainedEntry?.image === retainedImage)
        XCTAssertEqual(retainedEntry?.variant, variant)
    }

    func testReconnectRetriesLeasedTransferWithoutRevivingCancelledPrefetches() async throws {
        let network = PlayerMediaNetwork()
        network.updatePath(status: .satisfied, restricted: true)
        let fixture = try makeControlledCacheFixture(network: network)
        let owner = UUID()
        let items = (0...2).map { makeAnimatedDescriptor(name: "lease-\($0)", collectionId: "lease", tokenIndex: $0) }
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, index in items[index] }.makeWindow(
            context: PlayerTokenContext(collectionId: "lease", tokenIndex: 0, tokenCount: items.count),
            direction: .forward, capacity: .limited
        ))
        let location = fixture.layout.location(for: items[0])
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("both prefetches") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let requested = await fixture.downloader.startedRequest(for: items[1].url)
        let leased = try XCTUnwrap(requested)
        let lease = fixture.cache.fileLease(for: items[1])
        fixture.cache.handleMemoryWarningForTesting()
        network.updatePath(status: .unsatisfied, restricted: true)
        network.updatePath(status: .satisfied, restricted: true)
        fixture.cache.clearActiveWindow(ownerId: owner)
        try await waitForDownloadToFinish(items[2], in: fixture.cache)
        await fixture.downloader.fail(requestID: leased.id)
        try await waitForControlledEvent("leased transfer retry") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        let retry = await fixture.downloader.startedRequest(at: 2)
        XCTAssertEqual(retry.sourceURL, leased.sourceURL)
        XCTAssertEqual(retry.priority, 1)
        XCTAssertEqual(fixture.cache.protectedDiskPathsForTesting(), Set(fixture.layout.diskPaths(for: items[1])))
        lease.release()
        try await waitForDownloadToFinish(items[1], in: fixture.cache)
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 3)
        XCTAssertTrue(snapshot.cancelledRequestIDs.contains(retry.id))
    }

    func testMemoryWarningThenRestrictedHandoffDoesNotRestartPrefetches() async throws {
        let source = try CollectionTokenFixtures.source(collectionId: "nouns")
        let id = source.id
        let network = PlayerMediaNetwork()
        network.updatePath(status: .satisfied, restricted: false)
        let fixture = try makeControlledCacheFixture(network: network)
        let items = try (0...4).map {
            try XCTUnwrap(source.mediaDescriptor(at: $0))
        }
        let location = fixture.layout.location(for: items[0])
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        fixture.cache.prepareWindow(
            for: PlayerTokenContext(collectionId: id, tokenIndex: 0, tokenCount: items.count),
            ownerId: UUID(), direction: .forward, using: .init(source: source)
        )
        try await waitForControlledEvent("four prefetches") {
            await fixture.downloader.waitForStartedRequestCount(4)
        }

        fixture.cache.handleMemoryWarningForTesting()
        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("prefetch cancellation") {
            for item in items.dropFirst() {
                while await fixture.cache.hasScheduledFileWorkForTesting(for: item) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 4)
        XCTAssertEqual(snapshot.cancelledRequestIDs, Set(snapshot.startedRequestIDs))
        XCTAssertNotNil(fixture.cache.knownLocalFileURL(for: items[0]))
    }

    func testCachedWindowProtectsFilePairsWithoutStartingOrKeepingPrefetches() async throws {
        let fixture = try makeControlledCacheFixture()
        let owner = UUID()
        let cached = makeDescriptor(name: "cached", collectionId: "grid", tokenIndex: 0)
        let missing = makeDescriptor(name: "missing", collectionId: "grid", tokenIndex: 1)
        let next = makeDescriptor(name: "next", collectionId: "grid", tokenIndex: 2)
        let cachedPaths = Set(fixture.layout.diskPaths(for: cached))
        let nextPaths = Set(fixture.layout.diskPaths(for: next))
        let cache = fixture.cache
        cache.prepareWindow(PlayerDownloadableMediaWindow(
            currentDescriptor: missing, descriptors: [missing], decodedDescriptors: [],
            adjacentDescriptor: nil, retainedOnly: [cached], includesCurrentInDecodedDescriptors: false
        ), ownerId: owner)
        try await waitForControlledEvent("Only the missing thumbnail starts") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let request = await fixture.downloader.startedRequest(at: 0)
        XCTAssertEqual(request.sourceURL, missing.url)
        XCTAssertFalse(cache.hasScheduledFileWorkForTesting(for: cached))
        XCTAssertEqual(cache.protectedDiskPathsForTesting(), cachedPaths.union(fixture.layout.diskPaths(for: missing)))

        let allCached = try XCTUnwrap(PlayerDownloadableMediaWindow(
            browsing: [], decodeCount: 0, retaining: [next, cached], decodeVariant: .full
        ))
        cache.prepareWindow(allCached, ownerId: owner)
        try await waitForControlledEvent("The previous prefetch stops") {
            await fixture.downloader.waitForCancellation(of: request.id)
        }
        XCTAssertEqual(cache.protectedDiskPathsForTesting(), cachedPaths.union(nextPaths))
        cache.handleMemoryWarningForTesting()
        XCTAssertFalse(cache.hasScheduledFileWorkForTesting(for: next))
        let downloads = await fixture.downloader.snapshot()
        XCTAssertEqual(downloads.startedRequestIDs, [request.id])

        let lease = cache.fileLease(for: cached)
        let shifted = try XCTUnwrap(PlayerDownloadableMediaWindow(
            browsing: [], decodeCount: 0, retaining: [next], decodeVariant: .full
        ))
        cache.prepareWindow(shifted, ownerId: owner)
        XCTAssertEqual(cache.protectedDiskPathsForTesting(), cachedPaths.union(nextPaths))
        lease.release()
        try await waitForControlledEvent("Cached thumbnail lease release") {
            await cache.waitForFileLeaseCountForTesting(for: cached, expectedCount: 0)
        }
        XCTAssertEqual(cache.protectedDiskPathsForTesting(), nextPaths)
        cache.clearActiveWindow(ownerId: owner)
        XCTAssertTrue(cache.protectedDiskPathsForTesting().isEmpty)
    }
}
#endif
