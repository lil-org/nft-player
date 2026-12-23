import Foundation
import PlayerPlayback

struct GridDetailKey: Hashable {
    let representationID: ObjectIdentifier
    let sourceItem: Int
}

enum GridTransitionScope {
    case all
    case sourceItems(Set<Int>)
    case representations(Set<ObjectIdentifier>)
    case details(Set<GridDetailKey>)

    var isEmpty: Bool {
        switch self {
        case .all: false
        case let .sourceItems(items): items.isEmpty
        case let .representations(ids): ids.isEmpty
        case let .details(keys): keys.isEmpty
        }
    }

    func contains(_ id: ObjectIdentifier, sourceItem: Int) -> Bool {
        switch self {
        case .all: true
        case let .sourceItems(items): items.contains(sourceItem)
        case let .representations(ids): ids.contains(id)
        case let .details(keys): keys.contains(GridDetailKey(representationID: id, sourceItem: sourceItem))
        }
    }
}

private extension GridSourceRepresentationStore {
    func detachImageWork(in scope: GridTransitionScope) -> [(id: ObjectIdentifier, load: GridRenderTransitionImageLoad)] {
        var loads = [(ObjectIdentifier, GridRenderTransitionImageLoad)]()
        func detach(_ id: ObjectIdentifier) {
            guard let work = records[id]?.imageWork else { return }
            switch work {
            case .idle:
                break
            case let .waitingForSources(waiter):
                if scope.contains(id, sourceItem: waiter.sourceItem) {
                    clearImageSourcesWaiter(for: id)
                }
            case let .loading(load):
                if scope.contains(id, sourceItem: load.request.sourceItem) {
                    takeImageLoad(for: id)
                    loads.append((id, load))
                }
            }
        }

        switch scope {
        case let .details(keys):
            for key in keys { detach(key.representationID) }
        case let .representations(ids):
            for id in ids { detach(id) }
        case .all, .sourceItems:
            let ids = Array(transitionImageSourcesWaiters.keys) + transitionImageLoads.keys
            for id in ids { detach(id) }
        }
        return loads
    }
}

extension GridMaterializationScheduler {
    func invalidate(
        _ scope: GridTransitionScope,
        in session: GridRenderSession,
        removePendingDetails: Bool = true
    ) {
        guard !scope.isEmpty else { return }
        let loads = session.sourceRepresentations.detachImageWork(in: scope)
        queue.removeTransitionWork(
            sessionID: session.id,
            planeID: session.plane?.id,
            contentGeneration: session.transitionContentGeneration,
            details: removePendingDetails ? scope : nil,
            loads: loads
        )
        // Cancellation can reenter the renderer. Retire the entire batch first.
        for entry in loads { entry.load.cancellation() }
    }

    func removePromotion(for id: ObjectIdentifier, item: Int, in session: GridRenderSession) {
        queue.removePromotion(
            sessionID: session.id, contentGeneration: session.transitionContentGeneration,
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
        switch plane {
        case .source: session.sourcePlaneCellPlanGeneration &+= 1
        case .destination: session.destinationPlaneCellPlanGeneration &+= 1
        }
        queue.removeAll { job in
            guard job.sessionID == session.id else { return false }
            switch (plane, job.kind) {
            case (.source, .source), (.destination, .destination): return true
            default: return false
            }
        }
        return plane == .source ? session.sourcePlaneCellPlanGeneration : session.destinationPlaneCellPlanGeneration
    }

    func invalidateManagedCellPlans(in session: GridRenderSession) {
        guard !session.managedCellPlanRefreshIsPending else { return }
        session.managedCellPlanRefreshIsPending = true
        session.sourceOverscanCoverage.resetPriority()
        if session.plane == nil {
            advancePlan(.source, in: session)
            if session.currentPhantomPlan != nil { startIfNeeded() }
        } else {
            session.phantomCoverage.resetPriority()
            session.destinationPlanRefreshIsDirty = true
            startIfNeeded()
        }
        session.resetViewportCoverage()
    }

    func invalidateSourceCoverage(in session: GridRenderSession) {
        guard session.plane != nil else { return }
        session.sourceCoverageRefreshIsDirty = true
        startIfNeeded()
    }
}
