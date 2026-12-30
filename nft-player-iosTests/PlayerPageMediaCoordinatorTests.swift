import UIKit
@_spi(Testing) import PlayerMediaCache
import WebKit
import PlayerMedia
import XCTest
@testable import nft_player_ios

nonisolated final class PlayerPageMediaCoordinatorTests: CollectionTokenFixtureTestCase {}

@MainActor
extension PlayerPageMediaCoordinatorTests {
#if DEBUG
    private func testImage(width: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: width), format: format).image { _ in }
    }

    private func postDecode(_ descriptor: PlayerMediaDescriptor, to center: NotificationCenter) {
        center.post(
            name: .downloadableMediaCacheDecodedImageDidBecomeAvailable,
            object: DownloadableMediaCacheDecodedImageAvailability(
                collectionId: descriptor.collectionId, tokenIndex: descriptor.tokenIndex
            )
        )
    }

    func testGridPreviewUpgradesThroughLatePreviewAndStopsObservingAfterOriginal() async {
        let fixture = PageMediaFixture.staticImage()
        let cache = DownloadableMediaCache.shared
        let gate = PageMediaGate()
        let original = testImage(width: 640)
        let preview = testImage(width: 320)
        let done = expectation(description: "Original displayed")
        let coordinator = fixture.makeCoordinator()
        var loads = 0
        fixture.isZooming = true
        fixture.cachedThumbnail = testImage(width: 100)
        fixture.imageLoader = { [item = fixture.descriptor] descriptor, policy in
            loads += 1
            XCTAssertEqual(descriptor, item)
            XCTAssertEqual(policy, .foreground)
            await gate.wait()
            return original
        }
        fixture.onMetrics = { metrics, _ in
            if metrics == .staticImage(original.size) { done.fulfill() }
        }
        coordinator.render(.downloadable(.init(fixture.descriptor), cached: .init(
            image: testImage(width: 140), variant: .downsampled(maxPixelWidth: 140)
        )))
        cache.installDecodedImageForTesting(preview, for: fixture.descriptor, variant: .playbackPreview)
        defer { cache.removeDecodedImageForTesting(for: fixture.descriptor, variant: .playbackPreview) }
        postDecode(fixture.adjacent, to: fixture.notificationCenter)
        XCTAssertEqual(fixture.renderer.displayedImages.count, 1)
        postDecode(fixture.descriptor, to: fixture.notificationCenter)
        XCTAssertTrue(fixture.renderer.displayedImages.last === preview)
        await gate.release()
        await fulfillment(of: [done], timeout: 1)
        cache.installDecodedImageForTesting(testImage(width: 800), for: fixture.descriptor, variant: .playbackPreview)
        postDecode(fixture.descriptor, to: fixture.notificationCenter)
        XCTAssertTrue(fixture.renderer.displayedImages.last === original)
        XCTAssertEqual(fixture.metrics.map(\.policy), [.reset, .preserveActiveZoom, .preserveActiveZoom])
        XCTAssertFalse(fixture.renderer.animated)
        XCTAssertEqual(loads, 1)
    }

    func testOriginalArrivingBeforeAnyPreviewPreservesActiveZoom() async {
        let fixture = PageMediaFixture.staticImage()
        let coordinator = fixture.makeCoordinator()
        let original = testImage(width: 640)
        let loaded = expectation(description: "Original displayed")
        fixture.imageLoader = { [item = fixture.descriptor] descriptor, _ in
            descriptor == item ? original : nil
        }
        fixture.onMetrics = { _, _ in loaded.fulfill() }

        coordinator.render(fixture.request())
        fixture.isZooming = true
        await fulfillment(of: [loaded], timeout: 1)

        XCTAssertTrue(fixture.renderer.displayedImages.last === original)
        XCTAssertEqual(fixture.metrics.map(\.policy), [.preserveActiveZoom])
        XCTAssertFalse(fixture.renderer.animated)
    }

    func testLateGridPreviewDoesNotCancelSharperThumbnailAfterOriginalFails() async {
        let fixture = PageMediaFixture.staticImage()
        let coordinator = fixture.makeCoordinator()
        let gate = PageMediaGate()
        let failed = expectation(description: "Original missing")
        let ready = expectation(description: "Thumbnail displayed")
        let thumbnail = testImage(width: 640)
        fixture.imageLoader = { [item = fixture.descriptor] descriptor, _ in
            if descriptor == item {
                failed.fulfill()
                return nil
            }
            await gate.wait()
            XCTAssertFalse(Task.isCancelled)
            return thumbnail
        }
        fixture.onMetrics = { metrics, _ in
            if metrics == .staticImage(thumbnail.size) { ready.fulfill() }
        }
        coordinator.render(fixture.request())
        fixture.isZooming = true
        let cache = DownloadableMediaCache.shared
        cache.installDecodedImageForTesting(testImage(width: 140), for: fixture.descriptor, variant: .playbackPreview)
        defer { cache.removeDecodedImageForTesting(for: fixture.descriptor, variant: .playbackPreview) }
        postDecode(fixture.descriptor, to: fixture.notificationCenter)
        XCTAssertEqual(fixture.metrics.first?.policy, .preserveActiveZoom)
        await fulfillment(of: [failed], timeout: 1)
        XCTAssertEqual(fixture.renderer.displayedImages.last?.size.width, 140)
        await gate.release()
        await fulfillment(of: [ready], timeout: 1)
        XCTAssertTrue(fixture.renderer.displayedImages.last === thumbnail)
        XCTAssertTrue(fixture.renderer.webContents.isEmpty)
    }

    private func storeThumbnail(_ image: UIImage, for descriptor: PlayerMediaDescriptor) throws {
        let cache = DownloadableMediaCache.shared
        let file = cache.cachedFileURLForTesting(for: descriptor)
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            await cache.applyRemovedMediaURLsForTesting([file])
            await cache.removeMemoryCachedImageForTesting(for: descriptor)
        }
        try XCTUnwrap(image.pngData()).write(to: file)
    }

    private func makeThumbnailDescriptor() -> PlayerMediaDescriptor {
        PlayerMediaDescriptor(
            collectionId: UUID().uuidString, tokenId: "0", tokenIndex: 0,
            media: .staticImage(url: URL(string: "https://cdn.lil.org/player/test/thumbs/0.webp")!, fileExtension: "webp"),
            purpose: .collectionBrowserThumbnail
        )
    }

    func testNativeCardShowsGridPreviewThenUpgradesFromDiskWithoutNetwork() async throws {
        let card = try XCTUnwrap(CollectionCatalog.nativeMetalCardStaticMediaDescriptor(
            renderKind: .cardNft2, tokenIndex: 0
        ))
        let thumbnail = makeThumbnailDescriptor()
        let cache = DownloadableMediaCache.shared
        let grid = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 256)
        cache.installDecodedImageForTesting(testImage(width: 256), for: thumbnail, variant: grid)
        defer { cache.removeDecodedImageForTesting(for: thumbnail, variant: grid) }
        try storeThumbnail(testImage(width: 420), for: thumbnail)

        let view = UIView()
        var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: cache)
        dependencies.thumbnailDescriptor = { _ in thumbnail }
        dependencies.image = { descriptor, policy in
            XCTAssertEqual(policy, .localOnly)
            return await cache.image(for: descriptor, policy: policy)
        }
        let coordinator = PlayerPageMediaCoordinator(
            renderer: FullscreenTokenMediaRenderer(containerView: view), dependencies: dependencies,
            onContentMetrics: { _, _ in }, hasActiveZoomTransform: { false }
        )
        coordinator.render(.nativeCard(tokenId: "unavailable", kind: .cardNft2, descriptor: card))
        let overlay = try XCTUnwrap(view.subviews.flatMap(\.subviews).compactMap {
            $0 as? NativeMetalCardCornerMaskedImageView
        }.first)
        XCTAssertEqual(overlay.image?.cgImage?.width, 256)
        let deadline = Date().addingTimeInterval(2)
        while overlay.image?.cgImage?.width == 256, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(overlay.image?.cgImage?.width, 420)
    }

    func testAnimatedMediaShowsCachedGridImageThenFullThumbnail() async throws {
        let fixture = PageMediaFixture()
        let thumbnail = makeThumbnailDescriptor()
        let cache = DownloadableMediaCache.shared
        let grid = DownloadableMediaImageDecodeVariant.downsampled(maxPixelWidth: 320)
        cache.installDecodedImageForTesting(testImage(width: 320), for: thumbnail, variant: grid)
        defer { cache.removeDecodedImageForTesting(for: thumbnail, variant: grid) }
        try storeThumbnail(testImage(width: 640), for: thumbnail)
        let loaded = expectation(description: "Full thumbnail displayed")
        var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: cache)
        dependencies.thumbnailDescriptor = { _ in thumbnail }
        let coordinator = PlayerPageMediaCoordinator(
            renderer: fixture.renderer, dependencies: dependencies,
            onContentMetrics: { metrics, policy in
                if case .staticImage(let size) = metrics, size.width == 640 {
                    XCTAssertEqual(policy, .preserveActiveZoom)
                    loaded.fulfill()
                }
            },
            hasActiveZoomTransform: { false }
        )
        coordinator.render(fixture.request())
        XCTAssertEqual(fixture.renderer.displayedImages.last?.cgImage?.width, 320)
        XCTAssertEqual(fixture.renderer.clearCount, 0)
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(fixture.renderer.displayedImages.last?.cgImage?.width, 640)
    }

    func testPlanetPeppaPreviewsUseTheRequestedOriginalInsteadOfTheGlobalRow() throws {
        let item = try prepareCollectionFixture("planet_peppa").item
        let global = try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(
            specificCollectionId: item.id, tokenIndex: 0
        ))
        let url = global.url.deletingLastPathComponent().appendingPathComponent("replacement.webp")
        let requested = PlayerMediaDescriptor(
            collectionId: item.id, tokenId: "replacement", tokenIndex: 0,
            media: .staticImage(url: url, fileExtension: "webp")
        )
        let animated = PlayerMediaDescriptor(
            collectionId: item.id, tokenId: requested.tokenId, tokenIndex: 0,
            media: .animatedImage(url: url.deletingPathExtension().appendingPathExtension("gif"), fileExtension: "gif")
        )
        let thumbnail = CollectionCatalog.collectionBrowseThumbnailDescriptor(for: requested)
        XCTAssertTrue(thumbnail.isCollectionBrowserThumbnail)
        XCTAssertEqual(thumbnail, CollectionCatalog.collectionBrowseThumbnailDescriptor(for: animated))
        XCTAssertEqual(CollectionCatalog.collectionBrowseImageSources(for: thumbnail).largeDescriptor, thumbnail)
        let cache = DownloadableMediaCache.shared
        let originalPreview = testImage(width: 480)
        let thumbnailImage = testImage(width: 260)
        cache.installDecodedImageForTesting(testImage(width: 800), for: global)
        cache.installDecodedImageForTesting(originalPreview, for: requested, variant: .playbackPreview)
        cache.installDecodedImageForTesting(thumbnailImage, for: thumbnail)
        defer {
            cache.removeDecodedImageForTesting(for: global)
            cache.removeDecodedImageForTesting(for: requested, variant: .playbackPreview)
            cache.removeDecodedImageForTesting(for: thumbnail)
        }

        func preview(
            for descriptor: PlayerMediaDescriptor, on surface: PlayerPageMediaCoordinator.Surface
        ) -> UIImage? {
            let renderer = PageMediaRendererSpy()
            let coordinator = PlayerPageMediaCoordinator(
                renderer: renderer, dependencies: .live(cache: cache), surface: surface,
                onContentMetrics: { _, _ in }, hasActiveZoomTransform: { false }
            )
            defer { coordinator.clear() }
            coordinator.render(.downloadable(.init(descriptor), cached: .init(
                image: testImage(width: 140), variant: .downsampled(maxPixelWidth: 140)
            )))
            return renderer.displayedImages.last
        }

        XCTAssertTrue(preview(for: requested, on: .player) === originalPreview)
        XCTAssertTrue(preview(for: animated, on: .externalDisplay) === thumbnailImage)
    }

    func testSharpestCachedImageSurvivesOriginalLoadFailure() async throws {
        try await checkOfflineUpgrade(onDisk: false)
    }

    func testSmallGridPreviewUpgradesFromDiskWhenOriginalFailsOffline() async throws {
        try await checkOfflineUpgrade(onDisk: true)
    }

    private func checkOfflineUpgrade(onDisk: Bool) async throws {
        let id = UUID().uuidString
        func descriptor(_ path: String, purpose: PlayerMediaDescriptor.Purpose) -> PlayerMediaDescriptor {
            PlayerMediaDescriptor(
                collectionId: id, tokenId: "0", tokenIndex: 0,
                media: .staticImage(url: URL(string: "https://cdn.lil.org/player/test/\(path)")!, fileExtension: "webp"),
                purpose: purpose
            )
        }
        let original = descriptor("0.webp", purpose: .primary)
        let thumbnail = descriptor("thumbs/0.webp", purpose: .collectionBrowserThumbnail)
        let sources = CollectionCatalog.collectionBrowseImageSources(for: thumbnail)
        let grid = try XCTUnwrap(sources.smallestThumbnailDescriptor)
        let cache = DownloadableMediaCache.shared
        let sharp = testImage(width: 640)
        cache.installDecodedImageForTesting(testImage(width: 140), for: grid)
        defer {
            for item in [grid, thumbnail, sources.largeDescriptor] { cache.removeDecodedImageForTesting(for: item) }
        }
        if onDisk {
            try storeThumbnail(sharp, for: thumbnail)
        } else {
            cache.installDecodedImageForTesting(sharp, for: thumbnail)
        }
        var dependencies = PlayerPageMediaCoordinator.Dependencies.live(cache: cache)
        dependencies.thumbnailDescriptor = { _ in thumbnail }
        let failed = expectation(description: "Original unavailable")
        let upgraded = expectation(description: "Sharper preview displayed")
        dependencies.image = { item, policy in
            if item == thumbnail {
                XCTAssertEqual(policy, .localOnly)
                return await cache.image(for: item, policy: policy)
            }
            XCTAssertEqual(item, original)
            XCTAssertEqual(policy, .foreground)
            failed.fulfill()
            return nil
        }
        let view = UIView()
        let coordinator = PlayerPageMediaCoordinator(
            renderer: FullscreenTokenMediaRenderer(containerView: view), dependencies: dependencies,
            onContentMetrics: { _, policy in if policy == .preserveActiveZoom { upgraded.fulfill() } },
            hasActiveZoomTransform: { true }
        )
        coordinator.render(.downloadable(.init(original)))
        let imageView = try XCTUnwrap(view.subviews.compactMap { $0 as? UIImageView }.first)
        XCTAssertEqual(imageView.image?.cgImage?.width, onDisk ? 140 : 640)
        if !onDisk {
            cache.installDecodedImageForTesting(testImage(width: 800), for: sources.largeDescriptor)
            postDecode(original, to: cache.notificationCenter)
        }
        await fulfillment(of: [failed, upgraded], timeout: 2)
        XCTAssertEqual(imageView.image?.cgImage?.width, onDisk ? 640 : 800)
        XCTAssertFalse(imageView.isHidden)
    }

    func testNavigationCancelsBothRequestsAndRejectsStaleImages() async {
        let fixture = PageMediaFixture.staticImage()
        let coordinator = fixture.makeCoordinator()
        let original = PageMediaGate()
        let thumbnail = PageMediaGate()
        let started = expectation(description: "Both requests pending")
        let cancelled = expectation(description: "Both requests cancelled")
        started.expectedFulfillmentCount = 2
        cancelled.expectedFulfillmentCount = 2
        fixture.imageLoader = { [item = fixture.descriptor, image = fixture.thumbnailImage] descriptor, _ in
            started.fulfill()
            await (descriptor == item ? original : thumbnail).wait()
            XCTAssertTrue(Task.isCancelled)
            cancelled.fulfill()
            return image
        }
        coordinator.render(fixture.request())
        await fulfillment(of: [started], timeout: 1)
        coordinator.render(.downloadable(.init(fixture.descriptor), cached: .init(
            image: testImage(width: 640), variant: .full
        )))
        await original.release()
        await thumbnail.release()
        await fulfillment(of: [cancelled], timeout: 1)
        XCTAssertEqual(fixture.renderer.displayedImages.map(\.size.width), [640])
        XCTAssertTrue(fixture.renderer.webContents.isEmpty)
    }
#endif

    func testRendererKeepsReplacementImageWhenOldValidationFinishes() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        let renderer = FullscreenTokenMediaRenderer(containerView: host.view)
        defer {
            renderer.clearContent()
            window.isHidden = true
            window.rootViewController = nil
        }

        let images = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30))
        let preview = images.image { _ in }
        let replacement = images.image { _ in }
        let source = "data:image/png;base64," + (try XCTUnwrap(preview.pngData())).base64EncodedString()
        let validating = expectation(description: "Decoded image awaiting validation")
        let finished = expectation(description: "Validation completed after replacement")
        let gate = PageMediaGate()
        renderer.renderWebMedia(
            PlayerMediaHTML.createImageHTML(imageURL: source), contentKind: .image,
            location: .inline, provisionalImage: preview
        ) { outcome in
            XCTAssertTrue(outcome.isPresented)
            validating.fulfill()
            await gate.wait()
            XCTAssertTrue(Task.isCancelled)
            finished.fulfill()
            return true
        }
        window.layoutIfNeeded()
        await fulfillment(of: [validating], timeout: 10)
        let imageView = host.view.subviews.compactMap { $0 as? UIImageView }.first
        XCTAssertTrue(imageView?.image === preview)
        renderer.displayLoadedImage(replacement, key: 1)
        await gate.release()
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertTrue(imageView?.image === replacement)
        XCTAssertEqual(imageView?.isHidden, false)
        XCTAssertEqual(host.view.subviews.compactMap { $0 as? WKWebView }.first?.isHidden, true)
    }

    func testClearRejectsOldReadinessAndRemovesCacheObservation() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Local content rendered")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [rendered], timeout: 1)
        let content = try XCTUnwrap(fixture.renderer.localContents.last)

        coordinator.clear()
        let readsAfterClear = fixture.localFileReadCount
        fixture.publishAvailability()
        let accepted = await content.succeed()

        XCTAssertEqual(accepted, false)
        XCTAssertEqual(fixture.localFileReadCount, readsAfterClear)
        XCTAssertEqual(fixture.renderer.clearCount, 1)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
    }

    func testReplacedFileRejectsOldReadinessAndRendersNewVersion() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let firstRender = expectation(description: "First local version")
        fixture.renderer.onLocalContent = { firstRender.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [firstRender], timeout: 1)
        let original = try XCTUnwrap(fixture.renderer.localContents.last)

        fixture.revision = 2
        let replacementRender = expectation(description: "Replacement local version")
        fixture.renderer.onLocalContent = { replacementRender.fulfill() }
        let acceptedOriginal = await original.succeed()
        await fulfillment(of: [replacementRender], timeout: 1)
        let replacement = try XCTUnwrap(fixture.renderer.localContents.last)
        let acceptedReplacement = await replacement.succeed()

        XCTAssertEqual(acceptedOriginal, false)
        XCTAssertEqual(acceptedReplacement, true)
        XCTAssertEqual(fixture.renderer.invalidations, 1)
        XCTAssertEqual(fixture.renderer.localContents.count, 2)
    }

    func testReplacementDuringFailureValidationRendersInsteadOfFallingBack() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let initial = expectation(description: "First local version")
        fixture.renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 1)
        let original = try XCTUnwrap(fixture.renderer.localContents.last)

        let replaced = expectation(description: "Replacement rendered at the same path")
        fixture.renderer.onLocalContent = { replaced.fulfill() }
        fixture.versionLoader = { url, descriptor in
            let snapshot = fixture.version(url: url, descriptor: descriptor)
            fixture.versionLoader = nil
            fixture.revision = 2
            fixture.publishAvailability()
            return snapshot
        }
        await original.fail()
        await fulfillment(of: [replaced], timeout: 1)

        let replacement = try XCTUnwrap(fixture.renderer.localContents.last)
        XCTAssertNotEqual(replacement.html, original.html)
        let accepted = await replacement.succeed()
        XCTAssertEqual(accepted, true)
        XCTAssertTrue(fixture.renderer.webContents.isEmpty)
        XCTAssertEqual(fixture.renderer.localContents.count, 2)
    }

    func testFailureKeepsThumbnailAndRetriesOnlyAfterFileVersionChanges() async throws {
        let fixture = PageMediaFixture()
        fixture.cachedThumbnail = fixture.thumbnailImage
        let coordinator = fixture.makeCoordinator()
        let firstRender = expectation(description: "Initial local render")
        fixture.renderer.onLocalContent = { firstRender.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [firstRender], timeout: 1)
        let original = try XCTUnwrap(fixture.renderer.localContents.last)
        await original.fail()
        XCTAssertTrue(fixture.renderer.displayedImages.last === fixture.thumbnailImage)
        XCTAssertTrue(fixture.renderer.webContents.isEmpty)
        let retry = try XCTUnwrap(fixture.renderer.retry)

        let unchangedVersionRead = expectation(description: "Unchanged version checked")
        fixture.onVersionRead = { unchangedVersionRead.fulfill() }
        fixture.publishAvailability()
        await fulfillment(of: [unchangedVersionRead], timeout: 1)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)

        fixture.onVersionRead = nil
        fixture.revision = 2
        let replacementRender = expectation(description: "Changed version retried")
        fixture.renderer.onLocalContent = { replacementRender.fulfill() }
        fixture.publishAvailability()
        await fulfillment(of: [replacementRender], timeout: 1)
        XCTAssertEqual(fixture.renderer.localContents.count, 2)
        retry()
        let displayed = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(displayed, true)
    }

    func testFailureWithoutThumbnailKeepsPlayingRemoteAndIgnoresLateFile() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Local content rendered")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [rendered], timeout: 1)
        await fixture.renderer.localContents.last?.fail()
        let fallback = try XCTUnwrap(fixture.renderer.inlineContents.last)
        XCTAssertEqual(fallback.html, PlayerMediaSelection(fixture.descriptor).fallbackHTML)
        let accepted = await fallback.succeed()
        XCTAssertTrue(accepted)
        let readsAfterFallback = fixture.localFileReadCount
        fixture.revision = 2
        fixture.publishAvailability()

        XCTAssertEqual(fixture.localFileReadCount, readsAfterFallback)
        XCTAssertEqual(fixture.metrics.last?.value, .viewport)
        XCTAssertNil(fixture.renderer.retry)
    }

    func testPlayerOffersRetryIfBothSourcesFailAndNavigationInvalidatesIt() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Local image")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [rendered], timeout: 1)
        await fixture.renderer.localContents.last?.fail()
        let fallback = try XCTUnwrap(fixture.renderer.inlineContents.last)
        await fallback.fail()
        let retry = try XCTUnwrap(fixture.renderer.retry)
        coordinator.clear()
        let reads = fixture.localFileReadCount
        retry()
        let accepted = await fallback.succeed()
        XCTAssertFalse(accepted)
        XCTAssertEqual(fixture.localFileReadCount, reads)
        XCTAssertEqual(fixture.renderer.inlineContents.count, 1)
    }

    func testFailedRemoteAnimationAcceptsNewFileAndRejectsStaleCallbacksOnBothSurfaces() async throws {
        for surface in [PlayerPageMediaCoordinator.Surface.player, .externalDisplay] {
            let fixture = PageMediaFixture()
            let renderer = fixture.renderer
            var unavailable = 0
            let coordinator = fixture.makeCoordinator(surface: surface) { unavailable += 1 }
            defer { coordinator.clear() }

            let initial = expectation(description: "First local animation")
            renderer.onLocalContent = { initial.fulfill() }
            coordinator.render(fixture.request())
            await fulfillment(of: [initial], timeout: 2)
            try await XCTUnwrap(renderer.localContents.first).fail()
            let fallback = try XCTUnwrap(renderer.inlineContents.first)
            await fallback.fail()
            let retry = renderer.retry
            XCTAssertEqual(retry != nil, surface == .player)
            XCTAssertEqual(unavailable, surface == .externalDisplay ? 1 : 0)

            let replacement = expectation(description: "Replacement animation")
            renderer.onLocalContent = { replacement.fulfill() }
            fixture.files[fixture.descriptor] = URL(fileURLWithPath: "/tmp/player-media-replacement.gif")
            fixture.publishAvailability()
            await fulfillment(of: [replacement], timeout: 2)
            let current = try XCTUnwrap(renderer.localContents.last)
            retry?()
            await fallback.fail()
            let stale = await fallback.succeed()
            XCTAssertFalse(stale)
            let accepted = await current.succeed()
            XCTAssertTrue(accepted)
            XCTAssertEqual(renderer.localContents.count, 2)
            XCTAssertEqual(renderer.inlineContents.count, 1)
            XCTAssertEqual(unavailable, surface == .externalDisplay ? 1 : 0)
        }
    }

    private func renderInlineVideo() throws -> (PlayerPageMediaCoordinator, PageMediaRendererSpy, URL) {
        let url = try XCTUnwrap(URL(string: "data:video/mp4;base64,AAAA"))
        let fixture = PageMediaFixture(.video(url: url, fileExtension: "mp4"))
        fixture.files[fixture.descriptor] = nil
        let coordinator = fixture.makeCoordinator()
        coordinator.render(fixture.request())
        return (coordinator, fixture.renderer, url)
    }

    func testInlineVideoStartingPlaybackInvalidatesStartupStallAndRetry() async throws {
        let (coordinator, renderer, _) = try renderInlineVideo()
        defer { coordinator.clear() }
        let startupStall = try XCTUnwrap(renderer.onVideoStartupStall)
        startupStall()
        let retry = try XCTUnwrap(renderer.retry)

        let playing = try await XCTUnwrap(renderer.inlineContents.first).succeed()
        XCTAssertTrue(playing)
        XCTAssertNil(renderer.retry)
        retry()
        startupStall()
        XCTAssertNil(renderer.retry)
        XCTAssertEqual(renderer.inlineContents.count, 1)
        XCTAssertEqual(renderer.invalidations, 0)
        XCTAssertNotNil(renderer.onVideoFailure)
    }

    func testInlineVideoRetryPreservesPositionAfterStallOrPlaybackError() async throws {
        for isStall in [true, false] {
            let (coordinator, renderer, url) = try renderInlineVideo()
            defer { coordinator.clear() }
            let original = try XCTUnwrap(renderer.inlineContents.first)
            let playing = await original.succeed()
            XCTAssertTrue(playing)

            renderer.onStallCheck = { position, complete in complete(position) }
            try XCTUnwrap(renderer.onVideoFailure)(.init(position: 3.5, isStall: isStall))
            let retry = try XCTUnwrap(renderer.retry)
            retry()
            retry()
            XCTAssertEqual(renderer.inlineContents.count, 2)
            XCTAssertEqual(renderer.inlineContents.last?.html, PlayerMediaHTML.createVideoHTML(
                videoURL: url.absoluteString, startTime: 3.5
            ))
        }
    }

    func testInlineVideoErrorOverridesPendingStallCheckAndRetryPrompt() async throws {
        enum StallState {
            case checking(TimeInterval?)
            case prompting
        }
        for state in [StallState.checking(nil), .checking(2), .prompting] {
            let (coordinator, renderer, url) = try renderInlineVideo()
            defer { coordinator.clear() }
            let playing = try await XCTUnwrap(renderer.inlineContents.first).succeed()
            XCTAssertTrue(playing)

            var finishCheck: (@MainActor (TimeInterval?) -> Void)?
            renderer.onStallCheck = { position, completion in
                XCTAssertEqual(position, 2)
                finishCheck = completion
            }
            try XCTUnwrap(renderer.onVideoFailure)(.init(position: 2, isStall: true))
            let finish = try XCTUnwrap(finishCheck)
            let deliverStaleCallbacks: @MainActor () -> Void
            switch state {
            case let .checking(position):
                XCTAssertNil(renderer.retry)
                deliverStaleCallbacks = { finish(position) }
            case .prompting:
                finish(2)
                let staleRetry = try XCTUnwrap(renderer.retry)
                let staleProgress = try XCTUnwrap(renderer.onVideoProgress)
                deliverStaleCallbacks = {
                    staleProgress()
                    staleRetry()
                }
            }

            try XCTUnwrap(renderer.onVideoFailure)(.init(position: 7.5, isStall: false))
            XCTAssertNotNil(renderer.retry)
            deliverStaleCallbacks()
            XCTAssertEqual(renderer.inlineContents.count, 1)
            let retry = try XCTUnwrap(renderer.retry)
            retry()
            retry()
            XCTAssertEqual(renderer.inlineContents.count, 2)
            XCTAssertEqual(renderer.inlineContents.last?.html, PlayerMediaHTML.createVideoHTML(
                videoURL: url.absoluteString, startTime: 7.5
            ))
        }
    }

    func testExternalDisplayShowsCachedThumbnailBeforeCheckingLocalVideo() async {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        fixture.cachedThumbnail = fixture.thumbnailImage
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let rendered = expectation(description: "Local video requested")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        XCTAssertTrue(fixture.renderer.provisionalImages.last === fixture.thumbnailImage)
        XCTAssertTrue(fixture.renderer.localContents.isEmpty)
        await fulfillment(of: [rendered], timeout: 2)
    }

    func testExternalFallbackRecoversWhenAReplacementArrives() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let first = expectation(description: "First local version")
        fixture.renderer.onLocalContent = { first.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [first], timeout: 1)
        let failed = try XCTUnwrap(fixture.renderer.localContents.last)
        await failed.fail()
        let fallback = try XCTUnwrap(fixture.renderer.inlineContents.last)
        XCTAssertEqual(fallback.html, PlayerMediaSelection(fixture.descriptor).fallbackHTML)

        let second = expectation(description: "Local replacement")
        fixture.renderer.onLocalContent = { second.fulfill() }
        fixture.revision = 2
        fixture.publishAvailability()
        await fulfillment(of: [second], timeout: 1)
        let replacement = try XCTUnwrap(fixture.renderer.localContents.last)
        XCTAssertNotEqual(failed.html, replacement.html)
        let acceptedFallback = await fallback.succeed()
        XCTAssertEqual(acceptedFallback, false)
        let accepted = await replacement.succeed()
        XCTAssertEqual(accepted, true)
    }

    func testPlayingExternalVideoCancelsPendingReplacementAndIgnoresStaleFailure() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let initial = expectation(description: "Initial local video")
        fixture.renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 2)
        await fixture.renderer.localContents.last?.fail()
        let fallback = try XCTUnwrap(fixture.renderer.inlineContents.last)

        let gate = PageMediaGate()
        let started = expectation(description: "Checking the recovered video")
        let cancelled = expectation(description: "Cancelled the pending replacement")
        fixture.versionLoader = { url, item in
            started.fulfill()
            await gate.wait()
            XCTAssertTrue(Task.isCancelled)
            cancelled.fulfill()
            return .init(fileURL: url, descriptor: item, fileSize: 2, contentModificationDate: nil)
        }
        fixture.publishAvailability()
        await fulfillment(of: [started], timeout: 2)
        let accepted = await fallback.succeed()
        await gate.release()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(accepted, true)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
        let oldFailure = try XCTUnwrap(fixture.renderer.onVideoFailure)

        fixture.versionLoader = nil
        let reopened = expectation(description: "Reopened local video")
        fixture.renderer.onLocalContent = { reopened.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [reopened], timeout: 2)
        await fixture.renderer.localContents.last?.fail()
        let secondFallback = try XCTUnwrap(fixture.renderer.inlineContents.last)
        let secondAccepted = await secondFallback.succeed()
        XCTAssertEqual(secondAccepted, true)
        let reads = fixture.localFileReadCount
        oldFailure(.init(position: 3.5, isStall: false))
        fixture.publishAvailability()
        XCTAssertEqual(fixture.localFileReadCount, reads)
    }

    func testExternalVideoFallsBackOnceAndSkipsTheFailedLocalVersion() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let unavailable = expectation(description: "Both video sources failed")
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay, onMediaUnavailable: { unavailable.fulfill() })
        let rendered = expectation(description: "Local video requested")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [rendered], timeout: 2)
        let playing = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(playing, true)

        let localFailure = try XCTUnwrap(fixture.renderer.onVideoFailure)
        localFailure(.init(position: 1, isStall: true))
        XCTAssertTrue(fixture.renderer.inlineContents.isEmpty)
        localFailure(.init(position: 2, isStall: false))
        let streaming = await fixture.renderer.inlineContents.last?.succeed()
        XCTAssertEqual(streaming, true)
        localFailure(.init(position: 3, isStall: false))
        try XCTUnwrap(fixture.renderer.onVideoFailure)(.init(position: 4, isStall: false))
        await fulfillment(of: [unavailable], timeout: 2)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
        XCTAssertEqual(fixture.renderer.inlineContents.count, 1)
    }

    private func startExternalVideoFallback(
        _ fixture: PageMediaFixture, coordinator: PlayerPageMediaCoordinator
    ) async throws {
        let initial = expectation(description: "Initial local video")
        fixture.renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 2)
        fixture.renderer.onLocalContent = nil
        try await XCTUnwrap(fixture.renderer.localContents.last).fail()
        let playing = try await XCTUnwrap(fixture.renderer.inlineContents.last).succeed()
        XCTAssertTrue(playing)
    }

    func testExternalStreamFailureShowsCachedThumbnailWhenVideoIsGone() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay) {
            XCTFail("The cached thumbnail is available")
        }
        defer { coordinator.clear() }
        try await startExternalVideoFallback(fixture, coordinator: coordinator)
        fixture.cachedThumbnail = fixture.thumbnailImage
        fixture.files[fixture.descriptor] = nil
        try XCTUnwrap(fixture.renderer.onVideoFailure)(.init(position: 3.5, isStall: false))
        XCTAssertTrue(fixture.renderer.displayedImages.last === fixture.thumbnailImage)
        XCTAssertNil(fixture.renderer.retry)
    }

    func testExternalStallCheckCannotPlayAnEvictedReplacement() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay) {
            XCTFail("A stalled stream can still recover")
        }
        defer { coordinator.clear() }
        try await startExternalVideoFallback(fixture, coordinator: coordinator)

        let checking = expectation(description: "Checking the stall with a replacement ready")
        var finishCheck: (@MainActor (TimeInterval?) -> Void)?
        fixture.renderer.onStallCheck = { _, completion in
            finishCheck = completion
            checking.fulfill()
        }
        fixture.revision += 1
        try XCTUnwrap(fixture.renderer.onVideoFailure)(.init(position: 2, isStall: true))
        await fulfillment(of: [checking], timeout: 2)
        XCTAssertTrue(coordinator.isShowingLocalMedia)

        fixture.files[fixture.descriptor] = nil
        fixture.publishAvailability()
        try XCTUnwrap(finishCheck)(2.5)
        XCTAssertFalse(coordinator.isShowingLocalMedia)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
    }

    func testExternalStreamFailureAfterStallResumesWhenFileArrivesLater() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        var unavailableCount = 0
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay) { unavailableCount += 1 }
        try await startExternalVideoFallback(fixture, coordinator: coordinator)
        let file = try XCTUnwrap(fixture.files.removeValue(forKey: fixture.descriptor))
        let firstObserver = try XCTUnwrap(fixture.renderer.onVideoFailure)
        fixture.renderer.onVideoFailure = nil
        firstObserver(.init(position: 2, isStall: true))
        XCTAssertEqual(unavailableCount, 0)
        let afterStall = try XCTUnwrap(fixture.renderer.onVideoFailure)
        afterStall(.init(position: 3.5, isStall: false))
        XCTAssertEqual(unavailableCount, 1)

        let recovered = expectation(description: "Resumed from the saved position")
        fixture.renderer.onLocalContent = { recovered.fulfill() }
        fixture.revision += 1
        fixture.files[fixture.descriptor] = file
        fixture.publishAvailability()
        await fulfillment(of: [recovered], timeout: 2)
        afterStall(.init(position: 5, isStall: false))
        XCTAssertEqual(unavailableCount, 1)
        XCTAssertEqual(fixture.renderer.localContents.last?.html,
                       PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString, startTime: 3.5))
    }

    func testExternalVideoUsesPendingReplacementWhenLocalPlaybackAndFallbackFail() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let file = try XCTUnwrap(fixture.files[fixture.descriptor])
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let initial = expectation(description: "Initial local video")
        fixture.renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 2)
        let playing = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(playing, true)
        let localFailure = try XCTUnwrap(fixture.renderer.onVideoFailure)

        let gate = PageMediaGate()
        let checking = expectation(description: "Checking replacement metadata")
        let recovered = expectation(description: "Replacement rendered without another notification")
        fixture.revision += 1
        fixture.versionLoader = { url, item in
            fixture.versionLoader = nil
            checking.fulfill()
            await gate.wait()
            return fixture.version(url: url, descriptor: item)
        }
        fixture.renderer.onLocalContent = { recovered.fulfill() }
        fixture.publishAvailability()
        await fulfillment(of: [checking], timeout: 2)
        localFailure(.init(position: 3.5, isStall: false))
        await gate.release()
        try await XCTUnwrap(fixture.renderer.inlineContents.last).fail()
        await fulfillment(of: [recovered], timeout: 2)
        XCTAssertEqual(fixture.renderer.localContents.last?.html,
                       PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString, startTime: 3.5))
    }

    func testExternalVideoKeepsResumePositionUntilCurrentFilePlays() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let file = try XCTUnwrap(fixture.files[fixture.descriptor])
        func requestLocalVideo(_ action: () -> Void) async throws -> PageMediaRendererSpy.MediaContent {
            let rendered = expectation(description: "Local video revision \(fixture.revision)")
            fixture.renderer.onLocalContent = { rendered.fulfill() }
            action()
            await fulfillment(of: [rendered], timeout: 2)
            return try XCTUnwrap(fixture.renderer.localContents.last)
        }

        let original = try await requestLocalVideo { coordinator.render(fixture.request()) }
        await original.fail()
        let playing = await fixture.renderer.inlineContents.last?.succeed()
        XCTAssertEqual(playing, true)

        let interrupt = try XCTUnwrap(fixture.renderer.onVideoFailure)
        let resumedHTML = PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString, startTime: 3.5)
        fixture.revision += 1
        let pending = try await requestLocalVideo { interrupt(.init(position: 3.5, isStall: false)) }
        XCTAssertEqual(pending.html, resumedHTML)
        fixture.revision += 1
        let replacement = try await requestLocalVideo { fixture.publishAvailability() }
        XCTAssertEqual(replacement.html, resumedHTML)
        let stale = await pending.succeed()
        XCTAssertEqual(stale, false)
        await pending.fail()
        XCTAssertEqual(fixture.renderer.inlineContents.count, 1)
        let accepted = await replacement.succeed()
        XCTAssertEqual(accepted, true)

        fixture.revision += 1
        let next = try await requestLocalVideo { fixture.publishAvailability() }
        XCTAssertEqual(next.html, PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString))
    }

    func testStreamErrorOverridesPendingStallCheck() async throws {
        for stalePosition: TimeInterval? in [nil, 2] {
            let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
            let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
            try await startExternalVideoFallback(fixture, coordinator: coordinator)

            let checking = expectation(description: "Checking the stall with a replacement ready")
            var finishCheck: (@MainActor (TimeInterval?) -> Void)?
            fixture.renderer.onStallCheck = { _, completion in
                finishCheck = completion
                checking.fulfill()
            }
            fixture.revision += 1
            try XCTUnwrap(fixture.renderer.onVideoFailure)(.init(position: 2, isStall: true))
            await fulfillment(of: [checking], timeout: 2)
            try XCTUnwrap(fixture.renderer.onVideoFailure)(.init(position: 7.5, isStall: false))
            try XCTUnwrap(finishCheck)(stalePosition)

            let file = try XCTUnwrap(fixture.files[fixture.descriptor])
            XCTAssertEqual(fixture.renderer.localContents.count, 2)
            XCTAssertEqual(fixture.renderer.localContents.last?.html,
                           PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString, startTime: 7.5))
        }
    }

    func testStalledVideoRechecksProgressAfterPreparingReplacement() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let initial = expectation(description: "Initial local load")
        fixture.renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 2)
        await fixture.renderer.localContents.last?.fail()
        let accepted = await fixture.renderer.inlineContents.last?.succeed()
        XCTAssertEqual(accepted, true)

        let initialWaits = fixture.waitingForFileCount
        let checked = expectation(description: "Checked stream after the cache file was ready")
        fixture.renderer.onStallCheck = { position, completion in
            XCTAssertEqual(position, 2)
            completion(nil)
            checked.fulfill()
        }
        fixture.revision += 1
        let firstObserver = try XCTUnwrap(fixture.renderer.onVideoFailure)
        firstObserver(.init(position: 2, isStall: true))
        await fulfillment(of: [checked], timeout: 2)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
        XCTAssertEqual(fixture.waitingForFileCount, initialWaits)

        let resumed = expectation(description: "Local recovery for a later persistent stall")
        fixture.renderer.onLocalContent = { resumed.fulfill() }
        fixture.renderer.onStallCheck = { position, completion in completion(position) }
        let secondObserver = try XCTUnwrap(fixture.renderer.onVideoFailure)
        firstObserver(.init(position: 2, isStall: true))
        secondObserver(.init(position: 7, isStall: true))
        await fulfillment(of: [resumed], timeout: 2)
        XCTAssertEqual(fixture.waitingForFileCount, initialWaits + 1)
        let file = try XCTUnwrap(fixture.files[fixture.descriptor])
        XCTAssertEqual(fixture.renderer.localContents.last?.html,
                       PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString, startTime: 7))
    }

#if DEBUG
    private func isProtectedFromEviction(_ descriptor: PlayerMediaDescriptor) -> Bool {
        let cache = DownloadableMediaCache.shared
        let filename = cache.cachedFileURLForTesting(for: descriptor).lastPathComponent
        return cache.fileNamesProtectedFromEvictionForTesting(
            collectionId: descriptor.collectionId, allowedFileNames: []
        ).contains(filename)
    }

    private func waitForLeaseRelease(for descriptor: PlayerMediaDescriptor) async {
        let released = expectation(description: "External file lease released")
        let waiter = Task {
            await DownloadableMediaCache.shared.waitForFileLeaseCountForTesting(for: descriptor, expectedCount: 0)
            if !Task.isCancelled { released.fulfill() }
        }
        defer { waiter.cancel() }
        await fulfillment(of: [released], timeout: 2)
        XCTAssertFalse(isProtectedFromEviction(descriptor))
    }

    func testExternalVideoReportsUnavailableOnceWhenFallbackFailsAndCachedCopyIsUnchanged() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let renderer = fixture.renderer
        var unavailableCount = 0
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay) { unavailableCount += 1 }
        defer { coordinator.clear() }
        let initial = expectation(description: "Initial local video")
        renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 2)
        try await XCTUnwrap(renderer.localContents.first).fail()

        let rechecked = expectation(description: "Rechecked the failed cached video")
        fixture.onVersionRead = { rechecked.fulfill() }
        try await XCTUnwrap(renderer.inlineContents.first).fail()
        await fulfillment(of: [rechecked], timeout: 2)
        fixture.onVersionRead = nil
        await waitForLeaseRelease(for: fixture.descriptor)
        XCTAssertEqual(unavailableCount, 1)
        XCTAssertEqual(renderer.localContents.count, 1)

        let replacement = expectation(description: "Rendered the new video revision")
        renderer.onLocalContent = { replacement.fulfill() }
        fixture.revision += 1
        fixture.publishAvailability()
        await fulfillment(of: [replacement], timeout: 2)
        let accepted = try await XCTUnwrap(renderer.localContents.last).succeed()
        XCTAssertTrue(accepted)
        XCTAssertEqual(unavailableCount, 1)
        XCTAssertEqual(renderer.inlineContents.count, 1)
    }

    func testExternalStallReleasesFailedVideoAndWaitsForANewVersion() async throws {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let renderer = fixture.renderer
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay) {
            XCTFail("A stalled stream can still recover")
        }
        defer { coordinator.clear() }
        let initial = expectation(description: "Initial local video")
        renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 2)
        try await XCTUnwrap(renderer.localContents.first).fail()
        let playing = try await XCTUnwrap(renderer.inlineContents.first).succeed()
        XCTAssertTrue(playing)

        renderer.onStallCheck = { _, complete in
            XCTFail("The failed copy cannot replace the stream")
            complete(2)
        }
        try XCTUnwrap(renderer.onVideoFailure)(.init(position: 2, isStall: true))
        await waitForLeaseRelease(for: fixture.descriptor)
        XCTAssertFalse(coordinator.isShowingLocalMedia)
        XCTAssertEqual(renderer.localContents.count, 1)

        let replacement = expectation(description: "Resumed from the new version")
        renderer.onLocalContent = { replacement.fulfill() }
        renderer.onStallCheck = { position, complete in
            XCTAssertEqual(position, 2)
            complete(2.5)
        }
        fixture.revision += 1
        fixture.publishAvailability()
        await fulfillment(of: [replacement], timeout: 2)
        let file = try XCTUnwrap(fixture.files[fixture.descriptor])
        XCTAssertEqual(renderer.localContents.last?.html,
                       PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString, startTime: 2.5))
        XCTAssertEqual(renderer.inlineContents.count, 1)
    }

    func testExternalFallbackReleasesLeaseWhenReplacementDisappearsDuringPreparation() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let descriptor = fixture.descriptor
        let initial = expectation(description: "Original local presentation")
        fixture.renderer.onLocalContent = { initial.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [initial], timeout: 2)
        await fixture.renderer.localContents.last?.fail()
        let fallback = try XCTUnwrap(fixture.renderer.inlineContents.last)
        await waitForLeaseRelease(for: descriptor)

        let gate = PageMediaGate()
        let started = expectation(description: "Reading replacement metadata")
        let finished = expectation(description: "Replacement metadata returned")
        fixture.versionLoader = { url, item in
            started.fulfill()
            await gate.wait()
            finished.fulfill()
            return .init(fileURL: url, descriptor: item, fileSize: 2, contentModificationDate: nil)
        }
        fixture.publishAvailability()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(isProtectedFromEviction(descriptor))
        fixture.files[descriptor] = nil
        fixture.publishAvailability()
        await gate.release()
        await fulfillment(of: [finished], timeout: 2)
        await waitForLeaseRelease(for: descriptor)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
        XCTAssertEqual(fixture.renderer.inlineContents.count, 1)
        XCTAssertEqual(fixture.renderer.invalidations, 0)
        let accepted = await fallback.succeed()
        XCTAssertEqual(accepted, true)
    }
#endif

    func testLatePreviewOverlaysExternalFallbackWithoutInterruptingIt() async throws {
        let fixture = PageMediaFixture()
        let gate = PageMediaGate()
        let started = expectation(description: "Thumbnail lookup started")
        fixture.imageLoader = { _, policy in
            XCTAssertEqual(policy, .localOnly)
            started.fulfill()
            await gate.wait()
            return fixture.thumbnailImage
        }
        let coordinator = fixture.makeCoordinator(surface: .externalDisplay)
        let rendered = expectation(description: "Local content requested")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [started, rendered], timeout: 2)
        await fixture.renderer.localContents.last?.fail()
        let fallback = try XCTUnwrap(fixture.renderer.inlineContents.last)
        fixture.files[fixture.descriptor] = nil
        coordinator.localMediaDidChange()
        XCTAssertEqual(fixture.renderer.invalidations, 0)
        let overlaid = expectation(description: "Preview over pending fallback")
        fixture.renderer.onProvisionalImage = { overlaid.fulfill() }
        await gate.release()
        await fulfillment(of: [overlaid], timeout: 2)
        XCTAssertTrue(fixture.renderer.provisionalImages.last === fixture.thumbnailImage)
        XCTAssertTrue(fixture.renderer.displayedImages.isEmpty)
        let accepted = await fallback.succeed()
        XCTAssertEqual(accepted, true)
    }

    func testFallbackPreloadsTheLatestNeighborOnlyAfterPresentation() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Local image loaded")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request(adjacentDescriptor: fixture.adjacent))
        await fulfillment(of: [rendered], timeout: 1)
        await fixture.renderer.localContents.last?.fail()
        let fallback = try XCTUnwrap(fixture.renderer.inlineContents.first)
        XCTAssertEqual(fallback.html, PlayerMediaHTML.createImageHTML(imageURL: fixture.descriptor.url.absoluteString))
        coordinator.updateAdjacentImage(fixture.thumbnail)
        XCTAssertTrue(fixture.renderer.fallbackPreloads.isEmpty)
        let accepted = await fallback.succeed()
        XCTAssertTrue(accepted)
        XCTAssertEqual(fixture.renderer.fallbackPreloads, [fixture.thumbnail.url])
        coordinator.updateAdjacentImage(fixture.adjacent)
        XCTAssertEqual(fixture.renderer.fallbackPreloads, [fixture.thumbnail.url, fixture.adjacent.url])
        XCTAssertEqual(fixture.renderer.inlineContents.count, 1)
    }

    func testStaticFallbackHonorsNeighborChangesWhileOriginalIsLoading() async throws {
        for replace in [false, true] {
            let fixture = PageMediaFixture.staticImage()
            let coordinator = fixture.makeCoordinator()
            defer { coordinator.clear() }
            let gate = PageMediaGate()
            let started = expectation(description: "Original image requested")
            let rendered = expectation(description: "Static image fallback requested")
            fixture.imageLoader = { [item = fixture.descriptor] descriptor, _ in
                if descriptor == item {
                    started.fulfill()
                    await gate.wait()
                }
                return nil
            }
            fixture.renderer.onInlineContent = { rendered.fulfill() }
            coordinator.render(fixture.request(adjacentDescriptor: fixture.adjacent))
            await fulfillment(of: [started], timeout: 2)
            coordinator.updateAdjacentImage(replace ? fixture.thumbnail : nil)
            await gate.release()
            await fulfillment(of: [rendered], timeout: 2)
            XCTAssertTrue(fixture.renderer.fallbackPreloads.isEmpty)
            let accepted = try await XCTUnwrap(fixture.renderer.inlineContents.first).succeed()
            XCTAssertTrue(accepted)
            XCTAssertEqual(fixture.renderer.fallbackPreloads.compactMap { $0 }, replace ? [fixture.thumbnail.url] : [])
        }
    }

    func testLateThumbnailDoesNotCoverReadyMedia() async throws {
        let fixture = PageMediaFixture()
        let gate = PageMediaGate()
        let started = expectation(description: "Thumbnail loading")
        let finished = expectation(description: "Thumbnail completed after cancellation")
        fixture.imageLoader = { _, _ in
            started.fulfill()
            await gate.wait()
            finished.fulfill()
            return fixture.thumbnailImage
        }
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Local content rendered")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [started, rendered], timeout: 1)
        let accepted = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)

        await gate.release()
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertTrue(fixture.renderer.provisionalImages.isEmpty)
        XCTAssertTrue(fixture.renderer.displayedImages.isEmpty)
    }

    func testThumbnailAppearsOverPendingLocalContent() async throws {
        let fixture = PageMediaFixture()
        fixture.imageLoader = { _, _ in fixture.thumbnailImage }
        let coordinator = fixture.makeCoordinator()
        let provisional = expectation(description: "Provisional image displayed")
        let rendered = expectation(description: "Local content rendered")
        fixture.renderer.onProvisionalImage = { provisional.fulfill() }
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [provisional, rendered], timeout: 1)

        XCTAssertTrue(fixture.renderer.provisionalImages.last === fixture.thumbnailImage)
        let accepted = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)
    }

    func testClearingDuringMetadataLoadPreventsLateRender() async {
        let fixture = PageMediaFixture()
        let gate = PageMediaGate()
        let started = expectation(description: "Metadata loading")
        let finished = expectation(description: "Cancelled metadata returned")
        fixture.versionLoader = { url, descriptor in
            started.fulfill()
            await gate.wait()
            finished.fulfill()
            return fixture.version(url: url, descriptor: descriptor)
        }
        let coordinator = fixture.makeCoordinator()
        coordinator.render(fixture.request())
        await fulfillment(of: [started], timeout: 1)
        coordinator.clear()
        await gate.release()
        await fulfillment(of: [finished], timeout: 1)

        XCTAssertTrue(fixture.renderer.localContents.isEmpty)
        XCTAssertEqual(fixture.renderer.clearCount, 1)
    }

    func testReturningToSameDescriptorRejectsEarlierPresentationCallbacks() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let firstRender = expectation(description: "First presentation")
        fixture.renderer.onLocalContent = { firstRender.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [firstRender], timeout: 1)
        let first = try XCTUnwrap(fixture.renderer.localContents.last)
        coordinator.render(.web(.html("another page")))

        let secondRender = expectation(description: "Same descriptor presented again")
        fixture.renderer.onLocalContent = { secondRender.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [secondRender], timeout: 1)
        let second = try XCTUnwrap(fixture.renderer.localContents.last)
        let acceptedOld = await first.succeed()
        let acceptedNew = await second.succeed()

        XCTAssertEqual(acceptedOld, false)
        XCTAssertEqual(acceptedNew, true)
    }

    func testCachedNeighborMetadataDoesNotBlockCurrentImage() async {
        let fixture = PageMediaFixture()
        let adjacentURL = URL(fileURLWithPath: "/tmp/player-media-adjacent.gif")
        fixture.files[fixture.adjacent] = adjacentURL
        let gate = PageMediaGate()
        let rendered = expectation(description: "Current image rendered")
        let reading = expectation(description: "Neighbor metadata requested")
        let preloaded = expectation(description: "Neighbor preloaded")
        var neighborReads = 0
        fixture.versionLoader = { [adjacent = fixture.adjacent] url, descriptor in
            if descriptor == adjacent {
                neighborReads += 1
                if neighborReads == 1 {
                    reading.fulfill()
                    await gate.wait()
                }
            }
            return .init(fileURL: url, descriptor: descriptor, fileSize: 1, contentModificationDate: nil)
        }
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        fixture.renderer.onPreload = { preloaded.fulfill() }
        let coordinator = fixture.makeCoordinator()
        coordinator.render(fixture.request(adjacentDescriptor: fixture.adjacent))
        await fulfillment(of: [rendered], timeout: 1)
        XCTAssertEqual(neighborReads, 0)
        let accepted = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)
        await fulfillment(of: [reading], timeout: 1)
        XCTAssertTrue(fixture.renderer.preloads.isEmpty)

        await gate.release()
        await fulfillment(of: [preloaded], timeout: 1)
        XCTAssertEqual(fixture.renderer.preloadedURLs, [adjacentURL])
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
    }

    func testNeighborArrivalDoesNotRestartCurrentMetadataRead() async {
        let fixture = PageMediaFixture()
        let gate = PageMediaGate()
        let started = expectation(description: "Current metadata requested")
        let rendered = expectation(description: "Current image rendered")
        let preloaded = expectation(description: "New neighbor preloaded")
        var currentReads = 0
        fixture.versionLoader = { [current = fixture.descriptor] url, descriptor in
            if descriptor == current {
                currentReads += 1
                if currentReads == 1 {
                    started.fulfill()
                    await gate.wait()
                    XCTAssertFalse(Task.isCancelled)
                }
            }
            return .init(fileURL: url, descriptor: descriptor, fileSize: 1, contentModificationDate: nil)
        }
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        fixture.renderer.onPreload = { preloaded.fulfill() }
        let coordinator = fixture.makeCoordinator()
        coordinator.render(fixture.request(adjacentDescriptor: fixture.adjacent))
        await fulfillment(of: [started], timeout: 1)

        let layout = DownloadableMediaCacheLayout.live
        let url = layout.location(for: fixture.adjacent).mediaURL
        fixture.files[fixture.adjacent] = url
        let notification = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil, notificationCenter: fixture.notificationCenter
        )
        DownloadableMediaAvailabilityPublisher(layout: layout, notificationCenter: fixture.notificationCenter)
            .post(.becameAvailable, scope: .file(url))
        await fulfillment(of: [notification], timeout: 1)
        await gate.release()
        await fulfillment(of: [rendered], timeout: 1)
        XCTAssertEqual(currentReads, 1)
        let accepted = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)
        await fulfillment(of: [preloaded], timeout: 1)
        XCTAssertEqual(fixture.renderer.preloadedURLs, [url])
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
    }

    func testAdjacentArrivalPreloadsWithoutRestartingCurrentMedia() async {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Current content rendered")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request(adjacentDescriptor: fixture.adjacent))
        await fulfillment(of: [rendered], timeout: 1)
        let accepted = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)

        let adjacentURL = URL(fileURLWithPath: "/tmp/player-media-adjacent.gif")
        fixture.files[fixture.adjacent] = adjacentURL
        let preloaded = expectation(description: "Adjacent image preloaded")
        fixture.renderer.onPreload = { preloaded.fulfill() }
        fixture.publishAvailability()
        fixture.publishAvailability()
        await fulfillment(of: [preloaded], timeout: 1)

        XCTAssertEqual(fixture.renderer.preloadedURLs, [adjacentURL])
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
    }

    func testSameURLNeighborReplacementDoesNotRestartCurrentMedia() async throws {
        let fixture = PageMediaFixture()
        let coordinator = fixture.makeCoordinator()
        let layout = DownloadableMediaCacheLayout.live
        let publisher = DownloadableMediaAvailabilityPublisher(
            layout: layout, notificationCenter: fixture.notificationCenter
        )
        let adjacentURL = layout.location(for: fixture.adjacent).mediaURL
        fixture.files[fixture.adjacent] = adjacentURL
        let rendered = expectation(description: "Current image loaded")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request(adjacentDescriptor: fixture.adjacent))
        await fulfillment(of: [rendered], timeout: 1)
        let currentURL = try XCTUnwrap(fixture.files[fixture.descriptor])
        let current = fixture.version(url: currentURL, descriptor: fixture.descriptor)
        let initialNeighbor = fixture.version(url: adjacentURL, descriptor: fixture.adjacent)
        XCTAssertEqual(fixture.renderer.localContents.last?.html,
                       PlayerMediaHTML.createImageHTML(imageURL: current.imageURL.absoluteString))
        let first = expectation(description: "First neighbor checked after preload")
        fixture.renderer.onPreload = { [weak fixture] in
            fixture?.onVersionRead = { first.fulfill() }
        }
        let accepted = await fixture.renderer.localContents.last?.succeed()
        XCTAssertEqual(accepted, true)
        await fulfillment(of: [first], timeout: 1)
        fixture.onVersionRead = nil

        let gate = PageMediaGate()
        let suspended = expectation(description: "Reading original neighbor version")
        let cancelled = expectation(description: "Obsolete neighbor read cancelled")
        var neighborRevision = 1
        fixture.versionLoader = { [adjacent = fixture.adjacent] url, descriptor in
            let revision = descriptor == adjacent ? neighborRevision : 1
            if descriptor == adjacent, revision == 1 {
                suspended.fulfill()
                await gate.wait()
                XCTAssertTrue(Task.isCancelled)
                cancelled.fulfill()
            }
            return .init(fileURL: url, descriptor: descriptor, fileSize: revision, contentModificationDate: nil)
        }
        publisher.post(.becameAvailable, scope: .file(adjacentURL))
        await fulfillment(of: [suspended], timeout: 1)

        let second = expectation(description: "Replacement neighbor preloaded")
        fixture.renderer.onPreload = { second.fulfill() }
        neighborRevision = 2
        publisher.post(.becameAvailable, scope: .file(adjacentURL))
        await fulfillment(of: [second], timeout: 1)
        await gate.release()
        await fulfillment(of: [cancelled], timeout: 1)
        XCTAssertEqual(fixture.renderer.preloadedURLs, [adjacentURL, adjacentURL])
        XCTAssertEqual(fixture.renderer.preloads.compactMap(\.fileSize), [1, 2])
        XCTAssertEqual(fixture.renderer.preloads.first?.imageURL, initialNeighbor.imageURL)
        XCTAssertNotEqual(fixture.renderer.preloads.last?.imageURL, initialNeighbor.imageURL)
        XCTAssertEqual(fixture.renderer.localContents.count, 1)
        XCTAssertEqual(fixture.renderer.invalidations, 0)
    }

    func testReplacingDisplayedFileInvalidatesOnlyTheOldPresentation() async throws {
        let fixture = PageMediaFixture()
        let file = try XCTUnwrap(fixture.files[fixture.descriptor])
        func version(at time: TimeInterval) -> PlayerMediaMetadata.FileVersion {
            .init(
                fileURL: file, descriptor: fixture.descriptor, fileSize: 128,
                contentModificationDate: Date(timeIntervalSinceReferenceDate: time)
            )
        }
        let original = version(at: 1000)
        let replacement = version(at: 1000.1)
        XCTAssertNotEqual(original.imageURL, replacement.imageURL)
        fixture.versionLoader = { _, _ in original }
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Initial render")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [rendered], timeout: 1)
        let old = try XCTUnwrap(fixture.renderer.localContents.last)
        XCTAssertEqual(old.html, PlayerMediaHTML.createImageHTML(imageURL: original.imageURL.absoluteString))
        let accepted = await old.succeed()
        XCTAssertEqual(accepted, true)

        let replaced = expectation(description: "Replacement at the same URL")
        fixture.renderer.onLocalContent = { replaced.fulfill() }
        fixture.versionLoader = { _, _ in replacement }
        fixture.publishAvailability()
        await fulfillment(of: [replaced], timeout: 1)
        await old.fail()
        let current = try XCTUnwrap(fixture.renderer.localContents.last)
        XCTAssertEqual(current.html, PlayerMediaHTML.createImageHTML(imageURL: replacement.imageURL.absoluteString))
        let acceptedCurrent = await current.succeed()
        XCTAssertEqual(acceptedCurrent, true)
        XCTAssertTrue(fixture.renderer.webContents.isEmpty)
        XCTAssertEqual(fixture.renderer.invalidations, 1)
        XCTAssertEqual(fixture.renderer.localContents.count, 2)
    }

    func testVideoMetricsDeferWhileZoomingAndCanBeReappliedFromCache() async {
        let fixture = PageMediaFixture(.video(url: URL(fileURLWithPath: "/0.mp4"), fileExtension: "mp4"))
        fixture.isZooming = true
        let size = CGSize(width: 1920, height: 1080)
        fixture.videoSize = size
        let measured = expectation(description: "Video dimensions measured")
        fixture.onMetrics = { value, policy in
            if value == .staticImage(size), policy == .deferWhileZooming {
                measured.fulfill()
            }
        }
        let coordinator = fixture.makeCoordinator()
        coordinator.render(fixture.request())
        await fulfillment(of: [measured], timeout: 1)
        fixture.onMetrics = nil
        fixture.isZooming = false
        coordinator.reapplyCurrentVideoMetrics()

        XCTAssertEqual(fixture.metrics.last?.value, .staticImage(size))
        XCTAssertEqual(fixture.metrics.last?.policy, .deferWhileZooming)
        XCTAssertEqual(fixture.videoSizeReadCount, 1)
    }

    func testVideoSizeCacheMissesAfterSameLengthFileReplacement() async throws {
        let descriptor = PageMediaFixture().descriptor
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([1]).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)],
            ofItemAtPath: url.path
        )
        let original = await PlayerMediaMetadata.FileVersion.load(fileURL: url, descriptor: descriptor)
        var cache = PlayerMediaMetadata.VideoSizeCache()
        let size = CGSize(width: 320, height: 180)
        cache.insert(size, for: original)
        let unchanged = await PlayerMediaMetadata.FileVersion.load(fileURL: url, descriptor: descriptor)
        XCTAssertEqual(cache[unchanged], size)

        try Data([2]).write(to: url, options: .atomic)
        let replacement = await PlayerMediaMetadata.FileVersion.load(fileURL: url, descriptor: descriptor)
        XCTAssertEqual(original.fileSize, 1)
        XCTAssertEqual(replacement.fileSize, original.fileSize)
        XCTAssertNil(cache[replacement])
    }

    func testVideoSizeCacheEvictsOldestOf24VersionsEvenAfterUpdate() {
        let descriptor = PageMediaFixture().descriptor
        let versions = (1...25).map { fileSize in
            PlayerMediaMetadata.FileVersion(
                fileURL: URL(fileURLWithPath: "/tmp/player-media.mp4"),
                descriptor: descriptor,
                fileSize: fileSize,
                contentModificationDate: nil
            )
        }
        var cache = PlayerMediaMetadata.VideoSizeCache()
        let size = CGSize(width: 640, height: 360)
        for version in versions.prefix(24) {
            cache.insert(size, for: version)
        }
        let updatedSize = CGSize(width: 1280, height: 720)
        cache.insert(updatedSize, for: versions[0])
        XCTAssertEqual(cache[versions[0]], updatedSize)
        cache.insert(size, for: versions[24])
        XCTAssertNil(cache[versions[0]])
        XCTAssertEqual(cache[versions[1]], size)
        XCTAssertEqual(cache[versions[24]], size)
    }

    func testImageSizeUsesPixelsAndOnlyReadsSVGWhenRequested() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = PageMediaFixture().thumbnailImage
        try XCTUnwrap(image.pngData()).write(to: url)
        let size = await PlayerMediaMetadata.imageSize(at: url, allowSVGFallback: false)
        XCTAssertEqual(size, CGSize(width: 20 * image.scale, height: 30 * image.scale))

        let html = #"<body><svg viewBox="0 0 480 240"></svg></body>"#
        try html.write(to: url, atomically: true, encoding: .utf8)
        let pixels = await PlayerMediaMetadata.imageSize(at: url, allowSVGFallback: false)
        let viewBox = await PlayerMediaMetadata.imageSize(at: url, allowSVGFallback: true)
        XCTAssertNil(pixels)
        XCTAssertEqual(viewBox, CGSize(width: 480, height: 240))
    }

    func testHTMLDocumentUsesPreparedViewportAndRestrictedReadAccess() async throws {
        let fixture = PageMediaFixture(.html(url: URL(fileURLWithPath: "/0.html"), fileExtension: "html"))
        let size = CGSize(width: 600, height: 400)
        fixture.document = PlayerMediaHTML.Document(html: "prepared document", viewportSize: size)
        let coordinator = fixture.makeCoordinator()
        let rendered = expectation(description: "Prepared HTML rendered")
        fixture.renderer.onLocalContent = { rendered.fulfill() }
        coordinator.render(fixture.request())
        await fulfillment(of: [rendered], timeout: 1)
        let content = try XCTUnwrap(fixture.renderer.localContents.last)

        XCTAssertEqual(content.html, "prepared document")
        XCTAssertEqual(content.location, .file(directory: fixture.htmlDirectoryURL, readAccess: fixture.htmlDirectoryURL))
        XCTAssertEqual(fixture.metrics.last?.value, .staticImage(size))
        XCTAssertEqual(fixture.metrics.last?.policy, .preserveActiveZoom)
    }

    func testNativeCardAndCachedImageReportTheirContentBounds() {
        let fixture = PageMediaFixture.staticImage()
        let coordinator = fixture.makeCoordinator()
        coordinator.render(.nativeCard(tokenId: "42", kind: .cardNft2, descriptor: nil))
        XCTAssertEqual(fixture.metrics.last?.value, .nativeCard)
        XCTAssertEqual(fixture.renderer.nativeTokenIDs, ["42"])

        coordinator.render(.downloadable(
            .init(fixture.descriptor), cached: .init(image: fixture.thumbnailImage, variant: .full)
        ))
        XCTAssertEqual(fixture.metrics.last?.value, .staticImage(fixture.thumbnailImage.size))
        XCTAssertEqual(fixture.metrics.last?.policy, .reset)
    }
}

private actor PageMediaGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isReleased = false

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class PageMediaFixture {
    typealias Coordinator = PlayerPageMediaCoordinator
    struct Metrics {
        let value: Coordinator.ContentMetrics
        let policy: Coordinator.ReplacementPolicy
    }

    let renderer = PageMediaRendererSpy()
    let notificationCenter = NotificationCenter()
    let descriptor: PlayerMediaDescriptor
    let thumbnail = makeDescriptor(index: 10)
    let adjacent = makeDescriptor(index: 1)
    var htmlDirectoryURL: URL { DownloadableMediaCache.shared.webViewHTMLDirectoryURL }
    let thumbnailImage = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { _ in }
    var files: [PlayerMediaDescriptor: URL]
    var cachedThumbnail: UIImage?
    var revision = 1
    var localFileReadCount = 0
    var waitingForFileCount = 0
    var videoSizeReadCount = 0
    var isZooming = false
    var videoSize: CGSize?
    var document: PlayerMediaHTML.Document?
    var metrics = [Metrics]()
    var imageLoader: ((PlayerMediaDescriptor, DownloadableMediaImagePolicy) async -> UIImage?)?
    var versionLoader: ((URL, PlayerMediaDescriptor) async -> PlayerLocalMedia.Version)?
    var onVersionRead: (() -> Void)?
    var onMetrics: ((Coordinator.ContentMetrics, Coordinator.ReplacementPolicy) -> Void)?

    static func staticImage() -> PageMediaFixture {
        PageMediaFixture(.staticImage(url: URL(fileURLWithPath: "/0.png"), fileExtension: "png"))
    }

    init(_ media: PlayerMediaDescriptor.Media? = nil) {
        descriptor = media.map {
            PlayerMediaDescriptor(collectionId: "page-media-tests", tokenId: "0", tokenIndex: 0, media: $0)
        } ?? Self.makeDescriptor(index: 0)
        files = [descriptor: URL(fileURLWithPath: "/tmp/player-media-current.\(descriptor.fileExtension)")]
    }

    func makeCoordinator(surface: Coordinator.Surface = .player, onMediaUnavailable: @escaping () -> Void = {}) -> Coordinator {
        Coordinator(
            renderer: renderer,
            dependencies: .init(
                thumbnailDescriptor: { _ in self.thumbnail },
                cachedImage: { _ in self.cachedThumbnail },
                image: { descriptor, priority in await self.imageLoader?(descriptor, priority) },
                imageSize: { _ in nil },
                media: .init(
                    cache: .shared,
                    knownFile: {
                        self.localFileReadCount += 1
                        return self.files[$0]
                    },
                    existingFile: { self.files[$0] },
                    fileVersion: { url, descriptor in
                        self.onVersionRead?()
                        if let loader = self.versionLoader {
                            return await loader(url, descriptor)
                        }
                        return self.version(url: url, descriptor: descriptor)
                    },
                    videoSize: { _ in
                        self.videoSizeReadCount += 1
                        return self.videoSize
                    },
                    document: { _, _ in self.document }
                )
            ),
            notificationCenter: notificationCenter,
            surface: surface,
            onWaitingForFile: { self.waitingForFileCount += 1 },
            onMediaUnavailable: onMediaUnavailable,
            onContentMetrics: { value, policy in
                self.metrics.append(Metrics(value: value, policy: policy))
                self.onMetrics?(value, policy)
            },
            hasActiveZoomTransform: { self.isZooming }
        )
    }

    func request(adjacentDescriptor: PlayerMediaDescriptor? = nil) -> Coordinator.Request {
        .downloadable(.init(descriptor, adjacent: adjacentDescriptor))
    }

    func version(url: URL, descriptor: PlayerMediaDescriptor) -> PlayerLocalMedia.Version {
        .init(fileURL: url, descriptor: descriptor, fileSize: revision, contentModificationDate: nil)
    }

    func publishAvailability() {
        notificationCenter.post(name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil)
    }

    private static func makeDescriptor(index: Int) -> PlayerMediaDescriptor {
        PlayerMediaDescriptor(
            collectionId: "page-media-tests",
            tokenId: String(index),
            tokenIndex: index,
            media: .animatedImage(
                url: URL(string: "https://example.com/\(index).gif")!,
                fileExtension: "gif"
            )
        )
    }
}

@MainActor
final class PageMediaRendererSpy: PlayerPageMediaRendering {
    struct MediaContent {
        let html: String
        let location: PlayerMediaHTMLLocation
        let complete: (PlayerMediaPresentation.Outcome) async -> Bool

        func succeed() async -> Bool { await complete(.presented(nil)) }
        func fail() async { _ = await complete(.failed) }
    }

    var localContents = [MediaContent]()
    var inlineContents = [MediaContent]()
    var displayedImages = [UIImage]()
    var provisionalImages = [UIImage]()
    var webContents = [ArtworkSource]()
    var preloads = [PlayerLocalMedia.Version]()
    var fallbackPreloads = [URL?]()
    var preloadedURLs: [URL] { preloads.map(\.fileURL) }
    var nativeTokenIDs = [String]()
    var clearCount = 0
    var invalidations = 0
    var animated = false
    var onLocalContent: (() -> Void)?
    var onInlineContent: (() -> Void)?
    var onPreload: (() -> Void)?
    var onProvisionalImage: (() -> Void)?
    var retry: (() -> Void)?
    var onVideoProgress: (@MainActor () -> Void)?
    var onVideoStartupStall: (@MainActor () -> Void)?
    var onVideoFailure: (@MainActor (PlayerVideoInterruption) -> Void)?
    var onStallCheck: ((TimeInterval, @escaping @MainActor (TimeInterval?) -> Void) -> Void)?

    func clearContent() { clearCount += 1 }
    func showMediaUnavailable(retry: @escaping () -> Void) { self.retry = retry }
    func hideArtworkError() { retry = nil }
    func updateImageFallbackPreload(_ url: URL?) { fallbackPreloads.append(url) }
    func observeVideoProgress(after position: TimeInterval, _ resumed: @escaping @MainActor () -> Void) {
        onVideoProgress = resumed
    }
    func invalidateWebMediaLoad() { invalidations += 1 }
    func observeVideoStartupStall(_ onStall: @escaping @MainActor () -> Void) { onVideoStartupStall = onStall }
    func observeVideoFailure(includingStalls: Bool, _ onFailure: @escaping @MainActor (PlayerVideoInterruption) -> Void) {
        onVideoFailure = { if includingStalls || !$0.isStall { onFailure($0) } }
    }

    func checkVideoStall(at position: TimeInterval, completion: @escaping @MainActor (TimeInterval?) -> Void) {
        onStallCheck?(position, completion)
    }

    func displayLoadedImage(_ image: UIImage?, key: PlayerMediaDescriptor, animated: Bool) {
        self.animated = animated
        if let image { displayedImages.append(image) }
    }
    func displayProvisionalImageOverLoadingWebContent(_ image: UIImage) {
        provisionalImages.append(image)
        onProvisionalImage?()
    }
    func renderWebContent(_ source: ArtworkSource, hidesEmptyWebContent: Bool, onBegin: (() -> Void)?) {
        webContents.append(source)
        onBegin?()
    }
    func renderWebMedia(
        _ html: String,
        contentKind: PlayerMediaDescriptor.WebMediaKind,
        location: PlayerMediaHTMLLocation,
        provisionalImage: UIImage?,
        complete: @escaping (PlayerMediaPresentation.Outcome) async -> Bool
    ) {
        let content = MediaContent(html: html, location: location, complete: complete)
        switch location {
        case .inline:
            inlineContents.append(content)
            onInlineContent?()
        case .file:
            localContents.append(content)
            onLocalContent?()
        }
    }
    func renderNativeMetalCard(
        tokenId: String,
        renderKind: NativeMetalCardRenderKind,
        provisionalImage: UIImage?,
        loadProvisionalImage: ((@escaping (UIImage?) -> Void) -> (() -> Void)?)?
    ) {
        nativeTokenIDs.append(tokenId)
    }
    func preloadWebImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void) {
        preloads.append(version)
        onPreload?()
        completion(true)
    }
}
