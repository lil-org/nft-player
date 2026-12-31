import Foundation
import PlayerMedia
import XCTest
@_spi(Testing) @testable import PlayerMediaCache

@MainActor
final class DownloadableMediaFileCleanupTests: XCTestCase {
    nonisolated private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var layout: DownloadableMediaCacheLayout {
        .init(cacheRoot: root, stagingRoot: root.appendingPathComponent("staging"))
    }

    private func location(_ collection: String) -> DownloadableMediaDiskLocation {
        layout.location(for: PlayerMediaDescriptor(
            collectionId: collection, tokenId: "token", tokenIndex: 0,
            media: .staticImage(url: URL(string: "https://example.com/image.png")!, fileExtension: "png")
        ))
    }

    private func withAspectRatio(_ item: DownloadableMediaDiskLocation) -> DownloadableMediaDiskLocation {
        let descriptor = item.descriptor
        return layout.location(for: PlayerMediaDescriptor(
            collectionId: descriptor.collectionId, tokenId: descriptor.tokenId, tokenIndex: descriptor.tokenIndex,
            media: descriptor.media, aspectRatio: .init(width: 4, height: 3)
        ))
    }

    private actor WebDownloader: DownloadableMediaDownloading {
        let replacement = Data("<html>Replacement</html>".utf8)
        private(set) var requests = 0
        private var pendingFailure: (@Sendable () async -> Void)?

        func failNextDownload(after pause: @escaping @Sendable () async -> Void) {
            pendingFailure = pause
        }

        func download(_ request: DownloadableMediaDownloadRequest) async -> DownloadableMediaDownloadResult {
            requests += 1
            if let pendingFailure {
                self.pendingFailure = nil
                await pendingFailure()
                return .failure(.transport)
            }
            let url = request.stagingRoot.appendingPathComponent(request.id.uuidString)
            do {
                try FileManager.default.createDirectory(at: request.stagingRoot, withIntermediateDirectories: true)
                try replacement.write(to: url)
                return .success(stagedURL: url, sourceURL: request.sourceURL)
            } catch {
                return .failure(.staging)
            }
        }

        func setPriority(_ priority: Float, for requestID: UUID, revision: UInt64) {}
        func cancel(requestID: UUID) {}
        func cancelAll() {}
    }

    private let downloader = WebDownloader()
    private lazy var cache = DownloadableMediaCache(
        layout: layout, downloader: downloader, notificationCenter: NotificationCenter(), observesMemoryWarnings: false
    )

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

#if DEBUG
    private let gate = DownloadableMediaAsyncRequest<Void>()
    private let original = Data(" ".utf8)
    private let metadata = Data("sidecar".utf8)
    private lazy var page = webLocation("web/page")
    private lazy var resizedPage = withAspectRatio(page)

    private func waitForQueuedReader(_ item: DownloadableMediaDiskLocation) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !cache.hasScheduledFileWorkForTesting(for: item.descriptor), ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(cache.hasScheduledFileWorkForTesting(for: item.descriptor))
    }

    func testCancelledDecodeCleanupLeavesNewFileDemandIntact() async throws {
        try await checkCancellationDuringDecode(lease: .none)
    }

    func testCancelledCleanupRejectsCorruptFileForLeasedExport() async throws {
        try await checkCancellationDuringDecode(lease: .beforeCancellation)
    }

    func testCancelledCleanupRejectsExportLeasedWhileRemovalUnwinds() async throws {
        try await checkCancellationDuringDecode(lease: .afterCancellation)
    }

    private enum LeaseTiming { case none, beforeCancellation, afterCancellation }

    private func checkCancellationDuringDecode(lease timing: LeaseTiming) async throws {
        let item = location("cancel/decode")
        try FileManager.default.createDirectory(at: item.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: item.mediaURL)
        let existing = await cache.existingFileURL(for: item.descriptor)
        XCTAssertEqual(existing, item.mediaURL)
        let generation = try XCTUnwrap(cache.fileGeneration(for: item.mediaURL))
        cache.beforeCorruptFileRemovalForTesting = { [gate] in await gate.wait() }
        let cleanup = Task.immediate { @MainActor [cache] in
            await cache.didFailToDecode(at: item, generation: generation, origin: .cachedFile)
        }
        if timing != .beforeCancellation { cache.cancelAllDownloads() }
        let lease = timing == .none ? nil : cache.fileLease(for: item.descriptor)
        let received = XCTestExpectation(description: "File request finished")
        let reader = Task.immediate { @MainActor [cache] in
            let url = await cache.file(for: item.descriptor)
            XCTAssertEqual(url, timing == .none ? item.mediaURL : nil)
            received.fulfill()
        }
        await waitForQueuedReader(item)
        if timing == .beforeCancellation { cache.cancelAllDownloads() }
        gate.finish(())
        await cleanup.value
        await fulfillment(of: [received], timeout: 2)
        reader.cancel()
        await reader.value
        XCTAssertEqual(cache.fileGeneration(for: item.mediaURL), generation)
        let requests = await downloader.requests
        XCTAssertEqual(requests, 0)
        if let lease {
            let removed = XCTNSNotificationExpectation(
                name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: cache.notificationCenter
            )
            removed.handler = { $0.object as? DownloadableMediaCacheFileAvailabilityChange == .becameUnavailable }
            lease.release()
            await fulfillment(of: [removed], timeout: 2)
            XCTAssertFalse(FileManager.default.fileExists(atPath: item.mediaPath))
        }
    }

    private func webLocation(_ collection: String) -> DownloadableMediaDiskLocation {
        layout.location(for: PlayerMediaDescriptor(
            collectionId: collection, tokenId: "page", tokenIndex: 0,
            media: .html(url: URL(string: "https://example.com/page.html")!, fileExtension: "html")
        ))
    }

    private func index(_ location: DownloadableMediaDiskLocation) async throws -> PlayerMediaFileVersion {
        let url = await cache.existingFileURL(for: location.descriptor)
        XCTAssertEqual(url, location.mediaURL)
        let generation = try XCTUnwrap(cache.fileGeneration(for: location.mediaURL))
        return await PlayerMediaFileVersion.load(fileURL: location.mediaURL, descriptor: location.descriptor)
            .withGeneration(generation)
    }

    private func queueDiscards(
        staleSecondVersion: Bool = false, betweenRequests: () -> Void = {}
    ) async throws -> (first: Task<Void, Never>, second: Task<Void, Never>) {
        addTeardownBlock { [gate] in gate.finish(()) }
        XCTAssertNotEqual(page.descriptor, resizedPage.descriptor)
        XCTAssertEqual(page.key, resizedPage.key)
        XCTAssertEqual(page.mediaURL, resizedPage.mediaURL)
        XCTAssertEqual(page.metadataURL, resizedPage.metadataURL)
        try FileManager.default.createDirectory(at: page.collectionDirectoryURL, withIntermediateDirectories: true)
        try original.write(to: page.mediaURL)
        try metadata.write(to: page.metadataURL)
        let secondVersion = try await index(resizedPage)
        if staleSecondVersion {
            try FileManager.default.removeItem(at: page.mediaURL)
            _ = await cache.existingFileURL(for: page.descriptor)
            try original.write(to: page.mediaURL)
        }
        let firstVersion = try await index(page)
        XCTAssertEqual(firstVersion.generation != secondVersion.generation, staleSecondVersion)
        cache.beforeCorruptFileRemovalForTesting = { [gate] in await gate.wait() }
        let first = Task.immediate { @MainActor [cache] in await cache.discardFailedWebMedia(firstVersion) }
        XCTAssertNil(cache.knownLocalFileURL(for: page.descriptor))
        betweenRequests()
        let second = Task.immediate { @MainActor [cache] in await cache.discardFailedWebMedia(secondVersion) }
        return (first, second)
    }

    private func finish(_ requests: (first: Task<Void, Never>, second: Task<Void, Never>)) async {
        gate.finish(())
        await requests.first.value
        await requests.second.value
    }

    private func assertRemoved() {
        XCTAssertFalse(FileManager.default.fileExists(atPath: page.mediaPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: page.metadataURL.path))
        XCTAssertNil(cache.fileGeneration(for: page.mediaURL))
        XCTAssertNil(cache.knownLocalFileURL(for: page.descriptor))
        XCTAssertNil(cache.knownLocalFileURL(for: resizedPage.descriptor))
    }

    private func assertPreserved(_ data: Data) throws {
        XCTAssertEqual(try Data(contentsOf: page.mediaURL), data)
        XCTAssertEqual(try Data(contentsOf: page.metadataURL), metadata)
        XCTAssertEqual(cache.knownLocalFileURL(for: page.descriptor), page.mediaURL)
    }

    func testWebDiscardIgnoresLeaseAndPreservesFilesForDistinctCollection() async throws {
        let other = webLocation("web:page")
        XCTAssertNotEqual(page.key, other.key)
        XCTAssertNotEqual(page.mediaURL, other.mediaURL)
        XCTAssertNotEqual(page.metadataURL, other.metadataURL)
        try FileManager.default.createDirectory(at: other.collectionDirectoryURL, withIntermediateDirectories: true)
        let otherMetadata = Data("other sidecar".utf8)
        try downloader.replacement.write(to: other.mediaURL)
        try otherMetadata.write(to: other.metadataURL)
        let version = try await index(other)
        let lease = cache.fileLease(for: other.descriptor)
        defer { lease.release() }

        let requests = try await queueDiscards()
        XCTAssertEqual(cache.knownLocalFileURL(for: other.descriptor), other.mediaURL)
        await finish(requests)
        assertRemoved()
        XCTAssertEqual(cache.knownLocalFileURL(for: other.descriptor), other.mediaURL)
        XCTAssertEqual(cache.fileGeneration(for: other.mediaURL), version.generation)
        XCTAssertEqual(try Data(contentsOf: other.mediaURL), downloader.replacement)
        XCTAssertEqual(try Data(contentsOf: other.metadataURL), otherMetadata)
    }

    func testQueuedWebDiscardRemovesPairAfterFirstDiscardIsCancelled() async throws {
        let requests = try await queueDiscards()
        requests.first.cancel()
        await finish(requests)
        assertRemoved()
    }

    func testWebDiscardDuringDownloadDoesNotReuseFailedHTML() async throws {
        let started = expectation(description: "Page download started")
        await downloader.failNextDownload { [gate] in
            started.fulfill()
            await gate.wait()
        }
        let transfer = Task { [cache, resizedPage] in await cache.file(for: resizedPage.descriptor) }
        defer {
            gate.finish(())
            transfer.cancel()
        }
        await fulfillment(of: [started], timeout: 2)
        try FileManager.default.createDirectory(at: page.collectionDirectoryURL, withIntermediateDirectories: true)
        try original.write(to: page.mediaURL)
        try metadata.write(to: page.metadataURL)
        let failed = try await index(page)
        await cache.discardFailedWebMedia(failed)
        gate.finish(())
        let result = await transfer.value
        XCTAssertNil(result)
        assertRemoved()

        let retry = await cache.file(for: page.descriptor)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(retry)), downloader.replacement)
    }

    func testWebDiscardAfterCancelAllRemovesPairWhileCancelledDiscardUnwinds() async throws {
        let requests = try await queueDiscards { cache.cancelAllDownloads() }
        await finish(requests)
        assertRemoved()
    }

    func testReaderQueuedBehindWebDiscardReceivesOnlyRedownloadedHTML() async throws {
        let requests = try await queueDiscards()
        let generation = try XCTUnwrap(cache.fileGeneration(for: page.mediaURL))
        let received = expectation(description: "Reader received the replacement HTML")
        let reader = Task.immediate { @MainActor [cache, resizedPage, downloader] in
            let url = await cache.file(for: resizedPage.descriptor)
            XCTAssertEqual(url, resizedPage.mediaURL)
            if let url { XCTAssertEqual(try? Data(contentsOf: url), downloader.replacement) }
            received.fulfill()
        }
        await waitForQueuedReader(resizedPage)
        requests.first.cancel()
        await finish(requests)
        await fulfillment(of: [received], timeout: 2)
        reader.cancel()
        await reader.value
        let count = await downloader.requests
        XCTAssertEqual(count, 1)
        XCTAssertNotEqual(try XCTUnwrap(cache.fileGeneration(for: page.mediaURL)), generation)
    }

    func testQueuedWebDiscardPreservesAtomicReplacementAndSidecar() async throws {
        let requests = try await queueDiscards()
        try downloader.replacement.write(to: page.mediaURL, options: .atomic)
        requests.first.cancel()
        await finish(requests)
        try assertPreserved(downloader.replacement)
    }

    func testPreservedReplacementIsAnnouncedEvenWhenLastDiscardUsesStaleGeneration() async throws {
        let requests = try await queueDiscards(staleSecondVersion: true)
        try downloader.replacement.write(to: page.mediaURL, options: .atomic)
        let available = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: cache.notificationCenter
        )
        available.handler = { [cache, page] note in
            note.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable &&
                cache.fileAvailabilityChange(note, affects: page.descriptor)
        }
        await finish(requests)
        try assertPreserved(downloader.replacement)
        await fulfillment(of: [available], timeout: 2)
    }

    func testQueuedWebDiscardRespectsLeaseAcrossAspectRatios() async throws {
        let requests = try await queueDiscards()
        let lease = cache.fileLease(for: page.descriptor)
        defer { lease.release() }
        await finish(requests)
        try assertPreserved(original)
    }

    func testCancelledQueuedWebDiscardPreservesPair() async throws {
        let requests = try await queueDiscards()
        requests.first.cancel()
        requests.second.cancel()
        await finish(requests)
        try assertPreserved(original)
    }

    func testCancelAllPreservesFilesForActiveAndQueuedDiscards() async throws {
        let requests = try await queueDiscards()
        cache.cancelAllDownloads()
        await finish(requests)
        try assertPreserved(original)
    }
#endif

    func testCacheHidesFailedGenerationAcrossAspectRatiosAndRemovesPairAfterRelease() async throws {
        let item = location("file/lease")
        let resized = withAspectRatio(item)
        let manager = FileManager.default
        try manager.createDirectory(at: item.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([0]).write(to: item.mediaURL)
        try Data([1]).write(to: item.metadataURL)
        for reader in [item, resized] {
            let url = await cache.existingFileURL(for: reader.descriptor)
            XCTAssertEqual(url, item.mediaURL)
        }
        let generation = try XCTUnwrap(cache.fileGeneration(for: item.mediaURL))
        let lease = cache.fileLease(for: resized.descriptor)
        let secondLease = cache.fileLease(for: item.descriptor)
        let thirdLease = cache.fileLease(for: item.descriptor)
        for failed in [item, resized, item] {
            await cache.didFailToDecode(at: failed, generation: generation, origin: .cachedFile)
        }
        secondLease.release()
        thirdLease.release()
        let rejected = await cache.file(for: item.descriptor)
        XCTAssertNil(rejected)
        XCTAssertEqual(cache.fileState(forKey: item.key), .blocked)
        XCTAssertNil(cache.knownLocalFileURL(for: resized.descriptor))
        XCTAssertEqual(try Data(contentsOf: item.mediaURL), Data([0]))
        XCTAssertEqual(try Data(contentsOf: item.metadataURL), Data([1]))

        let removed = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: cache.notificationCenter
        )
        removed.handler = { $0.object as? DownloadableMediaCacheFileAvailabilityChange == .becameUnavailable }
        lease.release()
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertFalse(manager.fileExists(atPath: item.mediaPath))
        XCTAssertFalse(manager.fileExists(atPath: item.metadataURL.path))
        XCTAssertNil(cache.fileGeneration(for: item.mediaURL))
    }

    func testDeferredFailureCannotDeleteOrBlockReplacementWithDifferentAspectRatio() async throws {
        let item = location("new/file")
        let resized = withAspectRatio(item)
        try FileManager.default.createDirectory(at: item.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([0]).write(to: item.mediaURL)
        _ = await cache.existingFileURL(for: item.descriptor)
        let original = try XCTUnwrap(cache.fileGeneration(for: item.mediaURL))
        let lease = cache.fileLease(for: resized.descriptor)
        await cache.didFailToDecode(at: item, generation: original, origin: .cachedFile)

        try FileManager.default.removeItem(at: item.mediaURL)
        let missing = await cache.existingFileURL(for: resized.descriptor)
        XCTAssertNil(missing)
        let replacement = Data([1])
        try replacement.write(to: item.mediaURL)
        let updated = await cache.existingFileURL(for: resized.descriptor)
        XCTAssertEqual(updated, item.mediaURL)
        let current = try XCTUnwrap(cache.fileGeneration(for: item.mediaURL))
        XCTAssertNotEqual(original, current)
        lease.release()
        let reopened = await cache.existingFileURL(for: item.descriptor)
        XCTAssertEqual(reopened, item.mediaURL)
        XCTAssertEqual(cache.fileGeneration(for: item.mediaURL), current)
        XCTAssertEqual(try Data(contentsOf: item.mediaURL), replacement)
    }
}
