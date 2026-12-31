#if DEBUG
import Foundation
import UIKit
import PlayerCatalog
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest
@testable import nft_player_ios

@MainActor
extension DownloadableMediaCacheTests {
    func testQueuedWindowAndFileRequestRecoverOnlyTheMatchingImage() async throws {
        let fixture = try makeControlledCacheFixture()
        let cache = fixture.cache
        let blocker = try await occupyDownloadSlots(in: fixture)
        let item = makeDescriptor(name: "original", collectionId: "sample/alias", tokenIndex: 0)
        let other = makeDescriptor(name: "original", collectionId: "sample:alias", tokenIndex: 0)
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
                && !cache.fileAvailabilityChange(notification, affects: other)
        }
        let download = Task { await cache.file(for: item) }
        defer { download.cancel() }
        try await waitForControlledEvent("file request joined the queued window download") {
            while await cache.fileDemandCountForTesting(for: item) != 1 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        try await freeDownloadSlot(blocker, in: fixture)
        try await completeQueuedDownload(for: item, in: fixture, data: XCTUnwrap(original.pngData()))
        await fulfillment(of: [discovery], timeout: 2)
        let file = try await waitForControlledTaskValue(download, event: "queued file request completed")
        XCTAssertEqual(file, fixture.layout.location(for: item).mediaURL)
        let unrelated = await cache.existingFileURL(for: other)
        XCTAssertNil(unrelated)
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

    func testQueuedDecodeWaitsForLastLeaseAcrossAspectRatios() async throws {
        try await verifyQueuedCacheHit(corrupt: true, withLease: true)
    }

    private func verifyQueuedCacheHit(corrupt: Bool, withLease: Bool = false) async throws {
        let retained = XCTestExpectation(description: "Queued decode deferred cleanup for a leased file")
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
        let sized = PlayerMediaDescriptor(
            collectionId: item.collectionId, tokenId: item.tokenId, tokenIndex: item.tokenIndex,
            media: item.media, purpose: item.purpose, aspectRatio: AspectRatio(width: 4, height: 3)
        )
        let lease = withLease ? fixture.cache.fileLease(for: sized) : nil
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
                await fixture.cache.waitForFileLeaseCountForTesting(for: item, expectedCount: 1)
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

    func testRecoveredOriginalReplacesWebFallbackAndThumbnail() async throws {
        try await checkRecoveredImage(withThumbnail: false, navigateAway: false)
        try await checkRecoveredImage(withThumbnail: true, navigateAway: false)
    }

    func testRecoveredOriginalCannotReplaceNewerPage() async throws {
        try await checkRecoveredImage(withThumbnail: true, navigateAway: true)
    }

    func testExternalDisplayPresentsRecoveredOriginal() async throws {
        let source = try CollectionTokenFixtures.source(collectionId: "allstarz")
        let id = source.id
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = try XCTUnwrap(fixture.cache.prepareWindow(
            for: .init(collectionId: id, tokenIndex: 0, tokenCount: 1), ownerId: UUID(), direction: .forward, using: .init(source: source)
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
        let item = PlayerMediaDescriptor(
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

    func testManualRetryRejectsLeasedFailedGIFAndPlaysReplacementAfterRelease() async throws {
        let fixture = try makeControlledCacheFixture()
        let cache = fixture.cache
        let item = try playerGIFWindow().currentDescriptor
        let url = try await indexMediaFile(for: item, in: fixture, data: Data("invalid GIF".utf8))
        let generation = try XCTUnwrap(cache.fileGeneration(for: url))
        let lease = cache.fileLease(for: item)
        defer { lease.release() }
        let renderer = PageMediaRendererSpy()
        let player = mediaPlayer(cache: cache, renderer: renderer)
        defer { player.clear() }

        let presented = expectation(description: "Original GIF requested")
        renderer.onLocalContent = { presented.fulfill() }
        player.render(.downloadable(.init(item)))
        await fulfillment(of: [presented], timeout: 3)
        renderer.onLocalContent = nil
        let original = try XCTUnwrap(renderer.localContents.first)
        await original.fail()
        let fallback = try XCTUnwrap(renderer.inlineContents.first)
        await fallback.fail()

        let retry = try XCTUnwrap(renderer.retry)
        renderer.retry = nil
        retry()
        try await waitForControlledEvent("Retry offered again for the leased GIF") { @MainActor in
            while renderer.localContents.count == 1 && renderer.retry == nil {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        XCTAssertEqual(renderer.localContents.count, 1)
        XCTAssertEqual(cache.fileGeneration(for: url), generation)
        let held = await fixture.downloader.snapshot()
        XCTAssertTrue(held.startedRequestIDs.isEmpty)
        let retryAfterRelease = try XCTUnwrap(renderer.retry)

        lease.release()
        await cache.waitForFileLeaseCountForTesting(for: item, expectedCount: 0)
        renderer.retry = nil
        retryAfterRelease()
        try await waitForControlledEvent("Replacement GIF transfer") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let transfer = await fixture.downloader.startedRequest(at: 0)
        XCTAssertEqual(transfer.sourceURL, item.url)
        let replacement = expectation(description: "Replacement GIF requested")
        renderer.onLocalContent = { replacement.fulfill() }
        let gif = try gifData()
        let saved = await fixture.downloader.succeed(requestID: transfer.id, data: gif)
        XCTAssertTrue(saved)
        await fulfillment(of: [replacement], timeout: 3)
        let accepted = await renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)
        XCTAssertEqual(renderer.localContents.count, 2)
        XCTAssertEqual(renderer.inlineContents.count, 1)
        XCTAssertNil(renderer.retry)
        XCTAssertNotEqual(try XCTUnwrap(cache.fileGeneration(for: url)), generation)
        XCTAssertEqual(try Data(contentsOf: url), gif)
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
            XCTAssertEqual(remote.html, PlayerMediaSelection(item).fallbackHTML)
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
}
#endif
