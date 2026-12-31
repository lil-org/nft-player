import Observation
import PlayerCatalog
@_spi(Testing) import PlayerMediaCache
import PlayerMedia
import XCTest
@testable import nft_player_vision

nonisolated final class VideoFileRecoveryTests: XCTestCase {}

@MainActor
extension VideoFileRecoveryTests {
    private typealias Descriptor = PlayerMediaLoader.Descriptor

    private actor Downloader: DownloadableMediaDownloading {
        nonisolated let duplicate = XCTestExpectation(description: "A second recovery download started")
        private(set) var recoveryRequests = 0
        private var held = [URL: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)]()

        func hold(_ urls: [URL]) {
            for url in urls { held[url] = AsyncStream<Void>.makeStream() }
        }

        func release(_ url: URL) {
            held[url]?.continuation.finish()
        }

        func download(_ request: DownloadableMediaDownloadRequest) async -> DownloadableMediaDownloadResult {
            if let gate = held[request.sourceURL] {
                for await _ in gate.stream {}
                held[request.sourceURL] = nil
                guard !Task.isCancelled else { return .failure(.cancelled) }
            } else {
                recoveryRequests += 1
                guard recoveryRequests == 1 else {
                    duplicate.fulfill()
                    return .failure(.staging)
                }
            }
            let url = request.stagingRoot.appendingPathComponent(request.id.uuidString)
            do {
                try FileManager.default.createDirectory(at: request.stagingRoot, withIntermediateDirectories: true)
                try Data([2]).write(to: url)
                return .success(stagedURL: url, sourceURL: request.sourceURL)
            } catch {
                return .failure(.staging)
            }
        }

        func setPriority(_ priority: Float, for requestID: UUID, revision: UInt64) {}
        func cancel(requestID: UUID) {}
        func cancelAll() {}
    }

    @MainActor
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let downloader = Downloader()
        let item = Descriptor(
            collectionId: "video/alias", tokenId: "0", tokenIndex: 0,
            media: .video(url: URL(string: "https://example.invalid/movie.mp4")!, fileExtension: "mp4")
        )
        let layout: DownloadableMediaCacheLayout
        let cache: DownloadableMediaCache
        let loader: PlayerMediaLoader
        let firstLookup = XCTestExpectation(description: "Rechecked the cached video")
        var url: URL { layout.location(for: item).mediaURL }
        var page: PlayerMediaPage? {
            guard case let .web(page) = loader.content(for: item) else { return nil }
            return page
        }

        init() {
            layout = .init(cacheRoot: root.appendingPathComponent("cache"), stagingRoot: root.appendingPathComponent("staging"))
            cache = .init(layout: layout, downloader: downloader, notificationCenter: NotificationCenter())
            var dependencies = PlayerMediaLoader.Dependencies.live(cache: cache)
            var pending: XCTestExpectation? = firstLookup
            dependencies.media.existingFile = { [lookup = dependencies.media.existingFile] item in
                let file = await lookup(item)
                pending?.fulfill()
                pending = nil
                return file
            }
            loader = .init(dependencies: dependencies)
        }

        func openStream(after failure: PlayerMediaLoader.Failure) async throws -> PlayerMediaLoader.Fallback {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            let cached = await cache.existingFileURL(for: item)
            XCTAssertEqual(cached, url)
            loader.load(.init(item), ownsWindow: false)
            let original = try XCTUnwrap(page)
            await loader.webPageDidFail(original.id, failure: failure)
            let stream = try XCTUnwrap(loader.fallback(for: item))
            stream.onPresented()
            return stream
        }

        func evict() async throws {
            try FileManager.default.removeItem(at: url)
            let existing = await cache.existingFileURL(for: item)
            XCTAssertNil(existing)
            XCTAssertNil(cache.knownLocalFileURL(for: item))
        }

        func evictWithoutUpdatingIndex() throws {
            try FileManager.default.removeItem(at: url)
            XCTAssertEqual(cache.knownLocalFileURL(for: item), url)
        }

        func nextContentChange() -> XCTestExpectation {
            let changed = XCTestExpectation(description: "Video content changed")
            withObservationTracking {
                _ = loader.content(for: item)
            } onChange: {
                changed.fulfill()
            }
            return changed
        }

        func assertReplacement(of original: UInt64, at position: TimeInterval) async throws {
            let page = try XCTUnwrap(self.page)
            XCTAssertEqual(page.fileURL, url)
            XCTAssertEqual(try Data(contentsOf: page.fileURL), Data([2]))
            let replacement = try XCTUnwrap(cache.fileGeneration(for: url))
            XCTAssertNotEqual(replacement, original)
            XCTAssertEqual(page.revision.generation, replacement)
            XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: url.absoluteString, startTime: position))
            let requests = await downloader.recoveryRequests
            XCTAssertEqual(requests, 1)
        }

#if DEBUG
        func waitForWork(_ item: Descriptor, scheduled: Bool = true, line: UInt = #line) async {
            let deadline = ContinuousClock.now + .seconds(5)
            while cache.hasScheduledFileWorkForTesting(for: item) != scheduled, ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertEqual(cache.hasScheduledFileWorkForTesting(for: item), scheduled, line: line)
        }
#endif

        func close() {
            loader.reset()
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func failStreamWithBadCopyStillOnDisk(_ fixture: Fixture) async throws -> UInt64 {
        let stream = try await fixture.openStream(after: .media())
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        stream.onFailure(3.5)
        await fulfillment(of: [fixture.firstLookup], timeout: 5)
        XCTAssertEqual(fixture.loader.fallback(for: fixture.item)?.id, stream.id)
        let requests = await fixture.downloader.recoveryRequests
        XCTAssertEqual(requests, 0)
        return original
    }

    func testDownloadWithUpdatedAspectRatioResumesFailedStream() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let original = try await failStreamWithBadCopyStillOnDisk(fixture)
        try await fixture.evict()
        let item = fixture.item
        let sized = Descriptor(
            collectionId: item.collectionId, tokenId: item.tokenId, tokenIndex: item.tokenIndex,
            media: item.media, aspectRatio: AspectRatio(width: 16, height: 9)
        )
        XCTAssertEqual(fixture.layout.cacheKey(for: sized), fixture.layout.cacheKey(for: item))
        XCTAssertEqual(fixture.layout.location(for: sized).mediaURL, fixture.url)

        let resumed = fixture.nextContentChange()
        let observer = Task.immediate { await fixture.loader.observeFileAvailability(in: fixture.cache) }
        defer { observer.cancel() }
        let downloaded = await fixture.cache.file(for: sized)
        XCTAssertEqual(downloaded, fixture.url)
        await fulfillment(of: [resumed], timeout: 5)
        try await fixture.assertReplacement(of: original, at: 3.5)
    }

#if DEBUG
    func testStreamFailureReacquiresVideoDiscoveredWhileQueuedThenEvicted() async throws {
        try await verifyQueuedStall(evictBeforeDelivery: false)
    }

    func testQueuedVideoEvictedBeforeDeliveryIsReacquired() async throws {
        try await verifyQueuedStall(evictBeforeDelivery: true)
    }

    private func verifyQueuedStall(evictBeforeDelivery: Bool) async throws {
        let fixture = Fixture()
        let cache = fixture.cache
        defer { fixture.close() }
        let stream = try await fixture.openStream(after: .media())
        try await fixture.evict()
        let observer = Task.immediate { await fixture.loader.observeFileAvailability(in: cache) }
        defer { observer.cancel() }

        let blockers = (1...DownloadableMediaCache.maximumConcurrentDownloads).map { index in
            Descriptor(
                collectionId: "other", tokenId: String(index), tokenIndex: index,
                media: .video(url: URL(string: "https://example.invalid/\(index).mp4")!, fileExtension: "mp4")
            )
        }
        await fixture.downloader.hold(blockers.map(\.url))
        let tasks = blockers.map { item in Task { await cache.file(for: item) } }
        defer { tasks.forEach { $0.cancel() } }
        for item in blockers { await fixture.waitForWork(item) }

        let resumed = expectation(description: "Playback resumed while the stall download was queued")
        stream.onStall(2.5) { check in
            check(nil)
            resumed.fulfill()
        }
        await fixture.waitForWork(fixture.item)
        try Data([3]).write(to: fixture.url)
        let publisher = DownloadableMediaAvailabilityPublisher(
            layout: fixture.layout, notificationCenter: cache.notificationCenter
        )
        publisher.post(.becameAvailable, scope: .file(fixture.url))
        await fulfillment(of: [resumed], timeout: 5)
        XCTAssertEqual(fixture.loader.fallback(for: fixture.item)?.id, stream.id)
        let replacement = try XCTUnwrap(cache.fileGeneration(for: fixture.url))

        if evictBeforeDelivery {
            XCTAssertTrue(cache.hasScheduledFileWorkForTesting(for: fixture.item))
            try fixture.evictWithoutUpdatingIndex()
        } else {
            tasks[0].cancel()
            await fixture.waitForWork(fixture.item, scheduled: false)
            try await fixture.evict()
        }
        let recovered = fixture.nextContentChange()
        stream.onFailure(4.75)
        if evictBeforeDelivery { tasks[0].cancel() }
        await fulfillment(of: [recovered], timeout: 5)
        try await fixture.assertReplacement(of: replacement, at: 4.75)
    }

    func testDownloadedVideoEvictedDuringStallCheckIsReacquired() async throws {
        try await verifyEvictionOfPendingDownload(deliverOldNotice: false)
    }

    func testOldEvictionNoticeCannotSpendRetryWhileDownloadIsPending() async throws {
        try await verifyEvictionOfPendingDownload(deliverOldNotice: true)
    }

    private func verifyEvictionOfPendingDownload(deliverOldNotice: Bool) async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let stream = try await fixture.openStream(after: .media())
        try await fixture.evict()
        await fixture.downloader.hold([fixture.item.url])
        let checking = expectation(description: "First download finished")
        var finishCheck: (@MainActor (TimeInterval?) -> Void)?
        stream.onStall(2.5) { complete in
            if finishCheck == nil {
                finishCheck = complete
                checking.fulfill()
            } else {
                complete(2.5)
            }
        }
        await fixture.waitForWork(fixture.item)
        if deliverOldNotice {
            let removed = Notification(
                name: .downloadableMediaCacheFileAvailabilityDidChange,
                object: DownloadableMediaCacheFileAvailabilityChange.becameUnavailable
            )
            fixture.loader.handleFileAvailabilityChange(removed, cache: fixture.cache)
        }
        await fixture.downloader.release(fixture.item.url)
        await fulfillment(of: [checking], timeout: 5)
        let downloaded = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        try fixture.evictWithoutUpdatingIndex()
        let resumed = fixture.nextContentChange()
        try XCTUnwrap(finishCheck)(2.5)
        await fulfillment(of: [resumed], timeout: 4)
        try await fixture.assertReplacement(of: downloaded, at: 2.5)
    }
#endif

    func testEvictionOfFailedVideoReacquiresOnceAfterStreamFailure() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let original = try await failStreamWithBadCopyStillOnDisk(fixture)
        try await fixture.evict()

        let resumed = fixture.nextContentChange()
        let observer = Task.immediate { await fixture.loader.observeFileAvailability(in: fixture.cache) }
        defer { observer.cancel() }
        let publisher = DownloadableMediaAvailabilityPublisher(
            layout: fixture.layout, notificationCenter: fixture.cache.notificationCenter
        )
        publisher.post(.becameUnavailable, scope: .file(fixture.url))
        publisher.post(.becameUnavailable, scope: .file(fixture.url))
        await fulfillment(of: [resumed], timeout: 5)
        try await fixture.assertReplacement(of: original, at: 3.5)
    }

    func testRefreshReacquiresSilentlyEvictedVideoWithoutInterruptingPlayback() async throws {
        try await verifyRefreshAfterSilentEviction(after: .media())
    }

    func testRefreshReacquiresSilentlyEvictedEligibleVideo() async throws {
        try await verifyRefreshAfterSilentEviction(after: .navigation)
    }

    func testDelayedAvailabilityCannotCancelRefreshAfterSilentEviction() async throws {
        try await verifyRefreshAfterSilentEviction(after: .media(), overlapping: .availability)
    }

    func testRefreshChecksDiskWhileStallConfirmationIsPending() async throws {
        try await verifyRefreshAfterSilentEviction(after: .navigation, overlapping: .stallBeforeRefresh)
    }

    func testResolvedStallDoesNotCancelAnEarlierRefresh() async throws {
        try await verifyRefreshAfterSilentEviction(after: .navigation, overlapping: .stallAfterRefresh)
    }

    private enum RefreshEvent {
        case availability, stallBeforeRefresh, stallAfterRefresh
    }

    private func verifyRefreshAfterSilentEviction(
        after failure: PlayerMediaLoader.Failure, overlapping event: RefreshEvent? = nil
    ) async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let stream = try await fixture.openStream(after: failure)
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        var finishCheck: (@MainActor (TimeInterval?) -> Void)?
        if event == .stallBeforeRefresh { stream.onStall(2.5) { finishCheck = $0 } }
        try fixture.evictWithoutUpdatingIndex()
        let available = expectation(description: "Replacement cached")
        let center = fixture.cache.notificationCenter
        let observer = center.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: .main
        ) { notification in
            if notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable {
                available.fulfill()
            }
        }
        defer { center.removeObserver(observer) }
        fixture.loader.load(.init(fixture.item), ownsWindow: false)
        switch event {
        case .availability:
            let notice = Notification(
                name: .downloadableMediaCacheFileAvailabilityDidChange,
                object: DownloadableMediaCacheFileAvailabilityChange.becameAvailable
            )
            fixture.loader.handleFileAvailabilityChange(notice, cache: fixture.cache)
        case .stallBeforeRefresh:
            try XCTUnwrap(finishCheck)(nil)
        case .stallAfterRefresh:
            stream.onStall(2.5) { $0(nil) }
        case nil:
            break
        }
        await fulfillment(of: [available], timeout: 5)
        XCTAssertEqual(fixture.loader.fallback(for: fixture.item)?.id, stream.id)
        let resumed = fixture.nextContentChange()
        stream.onFailure(4)
        await fulfillment(of: [resumed], timeout: 5)
        try await fixture.assertReplacement(of: original, at: 4)
    }

    func testStreamErrorReacquiresSilentlyEvictedFailedVideo() async throws {
        try await verifyUnreportedEvictionBeforeInterruption(after: .media())
    }

    func testStreamErrorReacquiresSilentlyEvictedEligibleVideo() async throws {
        try await verifyUnreportedEvictionBeforeInterruption(after: .navigation)
    }

    func testRefreshAndStaleNoticeKeepTheReplacementRequestedByStreamError() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let stream = try await fixture.openStream(after: .navigation)
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        try fixture.evictWithoutUpdatingIndex()

        let resumed = fixture.nextContentChange()
        stream.onFailure(3.5)
        fixture.loader.load(.init(fixture.item), ownsWindow: false)
        let notice = Notification(
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: DownloadableMediaCacheFileAvailabilityChange.becameAvailable
        )
        fixture.loader.handleFileAvailabilityChange(notice, cache: fixture.cache)
        XCTAssertEqual(fixture.loader.fallback(for: fixture.item)?.id, stream.id)
        await fulfillment(of: [resumed], timeout: 5)
        try await fixture.assertReplacement(of: original, at: 3.5)
    }

    func testLookupForAnotherCollectionLeavesVideoGenerationIntact() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        _ = try await fixture.openStream(after: .media())
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        try fixture.evictWithoutUpdatingIndex()
        let other = Descriptor(collectionId: "video:alias", tokenId: "0", tokenIndex: 0, media: fixture.item.media)
        XCTAssertNotEqual(fixture.layout.cacheKey(for: other), fixture.layout.cacheKey(for: fixture.item))
        XCTAssertNotEqual(fixture.layout.location(for: other).mediaURL, fixture.url)
        let existing = await fixture.cache.existingFileURL(for: other)
        XCTAssertNil(existing)
        XCTAssertEqual(fixture.cache.fileGeneration(for: fixture.url), original)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: fixture.item), fixture.url)
    }

    func testStreamStallReacquiresSilentlyEvictedFailedVideo() async throws {
        try await verifyUnreportedEvictionBeforeInterruption(after: .media(), stalled: true)
    }

    private func verifyUnreportedEvictionBeforeInterruption(
        after failure: PlayerMediaLoader.Failure, stalled: Bool = false
    ) async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let stream = try await fixture.openStream(after: failure)
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        try fixture.evictWithoutUpdatingIndex()

        let resumed = fixture.nextContentChange()
        if stalled {
            stream.onStall(2) { $0(3.5) }
        } else {
            stream.onFailure(3.5)
        }
        await fulfillment(of: [resumed], timeout: 5)
        try await fixture.assertReplacement(of: original, at: 3.5)
    }

    func testEvictionDuringStallCheckReacquiresVideoAndChecksAgain() async throws {
        try await verifyEvictionDuringStall(evictAgain: false)
    }

    func testUnreportedEvictionDuringStallCheckReacquiresVideoAndChecksAgain() async throws {
        try await verifyEvictionDuringStall(evictAgain: false, staleIndex: true)
    }

    func testUnreportedEvictionDuringFinalStallCheckReacquiresVideo() async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let stream = try await fixture.openStream(after: .navigation)
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        let rechecking = expectation(description: "Checking playback after the disk lookup")
        var checks = 0
        var finish: (@MainActor (TimeInterval?) -> Void)?
        stream.onStall(2.5) { complete in
            checks += 1
            guard checks == 2 else { return complete(2.5) }
            finish = complete
            rechecking.fulfill()
        }
        await fulfillment(of: [rechecking], timeout: 5)
        try fixture.evictWithoutUpdatingIndex()
        let resumed = fixture.nextContentChange()
        try XCTUnwrap(finish)(2.5)
        await fulfillment(of: [resumed], timeout: 5)
        try await fixture.assertReplacement(of: original, at: 2.5)
    }

    func testRepeatedEvictionAllowsOnlyOneDownloadPerStall() async throws {
        try await verifyEvictionDuringStall(evictAgain: true)
    }

    private func verifyEvictionDuringStall(evictAgain: Bool, staleIndex: Bool = false) async throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let stream = try await fixture.openStream(after: .navigation)
        let original = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        let checkedAgain = expectation(description: "The replacement prompted a fresh stall check")
        var checks = [@MainActor (TimeInterval?) -> Void]()
        stream.onStall(2) { complete in
            checks.append(complete)
            if checks.count == 2 { checkedAgain.fulfill() }
            if checks.count == 3 { complete(3) }
        }
        if staleIndex {
            try fixture.evictWithoutUpdatingIndex()
        } else {
            try await fixture.evict()
        }
        try XCTUnwrap(checks.first)(2)
        await fulfillment(of: [checkedAgain], timeout: 5)
        XCTAssertEqual(fixture.loader.fallback(for: fixture.item)?.id, stream.id)
        let replacement = try XCTUnwrap(fixture.cache.fileGeneration(for: fixture.url))
        XCTAssertNotEqual(replacement, original)
        let complete = try XCTUnwrap(checks.dropFirst().first)
        if evictAgain {
            try await fixture.evict()
            fixture.downloader.duplicate.isInverted = true
            complete(2.5)
            await fulfillment(of: [fixture.downloader.duplicate], timeout: 0.25)
            XCTAssertEqual(fixture.loader.fallback(for: fixture.item)?.id, stream.id)
        } else {
            let resumed = fixture.nextContentChange()
            complete(2.5)
            await fulfillment(of: [resumed], timeout: 5)
            let page = try XCTUnwrap(fixture.page)
            XCTAssertEqual(page.revision.generation, replacement)
            XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: fixture.url.absoluteString, startTime: 3))
        }
        let requests = await fixture.downloader.recoveryRequests
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(checks.count, evictAgain ? 2 : 3)
    }
}
