// ∅ 2026 lil org

import Foundation

public nonisolated struct PlayerBrowserGridSourceRepresentation<ID: Hashable>: Hashable {
    let id: ID
    let sourceItem: Int

    public init(id: ID, sourceItem: Int) {
        self.id = id
        self.sourceItem = sourceItem
    }
}

public nonisolated struct PlayerBrowserGridSourceCoveragePlan<ID: Hashable>: Equatable {
    public let readyDestinationByRepresentation: [ID: Int]
    public let fallbackRepresentationIDs: Set<ID>
    public let coveredDestinationItems: Set<Int>

    public static var empty: Self {
        Self(
            representations: [],
            destinationBySource: [:],
            preparedRepresentationIDs: []
        )
    }

    public init(
        representations: some Sequence<PlayerBrowserGridSourceRepresentation<ID>>,
        destinationBySource: [Int: Int],
        preparedRepresentationIDs: Set<ID>,
        lockedFallbackIDs: Set<ID> = []
    ) {
        var readyDestinationByRepresentation = [ID: Int]()
        var fallbackRepresentationIDs = Set<ID>()
        var coveredDestinationItems = Set<Int>()

        for representation in representations {
            let id = representation.id
            guard preparedRepresentationIDs.contains(id), !lockedFallbackIDs.contains(id),
                  let destinationItem = destinationBySource[representation.sourceItem] else {
                if readyDestinationByRepresentation[id] == nil { fallbackRepresentationIDs.insert(id) }
                continue
            }
            readyDestinationByRepresentation[id] = destinationItem
            fallbackRepresentationIDs.remove(id)
            coveredDestinationItems.insert(destinationItem)
        }

        self.readyDestinationByRepresentation = readyDestinationByRepresentation
        self.fallbackRepresentationIDs = fallbackRepresentationIDs
        self.coveredDestinationItems = coveredDestinationItems
    }
}

extension PlayerBrowserGridSourceRepresentation: Sendable where ID: Sendable {}

extension PlayerBrowserGridSourceCoveragePlan: Sendable where ID: Sendable {}

public extension PlayerBrowserGridSourceCoveragePlan {
    struct Update {
        public enum Replan: Sendable {
            case beforePaint, afterPaint, deferred
        }

        public let lock: Set<ID>
        public let recycle: [Int]
        public let replan: Replan
    }

    func update(
        replacing previous: Self, locked: Set<ID>, installedPhantoms: some Sequence<Int>,
        fading: Bool, draining: Bool, hasDestinationPlan: Bool
    ) -> Update {
        let lock = fading ? fallbackRepresentationIDs.subtracting(locked) : []
        let recycle = coveredDestinationItems.isEmpty ? [] : installedPhantoms.filter(coveredDestinationItems.contains)
        let replan: Update.Replan
        if fading && !previous.coveredDestinationItems.isSubset(of: coveredDestinationItems) {
            replan = .beforePaint
        } else if draining || hasDestinationPlan {
            // Advancing the destination generation mid-drain discards the queued placeholders.
            replan = .deferred
        } else {
            replan = .afterPaint
        }
        return Update(lock: lock, recycle: recycle, replan: replan)
    }

    enum ImageAction: Equatable, Sendable {
        case ignore
        case restoreBase
        case lockFallback(restoreBase: Bool)
        case prepare
        case upgrade
    }

    func imageAction(
        for id: ID, destination: Int, hasImage: Bool, hasCarryover: Bool,
        fading: Bool, locked: Bool, prepared: Bool
    ) -> ImageAction {
        guard hasImage else { return .restoreBase }
        guard !hasCarryover else { return .lockFallback(restoreBase: false) }
        guard fading else { return locked ? .ignore : .prepare }
        guard !locked, prepared, readyDestinationByRepresentation[id] == destination else {
            return .lockFallback(restoreBase: true)
        }
        return .upgrade
    }
}

public nonisolated enum PlayerBrowserGridSourceRole: Sendable {
    case awaitingClassification
    case marginCoverage
    case destinationTransition
    case sourceFallback

    public func contentAlpha(
        incoming: CGFloat, holdsPendingBase: @autoclosure () -> Bool, hasCarryover: @autoclosure () -> Bool
    ) -> CGFloat? {
        switch self {
        case .destinationTransition: return incoming
        case .marginCoverage: return holdsPendingBase() ? 1 : 0
        case .awaitingClassification: return holdsPendingBase() ? 1 : nil
        case .sourceFallback:
            if holdsPendingBase() { return 1 }
            return hasCarryover() ? nil : 0
        }
    }
}
