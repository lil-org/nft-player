import XCTest
@testable import PlayerPlayback

final class PlayerBrowserGridMaterializationTests: XCTestCase {
    private typealias Coverage = PlayerBrowserGridSourceCoveragePlan<Int>
    private typealias Frame = PlayerBrowserGridRenderFrame
    private let plane = UUID()

    private func coverage(_ prepared: Set<Int>, locked: Set<Int> = []) -> Coverage {
        Coverage(
            representations: (0...2).map { .init(id: $0, sourceItem: $0) },
            destinationBySource: [0: 20, 1: 21, 2: 22],
            preparedRepresentationIDs: prepared,
            lockedFallbackIDs: locked
        )
    }

    func testReplanOrderWhenSourceCoverageChanges() {
        for fading in [false, true] {
            for draining in [false, true] {
                for hasPlan in [false, true] {
                    let update = coverage([1], locked: [2]).update(
                        replacing: coverage([0, 1]), locked: [2], installedPhantoms: [20, 21, 22],
                        fading: fading, draining: draining, hasDestinationPlan: hasPlan
                    )
                    XCTAssertEqual(update.lock, fading ? [0] : [])
                    XCTAssertEqual(update.recycle, [21])
                    let normal: Coverage.Update.Replan = draining || hasPlan ? .deferred : .afterPaint
                    XCTAssertEqual(update.replan, fading ? .beforePaint : normal)
                }
            }
        }
    }

    func testGainingCoverageRetiresOnlyOverlappingPhantomsWithoutStarvingQueue() {
        let update = coverage([0, 2]).update(
            replacing: coverage([0]), locked: [], installedPhantoms: [21, 22],
            fading: true, draining: true, hasDestinationPlan: true
        )
        XCTAssertEqual(update.lock, [1])
        XCTAssertEqual(update.recycle, [22])
        XCTAssertEqual(update.replan, .deferred)
    }

    func testImageArrivalAcrossRevealAndReversal() {
        let plan = coverage([0, 1], locked: [1])
        func arrival(_ id: Int, fading: Bool, locked: Bool = false, carryover: Bool = false,
                     valid: Bool = true, prepared: Bool = true) -> Coverage.ImageAction {
            plan.imageAction(
                for: id, destination: id + 20, hasImage: valid, hasCarryover: carryover,
                fading: fading, locked: locked, prepared: prepared
            )
        }
        XCTAssertEqual(arrival(0, fading: true), .upgrade)
        XCTAssertEqual(arrival(0, fading: true, prepared: false), .lockFallback(restoreBase: true))
        XCTAssertEqual(arrival(1, fading: true, locked: true), .lockFallback(restoreBase: true))
        XCTAssertEqual(arrival(2, fading: true), .lockFallback(restoreBase: true))
        XCTAssertEqual(arrival(1, fading: false, locked: true), .ignore)
        XCTAssertEqual(arrival(1, fading: false, carryover: true), .lockFallback(restoreBase: false))
        XCTAssertEqual(arrival(1, fading: false), .prepare)
        XCTAssertEqual(arrival(0, fading: true, valid: false), .restoreBase)
    }

    func testRearmKeepsCarryoverAndTrackedMarginsAndDropsReleasedCorrections() {
        let reset = PlayerBrowserGridFallbackReset(
            locked: Set([1, 2, 3]), classified: [1, 2, 3, 4, 5],
            prepared: [1, 2, 5], trackingMargin: [3], policy: .dropUnpreparedGeometry,
            hasCarryover: { $0 == 1 }
        )
        XCTAssertEqual(reset.rearm, [2, 3])
        XCTAssertEqual(reset.dropGeometry, [2, 4])
        let reversal = PlayerBrowserGridFallbackReset(
            locked: Set([1]), classified: [1, 2], prepared: [], trackingMargin: [],
            policy: .keepGeometry, hasCarryover: { _ in false }
        )
        XCTAssertEqual(reversal.rearm, [1])
        XCTAssertTrue(reversal.dropGeometry.isEmpty)
    }

    func testReplanCoalescingAndGenerationInvalidation() throws {
        var refresh = PlayerBrowserGridScheduler.Refresh()
        var generations = PlayerBrowserGridPlanGenerations()
        let source = generations.advance(.source)
        XCTAssertEqual(refresh.invalidateManagedCells(hasPlane: false, hasPhantomPlan: true), .source(schedule: true))
        XCTAssertNil(refresh.invalidateManagedCells(hasPlane: false, hasPhantomPlan: true))
        refresh.installedPlan(.source, hasPlane: false)
        XCTAssertTrue(refresh.isEmpty)
        XCTAssertEqual(refresh.invalidateManagedCells(hasPlane: true, hasPhantomPlan: false), .destination)
        let destination = generations.advance(.destination)
        XCTAssertTrue(generations.accepts(.source, generation: source, content: 0))
        refresh.installedPlan(.destination, hasPlane: true)
        XCTAssertTrue(refresh.isEmpty)
        generations.invalidateContent()
        XCTAssertFalse(generations.accepts(.source, generation: source, content: 0))
        XCTAssertFalse(generations.accepts(.destination, generation: destination, content: 0))
    }

    private func frame(_ presentation: CGFloat, settle: CGFloat = 0, panDeltaY: CGFloat = 0) throws -> Frame {
        try XCTUnwrap(Frame(
            planeID: plane, scale: 0.8, panDeltaY: panDeltaY,
            settleProgress: settle, presentationProgress: presentation,
            displayScale: 2, sourceGeometryRevision: 0
        ))
    }

    func testFrameCoalescingRespectsSemanticBoundariesAndDirtyWork() throws {
        let zero = try frame(0)
        let tiny = try frame(0.00001)
        XCTAssertNotEqual(zero.revision, tiny.revision)
        XCTAssertNotEqual(zero.revision, try frame(0, settle: 0.00001).revision)
        XCTAssertEqual(zero.rearm, .dropUnpreparedGeometry)
        XCTAssertEqual(try frame(0.2, settle: 0.4).rearm, .keepGeometry)
        XCTAssertNil(try frame(0.20001).rearm)
        for boundary in [CGFloat(0.2), 0.25, 0.85] {
            XCTAssertNotEqual(try frame(boundary - 0.00001).revision, try frame(boundary + 0.00001).revision)
        }
        var refresh = PlayerBrowserGridScheduler.Refresh()
        XCTAssertFalse(try frame(0.00002).requiresUpdate(after: tiny.revision, refresh: refresh))
        refresh.managedCells = true
        XCTAssertTrue(tiny.requiresUpdate(after: tiny.revision, refresh: refresh))
    }

    func testMarginRetirementInvalidatesFramesIndependentlyOfTheFade() throws {
        let boundary = PlayerBrowserGridCrossfade.contentFadeEndSettleProgress
        let atBoundary = try frame(1, settle: boundary)
        let retiring = try frame(1, settle: boundary + 0.00001)
        XCTAssertTrue(retiring.requiresUpdate(after: atBoundary.revision, refresh: .init()))
        XCTAssertTrue(atBoundary.requiresUpdate(after: retiring.revision, refresh: .init()))
        XCTAssertEqual(try frame(1, settle: boundary - 0.00001).revision, atBoundary.revision)
        XCTAssertEqual(try frame(1, settle: boundary + 0.00002).revision, retiring.revision)
    }

    func testSubpixelPanInvalidatesTheFrameUntilThePositionRepeats() throws {
        let outside = try frame(1, settle: 0.5, panDeltaY: -19.99)
        let inside = try frame(1, settle: 0.5, panDeltaY: -20.01)
        XCTAssertTrue(inside.requiresUpdate(after: outside.revision, refresh: .init()))
        XCTAssertTrue(outside.requiresUpdate(after: inside.revision, refresh: .init()))
        XCTAssertFalse(inside.requiresUpdate(after: inside.revision, refresh: .init()))
    }

    func testUnsafeFrameInputsAreRejectedBeforeQuantization() {
        for invalid in [CGFloat.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude] {
            XCTAssertFalse(Frame.accepts(scale: invalid, panDeltaY: 0))
            XCTAssertFalse(Frame.accepts(scale: 1, panDeltaY: invalid))
            XCTAssertNil(Frame(planeID: plane, scale: 1, panDeltaY: invalid, settleProgress: 0,
                               presentationProgress: 0, displayScale: 2, sourceGeometryRevision: 0))
        }
        XCTAssertFalse(Frame.accepts(scale: 0, panDeltaY: 0))
        XCTAssertFalse(Frame.accepts(scale: -1, panDeltaY: 0))
    }

    func testSupersededFadeCannotFinishNewAnimationOrInterruptTwice() throws {
        var fade = PlayerBrowserGridContentFade()
        let reveal = try XCTUnwrap(fade.change(to: 1, animated: false))
        XCTAssertTrue(reveal.startsReveal)
        XCTAssertEqual(fade.alpha, 0)
        XCTAssertEqual(fade.target, 1)
        XCTAssertNil(fade.commit(reveal))
        let old = try XCTUnwrap(fade.change(to: 0, animated: true))
        let first = try XCTUnwrap(fade.commit(old))
        fade.reset()
        XCTAssertNil(fade.commit(reveal))
        let second = try XCTUnwrap(fade.commit(old))
        fade.finishAnimation(first)
        XCTAssertTrue(fade.needsCover)
        XCTAssertTrue(fade.stage(try frame(0.001)))
        let interrupt = try XCTUnwrap(fade.change(to: 0, animated: false))
        XCTAssertNil(fade.commit(interrupt))
        XCTAssertNil(fade.change(to: 0, animated: false))
        fade.finishAnimation(second)
        XCTAssertFalse(fade.needsCover)
    }
}
