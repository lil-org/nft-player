#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaLeaseTests: MediaCacheTestCase {
    func testDistinctImageDemandChangesAdjustProtectionLinearly() throws {
        let cache = try makeControlledCacheFixture().cache
        let countsBefore = cache.instrumentationCountsForTesting()
        let descriptors = (0..<1_000).map { index in
            makeDescriptor(
                name: "protection-delta-\(index)"
            )
        }

        cache.exerciseImageDemandProtectionForTesting(descriptors)

        let countsAfter = cache.instrumentationCountsForTesting()
        XCTAssertEqual(
            countsAfter.protectionWindowUpdates,
            countsBefore.protectionWindowUpdates
        )
        XCTAssertEqual(
            countsAfter.protectionPathAdjustments
                - countsBefore.protectionPathAdjustments,
            4_000
        )
    }

    func testFileLeasesProtectFilesUntilTheLastLeaseReleases() async throws {
        let descriptor = makeDescriptor(name: "leased-file")
        guard let fixture = try? makeControlledCacheFixture() else {
            XCTFail("Could not create controlled cache fixture")
            return
        }
        let firstLease = fixture.cache.fileLease(for: descriptor)
        let secondLease = fixture.cache.fileLease(for: descriptor)
        let fileName = fixture.cache.cachedFileURLForTesting(
            for: descriptor
        ).lastPathComponent
        let expectedFileNames = Set([
            fileName,
            fileName + DownloadableMediaCacheLayout.downloadedMediaMetadataFileSuffix,
        ])
        let expectedDiskPaths = Set(
            fixture.layout.diskPaths(for: descriptor)
        )

        XCTAssertTrue(expectedFileNames.isSubset(of:
            fixture.cache.fileNamesProtectedFromEvictionForTesting(
                collectionId: descriptor.collectionId,
                allowedFileNames: []
            )
        ))
        XCTAssertTrue(expectedDiskPaths.isSubset(of:
            fixture.cache.protectedDiskPathsForTesting()
        ))

        fixture.cache.cancelAllDownloads()

        firstLease.release()
        try await waitForControlledEvent("first file lease release") {
            await fixture.cache.waitForFileLeaseCountForTesting(
                for: descriptor,
                expectedCount: 1
            )
        }

        XCTAssertTrue(expectedFileNames.isSubset(of:
            fixture.cache.fileNamesProtectedFromEvictionForTesting(
                collectionId: descriptor.collectionId,
                allowedFileNames: []
            )
        ))
        XCTAssertTrue(expectedDiskPaths.isSubset(of:
            fixture.cache.protectedDiskPathsForTesting()
        ))

        secondLease.release()
        try await waitForControlledEvent("final file lease release") {
            await fixture.cache.waitForFileLeaseCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }

        XCTAssertTrue(fixture.cache.fileNamesProtectedFromEvictionForTesting(
            collectionId: descriptor.collectionId,
            allowedFileNames: []
        ).isEmpty)
        XCTAssertTrue(
            expectedDiskPaths.isDisjoint(
                with: fixture.cache.protectedDiskPathsForTesting()
            )
        )
    }

    func testCancellingImageDemandPreservesSharedFileDownload() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "shared-image-file-demand")
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("shared download start") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let imageTask = Task { @MainActor in
            await fixture.cache.image(for: descriptor)
        }
        try await waitForControlledEvent("shared download priority update") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }

        XCTAssertEqual(
            fixture.cache.fileDemandCountForTesting(for: descriptor),
            1
        )
        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            1
        )

        imageTask.cancel()
        let cancelledImage = try await waitForControlledTaskValue(
            imageTask,
            event: "cancelled shared image request"
        )
        try await waitForControlledEvent("image demand cancellation") {
            try await fixture.cache.waitForImageDemandCountForTesting(
                for: descriptor,
                expectedCount: 0
            )
        }

        XCTAssertNil(cancelledImage)
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("shared".utf8)
        )
        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "shared file request completion"
        )
        let downloaderSnapshot = await fixture.downloader.snapshot()
        let decodeCount = await fixture.decoder.startedDecodeCount()

        XCTAssertTrue(didCompleteDownload)
        XCTAssertEqual(
            fileURL?.standardizedFileURL,
            fixture.layout.location(for: descriptor).mediaURL.standardizedFileURL
        )
        XCTAssertEqual(downloaderSnapshot.startedRequestIDs, [requestID])
        XCTAssertFalse(downloaderSnapshot.cancelledRequestIDs.contains(requestID))
        XCTAssertEqual(decodeCount, 0)
        XCTAssertEqual(
            fixture.cache.imageDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertEqual(
            fixture.cache.fileDemandCountForTesting(for: descriptor),
            0
        )
    }

    func testDownloaderCancellationCompletesSharedFileAndImageRequests() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "cancelled-download")
        let fileTask = Task { await fixture.cache.file(for: descriptor) }
        try await waitForControlledEvent("file download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let imageTask = Task { await fixture.cache.image(for: descriptor) }
        try await waitForControlledEvent("image request joins download") {
            await fixture.downloader.waitForPriorityUpdateCount(1)
        }

        let requestID = await fixture.downloader.startedRequest(at: 0).id
        await fixture.downloader.cancel(requestID: requestID)

        let fileURL = try await waitForControlledTaskValue(fileTask, event: "cancelled file result")
        let image = try await waitForControlledTaskValue(imageTask, event: "cancelled image result")
        XCTAssertNil(fileURL)
        XCTAssertNil(image)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        XCTAssertFalse(fixture.cache.hasScheduledFileWorkForTesting(for: descriptor))
        XCTAssertFalse(fixture.cache.hasForegroundWorkForTesting(for: descriptor))
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
    }

    func testCancellingLastDemandCancelsDownloader() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "last-demand")
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("last-demand download start") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id

        fileTask.cancel()

        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "cancelled last-demand file request"
        )
        try await waitForControlledEvent("last-demand cancellation") {
            await fixture.downloader.waitForCancellation(of: requestID)
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertNil(fileURL)
        XCTAssertEqual(
            fixture.cache.fileDemandCountForTesting(for: descriptor),
            0
        )
        XCTAssertEqual(snapshot.activeRequestCount, 0)
        XCTAssertEqual(snapshot.cancelledRequestIDs, [requestID])
    }

    func testCancelAllReleasesDiskProtectionWithoutFullRebuilds() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptors = (0..<5).map { makeDescriptor(name: "cancel-batch-\($0)") }
        let tasks = descriptors.map { descriptor in
            Task { @MainActor in await fixture.cache.file(for: descriptor) }
        }
        defer { tasks.forEach { $0.cancel() } }

        try await waitForControlledEvent("four running and one queued download") {
            await fixture.downloader.waitForStartedRequestCount(4)
            while await MainActor.run(body: {
                !descriptors.allSatisfy { fixture.cache.hasScheduledFileWorkForTesting(for: $0) }
            }) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let paths = Set(descriptors.flatMap { fixture.layout.diskPaths(for: $0) })
        XCTAssertEqual(fixture.cache.protectedDiskPathsForTesting(), paths)
        let before = fixture.cache.instrumentationCountsForTesting()

        fixture.cache.cancelAllDownloads()

        for task in tasks {
            let url = try await waitForControlledTaskValue(task, event: "cancelled file request")
            XCTAssertNil(url)
        }
        try await waitForControlledEvent("cancelled downloads release disk protection") {
            while await !fixture.cache.protectedDiskPathsForTesting().isEmpty {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let after = fixture.cache.instrumentationCountsForTesting()
        XCTAssertEqual(after.protectionWindowUpdates, before.protectionWindowUpdates)
    }

    func testCancelAllPreservesLeasedFileRequestButEndsSharedImageDemand() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "leased-cancel-all")
        let baseline = fixture.cache.instrumentationCountsForTesting().protectionDeltas
        let lease = fixture.cache.fileLease(for: descriptor)
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("leased download start") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let imageTask = Task { await fixture.cache.image(for: descriptor) }
        try await waitForControlledEvent("image demand on leased file") {
            try await fixture.cache.waitForImageDemandCountForTesting(for: descriptor, expectedCount: 1)
        }

        fixture.cache.cancelAllDownloads()

        let image = try await waitForControlledTaskValue(imageTask, event: "cancelled shared image")
        XCTAssertNil(image)
        XCTAssertEqual(fixture.cache.imageDemandCountForTesting(for: descriptor), 0)
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: descriptor), 1)
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("leased".utf8)
        )
        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "leased file request completion"
        )
        let snapshot = await fixture.downloader.snapshot()

        XCTAssertTrue(didCompleteDownload)
        XCTAssertEqual(
            fileURL?.standardizedFileURL,
            fixture.layout.location(for: descriptor).mediaURL.standardizedFileURL
        )
        XCTAssertEqual(snapshot.startedRequestIDs, [requestID])
        XCTAssertTrue(snapshot.cancelledRequestIDs.isEmpty)
        XCTAssertEqual(snapshot.activeRequestCount, 0)
        XCTAssertEqual(fixture.cache.instrumentationCountsForTesting().imageDecodes, 0)
        XCTAssertEqual(fixture.cache.protectedDiskPathsForTesting(), Set(fixture.layout.diskPaths(for: descriptor)))

        lease.release()
        try await waitForControlledEvent("last owner releases shared file") {
            await fixture.cache.waitForFileLeaseCountForTesting(for: descriptor, expectedCount: 0)
        }
        XCTAssertTrue(fixture.cache.protectedDiskPathsForTesting().isEmpty)
        XCTAssertEqual(fixture.cache.instrumentationCountsForTesting().protectionDeltas - baseline, 2)
    }
}
#endif
