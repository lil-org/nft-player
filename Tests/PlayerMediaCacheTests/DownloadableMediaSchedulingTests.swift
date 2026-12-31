#if DEBUG && (os(iOS) || os(macOS))
import Foundation
import os
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

@MainActor
final class DownloadableMediaSchedulingTests: MediaCacheTestCase {
    func testDownloadConcurrencyIsLimitedToFour() async throws {
        let fixture = try makeControlledCacheFixture()
        let descriptors = (0..<5).map {
            makeDescriptor(
                name: "download-cap-\($0)",
                collectionId: "download-cap",
                tokenIndex: $0
            )
        }
        let tasks = descriptors.map { descriptor in
            Task { @MainActor in
                await fixture.cache.file(for: descriptor)
            }
        }
        defer { tasks.forEach { $0.cancel() } }

        try await waitForControlledEvent("four concurrent downloads") {
            await fixture.downloader.waitForStartedRequestCount(4)
        }
        var snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 4)
        XCTAssertEqual(snapshot.activeRequestCount, 4)

        let didCompleteFirstDownload = await fixture.downloader.succeed(
            requestID: snapshot.startedRequestIDs[0],
            data: Data("first".utf8)
        )
        XCTAssertTrue(didCompleteFirstDownload)
        try await waitForControlledEvent("fifth queued download") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs.count, 5)
        XCTAssertEqual(snapshot.activeRequestCount, 4)

        for requestID in snapshot.activeRequestIDs {
            let didCompleteDownload = await fixture.downloader.succeed(
                requestID: requestID,
                data: Data(requestID.uuidString.utf8)
            )
            XCTAssertTrue(didCompleteDownload)
        }
        for task in tasks {
            let fileURL = try await waitForControlledTaskValue(
                task,
                event: "concurrent file request completion"
            )
            XCTAssertNotNil(fileURL)
        }

        let finalSnapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(finalSnapshot.activeRequestCount, 0)
    }

    func testQueuedFileDisappearingAfterDiscoveryIsDownloadedBeforeDelivery() async throws {
        let fixture = try makeControlledCacheFixture()
        let blocker = try await occupyDownloadSlots(in: fixture)
        let item = makeAnimatedDescriptor(name: "evicted", collectionId: "queued-discovery", tokenIndex: 0)
        let request = Task { await fixture.cache.file(for: item) }
        defer { request.cancel() }
        try await waitForQueuedMiss(item, in: fixture.cache)

        let location = fixture.layout.location(for: item)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        let indexed = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(indexed, location.mediaURL)
        try FileManager.default.removeItem(at: location.mediaURL)

        try await freeDownloadSlot(blocker, in: fixture)
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 1)
        try await completeQueuedDownload(for: item, in: fixture, data: Data([2]))
        let delivered = try await waitForControlledTaskValue(request, event: "queued replacement")
        XCTAssertEqual(delivered, location.mediaURL)
        XCTAssertEqual(try Data(contentsOf: location.mediaURL), Data([2]))
        XCTAssertEqual(fixture.cache.fileDemandCountForTesting(for: item), 0)
    }

    func testPrefetchWaitsForCachedForegroundDecode() async throws {
        try await assertPrefetchWaitsForForegroundDecode(cached: true)
    }

    func testPrefetchWaitsForDownloadedForegroundDecode() async throws {
        try await assertPrefetchWaitsForForegroundDecode(cached: false)
    }

    private func assertPrefetchWaitsForForegroundDecode(cached: Bool) async throws {
        let fixture = try makeControlledCacheFixture()
        let current = makeDescriptor(name: "current", collectionId: "decode", tokenIndex: 0)
        let neighbor = makeDescriptor(name: "neighbor", collectionId: "decode", tokenIndex: 1)
        if cached {
            let location = fixture.layout.location(for: current)
            try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
            try Data([1]).write(to: location.mediaURL)
        }
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: current,
                descriptors: [current, neighbor],
                decodedDescriptors: [current],
                adjacentDescriptor: neighbor
            ),
            ownerId: UUID()
        )
        if !cached {
            try await waitForControlledEvent("current download") {
                await fixture.downloader.waitForStartedRequestCount(1)
            }
            let first = await fixture.downloader.startedRequest(at: 0)
            XCTAssertEqual(first.sourceURL, current.url)
            let succeeded = await fixture.downloader.succeed(requestID: first.id, data: Data([1]))
            XCTAssertTrue(succeeded)
        }

        try await waitForControlledEvent("current decode") {
            await fixture.decoder.waitForStartedDecodeCount(1)
        }
        XCTAssertTrue(fixture.cache.hasScheduledFileWorkForTesting(for: neighbor))
        let before = await fixture.downloader.startedRequest(for: neighbor.url)
        XCTAssertNil(before)

        let completed = await fixture.decoder.completeNext(with: .init(image: makeImage(.orange)))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("neighbor download") {
            await fixture.downloader.waitForStartedRequestCount(cached ? 1 : 2)
        }
        let after = await fixture.downloader.startedRequest(for: neighbor.url)
        XCTAssertEqual(after?.priority, 0.5)
    }

    func testForegroundDemandPromotesAndRestoresWindowPrefetchPriority() async throws {
        let fixture = try makeControlledCacheFixture()
        let ownerID = UUID()
        let collectionID = "priority-window"
        let foregroundDescriptor = makeAnimatedDescriptor(
            name: "priority-foreground",
            collectionId: collectionID,
            tokenIndex: 0
        )
        let prefetchDescriptor = makeAnimatedDescriptor(
            name: "priority-prefetch",
            collectionId: collectionID,
            tokenIndex: 1
        )
        fixture.cache.prepareWindow(
            PlayerDownloadableMediaWindow(
                currentDescriptor: foregroundDescriptor,
                descriptors: [foregroundDescriptor, prefetchDescriptor],
                decodedDescriptors: [],
                adjacentDescriptor: prefetchDescriptor
            ),
            ownerId: ownerID
        )
        try await waitForControlledEvent("foreground window download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let foregroundStartedRequest = await fixture.downloader.startedRequest(
            for: foregroundDescriptor.url
        )
        let foregroundRequest = try XCTUnwrap(foregroundStartedRequest)

        XCTAssertEqual(foregroundRequest.priority, 1)
        let didCompleteForeground = await fixture.downloader.succeed(
            requestID: foregroundRequest.id,
            data: Data("foreground".utf8)
        )
        XCTAssertTrue(didCompleteForeground)
        try await waitForControlledEvent("window prefetch download") {
            await fixture.downloader.waitForStartedRequestCount(2)
        }
        let prefetchStartedRequest = await fixture.downloader.startedRequest(
            for: prefetchDescriptor.url
        )
        let prefetchRequest = try XCTUnwrap(prefetchStartedRequest)
        XCTAssertEqual(prefetchRequest.priority, 0.5)

        let demandTask = Task { @MainActor in
            await fixture.cache.file(for: prefetchDescriptor)
        }
        let optionalPromotionEvent = try await waitForControlledEvent(
            "foreground demand promotion"
        ) {
            await fixture.downloader.waitForEffectivePriority(
                1,
                requestID: prefetchRequest.id,
                afterRevision: 0
            )
        }
        let promotionEvent = try XCTUnwrap(optionalPromotionEvent)

        demandTask.cancel()
        let cancelledDemandURL = try await waitForControlledTaskValue(
            demandTask,
            event: "cancelled priority demand"
        )
        XCTAssertNil(cancelledDemandURL)
        let optionalRestorationEvent = try await waitForControlledEvent(
            "prefetch priority restoration"
        ) {
            await fixture.downloader.waitForEffectivePriority(
                0.5,
                requestID: prefetchRequest.id,
                afterRevision: promotionEvent.effectiveRevision
            )
        }
        let restorationEvent = try XCTUnwrap(optionalRestorationEvent)

        XCTAssertEqual(promotionEvent.priority, 1)
        XCTAssertEqual(promotionEvent.effectivePriority, 1)
        XCTAssertGreaterThan(promotionEvent.effectiveRevision, 0)
        XCTAssertEqual(restorationEvent.priority, 0.5)
        XCTAssertEqual(restorationEvent.effectivePriority, 0.5)
        XCTAssertGreaterThan(
            restorationEvent.effectiveRevision,
            promotionEvent.effectiveRevision
        )
    }

    func testPromotingAPrefetchKeepsOtherOverlappingTransfersRunning() async throws {
        let fixture = try makeControlledCacheFixture()
        let owner = UUID()
        let items = (0...2).map {
            makeAnimatedDescriptor(name: "overlap-\($0)", collectionId: "moving", tokenIndex: $0)
        }
        func prepare(_ index: Int) {
            fixture.cache.prepareWindow(
                PlayerDownloadableMediaWindow(
                    currentDescriptor: items[index], descriptors: Array(items[index...]),
                    decodedDescriptors: [], adjacentDescriptor: items[index + 1]
                ), ownerId: owner
            )
        }
        prepare(0)
        try await waitForControlledEvent("initial download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }
        let initial = await fixture.downloader.startedRequest(at: 0)
        let succeeded = await fixture.downloader.succeed(requestID: initial.id, data: Data([1]))
        XCTAssertTrue(succeeded)
        try await waitForControlledEvent("both prefetches") {
            await fixture.downloader.waitForStartedRequestCount(3)
        }
        let before = await fixture.downloader.snapshot()
        let last = await fixture.downloader.startedRequest(for: items[2].url)
        let lastID = try XCTUnwrap(last).id
        prepare(1)
        try await waitForControlledEvent("lowering overlapping transfer priority") {
            _ = await fixture.downloader.waitForEffectivePriority(0, requestID: lastID, afterRevision: 0)
        }
        let after = await fixture.downloader.snapshot()
        XCTAssertEqual(after.activeRequestIDs, before.activeRequestIDs)
        XCTAssertTrue(after.cancelledRequestIDs.isEmpty)
    }

    func testForegroundMissPreemptsOnlyLowestRankedUnleasedPrefetchAtCapacity() async throws {
        let fixture = try makeControlledCacheFixture()
        let owner = UUID()
        let items = (0...6).map {
            makeAnimatedDescriptor(name: "busy-\($0)", collectionId: "busy", tokenIndex: $0)
        }
        let location = fixture.layout.location(for: items[0])
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try Data([1]).write(to: location.mediaURL)
        func prepare(_ index: Int) {
            fixture.cache.prepareWindow(
                PlayerDownloadableMediaWindow(
                    currentDescriptor: items[index], descriptors: Array(items[1...5]),
                    decodedDescriptors: [], adjacentDescriptor: items[1]
                ), ownerId: owner
            )
        }
        prepare(0)
        try await waitForControlledEvent("all prefetch slots occupied") {
            await fixture.downloader.waitForStartedRequestCount(4)
        }
        let original = await fixture.downloader.startedRequest(for: items[3].url)
        let victim = try XCTUnwrap(original)
        let activeLease = fixture.cache.fileLease(for: items[4])
        let queuedLease = fixture.cache.fileLease(for: items[5])
        defer {
            activeLease.release()
            queuedLease.release()
        }

        prepare(6)
        try await waitForControlledEvent("foreground replaced one prefetch") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        let foreground = await fixture.downloader.startedRequest(at: 4)
        XCTAssertEqual(foreground.sourceURL, items[6].url)
        XCTAssertEqual(foreground.priority, 1)
        let busy = await fixture.downloader.snapshot()
        XCTAssertEqual(busy.cancelledRequestIDs, [victim.id])
        XCTAssertEqual(busy.activeRequestCount, 4)

        let completed = await fixture.downloader.succeed(requestID: foreground.id, data: Data([2]))
        XCTAssertTrue(completed)
        try await waitForControlledEvent("queued lease starts after foreground") {
            await fixture.downloader.waitForStartedRequestCount(6)
        }
        let leased = await fixture.downloader.startedRequest(at: 5)
        XCTAssertEqual(leased.sourceURL, items[5].url)
        XCTAssertEqual(leased.priority, 1)
        let finishedLease = await fixture.downloader.succeed(requestID: leased.id, data: Data([3]))
        XCTAssertTrue(finishedLease)
        try await waitForControlledEvent("preempted transfer rescheduled") {
            await fixture.downloader.waitForStartedRequestCount(7)
        }
        let retry = await fixture.downloader.startedRequest(at: 6)
        XCTAssertEqual(retry.sourceURL, victim.sourceURL)
        XCTAssertEqual(retry.priority, 0.5)
        let final = await fixture.downloader.snapshot()
        XCTAssertEqual(final.cancelledRequestIDs, [victim.id])
    }

    func testNewDemandDuringCancellationDoesNotTakeTheForegroundSlot() async throws {
        let fixture = try makeControlledCacheFixture()
        let scheduler = DownloadableMediaDownloadScheduler(
            downloader: fixture.downloader,
            stagingRoot: fixture.layout.stagingRoot,
            demand: DownloadableMediaDemand(eviction: DownloadableMediaEviction(
                store: DownloadableMediaDiskStore(layout: fixture.layout),
                planner: DownloadableMediaWindowPlanner(layout: fixture.layout)
            ))
        )
        let current = makeDescriptor(name: "current")
        let foregroundKey = DownloadableMediaKey(current)
        func enqueue(_ name: String, foreground: Bool) -> DownloadableMediaKey {
            let descriptor = makeDescriptor(name: name)
            let key = DownloadableMediaKey(descriptor)
            scheduler.enqueue(descriptor, key: key, foreground: foreground)
            return key
        }
        func start() {
            scheduler.startIfNeeded(
                connectionID: nil, foregroundKey: foregroundKey,
                eligibility: { _, _ in .start }, priority: { _ in 1 },
                prepare: { _, _ in true },
                completed: { _, _, _, _ in }
            )
        }
        for name in ["a", "b", "c"] { _ = enqueue(name, foreground: false) }
        let cancelled = enqueue("d", foreground: false)
        start()
        try await waitForControlledEvent("all slots occupied") {
            await fixture.downloader.waitForStartedRequestCount(4)
        }
        scheduler.enqueue(current, key: foregroundKey, foreground: true)
        scheduler.cancel(cancelled) { _ in start() }
        let newKey = enqueue("new", foreground: true)
        try await waitForControlledEvent("next download after cancellation") {
            await fixture.downloader.waitForStartedRequestCount(5)
        }
        let next = await fixture.downloader.startedRequest(at: 4)
        XCTAssertEqual(next.sourceURL, current.url)
        XCTAssertTrue(scheduler.contains(newKey))
        XCTAssertNil(scheduler.ongoing[newKey])
    }

    func testControlledDownloaderRejectsStalePriorityRevision() async throws {
        let fixture = try makeControlledCacheFixture()
        let requestID = UUID()
        let request = DownloadableMediaDownloadRequest(
            id: requestID,
            sourceURL: URL(string: "https://example.com/stale-priority.gif")!,
            priority: 0.5,
            stagingRoot: fixture.layout.stagingRoot
        )
        let downloadTask = Task {
            await fixture.downloader.download(request)
        }
        try await waitForControlledEvent("stale-priority download") {
            await fixture.downloader.waitForStartedRequestCount(1)
        }

        await fixture.downloader.setPriority(
            0.25,
            for: requestID,
            revision: 2
        )
        await fixture.downloader.setPriority(
            1,
            for: requestID,
            revision: 1
        )
        let events = await fixture.downloader.snapshot().priorityEvents

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].effectivePriority, 0.25)
        XCTAssertEqual(events[0].effectiveRevision, 2)
        XCTAssertEqual(events[1].priority, 1)
        XCTAssertEqual(events[1].effectivePriority, 0.25)
        XCTAssertEqual(events[1].effectiveRevision, 2)

        await fixture.downloader.cancel(requestID: requestID)
        let result = try await waitForControlledTaskValue(
            downloadTask,
            event: "cancelled stale-priority download"
        )
        guard case .failure(.cancelled) = result else {
            XCTFail("Expected the controlled download to be cancelled")
            return
        }
    }

    func testAsyncRequestCancellationFinishesOnce() async throws {
        let cancellationCount = OSAllocatedUnfairLock(initialState: 0)
        let cancellationFinished = DownloadableMediaAsyncRequest<Void>()
        let request = DownloadableMediaAsyncRequest<String?>()
        request.installCancellation {
            cancellationCount.withLock { $0 += 1 }
            cancellationFinished.finish(())
        }
        let waiter = Task {
            await withTaskCancellationHandler {
                await request.wait()
            } onCancel: {
                request.finish(nil)
            }
        }

        request.cancel(returning: nil)
        request.finish("late")
        let result = try await waitForControlledTaskValue(
            waiter,
            event: "cancelled async request"
        )
        try await waitForControlledEvent("async request cancellation action") {
            await withTaskCancellationHandler {
                await cancellationFinished.wait()
            } onCancel: {
                cancellationFinished.cancel(returning: ())
            }
        }

        XCTAssertNil(result)
        XCTAssertEqual(cancellationCount.withLock { $0 }, 1)
    }
}
#endif
