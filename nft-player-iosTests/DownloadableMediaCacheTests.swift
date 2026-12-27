import Foundation
import os
import PlayerMedia
import UIKit
import XCTest
@testable import nft_player_ios

nonisolated final class DownloadableMediaCacheTests: XCTestCase {}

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

#if DEBUG
    func testWindowDiscoveryPublishesOnlyNewFilesInOneBatch() async throws {
        let fixture = try makeControlledCacheFixture()
        let collection = "window-discovery"
        let items = (0..<3).map {
            makeDescriptor(name: "image-\($0)", collectionId: collection, tokenIndex: $0)
        }
        let locations = items.map { fixture.layout.location(for: $0) }
        try FileManager.default.createDirectory(at: locations[0].collectionDirectoryURL, withIntermediateDirectories: true)
        for location in locations { try Data([1]).write(to: location.mediaURL) }
        let known = await fixture.cache.existingFileURL(for: items[0])
        XCTAssertEqual(known, locations[0].mediaURL)

        let received = expectation(description: "Window discovery")
        let arrivals = OSAllocatedUnfairLock(initialState: [[String: DownloadableMediaAvailabilityPublisher.Scope]]())
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: nil
        ) { notification in
            guard notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable,
                  let info = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope] else { return }
            arrivals.withLock { $0.append(info) }
            received.fulfill()
        }
        defer { fixture.notificationCenter.removeObserver(observer) }
        fixture.cache.prepareWindow(PlayerDownloadableMediaWindow(
            currentDescriptor: items[0], descriptors: items, decodedDescriptors: [],
            adjacentDescriptor: items[1], includesCurrentInDecodedDescriptors: false
        ), ownerId: UUID())
        await fulfillment(of: [received], timeout: 2)

        let events = arrivals.withLock { $0 }
        XCTAssertEqual(events.count, 1)
        let change = Notification(
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: DownloadableMediaCacheFileAvailabilityChange.becameAvailable,
            userInfo: try XCTUnwrap(events.first)
        )
        XCTAssertEqual(fixture.cache.fileAvailabilityTokenIndices(change, inCollection: collection), [1, 2])
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affectsCollection: "other"))
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affects: items[0]))
        XCTAssertTrue(fixture.cache.fileAvailabilityChange(change, affects: items[1]))
        XCTAssertTrue(fixture.cache.fileAvailabilityChange(change, affects: items[2]))
        let otherVariant = makeDescriptor(name: "preview-1", collectionId: collection, tokenIndex: 1)
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affects: otherVariant))
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affects: items[0], or: otherVariant))
        XCTAssertTrue(fixture.cache.fileAvailabilityChange(change, affects: items[0], or: items[1]))
    }

    func testFileAvailabilityTokenIndexRoutesPublishedArrivalsAndRemovals()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let publisher = DownloadableMediaAvailabilityPublisher(
            layout: fixture.layout,
            notificationCenter: fixture.notificationCenter
        )
        let collectionID = "file-availability-routing"
        for tokenIndex in [0, 42, 1_234_567] {
            let descriptor = makeDescriptor(
                name: "token-with-hyphens",
                collectionId: collectionID,
                tokenIndex: tokenIndex
            )
            for change in [
                DownloadableMediaCacheFileAvailabilityChange.becameAvailable,
                .becameUnavailable,
            ] {
                let received = DownloadableMediaAsyncRequest<[Int?]>()
                let cache = fixture.cache
                let observer = fixture.notificationCenter.addObserver(
                    forName: .downloadableMediaCacheFileAvailabilityDidChange,
                    object: nil,
                    queue: nil
                ) { notification in
                    let name = notification.name
                    let change = notification.object
                        as? DownloadableMediaCacheFileAvailabilityChange
                    let userInfo = notification.userInfo
                        as? [String: DownloadableMediaAvailabilityPublisher.Scope]
                    MainActor.assumeIsolated {
                        let notification = Notification(
                            name: name,
                            object: change,
                            userInfo: userInfo
                        )
                        received.finish([
                            cache.fileAvailabilityTokenIndex(
                                notification,
                                inCollection: collectionID
                            ),
                            cache.fileAvailabilityTokenIndex(
                                notification,
                                inCollection: "another-collection"
                            ),
                        ])
                    }
                }
                defer {
                    fixture.notificationCenter.removeObserver(observer)
                }

                publisher.post(
                    change,
                    scope: .file(fixture.layout.location(
                        for: descriptor
                    ).mediaURL)
                )
                let indices = try await waitForControlledEvent(
                    "file availability routing"
                ) {
                    await received.wait()
                }

                XCTAssertEqual(indices, [tokenIndex, nil])
            }
        }
    }

    func testFileAvailabilityTokenIndexLeavesBroadAndMalformedScopesUntargeted()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let publisher = DownloadableMediaAvailabilityPublisher(
            layout: fixture.layout,
            notificationCenter: fixture.notificationCenter
        )
        let collectionID = "file-availability-routing"
        let directoryURL = fixture.layout.collectionDirectory(
            collectionId: collectionID
        )
        let scopes: [DownloadableMediaAvailabilityPublisher.Scope?] = [
            .all,
            .collection(directoryURL),
            .file(directoryURL.appendingPathComponent("no-index.webp")),
            .file(directoryURL.appendingPathComponent("000042.webp")),
            .file(directoryURL.appendingPathComponent("000042-")),
            .file(directoryURL.appendingPathComponent("-000042-token.webp")),
            .file(directoryURL.appendingPathComponent("+000042-token.webp")),
            .file(directoryURL.appendingPathComponent(
                "999999999999999999999999999999-token.webp"
            )),
            nil,
        ]
        for scope in scopes {
            let received = DownloadableMediaAsyncRequest<Int?>()
            let cache = fixture.cache
            let observer = fixture.notificationCenter.addObserver(
                forName: .downloadableMediaCacheFileAvailabilityDidChange,
                object: nil,
                queue: nil
            ) { notification in
                let name = notification.name
                let change = notification.object
                    as? DownloadableMediaCacheFileAvailabilityChange
                let userInfo = notification.userInfo
                    as? [String: DownloadableMediaAvailabilityPublisher.Scope]
                MainActor.assumeIsolated {
                    let notification = Notification(
                        name: name,
                        object: change,
                        userInfo: userInfo
                    )
                    received.finish(cache.fileAvailabilityTokenIndex(
                        notification,
                        inCollection: collectionID
                    ))
                }
            }
            defer {
                fixture.notificationCenter.removeObserver(observer)
            }

            if let scope {
                publisher.post(.becameAvailable, scope: scope)
            } else {
                fixture.notificationCenter.post(
                    name: .downloadableMediaCacheFileAvailabilityDidChange,
                    object: DownloadableMediaCacheFileAvailabilityChange
                        .becameAvailable
                )
            }
            let tokenIndex = try await waitForControlledEvent(
                "broad file availability routing"
            ) {
                await received.wait()
            }

            XCTAssertNil(tokenIndex)
        }
    }

    func testPendingDownloadsDeduplicateAndPromoteForegroundRequests() {
        let layout = DownloadableMediaCacheLayout.live
        let first = makeDescriptor(name: "pending-first")
        let second = makeDescriptor(name: "pending-second")
        let promoted = CollectionCatalogDownloadableMediaDescriptor(
            collectionId: second.collectionId,
            tokenId: second.tokenId,
            tokenIndex: second.tokenIndex,
            media: second.media,
            purpose: .primary
        )
        let firstKey = layout.cacheKey(for: first)
        let secondKey = layout.cacheKey(for: second)
        var queue = DownloadableMediaPendingQueue()

        XCTAssertEqual(layout.cacheKey(for: promoted), secondKey)
        XCTAssertTrue(queue.enqueue(first, forKey: firstKey, at: .back))
        XCTAssertTrue(queue.enqueue(second, forKey: secondKey, at: .back))
        XCTAssertFalse(queue.enqueue(promoted, forKey: secondKey, at: .back))
        XCTAssertEqual(queue.entries.map(\.descriptor), [first, second])

        XCTAssertFalse(queue.enqueue(promoted, forKey: secondKey, at: .front))
        XCTAssertEqual(queue.entries.map(\.descriptor), [promoted, first])
        XCTAssertTrue(queue.contains(firstKey))
        XCTAssertTrue(queue.contains(secondKey))
    }

    func testPendingDownloadsKeepDistinctSourcesForTheSameToken() {
        let layout = DownloadableMediaCacheLayout.live
        let original = makeDescriptor(name: "pending-original")
        let replacement = CollectionCatalogDownloadableMediaDescriptor(
            collectionId: original.collectionId,
            tokenId: original.tokenId,
            tokenIndex: original.tokenIndex,
            media: .staticImage(
                url: URL(string: "https://example.com/replacement.webp")!,
                fileExtension: original.fileExtension
            ),
            purpose: original.purpose
        )
        let originalKey = layout.cacheKey(for: original)
        let replacementKey = layout.cacheKey(for: replacement)
        var queue = DownloadableMediaPendingQueue()

        XCTAssertNotEqual(originalKey, replacementKey)
        XCTAssertTrue(queue.enqueue(original, forKey: originalKey, at: .back))
        XCTAssertTrue(queue.enqueue(replacement, forKey: replacementKey, at: .front))
        XCTAssertEqual(queue.entries.map(\.descriptor), [replacement, original])
        XCTAssertTrue(queue.contains(originalKey))
        XCTAssertTrue(queue.contains(replacementKey))
    }

    func testPendingDownloadReorderingPreservesPriorityAndRemainingOrder() {
        let keys = ["tail-a", "demand-b", "near", "demand-a", "tail-b"]
        var queue = DownloadableMediaPendingQueue()
        for key in keys {
            queue.enqueue(makeDescriptor(name: key), forKey: key, at: .back)
        }

        queue.reorder(
            priorityKeys: ["demand-a", "demand-b", "unknown-priority"],
            preferredKeys: ["near", "near", "demand-a", "unknown-preference"]
        )

        XCTAssertEqual(
            queue.entries.map(\.key),
            ["demand-b", "demand-a", "near", "tail-a", "tail-b"]
        )
        XCTAssertTrue(keys.allSatisfy { queue.contains($0) })
        XCTAssertFalse(queue.contains("unknown-priority"))
        XCTAssertFalse(queue.contains("unknown-preference"))
    }

    func testPendingDownloadRemovalPreservesSurvivorsAndAllowsReenqueue() {
        let keys = ["first", "second", "third", "fourth"]
        var queue = DownloadableMediaPendingQueue()
        for key in keys {
            queue.enqueue(makeDescriptor(name: key), forKey: key, at: .back)
        }

        let removed = queue.removeAll { ["first", "third"].contains($0.key) }
        XCTAssertEqual(removed.map(\.key), ["first", "third"])
        XCTAssertEqual(queue.entries.map(\.key), ["second", "fourth"])
        XCTAssertFalse(queue.contains("first"))
        XCTAssertFalse(queue.contains("third"))
        XCTAssertEqual(queue.remove(forKey: "second")?.key, "second")
        XCTAssertNil(queue.remove(forKey: "second"))
        XCTAssertFalse(queue.contains("second"))
        XCTAssertEqual(queue.entries.map(\.key), ["fourth"])

        let first = makeDescriptor(name: "requeued-first")
        XCTAssertTrue(queue.enqueue(first, forKey: "first", at: .back))
        XCTAssertEqual(queue.entries.map(\.key), ["fourth", "first"])
        XCTAssertTrue(queue.contains("first"))
    }

    private func drain(_ queue: DownloadableMediaDecodeQueue) -> [String] {
        var queue = queue
        var result = [String]()
        while let next = queue.popNext(
            foregroundKey: nil, runningPrefetchKey: nil, hasForegroundDemand: { _ in false }
        ) {
            result.append(next.key)
        }
        return result
    }

    func testPendingDecodePriorityBucketsPreserveOrderAndDeduplicate() {
        var queue = DownloadableMediaDecodeQueue()
        for key in ["tail", "foreground", "demand-b", "near", "demand-a", "demand-b"] {
            queue.enqueue(key, hasDemand: key.hasPrefix("demand"))
        }
        queue.prioritize(["near", "foreground", "tail", "near"])
        queue.promote("foreground")
        XCTAssertEqual(drain(queue), ["demand-b", "demand-a", "foreground", "near", "tail"])
    }

    func testAddingAndRemovingImageDemandReordersPendingDecode() {
        var queue = DownloadableMediaDecodeQueue()
        for key in ["demanded", "foreground", "near", "tail"] {
            queue.enqueue(key, hasDemand: false)
        }
        queue.prioritize(["near", "demanded"])
        queue.promote("foreground")
        XCTAssertEqual(drain(queue), ["foreground", "near", "demanded", "tail"])
        queue.enqueue("demanded", hasDemand: true)
        XCTAssertEqual(drain(queue), ["demanded", "foreground", "near", "tail"])
        queue.enqueue("demanded", hasDemand: false)
        queue.promote("foreground")
        XCTAssertEqual(drain(queue), ["foreground", "demanded", "near", "tail"])
    }

    func testDecodeQueueRechecksForegroundDemandAndSkipsRunningFile() {
        var queue = DownloadableMediaDecodeQueue()
        for key in ["first", "second", "third", "fourth"] {
            queue.enqueue(key, hasDemand: true)
        }
        let next = queue.popNext(foregroundKey: "fourth", runningPrefetchKey: "second") {
            $0 == "second" || $0 == "third"
        }
        XCTAssertEqual(next?.key, "third")
        XCTAssertEqual(next?.isForeground, true)
        XCTAssertNil(queue.popNext(foregroundKey: nil, runningPrefetchKey: "second") { $0 == "second" })
        queue.foregroundDemandAdded(forKey: "first")
        XCTAssertEqual(queue.popNext(foregroundKey: "second", runningPrefetchKey: nil) {
            $0 == "first"
        }?.key, "first")
        XCTAssertEqual(queue.popNext(foregroundKey: "second", runningPrefetchKey: nil) {
            $0 == "fourth"
        }?.key, "second")
        XCTAssertEqual(drain(queue), ["fourth"])
    }

    func testDecodeQueueChecksEachWaitingKeyOnceWhileDrainingStableDemand() {
        var queue = DownloadableMediaDecodeQueue()
        let keys = (0..<512).map(String.init)
        for key in keys { queue.enqueue(key, hasDemand: true) }
        var checks = 0
        for key in keys {
            let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: nil) { _ in
                checks += 1
                return false
            }
            XCTAssertEqual(next?.key, key)
            XCTAssertEqual(next?.isForeground, false)
        }
        XCTAssertEqual(checks, keys.count)
        XCTAssertEqual(drain(queue), [])
    }

    func testRepeatedBackgroundDemandDoesNotRescanPendingDecodes() {
        var queue = DownloadableMediaDecodeQueue()
        let keys = (0..<512).map(String.init)
        for key in keys { queue.enqueue(key, hasDemand: false) }
        var checks = 0
        for _ in 0..<2 {
            for key in keys {
                queue.enqueue(key, hasDemand: true)
                let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: "busy") { _ in
                    checks += 1
                    return false
                }
                XCTAssertNil(next)
            }
            XCTAssertEqual(checks, keys.count)
        }
        XCTAssertEqual(drain(queue), keys)
        queue.foregroundDemandAdded(forKey: keys[0])
        let promoted = queue.popNext(foregroundKey: nil, runningPrefetchKey: "busy") { $0 == keys[0] }
        XCTAssertEqual(promoted?.key, keys[0])
        XCTAssertEqual(promoted?.isForeground, true)
    }

    func testBlockedReplacementDoesNotRescanWaitingDemand() {
        var queue = DownloadableMediaDecodeQueue()
        queue.enqueue("replacement", hasDemand: true)
        var checks = 0
        for index in 0..<128 {
            queue.enqueue(String(index), hasDemand: true)
            let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: "replacement") { key in
                checks += 1
                return key == "replacement"
            }
            XCTAssertNil(next)
        }
        XCTAssertEqual(checks, 128)
        let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: nil) { $0 == "replacement" }
        XCTAssertEqual(next?.key, "replacement")
        XCTAssertEqual(next?.isForeground, true)
    }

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
        let rootURL = try makeTemporaryDirectory()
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
        let rootURL = try makeTemporaryDirectory()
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
        let rootURL = try makeTemporaryDirectory()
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

    func testDistinctImageDemandChangesAdjustProtectionLinearly() {
        let cache = DownloadableMediaCache.shared
        let countsBefore = cache.instrumentationCountsForTesting()
        let descriptors = (0..<1_000).map { index in
            makeDescriptor(
                name: "protection-delta-\(index)"
            )
        }

        cache.exerciseImageDemandProtectionForTesting(descriptors)

        let countsAfter = cache.instrumentationCountsForTesting()
        XCTAssertEqual(
            countsAfter.protectionWindowUpdates,
            countsBefore.protectionWindowUpdates
        )
        XCTAssertEqual(
            countsAfter.protectionPathAdjustments
                - countsBefore.protectionPathAdjustments,
            4_000
        )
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
        let thumbnailCount = 512

        for index in 0..<thumbnailCount {
            XCTAssertTrue(cache.insert(
                thumbnail,
                forKey: "thumbnail-\(index)",
                collectionId: "collection"
            ))
        }
        XCTAssertTrue(cache.insert(
            media,
            forKey: "media",
            collectionId: "collection"
        ))

        for index in 0..<thumbnailCount {
            let key = "thumbnail-\(index)"
            XCTAssertTrue(cache.image(forKey: key) === thumbnail)
            XCTAssertTrue(cache.thumbnailImageForTesting(forKey: key) === thumbnail)
            XCTAssertNil(cache.mediaImageForTesting(forKey: key))
        }
        XCTAssertTrue(cache.mediaImageForTesting(forKey: "media") === media)
        XCTAssertNil(cache.thumbnailImageForTesting(forKey: "media"))
    }

    func testMemoryCacheReplacementMovesSameKeyBetweenPools() {
        let cache = DownloadableMediaMemoryCache()
        let thumbnail = makeImage(.cyan, size: CGSize(width: 64, height: 64))
        let media = makeImage(.purple, size: CGSize(width: 1024, height: 768))

        for image in [thumbnail, media, thumbnail] {
            XCTAssertTrue(cache.insert(
                image,
                forKey: "replacement",
                collectionId: "collection"
            ))
            XCTAssertTrue(cache.image(forKey: "replacement") === image)
            if image === thumbnail {
                XCTAssertTrue(
                    cache.thumbnailImageForTesting(forKey: "replacement") === image
                )
                XCTAssertNil(cache.mediaImageForTesting(forKey: "replacement"))
            } else {
                XCTAssertTrue(
                    cache.mediaImageForTesting(forKey: "replacement") === image
                )
                XCTAssertNil(cache.thumbnailImageForTesting(forKey: "replacement"))
            }
        }
    }

    func testMemoryCacheChoosesTheSmallestSufficientResidentVariant() throws {
        let cache = DownloadableMediaMemoryCache()
        let small = makeImage(.red)
        let medium = makeImage(.green)
        let large = makeImage(.blue)
        let full = makeImage(.yellow)
        let key = "variants"
        cache.insert(full, forKey: key, collectionId: "collection")
        cache.insert(large, forKey: key, collectionId: "collection", variant: .downsampled(maxPixelWidth: 480))
        cache.insert(small, forKey: key, collectionId: "collection", variant: .downsampled(maxPixelWidth: 0))
        cache.insert(medium, forKey: key, collectionId: "collection", variant: .downsampled(maxPixelWidth: 240))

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
        let key = "replacement"
        let variant = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 320)
        let injected = makeImage(.cyan)
        let replacement = makeImage(.magenta)
        cache.installInjectedImage(injected, forKey: key, collectionId: "collection", variant: variant)
        cache.insert(replacement, forKey: key, collectionId: "collection", variant: variant)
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
        cache.insert(
            retiredImage,
            forKey: "retired",
            collectionId: "collection"
        )
        cache.insert(
            retiredMedia,
            forKey: "retired-media",
            collectionId: "collection"
        )

        cache.clear()
        cache.insert(
            activeImage,
            forKey: "active",
            collectionId: "collection"
        )
        cache.insert(
            activeMedia,
            forKey: "active-media",
            collectionId: "collection"
        )
        let retirementRanOnMainThread = await cache.waitForRetirementForTesting()

        XCTAssertEqual(retirementRanOnMainThread, false)
        XCTAssertNil(cache.image(forKey: "retired"))
        XCTAssertNil(cache.image(forKey: "retired-media"))
        XCTAssertTrue(cache.image(forKey: "active") === activeImage)
        XCTAssertTrue(cache.image(forKey: "active-media") === activeMedia)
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
        let descriptor = CollectionCatalogDownloadableMediaDescriptor(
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

    func testClearingWindowDropsPendingVariantDuringRunningDecode()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "cleared-window-decode")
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
        try await waitForControlledEvent("cleared window decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        XCTAssertTrue(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: variant
        ))

        fixture.cache.clearActiveWindow(ownerId: ownerID)

        XCTAssertFalse(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: variant
        ))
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

    func testCachedFileOnlyWindowDoesNotLeaveForegroundDecodeWork() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "file-only-window")
        let ownerID = UUID()
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.cyan).pngData()).write(to: fileURL)
        defer { fixture.cache.clearActiveWindow(ownerId: ownerID) }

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
        try await waitForControlledEvent("file-only window work") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }

        XCTAssertFalse(fixture.cache.hasForegroundFileWorkForTesting(
            for: descriptor
        ))
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 0)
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

    func testDenseWindowPredecodeUsesDenseVariantAndReusesIt() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "dense-window")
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
        let window = PlayerDownloadableMediaWindow(
            currentDescriptor: descriptor,
            descriptors: [descriptor],
            decodedDescriptors: [descriptor],
            adjacentDescriptor: nil,
            decodeVariant: variant
        )
        defer { fixture.cache.clearActiveWindow(ownerId: ownerID) }

        fixture.cache.prepareWindow(window, ownerId: ownerID)
        try await waitForControlledEvent("dense decode start") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let variants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(variants, [variant])
        let didCompleteDecode = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.orange))
        )
        XCTAssertTrue(didCompleteDecode)
        try await waitForControlledEvent("dense image cache") {
            while await MainActor.run(body: {
                fixture.cache.cachedDecodedImage(
                    for: descriptor,
                    variant: variant
                ) == nil
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertNotNil(fixture.cache.cachedDecodedImage(
            for: descriptor,
            variant: variant
        ))
        XCTAssertNil(fixture.cache.cachedDecodedImage(for: descriptor))

        fixture.cache.prepareWindow(window, ownerId: ownerID)
        try await waitForControlledEvent("reused dense window work") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 1)
        XCTAssertFalse(fixture.cache.hasForegroundFileWorkForTesting(
            for: descriptor
        ))
    }

    func testDenseWindowRedownloadUsesCachedVariantWithoutAnotherDecode()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "dense-window-redownload")
        let ownerID = UUID()
        let variant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 320
        )
        defer { fixture.cache.clearActiveWindow(ownerId: ownerID) }

        let imageTask = Task { @MainActor in
            await fixture.cache.imageEntry(
                for: descriptor,
                variant: variant
            )
        }
        try await waitForControlledEvent("dense redownload start") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id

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
        try await waitForControlledEvent("dense redownload window") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }

        let cachedImage = makeImage(.purple)
        fixture.cache.installDecodedImageForTesting(
            cachedImage,
            for: descriptor,
            variant: variant
        )
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("dense".utf8)
        )
        let entry = try await waitForControlledTaskValue(
            imageTask,
            event: "cached dense redownload completion"
        )
        let decodeCount = await fixture.decoder.startedDecodeCount()

        XCTAssertTrue(didCompleteDownload)
        XCTAssertTrue(entry?.image === cachedImage)
        XCTAssertEqual(entry?.variant, variant)
        XCTAssertEqual(decodeCount, 0)
    }

    func testCooperativeWindowsDecodeDenseThenFullForSameFile() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(
            name: "cooperative-variants",
            collectionId: "cooperative-variant-window",
            tokenIndex: 0
        )
        let denseOwnerID = UUID()
        let fullOwnerID = UUID()
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 260
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        defer {
            fixture.cache.clearActiveWindow(ownerId: denseOwnerID)
            fixture.cache.clearActiveWindow(ownerId: fullOwnerID)
        }

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: denseVariant
            ),
            ownerId: denseOwnerID,
            ownership: .cooperative(.macCollectionBrowser)
        )
        try await waitForControlledEvent("dense cooperative decode start") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: .full
            ),
            ownerId: fullOwnerID,
            ownership: .cooperative(.macPlayerPager)
        )
        try await waitForControlledEvent("full cooperative window work") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }
        XCTAssertTrue(fixture.cache.hasForegroundWorkForTesting(
            for: descriptor
        ))
        let didCompleteDense = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.orange))
        )
        XCTAssertTrue(didCompleteDense)
        try await waitForControlledEvent("full cooperative decode start") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }
        XCTAssertTrue(fixture.cache.hasForegroundWorkForTesting(
            for: descriptor
        ))

        let variants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(variants, [denseVariant, .full])
        let didCompleteFull = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.blue))
        )
        XCTAssertTrue(didCompleteFull)
        try await waitForControlledEvent("full image cache") {
            while await MainActor.run(body: {
                fixture.cache.cachedDecodedImage(for: descriptor) == nil
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertNotNil(fixture.cache.cachedDecodedImage(
            for: descriptor,
            variant: denseVariant
        ))
        XCTAssertNotNil(fixture.cache.cachedDecodedImage(for: descriptor))
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(
            for: descriptor
        ))
        XCTAssertFalse(fixture.cache.hasForegroundFileWorkForTesting(
            for: descriptor
        ))
    }

    func testForegroundDecodeCanFinishWhileAnotherPreviewIsRunning() async throws {
        let prefetch = ControlledDownloadableMediaImageDecoder()
        let fixture = try makeControlledCacheFixture(prefetchDecoder: prefetch)
        let items = (0..<4).map { makeDescriptor(name: "item-\($0)", collectionId: "overlap", tokenIndex: $0) }
        let builder = PlayerMediaWindowBuilder { _, index in items[index] }
        let window = try XCTUnwrap(builder.makeWindow(
            context: PlayerTokenContext(collectionId: "overlap", tokenIndex: 0, tokenCount: items.count),
            direction: .forward, capacity: .standard
        ))
        for item in items {
            let location = fixture.layout.location(for: item)
            try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
            try Data([1]).write(to: location.mediaURL)
        }
        fixture.cache.installDecodedImageForTesting(makeImage(.blue), for: items[0])
        fixture.cache.prepareWindow(window, ownerId: UUID())
        try await waitForControlledEvent("blocked neighbor preview") {
            await prefetch.waitForStartedDecodeCount(1)
        }

        let selected = items[2]
        let task = Task { await fixture.cache.image(for: selected) }
        defer { task.cancel() }
        try await waitForControlledEvent("foreground overtakes the running preview") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let foregroundURLs = await fixture.decoder.startedDecodeFileURLs()
        let variants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(foregroundURLs, [fixture.layout.location(for: selected).mediaURL])
        XCTAssertEqual(variants, [.full])
        let full = makeImage(.purple)
        let completed = await fixture.decoder.completeNext(with: .init(image: full))
        XCTAssertTrue(completed)
        let delivered = try await waitForControlledTaskValue(task, event: "foreground image")
        XCTAssertTrue(delivered === full)
        let previews = await prefetch.startedDecodeVariants()
        XCTAssertEqual(previews, [.playbackPreview])
        XCTAssertTrue(fixture.cache.hasActiveImageDecodeForTesting(for: items[1]))

        let finishedPreview = await prefetch.completeNext(with: .init(image: makeImage(.green)))
        XCTAssertTrue(finishedPreview)
        try await waitForControlledEvent("remaining preview") {
            await prefetch.waitForStartedDecodeCount(2)
        }
        let previewURLs = await prefetch.startedDecodeFileURLs()
        XCTAssertEqual(previewURLs, [items[1], items[3]].map { fixture.layout.location(for: $0).mediaURL })
    }

    func testReplacingWindowDrainsOnlyRemainingDecodesInNewOrder() async throws {
        let fixture = try makeControlledCacheFixture()
        let owner = UUID()
        let items = (0..<7).map { makeDescriptor(name: "item-\($0)", collectionId: "replace", tokenIndex: $0) }
        let urls = items.map { fixture.layout.location(for: $0).mediaURL }
        try FileManager.default.createDirectory(at: urls[0].deletingLastPathComponent(), withIntermediateDirectories: true)
        for url in urls { try Data([1]).write(to: url) }

        func install(_ indices: [Int]) {
            let descriptors = indices.map { items[$0] }
            fixture.cache.prepareWindow(PlayerDownloadableMediaWindow(
                currentDescriptor: descriptors[0], descriptors: descriptors,
                decodedDescriptors: descriptors, adjacentDescriptor: nil
            ), ownerId: owner)
        }

        install([0, 1, 2, 3, 4, 5])
        try await waitForControlledEvent("initial foreground decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        XCTAssertTrue(fixture.cache.hasActiveImageDecodeForTesting(for: items[2]))
        XCTAssertTrue(fixture.cache.hasActiveImageDecodeForTesting(for: items[5]))

        install([4, 3, 6, 1, 0])
        try await waitForControlledEvent("replacement window ready") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }
        XCTAssertFalse(fixture.cache.hasActiveImageDecodeForTesting(for: items[2]))
        XCTAssertFalse(fixture.cache.hasActiveImageDecodeForTesting(for: items[5]))

        let order = [0, 4, 3, 6, 1]
        for count in 1...order.count {
            try await waitForControlledEvent("decode \(count)") {
                await fixture.decoder.waitForStartedDecodeCount(count)
            }
            let completed = await fixture.decoder.completeNext(with: .init(image: makeImage(.cyan)))
            XCTAssertTrue(completed)
        }
        try await waitForControlledEvent("replacement images cached") {
            while await MainActor.run(body: { fixture.cache.cachedDecodedImage(for: items[1]) == nil }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let started = await fixture.decoder.startedDecodeFileURLs()
        XCTAssertEqual(started, order.map { urls[$0] })
        XCTAssertTrue(order.allSatisfy { fixture.cache.cachedDecodedImage(for: items[$0]) != nil })
        XCTAssertNil(fixture.cache.cachedDecodedImage(for: items[2]))
        XCTAssertNil(fixture.cache.cachedDecodedImage(for: items[5]))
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

    func testPreviewCallbackCanCancelAndReplaceQueuedDecodeWithNewVariant() async throws {
        let fixture = try makeControlledCacheFixture()
        let current = makeDescriptor(name: "current", collectionId: "preview-reset", tokenIndex: 0)
        let next = makeDescriptor(name: "next", collectionId: "preview-reset", tokenIndex: 1)
        let items = [current, next]
        let urls = items.map { fixture.layout.location(for: $0).mediaURL }
        try FileManager.default.createDirectory(at: urls[0].deletingLastPathComponent(), withIntermediateDirectories: true)
        for url in urls { try Data([1]).write(to: url) }

        fixture.cache.prepareWindow(PlayerDownloadableMediaWindow(
            currentDescriptor: current, descriptors: items, decodedDescriptors: items,
            adjacentDescriptor: next, decodeVariant: .playbackPreview
        ), ownerId: UUID())
        try await waitForControlledEvent("preview in progress") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let replacement = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 260)
        let request = Task {
            await fixture.cache.imageEntry(for: current) { _ in
                fixture.cache.cancelAllDownloads()
                fixture.cache.prepareWindow(PlayerDownloadableMediaWindow(
                    currentDescriptor: next, descriptors: [next], decodedDescriptors: [next],
                    adjacentDescriptor: nil, decodeVariant: replacement
                ), ownerId: UUID())
            }
        }
        defer { request.cancel() }
        try await waitForControlledEvent("full image requested") {
            try await fixture.cache.waitForImageDemandCountForTesting(for: current, expectedCount: 1)
        }
        let finishedPreview = await fixture.decoder.completeNext(with: .init(image: makeImage(.cyan)))
        XCTAssertTrue(finishedPreview)
        let cancelled = try await waitForControlledTaskValue(request, event: "original request cancelled")
        XCTAssertNil(cancelled)
        try await waitForControlledEvent("replacement decode") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }
        let image = makeImage(.purple)
        let finishedReplacement = await fixture.decoder.completeNext(with: .init(image: image))
        XCTAssertTrue(finishedReplacement)
        try await waitForControlledEvent("replacement image cached") {
            while await MainActor.run(body: { fixture.cache.cachedDecodedImage(for: next, variant: replacement) == nil }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let started = await fixture.decoder.startedDecodeFileURLs()
        let variants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(started, urls)
        XCTAssertEqual(variants, [.playbackPreview, replacement])
        XCTAssertNil(fixture.cache.anyCachedDecodedImageEntry(for: current))
        XCTAssertTrue(fixture.cache.cachedDecodedImage(for: next, variant: replacement) === image)
    }

    func testClearingCacheDiscardsBothRunningDecodes() async throws {
        let prefetch = ControlledDownloadableMediaImageDecoder()
        let fixture = try makeControlledCacheFixture(prefetchDecoder: prefetch)
        let neighbor = makeDescriptor(name: "cancel-preview")
        let selected = makeDescriptor(name: "cancel-selected")
        for item in [neighbor, selected] {
            let location = fixture.layout.location(for: item)
            try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
            try Data([1]).write(to: location.mediaURL)
        }
        let preview = Task {
            await fixture.cache.image(for: neighbor, policy: .preservingPrefetch, variant: .playbackPreview)
        }
        try await waitForControlledEvent("preview starts") { await prefetch.waitForStartedDecodeCount(1) }
        let full = Task { await fixture.cache.image(for: selected) }
        try await waitForControlledEvent("foreground starts") { await fixture.decoder.waitForStartedDecodeCount(1) }
        fixture.cache.cancelAllDownloads()
        let first = try await waitForControlledTaskValue(preview, event: "preview cancelled")
        let second = try await waitForControlledTaskValue(full, event: "foreground cancelled")
        XCTAssertNil(first)
        XCTAssertNil(second)
        let stale = DownloadableMediaDecodedImageTransfer(image: makeImage(.orange))
        _ = await prefetch.completeNext(with: stale)
        _ = await fixture.decoder.completeNext(with: stale)
        try await waitForControlledEvent("both stale results dropped") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: neighbor)
                    || fixture.cache.hasActiveImageDecodeForTesting(for: selected)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertNil(fixture.cache.anyCachedDecodedImageEntry(for: neighbor))
        XCTAssertNil(fixture.cache.anyCachedDecodedImageEntry(for: selected))
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
    }

    func testFollowUpDemandDecodeRunsBeforeQueuedPrefetch() async throws {
        let fixture = try makeControlledCacheFixture()
        let collectionID = "follow-up-priority"
        let target = makeDescriptor(
            name: "follow-up-target",
            collectionId: collectionID,
            tokenIndex: 0
        )
        let prefetchDescriptors = (1...2).map { index in
            makeDescriptor(
                name: "follow-up-prefetch-\(index)",
                collectionId: collectionID,
                tokenIndex: index
            )
        }
        let descriptors = [target] + prefetchDescriptors
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 140
        )
        for descriptor in descriptors {
            let fileURL = fixture.cache.cachedFileURLForTesting(
                for: descriptor
            )
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        }
        let ownerID = UUID()
        defer { fixture.cache.clearActiveWindow(ownerId: ownerID) }

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: target,
                descriptors: descriptors,
                decodedDescriptors: descriptors,
                adjacentDescriptor: nil,
                decodeVariant: denseVariant
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("initial target decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(prefetchDescriptors.allSatisfy {
            fixture.cache.hasActiveImageDecodeForTesting(for: $0)
        })

        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: target, variant: .full)
        }
        defer { fullTask.cancel() }
        try await waitForControlledEvent("follow-up full demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: target,
                expectedCount: 1
            )
        }
        let didCompleteDense = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(
                image: makeImage(.purple)
            )
        )
        XCTAssertTrue(didCompleteDense)
        try await waitForControlledEvent("prioritized follow-up decode") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }

        let startedURLs = await fixture.decoder.startedDecodeFileURLs()
        XCTAssertEqual(
            Array(startedURLs.prefix(2)),
            [
                fixture.cache.cachedFileURLForTesting(for: target),
                fixture.cache.cachedFileURLForTesting(for: target),
            ]
        )
        let startedVariants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(Array(startedVariants.prefix(2)), [denseVariant, .full])

        let fullImage = makeImage(.cyan)
        let didCompleteFull = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: fullImage)
        )
        XCTAssertTrue(didCompleteFull)
        let entry = try await waitForControlledTaskValue(
            fullTask,
            event: "prioritized follow-up completion"
        )
        XCTAssertTrue(entry?.image === fullImage)
    }

    func testActualFullDecodeSatisfiesPendingFullWindow() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "actual-full-variant")
        let denseOwnerID = UUID()
        let fullOwnerID = UUID()
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 320
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        defer {
            fixture.cache.clearActiveWindow(ownerId: denseOwnerID)
            fixture.cache.clearActiveWindow(ownerId: fullOwnerID)
        }

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: denseVariant
            ),
            ownerId: denseOwnerID,
            ownership: .cooperative(.macCollectionBrowser)
        )
        try await waitForControlledEvent("small source decode start") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: .full
            ),
            ownerId: fullOwnerID,
            ownership: .cooperative(.macPlayerPager)
        )
        try await waitForControlledEvent("actual full window work") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }
        XCTAssertTrue(fixture.cache.hasForegroundWorkForTesting(
            for: descriptor
        ))
        let expectedImage = makeImage(.purple)
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(
                image: expectedImage,
                variant: .full
            )
        )
        XCTAssertTrue(didComplete)
        try await waitForControlledEvent("small source decode completion") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 1)
        XCTAssertTrue(fixture.cache.cachedDecodedImage(
            for: descriptor,
            variant: .full
        ) === expectedImage)
        let denseEntry = fixture.cache.cachedDecodedImageEntry(
            for: descriptor,
            variant: denseVariant
        )
        XCTAssertTrue(denseEntry?.image === expectedImage)
        XCTAssertEqual(denseEntry?.variant, .full)
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(
            for: descriptor
        ))
    }

    func testForegroundRequirementUsesLiveDemandOrderAndCancellation()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "live-foreground-requirement")
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 320
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        defer { fixture.cache.cancelAllDownloads() }

        let denseTask = Task { @MainActor in
            await fixture.cache.image(
                for: descriptor,
                variant: denseVariant
            )
        }
        try await waitForControlledEvent("dense foreground decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let fullTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor, variant: .full)
        }
        try await waitForControlledEvent("full foreground demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 2
            )
        }

        fixture.cache.prioritizeForegroundImageForTesting(
            descriptor,
            requiredDecodeVariant: .full
        )
        fixture.cache.prioritizeForegroundImageForTesting(
            descriptor,
            requiredDecodeVariant: denseVariant
        )
        let denseImage = makeImage(.purple)
        let didCompleteDense = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: denseImage)
        )
        XCTAssertTrue(didCompleteDense)
        let deliveredDenseImage = try await waitForControlledTaskValue(
            denseTask,
            event: "dense foreground completion"
        )
        XCTAssertTrue(deliveredDenseImage === denseImage)
        try await waitForControlledEvent("full foreground decode") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }
        XCTAssertTrue(fixture.cache.hasForegroundWorkForTesting(
            for: descriptor
        ))

        fullTask.cancel()
        _ = try await waitForControlledTaskValue(
            fullTask,
            event: "full demand cancellation"
        )
        try await waitForControlledEvent("foreground demand removal") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(
            for: descriptor
        ))
        await fixture.decoder.cancelAll()
    }

    func testLargerDenseDecodeCompletesSmallerDenseDemand() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "compatible-dense-demands")
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        let expectedImage = makeImage(.purple)

        let largeTask = Task { @MainActor in
            await fixture.cache.imageEntry(
                for: descriptor,
                variant: .downsampled(maxPixelWidth: 260)
            )
        }
        try await waitForControlledEvent("large dense demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 1
            )
        }
        let smallTask = Task { @MainActor in
            await fixture.cache.imageEntry(
                for: descriptor,
                variant: .downsampled(maxPixelWidth: 140)
            )
        }
        try await waitForControlledEvent("small dense demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 2
            )
        }
        try await waitForControlledEvent("compatible dense decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: expectedImage)
        )
        XCTAssertTrue(didComplete)

        let largeEntry = try await waitForControlledTaskValue(
            largeTask,
            event: "large dense completion"
        )
        let smallEntry = try await waitForControlledTaskValue(
            smallTask,
            event: "small dense completion"
        )
        XCTAssertTrue(largeEntry?.image === expectedImage)
        XCTAssertTrue(smallEntry?.image === expectedImage)
        XCTAssertEqual(
            largeEntry?.variant,
            .downsampled(maxPixelWidth: 260)
        )
        XCTAssertEqual(
            smallEntry?.variant,
            .downsampled(maxPixelWidth: 260)
        )
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 1)
    }

    func testOverlappingCachedFileRequestsStartStrongestLiveDecode()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "overlapping-variant-demands")
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 140
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)

        let denseTask = Task { @MainActor in
            await fixture.cache.imageEntry(
                for: descriptor,
                variant: denseVariant
            )
        }
        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: descriptor, variant: .full)
        }
        defer {
            denseTask.cancel()
            fullTask.cancel()
        }
        try await waitForControlledEvent("overlapping image demands") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 2
            )
        }
        try await waitForControlledEvent("strongest live decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }

        let startedVariants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(startedVariants, [.full])
        let image = makeImage(.purple)
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: image)
        )
        XCTAssertTrue(didComplete)
        let denseEntry = try await waitForControlledTaskValue(
            denseTask,
            event: "overlapping dense completion"
        )
        let fullEntry = try await waitForControlledTaskValue(
            fullTask,
            event: "overlapping full completion"
        )

        XCTAssertTrue(denseEntry?.image === image)
        XCTAssertTrue(fullEntry?.image === image)
        XCTAssertEqual(denseEntry?.variant, .full)
        XCTAssertEqual(fullEntry?.variant, .full)
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 1)
    }

    func testQueuedDecodeUpgradesToStrongestDemandBeforeStarting()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let blocker = makeDescriptor(name: "decode-upgrade-blocker")
        let target = makeDescriptor(name: "decode-upgrade-target")
        for descriptor in [blocker, target] {
            let fileURL = fixture.cache.cachedFileURLForTesting(
                for: descriptor
            )
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        }

        let blockerTask = Task { @MainActor in
            await fixture.cache.image(for: blocker)
        }
        try await waitForControlledEvent("blocking decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }

        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 140
        )
        let denseTask = Task { @MainActor in
            await fixture.cache.imageEntry(
                for: target,
                variant: denseVariant
            )
        }
        try await waitForControlledEvent("queued dense decode") {
            while await MainActor.run(body: {
                !fixture.cache.hasActiveImageDecodeForTesting(for: target)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: target, variant: .full)
        }
        try await waitForControlledEvent("full decode demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: target,
                expectedCount: 2
            )
        }
        let decodeCountBeforeUpgrade = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCountBeforeUpgrade, 1)

        let didCompleteBlocker = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(
                image: makeImage(.cyan)
            )
        )
        XCTAssertTrue(didCompleteBlocker)
        _ = try await waitForControlledTaskValue(
            blockerTask,
            event: "blocking decode completion"
        )
        try await waitForControlledEvent("upgraded decode") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }
        let startedVariants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(startedVariants, [.full, .full])

        let targetImage = makeImage(.purple)
        let didCompleteTarget = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: targetImage)
        )
        XCTAssertTrue(didCompleteTarget)
        let denseEntry = try await waitForControlledTaskValue(
            denseTask,
            event: "dense upgraded completion"
        )
        let fullEntry = try await waitForControlledTaskValue(
            fullTask,
            event: "full upgraded completion"
        )

        XCTAssertTrue(denseEntry?.image === targetImage)
        XCTAssertTrue(fullEntry?.image === targetImage)
        XCTAssertEqual(denseEntry?.variant, .full)
        XCTAssertEqual(fullEntry?.variant, .full)
        let finalDecodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(finalDecodeCount, 2)
    }

    func testQueuedDecodeDowngradesToWindowVariantAfterDemandCancellation()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let blocker = makeDescriptor(name: "decode-downgrade-blocker")
        let target = makeDescriptor(name: "decode-downgrade-target")
        let ownerID = UUID()
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 140
        )
        for descriptor in [blocker, target] {
            let fileURL = fixture.cache.cachedFileURLForTesting(
                for: descriptor
            )
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        }
        defer { fixture.cache.clearActiveWindow(ownerId: ownerID) }

        let blockerTask = Task { @MainActor in
            await fixture.cache.image(for: blocker)
        }
        try await waitForControlledEvent("blocking downgrade decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: target,
                descriptors: [target],
                decodedDescriptors: [target],
                adjacentDescriptor: nil,
                decodeVariant: denseVariant
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("queued window decode") {
            while await MainActor.run(body: {
                !fixture.cache.hasActiveImageDecodeForTesting(for: target)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: target, variant: .full)
        }
        try await waitForControlledEvent("queued full demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: target,
                expectedCount: 1
            )
        }
        fullTask.cancel()
        let cancelledEntry = try await waitForControlledTaskValue(
            fullTask,
            event: "cancelled queued full demand"
        )
        XCTAssertNil(cancelledEntry)
        try await waitForControlledEvent("removed queued full demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: target,
                expectedCount: 0
            )
        }

        let didCompleteBlocker = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(
                image: makeImage(.cyan)
            )
        )
        XCTAssertTrue(didCompleteBlocker)
        _ = try await waitForControlledTaskValue(
            blockerTask,
            event: "blocking downgrade completion"
        )
        try await waitForControlledEvent("downgraded window decode") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }
        let startedVariants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(startedVariants, [.full, denseVariant])

        let didCompleteTarget = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(
                image: makeImage(.purple)
            )
        )
        XCTAssertTrue(didCompleteTarget)
    }

    func testDispatchedDecodeUpgradesBeforeGenerationStarts() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "dispatched-decode-upgrade")
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 140
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        await fixture.decoder.suspendDecodeStarts()

        let denseTask = Task { @MainActor in
            await fixture.cache.imageEntry(
                for: descriptor,
                variant: denseVariant
            )
        }
        try await waitForControlledEvent("dispatched dense decode") {
            await fixture.decoder.waitForDecodeAttemptCount(1)
        }
        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: descriptor, variant: .full)
        }
        try await waitForControlledEvent("dispatched full demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 2
            )
        }

        await fixture.decoder.resumeDecodeStarts()
        try await waitForControlledEvent("replaced full decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let startedVariants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(startedVariants, [.full])

        let image = makeImage(.purple)
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: image)
        )
        XCTAssertTrue(didComplete)
        let denseEntry = try await waitForControlledTaskValue(
            denseTask,
            event: "dispatched dense completion"
        )
        let fullEntry = try await waitForControlledTaskValue(
            fullTask,
            event: "dispatched full completion"
        )
        XCTAssertTrue(denseEntry?.image === image)
        XCTAssertTrue(fullEntry?.image === image)
        XCTAssertEqual(denseEntry?.variant, .full)
        XCTAssertEqual(fullEntry?.variant, .full)
    }

    func testCancelledDispatchedFullDecodeRetiresWhenWindowVariantIsCached()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "dispatched-decode-retirement")
        let ownerID = UUID()
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 140
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        fixture.cache.installDecodedImageForTesting(
            makeImage(.cyan),
            for: descriptor,
            variant: denseVariant
        )
        defer { fixture.cache.clearActiveWindow(ownerId: ownerID) }

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: denseVariant
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("cached dense window") {
            try await fixture.cache.waitForWindowWorkForTesting()
        }
        await fixture.decoder.suspendDecodeStarts()

        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: descriptor, variant: .full)
        }
        try await waitForControlledEvent("dispatched full decode") {
            await fixture.decoder.waitForDecodeAttemptCount(1)
        }
        fullTask.cancel()
        let cancelledEntry = try await waitForControlledTaskValue(
            fullTask,
            event: "dispatched full cancellation"
        )
        XCTAssertNil(cancelledEntry)
        try await waitForControlledEvent("removed dispatched full demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }

        await fixture.decoder.resumeDecodeStarts()
        try await waitForControlledEvent("retired dispatched full decode") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let startedDecodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(startedDecodeCount, 0)
        XCTAssertNotNil(fixture.cache.cachedDecodedImage(
            for: descriptor,
            variant: denseVariant
        ))
    }

    func testUncachedDecodedImageDoesNotRetryAttemptedWindowVariant() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "rejected-decoded-image")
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
        defer {
            fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
            fixture.cache.clearActiveWindow(ownerId: ownerID)
        }
        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(false)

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
        try await waitForControlledEvent("rejected image decode start") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(
                image: makeImage(.purple),
                variant: .full
            )
        )
        XCTAssertTrue(didComplete)
        try await waitForControlledEvent("rejected image decode completion") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 1)
        XCTAssertNil(fixture.cache.cachedDecodedImage(
            for: descriptor,
            variant: variant
        ))
    }

    func testUncachedFullOnlyWindowDoesNotRetryDecode() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "rejected-full-only-window")
        let ownerID = UUID()
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        defer {
            fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
            fixture.cache.clearActiveWindow(ownerId: ownerID)
        }
        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(false)

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: .full
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("rejected full-only decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.purple))
        )
        XCTAssertTrue(didComplete)
        try await waitForControlledEvent("terminal full-only decode") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertNil(fixture.cache.cachedDecodedImage(for: descriptor))
        XCTAssertFalse(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: .full
        ))
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 1)
    }

    func testUncachedDenseDecodeStillCompletesPendingFullRequest() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "rejected-dense-pending-full")
        let ownerID = UUID()
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 260
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        defer {
            fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
            fixture.cache.clearActiveWindow(ownerId: ownerID)
        }
        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(false)

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: denseVariant
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("rejected dense decode start") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }

        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: descriptor, variant: .full)
        }
        defer { fullTask.cancel() }
        try await waitForControlledEvent("pending full image demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 1
            )
        }

        let didCompleteDense = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.purple))
        )
        XCTAssertTrue(didCompleteDense)
        try await waitForControlledEvent("full decode after dense rejection") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }

        let fullImage = makeImage(.cyan)
        let didCompleteFull = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: fullImage)
        )
        XCTAssertTrue(didCompleteFull)
        let fullEntry = try await waitForControlledTaskValue(
            fullTask,
            event: "full image after dense rejection"
        )
        XCTAssertTrue(fullEntry?.image === fullImage)
        XCTAssertEqual(fullEntry?.variant, .full)
        try await waitForControlledEvent("rejected decode queue drain") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        let startedVariants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(startedVariants, [denseVariant, .full])
    }

    func testUncachedFullDecodeFallsBackToDensePendingVariant() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "rejected-full-with-dense")
        let fullOwnerID = UUID()
        let denseOwnerID = UUID()
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 260
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        defer {
            fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
            fixture.cache.clearActiveWindow(ownerId: fullOwnerID)
            fixture.cache.clearActiveWindow(ownerId: denseOwnerID)
        }
        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(false)

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: .full
            ),
            ownerId: fullOwnerID,
            ownership: .cooperative(.macPlayerPager)
        )
        try await waitForControlledEvent("rejected full decode start") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [descriptor],
                adjacentDescriptor: nil,
                decodeVariant: denseVariant
            ),
            ownerId: denseOwnerID,
            ownership: .cooperative(.macCollectionBrowser)
        )
        try await fixture.cache.waitForWindowWorkForTesting()

        let didCompleteFull = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.purple))
        )
        XCTAssertTrue(didCompleteFull)
        try await waitForControlledEvent("dense fallback decode start") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }
        let startedVariants = await fixture.decoder.startedDecodeVariants()
        XCTAssertEqual(startedVariants, [.full, denseVariant])
        XCTAssertNil(fixture.cache.cachedDecodedImage(for: descriptor))

        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
        let denseImage = makeImage(.cyan)
        let didCompleteDense = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: denseImage)
        )
        XCTAssertTrue(didCompleteDense)
        try await waitForControlledEvent("dense fallback image cache") {
            while await MainActor.run(body: {
                fixture.cache.cachedDecodedImage(
                    for: descriptor,
                    variant: denseVariant
                ) == nil
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        try await waitForControlledEvent("dense fallback completion") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertTrue(fixture.cache.cachedDecodedImage(
            for: descriptor,
            variant: denseVariant
        ) === denseImage)
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 2)
    }

    func testWindowRefreshDuringFullCallbackDecodeSettlesDenseWork() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "refreshed-dense-window")
        let ownerID = UUID()
        let denseVariant = DownloadableMediaImageDecodeVariant.downsampled(
            maxPixelWidth: 260
        )
        let fileURL = fixture.cache.cachedFileURLForTesting(for: descriptor)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try XCTUnwrap(makeImage(.orange).pngData()).write(to: fileURL)
        let window = PlayerDownloadableMediaWindow(
            currentDescriptor: descriptor,
            descriptors: [descriptor],
            decodedDescriptors: [descriptor],
            adjacentDescriptor: nil,
            decodeVariant: denseVariant
        )
        defer {
            fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
            fixture.cache.clearActiveWindow(ownerId: ownerID)
        }
        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(false)

        fixture.cache.prepareWindow(window, ownerId: ownerID)
        try await waitForControlledEvent("initial dense decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let fullTask = Task { @MainActor in
            await fixture.cache.imageEntry(for: descriptor, variant: .full)
        }
        defer { fullTask.cancel() }
        try await waitForControlledEvent("full callback demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 1
            )
        }

        let didCompleteDense = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: makeImage(.purple))
        )
        XCTAssertTrue(didCompleteDense)
        try await waitForControlledEvent("full callback decode") {
            await fixture.decoder.waitForStartedDecodeCount(2)
        }

        fixture.cache.prepareWindow(window, ownerId: ownerID)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: denseVariant
        ))
        fixture.cache.setDecodedImageCacheAcceptsInsertionsForTesting(true)
        let fullImage = makeImage(.cyan)
        let didCompleteFull = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(
                image: fullImage,
                variant: .full
            )
        )
        XCTAssertTrue(didCompleteFull)
        let fullEntry = try await waitForControlledTaskValue(
            fullTask,
            event: "refreshed full callback"
        )
        XCTAssertTrue(fullEntry?.image === fullImage)
        try await waitForControlledEvent("refreshed decode drain") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertFalse(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: denseVariant
        ))
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 2)
    }

    func testDecodeFailureDoesNotSettlePendingWindowVariant() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "failed-window-decode")
        let ownerID = UUID()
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
                decodeVariant: .full
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("failed window decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let didComplete = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: nil)
        )
        XCTAssertTrue(didComplete)
        try await waitForControlledEvent("failed decode cleanup") {
            while await MainActor.run(body: {
                fixture.cache.hasActiveImageDecodeForTesting(for: descriptor)
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        XCTAssertTrue(fixture.cache.hasPendingWindowDecodeVariantForTesting(
            for: descriptor,
            variant: .full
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

    func testFileLeasesProtectFilesUntilTheLastLeaseReleases() async throws {
        let descriptor = makeDescriptor(name: "leased-file")
        guard let fixture = try? makeControlledCacheFixture() else {
            XCTFail("Could not create controlled cache fixture")
            return
        }
        let firstLease = fixture.cache.fileLease(for: descriptor)
        let secondLease = fixture.cache.fileLease(for: descriptor)
        let fileName = fixture.cache.cachedFileURLForTesting(
            for: descriptor
        ).lastPathComponent
        let expectedFileNames = Set([
            fileName,
            fileName + DownloadableMediaCacheLayout.downloadedMediaMetadataFileSuffix,
        ])
        let expectedDiskPaths = Set(
            fixture.layout.diskPaths(for: descriptor)
        )

        XCTAssertTrue(expectedFileNames.isSubset(of:
            fixture.cache.fileNamesProtectedFromEvictionForTesting(
                collectionId: descriptor.collectionId,
                allowedFileNames: []
            )
        ))
        XCTAssertTrue(expectedDiskPaths.isSubset(of:
            fixture.cache.protectedDiskPathsForTesting()
        ))

        fixture.cache.cancelAllDownloads()

        firstLease.release()
        try await waitForControlledEvent("first file lease release") {
            await fixture.cache.waitForFileLeaseCountForTesting(
                for: descriptor,
                expectedCount: 1
            )
        }

        XCTAssertTrue(expectedFileNames.isSubset(of:
            fixture.cache.fileNamesProtectedFromEvictionForTesting(
                collectionId: descriptor.collectionId,
                allowedFileNames: []
            )
        ))
        XCTAssertTrue(expectedDiskPaths.isSubset(of:
            fixture.cache.protectedDiskPathsForTesting()
        ))

        secondLease.release()
        try await waitForControlledEvent("final file lease release") {
            await fixture.cache.waitForFileLeaseCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }

        XCTAssertTrue(fixture.cache.fileNamesProtectedFromEvictionForTesting(
            collectionId: descriptor.collectionId,
            allowedFileNames: []
        ).isEmpty)
        XCTAssertTrue(
            expectedDiskPaths.isDisjoint(
                with: fixture.cache.protectedDiskPathsForTesting()
            )
        )
    }

    func testCancellingImageDemandPreservesSharedFileDownload() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "shared-image-file-demand")
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("shared download start") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let imageTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("shared download priority update") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }

        XCTAssertEqual(
            fixture.cache.fileDemandCountForTesting(for: descriptor),
            1
        )
        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            1
        )

        imageTask.cancel()
        let cancelledImage = try await waitForControlledTaskValue(
            imageTask,
            event: "cancelled shared image request"
        )
        try await waitForControlledEvent("image demand cancellation") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }

        XCTAssertNil(cancelledImage)
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("shared".utf8)
        )
        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "shared file request completion"
        )
        let downloaderSnapshot = await fixture.downloader.snapshot()
        let decodeCount = await fixture.decoder.startedDecodeCount()

        XCTAssertTrue(didCompleteDownload)
        XCTAssertEqual(
            fileURL?.standardizedFileURL,
            fixture.layout.location(for: descriptor).mediaURL.standardizedFileURL
        )
        XCTAssertEqual(downloaderSnapshot.startedRequestIDs, [requestID])
        XCTAssertFalse(downloaderSnapshot.cancelledRequestIDs.contains(requestID))
        XCTAssertEqual(decodeCount, 0)
        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertEqual(
            fixture.cache.fileDemandCountForTesting(for: descriptor),
            0
        )
    }

    func testDownloaderCancellationCompletesSharedFileAndImageRequests() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "cancelled-download")
        let fileTask = Task { await fixture.cache.file(for: descriptor) }
        try await waitForControlledEvent("file download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let imageTask = Task { await fixture.cache.image(for: descriptor) }
        try await waitForControlledEvent("image request joins download") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }

        let requestID = await fixture.downloader.startedRequest(at: 0).id
        await fixture.downloader.cancel(requestID: requestID)

        let fileURL = try await waitForControlledTaskValue(fileTask, event: "cancelled file result")
        let image = try await waitForControlledTaskValue(imageTask, event: "cancelled image result")
        XCTAssertNil(fileURL)
        XCTAssertNil(image)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: descriptor))
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
    }

    func testCancellingLastDemandCancelsDownloader() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "last-demand")
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("last-demand download start") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id

        fileTask.cancel()

        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "cancelled last-demand file request"
        )
        try await waitForControlledEvent("last-demand cancellation") {
            await fixture.downloader.waitForCancellation(of: requestID)
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertNil(fileURL)
        XCTAssertEqual(
            fixture.cache.fileDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertEqual(snapshot.activeRequestCount, 0)
        XCTAssertEqual(snapshot.cancelledRequestIDs, [requestID])
    }

    func testCancelAllReleasesDiskProtectionWithoutFullRebuilds() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptors = (0..<5).map { makeDescriptor(name: "cancel-batch-\($0)") }
        let tasks = descriptors.map { descriptor in
            Task { @MainActor in await fixture.cache.file(for: descriptor) }
        }
        defer { tasks.forEach { $0.cancel() } }

        try await waitForControlledEvent("four running and one queued download") {
            await fixture.downloader.waitForStartedRequestCount(4)
            while await MainActor.run(body: {
                !descriptors.allSatisfy { fixture.cache.hasScheduledFileWorkForTesting(for: $0) }
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let paths = Set(descriptors.flatMap { fixture.layout.diskPaths(for: $0) })
        XCTAssertEqual(fixture.cache.protectedDiskPathsForTesting(), paths)
        let before = fixture.cache.instrumentationCountsForTesting()

        fixture.cache.cancelAllDownloads()

        for task in tasks {
            let url = try await waitForControlledTaskValue(task, event: "cancelled file request")
            XCTAssertNil(url)
        }
        try await waitForControlledEvent("cancelled downloads release disk protection") {
            while await !fixture.cache.protectedDiskPathsForTesting().isEmpty {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let after = fixture.cache.instrumentationCountsForTesting()
        XCTAssertEqual(after.protectionWindowUpdates, before.protectionWindowUpdates)
    }

    func testCancelAllPreservesLeasedFileRequestButEndsSharedImageDemand() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "leased-cancel-all")
        let baseline = fixture.cache.instrumentationCountsForTesting().protectionDeltas
        let lease = fixture.cache.fileLease(for: descriptor)
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("leased download start") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let imageTask = Task { await fixture.cache.image(for: descriptor) }
        try await waitForControlledEvent("image demand on leased file") {
            try await fixture.cache.waitForImageDemandCountForTesting(for: descriptor, expectedCount: 1)
        }

        fixture.cache.cancelAllDownloads()

        let image = try await waitForControlledTaskValue(imageTask, event: "cancelled shared image")
        XCTAssertNil(image)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: descriptor), 1)
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("leased".utf8)
        )
        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "leased file request completion"
        )
        let snapshot = await fixture.downloader.snapshot()

        XCTAssertTrue(didCompleteDownload)
        XCTAssertEqual(
            fileURL?.standardizedFileURL,
            fixture.layout.location(for: descriptor).mediaURL.standardizedFileURL
        )
        XCTAssertEqual(snapshot.startedRequestIDs, [requestID])
        XCTAssertTrue(snapshot.cancelledRequestIDs.isEmpty)
        XCTAssertEqual(snapshot.activeRequestCount, 0)
        XCTAssertEqual(fixture.cache.instrumentationCountsForTesting().imageDecodes, 0)
        XCTAssertEqual(fixture.cache.protectedDiskPathsForTesting(), Set(fixture.layout.diskPaths(for: descriptor)))

        lease.release()
        try await waitForControlledEvent("last owner releases shared file") {
            await fixture.cache.waitForFileLeaseCountForTesting(for: descriptor, expectedCount: 0)
        }
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
        XCTAssertEqual(fixture.cache.instrumentationCountsForTesting().protectionDeltas - baseline, 2)
    }

    func testFileIndexUpdatesReverseLookupWhenKeysMoveOrDisappear() {
        let layout = DownloadableMediaCacheLayout.live
        var index = DownloadableMediaFileIndex(layout: layout)
        let original = layout.cacheRoot.appendingPathComponent("original.webp")
        let alias = layout.cacheRoot.appendingPathComponent("./original.webp")
        let replacement = layout.cacheRoot.appendingPathComponent("replacement.webp")
        let path = layout.diskPath(for: original)
        index["first"] = original
        index["second"] = alias
        index["first"] = replacement
        XCTAssertEqual(index.url(forPath: path), alias)

        index.removeAll(forPath: path)
        XCTAssertNil(index["second"])
        XCTAssertNil(index.url(forPath: path))
        XCTAssertEqual(index["first"], replacement)
        index["first"] = nil
        XCTAssertNil(index.url(forPath: layout.diskPath(for: replacement)))
    }

    func testFileGenerationOnlyChangesOnReplacementOrRediscovery() async throws {
        try await verifyFileRediscovery(cancelRemovalAfterMiss: false)
    }

    func testDiscardFailedWebMediaPreservesReplacementWithIdenticalMetadata() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeAnimatedDescriptor(name: "discard", collectionId: "web", tokenIndex: 0)
        let location = fixture.layout.location(for: item)
        let url = location.mediaURL
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        @MainActor func install(_ byte: UInt8) async throws -> PlayerMediaFileVersion {
            try Data([byte]).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_750_000_000)], ofItemAtPath: url.path
            )
            let known = await fixture.cache.existingFileURL(for: item)
            XCTAssertEqual(known, url)
            let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
            let version = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item)
            return version.withGeneration(generation)
        }

        let failed = try await install(1)
        try FileManager.default.removeItem(at: url)
        let missing = await fixture.cache.existingFileURL(for: item)
        XCTAssertNil(missing)
        let replacement = try await install(2)
        XCTAssertNotEqual(failed.generation, replacement.generation)
        XCTAssertEqual(failed.withGeneration(replacement.generation), replacement)

        await fixture.cache.discardFailedWebMedia(failed)
        await fixture.cache.discardFailedWebMedia(failed.withGeneration(nil))
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
        XCTAssertEqual(fixture.cache.fileGeneration(for: url), replacement.generation)
        await fixture.cache.discardFailedWebMedia(replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))
    }

    func testDiscardFailedWebMediaRechecksAtomicReplacementAtRemoval() async throws {
        try await checkPendingWebDiscard(.replaced)
    }

    func testCancelledWebDiscardPreservesFileAndSidecar() async throws {
        try await checkPendingWebDiscard(.cancelled)
    }

    func testLeaseAcquiredDuringWebDiscardProtectsFileAndSidecar() async throws {
        try await checkPendingWebDiscard(.leased)
    }

    private enum WebDiscardInterruption {
        case replaced, cancelled, leased
    }

    private func checkPendingWebDiscard(_ interruption: WebDiscardInterruption) async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let fixture = try makeControlledCacheFixture(beforeCorruptFileRemoval: { await gate.pause() })
        addTeardownBlock { await gate.resume() }
        let item = PlayerMediaDescriptor(
            collectionId: "web", tokenId: "0", tokenIndex: 0,
            media: .html(url: URL(string: "https://cdn.lil.org/player/test/0.html")!, fileExtension: "html")
        )
        let location = fixture.layout.location(for: item)
        let url = location.mediaURL
        let original = Data(" ".utf8)
        let replacement = Data("<html><body>Replacement</body></html>".utf8)
        let metadata = Data("sidecar".utf8)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try original.write(to: url)
        try metadata.write(to: location.metadataURL)
        let known = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(known, url)
        let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
        let failed = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item).withGeneration(generation)
        let discard = Task { await fixture.cache.discardFailedWebMedia(failed) }
        defer { discard.cancel() }
        try await waitForControlledEvent("web discard before disk removal") { await gate.waitUntilPaused() }
        var lease: DownloadableMediaFileLease?
        defer { lease?.release() }
        switch interruption {
        case .replaced:
            try replacement.write(to: url, options: .atomic)
            XCTAssertEqual(fixture.cache.fileGeneration(for: url), generation)
        case .cancelled:
            discard.cancel()
        case .leased:
            lease = fixture.cache.fileLease(for: item)
        }
        await gate.resume()
        await discard.value
        XCTAssertEqual(try Data(contentsOf: url), interruption == .replaced ? replacement : original)
        XCTAssertEqual(try Data(contentsOf: location.metadataURL), metadata)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), url)
        XCTAssertEqual(fixture.cache.fileGeneration(for: url), generation)
    }

    func testCancelledRemovalCannotRestoreGenerationOfMissingFile() async throws {
        try await verifyFileRediscovery(cancelRemovalAfterMiss: true)
    }

    private func verifyFileRediscovery(cancelRemovalAfterMiss: Bool) async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let location = fixture.layout.location(for: makeDiskDescriptor(name: "rediscovered"))
        let url = location.mediaURL
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        _ = await fixture.store.availabilitySnapshot(for: [location])
        let first = try XCTUnwrap(fixture.store.fileGeneration(for: url))
        let cancelled = DownloadableMediaFileRemovalToken()
        cancelled.cancel()
        _ = await fixture.store.removePair(at: location, token: cancelled)
        _ = await fixture.store.availabilitySnapshot(for: [location])
        XCTAssertEqual(fixture.store.fileGeneration(for: url), first)

        try FileManager.default.removeItem(at: url)
        _ = await fixture.store.availabilitySnapshot(for: [location])
        XCTAssertNil(fixture.store.fileGeneration(for: url))
        try Data([2]).write(to: url)
        if cancelRemovalAfterMiss {
            _ = await fixture.store.removePair(at: location, token: cancelled)
        }
        _ = await fixture.store.availabilitySnapshot(for: [location])
        let replacement = try XCTUnwrap(fixture.store.fileGeneration(for: url))
        XCTAssertNotEqual(first, replacement)
        let staleRemoval = await fixture.store.removePair(
            at: location, ifGeneration: first, token: DownloadableMediaFileRemovalToken()
        )
        XCTAssertNil(staleRemoval)
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    }

    func testMissingFileLookupInvalidatesEveryAliasBeforeRediscovery() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeDescriptor(name: "shared", collectionId: "lookup/alias", tokenIndex: 0)
        let alias = makeDescriptor(name: "shared", collectionId: "lookup:alias", tokenIndex: 0)
        let location = fixture.layout.location(for: item)
        XCTAssertNotEqual(location.key, fixture.layout.cacheKey(for: alias))
        XCTAssertEqual(location.mediaURL, fixture.layout.location(for: alias).mediaURL)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let original = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(original, location.mediaURL)
        let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: location.mediaURL))

        try FileManager.default.removeItem(at: location.mediaURL)
        let missing = await fixture.cache.existingFileURL(for: alias)
        XCTAssertNil(missing)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))
        XCTAssertNil(fixture.cache.fileGeneration(for: location.mediaURL))

        try Data([2]).write(to: location.mediaURL)
        let replacement = await fixture.cache.existingFileURL(for: alias)
        XCTAssertEqual(replacement, location.mediaURL)
        XCTAssertNotEqual(fixture.cache.fileGeneration(for: location.mediaURL), generation)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))
        let refreshed = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(refreshed, replacement)
    }

    func testWindowForegroundRecheckUpdatesAliasesInEitherOrder() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let current = fixture.layout.location(for: makeDiskDescriptor(name: "shared", collectionId: "probe/alias"))
        let alias = fixture.layout.location(for: makeDiskDescriptor(name: "shared", collectionId: "probe:alias"))
        XCTAssertEqual(current.mediaURL, alias.mediaURL)
        XCTAssertNotEqual(current.key, alias.key)
        try FileManager.default.createDirectory(at: current.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: current.mediaURL)
        _ = await fixture.store.availabilitySnapshot(for: [current], windowForegroundKey: current.key, now: 1)

        for locations in [[alias, current], [current, alias]] {
            try FileManager.default.removeItem(at: current.mediaURL)
            let missing = await fixture.store.availabilitySnapshot(for: locations, windowForegroundKey: current.key, now: 1)
            XCTAssertEqual(missing.availability.checkedKeys, [current.key, alias.key])
            XCTAssertTrue(missing.availability.availableKeys.isEmpty)

            try Data([2]).write(to: current.mediaURL)
            let restored = await fixture.store.availabilitySnapshot(for: locations, windowForegroundKey: current.key, now: 1)
            XCTAssertEqual(restored.availability.availableKeys, [current.key, alias.key])
        }
    }

    func testDelayedWindowSnapshotCannotStrandDownloadAfterAliasMiss() async throws {
        let fixture = try makeControlledCacheFixture()
        let current = makeAnimatedDescriptor(name: "shared", collectionId: "window/alias", tokenIndex: 0)
        let alias = makeAnimatedDescriptor(name: "shared", collectionId: "window:alias", tokenIndex: 0)
        let location = fixture.layout.location(for: current)
        XCTAssertNotEqual(location.key, fixture.layout.cacheKey(for: alias))
        XCTAssertEqual(location.mediaURL, fixture.layout.location(for: alias).mediaURL)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let original = await fixture.cache.existingFileURL(for: current)
        XCTAssertEqual(original, location.mediaURL)

        let blocker = try await occupyDownloadSlots(in: fixture)
        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        fixture.cache.beforeWindowAvailabilityCommitForTesting = { await gate.pause() }
        fixture.cache.prepareWindow(PlayerDownloadableMediaWindow(
            currentDescriptor: current, descriptors: [current], decodedDescriptors: [], adjacentDescriptor: nil
        ), ownerId: UUID())
        try await waitForControlledEvent("window found the original file") { await gate.waitUntilPaused() }

        try FileManager.default.removeItem(at: location.mediaURL)
        let missing = await fixture.cache.existingFileURL(for: alias)
        XCTAssertNil(missing)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: current))
        let request = Task { await fixture.cache.file(for: current) }
        defer { request.cancel() }
        try await waitForControlledEvent("replacement queued") {
            while await !fixture.cache.hasScheduledFileWorkForTesting(for: current) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: nil
        ) { notification in
            let scopes = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope]
            if notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable,
               case .files = scopes?.values.first {
                XCTFail("The window advertised the missing file as available")
            }
        }
        defer { fixture.notificationCenter.removeObserver(observer) }
        await gate.resume()
        try await fixture.cache.waitForWindowWorkForTesting()
        try await freeDownloadSlot(blocker, in: fixture)
        try await completeQueuedDownload(for: current, in: fixture, data: Data([2]))
        let result = try await waitForControlledTaskValue(request, event: "replacement delivered")
        XCTAssertEqual(result, location.mediaURL)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([2]))
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: current), 0)
    }

    func testDiscardedWindowInvalidatesEveryKnownKeyForTheMissingPath() async throws {
        let fixture = try makeControlledCacheFixture()
        let current = makeDescriptor(name: "shared", collectionId: "discard-window", tokenIndex: 0)
        let aliases = ["discard/window", "discard:window"].map {
            makeDescriptor(name: "shared", collectionId: $0, tokenIndex: 0)
        }
        let location = fixture.layout.location(for: current)
        try FileManager.default.createDirectory(
            at: location.collectionDirectoryURL,
            withIntermediateDirectories: true
        )
        try Data("cached".utf8).write(to: location.mediaURL)
        for alias in aliases {
            let url = await fixture.cache.existingFileURL(for: alias)
            XCTAssertEqual(url, location.mediaURL)
        }
        try FileManager.default.removeItem(at: location.mediaURL)

        let removed = expectation(description: "Discarded window reports its known missing file")
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
            queue: nil
        ) { notification in
            let change = notification.object as? DownloadableMediaCacheFileAvailabilityChange
            let scopes = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope]
            guard change == .becameUnavailable, case let .file(url) = scopes?.values.first else {
                return XCTFail("Expected a file removal notification")
            }
            XCTAssertEqual(url, location.mediaURL.standardizedFileURL)
            removed.fulfill()
        }
        defer { fixture.notificationCenter.removeObserver(observer) }

        let owner = UUID()
        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        fixture.cache.beforeWindowAvailabilityCommitForTesting = { await gate.pause() }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: current,
                descriptors: [current],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: owner
        )
        try await waitForControlledEvent("window snapshot") { await gate.waitUntilPaused() }
        fixture.cache.clearActiveWindow(ownerId: owner)
        await gate.resume()
        await fulfillment(of: [removed], timeout: 2)
        for alias in aliases {
            XCTAssertNil(fixture.cache.knownLocalFileURL(for: alias))
        }
    }

    func testExactEvictionInvalidatesOnlyRemovedAvailability() async throws {
        let fixture = try makeControlledCacheFixture()
        let seedStore = DownloadableMediaDiskStore(layout: fixture.layout)
        let protectedDescriptor = makeDescriptor(
            name: "exact-eviction-protected",
            collectionId: "exact-eviction",
            tokenIndex: 0
        )
        let removedDescriptor = makeDescriptor(
            name: "exact-eviction-removed",
            collectionId: "exact-eviction",
            tokenIndex: 1
        )
        let protectedLocation = fixture.layout.location(for: protectedDescriptor)
        let removedLocation = fixture.layout.location(for: removedDescriptor)

        for location in [protectedLocation, removedLocation] {
            let stagedURL = try makeStagedFile(
                Data(location.descriptor.tokenId.utf8),
                name: UUID().uuidString,
                layout: fixture.layout
            )
            let finalization = await seedStore.finalizeDownload(
                at: stagedURL,
                location: location,
                sourceURL: location.descriptor.url
            )
            XCTAssertTrue(finalization.succeeded)
        }

        let protectedExistingURL = await fixture.cache.existingFileURL(
            for: protectedDescriptor
        )
        let removedExistingURL = await fixture.cache.existingFileURL(
            for: removedDescriptor
        )
        XCTAssertEqual(protectedExistingURL, protectedLocation.mediaURL)
        XCTAssertEqual(removedExistingURL, removedLocation.mediaURL)

        let evictionStore = DownloadableMediaDiskStore(layout: fixture.layout)
        let eviction = await evictionStore.evictFilesOutsideWindow(
            collectionId: protectedDescriptor.collectionId,
            protectedFileNames: Set(
                fixture.layout.fileNames(for: protectedDescriptor)
            )
        )
        await fixture.cache.applyRemovedMediaURLsForTesting(
            eviction.removedMediaURLs
        )

        XCTAssertEqual(
            eviction.removedMediaURLs,
            [removedLocation.mediaURL.standardizedFileURL]
        )
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: removedDescriptor))
        XCTAssertEqual(
            fixture.cache.knownLocalFileURL(for: protectedDescriptor),
            protectedLocation.mediaURL
        )
    }

    func testBatchRemovalInvalidatesKnownFilesAndPublishesEveryMissingURL() async throws {
        let fixture = try makeControlledCacheFixture()
        func location(_ index: Int) -> DownloadableMediaDiskLocation {
            fixture.layout.location(for: makeDescriptor(
                name: "token-\(index)",
                collectionId: "batch-removal",
                tokenIndex: index
            ))
        }
        let removed = [location(0), location(1)]
        let retained = location(2)
        let unknown = location(3)
        try FileManager.default.createDirectory(
            at: retained.collectionDirectoryURL,
            withIntermediateDirectories: true
        )
        for item in removed + [retained] {
            try Data("cached".utf8).write(to: item.mediaURL)
            let existing = await fixture.cache.existingFileURL(for: item.descriptor)
            XCTAssertEqual(existing, item.mediaURL)
        }
        for item in removed {
            try FileManager.default.removeItem(at: item.mediaURL)
        }

        let expected = Set((removed + [unknown]).map { $0.mediaURL.standardizedFileURL })
        let published = OSAllocatedUnfairLock(initialState: [URL]())
        let notifications = expectation(description: "Per-file removal notifications")
        notifications.expectedFulfillmentCount = expected.count
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
            queue: nil
        ) { notification in
            let change = notification.object as? DownloadableMediaCacheFileAvailabilityChange
            let scopes = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope]
            guard change == .becameUnavailable, case let .file(url) = scopes?.values.first else {
                return XCTFail("Expected a file removal notification")
            }
            published.withLock { $0.append(url) }
            notifications.fulfill()
        }
        defer { fixture.notificationCenter.removeObserver(observer) }

        let alias = removed[0].collectionDirectoryURL
            .appendingPathComponent(".")
            .appendingPathComponent(removed[0].mediaURL.lastPathComponent)
        await fixture.cache.applyRemovedMediaURLsForTesting([
            alias, removed[1].mediaURL, retained.mediaURL, unknown.mediaURL,
        ])

        for item in removed {
            XCTAssertNil(fixture.cache.knownLocalFileURL(for: item.descriptor))
        }
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: retained.descriptor), retained.mediaURL)
        await fulfillment(of: [notifications], timeout: 2)
        let urls = published.withLock { $0 }
        XCTAssertEqual(urls.count, expected.count)
        XCTAssertEqual(Set(urls), expected)
    }

    func testKnownAvailabilityRejectsRemovalBeforeMutationResultIsApplied() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "removal-frontier")
        let location = fixture.layout.location(for: descriptor)
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("removal-frontier download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("cached".utf8)
        )
        XCTAssertTrue(didCompleteDownload)
        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "removal-frontier file request completion"
        )

        XCTAssertEqual(fileURL, location.mediaURL)
        XCTAssertEqual(
            fixture.cache.knownLocalFileURL(for: descriptor),
            location.mediaURL
        )

        await fixture.cache.removeCachedFileForTesting(for: descriptor)

        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        await fixture.cache.applyRemovedMediaURLsForTesting([
            location.mediaURL
        ])
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
    }

    func testLocalImageReturnsNilWithoutDownloadingWhenKnownFileDisappears() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "local-missing")
        let location = fixture.layout.location(for: descriptor)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let known = await fixture.cache.existingFileURL(for: descriptor)
        XCTAssertEqual(known, location.mediaURL)
        try FileManager.default.removeItem(at: location.mediaURL)

        let request = Task { await fixture.cache.image(for: descriptor, policy: .localOnly) }
        let image = try await waitForControlledTaskValue(request, event: "missing local image")
        XCTAssertNil(image)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        let decodes = await fixture.decoder.startedDecodeCount()
        let downloads = await fixture.downloader.snapshot()
        XCTAssertEqual(decodes, 0)
        XCTAssertTrue(downloads.startedRequestIDs.isEmpty)
    }

    func testLocalImageReturnsNilWithoutRedownloadingCorruptFile() async throws {
        let cleaned = expectation(description: "Corrupt local file cleanup finished")
        let prefetch = ControlledDownloadableMediaImageDecoder()
        let fixture = try makeControlledCacheFixture(
            prefetchDecoder: prefetch,
            afterCorruptFileRecovery: { cleaned.fulfill() }
        )
        let descriptor = makeDescriptor(name: "local-corrupt")
        let location = fixture.layout.location(for: descriptor)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: location.mediaURL)

        let request = Task { await fixture.cache.image(for: descriptor, policy: .localOnly) }
        defer { request.cancel() }
        try await waitForControlledEvent("local decode") {
            await prefetch.waitForStartedDecodeCount(1)
        }
        let completed = await prefetch.completeNext(with: .init(image: nil))
        XCTAssertTrue(completed)
        let image = try await waitForControlledTaskValue(request, event: "corrupt local image")
        XCTAssertNil(image)
        await fulfillment(of: [cleaned], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.mediaURL.path))
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        let downloads = await fixture.downloader.snapshot()
        XCTAssertTrue(downloads.startedRequestIDs.isEmpty)
    }

    func testLocalAndForegroundImageRequestsShareOneCachedDecode() async throws {
        try await assertSharedLocalImageDecode(corrupt: false)
    }

    func testOnlyForegroundRequestWaitsForReplacementAfterSharedLocalDecodeFails() async throws {
        try await assertSharedLocalImageDecode(corrupt: true)
    }

    private func assertSharedLocalImageDecode(corrupt: Bool) async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "shared-local-image")
        let location = fixture.layout.location(for: descriptor)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)

        let foreground = Task { await fixture.cache.image(for: descriptor) }
        defer { foreground.cancel() }
        try await waitForControlledEvent("foreground cached decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let local = Task { await fixture.cache.image(for: descriptor, policy: .localOnly) }
        defer { local.cancel() }
        try await waitForControlledEvent("shared cached image demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(for: descriptor, expectedCount: 2)
        }
        let expected = makeImage(.blue)
        let completed = await fixture.decoder.completeNext(with: .init(image: corrupt ? nil : expected))
        XCTAssertTrue(completed)
        let localImage = try await waitForControlledTaskValue(local, event: "local result before any replacement")
        if corrupt {
            XCTAssertNil(localImage)
            XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 1)
            try await waitForControlledEvent("foreground replacement") {
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            let request = await fixture.downloader.startedRequest(at: 0)
            XCTAssertEqual(request.sourceURL, descriptor.url)
            let downloaded = await fixture.downloader.succeed(requestID: request.id, data: Data([2]))
            XCTAssertTrue(downloaded)
            try await waitForControlledEvent("replacement decode") {
                await fixture.decoder.waitForStartedDecodeCount(2)
            }
            let replaced = await fixture.decoder.completeNext(with: .init(image: expected))
            XCTAssertTrue(replaced)
        } else {
            XCTAssertTrue(localImage === expected)
        }

        let image = try await waitForControlledTaskValue(foreground, event: "foreground image")
        XCTAssertTrue(image === expected)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        let variants = await fixture.decoder.startedDecodeVariants()
        let downloads = await fixture.downloader.snapshot()
        XCTAssertEqual(variants, corrupt ? [.full, .full] : [.full])
        XCTAssertEqual(downloads.startedRequestIDs.count, corrupt ? 1 : 0)
    }

    func testUnremovableCorruptImageCompletesWithoutDecodingTheSameFileAgain() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeDescriptor(name: "read-only")
        let location = fixture.layout.location(for: item)
        let manager = FileManager.default
        let directory = location.collectionDirectoryURL
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0]).write(to: location.mediaURL)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }

        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        try await waitForControlledEvent("original decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let failed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(failed)
        let result = try await waitForControlledTaskValue(image, event: "failure after unsuccessful cleanup")
        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([0]))
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 0)
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: item))
        let decodes = await fixture.decoder.startedDecodeCount()
        let transfers = await fixture.downloader.snapshot()
        XCTAssertEqual(decodes, 1)
        XCTAssertTrue(transfers.startedRequestIDs.isEmpty)
    }

    func testLateDecodeFailureUsesReplacementAfterEviction() async throws {
        try await verifyReplacementDuringDecode(throughAlias: false)
    }

    func testLateDecodeFailureUsesReplacementFromAnotherCacheKey() async throws {
        try await verifyReplacementDuringDecode(throughAlias: true)
    }

    private func verifyReplacementDuringDecode(throughAlias: Bool) async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeDescriptor(name: "shared", collectionId: "decode/replacement", tokenIndex: 0)
        let alias = makeDescriptor(name: "shared", collectionId: "decode:replacement", tokenIndex: 0)
        let url = fixture.layout.location(for: item).mediaURL
        XCTAssertEqual(url, fixture.layout.location(for: alias).mediaURL)

        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        try await completeQueuedDownload(for: item, in: fixture, data: Data([0]), at: 0)
        try await waitForControlledEvent("original decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
        try FileManager.default.removeItem(at: url)

        let target = throughAlias ? alias : item
        let reader = Task { await fixture.cache.file(for: target) }
        defer { reader.cancel() }
        let expected = makeImage(.blue)
        try await completeQueuedDownload(for: target, in: fixture, data: XCTUnwrap(expected.pngData()), at: 1)
        let installed = try await waitForControlledTaskValue(reader, event: "replacement installed")
        XCTAssertEqual(installed, url)
        let replacement = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
        XCTAssertNotEqual(replacement, original)

        let failed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(failed)
        try await waitForControlledEvent("replacement decode") { await fixture.decoder.waitForStartedDecodeCount(2) }
        let decoded = await fixture.decoder.completeNext(with: .init(image: expected))
        XCTAssertTrue(decoded)
        let result = try await waitForControlledTaskValue(image, event: "original request receives replacement")
        XCTAssertTrue(result === expected)
        XCTAssertEqual(fixture.cache.fileGeneration(for: url), replacement)
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: item))
        let transfers = await fixture.downloader.snapshot()
        XCTAssertEqual(transfers.startedRequestIDs.count, 2)
    }

    func testLeaseAcquiredDuringCorruptCleanupCompletesAfterRedownload() async throws {
        try await verifyLeaseDuringCorruptCleanup(.held)
    }

    func testAliasLeaseAcquiredDuringCorruptCleanupDefersRemoval() async throws {
        try await verifyLeaseDuringCorruptCleanup(.alias)
    }

    func testQueuedReplacementWaitsForLeaseAcquiredDuringCorruptCleanup() async throws {
        try await verifyLeaseDuringCorruptCleanup(.queued)
    }

    func testAliasReplacementIsReadableBeforeAndAfterRejectedFileLeaseEnds() async throws {
        try await verifyLeaseDuringCorruptCleanup(.replaced)
    }

    func testFileRequestHoldingLeaseFailsWithoutBlockingImageRecovery() async throws {
        try await verifyLeaseDuringCorruptCleanup(.export)
    }

    func testLeaseReleasedBeforeCleanupReturnsStillAllowsImageRecovery() async throws {
        try await verifyLeaseDuringCorruptCleanup(.transient)
    }

    private enum CleanupLease {
        case held, alias, queued, replaced, export, transient
    }

    private func verifyLeaseDuringCorruptCleanup(_ scenario: CleanupLease) async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let retained = XCTestExpectation(description: "Failed decode retained until lease release")
        let fixture = try makeControlledCacheFixture(
            beforeCorruptFileRemoval: { await gate.pause() },
            afterRetainedDecodeFailure: { retained.fulfill() }
        )
        addTeardownBlock { await gate.resume() }
        let item = makeDescriptor(name: "corrupt-with-lease", collectionId: "lease/alias", tokenIndex: 0)
        let alias = makeDescriptor(name: "corrupt-with-lease", collectionId: "lease:alias", tokenIndex: 0)
        let location = fixture.layout.location(for: item)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        let blocker = scenario == .queued ? try await occupyDownloadSlots(in: fixture) : nil
        if blocker == nil { try Data([0]).write(to: location.mediaURL) }
        let queuedAlias = blocker.map { _ in Task { await fixture.cache.file(for: alias) } }
        defer { queuedAlias?.cancel() }
        if queuedAlias != nil { try await waitForQueuedMiss(alias, in: fixture.cache) }
        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        if blocker != nil {
            try await waitForQueuedMiss(item, in: fixture.cache)
            try Data([0]).write(to: location.mediaURL)
            let local = Task { await fixture.cache.image(for: item, policy: .localOnly) }
            addTeardownBlock { local.cancel() }
        }
        try await waitForControlledEvent("corrupt decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let failed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(failed)
        try await waitForControlledEvent("cleanup paused") { await gate.waitUntilPaused() }

        let lease = fixture.cache.fileLease(for: scenario == .alias || scenario == .queued ? alias : item)
        defer { lease.release() }
        let expected = makeImage(.blue)
        let data = try XCTUnwrap(expected.pngData())
        switch scenario {
        case .export:
            let export = Task {
                defer { lease.release() }
                return await fixture.cache.file(for: item)
            }
            defer { export.cancel() }
            try await waitForQueuedMiss(item, in: fixture.cache)
            await gate.resume()
            let file = try await waitForControlledTaskValue(export, event: "export releases its own lease")
            XCTAssertNil(file)
        case .transient:
            let shareFile = await fixture.cache.existingFileURL(for: item)
            XCTAssertNil(shareFile)
            lease.release()
            await fixture.cache.waitForFileLeaseCountForTesting(for: item, expectedCount: 0)
            await gate.resume()
        case .held, .alias, .queued, .replaced:
            if scenario == .alias {
                let lookup = await fixture.cache.existingFileURL(for: alias)
                XCTAssertNil(lookup)
            }
            if let blocker {
                let aliasKey = fixture.layout.cacheKey(for: alias)
                XCTAssertEqual(fixture.cache.fileState(forKey: aliasKey), .blocked)
                try await freeDownloadSlot(blocker, in: fixture)
            }
            await gate.resume()
            await fulfillment(of: [retained], timeout: 2)
            if let queuedAlias {
                let file = try await waitForControlledTaskValue(queuedAlias, event: "queued alias rejects failed generation")
                XCTAssertNil(file)
            }
            XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 1)
            let premature = await fixture.downloader.startedRequest(for: item.url)
            XCTAssertNil(premature)
            XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([0]))

            for reader in [item, alias] {
                let existing = await fixture.cache.existingFileURL(for: reader)
                XCTAssertNil(existing)
                XCTAssertNil(fixture.cache.knownLocalFileURL(for: reader))
                let late = Task { await fixture.cache.file(for: reader) }
                let file = try await waitForControlledTaskValue(late, event: "file request after rejection")
                XCTAssertNil(file)
            }
            if scenario == .replaced {
                let rejected = try XCTUnwrap(fixture.cache.fileGeneration(for: location.mediaURL))
                try FileManager.default.removeItem(at: location.mediaURL)
                let download = Task { await fixture.cache.file(for: alias) }
                defer { download.cancel() }
                try await completeQueuedDownload(for: alias, in: fixture, data: data, at: 0)
                let installed = try await waitForControlledTaskValue(download, event: "alias download")
                XCTAssertEqual(installed, location.mediaURL)
                let replacement = try XCTUnwrap(fixture.cache.fileGeneration(for: location.mediaURL))
                XCTAssertNotEqual(replacement, rejected)
                let refreshed = await fixture.cache.existingFileURL(for: item)
                XCTAssertEqual(refreshed, location.mediaURL)
                let export = Task { await fixture.cache.file(for: item) }
                let exported = try await waitForControlledTaskValue(export, event: "export before lease release")
                XCTAssertEqual(exported, location.mediaURL)
            }
            lease.release()
        }
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 0)
        if scenario != .replaced {
            let index = blocker == nil ? 0 : DownloadableMediaDownloadScheduler.maximumConcurrentDownloads
            try await completeQueuedDownload(for: item, in: fixture, data: data, at: index)
        }
        try await waitForControlledEvent("replacement decode") { await fixture.decoder.waitForStartedDecodeCount(2) }
        let decoded = await fixture.decoder.completeNext(with: .init(image: expected))
        XCTAssertTrue(decoded)
        let result = try await waitForControlledTaskValue(image, event: "replacement image")
        XCTAssertTrue(result === expected)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), data)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), location.mediaURL)
        let replacement = await fixture.cache.existingFileURL(for: alias)
        XCTAssertEqual(replacement, location.mediaURL)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 0)
    }

    func testCancelAllWhileCorruptRemovalIsPausedDoesNotRestartDownload() async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let recoveryFinished = DownloadableMediaAsyncRequest<Void>()
        let fixture = try makeControlledCacheFixture(
            beforeCorruptFileRemoval: {
                await gate.pause()
            },
            afterCorruptFileRecovery: {
                recoveryFinished.finish(())
            }
        )
        let descriptor = makeDescriptor(name: "cancel-paused-corrupt-removal")
        let location = fixture.layout.location(for: descriptor)
        let store = DownloadableMediaDiskStore(layout: fixture.layout)
        let stagedURL = try makeStagedFile(
            Data("corrupt".utf8),
            name: "cancel-paused-corrupt-removal",
            layout: fixture.layout
        )
        let finalization = await store.finalizeDownload(
            at: stagedURL,
            location: location,
            sourceURL: descriptor.url
        )
        XCTAssertTrue(finalization.succeeded)
        let existingURL = await fixture.cache.existingFileURL(
            for: descriptor
        )
        XCTAssertEqual(
            existingURL,
            location.mediaURL
        )

        let imageCompletion = DownloadableMediaAsyncRequest<Bool>()
        let imageTask = Task { @MainActor in
            let image = await fixture.cache.image(for: descriptor)
            imageCompletion.finish(image == nil)
        }
        addTeardownBlock {
            imageTask.cancel()
            await gate.resume()
        }
        try await waitForControlledEvent("cancel-paused corrupt decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let didCompleteDecode = await fixture.decoder.completeNext(
            with: DownloadableMediaDecodedImageTransfer(image: nil)
        )
        XCTAssertTrue(didCompleteDecode)
        try await waitForControlledEvent("paused corrupt removal") {
            await gate.waitUntilPaused()
        }

        fixture.cache.cancelAllDownloads()
        let didFinishNil = try await waitForControlledEvent(
            "cancelled paused-corrupt image request"
        ) {
            await withTaskCancellationHandler {
                await imageCompletion.wait()
            } onCancel: {
                imageCompletion.cancel(returning: false)
            }
        }
        XCTAssertTrue(didFinishNil)

        await gate.resume()
        try await waitForControlledEvent("corrupt recovery completion") {
            await withTaskCancellationHandler {
                await recoveryFinished.wait()
            } onCancel: {
                recoveryFinished.cancel(returning: ())
            }
        }

        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertFalse(
            fixture.cache.hasForegroundFileWorkForTesting(for: descriptor)
        )
        XCTAssertFalse(
            fixture.cache.hasScheduledFileWorkForTesting(for: descriptor)
        )
        let downloaderSnapshot = await fixture.downloader.snapshot()
        XCTAssertTrue(downloaderSnapshot.startedRequestIDs.isEmpty)
    }

    func testRemovalDuringDownloadFinalizationFailsSharedFileAndImageRequests() async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let fixture = try makeControlledCacheFixture(
            beforeDownloadFinalizationCommit: { await gate.pause() }
        )
        addTeardownBlock { await gate.resume() }
        let descriptor = makeDescriptor(name: "removed-during-finalization")
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("file download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let imageTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("image request joins download") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("finalized".utf8)
        )
        XCTAssertTrue(didCompleteDownload)
        try await waitForControlledEvent("paused finalization") {
            await gate.waitUntilPaused()
        }

        await fixture.cache.removeCachedFileForTesting(for: descriptor)
        await gate.resume()

        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "removed file request completion"
        )
        let image = try await waitForControlledTaskValue(
            imageTask,
            event: "removed image request completion"
        )
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertNil(fileURL)
        XCTAssertNil(image)
        XCTAssertEqual(decodeCount, 0)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: descriptor))
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
    }

    func testCancellationDuringDownloadFinalizationDoesNotRestoreDemand() async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let finalizationFinished = DownloadableMediaAsyncRequest<Void>()
        let fixture = try makeControlledCacheFixture(
            beforeDownloadFinalizationCommit: {
                await gate.pause()
            }
        )
        _ = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
            queue: nil
        ) { notification in
            guard let change = notification.object
                as? DownloadableMediaCacheFileAvailabilityChange,
                  change == .becameAvailable else {
                return
            }
            finalizationFinished.finish(())
        }
        addTeardownBlock {
            await gate.resume()
        }
        let descriptor = makeDescriptor(name: "cancel-during-finalization")
        let firstTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("finalization download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let secondTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("shared finalization demand") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 2
            )
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("finalized".utf8)
        )
        XCTAssertTrue(didCompleteDownload)
        try await waitForControlledEvent("paused finalization") {
            await gate.waitUntilPaused()
        }

        firstTask.cancel()
        let firstImage = try await waitForControlledTaskValue(
            firstTask,
            event: "individually cancelled finalization request"
        )
        XCTAssertNil(firstImage)
        try await waitForControlledEvent("individual finalization cancellation") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 1
            )
        }

        fixture.cache.cancelAllDownloads()
        let secondImage = try await waitForControlledTaskValue(
            secondTask,
            event: "global finalization request completion"
        )
        XCTAssertNil(secondImage)
        try await waitForControlledEvent("global finalization cancellation") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }
        await gate.resume()
        try await waitForControlledEvent("finalization completion") {
            await withTaskCancellationHandler {
                await finalizationFinished.wait()
            } onCancel: {
                finalizationFinished.cancel(returning: ())
            }
        }
        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertFalse(
            fixture.cache.hasScheduledFileWorkForTesting(for: descriptor)
        )
        let decodeCount = await fixture.decoder.startedDecodeCount()
        XCTAssertEqual(decodeCount, 0)
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs, [requestID])
    }

    func testDownloadConcurrencyIsLimitedToFour() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptors = (0..<5).map {
            makeDescriptor(
                name: "download-cap-\($0)",
                collectionId: "download-cap",
                tokenIndex: $0
            )
        }
        let tasks = descriptors.map { descriptor in
            Task { @MainActor in
                await fixture.cache.file(for: descriptor)
            }
        }
        defer { tasks.forEach { $0.cancel() } }

        try await waitForControlledEvent("four concurrent downloads") {
            await fixture.downloader.waitForStartedRequestCount(4)
        }
        var snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 4)
        XCTAssertEqual(snapshot.activeRequestCount, 4)

        let didCompleteFirstDownload = await fixture.downloader.succeed(
            requestID: snapshot.startedRequestIDs[0],
            data: Data("first".utf8)
        )
        XCTAssertTrue(didCompleteFirstDownload)
        try await waitForControlledEvent("fifth queued download") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 5)
        XCTAssertEqual(snapshot.activeRequestCount, 4)

        for requestID in snapshot.activeRequestIDs {
            let didCompleteDownload = await fixture.downloader.succeed(
                requestID: requestID,
                data: Data(requestID.uuidString.utf8)
            )
            XCTAssertTrue(didCompleteDownload)
        }
        for task in tasks {
            let fileURL = try await waitForControlledTaskValue(
                task,
                event: "concurrent file request completion"
            )
            XCTAssertNotNil(fileURL)
        }

        let finalSnapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(finalSnapshot.activeRequestCount, 0)
    }

    private func occupyDownloadSlots(
        in fixture: ControlledCacheFixture
    ) async throws -> CollectionCatalogDownloadableMediaDescriptor {
        let capacity = DownloadableMediaDownloadScheduler.maximumConcurrentDownloads
        let blockers = (1...capacity).map {
            makeDescriptor(name: "held-\($0)", collectionId: "download-blockers", tokenIndex: $0)
        }
        let active = blockers.map { item in Task { await fixture.cache.file(for: item) } }
        addTeardownBlock { active.forEach { $0.cancel() } }
        try await waitForControlledEvent("all download slots occupied") {
            await fixture.downloader.waitForStartedRequestCount(capacity)
        }
        return blockers[0]
    }

    private func freeDownloadSlot(
        _ blocker: CollectionCatalogDownloadableMediaDescriptor, in fixture: ControlledCacheFixture
    ) async throws {
        let request = await fixture.downloader.startedRequest(for: blocker.url)
        let id = try XCTUnwrap(request?.id)
        await fixture.downloader.fail(requestID: id)
        try await waitForDownloadToFinish(blocker, in: fixture.cache)
    }

    private func waitForQueuedMiss(
        _ item: CollectionCatalogDownloadableMediaDescriptor, in cache: DownloadableMediaCache
    ) async throws {
        try await waitForControlledEvent("missing file queued in foreground") {
            while await !cache.hasForegroundFileWorkForTesting(for: item) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    private func completeQueuedDownload(
        for item: CollectionCatalogDownloadableMediaDescriptor, in fixture: ControlledCacheFixture,
        data: Data, at index: Int = DownloadableMediaDownloadScheduler.maximumConcurrentDownloads
    ) async throws {
        try await waitForControlledEvent("replacement started") {
            await fixture.downloader.waitForStartedRequestCount(index + 1)
        }
        let replacement = await fixture.downloader.startedRequest(at: index)
        XCTAssertEqual(replacement.sourceURL, item.url)
        let installed = await fixture.downloader.succeed(requestID: replacement.id, data: data)
        XCTAssertTrue(installed)
    }

    func testQueuedFileDisappearingAfterDiscoveryIsDownloadedBeforeDelivery() async throws {
        let fixture = try makeControlledCacheFixture()
        let blocker = try await occupyDownloadSlots(in: fixture)
        let item = makeAnimatedDescriptor(name: "evicted", collectionId: "queued-discovery", tokenIndex: 0)
        let request = Task { await fixture.cache.file(for: item) }
        defer { request.cancel() }
        try await waitForQueuedMiss(item, in: fixture.cache)

        let location = fixture.layout.location(for: item)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let indexed = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(indexed, location.mediaURL)
        try FileManager.default.removeItem(at: location.mediaURL)

        try await freeDownloadSlot(blocker, in: fixture)
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 1)
        try await completeQueuedDownload(for: item, in: fixture, data: Data([2]))
        let delivered = try await waitForControlledTaskValue(request, event: "queued replacement")
        XCTAssertEqual(delivered, location.mediaURL)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([2]))
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 0)
    }

    func testQueuedWindowNotifiesImageRecoveryWhenAnotherKeyDownloadsTheFile() async throws {
        let fixture = try makeControlledCacheFixture()
        let cache = fixture.cache
        let blocker = try await occupyDownloadSlots(in: fixture)
        let item = makeDescriptor(name: "original", collectionId: "sample/alias", tokenIndex: 0)
        let alias = makeDescriptor(name: "original", collectionId: "sample:alias", tokenIndex: 0)
        let original = makeImage(.purple)
        let recovered = expectation(description: "Recovered original replaces the fallback")
        let recovery = PlayerStaticImageRecovery(cache: cache)
        recovery.start(for: item) { image in
            XCTAssertTrue(image === original)
            recovered.fulfill()
        }
        defer { recovery.cancel() }

        cache.prepareWindow(.init(
            currentDescriptor: item, descriptors: [item], decodedDescriptors: [],
            adjacentDescriptor: nil, includesCurrentInDecodedDescriptors: false
        ), ownerId: UUID())
        try await cache.waitForWindowWorkForTesting()
        XCTAssertTrue(cache.hasScheduledFileWorkForTesting(for: item))

        let discovery = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: fixture.notificationCenter
        )
        discovery.handler = { notification in
            notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable
                && cache.fileAvailabilityChange(notification, affects: item)
                && !cache.fileAvailabilityChange(notification, affects: alias)
        }
        let download = Task { await cache.file(for: alias) }
        defer { download.cancel() }
        try await waitForQueuedMiss(alias, in: cache)
        try await freeDownloadSlot(blocker, in: fixture)
        try await completeQueuedDownload(for: alias, in: fixture, data: XCTUnwrap(original.pngData()))
        await fulfillment(of: [discovery], timeout: 2)
        try await waitForControlledEvent("recovery decode") { await fixture.decoder.waitForStartedDecodeCount(1) }
        let decoded = await fixture.decoder.completeNext(with: .init(image: original))
        XCTAssertTrue(decoded)
        await fulfillment(of: [recovered], timeout: 2)
        let transfers = await fixture.downloader.snapshot()
        XCTAssertEqual(transfers.startedRequestIDs.count, DownloadableMediaDownloadScheduler.maximumConcurrentDownloads + 1)
    }

    func testFileDiscoveredWhileQueuedSatisfiesFileAndImageRequestsWithoutDownloading() async throws {
        try await verifyQueuedCacheHit(corrupt: false)
    }

    func testCorruptFileDiscoveredWhileQueuedAllowsOneReplacementDownload() async throws {
        try await verifyQueuedCacheHit(corrupt: true)
    }

    func testQueuedDecodeWaitsForLastLeaseAcrossCacheKeys() async throws {
        try await verifyQueuedCacheHit(corrupt: true, leaseAlias: true)
    }

    private func verifyQueuedCacheHit(corrupt: Bool, leaseAlias: Bool = false) async throws {
        let retained = XCTestExpectation(description: "Queued decode deferred cleanup for a leased alias")
        let fixture = try makeControlledCacheFixture(afterRetainedDecodeFailure: { retained.fulfill() })
        let capacity = DownloadableMediaDownloadScheduler.maximumConcurrentDownloads
        let blocker = try await occupyDownloadSlots(in: fixture)
        let item = makeDescriptor(name: "discovered", collectionId: "queued-discovery", tokenIndex: 0)
        var files = [Task<URL?, Never>]()
        defer { files.forEach { $0.cancel() } }
        for _ in 0..<2 {
            files.append(Task { await fixture.cache.file(for: item) })
            try await waitForQueuedMiss(item, in: fixture.cache)
            fixture.cache.prioritizeForegroundImageForTesting(blocker, requiredDecodeVariant: .full)
        }
        let image = Task { await fixture.cache.image(for: item) }
        defer { image.cancel() }
        try await waitForQueuedMiss(item, in: fixture.cache)
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 2)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 1)

        let location = fixture.layout.location(for: item)
        let expected = makeImage(.orange)
        let data = try XCTUnwrap(expected.pngData())
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try (corrupt ? Data([0]) : data).write(to: location.mediaURL)
        let discovered = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(discovered, location.mediaURL)
        let alias = makeDescriptor(name: "discovered", collectionId: "queued/discovery", tokenIndex: 0)
        let lease = leaseAlias ? fixture.cache.fileLease(for: alias) : nil
        defer { lease?.release() }
        try await freeDownloadSlot(blocker, in: fixture)

        for file in files {
            let result = try await waitForControlledTaskValue(file, event: "queued caller receives local file")
            XCTAssertEqual(result, location.mediaURL)
        }
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 0)
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: item))
        try await waitForControlledEvent("decode of discovered file") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        XCTAssertTrue(fixture.cache.hasForegroundWorkForTesting(for: item))
        if corrupt {
            let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: location.mediaURL))
            let failed = await fixture.decoder.completeNext(with: .init(image: nil))
            XCTAssertTrue(failed)
            if let lease {
                await fulfillment(of: [retained], timeout: 2)
                XCTAssertEqual(fixture.cache.fileGeneration(for: location.mediaURL), generation)
                let other = fixture.cache.fileLease(for: item)
                other.release()
                await fixture.cache.waitForFileLeaseCountForTesting(for: item, expectedCount: 0)
                XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([0]))
                XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: item))
                lease.release()
            }
            try await completeQueuedDownload(for: item, in: fixture, data: data)
            try await waitForControlledEvent("decode of replacement") {
                await fixture.decoder.waitForStartedDecodeCount(2)
            }
        }
        let completed = await fixture.decoder.completeNext(with: .init(image: expected))
        XCTAssertTrue(completed)
        let result = try await waitForControlledTaskValue(image, event: "queued caller receives decoded image")
        XCTAssertTrue(result === expected)
        XCTAssertTrue(fixture.cache.cachedDecodedImage(for: item) === expected)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 0)
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: item))
        let decodedURLs = await fixture.decoder.startedDecodeFileURLs()
        XCTAssertEqual(decodedURLs, Array(repeating: location.mediaURL, count: corrupt ? 2 : 1))
        let downloads = await fixture.downloader.snapshot()
        XCTAssertEqual(downloads.startedRequestIDs.count, corrupt ? capacity + 1 : capacity)
    }

    func testPrefetchWaitsForCachedForegroundDecode() async throws {
        try await assertPrefetchWaitsForForegroundDecode(cached: true)
    }

    func testPrefetchWaitsForDownloadedForegroundDecode() async throws {
        try await assertPrefetchWaitsForForegroundDecode(cached: false)
    }

    private func assertPrefetchWaitsForForegroundDecode(cached: Bool) async throws {
        let fixture = try makeControlledCacheFixture()
        let current = makeDescriptor(name: "current", collectionId: "decode", tokenIndex: 0)
        let neighbor = makeDescriptor(name: "neighbor", collectionId: "decode", tokenIndex: 1)
        if cached {
            let location = fixture.layout.location(for: current)
            try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
            try Data([1]).write(to: location.mediaURL)
        }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: current,
                descriptors: [current, neighbor],
                decodedDescriptors: [current],
                adjacentDescriptor: neighbor
            ),
            ownerId: UUID()
        )
        if !cached {
            try await waitForControlledEvent("current download") {
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            let first = await fixture.downloader.startedRequest(at: 0)
            XCTAssertEqual(first.sourceURL, current.url)
            let succeeded = await fixture.downloader.succeed(requestID: first.id, data: Data([1]))
            XCTAssertTrue(succeeded)
        }

        try await waitForControlledEvent("current decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: neighbor))
        let before = await fixture.downloader.startedRequest(for: neighbor.url)
        XCTAssertNil(before)

        let completed = await fixture.decoder.completeNext(with: .init(image: makeImage(.orange)))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("neighbor download") {
            await fixture.downloader.waitForStartedRequestCount(cached ? 1 : 2)
        }
        let after = await fixture.downloader.startedRequest(for: neighbor.url)
        XCTAssertEqual(after?.priority, 0.5)
    }

    func testForegroundDemandPromotesAndRestoresWindowPrefetchPriority() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let collectionID = "priority-window"
        let foregroundDescriptor = makeAnimatedDescriptor(
            name: "priority-foreground",
            collectionId: collectionID,
            tokenIndex: 0
        )
        let prefetchDescriptor = makeAnimatedDescriptor(
            name: "priority-prefetch",
            collectionId: collectionID,
            tokenIndex: 1
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: foregroundDescriptor,
                descriptors: [foregroundDescriptor, prefetchDescriptor],
                decodedDescriptors: [],
                adjacentDescriptor: prefetchDescriptor
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("foreground window download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let foregroundStartedRequest = await fixture.downloader.startedRequest(
            for: foregroundDescriptor.url
        )
        let foregroundRequest = try XCTUnwrap(foregroundStartedRequest)

        XCTAssertEqual(foregroundRequest.priority, 1)
        let didCompleteForeground = await fixture.downloader.succeed(
            requestID: foregroundRequest.id,
            data: Data("foreground".utf8)
        )
        XCTAssertTrue(didCompleteForeground)
        try await waitForControlledEvent("window prefetch download") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let prefetchStartedRequest = await fixture.downloader.startedRequest(
            for: prefetchDescriptor.url
        )
        let prefetchRequest = try XCTUnwrap(prefetchStartedRequest)
        XCTAssertEqual(prefetchRequest.priority, 0.5)

        let demandTask = Task { @MainActor in
            await fixture.cache.file(for: prefetchDescriptor)
        }
        let optionalPromotionEvent = try await waitForControlledEvent(
            "foreground demand promotion"
        ) {
            await fixture.downloader.waitForEffectivePriority(
                1,
                requestID: prefetchRequest.id,
                afterRevision: 0
            )
        }
        let promotionEvent = try XCTUnwrap(optionalPromotionEvent)

        demandTask.cancel()
        let cancelledDemandURL = try await waitForControlledTaskValue(
            demandTask,
            event: "cancelled priority demand"
        )
        XCTAssertNil(cancelledDemandURL)
        let optionalRestorationEvent = try await waitForControlledEvent(
            "prefetch priority restoration"
        ) {
            await fixture.downloader.waitForEffectivePriority(
                0.5,
                requestID: prefetchRequest.id,
                afterRevision: promotionEvent.effectiveRevision
            )
        }
        let restorationEvent = try XCTUnwrap(optionalRestorationEvent)

        XCTAssertEqual(promotionEvent.priority, 1)
        XCTAssertEqual(promotionEvent.effectivePriority, 1)
        XCTAssertGreaterThan(promotionEvent.effectiveRevision, 0)
        XCTAssertEqual(restorationEvent.priority, 0.5)
        XCTAssertEqual(restorationEvent.effectivePriority, 0.5)
        XCTAssertGreaterThan(
            restorationEvent.effectiveRevision,
            promotionEvent.effectiveRevision
        )
    }

    private func prepareSingleNoun(
        in cache: DownloadableMediaCache
    ) throws -> CollectionCatalogDownloadableMediaDescriptor {
        try CollectionTokenFixtures.prepareAll()
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns")).id
        return try XCTUnwrap(cache.prepareWindow(
            for: PlayerTokenContext(collectionId: id, tokenIndex: 0, tokenCount: 1),
            ownerId: UUID(), direction: .forward
        )).currentDescriptor
    }

    private func waitForDownloadToFinish(
        _ item: CollectionCatalogDownloadableMediaDescriptor, in cache: DownloadableMediaCache
    ) async throws {
        try await waitForControlledEvent("file work to finish") {
            while await cache.hasScheduledFileWorkForTesting(for: item) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    func testRecoveredOriginalReplacesWebFallbackAndThumbnail() async throws {
        try await checkRecoveredImage(withThumbnail: false, navigateAway: false)
        try await checkRecoveredImage(withThumbnail: true, navigateAway: false)
    }

    func testRecoveredOriginalCannotReplaceNewerPage() async throws {
        try await checkRecoveredImage(withThumbnail: true, navigateAway: true)
    }

    func testExternalDisplayPresentsRecoveredOriginal() async throws {
        try CollectionTokenFixtures.prepareAll()
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "allstarz")).id
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = try XCTUnwrap(fixture.cache.prepareWindow(
            for: .init(collectionId: id, tokenIndex: 0, tokenCount: 1), ownerId: UUID(), direction: .forward
        )).currentDescriptor
        try await waitForControlledEvent("external display download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        updateExternalDisplayToken(.empty)
        let controller = ExternalDisplayViewController(mediaCache: fixture.cache)
        controller.loadViewIfNeeded()
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        defer {
            updateExternalDisplayToken(.empty)
            controller.beginAppearanceTransition(false, animated: false)
            controller.endAppearanceTransition()
        }
        updateExternalDisplayToken(GeneratedToken(
            fullCollectionId: id, collectionName: "Allstarz", address: "", id: item.tokenId, tokenIndex: 0,
            content: .downloadable(item), displayName: "", displayTokenId: "", url: nil
        ))
        try await waitForControlledEvent("external display joins the transfer") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("external display thumbnail") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let thumbnail = await fixture.downloader.startedRequest(at: 1)
        XCTAssertEqual(thumbnail.sourceURL, CollectionCatalog.collectionBrowseThumbnailDescriptor(for: item).url)
        await fixture.downloader.fail(requestID: thumbnail.id)
        try await waitForControlledEvent("external display web fallback") { @MainActor in
            while !controller.view.subviews.contains(where: { $0 is AutoReloadingWebView && !$0.isHidden }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("external display recovery") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        let retry = await fixture.downloader.startedRequest(at: 2)
        XCTAssertEqual(retry.sourceURL, item.url)
        let downloaded = await fixture.downloader.succeed(requestID: retry.id, data: Data([1]))
        XCTAssertTrue(downloaded)
        try await waitForControlledEvent("external display decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let image = makeImage(.cyan)
        let decoded = await fixture.decoder.completeNext(with: .init(image: image))
        XCTAssertTrue(decoded)
        try await waitForControlledEvent("external display image shown") { @MainActor in
            while !controller.view.subviews.contains(where: { ($0 as? UIImageView)?.image === image && !$0.isHidden }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    private func checkRecoveredImage(withThumbnail: Bool, navigateAway: Bool) async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = DownloadableMediaDescriptor(
            collectionId: "recovery", tokenId: "0", tokenIndex: 0,
            media: .staticImage(url: URL(string: "https://cdn.lil.org/player/recovery/0.png")!, fileExtension: "png")
        )
        let thumbnail = makeDescriptor(name: "preview", collectionId: item.collectionId, tokenIndex: 0)
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: .init(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 150, height: 200))
        let preview = makeImage(.gray)
        let original = makeImage(.purple)
        let failed = expectation(description: "Original unavailable offline")
        let recovered = expectation(description: "Recovered original displayed")
        recovered.isInverted = navigateAway
        var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: fixture.cache)
        dependencies.thumbnailDescriptor = { _ in withThumbnail ? thumbnail : nil }
        if withThumbnail { fixture.cache.installDecodedImageForTesting(preview, for: thumbnail) }
        dependencies.image = { descriptor, priority in
            let image = await fixture.cache.image(for: descriptor, policy: priority)
            if image == nil { failed.fulfill() }
            return image
        }
        let coordinator = PlayerPageMediaCoordinator(
            renderer: FullscreenTokenMediaRenderer(containerView: view),
            dependencies: dependencies, notificationCenter: fixture.notificationCenter,
            onContentMetrics: { metrics, policy in
                if policy == .preserveActiveZoom {
                    XCTAssertEqual(metrics, .staticImage(original.size))
                    recovered.fulfill()
                }
            },
            hasActiveZoomTransform: { true }
        )
        fixture.cache.prepareWindow(window, ownerId: UUID())
        try await waitForControlledEvent("offline download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        coordinator.render(.downloadable(.init(item)))
        try await waitForControlledEvent("visible demand joins download") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id)
        await fulfillment(of: [failed], timeout: 3)
        let imageView = try XCTUnwrap(view.subviews.compactMap { $0 as? UIImageView }.first)
        if withThumbnail {
            XCTAssertTrue(imageView.image === preview)
        } else {
            XCTAssertTrue(imageView.isHidden)
        }
        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("replacement download") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let second = await fixture.downloader.startedRequest(at: 1)
        let downloaded = await fixture.downloader.succeed(requestID: second.id, data: Data([1]))
        XCTAssertTrue(downloaded)
        try await waitForControlledEvent("replacement decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        if navigateAway {
            coordinator.render(.downloadable(.init(thumbnail), cached: .init(image: preview, variant: .full)))
        }
        let decoded = await fixture.decoder.completeNext(with: .init(image: original))
        XCTAssertTrue(decoded)
        await fulfillment(of: [recovered], timeout: navigateAway ? 0.1 : 3)
        XCTAssertFalse(imageView.isHidden)
        XCTAssertTrue(imageView.image === (navigateAway ? preview : original))
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 2)
        coordinator.clear()
    }

    func testPlayerUsesRemoteMediaAfterWindowFailureAndRejectsLateFallbackAfterRecovery() async throws {
        try await checkWindowFallback(remoteSucceeds: false)
    }

    func testRemoteImageAndVideoPreserveZoomWhenReplacingThumbnail() async throws {
        try await checkWindowFallback(remoteSucceeds: true)
    }

    private func checkWindowFallback(remoteSucceeds: Bool) async throws {
        for isVideo in [false, true] {
            let fixture = try makeControlledCacheFixture()
            let window = try isVideo ? playerVideoWindow() : playerGIFWindow()
            let item = window.currentDescriptor
            let renderer = PageMediaRendererSpy()
            let preview = makeImage(.gray)
            var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: fixture.cache)
            dependencies.thumbnailDescriptor = { _ in self.makeDescriptor(name: "preview", collectionId: "web", tokenIndex: 0) }
            dependencies.cachedImage = { _ in preview }
            var metrics: PlayerPageMediaCoordinator.ContentMetrics?
            var policy: PlayerPageMediaCoordinator.ReplacementPolicy?
            var zoomed = false
            let coordinator = PlayerPageMediaCoordinator(
                renderer: renderer, dependencies: dependencies,
                onContentMetrics: {
                    metrics = $0
                    policy = $1
                },
                hasActiveZoomTransform: { zoomed }
            )
            defer { coordinator.clear() }
            fixture.cache.prepareWindow(window, ownerId: UUID())
            if isVideo { coordinator.render(.downloadable(.init(item))) }
            try await waitForControlledEvent("window transfer") {
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            XCTAssertTrue(renderer.inlineContents.isEmpty)
            let first = await fixture.downloader.startedRequest(at: 0)
            await fixture.downloader.fail(requestID: first.id, reason: .invalidResponse)
            try await waitForDownloadToFinish(item, in: fixture.cache)
            if !isVideo { coordinator.render(.downloadable(.init(item))) }
            try await waitForControlledEvent("remote fallback") { @MainActor in
                while renderer.inlineContents.isEmpty {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
            XCTAssertTrue(renderer.displayedImages.last === preview)
            let remote = try XCTUnwrap(renderer.inlineContents.first)
            XCTAssertEqual(remote.html, PlayerMediaRequest(item).fallbackHTML)
            let failed = await fixture.downloader.snapshot()
            XCTAssertEqual(failed.startedRequestIDs, [first.id])
            if remoteSucceeds {
                XCTAssertEqual(metrics, .staticImage(preview.size))
                zoomed = true
                let presented = await remote.succeed()
                XCTAssertTrue(presented)
                XCTAssertEqual(metrics, .viewport)
                XCTAssertEqual(policy, .preserveActiveZoom)
                XCTAssertNil(renderer.retry)
                continue
            }
            await remote.fail()
            let retry = try XCTUnwrap(renderer.retry)
            retry()
            retry()
            try await waitForControlledEvent("explicit retry") {
                await fixture.downloader.waitForStartedRequestCount(2)
            }
            let second = await fixture.downloader.startedRequest(at: 1)
            let local = expectation(description: "Local media replaces the failed fallback")
            renderer.onLocalContent = { local.fulfill() }
            let downloaded = await fixture.downloader.succeed(requestID: second.id, data: Data([1]))
            XCTAssertTrue(downloaded)
            await fulfillment(of: [local], timeout: 3)
            let stale = await remote.succeed()
            XCTAssertFalse(stale)
            let accepted = await renderer.localContents.last?.succeed()
            XCTAssertEqual(accepted, true)
            let complete = await fixture.downloader.snapshot()
            XCTAssertEqual(complete.startedRequestIDs, [first.id, second.id])
        }
    }

    func testLocalVideoFailureDuringReplacementPreparationResumesFromNewGeneration() async throws {
        let fixture = try makeControlledCacheFixture()
        let cache = fixture.cache
        let window = try playerVideoWindow()
        let item = window.currentDescriptor
        let owner = UUID()
        let location = fixture.layout.location(for: item)
        let movie = try await PlayerVideoFixture.make(frameCount: 36)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try movie.write(to: location.mediaURL)
        let indexed = await cache.existingFileURL(for: item)
        XCTAssertEqual(indexed, location.mediaURL)
        let originalGeneration = try XCTUnwrap(cache.fileGeneration(for: location.mediaURL))
        cache.prepareWindow(window, ownerId: owner)
        try await cache.waitForWindowWorkForTesting()

        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        var awaitingReplacement = true
        let media = PlayerLocalMedia.Sources.live(cache: cache, fitsHTMLToViewport: false) { url, descriptor in
            if awaitingReplacement, cache.fileGeneration(for: url) != originalGeneration {
                awaitingReplacement = false
                await gate.pause()
                XCTAssertFalse(Task.isCancelled)
            }
            return await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
        }
        let renderer = PageMediaRendererSpy()
        let initial = expectation(description: "Original video requested")
        let measured = expectation(description: "Original video metadata loaded")
        let player = PlayerPageMediaCoordinator(
            renderer: renderer, dependencies: .init(
                thumbnailDescriptor: { _ in nil }, cachedImage: { _ in nil },
                image: { _, _ in nil }, imageSize: { _ in nil }, media: media
            ),
            onContentMetrics: { _, policy in
                if policy == .deferWhileZooming, renderer.localContents.count == 1 { measured.fulfill() }
            },
            hasActiveZoomTransform: { false }
        )
        defer { player.clear() }
        renderer.onLocalContent = { initial.fulfill() }
        player.render(.downloadable(.init(item)))
        await fulfillment(of: [initial, measured], timeout: 5)
        let playing = try await XCTUnwrap(renderer.localContents.first).succeed()
        XCTAssertTrue(playing)
        let originalFailure = try XCTUnwrap(renderer.onVideoFailure)

        let replacement = expectation(description: "New local video requested")
        renderer.onLocalContent = { replacement.fulfill() }
        try FileManager.default.removeItem(at: location.mediaURL)
        cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("replacement transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let transfer = await fixture.downloader.startedRequest(at: 0)
        let saved = await fixture.downloader.succeed(requestID: transfer.id, data: movie)
        XCTAssertTrue(saved)
        try await waitForControlledEvent("reading replacement metadata") { await gate.waitUntilPaused() }
        let generation = try XCTUnwrap(cache.fileGeneration(for: location.mediaURL))
        XCTAssertNotEqual(generation, originalGeneration)
        originalFailure(.init(position: 3.5, isStall: false))
        originalFailure(.init(position: 4, isStall: false))
        await gate.resume()
        await fulfillment(of: [replacement], timeout: 3)
        let current = try XCTUnwrap(renderer.localContents.last)
        XCTAssertEqual(current.html, DownloadableTokenHTML.createVideoHTML(
            videoURL: location.mediaURL.absoluteString, startTime: 3.5
        ))
        let resumed = await current.succeed()
        XCTAssertTrue(resumed)
        originalFailure(.init(position: 4, isStall: false))
        XCTAssertEqual(renderer.localContents.count, 2)
        XCTAssertTrue(renderer.inlineContents.isEmpty)
        XCTAssertNil(renderer.retry)
        let transfers = await fixture.downloader.snapshot()
        XCTAssertEqual(transfers.startedRequestIDs, [transfer.id])
    }

    func testStallDownloadKeepsARecoveredStreamPlaying() async throws {
        try await checkPlayerVideoRecovery(.recovered)
    }

    func testStallDownloadResumesAtTheLatestPlaybackError() async throws {
        try await checkPlayerVideoRecovery(.streamError)
    }

    func testStreamErrorRestoresCachedPreviewWhileStallDownloadContinues() async throws {
        try await checkPlayerVideoRecovery(.streamError, zoomedPreview: makeImage(.gray))
    }

    func testStallReacquiresEvictedVideoAtTheStalledPosition() async throws {
        try await checkPlayerVideoRecovery(.evictedFile)
    }

    func testStreamErrorReacquiresEvictedVideoAtTheFailedPosition() async throws {
        try await checkPlayerVideoRecovery(.evictedOnError, zoomedPreview: makeImage(.gray))
    }

    func testStreamErrorOnlyReplacesPreviouslyFailedVideoIfMissing() async throws {
        for evicted in [false, true] {
            let fixture = try makeControlledCacheFixture()
            let window = try playerVideoWindow()
            let item = window.currentDescriptor
            let url = try await indexMediaFile(for: item, in: fixture)
            fixture.cache.prepareWindow(window, ownerId: UUID())
            try await fixture.cache.waitForWindowWorkForTesting()
            let renderer = PageMediaRendererSpy()
            let player = mediaPlayer(cache: fixture.cache, renderer: renderer)
            defer { player.clear() }
            let initial = expectation(description: "Original cached video")
            renderer.onLocalContent = { initial.fulfill() }
            player.render(.downloadable(.init(item)))
            await fulfillment(of: [initial], timeout: 3)
            let original = try XCTUnwrap(renderer.localContents.first)
            await original.fail()
            let remote = try XCTUnwrap(renderer.inlineContents.first)
            let playing = await remote.succeed()
            XCTAssertTrue(playing)
            if evicted { try FileManager.default.removeItem(at: url) }
            XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), url)
            try XCTUnwrap(renderer.onVideoFailure)(.init(position: 2, isStall: false))
            try await waitForControlledEvent("Replacement or Retry") { @MainActor in
                while renderer.retry == nil && !fixture.cache.hasScheduledFileWorkForTesting(for: item) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
            XCTAssertEqual(renderer.localContents.count, 1)
            XCTAssertEqual(renderer.retry == nil, evicted)
            XCTAssertEqual(fixture.cache.hasScheduledFileWorkForTesting(for: item), evicted)
            if evicted {
                try await waitForControlledEvent("Video replacement") {
                    await fixture.downloader.waitForStartedRequestCount(1)
                }
                let replacement = expectation(description: "Replacement resumed")
                renderer.onLocalContent = { replacement.fulfill() }
                let transfer = await fixture.downloader.startedRequest(at: 0)
                let saved = await fixture.downloader.succeed(requestID: transfer.id, data: Data([1]))
                XCTAssertTrue(saved)
                await fulfillment(of: [replacement], timeout: 3)
                XCTAssertEqual(renderer.localContents.last?.html, DownloadableTokenHTML.createVideoHTML(
                    videoURL: url.absoluteString, startTime: 2
                ))
            }
        }
    }

    func testStallReusesCachedVideoWithoutAnotherTransfer() async throws {
        try await checkPlayerVideoRecovery(.cachedFile)
    }

    func testStallPreservesZoomWhenSwitchingFromStreamToCachedVideo() async throws {
        try await checkPlayerVideoRecovery(.cachedFile, zoomedPreview: makeImage(.gray))
    }

    func testFailedStallDownloadAllowsOneManualRetryAtTheStalledPosition() async throws {
        try await checkPlayerVideoRecovery(.manualRetry)
    }

    private enum VideoRecoveryOutcome {
        case recovered, streamError, evictedFile, evictedOnError, cachedFile, manualRetry
    }

    private func playerWindow(for item: PlayerMediaDescriptor) throws -> PlayerDownloadableMediaWindow {
        try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: .init(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
    }

    private func playerGIFWindow() throws -> PlayerDownloadableMediaWindow {
        try playerWindow(for: makeAnimatedDescriptor(name: "motion", collectionId: "web", tokenIndex: 0))
    }

    private func playerVideoWindow() throws -> PlayerDownloadableMediaWindow {
        try playerWindow(for: PlayerMediaDescriptor(
            collectionId: "web", tokenId: "0", tokenIndex: 0,
            media: .video(url: URL(string: "https://cdn.lil.org/player/test/0.mp4")!, fileExtension: "mp4")
        ))
    }

    private func checkPlayerVideoRecovery(_ outcome: VideoRecoveryOutcome, zoomedPreview: UIImage? = nil) async throws {
        let fixture = try makeControlledCacheFixture()
        let window = try playerVideoWindow()
        let item = window.currentDescriptor
        let renderer = PageMediaRendererSpy()
        var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: fixture.cache)
        let thumbnail = makeDescriptor(name: "preview", collectionId: "web", tokenIndex: 0)
        dependencies.thumbnailDescriptor = { _ in zoomedPreview == nil ? nil : thumbnail }
        dependencies.cachedImage = { _ in zoomedPreview }
        var zoomed = false
        var restoredPreview = false
        let player = PlayerPageMediaCoordinator(
            renderer: renderer, dependencies: dependencies,
            onContentMetrics: { metrics, policy in
                guard zoomed, let zoomedPreview else { return }
                XCTAssertNotEqual(policy, .reset)
                if metrics == .staticImage(zoomedPreview.size) {
                    XCTAssertEqual(policy, .preserveActiveZoom)
                    restoredPreview = true
                }
            },
            hasActiveZoomTransform: { zoomed }
        )
        defer { player.clear() }
        fixture.cache.prepareWindow(window, ownerId: UUID())
        player.render(.downloadable(.init(item)))
        func transfer(_ index: Int) async throws -> UUID {
            try await waitForControlledEvent("video transfer \(index)") {
                await fixture.downloader.waitForStartedRequestCount(index + 1)
            }
            return await fixture.downloader.startedRequest(at: index).id
        }
        let initial = try await transfer(0)
        await fixture.downloader.fail(requestID: initial, reason: .invalidResponse)
        try await waitForControlledEvent("video fallback") { @MainActor in
            while renderer.inlineContents.isEmpty {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let playing = try await XCTUnwrap(renderer.inlineContents.first).succeed()
        XCTAssertTrue(playing)
        zoomed = zoomedPreview != nil
        let evicted = outcome == .evictedFile || outcome == .evictedOnError
        if evicted || outcome == .cachedFile {
            let url = try await indexMediaFile(for: item, in: fixture)
            if evicted {
                try FileManager.default.removeItem(at: url)
                XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), url)
            }
        }
        let finished = expectation(description: "Recovery completed")
        let offeredRetry = outcome == .manualRetry ? expectation(description: "Stall rechecked") : nil
        renderer.onStallCheck = { position, complete in
            XCTAssertNotEqual(outcome, .streamError)
            XCTAssertNotEqual(outcome, .evictedOnError)
            XCTAssertEqual(position, 3.5)
            complete(outcome == .recovered ? nil : position)
            if outcome == .recovered { finished.fulfill() }
            offeredRetry?.fulfill()
        }
        renderer.onLocalContent = { finished.fulfill() }
        let interrupted = try XCTUnwrap(renderer.onVideoFailure)
        let interruption = PlayerVideoInterruption(position: 3.5, isStall: outcome != .evictedOnError)
        let previousImages = renderer.displayedImages.count
        interrupted(interruption)
        interrupted(interruption)
        if outcome != .cachedFile {
            var attempt = try await transfer(1)
            XCTAssertNil(renderer.retry)
            if outcome == .evictedOnError {
                XCTAssertEqual(renderer.displayedImages.count, previousImages + 1)
                XCTAssertTrue(renderer.displayedImages.last === zoomedPreview)
            }
            if let offeredRetry {
                await fixture.downloader.fail(requestID: attempt, reason: .invalidResponse)
                await fulfillment(of: [offeredRetry], timeout: 3)
                let retry = try XCTUnwrap(renderer.retry)
                retry()
                retry()
                renderer.onVideoProgress?()
                attempt = try await transfer(2)
            } else if outcome == .streamError {
                XCTAssertEqual(renderer.displayedImages.count, previousImages)
                try XCTUnwrap(renderer.onVideoFailure)(.init(position: 7, isStall: false))
                if let zoomedPreview {
                    XCTAssertEqual(renderer.displayedImages.count, previousImages + 1)
                    XCTAssertTrue(renderer.displayedImages.last === zoomedPreview)
                }
                XCTAssertNil(renderer.retry)
            }
            let saved = await fixture.downloader.succeed(requestID: attempt, data: Data([1]))
            XCTAssertTrue(saved)
        }
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(restoredPreview, zoomed)
        if outcome == .recovered {
            XCTAssertTrue(renderer.localContents.isEmpty)
            XCTAssertNil(renderer.retry)
        } else {
            let url = try XCTUnwrap(fixture.cache.knownLocalFileURL(for: item))
            XCTAssertEqual(renderer.localContents.last?.html, DownloadableTokenHTML.createVideoHTML(
                videoURL: url.absoluteString, startTime: outcome == .streamError ? 7 : 3.5
            ))
        }
        XCTAssertEqual(renderer.inlineContents.count, 1)
        let transfers = await fixture.downloader.snapshot()
        let expectedTransfers = switch outcome {
        case .cachedFile: 1
        case .manualRetry: 3
        default: 2
        }
        XCTAssertEqual(transfers.startedRequestIDs.count, expectedTransfers)
    }

    private func playerHTMLWindow() throws -> PlayerDownloadableMediaWindow {
        try playerWindow(for: PlayerMediaDescriptor(
            collectionId: "web", tokenId: "0", tokenIndex: 0,
            media: .html(url: URL(string: "https://cdn.lil.org/player/test/0.html")!, fileExtension: "html")
        ))
    }

    private func indexMediaFile(
        for item: PlayerMediaDescriptor, in fixture: ControlledCacheFixture, data: Data = Data([0])
    ) async throws -> URL {
        let location = fixture.layout.location(for: item)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try data.write(to: location.mediaURL)
        let indexed = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(indexed, location.mediaURL)
        return location.mediaURL
    }

    private func cachedHTMLPage(in fixture: ControlledCacheFixture) async throws -> (
        item: PlayerMediaDescriptor, window: PlayerDownloadableMediaWindow, version: PlayerMediaFileVersion
    ) {
        let window = try playerHTMLWindow()
        let item = window.currentDescriptor
        let url = try await indexMediaFile(for: item, in: fixture, data: Data("<html><body>Original</body></html>".utf8))
        let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
        let version = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item).withGeneration(generation)
        return (item, window, version)
    }

    private func mediaPlayer(
        cache: DownloadableMediaCache, renderer: PageMediaRendererSpy,
        fileVersion: @escaping (URL, PlayerMediaDescriptor) async -> PlayerMediaFileVersion = PlayerMediaFileVersion.load
    ) -> PlayerPageMediaCoordinator {
        PlayerPageMediaCoordinator(
            renderer: renderer,
            dependencies: .init(
                thumbnailDescriptor: { _ in nil }, cachedImage: { _ in nil },
                image: { _, _ in nil }, imageSize: { _ in nil },
                media: .live(cache: cache, fitsHTMLToViewport: false, fileVersion: fileVersion)
            ),
            onContentMetrics: { _, _ in }, hasActiveZoomTransform: { false }
        )
    }

    func testInitialHTMLLoadReacquiresFileEvictedDuringPreparation() async throws {
        try await checkHTMLEviction(.initialPreparation)
    }

    func testInitialHTMLLoadOffersRetryIfReplacementAlsoDisappears() async throws {
        try await checkHTMLEviction(.initialPreparation, evictReplacement: true)
    }

    func testHTMLRetryRemainsAvailableWhenReconnectDropsBeforeWindowCommit() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let cache = fixture.cache
        let window = try playerHTMLWindow()
        let item = window.currentDescriptor
        let disk = ControlledDownloadableMediaAsyncGate()
        let commit = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock {
            await disk.resume()
            await commit.resume()
        }
        let checked = expectation(description: "Page checked disk during reconnect")
        checked.assertForOverFulfill = false
        let live = PlayerLocalMedia.Sources.live(cache: cache, fitsHTMLToViewport: false)
        let media = PlayerLocalMedia.Sources(
            cache: cache, knownFile: live.knownFile,
            existingFile: { descriptor in
                await disk.pause()
                let url = await live.existingFile(descriptor)
                checked.fulfill()
                return url
            },
            fileVersion: live.fileVersion, videoSize: live.videoSize, document: live.document
        )
        let renderer = PageMediaRendererSpy()
        let player = PlayerPageMediaCoordinator(
            renderer: renderer,
            dependencies: .init(
                thumbnailDescriptor: { _ in nil }, cachedImage: { _ in nil },
                image: { _, _ in nil }, imageSize: { _ in nil }, media: media
            ),
            onContentMetrics: { _, _ in }, hasActiveZoomTransform: { false }
        )
        defer { player.clear() }

        cache.prepareWindow(window, ownerId: UUID())
        try await cache.waitForWindowWorkForTesting()
        try await waitForControlledEvent("offline transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        player.render(.downloadable(.init(item)))
        try await waitForControlledEvent("page disk check") { await disk.waitUntilPaused() }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id)
        try await waitForDownloadToFinish(item, in: cache)
        XCTAssertEqual(cache.windowDownloadFailure(for: item), .transport)

        cache.beforeWindowAvailabilityCommitForTesting = { await commit.pause() }
        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("reconnect snapshot") { await commit.waitUntilPaused() }
        await disk.resume()
        await fulfillment(of: [checked], timeout: 3)
        XCTAssertNil(cache.windowDownloadFailure(for: item))
        XCTAssertNil(renderer.retry)
        network.updatePath(status: .unsatisfied, restricted: true)
        await commit.resume()
        try await cache.waitForWindowWorkForTesting()
        try await waitForControlledEvent("Retry after dropped reconnect") { @MainActor in
            while renderer.retry == nil {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertFalse(cache.hasScheduledFileWorkForTesting(for: item))
        let failed = await fixture.downloader.snapshot()
        XCTAssertEqual(failed.startedRequestIDs, [first.id])

        try XCTUnwrap(renderer.retry)()
        try await waitForControlledEvent("manual retry") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let retry = await fixture.downloader.startedRequest(at: 1)
        let rendered = expectation(description: "Recovered HTML")
        renderer.onLocalContent = { rendered.fulfill() }
        let saved = await fixture.downloader.succeed(requestID: retry.id, data: Data("<body>Recovered</body>".utf8))
        XCTAssertTrue(saved)
        await fulfillment(of: [rendered], timeout: 3)
        let accepted = await renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)
    }

    func testReconnectedHTMLLoadReacquiresFileEvictedBeforePresentation() async throws {
        try await checkReconnectedFileEviction(.beforePresentation, in: playerHTMLWindow())
    }

    func testReconnectedHTMLLoadReacquiresFileEvictedDuringFirstMetadataRead() async throws {
        try await checkReconnectedFileEviction(.firstRead, in: playerHTMLWindow())
    }

    func testReconnectedHTMLLoadOffersRetryIfReplacementAlsoDisappears() async throws {
        try await checkReconnectedFileEviction(.bothReads, in: playerHTMLWindow())
    }

    private func gifData() throws -> Data {
        try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
    }

    func testReconnectedGIFReacquiresEvictedFileOnlyOnceAfterFallbackFails() async throws {
        let gif = try gifData()
        try await checkReconnectedFileEviction(.firstRead, in: playerGIFWindow(), mediaData: gif)
        try await checkReconnectedFileEviction(.bothReads, in: playerGIFWindow(), mediaData: gif)
    }

    func testReconnectedVideoReacquiresEvictedFileOnlyOnceAfterFallbackFails() async throws {
        let video = try await PlayerVideoFixture.make()
        try await checkReconnectedFileEviction(.firstRead, in: playerVideoWindow(), mediaData: video)
        try await checkReconnectedFileEviction(.bothReads, in: playerVideoWindow(), mediaData: video)
    }

    func testGIFReconnectWhileRemoteFallbackIsPending() async throws {
        try await checkPendingFallback(in: playerGIFWindow(), data: gifData())
    }

    func testVideoReconnectWhileRemoteFallbackIsPending() async throws {
        let video = try await PlayerVideoFixture.make()
        try await checkPendingFallback(in: playerVideoWindow(), data: video)
    }

    private enum PendingFallbackOutcome: CaseIterable {
        case localRecovery, remotePlayback, bothFail, remoteAfterReplacementFailure
    }

    private func checkPendingFallback(in window: PlayerDownloadableMediaWindow, data: Data) async throws {
        for outcome in PendingFallbackOutcome.allCases {
            let network = PlayerMediaNetwork()
            let fixture = try makeControlledCacheFixture(network: network)
            let item = window.currentDescriptor
            let renderer = PageMediaRendererSpy()
            let gate = ControlledDownloadableMediaAsyncGate()
            addTeardownBlock { await gate.resume() }
            let read = expectation(description: "First metadata read completed")
            var firstRead = true
            let player = mediaPlayer(cache: fixture.cache, renderer: renderer) { url, descriptor in
                if firstRead {
                    firstRead = false
                    await gate.pause()
                    XCTAssertEqual(Task.isCancelled, outcome == .remotePlayback)
                    do { try FileManager.default.removeItem(at: url) }
                    catch { XCTFail(error.localizedDescription) }
                    read.fulfill()
                }
                return await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
            }
            defer { player.clear() }
            func transfer(_ index: Int) async throws -> UUID {
                try await waitForControlledEvent("Transfer \(index) for \(outcome)") {
                    await fixture.downloader.waitForStartedRequestCount(index + 1)
                }
                return await fixture.downloader.startedRequest(at: index).id
            }

            let fallback = expectation(description: "Remote fallback requested")
            renderer.onInlineContent = { fallback.fulfill() }
            fixture.cache.prepareWindow(window, ownerId: UUID())
            player.render(.downloadable(.init(item)))
            let initial = try await transfer(0)
            await fixture.downloader.fail(requestID: initial)
            await fulfillment(of: [fallback], timeout: 3)
            let remote = try XCTUnwrap(renderer.inlineContents.first)
            network.updatePath(status: .satisfied, restricted: true)
            let reconnected = try await transfer(1)
            let saved = await fixture.downloader.succeed(requestID: reconnected, data: data)
            XCTAssertTrue(saved)
            try await waitForControlledEvent("Reconnected metadata read") { await gate.waitUntilPaused() }

            switch outcome {
            case .localRecovery, .bothFail:
                await remote.fail()
            case .remotePlayback:
                let accepted = await remote.succeed()
                XCTAssertTrue(accepted)
            case .remoteAfterReplacementFailure:
                break
            }
            XCTAssertNil(renderer.retry)
            await gate.resume()
            await fulfillment(of: [read], timeout: 3)
            if outcome != .remotePlayback {
                let replacement = try await transfer(2)
                XCTAssertNil(renderer.retry)
                if outcome == .localRecovery {
                    let rendered = expectation(description: "Replacement rendered")
                    renderer.onLocalContent = { rendered.fulfill() }
                    let restored = await fixture.downloader.succeed(requestID: replacement, data: data)
                    XCTAssertTrue(restored)
                    await fulfillment(of: [rendered], timeout: 3)
                    let accepted = await renderer.localContents.last?.succeed()
                    XCTAssertEqual(accepted, true)
                } else {
                    await fixture.downloader.fail(requestID: replacement)
                    if outcome == .bothFail {
                        try await waitForControlledEvent("Retry after both failures") { @MainActor in
                            while renderer.retry == nil {
                                try Task.checkCancellation()
                                await Task.yield()
                            }
                        }
                    } else {
                        try await waitForDownloadToFinish(item, in: fixture.cache)
                        let accepted = await remote.succeed()
                        XCTAssertTrue(accepted)
                    }
                }
            }
            let snapshot = await fixture.downloader.snapshot()
            XCTAssertEqual(snapshot.startedRequestIDs.count, outcome == .remotePlayback ? 2 : 3)
            XCTAssertEqual(renderer.inlineContents.count, 1)
            XCTAssertEqual(renderer.localContents.count, outcome == .localRecovery ? 1 : 0)
            XCTAssertEqual(renderer.retry != nil, outcome == .bothFail)
        }
    }

    private enum ReconnectedFileEviction {
        case beforePresentation, firstRead, bothReads
    }

    private func checkReconnectedFileEviction(
        _ eviction: ReconnectedFileEviction, in window: PlayerDownloadableMediaWindow, mediaData: Data? = nil
    ) async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = window.currentDescriptor
        let renderer = PageMediaRendererSpy()
        var evictOnRead = eviction != .beforePresentation
        let player = mediaPlayer(cache: fixture.cache, renderer: renderer) { url, descriptor in
            if evictOnRead {
                evictOnRead = false
                XCTAssertNil(renderer.retry)
                do { try FileManager.default.removeItem(at: url) }
                catch { XCTFail(error.localizedDescription) }
            }
            return await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
        }
        defer { player.clear() }

        func transfer(_ index: Int) async throws -> UUID {
            try await waitForControlledEvent("Media transfer \(index)") {
                await fixture.downloader.waitForStartedRequestCount(index + 1)
            }
            let request = await fixture.downloader.startedRequest(at: index)
            XCTAssertEqual(request.sourceURL, item.url)
            return request.id
        }
        @MainActor func waitForRetry(afterAttempt attempt: Int) async throws {
            if item.webMediaKind != .htmlDocument {
                try await waitForControlledEvent("Remote fallback") { @MainActor in
                    while renderer.inlineContents.count < attempt {
                        try Task.checkCancellation()
                        await Task.yield()
                    }
                }
                await renderer.inlineContents[attempt - 1].fail()
            }
            try await waitForControlledEvent("Media retry prompt") { @MainActor in
                while renderer.retry == nil {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
        }
        @MainActor func deliver(_ text: String, for id: UUID) async {
            let data = mediaData ?? Data("<body>\(text)</body>".utf8)
            let saved = await fixture.downloader.succeed(requestID: id, data: data)
            XCTAssertTrue(saved)
        }
        @MainActor func render(_ text: String, for id: UUID) async throws -> PageMediaRendererSpy.MediaContent {
            let rendered = expectation(description: text)
            renderer.onLocalContent = { rendered.fulfill() }
            defer { renderer.onLocalContent = nil }
            await deliver(text, for: id)
            await fulfillment(of: [rendered], timeout: 3)
            let content = try XCTUnwrap(renderer.localContents.last)
            if let mediaData {
                let url = try XCTUnwrap(fixture.cache.knownLocalFileURL(for: item))
                XCTAssertEqual(try Data(contentsOf: url), mediaData)
            } else {
                XCTAssertTrue(content.html.contains(text))
            }
            return content
        }

        fixture.cache.prepareWindow(window, ownerId: UUID())
        player.render(.downloadable(.init(item)))
        let first = try await transfer(0)
        await fixture.downloader.fail(requestID: first)
        try await waitForRetry(afterAttempt: 1)
        let previousRetry = try XCTUnwrap(renderer.retry)
        network.updatePath(status: .satisfied, restricted: true)
        let second = try await transfer(1)
        if eviction == .beforePresentation {
            _ = try await render("Reconnected", for: second)
            let url = try XCTUnwrap(fixture.cache.knownLocalFileURL(for: item))
            let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
            let version = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item)
            await fixture.cache.discardFailedWebMedia(version.withGeneration(generation))
        } else {
            await deliver("Reconnected", for: second)
        }
        let replacement = try await transfer(2)
        XCTAssertFalse(evictOnRead)
        XCTAssertNil(renderer.retry)
        let clears = renderer.clearCount
        previousRetry()
        XCTAssertEqual(renderer.clearCount, clears)
        if let recovered = renderer.localContents.first {
            let stale = await recovered.succeed()
            XCTAssertFalse(stale)
        }
        if eviction == .bothReads {
            evictOnRead = true
            await deliver("Replacement", for: replacement)
            try await waitForRetry(afterAttempt: 2)
            XCTAssertFalse(evictOnRead)
            XCTAssertTrue(renderer.localContents.isEmpty)
        } else {
            let current = try await render("Reacquired", for: replacement)
            let accepted = await current.succeed()
            XCTAssertTrue(accepted)
            XCTAssertNil(renderer.retry)
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs, [first, second, replacement])
    }

    func testManualHTMLRetryReacquiresFileEvictedAfterNavigationFailure() async throws {
        try await checkHTMLEviction(.beforeRetry)
    }

    func testManualHTMLRetryReacquiresFileEvictedDuringPreparation() async throws {
        try await checkHTMLEviction(.retryPreparation)
    }

    func testManualHTMLRetryOffersRetryAgainIfReplacementAlsoDisappears() async throws {
        try await checkHTMLEviction(.retryPreparation, evictReplacement: true)
    }

    private enum HTMLEviction {
        case initialPreparation, beforeRetry, retryPreparation
    }

    private func checkHTMLEviction(_ eviction: HTMLEviction, evictReplacement: Bool = false) async throws {
        let fixture = try makeControlledCacheFixture()
        let (item, window, version) = try await cachedHTMLPage(in: fixture)
        fixture.cache.prepareWindow(window, ownerId: UUID())
        try await fixture.cache.waitForWindowWorkForTesting()
        let renderer = PageMediaRendererSpy()
        var evictOnRead = eviction == .initialPreparation
        let player = mediaPlayer(cache: fixture.cache, renderer: renderer) { url, descriptor in
            if evictOnRead {
                evictOnRead = false
                XCTAssertEqual(fixture.cache.knownLocalFileURL(for: descriptor), url)
                do { try FileManager.default.removeItem(at: url) }
                catch { XCTFail(error.localizedDescription) }
            }
            return await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
        }
        defer { player.clear() }
        let rendered = eviction == .initialPreparation ? nil : expectation(description: "Original document requested")
        renderer.onLocalContent = { rendered?.fulfill() }
        player.render(.downloadable(.init(item)))
        if let rendered {
            await fulfillment(of: [rendered], timeout: 3)
            renderer.onLocalContent = nil
            let original = try XCTUnwrap(renderer.localContents.first)
            _ = await original.complete(.navigationFailed)
            let retry = try XCTUnwrap(renderer.retry)
            renderer.retry = nil
            if eviction == .beforeRetry {
                try FileManager.default.removeItem(at: version.fileURL)
                XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), version.fileURL)
            } else {
                evictOnRead = true
            }
            retry()
            retry()
        }

        try await waitForControlledEvent("HTML replacement transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let request = await fixture.downloader.startedRequest(at: 0)
        XCTAssertEqual(request.sourceURL, item.url)
        let originalCount = eviction == .initialPreparation ? 0 : 1
        XCTAssertEqual(renderer.localContents.count, originalCount)
        XCTAssertNil(renderer.retry)
        XCTAssertFalse(evictOnRead)
        evictOnRead = evictReplacement
        let saved = await fixture.downloader.succeed(
            requestID: request.id, data: Data("<html><body>Reacquired</body></html>".utf8)
        )
        XCTAssertTrue(saved)
        try await waitForControlledEvent("HTML replacement result") { @MainActor in
            while renderer.localContents.count == originalCount && renderer.retry == nil {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertFalse(evictOnRead)
        if evictReplacement {
            XCTAssertEqual(renderer.localContents.count, originalCount)
            XCTAssertNotNil(renderer.retry)
        } else {
            let current = try XCTUnwrap(renderer.localContents.last)
            XCTAssertTrue(current.html.contains("Reacquired"))
            let accepted = await current.succeed()
            XCTAssertTrue(accepted)
            XCTAssertEqual(renderer.localContents.count, originalCount + 1)
            XCTAssertNil(renderer.retry)
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs, [request.id])
    }

    func testPageOpenedDuringWebDiscardPresentsPreservedReplacement() async throws {
        let gate = ControlledDownloadableMediaAsyncGate()
        let fixture = try makeControlledCacheFixture(beforeCorruptFileRemoval: { await gate.pause() })
        addTeardownBlock { await gate.resume() }
        let (item, window, version) = try await cachedHTMLPage(in: fixture)
        let discard = Task { await fixture.cache.discardFailedWebMedia(version) }
        defer { discard.cancel() }
        try await waitForControlledEvent("web discard before disk removal") { await gate.waitUntilPaused() }
        try Data("<html><body>Preserved replacement</body></html>".utf8).write(to: version.fileURL, options: .atomic)
        let renderer = PageMediaRendererSpy()
        let player = mediaPlayer(cache: fixture.cache, renderer: renderer)
        defer { player.clear() }
        fixture.cache.prepareWindow(window, ownerId: UUID())
        let rendered = expectation(description: "Preserved document rendered after cleanup")
        renderer.onLocalContent = { rendered.fulfill() }
        player.render(.downloadable(.init(item)))
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(renderer.localContents.isEmpty)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))

        let available = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: fixture.notificationCenter
        )
        available.handler = { [cache = fixture.cache] note in
            note.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable &&
                cache.fileAvailabilityChange(note, affects: item)
        }
        await gate.resume()
        await discard.value
        await fulfillment(of: [available, rendered], timeout: 3, enforceOrder: true)
        try await waitForDownloadToFinish(item, in: fixture.cache)
        let current = try XCTUnwrap(renderer.localContents.first)
        XCTAssertTrue(current.html.contains("Preserved replacement"))
        let accepted = await current.succeed()
        XCTAssertTrue(accepted)
        XCTAssertEqual(renderer.localContents.count, 1)
        XCTAssertNil(renderer.retry)
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertTrue(snapshot.startedRequestIDs.isEmpty)
    }

    private func visibleViews(in parent: UIView) -> [UIView] {
        parent.subviews.filter { !$0.isHidden && $0.alpha > 0 }.flatMap { [$0] + visibleViews(in: $0) }
    }

    func testCachedThumbnailStaysVisibleWhileReplacingAnEvictedFile() async throws {
        for window in try [playerHTMLWindow(), playerGIFWindow(), playerVideoWindow()] {
            let fixture = try makeControlledCacheFixture()
            let item = window.currentDescriptor
            let url = try await indexMediaFile(for: item, in: fixture)
            let thumbnail = makeDescriptor(name: "preview", collectionId: item.collectionId, tokenIndex: item.tokenIndex)
            let preview = makeImage(.gray)
            fixture.cache.installDecodedImageForTesting(preview, for: thumbnail)
            var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: fixture.cache)
            dependencies.thumbnailDescriptor = { _ in thumbnail }
            let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            let player = PlayerPageMediaCoordinator(
                renderer: FullscreenTokenMediaRenderer(containerView: view), dependencies: dependencies,
                onContentMetrics: { _, _ in }, hasActiveZoomTransform: { false }
            )
            let owner = UUID()
            defer {
                player.clear()
                fixture.cache.clearActiveWindow(ownerId: owner)
                fixture.cache.cancelAllDownloads()
            }
            try FileManager.default.removeItem(at: url)
            fixture.cache.prepareWindow(window, ownerId: owner)
            XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), url)
            player.render(.downloadable(.init(item)))
            try await waitForControlledEvent("Player requested the missing file") { @MainActor in
                while fixture.cache.fileDemandCountForTesting(for: item) == 0 {
                    try Task.checkCancellation()
                    await Task.yield()
                }
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            XCTAssertTrue(visibleViews(in: view).contains { ($0 as? UIImageView)?.image === preview }, item.url.absoluteString)
            if item.webMediaKind == .htmlDocument {
                let request = await fixture.downloader.startedRequest(at: 0)
                await fixture.downloader.fail(requestID: request.id, reason: .invalidResponse)
                try await waitForControlledEvent("HTML retry prompt") { @MainActor in
                    while !self.visibleViews(in: view).contains(where: { $0.accessibilityIdentifier == "artwork.retry" }) {
                        try Task.checkCancellation()
                        await Task.yield()
                    }
                }
                XCTAssertTrue(visibleViews(in: view).contains { ($0 as? UIImageView)?.image === preview })
            }
        }
    }

    func testProtectedHTMLWindowFailureOffersOneDirectRetryAndRecovers() async throws {
        try await checkProtectedHTMLWindowFailure(latePreview: nil)
    }

    func testProtectedHTMLWindowFailureKeepsLateThumbnailBehindRetry() async throws {
        try await checkProtectedHTMLWindowFailure(latePreview: makeImage(.gray))
    }

    private func checkProtectedHTMLWindowFailure(latePreview: UIImage?) async throws {
        let fixture = try makeControlledCacheFixture()
        let item = PlayerMediaDescriptor(
            collectionId: "protected", tokenId: "0", tokenIndex: 0,
            media: .html(url: URL(string: "https://cdn.lil.org/player/test/0.html")!, fileExtension: "html")
        )
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: PlayerTokenContext(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        @MainActor func retryButton() -> UIButton? {
            visibleViews(in: view).first { $0.accessibilityIdentifier == "artwork.retry" } as? UIButton
        }

        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        let thumbnail = makeDescriptor(name: "preview", collectionId: item.collectionId, tokenIndex: item.tokenIndex)
        var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: fixture.cache)
        dependencies.thumbnailDescriptor = { _ in latePreview == nil ? nil : thumbnail }
        dependencies.image = { descriptor, _ in
            XCTAssertEqual(descriptor, thumbnail)
            await gate.pause()
            XCTAssertFalse(Task.isCancelled)
            return latePreview
        }
        let displayed = latePreview.map { _ in expectation(description: "Late preview displayed") }
        let coordinator = PlayerPageMediaCoordinator(
            renderer: FullscreenTokenMediaRenderer(containerView: view),
            dependencies: dependencies, onContentMetrics: { metrics, policy in
                guard let latePreview, metrics == .staticImage(latePreview.size) else { return }
                XCTAssertEqual(policy, .preserveActiveZoom)
                displayed?.fulfill()
            }, hasActiveZoomTransform: { false }
        )
        defer { coordinator.clear() }
        fixture.cache.prepareWindow(window, ownerId: UUID())
        coordinator.render(.downloadable(.init(item)))
        try await waitForControlledEvent("window fetch") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        XCTAssertNil(retryButton())
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 0)
        if latePreview != nil {
            try await waitForControlledEvent("thumbnail request") { await gate.waitUntilPaused() }
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("protected artwork retry prompt") { @MainActor in
            while retryButton() == nil {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertTrue(visibleViews(in: view).contains { ($0 as? UILabel)?.text == Strings.artworkUnavailable })
        let failed = await fixture.downloader.snapshot()
        XCTAssertEqual(failed.startedRequestIDs, [first.id])

        let retry = try XCTUnwrap(retryButton())
        if let latePreview, let displayed {
            await gate.resume()
            await fulfillment(of: [displayed], timeout: 3)
            XCTAssertTrue(visibleViews(in: view).contains { ($0 as? UIImageView)?.image === latePreview })
            XCTAssertTrue(retryButton() === retry)
            let frontmostView = try XCTUnwrap(view.subviews.last)
            XCTAssertTrue(retry.isDescendant(of: frontmostView))
        }
        retry.sendActions(for: .touchUpInside)
        try await waitForControlledEvent("direct HTML retry") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        fixture.notificationCenter.post(name: .downloadableMediaWindowDownloadDidFail, object: item)
        XCTAssertNil(retryButton())
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 1)
        let second = await fixture.downloader.startedRequest(at: 1)
        XCTAssertEqual(second.sourceURL, item.url)
        let html = Data("<!doctype html><html><body>Recovered artwork</body></html>".utf8)
        let success = await fixture.downloader.succeed(requestID: second.id, data: html)
        XCTAssertTrue(success)
        try await waitForControlledEvent("recovered local HTML") { @MainActor in
            while !coordinator.isShowingLocalMedia {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertNil(retryButton())
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), fixture.layout.location(for: item).mediaURL)
        let recovered = await fixture.downloader.snapshot()
        XCTAssertEqual(recovered.startedRequestIDs, [first.id, second.id])
    }

    func testPlaybackFailureReportsOnlySettledAttemptsAndClearsDuringDirectRetry() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = makeAnimatedDescriptor(name: "window", collectionId: "web", tokenIndex: 0)
        let owner = UUID()
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: PlayerTokenContext(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        let failures = OSAllocatedUnfairLock(initialState: [PlayerMediaFileResolver.Failure]())
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaWindowDownloadDidFail, object: nil, queue: nil
        ) { [cache = fixture.cache] note in
            XCTAssertEqual(note.object as? PlayerMediaDescriptor, item)
            MainActor.assumeIsolated {
                guard let failure = cache.windowDownloadFailure(for: item) else {
                    return XCTFail("Failure must be readable when published")
                }
                XCTAssertFalse(cache.hasForegroundWorkForTesting(for: item))
                failures.withLock { $0.append(failure) }
            }
        }
        defer { fixture.notificationCenter.removeObserver(observer) }

        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("offline download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("automatic retry") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
        XCTAssertTrue(failures.withLock { $0.isEmpty })

        let retry = await fixture.downloader.startedRequest(at: 1)
        await fixture.downloader.fail(requestID: retry.id)
        try await waitForDownloadToFinish(item, in: fixture.cache)
        XCTAssertEqual(failures.withLock { $0 }, [.transport])
        XCTAssertEqual(fixture.cache.windowDownloadFailure(for: item), .transport)

        let direct = Task { await fixture.cache.file(for: item) }
        try await waitForControlledEvent("direct retry") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
        let request = await fixture.downloader.startedRequest(at: 2)
        await fixture.downloader.fail(requestID: request.id, reason: .invalidResponse)
        let result = try await waitForControlledTaskValue(direct, event: "direct retry failure")
        XCTAssertNil(result)
        XCTAssertEqual(failures.withLock { $0 }, [.transport, .unavailable])
        XCTAssertEqual(fixture.cache.windowDownloadFailure(for: item), .unavailable)

        fixture.cache.clearActiveWindow(ownerId: owner)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
    }

    func testPlaybackFailureIgnoresCancellationAndLateLeasedTransfer() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeAnimatedDescriptor(name: "late", collectionId: "web", tokenIndex: 0)
        let owner = UUID()
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: PlayerTokenContext(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaWindowDownloadDidFail, object: nil, queue: nil
        ) { _ in XCTFail("Cancelled or obsolete work should not trigger fallback") }
        defer { fixture.notificationCenter.removeObserver(observer) }

        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("initial download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id, reason: .cancelled)
        try await waitForDownloadToFinish(item, in: fixture.cache)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))

        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("leased download") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let second = await fixture.downloader.startedRequest(at: 1)
        let lease = fixture.cache.fileLease(for: item)
        defer { lease.release() }
        fixture.cache.clearActiveWindow(ownerId: owner)
        await fixture.downloader.fail(requestID: second.id, reason: .staging)
        try await waitForDownloadToFinish(item, in: fixture.cache)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: item))
    }

    func testRestrictedReconnectRetriesFailedPlaybackWithinTheSameBudget() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let current = try prepareSingleNoun(in: fixture.cache)
        try await waitForControlledEvent("offline request") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        await fixture.downloader.fail(requestID: first.id)
        try await waitForDownloadToFinish(current, in: fixture.cache)
        XCTAssertEqual(fixture.cache.windowDownloadFailure(for: current), .transport)

        network.updatePath(status: .satisfied, restricted: true)
        XCTAssertNil(fixture.cache.windowDownloadFailure(for: current))
        try await waitForControlledEvent("same-budget retry") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let retry = await fixture.downloader.startedRequest(at: 1)
        XCTAssertEqual(retry.sourceURL, current.url)
        XCTAssertNotEqual(retry.id, first.id)
    }

    func testReconnectBeforeFailureKeepsSharedFileAndImageDemand() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = makeDescriptor(name: "reconnect", collectionId: "pictures", tokenIndex: 0)
        let owner = UUID()
        let window = try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: PlayerTokenContext(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
        fixture.cache.prepareWindow(window, ownerId: owner)
        try await waitForControlledEvent("original playback transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        let file = Task { await fixture.cache.file(for: item) }
        let image = Task { await fixture.cache.image(for: item) }
        try await waitForControlledEvent("both callers join the original transfer") {
            await fixture.downloader.waitForPriorityUpdateCount(2)
        }

        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("retry on the new connection") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let retry = await fixture.downloader.startedRequest(at: 1)
        XCTAssertEqual(retry.sourceURL, first.sourceURL)
        XCTAssertEqual(retry.priority, 1)
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 1)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: item), 1)
        let succeeded = await fixture.downloader.succeed(requestID: retry.id, data: Data([1]))
        XCTAssertTrue(succeeded)
        try await waitForControlledEvent("retried image decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let expected = makeImage(.purple)
        let decoded = await fixture.decoder.completeNext(with: .init(image: expected))
        XCTAssertTrue(decoded)
        let fileURL = try await waitForControlledTaskValue(file, event: "retried file")
        let result = try await waitForControlledTaskValue(image, event: "retried image")
        XCTAssertEqual(fileURL, fixture.layout.location(for: item).mediaURL)
        XCTAssertTrue(result === expected)
        fixture.cache.clearActiveWindow(ownerId: owner)
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
    }

    func testDelayedReconnectSnapshotDoesNotRetryTwice() async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let current = try prepareSingleNoun(in: fixture.cache)
        try await waitForControlledEvent("offline transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let first = await fixture.downloader.startedRequest(at: 0)
        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        fixture.cache.beforeWindowAvailabilityCommitForTesting = { await gate.pause() }
        network.updatePath(status: .satisfied, restricted: false)
        try await waitForControlledEvent("reconnect snapshot") { await gate.waitUntilPaused() }

        await fixture.downloader.fail(requestID: first.id)
        try await waitForControlledEvent("retry before the snapshot commits") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let retry = await fixture.downloader.startedRequest(at: 1)
        await fixture.downloader.fail(requestID: retry.id)
        try await waitForDownloadToFinish(current, in: fixture.cache)
        await gate.resume()
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: current))
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: current))

        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: current))
        network.updatePath(status: .unsatisfied, restricted: true)
        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("next reconnect permits one new attempt") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 3)
    }

    func testNetworkChangesDoNotRedownloadCorruptImageUntilNewWindow() async throws {
        try CollectionTokenFixtures.prepareAll()
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "allstarz")).id
        let context = PlayerTokenContext(collectionId: id, tokenIndex: 0, tokenCount: 1)
        let network = PlayerMediaNetwork()
        network.updatePath(status: .satisfied, restricted: false)
        let fixture = try makeControlledCacheFixture(network: network)
        let owner = UUID()
        let item = try XCTUnwrap(fixture.cache.prepareWindow(for: context, ownerId: owner, direction: .forward)).currentDescriptor
        try await waitForControlledEvent("original download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let request = await fixture.downloader.startedRequest(at: 0)
        let downloaded = await fixture.downloader.succeed(requestID: request.id, data: Data([1]))
        XCTAssertTrue(downloaded)
        try await waitForControlledEvent("original decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        let completed = await fixture.decoder.completeNext(with: .init(image: nil))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("corrupt image cleanup") {
            while await fixture.cache.hasForegroundWorkForTesting(for: item) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))
        for restricted in [true, false] {
            network.updatePath(status: .satisfied, restricted: restricted)
            try await fixture.cache.waitForWindowWorkForTesting()
            XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: item))
        }

        fixture.cache.prepareWindow(for: context, ownerId: owner, direction: .forward)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: item))
    }

    func testReconnectDoesNotRetryCancelledOrNonTransportFailures() async throws {
        for failure in [DownloadableMediaDownloadFailure.cancelled, .invalidResponse, .staging] {
            let network = PlayerMediaNetwork()
            let fixture = try makeControlledCacheFixture(network: network)
            let current = try prepareSingleNoun(in: fixture.cache)
            try await waitForControlledEvent("initial transfer") {
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            let first = await fixture.downloader.startedRequest(at: 0)
            network.updatePath(status: .satisfied, restricted: true)
            try await fixture.cache.waitForWindowWorkForTesting()
            await fixture.downloader.fail(requestID: first.id, reason: failure)
            try await waitForDownloadToFinish(current, in: fixture.cache)
            network.updatePath(status: .unsatisfied, restricted: true)
            network.updatePath(status: .satisfied, restricted: true)
            try await fixture.cache.waitForWindowWorkForTesting()
            XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: current))
            let snapshot = await fixture.downloader.snapshot()
            XCTAssertEqual(snapshot.startedRequestIDs, [first.id])
        }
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
        try CollectionTokenFixtures.prepareAll()
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns")).id
        let network = PlayerMediaNetwork()
        network.updatePath(status: .satisfied, restricted: false)
        let fixture = try makeControlledCacheFixture(network: network)
        let items = try (0...4).map {
            try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: id, tokenIndex: $0))
        }
        let location = fixture.layout.location(for: items[0])
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        fixture.cache.prepareWindow(
            for: PlayerTokenContext(collectionId: id, tokenIndex: 0, tokenCount: items.count),
            ownerId: UUID(), direction: .forward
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

    func testNetworkHandoffResizesActiveDownloadsWithoutInterruptingPlaybackOrLeases() async throws {
        try CollectionTokenFixtures.prepareAll()
        let id = try XCTUnwrap(SuggestedItemsService.item(resourceName: "nouns")).id
        let context = PlayerTokenContext(
            collectionId: id, tokenIndex: 50, tokenCount: CollectionCatalog.tokenCount(specificCollectionId: id)
        )
        func item(_ index: Int) throws -> CollectionCatalogDownloadableMediaDescriptor {
            try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(specificCollectionId: id, tokenIndex: index))
        }
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let owner = UUID()
        let current = try item(50)
        let third = try item(53)
        let fourth = try item(54)
        let far = try item(60)
        fixture.cache.prepareWindow(for: context, ownerId: owner, direction: .forward)
        try await waitForControlledEvent("foreground transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let foreground = await fixture.downloader.startedRequest(at: 0)
        XCTAssertEqual(foreground.sourceURL, current.url)
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: far))

        network.updatePath(status: .satisfied, restricted: false)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: far))
        let completed = await fixture.downloader.succeed(requestID: foreground.id, data: Data([1]))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("four neighboring transfers") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        let beforeThird = await fixture.downloader.startedRequest(for: third.url)
        let beforeFourth = await fixture.downloader.startedRequest(for: fourth.url)
        let thirdID = try XCTUnwrap(beforeThird).id
        let leasedID = try XCTUnwrap(beforeFourth).id
        let lease = fixture.cache.fileLease(for: fourth)
        defer { lease.release() }

        network.updatePath(status: .satisfied, restricted: true)
        try await waitForControlledEvent("over-budget transfer cancellation") {
            await fixture.downloader.waitForCancellation(of: thirdID)
        }
        try await fixture.cache.waitForWindowWorkForTesting()
        let restricted = await fixture.downloader.snapshot()
        XCTAssertTrue(restricted.activeRequestIDs.contains(leasedID))
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: far))
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: try item(51)))
        XCTAssertNotNil(fixture.cache.knownLocalFileURL(for: current))

        network.updatePath(status: .satisfied, restricted: false)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: far))
        fixture.cache.clearActiveWindow(ownerId: owner)
        network.updatePath(status: .satisfied, restricted: true)
        try await fixture.cache.waitForWindowWorkForTesting()
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: far))
    }

    func testPromotingAPrefetchKeepsOtherOverlappingTransfersRunning() async throws {
        let fixture = try makeControlledCacheFixture()
        let owner = UUID()
        let items = (0...2).map {
            makeAnimatedDescriptor(name: "overlap-\($0)", collectionId: "moving", tokenIndex: $0)
        }
        func prepare(_ index: Int) {
            fixture.cache.prepareWindow(
                PlayerDownloadableMediaWindow(
                    currentDescriptor: items[index], descriptors: Array(items[index...]),
                    decodedDescriptors: [], adjacentDescriptor: items[index + 1]
                ), ownerId: owner
            )
        }
        prepare(0)
        try await waitForControlledEvent("initial download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let initial = await fixture.downloader.startedRequest(at: 0)
        let succeeded = await fixture.downloader.succeed(requestID: initial.id, data: Data([1]))
        XCTAssertTrue(succeeded)
        try await waitForControlledEvent("both prefetches") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        let before = await fixture.downloader.snapshot()
        let last = await fixture.downloader.startedRequest(for: items[2].url)
        let lastID = try XCTUnwrap(last).id
        prepare(1)
        try await waitForControlledEvent("lowering overlapping transfer priority") {
            _ = await fixture.downloader.waitForEffectivePriority(0, requestID: lastID, afterRevision: 0)
        }
        let after = await fixture.downloader.snapshot()
        XCTAssertEqual(after.activeRequestIDs, before.activeRequestIDs)
        XCTAssertTrue(after.cancelledRequestIDs.isEmpty)
    }

    func testForegroundMissPreemptsOnlyLowestRankedUnleasedPrefetchAtCapacity() async throws {
        let fixture = try makeControlledCacheFixture()
        let owner = UUID()
        let items = (0...6).map {
            makeAnimatedDescriptor(name: "busy-\($0)", collectionId: "busy", tokenIndex: $0)
        }
        let location = fixture.layout.location(for: items[0])
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        func prepare(_ index: Int) {
            fixture.cache.prepareWindow(
                PlayerDownloadableMediaWindow(
                    currentDescriptor: items[index], descriptors: Array(items[1...5]),
                    decodedDescriptors: [], adjacentDescriptor: items[1]
                ), ownerId: owner
            )
        }
        prepare(0)
        try await waitForControlledEvent("all prefetch slots occupied") {
            await fixture.downloader.waitForStartedRequestCount(4)
        }
        let original = await fixture.downloader.startedRequest(for: items[3].url)
        let victim = try XCTUnwrap(original)
        let activeLease = fixture.cache.fileLease(for: items[4])
        let queuedLease = fixture.cache.fileLease(for: items[5])
        defer {
            activeLease.release()
            queuedLease.release()
        }

        prepare(6)
        try await waitForControlledEvent("foreground replaced one prefetch") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        let foreground = await fixture.downloader.startedRequest(at: 4)
        XCTAssertEqual(foreground.sourceURL, items[6].url)
        XCTAssertEqual(foreground.priority, 1)
        let busy = await fixture.downloader.snapshot()
        XCTAssertEqual(busy.cancelledRequestIDs, [victim.id])
        XCTAssertEqual(busy.activeRequestCount, 4)

        let completed = await fixture.downloader.succeed(requestID: foreground.id, data: Data([2]))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("queued lease starts after foreground") {
            await fixture.downloader.waitForStartedRequestCount(6)
        }
        let leased = await fixture.downloader.startedRequest(at: 5)
        XCTAssertEqual(leased.sourceURL, items[5].url)
        XCTAssertEqual(leased.priority, 1)
        let finishedLease = await fixture.downloader.succeed(requestID: leased.id, data: Data([3]))
        XCTAssertTrue(finishedLease)
        try await waitForControlledEvent("preempted transfer rescheduled") {
            await fixture.downloader.waitForStartedRequestCount(7)
        }
        let retry = await fixture.downloader.startedRequest(at: 6)
        XCTAssertEqual(retry.sourceURL, victim.sourceURL)
        XCTAssertEqual(retry.priority, 0.5)
        let final = await fixture.downloader.snapshot()
        XCTAssertEqual(final.cancelledRequestIDs, [victim.id])
    }

    func testNewDemandDuringCancellationDoesNotTakeTheForegroundSlot() async throws {
        let fixture = try makeControlledCacheFixture()
        let scheduler = DownloadableMediaDownloadScheduler(
            downloader: fixture.downloader,
            stagingRoot: fixture.layout.stagingRoot,
            demand: DownloadableMediaDemand(eviction: DownloadableMediaEviction(
                store: DownloadableMediaDiskStore(layout: fixture.layout),
                planner: DownloadableMediaWindowPlanner(layout: fixture.layout)
            ))
        )
        func start() {
            scheduler.startIfNeeded(
                connectionID: nil, foregroundKey: "current",
                eligibility: { _, _ in .start }, priority: { _ in 1 },
                prepare: { _, _ in true },
                completed: { _, _, _, _ in }
            )
        }
        for key in ["a", "b", "c", "d"] {
            scheduler.enqueue(makeDescriptor(name: key), key: key, foreground: false)
        }
        start()
        try await waitForControlledEvent("all slots occupied") {
            await fixture.downloader.waitForStartedRequestCount(4)
        }
        let current = makeDescriptor(name: "current")
        scheduler.enqueue(current, key: "current", foreground: true)
        scheduler.cancel("d") { _ in start() }
        scheduler.enqueue(makeDescriptor(name: "new"), key: "new", foreground: true)
        try await waitForControlledEvent("next download after cancellation") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        let next = await fixture.downloader.startedRequest(at: 4)
        XCTAssertEqual(next.sourceURL, current.url)
        XCTAssertTrue(scheduler.contains("new"))
        XCTAssertNil(scheduler.ongoing["new"])
    }

    func testControlledDownloaderRejectsStalePriorityRevision() async throws {
        let fixture = try makeControlledCacheFixture()
        let requestID = UUID()
        let request = DownloadableMediaDownloadRequest(
            id: requestID,
            sourceURL: URL(string: "https://example.com/stale-priority.gif")!,
            priority: 0.5,
            stagingRoot: fixture.layout.stagingRoot
        )
        let downloadTask = Task {
            await fixture.downloader.download(request)
        }
        try await waitForControlledEvent("stale-priority download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }

        await fixture.downloader.setPriority(
            0.25,
            for: requestID,
            revision: 2
        )
        await fixture.downloader.setPriority(
            1,
            for: requestID,
            revision: 1
        )
        let events = await fixture.downloader.snapshot().priorityEvents

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].effectivePriority, 0.25)
        XCTAssertEqual(events[0].effectiveRevision, 2)
        XCTAssertEqual(events[1].priority, 1)
        XCTAssertEqual(events[1].effectivePriority, 0.25)
        XCTAssertEqual(events[1].effectiveRevision, 2)

        await fixture.downloader.cancel(requestID: requestID)
        let result = try await waitForControlledTaskValue(
            downloadTask,
            event: "cancelled stale-priority download"
        )
        guard case .failure(.cancelled) = result else {
            XCTFail("Expected the controlled download to be cancelled")
            return
        }
    }

    func testWrongOwnerCannotClearExclusiveWindow() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let descriptor = makeAnimatedDescriptor(
            name: "wrong-owner",
            collectionId: "exclusive-window",
            tokenIndex: 0
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("exclusive window download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id

        fixture.cache.clearActiveWindow(ownerId: UUID())

        XCTAssertTrue(
            fixture.cache.hasForegroundFileWorkForTesting(for: descriptor)
        )
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertTrue(snapshot.activeRequestIDs.contains(requestID))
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

    func testClearingWindowKeepsOnlyLeasedDownloadProtected() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let current = makeAnimatedDescriptor(name: "current", collectionId: "window", tokenIndex: 0)
        let leased = makeAnimatedDescriptor(name: "leased", collectionId: "window", tokenIndex: 1)
        let queued = makeAnimatedDescriptor(name: "queued", collectionId: "window", tokenIndex: 2)
        let descriptors = [current, leased, queued]
        let lease = fixture.cache.fileLease(for: leased)
        defer { lease.release() }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: current,
                descriptors: descriptors,
                decodedDescriptors: [],
                adjacentDescriptor: leased
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("current and leased downloads") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let leasedRequest = await fixture.downloader.startedRequest(for: leased.url)
        let leasedID = try XCTUnwrap(leasedRequest).id
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: queued))
        let paths = Set(descriptors.flatMap { fixture.layout.diskPaths(for: $0) })
        XCTAssertEqual(fixture.cache.protectedDiskPathsForTesting(), paths)

        fixture.cache.clearActiveWindow(ownerId: ownerID)

        try await waitForControlledEvent("unleased download cancellation") {
            while await fixture.cache.hasScheduledFileWorkForTesting(for: current) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 2)
        XCTAssertEqual(snapshot.activeRequestIDs, [leasedID])
        XCTAssertEqual(
            fixture.cache.protectedDiskPathsForTesting(),
            Set(fixture.layout.diskPaths(for: leased))
        )
    }

    func testSuspendingExclusiveWindowCancelsForegroundDownload() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let descriptor = makeAnimatedDescriptor(
            name: "suspended-window",
            collectionId: "exclusive-window",
            tokenIndex: 0
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor,
                descriptors: [descriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("suspended window download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id

        fixture.cache.suspendActiveWindow(ownerId: ownerID)
        try await waitForControlledEvent("suspended window cancellation") {
            await fixture.downloader.waitForCancellation(of: requestID)
        }

        XCTAssertFalse(
            fixture.cache.hasForegroundFileWorkForTesting(for: descriptor)
        )
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertFalse(snapshot.activeRequestIDs.contains(requestID))
    }

    func testNewestCooperativeWindowOwnsForegroundSelection() async throws {
        let fixture = try makeControlledCacheFixture()
        let firstOwnerID = UUID()
        let secondOwnerID = UUID()
        let collectionID = "cooperative-window"
        let firstDescriptor = makeAnimatedDescriptor(
            name: "cooperative-first",
            collectionId: collectionID,
            tokenIndex: 0
        )
        let secondDescriptor = makeAnimatedDescriptor(
            name: "cooperative-second",
            collectionId: collectionID,
            tokenIndex: 1
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: firstDescriptor,
                descriptors: [firstDescriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: firstOwnerID,
            ownership: .cooperative(.macPlayerPager)
        )
        try await waitForControlledEvent("first cooperative window") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let optionalFirstRequest = await fixture.downloader.latestStartedRequest(
            for: firstDescriptor.url
        )
        let firstRequest = try XCTUnwrap(optionalFirstRequest)

        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: secondDescriptor,
                descriptors: [secondDescriptor],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: secondOwnerID,
            ownership: .cooperative(.macCollectionBrowser)
        )
        try await waitForControlledEvent("newest cooperative window") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let demotion = try await waitForControlledEvent("old cooperative transfer demoted") {
            await fixture.downloader.waitForEffectivePriority(0, requestID: firstRequest.id, afterRevision: 0)
        }
        let optionalSecondRequest = await fixture.downloader.latestStartedRequest(
            for: secondDescriptor.url
        )
        let secondRequest = try XCTUnwrap(optionalSecondRequest)

        XCTAssertFalse(
            fixture.cache.hasForegroundFileWorkForTesting(
                for: firstDescriptor
            )
        )
        XCTAssertTrue(
            fixture.cache.hasForegroundFileWorkForTesting(
                for: secondDescriptor
            )
        )
        let transferring = await fixture.downloader.snapshot()
        XCTAssertTrue(transferring.cancelledRequestIDs.isEmpty)
        XCTAssertEqual(transferring.activeRequestIDs, [firstRequest.id, secondRequest.id])

        let didCompleteSecond = await fixture.downloader.succeed(
            requestID: secondRequest.id,
            data: Data("second".utf8)
        )
        XCTAssertTrue(didCompleteSecond)
        let revision = try XCTUnwrap(demotion).effectiveRevision
        try await waitForControlledEvent("old cooperative transfer restored") {
            _ = await fixture.downloader.waitForEffectivePriority(
                0.5, requestID: firstRequest.id, afterRevision: revision
            )
        }
        let restored = await fixture.downloader.snapshot()
        XCTAssertEqual(restored.startedRequestIDs, [firstRequest.id, secondRequest.id])
        XCTAssertEqual(restored.activeRequestIDs, [firstRequest.id])
    }

    private typealias ControlledCacheFixture = (
        rootURL: URL,
        layout: DownloadableMediaCacheLayout,
        cache: DownloadableMediaCache,
        downloader: ControlledDownloadableMediaDownloader,
        decoder: ControlledDownloadableMediaImageDecoder,
        notificationCenter: NotificationCenter
    )

    private func makeControlledCacheFixture(
        network: PlayerMediaNetwork? = nil,
        prefetchDecoder: ControlledDownloadableMediaImageDecoder? = nil,
        beforeCorruptFileRemoval:
            (@Sendable () async -> Void)? = nil,
        afterCorruptFileRecovery:
            (@Sendable () async -> Void)? = nil,
        afterRetainedDecodeFailure:
            (@Sendable () async -> Void)? = nil,
        beforeDownloadFinalizationCommit:
            (@Sendable () async -> Void)? = nil
    ) throws -> ControlledCacheFixture {
        let rootURL = try makeTemporaryDirectory()
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: rootURL.appendingPathComponent(
                "cache",
                isDirectory: true
            ),
            stagingRoot: rootURL.appendingPathComponent(
                "staging",
                isDirectory: true
            )
        )
        let downloader = ControlledDownloadableMediaDownloader()
        let decoder = ControlledDownloadableMediaImageDecoder()
        let notificationCenter = NotificationCenter()
        let cache = DownloadableMediaCache(
            layout: layout,
            downloader: downloader,
            imageDecoder: decoder,
            prefetchImageDecoder: prefetchDecoder ?? decoder,
            notificationCenter: notificationCenter,
            observesMemoryWarnings: false,
            network: network
        )
        cache.installRecoveryHooksForTesting(
            beforeCorruptFileRemoval: beforeCorruptFileRemoval,
            afterCorruptFileRecovery: afterCorruptFileRecovery,
            afterRetainedDecodeFailure: afterRetainedDecodeFailure,
            beforeDownloadFinalizationCommit: beforeDownloadFinalizationCommit
        )
        addTeardownBlock { [cache, decoder, downloader, rootURL] in
            await MainActor.run {
                cache.cancelAllDownloads()
            }
            await downloader.cancelAll()
            await decoder.cancelAll()
            await prefetchDecoder?.cancelAll()
            await MainActor.run {
                cache.cancelAllDownloads()
            }
            await downloader.cancelAll()
            await decoder.cancelAll()
            await prefetchDecoder?.cancelAll()
            try? FileManager.default.removeItem(at: rootURL)
        }
        return (
            rootURL,
            layout,
            cache,
            downloader,
            decoder,
            notificationCenter
        )
    }

    private func makeDescriptor(
        name: String,
        collectionId: String,
        tokenIndex: Int
    ) -> CollectionCatalogDownloadableMediaDescriptor {
        CollectionCatalogDownloadableMediaDescriptor(
            collectionId: collectionId,
            tokenId: name,
            tokenIndex: tokenIndex,
            media: .staticImage(
                url: URL(string: "https://example.com/\(name).webp")!,
                fileExtension: "webp"
            ),
            purpose: .collectionBrowserThumbnail
        )
    }

    private func makeAnimatedDescriptor(
        name: String,
        collectionId: String,
        tokenIndex: Int
    ) -> CollectionCatalogDownloadableMediaDescriptor {
        CollectionCatalogDownloadableMediaDescriptor(
            collectionId: collectionId,
            tokenId: name,
            tokenIndex: tokenIndex,
            media: .animatedImage(
                url: URL(string: "https://example.com/\(name).gif")!,
                fileExtension: "gif"
            )
        )
    }
#endif

    func testDecodeGenerationStartsOnceAndInvalidationSkipsWork() {
        let currentGeneration = DownloadableMediaImageDecodeGeneration()
        XCTAssertTrue(currentGeneration.beginIfCurrent())
        XCTAssertFalse(currentGeneration.beginIfCurrent())
        XCTAssertFalse(currentGeneration.invalidateIfPending())

        let invalidatedGeneration = DownloadableMediaImageDecodeGeneration()
        XCTAssertTrue(invalidatedGeneration.invalidateIfPending())
        XCTAssertFalse(invalidatedGeneration.invalidateIfPending())
        XCTAssertFalse(invalidatedGeneration.beginIfCurrent())
    }

    func testImageDecoderHonorsGenerationInvalidation() async throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("image.png")
        let image = makeImage(.purple)
        try XCTUnwrap(image.pngData()).write(to: fileURL)
        let decoder = DownloadableMediaImageDecoder()

        let decoded = await decoder.decode(
            at: fileURL,
            generation: DownloadableMediaImageDecodeGeneration()
        )
        let invalidatedGeneration = DownloadableMediaImageDecodeGeneration()
        invalidatedGeneration.invalidate()
        let invalidated = await decoder.decode(
            at: fileURL,
            generation: invalidatedGeneration
        )

        XCTAssertNotNil(decoded?.image)
        XCTAssertNil(invalidated)
    }

    func testMultipleLeasesReleaseExactlyOnceEach() {
        let releaseCount = OSAllocatedUnfairLock(initialState: 0)
        let first = DownloadableMediaFileLease {
            releaseCount.withLock { $0 += 1 }
        }
        let second = DownloadableMediaFileLease {
            releaseCount.withLock { $0 += 1 }
        }

        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            first.release()
        }
        second.release()
        second.release()

        XCTAssertEqual(releaseCount.withLock { $0 }, 2)
    }

    func testLeaseReleasesOnDeinit() {
        let releaseCount = OSAllocatedUnfairLock(initialState: 0)
        var lease: DownloadableMediaFileLease? = DownloadableMediaFileLease {
            releaseCount.withLock { $0 += 1 }
        }

        XCTAssertNotNil(lease)
        lease = nil

        XCTAssertEqual(releaseCount.withLock { $0 }, 1)
    }

    func testAsyncRequestCancellationFinishesOnce() async throws {
        let cancellationCount = OSAllocatedUnfairLock(initialState: 0)
        let cancellationFinished = DownloadableMediaAsyncRequest<Void>()
        let request = DownloadableMediaAsyncRequest<String?>()
        request.installCancellation {
            cancellationCount.withLock { $0 += 1 }
            cancellationFinished.finish(())
        }
        let waiter = Task {
            await withTaskCancellationHandler {
                await request.wait()
            } onCancel: {
                request.finish(nil)
            }
        }

        request.cancel(returning: nil)
        request.finish("late")
        let result = try await waitForControlledTaskValue(
            waiter,
            event: "cancelled async request"
        )
        try await waitForControlledEvent("async request cancellation action") {
            await withTaskCancellationHandler {
                await cancellationFinished.wait()
            } onCancel: {
                cancellationFinished.cancel(returning: ())
            }
        }

        XCTAssertNil(result)
        XCTAssertEqual(cancellationCount.withLock { $0 }, 1)
    }

    private func makeDescriptor(
        name: String
    ) -> CollectionCatalogDownloadableMediaDescriptor {
        CollectionCatalogDownloadableMediaDescriptor(
            collectionId: "\(name)-\(UUID())",
            tokenId: "0",
            tokenIndex: 0,
            media: .staticImage(
                url: URL(fileURLWithPath: "/\(name).webp"),
                fileExtension: "webp"
            ),
            purpose: .collectionBrowserThumbnail
        )
    }

    private func makeImage(
        _ color: UIColor,
        size: CGSize = CGSize(width: 2, height: 2)
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image {
            color.setFill()
            $0.fill(CGRect(origin: .zero, size: size))
        }
    }
}

extension DownloadableMediaCacheTests {

    func testDiskProtectionDeltasRetainOverlappingOwners() {
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString,
                isDirectory: true
            ),
            stagingRoot: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString,
                isDirectory: true
            )
        )
        let store = DownloadableMediaDiskStore(layout: layout)
        let path = layout.cacheRoot.appendingPathComponent("media").path

        store.applyProtectedPathDelta(
            adding: [path],
            removing: [],
            revision: 1
        )
        store.applyProtectedPathDelta(
            adding: [path],
            removing: [],
            revision: 2
        )
        store.applyProtectedPathDelta(
            adding: [],
            removing: [path],
            revision: 3
        )
        XCTAssertEqual(store.protectedPathsForTesting(), [path])

        for revision in 4...1_003 {
            store.applyProtectedPathDelta(
                adding: [path],
                removing: [path],
                revision: UInt64(revision)
            )
        }

        XCTAssertEqual(store.protectedPathsForTesting(), [path])

        store.applyProtectedPathDelta(
            adding: [],
            removing: [path],
            revision: 1_004
        )
        XCTAssertEqual(store.protectedPathsForTesting(), [])
    }

    func testDiskStoreFinalizesMetadataAndAvailability() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let descriptor = makeDiskDescriptor(name: "finalized")
        let location = fixture.layout.location(for: descriptor)
        let contents = Data("cached-media".utf8)
        let stagedURL = try makeStagedFile(
            contents,
            name: "finalized",
            layout: fixture.layout
        )
        let sourceURL = URL(string: "https://cdn.example.com/finalized.webp")!

        let finalization = await fixture.store.finalizeDownload(
            at: stagedURL,
            location: location,
            sourceURL: sourceURL
        )
        let downloadedSourceURL = await fixture.store.sourceURL(at: location)
        let availability = await fixture.store.availabilitySnapshot(for: [location]).availability

        XCTAssertTrue(finalization.succeeded)
        XCTAssertEqual(finalization.mediaURL, location.mediaURL)
        XCTAssertGreaterThanOrEqual(finalization.cacheBytes, Int64(contents.count))
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), contents)
        XCTAssertEqual(downloadedSourceURL, sourceURL)
        XCTAssertEqual(availability.hasFile(forKey: location.key), true)
    }

    @MainActor
    func testLateAliasCommitPreservesFileGenerationUntilNextReplacement() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let planner = DownloadableMediaWindowPlanner(layout: fixture.layout)
        let eviction = DownloadableMediaEviction(store: fixture.store, planner: planner)
        let files = DownloadableMediaAvailabilityCoordinator(
            store: fixture.store, eviction: eviction, notificationCenter: NotificationCenter()
        )
        let first = planner.location(for: makeDiskDescriptor(name: "shared", collectionId: "late/commit"))
        let second = planner.location(for: makeDiskDescriptor(name: "shared", collectionId: "late:commit"))
        XCTAssertNotEqual(first.key, second.key)
        XCTAssertEqual(first.mediaURL, second.mediaURL)

        func finalize(
            _ contents: String, at location: DownloadableMediaDiskLocation
        ) async throws -> DownloadableMediaDiskFinalization {
            let staged = try makeStagedFile(Data(contents.utf8), name: contents, layout: fixture.layout)
            let result = await fixture.store.finalizeDownload(
                at: staged, location: location, sourceURL: location.descriptor.url
            )
            XCTAssertTrue(result.succeeded)
            return result
        }

        let older = try await finalize("older", at: first)
        let firstGeneration = try XCTUnwrap(fixture.store.fileGeneration(for: first.mediaURL))
        let newer = try await finalize("newer", at: second)
        let generation = try XCTUnwrap(fixture.store.fileGeneration(for: second.mediaURL))
        XCTAssertNotEqual(generation, firstGeneration)
        let committedNewer = await files.commit(newer, at: second)
        XCTAssertTrue(committedNewer)
        XCTAssertEqual(fixture.store.fileGeneration(for: second.mediaURL), generation)

        let committedOlder = await files.commit(older, at: first)
        XCTAssertTrue(committedOlder)
        XCTAssertEqual(fixture.store.fileGeneration(for: second.mediaURL), generation)
        let staleRemoval = await fixture.store.removePair(
            at: first, ifGeneration: firstGeneration, token: DownloadableMediaFileRemovalToken()
        )
        XCTAssertNil(staleRemoval)
        for location in [first, second] {
            let url = try XCTUnwrap(files.knownFile(forKey: location.key)?.url)
            XCTAssertEqual(url, second.mediaURL)
            XCTAssertEqual(try Data(contentsOf: url), Data("newer".utf8))
        }

        let replacement = try await finalize("replacement", at: first)
        let unrelated = planner.location(for: makeDiskDescriptor(name: "unrelated"))
        _ = try await finalize("unrelated", at: unrelated)
        XCTAssertFalse(fixture.store.isMutationGenerationCurrent(replacement.mutationGeneration))
        let committedReplacement = await files.commit(replacement, at: first)
        XCTAssertTrue(committedReplacement)
        let latest = try XCTUnwrap(fixture.store.fileGeneration(for: second.mediaURL))
        XCTAssertNotEqual(latest, generation)
        XCTAssertEqual(try Data(contentsOf: second.mediaURL), Data("replacement".utf8))
        let removal = await fixture.store.removePair(
            at: first, ifGeneration: latest, token: DownloadableMediaFileRemovalToken()
        )
        XCTAssertTrue(try XCTUnwrap(removal).mediaURLIsUnavailable)
        XCTAssertNil(fixture.store.fileGeneration(for: first.mediaURL))
    }

    func testDiskEvictionPreservesProtectedMediaAndMetadataPair() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let protectedDescriptor = makeDiskDescriptor(
            name: "protected",
            collectionId: "eviction"
        )
        let evictedDescriptor = makeDiskDescriptor(
            name: "evicted",
            collectionId: "eviction",
            tokenIndex: 1
        )
        let protectedLocation = fixture.layout.location(for: protectedDescriptor)
        let evictedLocation = fixture.layout.location(for: evictedDescriptor)

        for (name, location) in [
            ("protected", protectedLocation),
            ("evicted", evictedLocation),
        ] {
            let stagedURL = try makeStagedFile(
                Data(name.utf8),
                name: name,
                layout: fixture.layout
            )
            let finalization = await fixture.store.finalizeDownload(
                at: stagedURL,
                location: location,
                sourceURL: location.descriptor.url
            )
            XCTAssertTrue(finalization.succeeded)
        }

        let eviction = await fixture.store.evictFilesOutsideWindow(
            collectionId: protectedDescriptor.collectionId,
            protectedFileNames: Set(
                fixture.layout.fileNames(for: protectedDescriptor)
            )
        )

        XCTAssertTrue(eviction.didRemoveItem)
        XCTAssertFalse(eviction.wasCancelled)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: protectedLocation.mediaURL.path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: protectedLocation.metadataURL.path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: evictedLocation.mediaURL.path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: evictedLocation.metadataURL.path
        ))
    }

    private func makeDiskFixture() throws -> (
        rootURL: URL,
        layout: DownloadableMediaCacheLayout,
        store: DownloadableMediaDiskStore
    ) {
        let rootURL = try makeTemporaryDirectory()
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: rootURL.appendingPathComponent("cache", isDirectory: true),
            stagingRoot: rootURL.appendingPathComponent("staging", isDirectory: true)
        )
        return (
            rootURL,
            layout,
            DownloadableMediaDiskStore(layout: layout)
        )
    }

    private func makeDiskDescriptor(
        name: String,
        collectionId: String = "disk-store",
        tokenIndex: Int = 0
    ) -> CollectionCatalogDownloadableMediaDescriptor {
        CollectionCatalogDownloadableMediaDescriptor(
            collectionId: collectionId,
            tokenId: name,
            tokenIndex: tokenIndex,
            media: .staticImage(
                url: URL(string: "https://example.com/\(name).webp")!,
                fileExtension: "webp"
            ),
            purpose: .collectionBrowserThumbnail
        )
    }

    private func makeStagedFile(
        _ data: Data,
        name: String,
        layout: DownloadableMediaCacheLayout
    ) throws -> URL {
        try FileManager.default.createDirectory(
            at: layout.stagingRoot,
            withIntermediateDirectories: true
        )
        let url = layout.stagingRoot.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}

nonisolated private struct ControlledDownloadableMediaDownloaderSnapshot:
    Sendable {
    let startedRequestIDs: [UUID]
    let activeRequestIDs: Set<UUID>
    let cancelledRequestIDs: Set<UUID>
    let priorityEvents: [ControlledDownloadableMediaPriorityEvent]

    var activeRequestCount: Int {
        activeRequestIDs.count
    }
}

nonisolated private struct ControlledDownloadableMediaPriorityEvent:
    Equatable, Sendable {
    let priority: Float
    let requestID: UUID
    let revision: UInt64
    let effectivePriority: Float
    let effectiveRevision: UInt64
}

private actor ControlledDownloadableMediaDownloader:
    DownloadableMediaDownloading {

    private struct ActiveRequest {
        let request: DownloadableMediaDownloadRequest
        let continuation:
            CheckedContinuation<DownloadableMediaDownloadResult, Never>
    }

    private struct CountWaiter {
        let id: UUID
        let count: Int
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private struct CancellationWaiter {
        let id: UUID
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private struct PriorityEventWaiter {
        let id: UUID
        let requestID: UUID
        let priority: Float
        let afterRevision: UInt64
        let request:
            DownloadableMediaAsyncRequest<ControlledDownloadableMediaPriorityEvent?>
    }

    private var activeRequests = [UUID: ActiveRequest]()
    private var startedRequests = [DownloadableMediaDownloadRequest]()
    private var cancelledRequestIDs = Set<UUID>()
    private var priorityEvents = [ControlledDownloadableMediaPriorityEvent]()
    private var effectivePriorities = [UUID: (priority: Float, revision: UInt64)]()
    private var startedRequestWaiters = [CountWaiter]()
    private var priorityUpdateWaiters = [CountWaiter]()
    private var cancellationWaiters = [UUID: [CancellationWaiter]]()
    private var priorityEventWaiters = [PriorityEventWaiter]()

    func download(
        _ request: DownloadableMediaDownloadRequest
    ) async -> DownloadableMediaDownloadResult {
        guard !Task.isCancelled,
              !cancelledRequestIDs.contains(request.id) else {
            return .failure(.cancelled)
        }
        return await withCheckedContinuation { continuation in
            activeRequests[request.id] = ActiveRequest(
                request: request,
                continuation: continuation
            )
            startedRequests.append(request)
            if effectivePriorities[request.id] == nil {
                effectivePriorities[request.id] = (request.priority, 0)
            }
            resumeCountWaiters(
                &startedRequestWaiters,
                currentCount: startedRequests.count
            )
        }
    }

    func setPriority(
        _ priority: Float,
        for requestID: UUID,
        revision: UInt64
    ) {
        if let current = effectivePriorities[requestID] {
            if revision >= current.revision {
                effectivePriorities[requestID] = (priority, revision)
            }
        } else {
            effectivePriorities[requestID] = (priority, revision)
        }
        let effective = effectivePriorities[requestID]!
        let event = ControlledDownloadableMediaPriorityEvent(
            priority: priority,
            requestID: requestID,
            revision: revision,
            effectivePriority: effective.priority,
            effectiveRevision: effective.revision
        )
        priorityEvents.append(event)
        resumeCountWaiters(
            &priorityUpdateWaiters,
            currentCount: priorityEvents.count
        )
        resumePriorityEventWaiters(with: event)
    }

    func cancel(requestID: UUID) {
        guard cancelledRequestIDs.insert(requestID).inserted else { return }
        if let activeRequest = activeRequests.removeValue(forKey: requestID) {
            activeRequest.continuation.resume(returning: .failure(.cancelled))
        }
        cancellationWaiters.removeValue(forKey: requestID)?.forEach {
            $0.request.finish(())
        }
    }

    func cancelAll() {
        for requestID in Array(activeRequests.keys) {
            cancel(requestID: requestID)
        }
    }

    func waitForStartedRequestCount(_ count: Int) async {
        guard startedRequests.count < count else { return }
        let waiter = CountWaiter(
            id: UUID(),
            count: count,
            request: DownloadableMediaAsyncRequest<Void>()
        )
        startedRequestWaiters.append(waiter)
        defer {
            startedRequestWaiters.removeAll { $0.id == waiter.id }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func waitForPriorityUpdateCount(_ count: Int) async {
        guard priorityEvents.count < count else { return }
        let waiter = CountWaiter(
            id: UUID(),
            count: count,
            request: DownloadableMediaAsyncRequest<Void>()
        )
        priorityUpdateWaiters.append(waiter)
        defer {
            priorityUpdateWaiters.removeAll { $0.id == waiter.id }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func waitForCancellation(of requestID: UUID) async {
        guard !cancelledRequestIDs.contains(requestID) else { return }
        let waiter = CancellationWaiter(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<Void>()
        )
        cancellationWaiters[requestID, default: []].append(waiter)
        defer {
            cancellationWaiters[requestID]?.removeAll { $0.id == waiter.id }
            if cancellationWaiters[requestID]?.isEmpty == true {
                cancellationWaiters.removeValue(forKey: requestID)
            }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func waitForEffectivePriority(
        _ priority: Float,
        requestID: UUID,
        afterRevision: UInt64 = 0
    ) async -> ControlledDownloadableMediaPriorityEvent? {
        if let event = matchingPriorityEvent(
            priority,
            requestID: requestID,
            afterRevision: afterRevision
        ) {
            return event
        }
        let waiter = PriorityEventWaiter(
            id: UUID(),
            requestID: requestID,
            priority: priority,
            afterRevision: afterRevision,
            request: DownloadableMediaAsyncRequest<
                ControlledDownloadableMediaPriorityEvent?
            >()
        )
        priorityEventWaiters.append(waiter)
        defer {
            priorityEventWaiters.removeAll { $0.id == waiter.id }
        }
        return await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: nil)
        }
    }

    func startedRequest(
        at index: Int
    ) -> DownloadableMediaDownloadRequest {
        startedRequests[index]
    }

    func startedRequest(
        for sourceURL: URL
    ) -> DownloadableMediaDownloadRequest? {
        startedRequests.first { $0.sourceURL == sourceURL }
    }

    func latestStartedRequest(
        for sourceURL: URL
    ) -> DownloadableMediaDownloadRequest? {
        startedRequests.last { $0.sourceURL == sourceURL }
    }

    func fail(requestID: UUID, reason: DownloadableMediaDownloadFailure = .transport) {
        activeRequests.removeValue(forKey: requestID)?.continuation.resume(returning: .failure(reason))
    }

    func succeed(requestID: UUID, data: Data) -> Bool {
        guard let activeRequest = activeRequests.removeValue(
            forKey: requestID
        ) else {
            return false
        }
        let stagedURL = activeRequest.request.stagingRoot.appendingPathComponent(
            UUID().uuidString
        )
        do {
            try FileManager.default.createDirectory(
                at: activeRequest.request.stagingRoot,
                withIntermediateDirectories: true
            )
            try data.write(to: stagedURL)
            activeRequest.continuation.resume(
                returning: .success(
                    stagedURL: stagedURL,
                    sourceURL: activeRequest.request.sourceURL
                )
            )
            return true
        } catch {
            activeRequest.continuation.resume(returning: .failure(.staging))
            return false
        }
    }

    func snapshot() -> ControlledDownloadableMediaDownloaderSnapshot {
        ControlledDownloadableMediaDownloaderSnapshot(
            startedRequestIDs: startedRequests.map(\.id),
            activeRequestIDs: Set(activeRequests.keys),
            cancelledRequestIDs: cancelledRequestIDs,
            priorityEvents: priorityEvents
        )
    }

    private func resumeCountWaiters(
        _ waiters: inout [CountWaiter],
        currentCount: Int
    ) {
        var pendingWaiters = [CountWaiter]()
        for waiter in waiters {
            if currentCount >= waiter.count {
                waiter.request.finish(())
            } else {
                pendingWaiters.append(waiter)
            }
        }
        waiters = pendingWaiters
    }

    private func matchingPriorityEvent(
        _ priority: Float,
        requestID: UUID,
        afterRevision: UInt64
    ) -> ControlledDownloadableMediaPriorityEvent? {
        priorityEvents.first {
            $0.requestID == requestID
                && $0.effectivePriority == priority
                && $0.effectiveRevision == $0.revision
                && $0.effectiveRevision > afterRevision
        }
    }

    private func resumePriorityEventWaiters(
        with event: ControlledDownloadableMediaPriorityEvent
    ) {
        var pendingWaiters = [PriorityEventWaiter]()
        for waiter in priorityEventWaiters {
            if event.requestID == waiter.requestID,
               event.effectivePriority == waiter.priority,
               event.effectiveRevision == event.revision,
               event.effectiveRevision > waiter.afterRevision {
                waiter.request.finish(event)
            } else {
                pendingWaiters.append(waiter)
            }
        }
        priorityEventWaiters = pendingWaiters
    }
}

private actor ControlledDownloadableMediaImageDecoder:
    DownloadableMediaVariantImageDecoding {

    private struct PendingDecode {
        let id: UUID
        let request: DownloadableMediaAsyncRequest<
            DownloadableMediaDecodedImageTransfer?
        >
    }

    private struct CountWaiter {
        let id: UUID
        let count: Int
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private var pendingDecodes = [PendingDecode]()
    private var decodeStartGate: DownloadableMediaAsyncRequest<Void>?
    private var decodeAttemptCountValue = 0
    private var startedDecodeCountValue = 0
    private var startedVariants = [DownloadableMediaImageDecodeVariant]()
    private var startedFileURLs = [URL]()
    private var decodeAttemptWaiters = [CountWaiter]()
    private var startedDecodeWaiters = [CountWaiter]()

    func decode(
        at fileURL: URL,
        variant: DownloadableMediaImageDecodeVariant,
        generation: DownloadableMediaImageDecodeGeneration
    ) async -> DownloadableMediaDecodedImageTransfer? {
        decodeAttemptCountValue += 1
        resumeCountWaiters(
            &decodeAttemptWaiters,
            currentCount: decodeAttemptCountValue
        )
        if let decodeStartGate {
            await decodeStartGate.wait()
        }
        guard generation.beginIfCurrent() else { return nil }
        let pendingDecode = PendingDecode(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<
                DownloadableMediaDecodedImageTransfer?
            >()
        )
        pendingDecodes.append(pendingDecode)
        startedDecodeCountValue += 1
        startedVariants.append(variant.normalized)
        startedFileURLs.append(fileURL)
        resumeStartedDecodeWaiters()
        defer {
            pendingDecodes.removeAll { $0.id == pendingDecode.id }
        }
        return await withTaskCancellationHandler {
            await pendingDecode.request.wait()
        } onCancel: {
            pendingDecode.request.cancel(returning: nil)
        }
    }

    func waitForStartedDecodeCount(_ count: Int) async {
        guard startedDecodeCountValue < count else { return }
        let waiter = CountWaiter(
            id: UUID(),
            count: count,
            request: DownloadableMediaAsyncRequest<Void>()
        )
        startedDecodeWaiters.append(waiter)
        defer {
            startedDecodeWaiters.removeAll { $0.id == waiter.id }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func suspendDecodeStarts() {
        guard decodeStartGate == nil else { return }
        decodeStartGate = DownloadableMediaAsyncRequest<Void>()
    }

    func resumeDecodeStarts() {
        decodeStartGate?.finish(())
        decodeStartGate = nil
    }

    func waitForDecodeAttemptCount(_ count: Int) async {
        guard decodeAttemptCountValue < count else { return }
        let waiter = CountWaiter(
            id: UUID(),
            count: count,
            request: DownloadableMediaAsyncRequest<Void>()
        )
        decodeAttemptWaiters.append(waiter)
        defer {
            decodeAttemptWaiters.removeAll { $0.id == waiter.id }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func startedDecodeCount() -> Int {
        startedDecodeCountValue
    }

    func startedDecodeVariants() -> [DownloadableMediaImageDecodeVariant] {
        startedVariants
    }

    func startedDecodeFileURLs() -> [URL] {
        startedFileURLs
    }

    func completeNext(
        with transfer: DownloadableMediaDecodedImageTransfer?
    ) -> Bool {
        guard !pendingDecodes.isEmpty else { return false }
        pendingDecodes.removeFirst().request.finish(transfer)
        return true
    }

    func cancelAll() {
        resumeDecodeStarts()
        let decodes = pendingDecodes
        pendingDecodes.removeAll()
        decodes.forEach { $0.request.cancel(returning: nil) }
    }

    private func resumeStartedDecodeWaiters() {
        resumeCountWaiters(
            &startedDecodeWaiters,
            currentCount: startedDecodeCountValue
        )
    }

    private func resumeCountWaiters(
        _ waiters: inout [CountWaiter],
        currentCount: Int
    ) {
        var pendingWaiters = [CountWaiter]()
        for waiter in waiters {
            if currentCount >= waiter.count {
                waiter.request.finish(())
            } else {
                pendingWaiters.append(waiter)
            }
        }
        waiters = pendingWaiters
    }
}

private actor ControlledDownloadableMediaAsyncGate {
    private struct Waiter {
        let id: UUID
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private var isPaused = false
    private var isOpen = false
    private var pauseWaiter: Waiter?
    private var pausedWaiters = [Waiter]()

    func pause() async {
        isPaused = true
        pausedWaiters.forEach { $0.request.finish(()) }
        pausedWaiters.removeAll()
        guard !isOpen else { return }
        let waiter = Waiter(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<Void>()
        )
        pauseWaiter = waiter
        defer {
            if pauseWaiter?.id == waiter.id {
                pauseWaiter = nil
            }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func waitUntilPaused() async {
        guard !isPaused else { return }
        let waiter = Waiter(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<Void>()
        )
        pausedWaiters.append(waiter)
        defer {
            pausedWaiters.removeAll { $0.id == waiter.id }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func resume() {
        isOpen = true
        pauseWaiter?.request.finish(())
        pauseWaiter = nil
    }
}

nonisolated final class DownloadableMediaFileRemovalTokenTests: XCTestCase {

    func testSuccessfulRemovalDeletesFile() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)
        let token = DownloadableMediaFileRemovalToken()

        XCTAssertEqual(token.removeIfActive(at: fileURL), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCancelledRemovalLeavesFileInPlace() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)
        let token = DownloadableMediaFileRemovalToken()

        token.cancel()

        XCTAssertEqual(token.removeIfActive(at: fileURL), .cancelled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCancelledPairRemovalLeavesBothFilesInPlace() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        try Data("cached".utf8).write(to: primaryURL)
        try Data("metadata".utf8).write(to: sidecarURL)
        let token = DownloadableMediaFileRemovalToken()

        token.cancel()
        let removal = token.removePairIfActive(
            primaryURL: primaryURL,
            sidecarURL: sidecarURL
        )

        XCTAssertEqual(removal.primary, .cancelled)
        XCTAssertNil(removal.sidecar)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    func testFailedCleanupIsStagedForLaterRemoval() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)
        let attemptedURL = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let token = DownloadableMediaFileRemovalToken(removeItem: { url in
            attemptedURL.withLock { $0 = url }
            throw DownloadableMediaFileRemovalTestError.expected
        })

        let result = token.removeIfActive(at: fileURL)

        XCTAssertEqual(result, .stagedForCleanup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNotNil(attemptedURL.withLock { $0 })
        XCTAssertTrue(token.isActive)
    }

    func testFailedPrimaryRemovalLeavesSidecarInPlace() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        try Data("metadata".utf8).write(to: sidecarURL)
        let token = DownloadableMediaFileRemovalToken()

        let removal = token.removePairIfActive(
            primaryURL: primaryURL,
            sidecarURL: sidecarURL
        )

        XCTAssertEqual(removal.primary, .notRemoved)
        XCTAssertNil(removal.sidecar)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    func testSuccessfulPairRemovalDeletesBothFiles() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        try Data("cached".utf8).write(to: primaryURL)
        try Data("metadata".utf8).write(to: sidecarURL)
        let token = DownloadableMediaFileRemovalToken()

        let removal = token.removePairIfActive(
            primaryURL: primaryURL,
            sidecarURL: sidecarURL
        )

        XCTAssertEqual(removal.primary, .removed)
        XCTAssertEqual(removal.sidecar, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: primaryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    func testCancellationDoesNotWaitForInFlightRemoval() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let removalStarted = DispatchSemaphore(value: 0)
        let allowRemoval = DispatchSemaphore(value: 0)
        let removalFinished = DispatchSemaphore(value: 0)
        let cancellationFinished = DispatchSemaphore(value: 0)
        let token = DownloadableMediaFileRemovalToken(removeItem: { url in
            removalStarted.signal()
            allowRemoval.wait()
            try? FileManager.default.removeItem(at: url)
        })
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)

        DispatchQueue.global().async {
            _ = token.removeIfActive(at: fileURL)
            removalFinished.signal()
        }
        XCTAssertEqual(removalStarted.wait(timeout: .now() + 1), .success)

        DispatchQueue.global().async {
            token.cancel()
            cancellationFinished.signal()
        }
        XCTAssertEqual(cancellationFinished.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(token.isActive)
        XCTAssertEqual(token.removeIfActive(at: fileURL), .cancelled)
        let replacementData = Data("replacement".utf8)
        try replacementData.write(to: fileURL)

        allowRemoval.signal()

        XCTAssertEqual(removalFinished.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(try Data(contentsOf: fileURL), replacementData)
    }

    func testCancellationDuringPrimaryRemovalSkipsSidecar() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        let primaryStarted = DispatchSemaphore(value: 0)
        let allowPrimaryRemoval = DispatchSemaphore(value: 0)
        let pairFinished = DispatchSemaphore(value: 0)
        let cancellationFinished = DispatchSemaphore(value: 0)
        let sidecarRemoved = DispatchSemaphore(value: 0)
        let removalIndex = OSAllocatedUnfairLock(initialState: 0)
        let token = DownloadableMediaFileRemovalToken(removeItem: { url in
            let index = removalIndex.withLock { index in
                defer { index += 1 }
                return index
            }
            if index == 0 {
                primaryStarted.signal()
                allowPrimaryRemoval.wait()
            } else {
                sidecarRemoved.signal()
            }
            try? FileManager.default.removeItem(at: url)
        })
        try Data("cached".utf8).write(to: primaryURL)
        try Data("metadata".utf8).write(to: sidecarURL)

        DispatchQueue.global().async {
            _ = token.removePairIfActive(
                primaryURL: primaryURL,
                sidecarURL: sidecarURL
            )
            pairFinished.signal()
        }
        XCTAssertEqual(primaryStarted.wait(timeout: .now() + 1), .success)

        DispatchQueue.global().async {
            token.cancel()
            cancellationFinished.signal()
        }
        XCTAssertEqual(cancellationFinished.wait(timeout: .now() + 1), .success)
        allowPrimaryRemoval.signal()

        XCTAssertEqual(pairFinished.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(sidecarRemoved.wait(timeout: .now()), .timedOut)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
    }
}

private enum DownloadableMediaFileRemovalTestError: Error {
    case expected
}

nonisolated private func waitForControlledTaskValue<Value: Sendable>(
    _ task: Task<Value, Never>,
    event: String,
    timeout: Duration = .seconds(2)
) async throws -> Value {
    try await waitForControlledEvent(event, timeout: timeout) {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

nonisolated private struct ControlledEventTimeoutError:
    Error, CustomStringConvertible, Sendable {
    let event: String

    var description: String {
        "Timed out waiting for \(event)"
    }
}

nonisolated private func waitForControlledEvent<Value: Sendable>(
    _ event: String,
    timeout: Duration = .seconds(2),
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask {
            try await operation()
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw ControlledEventTimeoutError(event: event)
        }
        guard let value = try await group.next() else {
            throw ControlledEventTimeoutError(event: event)
        }
        group.cancelAll()
        return value
    }
}

nonisolated private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString,
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: url,
        withIntermediateDirectories: true
    )
    return url
}
