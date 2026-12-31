import CryptoKit
import Foundation
import os
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

nonisolated final class DownloadableMediaDiskStoreTests: XCTestCase {

#if DEBUG
    func testDiskProtectionDeltasRetainOverlappingOwners() {
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString,
                isDirectory: true
            ),
            stagingRoot: FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString,
                isDirectory: true
            )
        )
        let store = DownloadableMediaDiskStore(layout: layout)
        let path = layout.cacheRoot.appendingPathComponent("media").path

        store.applyProtectedPathDelta(
            adding: [path],
            removing: [],
            revision: 1
        )
        store.applyProtectedPathDelta(
            adding: [path],
            removing: [],
            revision: 2
        )
        store.applyProtectedPathDelta(
            adding: [],
            removing: [path],
            revision: 3
        )
        XCTAssertEqual(store.protectedPathsForTesting(), [path])

        for revision in 4...1_003 {
            store.applyProtectedPathDelta(
                adding: [path],
                removing: [path],
                revision: UInt64(revision)
            )
        }

        XCTAssertEqual(store.protectedPathsForTesting(), [path])

        store.applyProtectedPathDelta(
            adding: [],
            removing: [path],
            revision: 1_004
        )
        XCTAssertEqual(store.protectedPathsForTesting(), [])
    }
#endif

    func testFileGenerationOnlyChangesOnReplacementOrRediscovery() async throws {
        try await verifyFileRediscovery(cancelRemovalAfterMiss: false)
    }

    func testCancelledRemovalCannotRestoreGenerationOfMissingFile() async throws {
        try await verifyFileRediscovery(cancelRemovalAfterMiss: true)
    }

    private func verifyFileRediscovery(cancelRemovalAfterMiss: Bool) async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let location = fixture.layout.location(for: makeDiskDescriptor(name: "rediscovered"))
        let url = location.mediaURL
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        _ = await fixture.store.availabilitySnapshot(for: [location])
        let first = try XCTUnwrap(fixture.store.fileGeneration(for: url))
        let cancelled = DownloadableMediaFileRemovalToken()
        cancelled.cancel()
        _ = await fixture.store.removePair(at: location, token: cancelled)
        _ = await fixture.store.availabilitySnapshot(for: [location])
        XCTAssertEqual(fixture.store.fileGeneration(for: url), first)

        try FileManager.default.removeItem(at: url)
        _ = await fixture.store.availabilitySnapshot(for: [location])
        XCTAssertNil(fixture.store.fileGeneration(for: url))
        try Data([2]).write(to: url)
        if cancelRemovalAfterMiss {
            _ = await fixture.store.removePair(at: location, token: cancelled)
        }
        _ = await fixture.store.availabilitySnapshot(for: [location])
        let replacement = try XCTUnwrap(fixture.store.fileGeneration(for: url))
        XCTAssertNotEqual(first, replacement)
        let staleRemoval = await fixture.store.removePair(
            at: location, ifGeneration: first, token: DownloadableMediaFileRemovalToken()
        )
        XCTAssertNil(staleRemoval)
        XCTAssertEqual(try Data(contentsOf: url), Data([2]))
    }

    func testWindowForegroundRecheckKeepsDistinctTokenIDsIndependentInEitherOrder() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let descriptor = makeDiskDescriptor(name: "probe/token")
        let current = fixture.layout.location(for: descriptor)
        let other = fixture.layout.location(for: PlayerMediaDescriptor(
            collectionId: descriptor.collectionId, tokenId: "probe:token", tokenIndex: descriptor.tokenIndex,
            media: descriptor.media, purpose: descriptor.purpose
        ))
        XCTAssertNotEqual(current.key, other.key)
        XCTAssertNotEqual(current.mediaURL, other.mediaURL)
        XCTAssertNotEqual(current.metadataURL, other.metadataURL)
        try FileManager.default.createDirectory(at: current.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: current.mediaURL)
        try Data([3]).write(to: other.mediaURL)
        _ = await fixture.store.availabilitySnapshot(for: [current, other], windowForegroundKey: current.key, now: 1)
        let retainedGeneration = try XCTUnwrap(fixture.store.fileGeneration(for: other.mediaURL))

        for locations in [[other, current], [current, other]] {
            try FileManager.default.removeItem(at: current.mediaURL)
            let missing = await fixture.store.availabilitySnapshot(for: locations, windowForegroundKey: current.key, now: 1)
            XCTAssertEqual(missing.availability.checkedKeys, [current.key, other.key])
            XCTAssertEqual(missing.availability.availableKeys, [other.key])

            try Data([2]).write(to: current.mediaURL)
            let restored = await fixture.store.availabilitySnapshot(for: locations, windowForegroundKey: current.key, now: 1)
            XCTAssertEqual(restored.availability.availableKeys, [current.key, other.key])
            XCTAssertEqual(fixture.store.fileGeneration(for: other.mediaURL), retainedGeneration)
            XCTAssertEqual(try Data(contentsOf: other.mediaURL), Data([3]))
        }
    }

    func testDiskStoreFinalizesMetadataAndAvailability() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let descriptor = makeDiskDescriptor(name: "finalized")
        let location = fixture.layout.location(for: descriptor)
        let contents = Data("cached-media".utf8)
        let stagedURL = try makeStagedFile(
            contents,
            name: "finalized",
            layout: fixture.layout
        )
        let sourceURL = URL(string: "https://cdn.example.com/finalized.webp")!

        let finalization = await fixture.store.finalizeDownload(
            at: stagedURL,
            location: location,
            sourceURL: sourceURL
        )
        let downloadedSourceURL = await fixture.store.sourceURL(at: location)
        let availability = await fixture.store.availabilitySnapshot(for: [location]).availability

        XCTAssertTrue(finalization.succeeded)
        XCTAssertEqual(finalization.mediaURL, location.mediaURL)
        XCTAssertGreaterThanOrEqual(finalization.cacheBytes, Int64(contents.count))
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), contents)
        XCTAssertEqual(downloadedSourceURL, sourceURL)
        XCTAssertEqual(availability.hasFile(forKey: location.key), true)
    }

    @MainActor
    func testLateCommitPreservesFileGenerationUntilNextReplacement() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let planner = DownloadableMediaWindowPlanner(layout: fixture.layout)
        let eviction = DownloadableMediaEviction(store: fixture.store, planner: planner)
        let files = DownloadableMediaAvailabilityCoordinator(
            store: fixture.store, eviction: eviction, notificationCenter: NotificationCenter()
        )
        let location = planner.location(for: makeDiskDescriptor(name: "late-commit"))

        func finalize(
            _ contents: String, at location: DownloadableMediaDiskLocation
        ) async throws -> DownloadableMediaDiskFinalization {
            let staged = try makeStagedFile(Data(contents.utf8), name: contents, layout: fixture.layout)
            let result = await fixture.store.finalizeDownload(
                at: staged, location: location, sourceURL: location.descriptor.url
            )
            XCTAssertTrue(result.succeeded)
            return result
        }

        let older = try await finalize("older", at: location)
        let firstGeneration = try XCTUnwrap(fixture.store.fileGeneration(for: location.mediaURL))
        let newer = try await finalize("newer", at: location)
        let generation = try XCTUnwrap(fixture.store.fileGeneration(for: location.mediaURL))
        XCTAssertNotEqual(generation, firstGeneration)
        let committedNewer = await files.commit(newer, at: location)
        XCTAssertTrue(committedNewer)
        XCTAssertEqual(fixture.store.fileGeneration(for: location.mediaURL), generation)

        let committedOlder = await files.commit(older, at: location)
        XCTAssertTrue(committedOlder)
        XCTAssertEqual(fixture.store.fileGeneration(for: location.mediaURL), generation)
        let staleRemoval = await fixture.store.removePair(
            at: location, ifGeneration: firstGeneration, token: DownloadableMediaFileRemovalToken()
        )
        XCTAssertNil(staleRemoval)
        let known = try XCTUnwrap(files.knownFile(forKey: location.key))
        XCTAssertEqual(known.url, location.mediaURL)
        XCTAssertEqual(known.generation, generation)
        XCTAssertEqual(try Data(contentsOf: known.url), Data("newer".utf8))

        let replacement = try await finalize("replacement", at: location)
        let unrelated = planner.location(for: makeDiskDescriptor(name: "unrelated"))
        _ = try await finalize("unrelated", at: unrelated)
        XCTAssertFalse(fixture.store.isMutationGenerationCurrent(replacement.mutationGeneration))
        let committedReplacement = await files.commit(replacement, at: location)
        XCTAssertTrue(committedReplacement)
        let latest = try XCTUnwrap(fixture.store.fileGeneration(for: location.mediaURL))
        XCTAssertNotEqual(latest, generation)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data("replacement".utf8))
        let removal = await fixture.store.removePair(
            at: location, ifGeneration: latest, token: DownloadableMediaFileRemovalToken()
        )
        XCTAssertTrue(try XCTUnwrap(removal).mediaURLIsUnavailable)
        XCTAssertNil(fixture.store.fileGeneration(for: location.mediaURL))
    }

    func testDiskEvictionPreservesProtectedMediaAndMetadataPair() async throws {
        let fixture = try makeDiskFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let protectedDescriptor = makeDiskDescriptor(
            name: "protected",
            collectionId: "eviction"
        )
        let evictedDescriptor = makeDiskDescriptor(
            name: "evicted",
            collectionId: "eviction",
            tokenIndex: 1
        )
        let protectedLocation = fixture.layout.location(for: protectedDescriptor)
        let evictedLocation = fixture.layout.location(for: evictedDescriptor)

        for (name, location) in [
            ("protected", protectedLocation),
            ("evicted", evictedLocation),
        ] {
            let stagedURL = try makeStagedFile(
                Data(name.utf8),
                name: name,
                layout: fixture.layout
            )
            let finalization = await fixture.store.finalizeDownload(
                at: stagedURL,
                location: location,
                sourceURL: location.descriptor.url
            )
            XCTAssertTrue(finalization.succeeded)
        }

        let eviction = await fixture.store.evictFilesOutsideWindow(
            collectionId: protectedDescriptor.collectionId,
            protectedFileNames: Set(
                fixture.layout.fileNames(for: protectedDescriptor)
            )
        )

        XCTAssertTrue(eviction.didRemoveItem)
        XCTAssertFalse(eviction.wasCancelled)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: protectedLocation.mediaURL.path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: protectedLocation.metadataURL.path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: evictedLocation.mediaURL.path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: evictedLocation.metadataURL.path
        ))
    }

    func testMediaWindowEvictionLeavesPersistentDependencyAvailableOffline() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let dependencyRoot = directory.appendingPathComponent("ArtworkDependencies")
        let bytes = Data("globalThis.fixture = true".utf8)
        let dependency = PersistentArtworkDependency(
            id: PersistentArtworkDependency.hypertype.id,
            remoteURL: PersistentArtworkDependency.hypertype.remoteURL,
            expectedByteCount: bytes.count,
            sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        )
        let cache = PersistentArtworkDependencyCache(rootURL: dependencyRoot) { _ in (bytes, 200) }
        _ = try await cache.data(for: dependency)
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: directory.appendingPathComponent("DownloadableTokenMedia"),
            stagingRoot: directory.appendingPathComponent("staging")
        )
        let mediaDirectory = layout.collectionDirectory(collectionId: dependency.collectionId)
        try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        let mediaFile = mediaDirectory.appendingPathComponent("thumbnail.webp")
        try Data("disposable thumbnail".utf8).write(to: mediaFile)
        let store = DownloadableMediaDiskStore(layout: layout)
        let eviction = await store.evictFilesOutsideWindow(
            collectionId: dependency.collectionId,
            protectedFileNames: []
        )
        XCTAssertTrue(eviction.didRemoveItem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mediaFile.path))
        let offline = PersistentArtworkDependencyCache(rootURL: dependencyRoot) { _ in throw URLError(.notConnectedToInternet) }
        let reused = try await offline.data(for: dependency)
        XCTAssertEqual(reused, bytes)
    }

    private func makeDiskFixture() throws -> (
        rootURL: URL,
        layout: DownloadableMediaCacheLayout,
        store: DownloadableMediaDiskStore
    ) {
        let rootURL = try makeTemporaryDirectory()
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: rootURL.appendingPathComponent("cache", isDirectory: true),
            stagingRoot: rootURL.appendingPathComponent("staging", isDirectory: true)
        )
        return (
            rootURL,
            layout,
            DownloadableMediaDiskStore(layout: layout)
        )
    }

    private func makeDiskDescriptor(
        name: String,
        collectionId: String = "disk-store",
        tokenIndex: Int = 0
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

    private func makeStagedFile(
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
}

nonisolated final class DownloadableMediaFileRemovalTokenTests: XCTestCase {

    func testSuccessfulRemovalDeletesFile() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)
        let token = DownloadableMediaFileRemovalToken()

        XCTAssertEqual(token.removeIfActive(at: fileURL), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCancelledRemovalLeavesFileInPlace() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)
        let token = DownloadableMediaFileRemovalToken()

        token.cancel()

        XCTAssertEqual(token.removeIfActive(at: fileURL), .cancelled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testCancelledPairRemovalLeavesBothFilesInPlace() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        try Data("cached".utf8).write(to: primaryURL)
        try Data("metadata".utf8).write(to: sidecarURL)
        let token = DownloadableMediaFileRemovalToken()

        token.cancel()
        let removal = token.removePairIfActive(
            primaryURL: primaryURL,
            sidecarURL: sidecarURL
        )

        XCTAssertEqual(removal.primary, .cancelled)
        XCTAssertNil(removal.sidecar)
        XCTAssertTrue(FileManager.default.fileExists(atPath: primaryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    func testFailedCleanupIsStagedForLaterRemoval() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)
        let attemptedURL = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let token = DownloadableMediaFileRemovalToken(removeItem: { url in
            attemptedURL.withLock { $0 = url }
            throw DownloadableMediaFileRemovalTestError.expected
        })

        let result = token.removeIfActive(at: fileURL)

        XCTAssertEqual(result, .stagedForCleanup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertNotNil(attemptedURL.withLock { $0 })
        XCTAssertTrue(token.isActive)
    }

    func testFailedPrimaryRemovalLeavesSidecarInPlace() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        try Data("metadata".utf8).write(to: sidecarURL)
        let token = DownloadableMediaFileRemovalToken()

        let removal = token.removePairIfActive(
            primaryURL: primaryURL,
            sidecarURL: sidecarURL
        )

        XCTAssertEqual(removal.primary, .notRemoved)
        XCTAssertNil(removal.sidecar)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    func testSuccessfulPairRemovalDeletesBothFiles() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        try Data("cached".utf8).write(to: primaryURL)
        try Data("metadata".utf8).write(to: sidecarURL)
        let token = DownloadableMediaFileRemovalToken()

        let removal = token.removePairIfActive(
            primaryURL: primaryURL,
            sidecarURL: sidecarURL
        )

        XCTAssertEqual(removal.primary, .removed)
        XCTAssertEqual(removal.sidecar, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: primaryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    func testCancellationDoesNotWaitForInFlightRemoval() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let removalStarted = DispatchSemaphore(value: 0)
        let allowRemoval = DispatchSemaphore(value: 0)
        let removalFinished = DispatchSemaphore(value: 0)
        let cancellationFinished = DispatchSemaphore(value: 0)
        let token = DownloadableMediaFileRemovalToken(removeItem: { url in
            removalStarted.signal()
            allowRemoval.wait()
            try? FileManager.default.removeItem(at: url)
        })
        let fileURL = rootURL.appendingPathComponent("media")
        try Data("cached".utf8).write(to: fileURL)

        DispatchQueue.global().async {
            _ = token.removeIfActive(at: fileURL)
            removalFinished.signal()
        }
        XCTAssertEqual(removalStarted.wait(timeout: .now() + 1), .success)

        DispatchQueue.global().async {
            token.cancel()
            cancellationFinished.signal()
        }
        XCTAssertEqual(cancellationFinished.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(token.isActive)
        XCTAssertEqual(token.removeIfActive(at: fileURL), .cancelled)
        let replacementData = Data("replacement".utf8)
        try replacementData.write(to: fileURL)

        allowRemoval.signal()

        XCTAssertEqual(removalFinished.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(try Data(contentsOf: fileURL), replacementData)
    }

    func testCancellationDuringPrimaryRemovalSkipsSidecar() throws {
        let rootURL = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let primaryURL = rootURL.appendingPathComponent("media")
        let sidecarURL = rootURL.appendingPathComponent("metadata")
        let primaryStarted = DispatchSemaphore(value: 0)
        let allowPrimaryRemoval = DispatchSemaphore(value: 0)
        let pairFinished = DispatchSemaphore(value: 0)
        let cancellationFinished = DispatchSemaphore(value: 0)
        let sidecarRemoved = DispatchSemaphore(value: 0)
        let removalIndex = OSAllocatedUnfairLock(initialState: 0)
        let token = DownloadableMediaFileRemovalToken(removeItem: { url in
            let index = removalIndex.withLock { index in
                defer { index += 1 }
                return index
            }
            if index == 0 {
                primaryStarted.signal()
                allowPrimaryRemoval.wait()
            } else {
                sidecarRemoved.signal()
            }
            try? FileManager.default.removeItem(at: url)
        })
        try Data("cached".utf8).write(to: primaryURL)
        try Data("metadata".utf8).write(to: sidecarURL)

        DispatchQueue.global().async {
            _ = token.removePairIfActive(
                primaryURL: primaryURL,
                sidecarURL: sidecarURL
            )
            pairFinished.signal()
        }
        XCTAssertEqual(primaryStarted.wait(timeout: .now() + 1), .success)

        DispatchQueue.global().async {
            token.cancel()
            cancellationFinished.signal()
        }
        XCTAssertEqual(cancellationFinished.wait(timeout: .now() + 1), .success)
        allowPrimaryRemoval.signal()

        XCTAssertEqual(pairFinished.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(sidecarRemoved.wait(timeout: .now()), .timedOut)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
    }
}

private enum DownloadableMediaFileRemovalTestError: Error {
    case expected
}

nonisolated private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString,
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: url,
        withIntermediateDirectories: true
    )
    return url
}
