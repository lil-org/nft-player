#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaDecodeRecoveryTests: MediaCacheTestCase {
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
}
#endif
