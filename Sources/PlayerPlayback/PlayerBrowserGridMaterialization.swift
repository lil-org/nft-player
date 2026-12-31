import Foundation

public nonisolated struct PlayerBrowserGridPlanGenerations: Sendable {
    public typealias Plane = PlayerBrowserGridPlaneCoverage.Plane
    public private(set) var source: UInt = 0
    public private(set) var destination: UInt = 0
    public private(set) var content: UInt = 0

    public init() {}

    public mutating func advance(_ plane: Plane) -> UInt {
        switch plane {
        case .source:
            source &+= 1
            return source
        case .destination:
            destination &+= 1
            return destination
        }
    }

    public mutating func invalidateContent() {
        content &+= 1
        source &+= 1
        destination &+= 1
    }

    public func accepts(_ plane: Plane, generation: UInt, content: UInt) -> Bool {
        self.content == content && generation == (plane == .source ? source : destination)
    }
}

public extension PlayerBrowserGridScheduler.Refresh {
    enum Invalidation: Equatable, Sendable {
        case source(schedule: Bool)
        case destination
    }

    mutating func invalidateManagedCells(hasPlane: Bool, hasPhantomPlan: Bool) -> Invalidation? {
        guard !managedCells else { return nil }
        managedCells = true
        guard hasPlane else { return .source(schedule: hasPhantomPlan) }
        destinationPlan = true
        return .destination
    }

    mutating func installedPlan(_ plane: PlayerBrowserGridPlaneCoverage.Plane, hasPlane: Bool) {
        if plane == .destination {
            destinationPlan = false
            managedCells = false
        } else if !hasPlane {
            managedCells = false
        }
        phantomShape = false
    }
}

public nonisolated struct PlayerBrowserGridFallbackReset<ID: Hashable> {
    public let rearm: Set<ID>
    public let dropGeometry: Set<ID>

    public init(
        locked: Set<ID>, classified: Set<ID>, prepared: Set<ID>, trackingMargin: Set<ID>,
        policy: PlayerBrowserGridRenderFrame.Rearm, hasCarryover: (ID) -> Bool
    ) {
        let released = locked.filter { !hasCarryover($0) }
        rearm = released
        if policy == .dropUnpreparedGeometry {
            dropGeometry = classified.filter {
                !trackingMargin.contains($0) && (!prepared.contains($0) || released.contains($0))
            }
        } else {
            dropGeometry = []
        }
    }
}

extension PlayerBrowserGridFallbackReset: Sendable where ID: Sendable {}

public nonisolated struct PlayerBrowserGridForegroundChange<ID: Hashable> {
    public let added: Set<ID>
    public let removed: Set<ID>
    public let reprioritize: Set<ID>

    public init(previous: Set<ID>, eligible: Set<ID>, previousViewport: Set<ID>, viewport: Set<ID>) {
        added = eligible.subtracting(previous)
        removed = previous.subtracting(eligible)
        reprioritize = previousViewport.symmetricDifference(viewport)
    }
}

extension PlayerBrowserGridForegroundChange: Sendable where ID: Sendable {}

public extension PlayerBrowserGridWorkQueue.Job {
    func isCurrent(
        sessionID: UUID, planeID: UUID?, generations: PlayerBrowserGridPlanGenerations
    ) -> Bool {
        guard self.sessionID == sessionID else { return false }
        switch kind {
        case let .detail(plane, content, _, _):
            return plane == planeID && generations.content == content
        case let .source(plane, content, plan, _):
            return plane == planeID && generations.accepts(.source, generation: plan, content: content)
        case let .destination(plane, content, plan, _, _):
            return plane == planeID && generations.accepts(.destination, generation: plan, content: content)
        case let .promotion(content, _, _):
            return generations.content == content
        case let .transitionImageCompletion(result):
            return result.planeID == planeID && result.contentGeneration == generations.content
        }
    }
}
