import Foundation
import XCTest
@_spi(Testing) @testable import PlayerMediaCache

#if DEBUG
nonisolated final class DownloadableMediaDiskCleanupTests: XCTestCase {
    private func makeFixture() -> (DownloadableMediaCacheLayout, DownloadableMediaDiskStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let layout = DownloadableMediaCacheLayout(cacheRoot: root, stagingRoot: root)
        return (layout, DownloadableMediaDiskStore(layout: layout))
    }

    func testCancelledEvictionSkipsPreparationAndMutation() async {
        let (layout, store) = makeFixture()
        let token = DownloadableMediaFileRemovalToken()
        token.cancel()
        let result = await store.evictFilesOutsideWindow(
            collectionId: "unused", protectedFileNames: [], token: token
        )
        XCTAssertTrue(result.wasCancelled)
        XCTAssertFalse(result.didRemoveItem)
        XCTAssertTrue(result.removedMediaURLs.isEmpty)
        XCTAssertEqual(result.mutationGeneration, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.cacheRoot.path))
    }

    func testRecoveryCleansPreviousRunOnceAndPreservesMedia() async throws {
        let (layout, store) = makeFixture()
        let manager = FileManager.default
        let collection = layout.collectionDirectory(collectionId: "previous")
        let trash = layout.fileRemovalTrashDirectoryURL.appendingPathComponent("old")
        try manager.createDirectory(at: collection, withIntermediateDirectories: true)
        try manager.createDirectory(at: trash, withIntermediateDirectories: true)
        let name = DownloadableMediaCacheLayout.fileRemovalTombstonePrefix + UUID().uuidString
        let fallback = collection.appendingPathComponent(name)
        let media = collection.appendingPathComponent("media")
        try Data([1]).write(to: fallback)
        try Data([2]).write(to: trash.appendingPathComponent(name))
        try Data([3]).write(to: media)

        _ = await store.prepare()
        await store.waitForTombstoneRecoveryForTesting()
        XCTAssertFalse(manager.fileExists(atPath: fallback.path))
        XCTAssertFalse(manager.fileExists(atPath: trash.path))
        XCTAssertEqual(try Data(contentsOf: media), Data([3]))

        try Data([4]).write(to: fallback)
        _ = await store.prepare()
        _ = await store.evictFilesOutsideWindow(collectionId: "next", protectedFileNames: [])
        await store.waitForTombstoneRecoveryForTesting()
        XCTAssertEqual(try Data(contentsOf: fallback), Data([4]))
    }

    func testPruneWaitsForRecoveryWhileForegroundLookupsAndCancellationProceed() async throws {
        let (layout, store) = makeFixture()
        let collection = layout.collectionDirectory(collectionId: "offline")
        try FileManager.default.createDirectory(at: collection, withIntermediateDirectories: true)
        let media = collection.appendingPathComponent("media")
        try Data([1]).write(to: media)
        _ = await store.prepare()
        await store.waitForTombstoneRecoveryForTesting()

        let (gate, release) = AsyncStream<Void>.makeStream()
        let recovery = Task { for await _ in gate {} }
        let prune = await store.startPruneForTesting(waitingFor: recovery)
        let snapshot = await store.availabilitySnapshot(forMediaURLs: [media])
        XCTAssertEqual(snapshot.availableURLs, [media.standardizedFileURL])
        store.cancelPrune()
        release.finish()

        let wasCurrent = await prune.value
        XCTAssertFalse(wasCurrent)
    }

    func testProtectingEitherFileKeepsThePairWithoutInvalidatingAvailability() async throws {
        let (layout, store) = makeFixture()
        let collection = layout.collectionDirectory(collectionId: "protected")
        let manager = FileManager.default
        try manager.createDirectory(at: collection, withIntermediateDirectories: true)
        let suffix = DownloadableMediaCacheLayout.downloadedMediaMetadataFileSuffix
        let names = ["a", "a" + suffix, "b", "b" + suffix, "orphan" + suffix]
        for name in names {
            try Data([1]).write(to: collection.appendingPathComponent(name))
        }
        let revision = store.fileStateRevision.snapshot()
        let result = await store.evictFilesOutsideWindow(
            collectionId: "protected", protectedFileNames: ["a", "b" + suffix, "orphan"]
        )
        XCTAssertFalse(result.wasCancelled)
        XCTAssertFalse(result.didRemoveItem)
        XCTAssertEqual(result.mutationGeneration, revision)
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: collection.path)), Set(names))
    }

    func testFailedPairAndOrphanCleanupRetriesOnlyClaimedPathsOnNextActiveEviction() async throws {
        let (layout, store) = makeFixture()
        _ = await store.prepare()
        await store.waitForTombstoneRecoveryForTesting()
        let collection = layout.collectionDirectory(collectionId: "first")
        let manager = FileManager.default
        try manager.createDirectory(at: collection, withIntermediateDirectories: true)
        let suffix = DownloadableMediaCacheLayout.downloadedMediaMetadataFileSuffix
        for file in ["media", "media" + suffix, "orphan" + suffix] {
            try Data([1]).write(to: collection.appendingPathComponent(file))
        }
        let failed = DownloadableMediaFileRemovalToken(removeItem: { _ in
            throw CocoaError(.fileWriteUnknown)
        })
        let result = await store.evictFilesOutsideWindow(
            collectionId: "first", protectedFileNames: [], token: failed
        )
        XCTAssertTrue(result.didRemoveItem)
        let staged = try manager.contentsOfDirectory(atPath: collection.path)
        XCTAssertEqual(staged.count, 3)
        XCTAssertTrue(staged.allSatisfy { $0.hasPrefix(DownloadableMediaCacheLayout.fileRemovalTombstonePrefix) })

        let media = collection.appendingPathComponent("media")
        try Data([2]).write(to: media)
        failed.cancel()
        _ = await store.evictFilesOutsideWindow(collectionId: "next", protectedFileNames: [], token: failed)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: collection.path).count, 4)
        _ = await store.evictFilesOutsideWindow(collectionId: "next", protectedFileNames: [])
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: collection.path), ["media"])
        XCTAssertEqual(try Data(contentsOf: media), Data([2]))
    }
}
#endif
