#if DEBUG
import Foundation
import UIKit
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest
@testable import nft_player_ios

@MainActor
extension DownloadableMediaCacheTests {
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

    func testProtectedHTMLWindowFailureOffersOneDirectRetryAndRecovers() async throws {
        try await checkProtectedHTMLWindowFailure(preview: nil)
    }

    func testProtectedHTMLWindowFailureKeepsLateThumbnailBehindRetry() async throws {
        try await checkProtectedHTMLWindowFailure(preview: .beforeRetry)
    }

    func testProtectedHTMLRetryUpdatesZoomMetricsForLateThumbnail() async throws {
        try await checkProtectedHTMLWindowFailure(preview: .duringRetry)
    }

    private enum PreviewTiming { case beforeRetry, duringRetry }

    private func checkProtectedHTMLWindowFailure(preview: PreviewTiming?) async throws {
        let latePreview = preview == nil ? nil : makeImage(.gray)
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

        func showLatePreview() async {
            guard let latePreview, let displayed else { return }
            await gate.resume()
            await fulfillment(of: [displayed], timeout: 3)
            XCTAssertTrue(visibleViews(in: view).contains { ($0 as? UIImageView)?.image === latePreview })
        }
        let retry = try XCTUnwrap(retryButton())
        if preview == .beforeRetry {
            await showLatePreview()
            XCTAssertTrue(retryButton() === retry)
            let frontmostView = try XCTUnwrap(view.subviews.last)
            XCTAssertTrue(retry.isDescendant(of: frontmostView))
        }
        retry.sendActions(for: .touchUpInside)
        try await waitForControlledEvent("direct HTML retry") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        if preview == .duringRetry { await showLatePreview() }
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
}
#endif
