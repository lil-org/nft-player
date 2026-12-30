#if DEBUG
import Foundation
import UIKit
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest
@testable import nft_player_ios

nonisolated private final class DecodedImageAvailabilityRecorder:
    @unchecked Sendable {
    private let lock = NSLock()
    private var recordedValues = [
        DownloadableMediaCacheDecodedImageAvailability
    ]()

    var values: [DownloadableMediaCacheDecodedImageAvailability] {
        lock.withLock { recordedValues }
    }

    func record(_ value: DownloadableMediaCacheDecodedImageAvailability) {
        lock.withLock { recordedValues.append(value) }
    }
}

@MainActor
extension DownloadableMediaCacheTests {
    func testAsyncImageReturnsSynchronousMemoryHit() async {
        let descriptor = makeDescriptor(name: "async-memory-hit")
        let image = makeImage(.cyan)
        let cache = DownloadableMediaCache.shared
        cache.installDecodedImageForTesting(image, for: descriptor)
        defer {
            cache.removeDecodedImageForTesting(for: descriptor)
        }

        let loadedImage = await cache.image(for: descriptor)

        XCTAssertTrue(loadedImage === image)
    }

    func testDecodedImageAvailabilityOnlyPublishesAcceptedInsertions()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let recorder = DecodedImageAvailabilityRecorder()
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheDecodedImageDidBecomeAvailable,
            object: nil,
            queue: nil
        ) { notification in
            guard let availability = notification.object
                as? DownloadableMediaCacheDecodedImageAvailability else {
                return
            }
            recorder.record(availability)
        }
        defer {
            fixture.notificationCenter.removeObserver(observer)
            fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
        }
        let rejectedDescriptor = makeDescriptor(
            name: "rejected-decoded-notification"
        )
        let acceptedDescriptor = makeDescriptor(
            name: "accepted-decoded-notification"
        )
        let expected = DownloadableMediaCacheDecodedImageAvailability(
            collectionId: acceptedDescriptor.collectionId,
            tokenIndex: acceptedDescriptor.tokenIndex
        )

        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(false)
        fixture.cache.installMemoryCachedImageForTesting(
            makeImage(.red),
            for: rejectedDescriptor
        )
        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
        fixture.cache.installMemoryCachedImageForTesting(
            makeImage(.green),
            for: acceptedDescriptor
        )
        try await waitForControlledEvent("decoded image availability") {
            while !recorder.values.contains(expected) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertEqual(recorder.values, [expected])
    }

    func testImageDecoderDownsamplesPortraitByDisplayedPixelWidth()
        async throws {
        let rootURL = try makeMediaCacheTestDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("portrait.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sourceImage = UIGraphicsImageRenderer(
            size: CGSize(width: 1_000, height: 3_000),
            format: format
        ).image { context in
            UIColor.magenta.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1_000, height: 3_000))
        }
        try XCTUnwrap(sourceImage.pngData()).write(to: fileURL)

        let transfer = await DownloadableMediaImageDecoder().decode(
            at: fileURL,
            variant: .downsampled(maxPixelWidth: 320),
            generation: DownloadableMediaImageDecodeGeneration()
        )
        let image = try XCTUnwrap(transfer?.image)

        XCTAssertEqual(image.cgImage?.width, 320)
        XCTAssertEqual(image.cgImage?.height ?? 0, 960, accuracy: 1)
        XCTAssertEqual(
            transfer?.variant,
            .downsampled(maxPixelWidth: 320)
        )
    }

    func testImageDecoderNeverUpsamplesSmallSources() async throws {
        let rootURL = try makeMediaCacheTestDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("small.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sourceImage = UIGraphicsImageRenderer(
            size: CGSize(width: 100, height: 300),
            format: format
        ).image { context in
            UIColor.cyan.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 300))
        }
        try XCTUnwrap(sourceImage.pngData()).write(to: fileURL)

        let transfer = await DownloadableMediaImageDecoder().decode(
            at: fileURL,
            variant: .downsampled(maxPixelWidth: 320),
            generation: DownloadableMediaImageDecodeGeneration()
        )
        let image = try XCTUnwrap(transfer?.image)

        XCTAssertEqual(image.cgImage?.width, 100)
        XCTAssertEqual(image.cgImage?.height, 300)
        XCTAssertEqual(transfer?.variant, .full)
    }

    func testImageDecoderFallsBackToFullDecodeWhenThumbnailFails() throws {
        let rootURL = try makeMediaCacheTestDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("fallback.png")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sourceImage = UIGraphicsImageRenderer(
            size: CGSize(width: 640, height: 960),
            format: format
        ).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 960))
        }
        try XCTUnwrap(sourceImage.pngData()).write(to: fileURL)

        let entry = DownloadableMediaImageDecoder
            .decodeDownsampledImageWithFailedThumbnailForTesting(
                at: fileURL,
                maxPixelWidth: 160
            )

        XCTAssertEqual(entry?.image.cgImage?.width, 640)
        XCTAssertEqual(entry?.image.cgImage?.height, 960)
        XCTAssertEqual(entry?.variant, .full)
    }

    func testDecodedImageVariantsKeepFullResolutionIndependent() {
        let descriptor = makeDescriptor(name: "decode-variants")
        let denseImage = makeImage(.purple)
        let fullImage = makeImage(.yellow)
        let cache = DownloadableMediaCache.shared
        defer { cache.resetDecodedImagesForTesting() }

        cache.installDecodedImageForTesting(
            denseImage,
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 320)
        )

        XCTAssertNil(cache.cachedDecodedImage(for: descriptor, variant: .full))
        XCTAssertTrue(cache.cachedDecodedImage(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 320)
        ) === denseImage)
        let denseEntry = cache.cachedDecodedImageEntry(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 140)
        )
        XCTAssertTrue(denseEntry?.image === denseImage)
        XCTAssertEqual(
            denseEntry?.variant,
            .downsampled(maxPixelWidth: 320)
        )

        cache.installDecodedImageForTesting(fullImage, for: descriptor)

        XCTAssertTrue(cache.cachedDecodedImage(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 320)
        ) === denseImage)
        XCTAssertTrue(cache.cachedDecodedImage(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 640)
        ) === fullImage)
        let fullFallbackEntry = cache.cachedDecodedImageEntry(
            for: descriptor,
            variant: .downsampled(maxPixelWidth: 640)
        )
        XCTAssertTrue(fullFallbackEntry?.image === fullImage)
        XCTAssertEqual(fullFallbackEntry?.variant, .full)
    }

    func testAnyCachedDecodedImageUsesSmallestVariantAndSkipsStaleMetadata() {
        let descriptor = makeDescriptor(name: "any-decode-variant")
        let smallVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 140
        )
        let largeVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 260
        )
        let smallImage = makeImage(.purple)
        let largeImage = makeImage(.cyan)
        let fullImage = makeImage(.yellow)
        let cache = DownloadableMediaCache.shared
        defer { cache.resetDecodedImagesForTesting() }

        cache.installDecodedImageForTesting(
            fullImage,
            for: descriptor,
            variant: .full
        )
        cache.installDecodedImageForTesting(
            largeImage,
            for: descriptor,
            variant: largeVariant
        )
        cache.installDecodedImageForTesting(
            smallImage,
            for: descriptor,
            variant: smallVariant
        )

        let smallestEntry = cache.anyCachedDecodedImageEntry(for: descriptor)
        XCTAssertTrue(smallestEntry?.image === smallImage)
        XCTAssertEqual(smallestEntry?.variant, smallVariant)

        cache.removeDecodedImageForTesting(
            for: descriptor,
            variant: smallVariant
        )
        let nextEntry = cache.anyCachedDecodedImageEntry(for: descriptor)
        XCTAssertTrue(nextEntry?.image === largeImage)
        XCTAssertEqual(nextEntry?.variant, largeVariant)

        cache.removeDecodedImageForTesting(
            for: descriptor,
            variant: largeVariant
        )
        let fullEntry = cache.anyCachedDecodedImageEntry(for: descriptor)
        XCTAssertTrue(fullEntry?.image === fullImage)
        XCTAssertEqual(fullEntry?.variant, .full)
    }

    func testGridFallbackPrefersSmallestResidentGridImageWhenPreviewWasCachedFirst() {
        let cache = DownloadableMediaMemoryCache()
        let narrow = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 160)
        let wide = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 320)
        let preview = makeImage(.green, size: CGSize(width: 480, height: 120))
        let large = makeImage(.blue, size: CGSize(width: 320, height: 80))
        let small = makeImage(.red, size: CGSize(width: 160, height: 40))
        cache.insert(preview, forKey: "key", collectionId: "pictures", variant: .playbackPreview)
        cache.insert(large, forKey: "key", collectionId: "pictures", variant: wide)
        cache.insert(small, forKey: "key", collectionId: "pictures", variant: narrow)

        XCTAssertTrue(cache.lookup(forKey: "key", variant: nil)?.entry.image === small)
        XCTAssertTrue(cache.sharpestLookup(forKey: "key")?.entry.image === preview)
        cache.removeImageForTesting(forKey: "key", variant: narrow)
        XCTAssertTrue(cache.lookup(forKey: "key", variant: nil)?.entry.image === large)
        cache.removeImageForTesting(forKey: "key", variant: wide)
        XCTAssertTrue(cache.lookup(forKey: "key", variant: nil)?.entry.image === preview)
        XCTAssertNil(cache.lookup(forKey: "key", variant: narrow))
        cache.removeImageForTesting(forKey: "key", variant: .playbackPreview)
        XCTAssertNil(cache.lookup(forKey: "key", variant: nil))
        XCTAssertEqual(cache.metadataCountsForTesting.count, 0)
    }

    func testSharpestCachedImageUsesPixelWidthAcrossGridAndPreviewVariants() throws {
        let cache = try makeControlledCacheFixture().cache
        let descriptor = makeDescriptor(name: "playback-widths")
        let narrow = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 320)
        let wide = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 640)
        let small = makeImage(.red, size: CGSize(width: 320, height: 80))
        let pixels = try XCTUnwrap(makeImage(.blue, size: CGSize(width: 640, height: 160)).cgImage)
        let sharp = UIImage(cgImage: pixels, scale: 3, orientation: .up)
        let preview = makeImage(.green, size: CGSize(width: 480, height: 120))

        cache.installMemoryCachedImageForTesting(small, for: descriptor, variant: narrow)
        cache.installMemoryCachedImageForTesting(sharp, for: descriptor, variant: wide)
        cache.installMemoryCachedImageForTesting(preview, for: descriptor, variant: .playbackPreview)
        let best = try XCTUnwrap(cache.sharpestCachedDecodedImageEntry(for: descriptor))
        XCTAssertTrue(best.image === sharp)
        XCTAssertEqual(best.variant, wide)
        XCTAssertTrue(cache.anyCachedDecodedImageEntry(for: descriptor)?.image === small)

        cache.removeMemoryCachedImageForTesting(for: descriptor, variant: wide)
        XCTAssertTrue(cache.sharpestCachedDecodedImageEntry(for: descriptor)?.image === preview)
        cache.removeMemoryCachedImageForTesting(for: descriptor, variant: .playbackPreview)
        XCTAssertTrue(cache.sharpestCachedDecodedImageEntry(for: descriptor)?.image === small)
        cache.removeMemoryCachedImageForTesting(for: descriptor, variant: narrow)
        XCTAssertNil(cache.sharpestCachedDecodedImageEntry(for: descriptor))
    }

    func testSharpestLookupPrefersFullAndPreservesDiskAccessOnFallback() throws {
        let cache = DownloadableMediaMemoryCache()
        let grid = makeImage(.cyan, size: CGSize(width: 320, height: 80))
        let full = makeImage(.orange)
        cache.insert(grid, forKey: "key", collectionId: "pictures", variant: .downsampled(maxPixelWidth: 320))
        cache.installInjectedImage(full, forKey: "key", collectionId: "pictures", variant: .full)
        let original = try XCTUnwrap(cache.sharpestLookup(forKey: "key"))
        XCTAssertTrue(original.entry.image === full)
        XCTAssertFalse(original.recordsDiskAccess)

        cache.removeInjectedImage(forKey: "key", variant: .full)
        let fallback = try XCTUnwrap(cache.sharpestLookup(forKey: "key"))
        XCTAssertTrue(fallback.entry.image === grid)
        XCTAssertTrue(fallback.recordsDiskAccess)
        XCTAssertEqual(cache.metadataCountsForTesting.count, 1)
    }

    func testRunningDecodeCachesAfterDemandMovesToFileOnlyWindow()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "running-decode-file-window")
        let ownerID = UUID()
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        let recorder = DecodedImageAvailabilityRecorder()
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheDecodedImageDidBecomeAvailable,
            object: nil,
            queue: nil
        ) { notification in
            guard let availability = notification.object
                as? DownloadableMediaCacheDecodedImageAvailability else {
                return
            }
            recorder.record(availability)
        }
        defer {
            fixture.notificationCenter.removeObserver(observer)
            fixture.cache.clearActiveWindow(ownerId: ownerID)
        }

        let imageTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("running file-window decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil,
                includesCurrentInDecodedDescriptors: false
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("file-only window switch") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }

        imageTask.cancel()
        let cancelledImage = try await waitForControlledTaskValue(
            imageTask,
            event: "cancelled running decode demand"
        )
        try await waitForControlledEvent("running decode demand removal") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }
        XCTAssertNil(cancelledImage)
        XCTAssertTrue(fixture.cache.hasActiveImageDecodeForTesting(
            for: descriptor
        ))

        let decodedImage = makeImage(.cyan)
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: decodedImage)
        )
        XCTAssertTrue(didComplete)
        let expectedAvailability = DownloadableMediaCacheDecodedImageAvailability(
            collectionId: descriptor.collectionId,
            tokenIndex: descriptor.tokenIndex
        )
        try await waitForControlledEvent("file-window decoded availability") {
            while !recorder.values.contains(expectedAvailability) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertTrue(
            fixture.cache.cachedDecodedImage(for: descriptor) === decodedImage
        )
        XCTAssertEqual(recorder.values, [expectedAvailability])
    }

    func testPromotingRunningPreviewWaitsForItsResultBeforeDecodingSameFile() async throws {
        let prefetch = ControlledDownloadableMediaImageDecoder()
        let fixture = try makeControlledCacheFixture(prefetchDecoder: prefetch)
        let item = makeDescriptor(name: "upgrade-in-place")
        let location = fixture.layout.location(for: item)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let previewTask = Task {
            await fixture.cache.imageEntry(for: item, policy: .preservingPrefetch, variant: .playbackPreview)
        }
        defer { previewTask.cancel() }
        try await waitForControlledEvent("preview starts") { await prefetch.waitForStartedDecodeCount(1) }
        var latePreview: DownloadableMediaImageEntry?
        let fullTask = Task { await fixture.cache.imageEntry(for: item) { latePreview = $0 } }
        defer { fullTask.cancel() }
        try await waitForControlledEvent("full image requested") {
            try await fixture.cache.waitForImageDemandCountForTesting(for: item, expectedCount: 2)
        }
        XCTAssertEqual(fixture.cache.instrumentationCountsForTesting().imageDecodes, 1)
        let preview = makeImage(.cyan)
        let completed = await prefetch.completeNext(with: .init(image: preview))
        XCTAssertTrue(completed)
        let provisional = try await waitForControlledTaskValue(previewTask, event: "preview delivered")
        XCTAssertTrue(provisional?.image === preview)
        XCTAssertEqual(provisional?.variant, .playbackPreview)
        XCTAssertTrue(latePreview?.image === preview)
        try await waitForControlledEvent("foreground upgrade") { await fixture.decoder.waitForStartedDecodeCount(1) }
        XCTAssertNil(fixture.cache.cachedDecodedImage(for: item))
        let full = makeImage(.blue)
        let upgraded = await fixture.decoder.completeNext(with: .init(image: full))
        XCTAssertTrue(upgraded)
        let delivered = try await waitForControlledTaskValue(fullTask, event: "full image delivered")
        XCTAssertTrue(delivered?.image === full)
        XCTAssertTrue(fixture.cache.cachedDecodedImage(for: item, variant: .playbackPreview) === full)
    }
}
#endif
