#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaDecodeDemandTests: MediaCacheTestCase {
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
        fixture.cache.installMemoryCachedImageForTesting(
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
}
#endif
