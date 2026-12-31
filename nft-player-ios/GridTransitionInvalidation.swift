import Foundation
import PlayerPlayback

typealias GridDetailKey = PlayerBrowserGridDetailKey<ObjectIdentifier>
typealias GridTransitionScope = PlayerBrowserGridTransitionScope<ObjectIdentifier>

extension GridMaterializationScheduler {
    func invalidate(
        _ scope: GridTransitionScope,
        in session: GridRenderSession,
        removePendingDetails: Bool = true,
        beforeCancellation: () -> Void = {}
    ) {
        guard !scope.isEmpty else { return }
        let loads = session.sourceRepresentations.detachImageWork(in: scope)
        queue.removeTransitionWork(
            sessionID: session.id,
            planeID: session.plane?.id,
            contentGeneration: session.generations.content,
            details: removePendingDetails ? scope : nil,
            loads: loads.lazy.map { (id: $0.id, loadID: $0.load.id) }
        )
        // Cancellation can reenter the renderer. Retire the entire batch first.
        beforeCancellation()
        for entry in loads { entry.load.cancellation() }
    }

    func removePromotion(for id: ObjectIdentifier, item: Int, in session: GridRenderSession) {
        queue.removePromotion(
            sessionID: session.id, contentGeneration: session.generations.content,
            representationID: id, tokenIndex: item
        )
    }

    func cancelImage(for id: ObjectIdentifier, in session: GridRenderSession) {
        let store = session.sourceRepresentations
        guard store.transitionImageLoads[id] != nil || store.transitionImageSourcesWaiters[id] != nil else { return }
        invalidate(.representations([id]), in: session, removePendingDetails: false)
    }

    @discardableResult
    func advancePlan(_ plane: PlayerBrowserGridPlaneCoverage.Plane, in session: GridRenderSession) -> UInt {
        let generation = session.generations.advance(plane)
        queue.removePlan(sessionID: session.id, plane: plane)
        return generation
    }

    func invalidateManagedCellPlans(in session: GridRenderSession) {
        guard let invalidation = session.refresh.invalidateManagedCells(
            hasPlane: session.plane != nil, hasPhantomPlan: session.currentPhantomPlan != nil
        ) else { return }
        session.sourceOverscanCoverage.resetPriority()
        session.resetViewportCoverage()
        switch invalidation {
        case let .source(schedule):
            advancePlan(.source, in: session)
            if schedule { startIfNeeded() }
        case .destination:
            session.phantomCoverage.resetPriority()
            startIfNeeded()
        }
    }

    func invalidateSourceCoverage(in session: GridRenderSession) {
        guard session.plane != nil else { return }
        session.refresh.sourceCoverage = true
        startIfNeeded()
    }
}
