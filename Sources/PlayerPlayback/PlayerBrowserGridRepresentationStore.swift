import Foundation

public nonisolated struct PlayerBrowserGridCellFrameCorrection: Equatable, Sendable {
    public let centerDelta: CGPoint
    public let sizeDelta: CGSize
    public let destinationVisibilityProgress: CGFloat

    public init(centerDelta: CGPoint, sizeDelta: CGSize, destinationVisibilityProgress: CGFloat) {
        self.centerDelta = centerDelta
        self.sizeDelta = sizeDelta
        self.destinationVisibilityProgress = destinationVisibilityProgress
    }
}

public nonisolated struct PlayerBrowserGridImageSourcesWaiter: Equatable, Sendable {
    public let sourceItem: Int
    public let destinationItem: Int

    public init(sourceItem: Int, destinationItem: Int) {
        self.sourceItem = sourceItem
        self.destinationItem = destinationItem
    }
}

@MainActor
public final class PlayerBrowserGridRepresentationStore<Cell: AnyObject, ImageLoad> {
    public enum Geometry: Equatable {
        case none
        case corrected(PlayerBrowserGridCellFrameCorrection)
        case marginHeld

        public var correction: PlayerBrowserGridCellFrameCorrection? {
            guard case let .corrected(correction) = self else { return nil }
            return correction
        }
    }

    public enum ForegroundEligibility: Equatable {
        case none, terminal, current
    }

    public enum ImageWork {
        case idle
        case waitingForSources(PlayerBrowserGridImageSourcesWaiter)
        case loading(ImageLoad)

        public var waiter: PlayerBrowserGridImageSourcesWaiter? {
            guard case let .waitingForSources(waiter) = self else { return nil }
            return waiter
        }

        public var load: ImageLoad? {
            guard case let .loading(load) = self else { return nil }
            return load
        }
    }

    public final class Record {
        public let cell: Cell
        public let order: (item: Int, registration: UInt)
        public var itemIndex: Int { order.item }
        public fileprivate(set) var detailedSourceItem: Int?
        public fileprivate(set) var isPrepared = false
        public fileprivate(set) var isFallbackLocked = false
        public fileprivate(set) var tracksUnpreparedMargin = false
        public fileprivate(set) var needsClassificationPaint = false
        public fileprivate(set) var geometry = Geometry.none
        public fileprivate(set) var foregroundEligibility = ForegroundEligibility.none
        public fileprivate(set) var imageWork = ImageWork.idle

        public var isFrameTracked: Bool {
            geometry != .none || tracksUnpreparedMargin
        }

        fileprivate init(cell: Cell, itemIndex: Int, registration: UInt) {
            self.cell = cell
            order = (itemIndex, registration)
        }
    }

    public private(set) var records = [ObjectIdentifier: Record]()
    public private(set) var geometryRevision: UInt = 0
    public private(set) var preparedRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var lockedFallbackRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var detailedSourceCellItems = [ObjectIdentifier: Int]()
    public private(set) var foregroundEligibleRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var currentViewportRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var unpreparedMarginTrackingRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var deferredClassificationPaintRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var marginCoverageRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var frameClassifiedRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var frameTrackedRepresentationIDs = Set<ObjectIdentifier>()
    public private(set) var cellFrameCorrections = [
        ObjectIdentifier: (cell: Cell, correction: PlayerBrowserGridCellFrameCorrection)
    ]()
    public private(set) var transitionImageSourcesWaiters = [ObjectIdentifier: PlayerBrowserGridImageSourcesWaiter]()
    public private(set) var transitionImageLoads = [ObjectIdentifier: ImageLoad]()

    private var lastPriorityViewport = Set<ObjectIdentifier>()

    public init() {}

    public func role(
        for id: ObjectIdentifier, coverage: PlayerBrowserGridSourceCoveragePlan<ObjectIdentifier>
    ) -> PlayerBrowserGridSourceRole {
        guard let record = records[id] else { return .sourceFallback }
        if record.geometry == .marginHeld { return .marginCoverage }
        guard record.isPrepared, !record.isFallbackLocked,
              record.geometry.correction != nil || coverage.readyDestinationByRepresentation[id] != nil else {
            return .sourceFallback
        }
        return .destinationTransition
    }

    public func invalidateGeometry() {
        geometryRevision &+= 1
    }

    @discardableResult
    public func insert(_ cell: Cell, itemIndex: Int) -> Bool {
        let id = ObjectIdentifier(cell)
        if let record = records[id] {
            precondition(record.itemIndex == itemIndex)
            return false
        }
        records[id] = Record(cell: cell, itemIndex: itemIndex, registration: geometryRevision)
        invalidateGeometry()
        return true
    }

    @discardableResult
    public func removeRecord(for id: ObjectIdentifier) -> Record? {
        guard let record = records.removeValue(forKey: id) else { return nil }
        if record.isPrepared { preparedRepresentationIDs.remove(id) }
        if record.isFallbackLocked { lockedFallbackRepresentationIDs.remove(id) }
        if record.detailedSourceItem != nil { detailedSourceCellItems[id] = nil }
        if record.foregroundEligibility != .none { foregroundEligibleRepresentationIDs.remove(id) }
        if record.foregroundEligibility == .current { currentViewportRepresentationIDs.remove(id) }
        if record.tracksUnpreparedMargin { unpreparedMarginTrackingRepresentationIDs.remove(id) }
        if record.needsClassificationPaint { deferredClassificationPaintRepresentationIDs.remove(id) }
        if record.isFrameTracked { frameTrackedRepresentationIDs.remove(id) }
        if record.geometry != .none { frameClassifiedRepresentationIDs.remove(id) }
        switch record.geometry {
        case .none: break
        case .corrected: cellFrameCorrections[id] = nil
        case .marginHeld: marginCoverageRepresentationIDs.remove(id)
        }
        switch record.imageWork {
        case .idle: break
        case .waitingForSources: transitionImageSourcesWaiters[id] = nil
        case .loading: transitionImageLoads[id] = nil
        }
        invalidateGeometry()
        return record
    }

    public func removeAll() {
        precondition(transitionImageLoads.isEmpty)
        lastPriorityViewport.removeAll(keepingCapacity: true)
        guard !records.isEmpty else { return }
        records.removeAll(keepingCapacity: true)
        preparedRepresentationIDs.removeAll(keepingCapacity: true)
        lockedFallbackRepresentationIDs.removeAll(keepingCapacity: true)
        detailedSourceCellItems.removeAll(keepingCapacity: true)
        foregroundEligibleRepresentationIDs.removeAll(keepingCapacity: true)
        currentViewportRepresentationIDs.removeAll(keepingCapacity: true)
        unpreparedMarginTrackingRepresentationIDs.removeAll(keepingCapacity: true)
        deferredClassificationPaintRepresentationIDs.removeAll(keepingCapacity: true)
        marginCoverageRepresentationIDs.removeAll(keepingCapacity: true)
        frameClassifiedRepresentationIDs.removeAll(keepingCapacity: true)
        frameTrackedRepresentationIDs.removeAll(keepingCapacity: true)
        cellFrameCorrections.removeAll(keepingCapacity: true)
        transitionImageSourcesWaiters.removeAll(keepingCapacity: true)
        invalidateGeometry()
    }

    @discardableResult
    public func markPrepared(_ id: ObjectIdentifier) -> Bool {
        guard let record = records[id] else { return false }
        let changed = !record.isPrepared || record.tracksUnpreparedMargin
        if !record.isPrepared {
            record.isPrepared = true
            preparedRepresentationIDs.insert(id)
        }
        if record.tracksUnpreparedMargin { stopTrackingUnpreparedMargin(id) }
        return changed
    }

    @discardableResult
    public func markUnprepared(_ id: ObjectIdentifier) -> Bool {
        guard let record = records[id], record.isPrepared else { return false }
        record.isPrepared = false
        preparedRepresentationIDs.remove(id)
        return true
    }

    public func retainPreparedRepresentations(where predicate: (ObjectIdentifier) -> Bool) {
        for id in preparedRepresentationIDs where !predicate(id) {
            markUnprepared(id)
        }
    }

    @discardableResult
    public func lockFallback(_ id: ObjectIdentifier) -> Bool {
        guard let record = records[id] else { return false }
        clearEligibility(of: record, for: id)
        guard !record.isFallbackLocked else { return false }
        record.isFallbackLocked = true
        lockedFallbackRepresentationIDs.insert(id)
        return true
    }

    public func lockFallbacks(_ ids: Set<ObjectIdentifier>) {
        for id in ids { lockFallback(id) }
    }

    public func unlockFallback(_ id: ObjectIdentifier) {
        guard let record = records[id], record.isFallbackLocked else { return }
        record.isFallbackLocked = false
        lockedFallbackRepresentationIDs.remove(id)
    }

    public func rearm(_ ids: Set<ObjectIdentifier>) {
        for id in ids {
            unlockFallback(id)
            markUnprepared(id)
            setDetailedSourceItem(nil, for: id)
            removeForegroundEligibility(for: id)
        }
    }

    public func clearDetailPreparation(for ids: Set<ObjectIdentifier>, sourceItems: Set<Int>, lockingFallback: Bool) {
        for id in ids {
            markUnprepared(id)
            if lockingFallback { lockFallback(id) } else { removeForegroundEligibility(for: id) }
        }
        for (id, item) in detailedSourceCellItems where sourceItems.contains(item) {
            setDetailedSourceItem(nil, for: id)
        }
    }

    public func setDetailedSourceItem(_ item: Int?, for id: ObjectIdentifier) {
        guard let record = records[id], record.detailedSourceItem != item else { return }
        record.detailedSourceItem = item
        detailedSourceCellItems[id] = item
    }

    @discardableResult
    public func trackUnpreparedMargin(_ id: ObjectIdentifier) -> Bool {
        guard let record = records[id], !record.tracksUnpreparedMargin else { return false }
        record.tracksUnpreparedMargin = true
        unpreparedMarginTrackingRepresentationIDs.insert(id)
        if record.geometry == .none { frameTrackedRepresentationIDs.insert(id) }
        return true
    }

    @discardableResult
    public func stopTrackingUnpreparedMargin(_ id: ObjectIdentifier) -> Bool {
        guard let record = records[id], record.tracksUnpreparedMargin else { return false }
        record.tracksUnpreparedMargin = false
        unpreparedMarginTrackingRepresentationIDs.remove(id)
        if record.geometry == .none { frameTrackedRepresentationIDs.remove(id) }
        return true
    }

    public func deferClassificationPaint(for id: ObjectIdentifier) {
        guard let record = records[id], !record.needsClassificationPaint else { return }
        record.needsClassificationPaint = true
        deferredClassificationPaintRepresentationIDs.insert(id)
    }

    public func finishClassificationPaint(for id: ObjectIdentifier) {
        guard let record = records[id], record.needsClassificationPaint else { return }
        record.needsClassificationPaint = false
        deferredClassificationPaintRepresentationIDs.remove(id)
    }

    public func clearDeferredClassificationPaint() {
        for id in deferredClassificationPaintRepresentationIDs { records[id]?.needsClassificationPaint = false }
        deferredClassificationPaintRepresentationIDs.removeAll(keepingCapacity: true)
    }

    public func setGeometry(_ geometry: Geometry, for id: ObjectIdentifier) {
        guard let record = records[id], record.geometry != geometry else { return }
        let previous = record.geometry
        record.geometry = geometry
        if previous == .none {
            frameClassifiedRepresentationIDs.insert(id)
            if !record.tracksUnpreparedMargin { frameTrackedRepresentationIDs.insert(id) }
        } else if geometry == .none {
            frameClassifiedRepresentationIDs.remove(id)
            if !record.tracksUnpreparedMargin { frameTrackedRepresentationIDs.remove(id) }
        }
        if previous == .marginHeld { marginCoverageRepresentationIDs.remove(id) }
        if geometry == .marginHeld { marginCoverageRepresentationIDs.insert(id) }
        if let correction = geometry.correction {
            cellFrameCorrections[id] = (record.cell, correction)
        } else if previous.correction != nil {
            cellFrameCorrections[id] = nil
        }
    }

    public func dropGeometry(for ids: Set<ObjectIdentifier>) {
        for id in ids {
            setGeometry(.none, for: id)
            stopTrackingUnpreparedMargin(id)
            finishClassificationPaint(for: id)
        }
    }

    private func clearEligibility(of record: Record, for id: ObjectIdentifier) {
        guard record.foregroundEligibility != .none else { return }
        if record.foregroundEligibility == .current { currentViewportRepresentationIDs.remove(id) }
        foregroundEligibleRepresentationIDs.remove(id)
        record.foregroundEligibility = .none
    }

    public func removeForegroundEligibility(for id: ObjectIdentifier) {
        guard let record = records[id] else { return }
        clearEligibility(of: record, for: id)
    }

    @discardableResult
    public func replaceForegroundEligibility(
        eligible: Set<ObjectIdentifier>, currentViewport: Set<ObjectIdentifier>
    ) -> PlayerBrowserGridForegroundChange<ObjectIdentifier> {
        precondition(currentViewport.isSubset(of: eligible))
        var retained = eligible
        var visible = currentViewport
        for id in eligible {
            guard let record = records[id] else {
                retained.remove(id)
                visible.remove(id)
                continue
            }
            let next: ForegroundEligibility = currentViewport.contains(id) ? .current : .terminal
            if record.foregroundEligibility != next { record.foregroundEligibility = next }
        }
        let change = PlayerBrowserGridForegroundChange(
            previous: foregroundEligibleRepresentationIDs, eligible: retained,
            previousViewport: lastPriorityViewport, viewport: visible
        )
        for id in change.removed { records[id]?.foregroundEligibility = .none }
        foregroundEligibleRepresentationIDs = retained
        currentViewportRepresentationIDs = visible
        lastPriorityViewport = visible
        return change
    }

    public func clearForegroundEligibility() {
        for id in foregroundEligibleRepresentationIDs { records[id]?.foregroundEligibility = .none }
        foregroundEligibleRepresentationIDs.removeAll(keepingCapacity: true)
        currentViewportRepresentationIDs.removeAll(keepingCapacity: true)
    }

    public func waitForImageSources(_ waiter: PlayerBrowserGridImageSourcesWaiter, for id: ObjectIdentifier) {
        guard let record = records[id] else { return }
        precondition(record.imageWork.load == nil)
        guard record.imageWork.waiter != waiter else { return }
        record.imageWork = .waitingForSources(waiter)
        transitionImageSourcesWaiters[id] = waiter
    }

    public func clearImageSourcesWaiter(for id: ObjectIdentifier) {
        guard let record = records[id], record.imageWork.waiter != nil else { return }
        record.imageWork = .idle
        transitionImageSourcesWaiters[id] = nil
    }

    public func installImageLoad(_ load: ImageLoad, sourceItem: Int, for id: ObjectIdentifier) {
        guard let record = records[id] else { return }
        precondition(record.itemIndex == sourceItem && record.imageWork.load == nil)
        if record.imageWork.waiter != nil { transitionImageSourcesWaiters[id] = nil }
        record.imageWork = .loading(load)
        transitionImageLoads[id] = load
    }

    @discardableResult
    public func takeImageLoad(for id: ObjectIdentifier) -> ImageLoad? {
        guard let record = records[id], let load = record.imageWork.load else { return nil }
        record.imageWork = .idle
        transitionImageLoads[id] = nil
        return load
    }

    public func detachImageWork(
        in scope: PlayerBrowserGridTransitionScope<ObjectIdentifier>
    ) -> [(id: ObjectIdentifier, load: ImageLoad)] {
        guard !transitionImageSourcesWaiters.isEmpty || !transitionImageLoads.isEmpty else { return [] }
        var loads = [(ObjectIdentifier, ImageLoad)]()
        func detach(_ id: ObjectIdentifier) {
            guard let record = records[id] else { return }
            switch record.imageWork {
            case .idle: break
            case let .waitingForSources(waiter):
                if scope.contains(id, sourceItem: waiter.sourceItem) { clearImageSourcesWaiter(for: id) }
            case .loading:
                if scope.contains(id, sourceItem: record.itemIndex), let load = takeImageLoad(for: id) {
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

    public enum Classification: Equatable {
        case unchanged
        case drop
        case deferPaint(changed: Bool)
        case paint(destination: Int, changed: Bool)
    }

    public func classifyUnprepared(
        _ id: ObjectIdentifier, destination: Int?, draining: Bool, settleProgress: CGFloat
    ) -> Classification {
        guard let record = records[id], record.tracksUnpreparedMargin || record.geometry == .none else {
            return .unchanged
        }
        guard let destination else { return record.tracksUnpreparedMargin ? .drop : .unchanged }
        let changed = trackUnpreparedMargin(id)
        // Only the settle frame should paint a classification that may reverse on its next sweep.
        if draining && settleProgress > 0 {
            deferClassificationPaint(for: id)
            return .deferPaint(changed: changed)
        }
        return .paint(destination: destination, changed: changed)
    }
}
