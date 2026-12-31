import Foundation

public nonisolated struct PlayerBrowserGridScheduler: Sendable {
    public struct Refresh: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case sourcePlan, sourceCoverage, destinationPlan, phantomShape
        }

        public var sourceCoverage = false
        public var destinationPlan = false
        public var phantomShape = false
        public var managedCells = false

        public init() {}

        public var isEmpty: Bool {
            !sourceCoverage && !destinationPlan && !phantomShape && !managedCells
        }

        public func next(hasPlane: Bool, hasPhantomPlan: Bool) -> Kind? {
            if !hasPlane && hasPhantomPlan && managedCells { return .sourcePlan }
            if hasPlane && sourceCoverage { return .sourceCoverage }
            if hasPlane && destinationPlan { return .destinationPlan }
            return phantomShape ? .phantomShape : nil
        }
    }

    public enum Step<ID: Hashable>: Equatable {
        case queuedJob(PlayerBrowserGridWork.Kind)
        case refresh(Refresh.Kind)
        case classification(ID)
    }

    public typealias Budget = (jobs: Int, time: TimeInterval)

    public static let defaultBudget: Budget = (8, 0.002)
    private static let fastFrameBudget: Budget = (4, 0.001)
    private static let minimumSourceBatchCapacity = 4

    public struct Frame: Equatable, Sendable {
        public static let minimumDuration: TimeInterval = 1.0 / 120
        public static let maximumDuration: TimeInterval = 1.0 / 60

        public let timestamp: TimeInterval
        public let targetTimestamp: TimeInterval
        public let duration: TimeInterval

        public init(timestamp: TimeInterval, targetTimestamp: TimeInterval) {
            self.timestamp = timestamp
            self.targetTimestamp = targetTimestamp
            duration = max(targetTimestamp - timestamp, 0)
        }

        public var adaptiveDuration: TimeInterval {
            min(max(duration, Self.minimumDuration), Self.maximumDuration)
        }

        public func canCommitMask(at time: TimeInterval) -> Bool {
            targetTimestamp - time >= adaptiveDuration / 2
        }

        public func budget(at time: TimeInterval) -> Budget {
            let limit = adaptiveDuration <= 1.0 / 90 ? fastFrameBudget : defaultBudget
            return (limit.jobs, min(limit.time, max(targetTimestamp - time, 0)))
        }
    }

    public static func gestureBudget(frameDuration: TimeInterval?) -> Budget {
        guard let frameDuration, frameDuration.isFinite, frameDuration > 0 else { return (32, 0.004) }
        return (32, min(0.004, frameDuration * 0.24))
    }

    public let budget: Budget
    public private(set) var processedCount = 0
    private var canBatchSourceCoverage = false

    public init(budget: Budget = PlayerBrowserGridScheduler.defaultBudget) {
        self.budget = budget
    }

    public func canRun(elapsed: @autoclosure () -> TimeInterval) -> Bool {
        processedCount < budget.jobs && elapsed() < budget.time
    }

    public func nextStep<ID: Hashable>(
        job: PlayerBrowserGridWork?,
        refresh: Refresh.Kind?,
        deferred: Set<ID>,
        selection: @autoclosure () -> PlayerBrowserGridDetailSelection?,
        order: (ID) -> (item: Int, registration: UInt)?
    ) -> Step<ID>? {
        let remaining = budget.jobs - processedCount
        guard remaining > 0 else { return nil }
        if refresh == .sourceCoverage {
            if canBatchSourceCoverage, let job, let minimum = Self.batchCapacity(for: job.kind), remaining >= minimum {
                return .queuedJob(job.kind)
            }
            return .refresh(.sourceCoverage)
        }

        let needsMoreSpace = job?.kind == .source && remaining < Self.minimumSourceBatchCapacity
        var first: ID?
        if !deferred.isEmpty && (job?.priority != .visibleRepresentation || needsMoreSpace) {
            let selection = selection()
            var best = (item: Int.max, registration: UInt.max)
            for id in deferred {
                let candidate = order(id) ?? (item: Int.max, registration: UInt.max)
                let precedes = candidate.item == best.item
                    ? candidate.registration < best.registration
                    : (selection?.sourceItemPrecedes(candidate.item, best.item) ?? (candidate.item < best.item))
                if first == nil || precedes {
                    first = id
                    best = candidate
                }
            }
            if let first, job?.priority != .visibleRepresentation, selection?.viewport.contains(best.item) == true {
                return .classification(first)
            }
        }

        if let refresh, job == nil || remaining == 1 { return .refresh(refresh) }
        if let job, !needsMoreSpace { return .queuedJob(job.kind) }
        if let first { return .classification(first) }
        return refresh.map { .refresh($0) }
    }

    public mutating func didComplete<ID: Hashable>(_ step: Step<ID>) {
        processedCount += 1
        switch step {
        case let .queuedJob(kind): canBatchSourceCoverage = Self.batchCapacity(for: kind) != nil
        case .refresh(.sourceCoverage), .classification: canBatchSourceCoverage = false
        case .refresh: break
        }
    }

    private static func batchCapacity(for kind: PlayerBrowserGridWork.Kind) -> Int? {
        switch kind {
        case .detail, .transitionImageCompletion: 2
        case .source: minimumSourceBatchCapacity
        case .destination, .promotion: nil
        }
    }
}
