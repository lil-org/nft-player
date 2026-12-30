#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
extension MediaCacheTestCase {
    typealias ControlledCacheFixture = (
        rootURL: URL,
        layout: DownloadableMediaCacheLayout,
        cache: DownloadableMediaCache,
        downloader: ControlledDownloadableMediaDownloader,
        decoder: ControlledDownloadableMediaImageDecoder,
        notificationCenter: NotificationCenter
    )

    func makeStagedFile(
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

    func makeControlledCacheFixture(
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
        let rootURL = try makeMediaCacheTestDirectory()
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

    func makeDescriptor(
        name: String,
        collectionId: String,
        tokenIndex: Int
    ) -> PlayerMediaDescriptor {
        PlayerMediaDescriptor(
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

    func makeAnimatedDescriptor(
        name: String,
        collectionId: String,
        tokenIndex: Int
    ) -> PlayerMediaDescriptor {
        PlayerMediaDescriptor(
            collectionId: collectionId,
            tokenId: name,
            tokenIndex: tokenIndex,
            media: .animatedImage(
                url: URL(string: "https://example.com/\(name).gif")!,
                fileExtension: "gif"
            )
        )
    }

    func makeDescriptor(
        name: String
    ) -> PlayerMediaDescriptor {
        PlayerMediaDescriptor(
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

    func occupyDownloadSlots(
        in fixture: ControlledCacheFixture
    ) async throws -> PlayerMediaDescriptor {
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

    func freeDownloadSlot(
        _ blocker: PlayerMediaDescriptor, in fixture: ControlledCacheFixture
    ) async throws {
        let request = await fixture.downloader.startedRequest(for: blocker.url)
        let id = try XCTUnwrap(request?.id)
        await fixture.downloader.fail(requestID: id)
        try await waitForDownloadToFinish(blocker, in: fixture.cache)
    }

    func waitForQueuedMiss(
        _ item: PlayerMediaDescriptor, in cache: DownloadableMediaCache
    ) async throws {
        try await waitForControlledEvent("missing file queued in foreground") {
            while await !cache.hasForegroundFileWorkForTesting(for: item) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    func completeQueuedDownload(
        for item: PlayerMediaDescriptor, in fixture: ControlledCacheFixture,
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

    func waitForDownloadToFinish(
        _ item: PlayerMediaDescriptor, in cache: DownloadableMediaCache
    ) async throws {
        try await waitForControlledEvent("file work to finish") {
            while await cache.hasScheduledFileWorkForTesting(for: item) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }
}
#endif
