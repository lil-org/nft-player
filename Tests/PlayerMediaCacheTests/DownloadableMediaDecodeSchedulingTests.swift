#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaDecodeSchedulingTests: MediaCacheTestCase {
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
        fixture.cache.installMemoryCachedImageForTesting(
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
            at: .init(collectionId: "overlap", tokenIndex: 0, tokenCount: items.count),
            direction: .forward, capacity: .standard
        ))
        for item in items {
            let location = fixture.layout.location(for: item)
            try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
            try Data([1]).write(to: location.mediaURL)
        }
        fixture.cache.installMemoryCachedImageForTesting(makeImage(.blue), for: items[0])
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

        func install(_ indices: [Int]) throws {
            let descriptors = indices.map { items[$0] }
            let window = try XCTUnwrap(PlayerDownloadableMediaWindow(
                browsing: descriptors, decodeCount: descriptors.count, retaining: [], decodeVariant: .full
            ))
            fixture.cache.prepareWindow(window, ownerId: owner)
        }

        try install([0, 1, 2, 3, 4, 5])
        try await waitForControlledEvent("initial foreground decode") {
            try await fixture.cache.waitForWindowWorkForTesting()
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        XCTAssertTrue(fixture.cache.hasActiveImageDecodeForTesting(for: items[2]))
        XCTAssertTrue(fixture.cache.hasActiveImageDecodeForTesting(for: items[5]))

        try install([4, 3, 6, 1, 0])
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
            await fixture.cache.imageEntry(for: current) { preview in
                XCTAssertTrue(fixture.cache.cachedDecodedImage(for: current, variant: .playbackPreview) === preview.image)
                fixture.cache.cancelAllDownloads()
                XCTAssertNil(fixture.cache.anyCachedDecodedImageEntry(for: current))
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
}
#endif
