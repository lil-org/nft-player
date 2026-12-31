import XCTest
@testable import PlayerPlayback

final class PlayerBrowserGridSchedulerTests: XCTestCase {
    private typealias Scheduler = PlayerBrowserGridScheduler
    private typealias Step = Scheduler.Step<Int>
    private typealias Work = PlayerBrowserGridWork

    private func next(
        _ scheduler: Scheduler,
        job: Work.Kind? = nil,
        priority: Work.Priority = .deferred,
        refresh: Scheduler.Refresh.Kind? = nil,
        deferred: Set<Int> = [],
        visible: [Int] = []
    ) -> Step? {
        scheduler.nextStep(
            job: job.map { Work(kind: $0, priority: priority) },
            refresh: refresh,
            deferred: deferred,
            selection: PlayerBrowserGridDetailSelection(visible: visible, anchor: 0),
            order: { ($0, 0) }
        )
    }

    func testRefreshOrderKeepsTheSourcePlanIndependentOfTheDestinationPlane() {
        var refresh = Scheduler.Refresh()
        XCTAssertTrue(refresh.isEmpty)
        refresh.managedCells = true
        XCTAssertFalse(refresh.isEmpty)
        XCTAssertNil(refresh.next(hasPlane: false, hasPhantomPlan: false))
        XCTAssertNil(refresh.next(hasPlane: true, hasPhantomPlan: true))
        refresh.phantomShape = true
        refresh.destinationPlan = true
        refresh.sourceCoverage = true
        XCTAssertEqual(refresh.next(hasPlane: false, hasPhantomPlan: true), .sourcePlan)
        XCTAssertEqual(refresh.next(hasPlane: true, hasPhantomPlan: true), .sourceCoverage)
        refresh.sourceCoverage = false
        XCTAssertEqual(refresh.next(hasPlane: true, hasPhantomPlan: true), .destinationPlan)
        refresh.destinationPlan = false
        XCTAssertEqual(refresh.next(hasPlane: true, hasPhantomPlan: true), .phantomShape)
    }

    func testDirtyCoverageFlushesBeforeTheFirstJobOfEveryDrain() {
        var scheduler = Scheduler()
        let detail = Step.queuedJob(.detail)
        XCTAssertEqual(next(scheduler, job: .detail), detail)
        scheduler.didComplete(detail)
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .sourceCoverage), detail)
        XCTAssertFalse(scheduler.canRun(elapsed: 0.002))

        scheduler = Scheduler()
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .sourceCoverage), .refresh(.sourceCoverage))
        scheduler.didComplete(Step.refresh(.sourceCoverage))
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .sourceCoverage), .refresh(.sourceCoverage))
    }

    func testBatchingReservesCapacityForDependentWork() {
        for count in 1...4 {
            var scheduler = Scheduler(budget: (count + 1, 1))
            scheduler.didComplete(Step.queuedJob(.transitionImageCompletion))
            let coverage = Step.refresh(.sourceCoverage)
            for job in [Work.Kind.transitionImageCompletion, .detail] {
                XCTAssertEqual(next(scheduler, job: job, refresh: .sourceCoverage), count >= 2 ? .queuedJob(job) : coverage)
            }
            XCTAssertEqual(next(scheduler, job: .source, refresh: .sourceCoverage), count >= 4 ? .queuedJob(.source) : coverage)
            XCTAssertEqual(next(scheduler, job: .promotion, refresh: .sourceCoverage), coverage)
            XCTAssertEqual(next(scheduler, job: .destination, refresh: .sourceCoverage), coverage)
        }
    }

    func testSourceCanBatchWhilePresentationWorkBreaksTheBatch() {
        var scheduler = Scheduler()
        scheduler.didComplete(Step.queuedJob(.source))
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .sourceCoverage), .queuedJob(.detail))
        scheduler.didComplete(Step.queuedJob(.promotion))
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .sourceCoverage), .refresh(.sourceCoverage))
        scheduler.didComplete(Step.queuedJob(.detail))
        scheduler.didComplete(Step.classification(4))
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .sourceCoverage), .refresh(.sourceCoverage))
    }

    func testClassificationPrioritizesVisibleCellsThenLowerIndices() {
        let scheduler = Scheduler()
        let deferred: Set<Int> = [9, 7, 1]
        XCTAssertEqual(next(scheduler, job: .promotion, deferred: deferred, visible: [9, 7]), .classification(7))
        XCTAssertEqual(next(scheduler, job: .detail, deferred: deferred), .queuedJob(.detail))
        XCTAssertEqual(next(scheduler, refresh: .destinationPlan, deferred: deferred), .refresh(.destinationPlan))
        XCTAssertEqual(next(scheduler, deferred: deferred), .classification(1))
        XCTAssertNil(next(scheduler))
    }

    func testDuplicateViewsForTheSameItemUseRegistrationOrder() {
        let next = Scheduler().nextStep(
            job: nil, refresh: nil, deferred: Set([2, 7, 4]), selection: nil,
            order: { (item: 5, registration: $0 == 7 ? 1 : 2) }
        )
        XCTAssertEqual(next, .classification(7))
    }

    func testPriorityWorkSkipsDeferredCellLookups() {
        for refresh: Scheduler.Refresh.Kind? in [.sourceCoverage, nil] {
            let result = Scheduler().nextStep(
                job: Work(kind: .detail, priority: .visibleRepresentation),
                refresh: refresh, deferred: [1, 2, 3], selection: nil
            ) { _ in
                XCTFail("A visible job or dirty coverage always takes priority")
                return nil
            }
            XCTAssertEqual(result, refresh.map(Step.refresh) ?? .queuedJob(.detail))
        }
    }

    func testShortDrainDefersSourceWorkAndProtectsTheLastRefreshSlot() {
        var scheduler = Scheduler(budget: (3, 1))
        XCTAssertNil(next(scheduler, job: .source))
        XCTAssertEqual(next(scheduler, job: .source, refresh: .phantomShape), .refresh(.phantomShape))
        let classification = Step.classification(7)
        XCTAssertEqual(next(scheduler, job: .source, refresh: .phantomShape, deferred: [7]), classification)
        scheduler.didComplete(classification)
        let detail = Step.queuedJob(.detail)
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .phantomShape), detail)
        scheduler.didComplete(detail)
        let refresh = Step.refresh(.phantomShape)
        XCTAssertEqual(next(scheduler, job: .detail, refresh: .phantomShape), refresh)
        scheduler.didComplete(refresh)
        XCTAssertFalse(scheduler.canRun(elapsed: 0))
        XCTAssertNil(next(scheduler, job: .detail))
    }

    func testGestureBudgetScalesWithFrameDurationAndCapsSlowFrames() {
        for duration: TimeInterval? in [nil, 0, -1, Double.infinity, Double.nan, 1.0 / 30, 1.0 / 60] {
            let budget = Scheduler.gestureBudget(frameDuration: duration)
            XCTAssertEqual(budget.jobs, 32)
            XCTAssertEqual(budget.time, 0.004, accuracy: 1e-9)
        }
        let fast = Scheduler.gestureBudget(frameDuration: 1.0 / 120)
        XCTAssertEqual(fast.jobs, 32)
        XCTAssertEqual(fast.time, 0.002, accuracy: 1e-9)
    }

    func testFramePreservesElapsedDurationButClampsTheAdaptiveBudget() {
        for rate in [30.0, 60, 90, 120, 240] {
            let frame = Scheduler.Frame(timestamp: 10, targetTimestamp: 10 + 1 / rate)
            XCTAssertEqual(frame.duration, 1 / rate, accuracy: 1e-9)
            XCTAssertEqual(frame.adaptiveDuration, 1 / min(120, max(60, rate)), accuracy: 1e-9)
        }
    }

    func testTransitionBudgetRespectsRefreshRateAndRemainingTime() {
        for rate in [60.0, 89, 90, 120] {
            let duration = 1 / rate
            let frame = Scheduler.Frame(timestamp: 0, targetTimestamp: duration)
            let full = frame.budget(at: 0)
            XCTAssertEqual(full.jobs, rate < 90 ? 8 : 4)
            XCTAssertEqual(full.time, rate < 90 ? 0.002 : 0.001)
            XCTAssertTrue(frame.canCommitMask(at: duration / 2))
            XCTAssertFalse(frame.canCommitMask(at: (duration / 2).nextUp))
            XCTAssertEqual(frame.budget(at: duration - 0.000_5).time, 0.000_5, accuracy: 1e-9)
            XCTAssertFalse(Scheduler(budget: frame.budget(at: duration + 1)).canRun(elapsed: 0))
        }
    }
}
