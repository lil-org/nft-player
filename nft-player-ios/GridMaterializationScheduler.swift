import Foundation
import PlayerPlayback
import os

typealias GridMaterializationQueue = PlayerBrowserGridWorkQueue<GridTransitionImages.Completion>

private let gridMaterializerSignposter = OSSignposter(
    subsystem: Bundle.main.bundleIdentifier ?? "org.lil.nft-player",
    category: "GridMaterializer"
)

@MainActor
protocol GridMaterializationWork: AnyObject {
    var activeSession: GridRenderSession? { get }
    func processMaterialization(_ job: GridMaterializationQueue.Job)
    func paintDeferredClassification(
        _ representationID: ObjectIdentifier,
        session: GridRenderSession
    ) -> Bool
    func flushDeferredRenderRefresh(
        _ kind: PlayerBrowserGridScheduler.Refresh.Kind, session: GridRenderSession
    ) -> Bool
    func commitPhantomShapeExclusionMask(session: GridRenderSession)
    func refreshPhantomShapeExclusionMask(session: GridRenderSession)
}

@MainActor
final class GridMaterializationScheduler {
    struct DrainResult: Equatable {
        let processedCount: Int
        let elapsed: TimeInterval
        let stoppedForTimeLimit: Bool
    }

    typealias Budget = PlayerBrowserGridScheduler.Budget

    private let clock: () -> TimeInterval
    private let frameDriver: any GridTransitionFrameDriving
    weak var work: (any GridMaterializationWork)?
    var queue = GridMaterializationQueue()
    private(set) var isExternallyFrameDriven = false
    private(set) var isDraining = false

#if DEBUG
    private(set) var externalFrameDrainCount = 0
    private(set) var externalFrameDeadlineMissCount = 0
    private(set) var independentDisplayLinkStartCount = 0
#endif

    init(
        clock: @escaping () -> TimeInterval,
        frameDriver: any GridTransitionFrameDriving = GridTransitionDisplayLinkFrameDriver(mode: .materialization)
    ) {
        self.clock = clock
        self.frameDriver = frameDriver
    }

    isolated deinit {
        frameDriver.invalidate()
    }

    private var hasWork: Bool {
        !queue.isEmpty || work?.activeSession?.hasDeferredRenderRefresh == true
    }

    func requestGestureMaterializationBurst() {
        guard hasWork else { return }
        work?.activeSession?.pendingGestureMaterializationBurst = true
    }

    func enqueue(
        sessionID: UUID,
        priority: GridMaterializationQueue.Priority,
        kind: GridMaterializationQueue.Kind
    ) {
        if queue.enqueue(sessionID: sessionID, priority: priority, kind: kind) {
            startIfNeeded()
        }
    }

    func startIfNeeded() {
        guard !isExternallyFrameDriven, !frameDriver.isRunning, hasWork else { return }
#if DEBUG
        independentDisplayLinkStartCount += 1
#endif
        frameDriver.start { [weak self] frame in
            self?.drain(frameDuration: frame.duration)
        }
    }

    func cancel() {
        frameDriver.stop()
        queue.removeAll(keepingCapacity: false)
    }

    func setExternallyFrameDriven(
        _ isActive: Bool,
        commitsPendingPhantomMask: Bool = true
    ) {
        guard isExternallyFrameDriven != isActive else { return }
        isExternallyFrameDriven = isActive
        let session = work?.activeSession
        session?.defersPhantomShapeMaskCommits = isActive
        if isActive {
            session?.phantomShapeMaskIsDirty = true
            frameDriver.stop()
            return
        }
        if commitsPendingPhantomMask, let session {
            work?.commitPhantomShapeExclusionMask(session: session)
        }
        startIfNeeded()
    }

    func drainTransitionFrame(
        _ frame: GridTransitionFrame,
        commitsPendingPhantomMask: Bool = true
    ) -> DrainResult {
        if commitsPendingPhantomMask,
           frame.canCommitMask(at: clock()),
           let session = work?.activeSession {
            work?.commitPhantomShapeExclusionMask(session: session)
        }
        let result = drain(budgetOverride: frame.budget(at: clock()), commitsPhantomMask: false)
#if DEBUG
        externalFrameDrainCount += 1
        if clock() > frame.targetTimestamp {
            externalFrameDeadlineMissCount += 1
        }
#endif
        return result
    }

    private func consumeBudget(frameDuration: TimeInterval?) -> Budget {
        guard let session = work?.activeSession, session.pendingGestureMaterializationBurst else {
            return PlayerBrowserGridScheduler.defaultBudget
        }
        session.pendingGestureMaterializationBurst = false
        return session.plane == nil
            ? PlayerBrowserGridScheduler.defaultBudget
            : PlayerBrowserGridScheduler.gestureBudget(frameDuration: frameDuration)
    }

    @discardableResult
    func drain(
        budgetOverride: Budget? = nil,
        frameDuration: TimeInterval? = nil,
        commitsPhantomMask: Bool = true
    ) -> DrainResult {
        let signpost = gridMaterializerSignposter.beginInterval("MaterializerDrain")
        defer { gridMaterializerSignposter.endInterval("MaterializerDrain", signpost) }

        let start = clock()
        if commitsPhantomMask, let session = work?.activeSession,
           !session.defersPhantomShapeMaskCommits {
            work?.commitPhantomShapeExclusionMask(session: session)
        }
        isDraining = true
        defer { isDraining = false }
        let requestedBudget = consumeBudget(frameDuration: frameDuration)
        var schedule = PlayerBrowserGridScheduler(budget: budgetOverride ?? requestedBudget)
        drainLoop: while schedule.canRun(elapsed: clock() - start),
              let work, let session = work.activeSession,
              let step = schedule.nextStep(
                  job: queue.firstWork,
                  refresh: session.nextRefresh,
                  deferred: session.sourceRepresentations.deferredClassificationPaintRepresentationIDs,
                  selection: session.itemPlan?.selection,
                  order: { session.sourceRepresentations.records[$0]?.order }
              ) {
            switch step {
            case .queuedJob:
                work.processMaterialization(queue.removeFirst())
            case let .classification(id):
                guard work.paintDeferredClassification(id, session: session) else { break drainLoop }
            case let .refresh(kind):
                guard work.flushDeferredRenderRefresh(kind, session: session) else { break drainLoop }
            }
            schedule.didComplete(step)
        }
        if schedule.processedCount > 0, let session = work?.activeSession {
            if commitsPhantomMask {
                work?.refreshPhantomShapeExclusionMask(session: session)
            } else if session.defersPhantomShapeMaskCommits {
                session.phantomShapeMaskIsDirty = true
            }
        }
        let elapsed = max(clock() - start, 0)
        let pending = hasWork
        if !pending { frameDriver.stop() }
        return DrainResult(
            processedCount: schedule.processedCount,
            elapsed: elapsed,
            stoppedForTimeLimit: pending && elapsed >= schedule.budget.time
        )
    }
}

private extension GridRenderSession {
    var nextRefresh: PlayerBrowserGridScheduler.Refresh.Kind? {
        refresh.next(hasPlane: plane != nil, hasPhantomPlan: currentPhantomPlan != nil)
    }

    var hasDeferredRenderRefresh: Bool {
        !sourceRepresentations.deferredClassificationPaintRepresentationIDs.isEmpty
            || nextRefresh != nil
            || (!defersPhantomShapeMaskCommits && phantomShapeMaskIsDirty)
    }
}
