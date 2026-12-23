import XCTest
import PlayerPlayback
@testable import nft_player_ios

nonisolated final class GridMaterializationSchedulerTests: XCTestCase {}

@MainActor
extension GridMaterializationSchedulerTests {
    private final class Work: GridMaterializationWork {
        let session: GridRenderSession
        var activeSession: GridRenderSession? { session }
        var processed = [Int]()
        var canRefresh = true
        var refreshAttempts = 0
        var maskCommits = 0

        init() throws {
            let layout = try XCTUnwrap(MobilePlayerBrowserLayout(
                viewportSize: CGSize(width: 320, height: 640),
                aspectProfile: .init(itemCount: 24, uniformImageSize: CGSize(width: 1, height: 1))
            ))
            session = GridRenderSession(
                gestureAnchor: nil,
                sourceLayout: layout,
                sourceImageDecodeVariant: .full,
                wasCollectionViewPrefetchingEnabled: false
            )
        }

        func enqueue(_ items: Range<Int>, on scheduler: GridMaterializationScheduler) {
            for item in items {
                scheduler.enqueue(
                    sessionID: session.id,
                    priority: .deferred,
                    kind: .promotion(
                        contentGeneration: 0,
                        representationID: ObjectIdentifier(self),
                        tokenIndex: item
                    )
                )
            }
        }

        func processMaterialization(_ job: GridMaterializer.MaterializationJob) {
            guard case let .promotion(_, _, index) = job.kind else {
                return XCTFail("Unexpected job")
            }
            processed.append(index)
        }

        func flushDeferredRenderRefresh() -> Bool {
            refreshAttempts += 1
            if canRefresh { session.phantomShapeRefreshIsDirty = false }
            return canRefresh
        }

        func commitPhantomShapeExclusionMask(session: GridRenderSession) {
            maskCommits += 1
            session.phantomShapeMaskIsDirty = false
        }

        func refreshPhantomShapeExclusionMask(session: GridRenderSession) {}

        func flushDeferredSourceCoverage(session: GridRenderSession) {
            XCTFail("Unexpected source coverage refresh")
        }

        func paintDeferredClassification(
            _ representationID: ObjectIdentifier,
            session: GridRenderSession
        ) -> Bool {
            XCTFail("Unexpected classification")
            return false
        }
    }

    private typealias Driver = MobileCollectionBrowserGridModePresentationTests.ManualGridTransitionFrameDriver

    func testGroupedInvalidationDetachesImageWorkAndPrunesJobsBeforeCancellation() throws {
        let work = try Work()
        let driver = Driver(now: 0)
        let scheduler = GridMaterializationScheduler(clock: { driver.now }, frameDriver: driver)
        scheduler.work = work
        let session = work.session
        let store = session.sourceRepresentations
        let planeID = UUID()
        let ids = (0..<3).map { item in
            let cell = MobilePlayerCollectionBrowserCell(frame: .zero)
            store.register(cell, itemIndex: item)
            return ObjectIdentifier(cell)
        }
        func enqueueDetail(_ id: ObjectIdentifier, item: Int) {
            scheduler.enqueue(
                sessionID: session.id, priority: .deferred,
                kind: .detail(planeID: planeID, contentGeneration: 0, representationID: id, sourceItem: item)
            )
        }

        work.enqueue(7..<8, on: scheduler)
        var cancelled = [Int]()
        for (item, id) in ids.enumerated() {
            enqueueDetail(id, item: item)
            if item == 2 {
                store.waitForImageSources(.init(sourceItem: item, destinationItem: item), for: id)
                continue
            }
            let request = GridRenderTransitionImageRequest(
                sourceItem: item, destinationItem: item, planeID: planeID, contentGeneration: 0,
                contentIdentity: .init(collectionId: "collection", tokenIndex: item),
                requiredImageQuality: .thumbnail, requiredImageDecodeVariant: .full,
                descriptor: .init(
                    collectionId: "collection", tokenId: String(item), tokenIndex: item,
                    media: .staticImage(url: URL(fileURLWithPath: "/thumbnail.webp"), fileExtension: "webp"),
                    purpose: .collectionBrowserThumbnail
                )
            )
            let loadID = UUID()
            store.installImageLoad(.init(id: loadID, request: request) {
                XCTAssertTrue(store.transitionImageLoads.isEmpty)
                XCTAssertTrue(store.transitionImageSourcesWaiters.isEmpty)
                XCTAssertEqual(scheduler.queue.count, 1)
                cancelled.append(item)
            }, for: id)
            scheduler.enqueue(
                sessionID: session.id, priority: .deferred,
                kind: .transitionImageCompletion(.init(
                    loadID: loadID, representationID: id, request: request, loadedImage: nil
                ))
            )
        }

        enqueueDetail(ids[0], item: 1)
        scheduler.invalidate(.details([.init(representationID: ids[0], sourceItem: 1)]), in: session)
        XCTAssertEqual(scheduler.queue.pendingDetailRepresentationKeys().count, ids.count)
        XCTAssertTrue(cancelled.isEmpty)

        scheduler.invalidate(.representations(Set(ids)), in: session)
        XCTAssertEqual(cancelled.sorted(), [0, 1])
        driver.advance()
        XCTAssertEqual(work.processed, [7])
    }

    func testFrameHandoffPreservesPendingJobsAndRestartsIndependentDriver() throws {
        let work = try Work()
        let driver = Driver(now: 0)
        let scheduler = GridMaterializationScheduler(clock: { driver.now }, frameDriver: driver)
        scheduler.work = work
        work.enqueue(0..<21, on: scheduler)
        XCTAssertTrue(driver.isRunning)
        driver.advance()
        XCTAssertEqual(work.processed, Array(0..<8))

        scheduler.setExternallyFrameDriven(true)
        XCTAssertFalse(driver.isRunning)
        let result = scheduler.drainTransitionFrame(GridTransitionFrame(
            timestamp: driver.now,
            targetTimestamp: driver.now + 1.0 / 120
        ))
        XCTAssertEqual(result.processedCount, 4)
        XCTAssertTrue(work.session.phantomShapeMaskIsDirty)

        scheduler.setExternallyFrameDriven(false)
        XCTAssertFalse(work.session.phantomShapeMaskIsDirty)
        XCTAssertTrue(driver.isRunning)
        driver.advance()
        XCTAssertTrue(driver.isRunning)
        driver.advance()
        XCTAssertEqual(work.processed, Array(0..<21))
        XCTAssertFalse(driver.isRunning)
    }

    func testExpiredFrameLeavesJobsAndMaskForNextFrame() throws {
        let work = try Work()
        let driver = Driver(now: 2)
        let scheduler = GridMaterializationScheduler(clock: { driver.now }, frameDriver: driver)
        scheduler.work = work
        scheduler.setExternallyFrameDriven(true)
        work.enqueue(0..<12, on: scheduler)
        let expired = scheduler.drainTransitionFrame(.init(timestamp: 1, targetTimestamp: 1.01))
        XCTAssertTrue(expired.stoppedForTimeLimit)
        XCTAssertEqual(expired.processedCount, 0)
        XCTAssertEqual(work.maskCommits, 0)
        XCTAssertFalse(driver.isRunning)

        let live = scheduler.drainTransitionFrame(.init(timestamp: 2, targetTimestamp: 2.02))
        XCTAssertEqual(live.processedCount, 8)
        XCTAssertEqual(work.maskCommits, 1)
        XCTAssertEqual(work.processed, Array(0..<8))
        scheduler.cancel()
        scheduler.setExternallyFrameDriven(false)
        XCTAssertFalse(driver.isRunning)
        XCTAssertTrue(scheduler.queue.isEmpty)
    }

    func testBlockedRefreshYieldsWithoutConsumingTheLastSlot() throws {
        let work = try Work()
        let driver = Driver(now: 0)
        let scheduler = GridMaterializationScheduler(clock: { driver.now }, frameDriver: driver)
        scheduler.work = work
        work.canRefresh = false
        work.session.phantomShapeRefreshIsDirty = true
        work.enqueue(0..<2, on: scheduler)
        let result = scheduler.drain(budgetOverride: (2, 0.002))
        XCTAssertEqual(result.processedCount, 1)
        XCTAssertEqual(work.refreshAttempts, 1)
        XCTAssertEqual(work.processed, [0])
        XCTAssertTrue(driver.isRunning)

        work.canRefresh = true
        driver.advance()
        XCTAssertEqual(work.processed, [0, 1])
        XCTAssertEqual(work.refreshAttempts, 2)
        XCTAssertFalse(driver.isRunning)
    }
}
