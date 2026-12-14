import Foundation
import os

private let gridMaterializerSignposter = OSSignposter(
    subsystem: Bundle.main.bundleIdentifier ?? "org.lil.nft-player",
    category: "GridMaterializer"
)

@MainActor
protocol GridMaterializationWork: AnyObject {
    var activeSession: GridRenderSession? { get }
    func processMaterialization(_ job: GridMaterializer.MaterializationJob)
    func paintDeferredClassification(
        _ representationID: ObjectIdentifier,
        session: GridRenderSession
    ) -> Bool
    func flushDeferredSourceCoverage(session: GridRenderSession)
    func flushDeferredRenderRefresh() -> Bool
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

    typealias Budget = (jobs: Int, time: TimeInterval)

    private enum Step {
        case queuedJob
        case sourceCoverage
        case classification(ObjectIdentifier)
        case renderRefresh
    }

    private static let defaultBudget: Budget = (8, 0.002)
    private static let fastFrameBudget: Budget = (4, 0.001)
    private static let minimumSourceBatchCapacity = 4

    private let clock: () -> TimeInterval
    private let frameDriver: any GridTransitionFrameDriving
    weak var work: (any GridMaterializationWork)?
    var queue = GridMaterializer.MaterializationQueue()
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
        priority: GridMaterializer.MaterializationPriority,
        kind: GridMaterializer.MaterializationKind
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
           frame.targetTimestamp - clock() >= frame.adaptiveDuration / 2,
           let session = work?.activeSession {
            work?.commitPhantomShapeExclusionMask(session: session)
        }
        let budget = frame.adaptiveDuration <= 1.0 / 90
            ? Self.fastFrameBudget
            : Self.defaultBudget
        let remainingTime = max(frame.targetTimestamp - clock(), 0)
        let result = drain(
            budgetOverride: (budget.jobs, min(budget.time, remainingTime)),
            commitsPhantomMask: false
        )
#if DEBUG
        externalFrameDrainCount += 1
        if clock() > frame.targetTimestamp {
            externalFrameDeadlineMissCount += 1
        }
#endif
        return result
    }

    private func consumeBudget(frameDuration: TimeInterval?) -> Budget {
        guard let session = work?.activeSession,
              session.pendingGestureMaterializationBurst else {
            return Self.defaultBudget
        }
        session.pendingGestureMaterializationBurst = false
        guard session.plane != nil else { return Self.defaultBudget }
        let duration = frameDuration.flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        } ?? GridTransitionFrame.maximumDuration
        return (32, min(0.004, duration * 0.24))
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
        let budget = budgetOverride ?? requestedBudget
        var processedCount = 0
        var canBatchDirtySource = false
        drainLoop: while processedCount < budget.jobs, clock() - start < budget.time,
              let work, let session = work.activeSession,
              let step = nextStep(
                  session: session,
                  remainingCount: budget.jobs - processedCount,
                  canBatchDirtySource: canBatchDirtySource
              ) {
            switch step {
            case .queuedJob:
                let job = queue.removeFirst()
                work.processMaterialization(job)
                switch job.kind {
                case .detail, .source, .transitionImageCompletion:
                    canBatchDirtySource = true
                case .destination, .promotion:
                    canBatchDirtySource = false
                }
            case .sourceCoverage:
                work.flushDeferredSourceCoverage(session: session)
                canBatchDirtySource = false
            case let .classification(id):
                guard work.paintDeferredClassification(id, session: session) else { break drainLoop }
                canBatchDirtySource = false
            case .renderRefresh:
                guard work.flushDeferredRenderRefresh() else { break drainLoop }
            }
            processedCount += 1
        }
        if processedCount > 0, let session = work?.activeSession {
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
            processedCount: processedCount,
            elapsed: elapsed,
            stoppedForTimeLimit: pending && elapsed >= budget.time
        )
    }

    private func nextStep(
        session: GridRenderSession,
        remainingCount: Int,
        canBatchDirtySource: Bool
    ) -> Step? {
        let job = queue.first
        if session.sourceCoverageRefreshIsDirty {
            if canBatchDirtySource, let job,
               canBatchSourceCoverageRefresh(with: job, remainingCount: remainingCount) {
                return .queuedJob
            }
            return .sourceCoverage
        }
        let classification = session.nextDeferredClassificationRepresentationID
        if let classification,
           session.deferredClassificationIsVisible(classification),
           job?.priority != .visibleRepresentation {
            return .classification(classification)
        }
        let needsRefresh = session.hasNonClassificationDeferredRenderRefresh
        if needsRefresh && (job == nil || remainingCount == 1) {
            return .renderRefresh
        }
        guard let job else { return classification.map(Step.classification) }
        if case .source = job.kind, remainingCount < Self.minimumSourceBatchCapacity {
            if let classification { return .classification(classification) }
            return needsRefresh ? .renderRefresh : nil
        }
        return .queuedJob
    }

    private func canBatchSourceCoverageRefresh(
        with job: GridMaterializer.MaterializationJob,
        remainingCount: Int
    ) -> Bool {
        switch job.kind {
        case .detail, .transitionImageCompletion:
            return remainingCount >= 2
        case .source:
            return remainingCount >= Self.minimumSourceBatchCapacity
        case .destination, .promotion:
            return false
        }
    }
}

private extension GridRenderSession {
    var hasDeferredRenderRefresh: Bool {
        !sourceRepresentations.deferredClassificationPaintRepresentationIDs.isEmpty
            || hasNonClassificationDeferredRenderRefresh
            || (!defersPhantomShapeMaskCommits && phantomShapeMaskIsDirty)
    }

    var hasNonClassificationDeferredRenderRefresh: Bool {
        sourceCoverageRefreshIsDirty
            || destinationPlanRefreshIsDirty
            || phantomShapeRefreshIsDirty
            || (plane == nil && managedCellPlanRefreshIsPending && currentPhantomPlan != nil)
    }

    var nextDeferredClassificationRepresentationID: ObjectIdentifier? {
        sourceRepresentations.deferredClassificationPaintRepresentationIDs.min { lhs, rhs in
            let lhsItem = sourceRepresentations.records[lhs]?.itemIndex ?? Int.max
            let rhsItem = sourceRepresentations.records[rhs]?.itemIndex ?? Int.max
            return sourceItemPrecedes(lhsItem, rhsItem)
        }
    }

    func deferredClassificationIsVisible(_ representationID: ObjectIdentifier) -> Bool {
        guard let itemIndex = sourceRepresentations.records[representationID]?.itemIndex else {
            return false
        }
        return viewportSelectedSourceItems.contains(itemIndex)
    }
}
