#if DEBUG
import Foundation
import UIKit
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest
@testable import nft_player_ios

@MainActor
extension DownloadableMediaCacheTests {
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
        try await checkPreviouslyFailedVideoOnStreamError(duringStallCheck: false)
    }

    func testStreamErrorDuringStallCheckRechecksPreviouslyFailedVideoOnDisk() async throws {
        try await checkPreviouslyFailedVideoOnStreamError(duringStallCheck: true)
    }

    private func checkPreviouslyFailedVideoOnStreamError(duringStallCheck: Bool) async throws {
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
            var finishCheck: (@MainActor (TimeInterval?) -> Void)?
            if duringStallCheck {
                let checking = expectation(description: "Checking the stall with the failed copy still on disk")
                renderer.onStallCheck = { position, complete in
                    XCTAssertEqual(position, 1)
                    finishCheck = complete
                    checking.fulfill()
                }
                try XCTUnwrap(renderer.onVideoFailure)(.init(position: 1, isStall: true))
                await fulfillment(of: [checking], timeout: 3)
                XCTAssertNil(renderer.retry)
            }
            if evicted { try FileManager.default.removeItem(at: url) }
            XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), url)
            try XCTUnwrap(renderer.onVideoFailure)(.init(position: 2, isStall: false))
            if duringStallCheck { try XCTUnwrap(finishCheck)(evicted ? 1.5 : nil) }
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
                XCTAssertNil(renderer.retry)
            }
            let transfers = await fixture.downloader.snapshot()
            XCTAssertEqual(transfers.startedRequestIDs.count, evicted ? 1 : 0)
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

    func testLateStallCheckAfterFailedDownloadKeepsNewVideoPreparation() async throws {
        let fixture = try makeControlledCacheFixture()
        let window = try playerVideoWindow()
        let item = window.currentDescriptor
        let renderer = PageMediaRendererSpy()
        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        var firstRead = true
        let player = mediaPlayer(cache: fixture.cache, renderer: renderer) { url, descriptor in
            if firstRead {
                firstRead = false
                await gate.pause()
                XCTAssertFalse(Task.isCancelled)
            }
            return await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
        }
        defer { player.clear() }
        func failTransfer(_ index: Int) async throws {
            try await waitForControlledEvent("Video transfer \(index)") {
                await fixture.downloader.waitForStartedRequestCount(index + 1)
            }
            let transfer = await fixture.downloader.startedRequest(at: index)
            await fixture.downloader.fail(requestID: transfer.id, reason: .invalidResponse)
        }

        let fallback = expectation(description: "Remote video requested")
        renderer.onInlineContent = { fallback.fulfill() }
        fixture.cache.prepareWindow(window, ownerId: UUID())
        player.render(.downloadable(.init(item)))
        try await failTransfer(0)
        await fulfillment(of: [fallback], timeout: 3)
        let playing = try await XCTUnwrap(renderer.inlineContents.first).succeed()
        XCTAssertTrue(playing)

        let checking = expectation(description: "Checking the stall after the failed download")
        var finishCheck: (@MainActor (TimeInterval?) -> Void)?
        renderer.onStallCheck = { _, complete in
            finishCheck = complete
            checking.fulfill()
        }
        try XCTUnwrap(renderer.onVideoFailure)(.init(position: 2, isStall: true))
        try await failTransfer(1)
        await fulfillment(of: [checking], timeout: 3)

        let url = try await indexMediaFile(for: item, in: fixture)
        DownloadableMediaAvailabilityPublisher(layout: fixture.layout, notificationCenter: fixture.notificationCenter)
            .post(.becameAvailable, scope: .file(url))
        try await waitForControlledEvent("Reading the new video metadata") { await gate.waitUntilPaused() }
        try XCTUnwrap(finishCheck)(2.5)
        XCTAssertNil(renderer.retry)
        let replacement = expectation(description: "Cached video selected without a manual retry")
        renderer.onLocalContent = { replacement.fulfill() }
        renderer.onStallCheck = { _, complete in complete(3.5) }
        await gate.resume()
        await fulfillment(of: [replacement], timeout: 3)
        let page = try XCTUnwrap(renderer.localContents.first)
        XCTAssertEqual(page.html, DownloadableTokenHTML.createVideoHTML(videoURL: url.absoluteString, startTime: 3.5))
        let resumed = await page.succeed()
        XCTAssertTrue(resumed)
        let transfers = await fixture.downloader.snapshot()
        XCTAssertEqual(transfers.startedRequestIDs.count, 2)
    }

    private enum VideoRecoveryOutcome {
        case recovered, streamError, evictedFile, evictedOnError, cachedFile, manualRetry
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
}
#endif
