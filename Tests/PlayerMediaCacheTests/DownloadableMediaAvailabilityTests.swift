#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import os
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaAvailabilityTests: MediaCacheTestCase {
    func testWindowDiscoveryPublishesOnlyNewFilesInOneBatch() async throws {
        let fixture = try makeControlledCacheFixture()
        let collection = "window-discovery"
        let items = (0..<3).map {
            makeDescriptor(name: "image-\($0)", collectionId: collection, tokenIndex: $0)
        }
        let locations = items.map { fixture.layout.location(for: $0) }
        try FileManager.default.createDirectory(at: locations[0].collectionDirectoryURL, withIntermediateDirectories: true)
        for location in locations { try Data([1]).write(to: location.mediaURL) }
        let known = await fixture.cache.existingFileURL(for: items[0])
        XCTAssertEqual(known, locations[0].mediaURL)

        let received = expectation(description: "Window discovery")
        let arrivals = OSAllocatedUnfairLock(initialState: [[String: DownloadableMediaAvailabilityPublisher.Scope]]())
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: nil
        ) { notification in
            guard notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable,
                  let info = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope] else { return }
            arrivals.withLock { $0.append(info) }
            received.fulfill()
        }
        defer { fixture.notificationCenter.removeObserver(observer) }
        fixture.cache.prepareWindow(PlayerDownloadableMediaWindow(
            currentDescriptor: items[0], descriptors: items, decodedDescriptors: [],
            adjacentDescriptor: items[1], includesCurrentInDecodedDescriptors: false
        ), ownerId: UUID())
        await fulfillment(of: [received], timeout: 2)

        let events = arrivals.withLock { $0 }
        XCTAssertEqual(events.count, 1)
        let change = Notification(
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: DownloadableMediaCacheFileAvailabilityChange.becameAvailable,
            userInfo: try XCTUnwrap(events.first)
        )
        XCTAssertEqual(fixture.cache.fileAvailabilityTokenIndices(change, inCollection: collection), [1, 2])
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affectsCollection: "other"))
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affects: items[0]))
        XCTAssertTrue(fixture.cache.fileAvailabilityChange(change, affects: items[1]))
        XCTAssertTrue(fixture.cache.fileAvailabilityChange(change, affects: items[2]))
        let otherVariant = makeDescriptor(name: "preview-1", collectionId: collection, tokenIndex: 1)
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affects: otherVariant))
        XCTAssertFalse(fixture.cache.fileAvailabilityChange(change, affects: items[0], or: otherVariant))
        XCTAssertTrue(fixture.cache.fileAvailabilityChange(change, affects: items[0], or: items[1]))
    }

    func testFileAvailabilityTokenIndexRoutesPublishedArrivalsAndRemovals()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let publisher = DownloadableMediaAvailabilityPublisher(
            layout: fixture.layout,
            notificationCenter: fixture.notificationCenter
        )
        let collectionID = "file-availability-routing"
        for tokenIndex in [0, 42, 1_234_567] {
            let descriptor = makeDescriptor(
                name: "token-with-hyphens",
                collectionId: collectionID,
                tokenIndex: tokenIndex
            )
            for change in [
                DownloadableMediaCacheFileAvailabilityChange.becameAvailable,
                .becameUnavailable,
            ] {
                let received = DownloadableMediaAsyncRequest<[Int?]>()
                let cache = fixture.cache
                let observer = fixture.notificationCenter.addObserver(
                    forName: .downloadableMediaCacheFileAvailabilityDidChange,
                    object: nil,
                    queue: nil
                ) { notification in
                    let name = notification.name
                    let change = notification.object
                        as? DownloadableMediaCacheFileAvailabilityChange
                    let userInfo = notification.userInfo
                        as? [String: DownloadableMediaAvailabilityPublisher.Scope]
                    MainActor.assumeIsolated {
                        let notification = Notification(
                            name: name,
                            object: change,
                            userInfo: userInfo
                        )
                        received.finish([
                            cache.fileAvailabilityTokenIndex(
                                notification,
                                inCollection: collectionID
                            ),
                            cache.fileAvailabilityTokenIndex(
                                notification,
                                inCollection: "another-collection"
                            ),
                        ])
                    }
                }
                defer {
                    fixture.notificationCenter.removeObserver(observer)
                }

                publisher.post(
                    change,
                    scope: .file(fixture.layout.location(
                        for: descriptor
                    ).mediaURL)
                )
                let indices = try await waitForControlledEvent(
                    "file availability routing"
                ) {
                    await received.wait()
                }

                XCTAssertEqual(indices, [tokenIndex, nil])
            }
        }
    }

    func testFileAvailabilityTokenIndexLeavesBroadAndMalformedScopesUntargeted()
        async throws {
        let fixture = try makeControlledCacheFixture()
        let publisher = DownloadableMediaAvailabilityPublisher(
            layout: fixture.layout,
            notificationCenter: fixture.notificationCenter
        )
        let collectionID = "file-availability-routing"
        let directoryURL = fixture.layout.collectionDirectory(
            collectionId: collectionID
        )
        let scopes: [DownloadableMediaAvailabilityPublisher.Scope?] = [
            .all,
            .collection(directoryURL),
            .file(directoryURL.appendingPathComponent("no-index.webp")),
            .file(directoryURL.appendingPathComponent("000042.webp")),
            .file(directoryURL.appendingPathComponent("000042-")),
            .file(directoryURL.appendingPathComponent("-000042-token.webp")),
            .file(directoryURL.appendingPathComponent("+000042-token.webp")),
            .file(directoryURL.appendingPathComponent(
                "999999999999999999999999999999-token.webp"
            )),
            nil,
        ]
        for scope in scopes {
            let received = DownloadableMediaAsyncRequest<Int?>()
            let cache = fixture.cache
            let observer = fixture.notificationCenter.addObserver(
                forName: .downloadableMediaCacheFileAvailabilityDidChange,
                object: nil,
                queue: nil
            ) { notification in
                let name = notification.name
                let change = notification.object
                    as? DownloadableMediaCacheFileAvailabilityChange
                let userInfo = notification.userInfo
                    as? [String: DownloadableMediaAvailabilityPublisher.Scope]
                MainActor.assumeIsolated {
                    let notification = Notification(
                        name: name,
                        object: change,
                        userInfo: userInfo
                    )
                    received.finish(cache.fileAvailabilityTokenIndex(
                        notification,
                        inCollection: collectionID
                    ))
                }
            }
            defer {
                fixture.notificationCenter.removeObserver(observer)
            }

            if let scope {
                publisher.post(.becameAvailable, scope: scope)
            } else {
                fixture.notificationCenter.post(
                    name: .downloadableMediaCacheFileAvailabilityDidChange,
                    object: DownloadableMediaCacheFileAvailabilityChange
                        .becameAvailable
                )
            }
            let tokenIndex = try await waitForControlledEvent(
                "broad file availability routing"
            ) {
                await received.wait()
            }

            XCTAssertNil(tokenIndex)
        }
    }

    func testSeparatorsInCollectionAndTokenIDsCannotShareAvailability() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeDescriptor(name: "shared", collectionId: "collection|0", tokenIndex: 0)
        let other = PlayerMediaDescriptor(
            collectionId: "collection", tokenId: "0|shared", tokenIndex: 0,
            media: item.media, purpose: item.purpose
        )
        let location = fixture.layout.location(for: item)
        XCTAssertNotEqual(location.key, fixture.layout.cacheKey(for: other))
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)

        let original = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(original, location.mediaURL)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: other))
        let missing = await fixture.cache.existingFileURL(for: other)
        XCTAssertNil(missing)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), location.mediaURL)
    }

    func testMissingFileLookupInvalidatesSharedAvailabilityAcrossAspectRatios() async throws {
        let fixture = try makeControlledCacheFixture()
        let item = makeDescriptor(name: "shared", collectionId: "lookup", tokenIndex: 0)
        let resized = PlayerMediaDescriptor(
            collectionId: item.collectionId, tokenId: item.tokenId, tokenIndex: item.tokenIndex,
            media: item.media, purpose: item.purpose, aspectRatio: .init(width: 4, height: 3)
        )
        let location = fixture.layout.location(for: item)
        XCTAssertEqual(location.key, fixture.layout.cacheKey(for: resized))
        XCTAssertEqual(location.mediaURL, fixture.layout.location(for: resized).mediaURL)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let original = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(original, location.mediaURL)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: resized), location.mediaURL)
        let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: location.mediaURL))

        try FileManager.default.removeItem(at: location.mediaURL)
        let missing = await fixture.cache.existingFileURL(for: resized)
        XCTAssertNil(missing)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: item))
        XCTAssertNil(fixture.cache.fileGeneration(for: location.mediaURL))

        try Data([2]).write(to: location.mediaURL)
        let replacement = await fixture.cache.existingFileURL(for: resized)
        XCTAssertEqual(replacement, location.mediaURL)
        XCTAssertNotEqual(fixture.cache.fileGeneration(for: location.mediaURL), generation)
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: item), replacement)
    }

    func testDelayedWindowSnapshotCannotStrandDownloadAfterFileDisappears() async throws {
        let fixture = try makeControlledCacheFixture()
        let current = makeAnimatedDescriptor(name: "shared", collectionId: "window", tokenIndex: 0)
        let location = fixture.layout.location(for: current)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let original = await fixture.cache.existingFileURL(for: current)
        XCTAssertEqual(original, location.mediaURL)

        let blocker = try await occupyDownloadSlots(in: fixture)
        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        fixture.cache.beforeWindowAvailabilityCommitForTesting = { await gate.pause() }
        fixture.cache.prepareWindow(PlayerDownloadableMediaWindow(
            currentDescriptor: current, descriptors: [current], decodedDescriptors: [], adjacentDescriptor: nil
        ), ownerId: UUID())
        try await waitForControlledEvent("window found the original file") { await gate.waitUntilPaused() }

        try FileManager.default.removeItem(at: location.mediaURL)
        let missing = await fixture.cache.existingFileURL(for: current)
        XCTAssertNil(missing)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: current))
        let request = Task { await fixture.cache.file(for: current) }
        defer { request.cancel() }
        try await waitForControlledEvent("replacement queued") {
            while await !fixture.cache.hasScheduledFileWorkForTesting(for: current) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, queue: nil
        ) { notification in
            let scopes = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope]
            if notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable,
               case .files = scopes?.values.first {
                XCTFail("The window advertised the missing file as available")
            }
        }
        defer { fixture.notificationCenter.removeObserver(observer) }
        await gate.resume()
        try await fixture.cache.waitForWindowWorkForTesting()
        try await freeDownloadSlot(blocker, in: fixture)
        try await completeQueuedDownload(for: current, in: fixture, data: Data([2]))
        let result = try await waitForControlledTaskValue(request, event: "replacement delivered")
        XCTAssertEqual(result, location.mediaURL)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([2]))
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: current), 0)
    }

    func testDiscardedWindowInvalidatesOnlyTheMissingCollectionFile() async throws {
        let fixture = try makeControlledCacheFixture()
        let current = makeDescriptor(name: "shared", collectionId: "discard/window", tokenIndex: 0)
        let other = makeDescriptor(name: "shared", collectionId: "discard:window", tokenIndex: 0)
        let location = fixture.layout.location(for: current)
        let retained = fixture.layout.location(for: other)
        XCTAssertNotEqual(location.collectionDirectoryURL, retained.collectionDirectoryURL)
        for item in [location, retained] {
            try FileManager.default.createDirectory(at: item.collectionDirectoryURL, withIntermediateDirectories: true)
            try Data("cached".utf8).write(to: item.mediaURL)
            let url = await fixture.cache.existingFileURL(for: item.descriptor)
            XCTAssertEqual(url, item.mediaURL)
        }
        try FileManager.default.removeItem(at: location.mediaURL)

        let removed = expectation(description: "Discarded window reports its known missing file")
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
            queue: nil
        ) { notification in
            let change = notification.object as? DownloadableMediaCacheFileAvailabilityChange
            let scopes = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope]
            guard change == .becameUnavailable, case let .file(url) = scopes?.values.first else {
                return XCTFail("Expected a file removal notification")
            }
            XCTAssertEqual(url, location.mediaURL.standardizedFileURL)
            removed.fulfill()
        }
        defer { fixture.notificationCenter.removeObserver(observer) }

        let owner = UUID()
        let gate = ControlledDownloadableMediaAsyncGate()
        addTeardownBlock { await gate.resume() }
        fixture.cache.beforeWindowAvailabilityCommitForTesting = { await gate.pause() }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: current,
                descriptors: [current],
                decodedDescriptors: [],
                adjacentDescriptor: nil
            ),
            ownerId: owner
        )
        try await waitForControlledEvent("window snapshot") { await gate.waitUntilPaused() }
        fixture.cache.clearActiveWindow(ownerId: owner)
        await gate.resume()
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: current))
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: other), retained.mediaURL)
    }

    func testExactEvictionInvalidatesOnlyRemovedAvailability() async throws {
        let fixture = try makeControlledCacheFixture()
        let seedStore = DownloadableMediaDiskStore(layout: fixture.layout)
        let protectedDescriptor = makeDescriptor(
            name: "exact-eviction-protected",
            collectionId: "exact-eviction",
            tokenIndex: 0
        )
        let removedDescriptor = makeDescriptor(
            name: "exact-eviction-removed",
            collectionId: "exact-eviction",
            tokenIndex: 1
        )
        let protectedLocation = fixture.layout.location(for: protectedDescriptor)
        let removedLocation = fixture.layout.location(for: removedDescriptor)

        for location in [protectedLocation, removedLocation] {
            let stagedURL = try makeStagedFile(
                Data(location.descriptor.tokenId.utf8),
                name: UUID().uuidString,
                layout: fixture.layout
            )
            let finalization = await seedStore.finalizeDownload(
                at: stagedURL,
                location: location,
                sourceURL: location.descriptor.url
            )
            XCTAssertTrue(finalization.succeeded)
        }

        let protectedExistingURL = await fixture.cache.existingFileURL(
            for: protectedDescriptor
        )
        let removedExistingURL = await fixture.cache.existingFileURL(
            for: removedDescriptor
        )
        XCTAssertEqual(protectedExistingURL, protectedLocation.mediaURL)
        XCTAssertEqual(removedExistingURL, removedLocation.mediaURL)

        let evictionStore = DownloadableMediaDiskStore(layout: fixture.layout)
        let eviction = await evictionStore.evictFilesOutsideWindow(
            collectionId: protectedDescriptor.collectionId,
            protectedFileNames: Set(
                fixture.layout.fileNames(for: protectedDescriptor)
            )
        )
        await fixture.cache.applyRemovedMediaURLsForTesting(
            eviction.removedMediaURLs
        )

        XCTAssertEqual(
            eviction.removedMediaURLs,
            [removedLocation.mediaURL.standardizedFileURL]
        )
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: removedDescriptor))
        XCTAssertEqual(
            fixture.cache.knownLocalFileURL(for: protectedDescriptor),
            protectedLocation.mediaURL
        )
    }

    func testBatchRemovalInvalidatesKnownFilesAndPublishesEveryMissingURL() async throws {
        let fixture = try makeControlledCacheFixture()
        func location(_ index: Int) -> DownloadableMediaDiskLocation {
            fixture.layout.location(for: makeDescriptor(
                name: "token-\(index)",
                collectionId: "batch-removal",
                tokenIndex: index
            ))
        }
        let removed = [location(0), location(1)]
        let retained = location(2)
        let unknown = location(3)
        try FileManager.default.createDirectory(
            at: retained.collectionDirectoryURL,
            withIntermediateDirectories: true
        )
        for item in removed + [retained] {
            try Data("cached".utf8).write(to: item.mediaURL)
            let existing = await fixture.cache.existingFileURL(for: item.descriptor)
            XCTAssertEqual(existing, item.mediaURL)
        }
        for item in removed {
            try FileManager.default.removeItem(at: item.mediaURL)
        }

        let expected = Set((removed + [unknown]).map { $0.mediaURL.standardizedFileURL })
        let published = OSAllocatedUnfairLock(initialState: [URL]())
        let notifications = expectation(description: "Per-file removal notifications")
        notifications.expectedFulfillmentCount = expected.count
        let observer = fixture.notificationCenter.addObserver(
            forName: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
            queue: nil
        ) { notification in
            let change = notification.object as? DownloadableMediaCacheFileAvailabilityChange
            let scopes = notification.userInfo as? [String: DownloadableMediaAvailabilityPublisher.Scope]
            guard change == .becameUnavailable, case let .file(url) = scopes?.values.first else {
                return XCTFail("Expected a file removal notification")
            }
            published.withLock { $0.append(url) }
            notifications.fulfill()
        }
        defer { fixture.notificationCenter.removeObserver(observer) }

        let unstandardized = removed[0].collectionDirectoryURL
            .appendingPathComponent(".")
            .appendingPathComponent(removed[0].mediaURL.lastPathComponent)
        await fixture.cache.applyRemovedMediaURLsForTesting([
            unstandardized, removed[1].mediaURL, retained.mediaURL, unknown.mediaURL,
        ])

        for item in removed {
            XCTAssertNil(fixture.cache.knownLocalFileURL(for: item.descriptor))
        }
        XCTAssertEqual(fixture.cache.knownLocalFileURL(for: retained.descriptor), retained.mediaURL)
        await fulfillment(of: [notifications], timeout: 2)
        let urls = published.withLock { $0 }
        XCTAssertEqual(urls.count, expected.count)
        XCTAssertEqual(Set(urls), expected)
    }

    func testKnownAvailabilityRejectsRemovalBeforeMutationResultIsApplied() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptor = makeDescriptor(name: "removal-frontier")
        let location = fixture.layout.location(for: descriptor)
        let fileTask = Task { @MainActor in
            await fixture.cache.file(for: descriptor)
        }
        try await waitForControlledEvent("removal-frontier download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let requestID = await fixture.downloader.startedRequest(at: 0).id
        let didCompleteDownload = await fixture.downloader.succeed(
            requestID: requestID,
            data: Data("cached".utf8)
        )
        XCTAssertTrue(didCompleteDownload)
        let fileURL = try await waitForControlledTaskValue(
            fileTask,
            event: "removal-frontier file request completion"
        )

        XCTAssertEqual(fileURL, location.mediaURL)
        XCTAssertEqual(
            fixture.cache.knownLocalFileURL(for: descriptor),
            location.mediaURL
        )

        await fixture.cache.removeCachedFileForTesting(for: descriptor)

        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
        await fixture.cache.applyRemovedMediaURLsForTesting([
            location.mediaURL
        ])
        XCTAssertNil(fixture.cache.knownLocalFileURL(for: descriptor))
    }
}
#endif
