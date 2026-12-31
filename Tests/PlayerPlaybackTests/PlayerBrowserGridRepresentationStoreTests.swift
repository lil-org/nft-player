import PlayerPlayback
import XCTest

@MainActor
final class PlayerBrowserGridRepresentationStoreTests: XCTestCase {
    private final class Cell {}
    private typealias Store = PlayerBrowserGridRepresentationStore<Cell, Int>
    private let correction = PlayerBrowserGridCellFrameCorrection(
        centerDelta: CGPoint(x: 1, y: 0), sizeDelta: .zero, destinationVisibilityProgress: 0.5
    )

    func testOnlyTheOwnerOfAReadyDestinationCrossfades() {
        let store = Store()
        let cell = Cell()
        let id = ObjectIdentifier(cell)
        store.insert(cell, itemIndex: 1)
        store.markPrepared(id)
        XCTAssertEqual(store.role(for: id, coverage: .empty), .sourceFallback)
        store.setGeometry(.corrected(correction), for: id)
        XCTAssertEqual(store.role(for: id, coverage: .empty), .destinationTransition)
        let coverage = PlayerBrowserGridSourceCoveragePlan(
            representations: [.init(id: id, sourceItem: 1)], destinationBySource: [1: 2],
            preparedRepresentationIDs: store.preparedRepresentationIDs
        )
        store.dropGeometry(for: [id])
        let ready = store.role(for: id, coverage: coverage)
        XCTAssertEqual(ready.contentAlpha(incoming: 0.4, holdsPendingBase: false, hasCarryover: false), 0.4)
        store.lockFallback(id)
        let locked = store.role(for: id, coverage: coverage)
        XCTAssertEqual(locked, .sourceFallback)
        XCTAssertNil(locked.contentAlpha(incoming: 0.4, holdsPendingBase: false, hasCarryover: true))
        XCTAssertEqual(locked.contentAlpha(incoming: 0.4, holdsPendingBase: true, hasCarryover: true), 1)
        store.setGeometry(.marginHeld, for: id)
        let margin = store.role(for: id, coverage: coverage)
        XCTAssertEqual(margin, .marginCoverage)
        XCTAssertEqual(margin.contentAlpha(incoming: 0.4, holdsPendingBase: false, hasCarryover: true), 0)
    }

    func testReregisteringACellKeepsItsStateUntilRemoval() throws {
        let store = Store()
        let cell = Cell()
        let id = ObjectIdentifier(cell)
        XCTAssertTrue(store.insert(cell, itemIndex: 7))
        let revision = store.geometryRevision
        store.setDetailedSourceItem(7, for: id)
        store.markPrepared(id)
        store.setGeometry(.corrected(correction), for: id)
        store.deferClassificationPaint(for: id)
        store.replaceForegroundEligibility(eligible: [id], currentViewport: [id])
        store.installImageLoad(42, sourceItem: 7, for: id)
        XCTAssertFalse(store.insert(cell, itemIndex: 7))
        XCTAssertEqual(store.geometryRevision, revision)

        let retired = try XCTUnwrap(store.removeRecord(for: id))
        XCTAssertEqual(retired.imageWork.load, 42)
        XCTAssertEqual(retired.geometry.correction, correction)
        XCTAssertTrue(retired.isPrepared)
        XCTAssertEqual(retired.foregroundEligibility, .current)
        XCTAssertNotEqual(store.geometryRevision, revision)
        XCTAssertNil(store.removeRecord(for: id))
        XCTAssertFalse(store.lockFallback(id))
        XCTAssertFalse(store.markPrepared(id))

        store.insert(cell, itemIndex: 9)
        let next = try XCTUnwrap(store.records[id])
        XCTAssertEqual(next.itemIndex, 9)
        XCTAssertFalse(next.isPrepared)
        XCTAssertEqual(next.geometry, .none)
        XCTAssertTrue(store.preparedRepresentationIDs.isEmpty)
        XCTAssertTrue(store.lockedFallbackRepresentationIDs.isEmpty)
        XCTAssertTrue(store.detailedSourceCellItems.isEmpty)
        XCTAssertTrue(store.cellFrameCorrections.isEmpty)
        XCTAssertTrue(store.frameClassifiedRepresentationIDs.isEmpty)
        XCTAssertTrue(store.frameTrackedRepresentationIDs.isEmpty)
        XCTAssertTrue(store.deferredClassificationPaintRepresentationIDs.isEmpty)
        XCTAssertTrue(store.foregroundEligibleRepresentationIDs.isEmpty)
        XCTAssertTrue(store.currentViewportRepresentationIDs.isEmpty)
        XCTAssertTrue(store.transitionImageLoads.isEmpty)
    }

    func testFrameIndexesFollowEachGeometryAndMarginTransition() {
        let store = Store()
        let cell = Cell()
        let id = ObjectIdentifier(cell)
        store.insert(cell, itemIndex: 3)
        let original = store.geometryRevision
        let updated = PlayerBrowserGridCellFrameCorrection(
            centerDelta: .zero, sizeDelta: CGSize(width: 4, height: 4), destinationVisibilityProgress: 1
        )
        let states: [Store.Geometry] = [.none, .marginHeld, .corrected(correction), .corrected(updated)]
        for tracked in [false, true] {
            for start in states {
                for end in states {
                    store.setGeometry(start, for: id)
                    if tracked { store.trackUnpreparedMargin(id) }
                    store.setGeometry(end, for: id)
                    XCTAssertEqual(store.cellFrameCorrections[id]?.correction, end.correction)
                    XCTAssertEqual(store.marginCoverageRepresentationIDs.contains(id), end == .marginHeld)
                    XCTAssertEqual(store.frameClassifiedRepresentationIDs.contains(id), end != .none)
                    XCTAssertEqual(store.frameTrackedRepresentationIDs.contains(id), end != .none || tracked)
                    XCTAssertEqual(store.stopTrackingUnpreparedMargin(id), tracked)
                    XCTAssertEqual(store.frameTrackedRepresentationIDs.contains(id), end != .none)
                }
            }
        }
        XCTAssertEqual(store.geometryRevision, original)
        store.trackUnpreparedMargin(id)
        store.deferClassificationPaint(for: id)
        store.dropGeometry(for: [id])
        XCTAssertTrue(store.frameTrackedRepresentationIDs.isEmpty)
        XCTAssertTrue(store.deferredClassificationPaintRepresentationIDs.isEmpty)
        XCTAssertTrue(store.unpreparedMarginTrackingRepresentationIDs.isEmpty)
        XCTAssertTrue(store.cellFrameCorrections.isEmpty)
    }

    func testRearmingOneCopyPreservesTheOtherCopyAndMarginCoverage() throws {
        let store = Store()
        let first = Cell(), second = Cell()
        let a = ObjectIdentifier(first), b = ObjectIdentifier(second)
        for cell in [first, second] {
            let id = ObjectIdentifier(cell)
            store.insert(cell, itemIndex: 7)
            store.setDetailedSourceItem(7, for: id)
            XCTAssertTrue(store.markPrepared(id))
            XCTAssertFalse(store.markPrepared(id))
        }
        store.setGeometry(.marginHeld, for: a)
        store.replaceForegroundEligibility(eligible: [a, b], currentViewport: [a])
        XCTAssertTrue(store.lockFallback(a))
        XCTAssertFalse(store.lockFallback(a))
        XCTAssertEqual(store.foregroundEligibleRepresentationIDs, [b])
        XCTAssertTrue(store.currentViewportRepresentationIDs.isEmpty)
        store.rearm([a])
        XCTAssertTrue(store.lockedFallbackRepresentationIDs.isEmpty)
        XCTAssertEqual(store.preparedRepresentationIDs, [b])
        XCTAssertEqual(store.detailedSourceCellItems, [b: 7])
        XCTAssertEqual(store.marginCoverageRepresentationIDs, [a])
        XCTAssertEqual(store.frameTrackedRepresentationIDs, [a])
        XCTAssertTrue(store.trackUnpreparedMargin(a))
        XCTAssertTrue(store.markPrepared(a))
        XCTAssertTrue(store.unpreparedMarginTrackingRepresentationIDs.isEmpty)
        XCTAssertEqual(store.frameTrackedRepresentationIDs, [a])

        store.clearDetailPreparation(for: [a], sourceItems: [7], lockingFallback: true)
        XCTAssertEqual(store.lockedFallbackRepresentationIDs, [a])
        XCTAssertEqual(store.preparedRepresentationIDs, [b])
        XCTAssertTrue(store.detailedSourceCellItems.isEmpty)
        store.retainPreparedRepresentations { _ in false }
        XCTAssertTrue(store.preparedRepresentationIDs.isEmpty)
        XCTAssertFalse(try XCTUnwrap(store.records[b]).isPrepared)
    }

    func testForegroundChangesIgnoreRetiredRepresentations() throws {
        let store = Store()
        let first = Cell(), second = Cell(), third = Cell()
        let a = ObjectIdentifier(first), b = ObjectIdentifier(second), c = ObjectIdentifier(third)
        for (item, cell) in [first, second, third].enumerated() { store.insert(cell, itemIndex: item) }
        store.replaceForegroundEligibility(eligible: [a, b, c], currentViewport: [a])
        store.removeRecord(for: b)
        let change = store.replaceForegroundEligibility(eligible: [b, c], currentViewport: [b, c])
        XCTAssertEqual(change.removed, [a])
        XCTAssertTrue(change.added.isEmpty)
        XCTAssertEqual(change.reprioritize, [a, c])
        XCTAssertEqual(store.foregroundEligibleRepresentationIDs, [c])
        XCTAssertEqual(store.currentViewportRepresentationIDs, [c])
        XCTAssertEqual(try XCTUnwrap(store.records[a]).foregroundEligibility, .none)
        XCTAssertEqual(try XCTUnwrap(store.records[c]).foregroundEligibility, .current)
        store.replaceForegroundEligibility(eligible: [a, c], currentViewport: [])
        XCTAssertEqual(try XCTUnwrap(store.records[c]).foregroundEligibility, .terminal)
        store.clearForegroundEligibility()
        XCTAssertTrue(store.records.values.allSatisfy { $0.foregroundEligibility == .none })
        XCTAssertTrue(store.foregroundEligibleRepresentationIDs.isEmpty)
        XCTAssertTrue(store.currentViewportRepresentationIDs.isEmpty)
    }

    func testReusedCellRetainsItsNewLoadWhenOldItemIsInvalidated() {
        let store = Store()
        let cell = Cell(), waiting = Cell()
        let id = ObjectIdentifier(cell), other = ObjectIdentifier(waiting)
        store.insert(cell, itemIndex: 7)
        store.insert(waiting, itemIndex: 8)
        store.installImageLoad(42, sourceItem: 7, for: id)
        store.waitForImageSources(.init(sourceItem: 8, destinationItem: 11), for: other)
        let old = PlayerBrowserGridDetailKey(representationID: id, sourceItem: 7)
        XCTAssertEqual(store.detachImageWork(in: .details([old])).map(\.load), [42])
        store.removeRecord(for: id)
        store.insert(cell, itemIndex: 9)
        store.installImageLoad(99, sourceItem: 9, for: id)
        XCTAssertTrue(store.detachImageWork(in: .details([old])).isEmpty)
        XCTAssertTrue(store.detachImageWork(in: .sourceItems([8])).isEmpty)
        XCTAssertNil(store.transitionImageSourcesWaiters[other])
        XCTAssertEqual(store.detachImageWork(in: .all).map(\.load), [99])
        XCTAssertTrue(store.detachImageWork(in: .all).isEmpty)
    }

    func testUnpreparedCellDefersPaintingDuringSettleAndDropsUnmappedGeometry() {
        let store = Store()
        let cell = Cell()
        let id = ObjectIdentifier(cell)
        store.insert(cell, itemIndex: 2)
        func classify(_ destination: Int?, _ progress: CGFloat) -> Store.Classification {
            store.classifyUnprepared(id, destination: destination, draining: true, settleProgress: progress)
        }
        XCTAssertEqual(classify(7, 0.5), .deferPaint(changed: true))
        XCTAssertEqual(store.deferredClassificationPaintRepresentationIDs, [id])
        XCTAssertEqual(classify(7, 0.6), .deferPaint(changed: false))
        store.finishClassificationPaint(for: id)
        XCTAssertEqual(classify(7, 0), .paint(destination: 7, changed: false))
        XCTAssertEqual(classify(nil, 0), .drop)
        store.dropGeometry(for: [id])
        XCTAssertEqual(classify(nil, 0), .unchanged)
    }

    func testWaiterBecomesOneDetachableLoadAndResetRetiresEveryIndex() {
        let store = Store()
        let cell = Cell()
        let id = ObjectIdentifier(cell)
        store.insert(cell, itemIndex: 3)
        let waiter = PlayerBrowserGridImageSourcesWaiter(sourceItem: 3, destinationItem: 6)
        store.waitForImageSources(waiter, for: id)
        XCTAssertEqual(store.transitionImageSourcesWaiters[id], waiter)
        store.installImageLoad(42, sourceItem: 3, for: id)
        store.clearImageSourcesWaiter(for: id)
        XCTAssertTrue(store.transitionImageSourcesWaiters.isEmpty)
        XCTAssertEqual(store.transitionImageLoads[id], 42)
        XCTAssertEqual(store.takeImageLoad(for: id), 42)
        XCTAssertNil(store.takeImageLoad(for: id))
        XCTAssertTrue(store.transitionImageLoads.isEmpty)
        store.waitForImageSources(waiter, for: id)
        store.trackUnpreparedMargin(id)
        store.setGeometry(.marginHeld, for: id)
        store.lockFallback(id)
        let revision = store.geometryRevision
        store.removeAll()
        XCTAssertNotEqual(store.geometryRevision, revision)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertTrue(store.lockedFallbackRepresentationIDs.isEmpty)
        XCTAssertTrue(store.transitionImageSourcesWaiters.isEmpty)
        XCTAssertTrue(store.marginCoverageRepresentationIDs.isEmpty)
        XCTAssertTrue(store.unpreparedMarginTrackingRepresentationIDs.isEmpty)
        XCTAssertTrue(store.frameTrackedRepresentationIDs.isEmpty)
        let emptyRevision = store.geometryRevision
        store.removeAll()
        XCTAssertEqual(store.geometryRevision, emptyRevision)
    }
}
