import Foundation
import PlayerCatalog

public nonisolated struct PlayerBrowserGridWork: Equatable, Sendable {
    public enum Kind: Sendable {
        case detail, destination, source, promotion, transitionImageCompletion
    }

    public enum Priority: Int, CaseIterable, Comparable, Sendable {
        case visibleRepresentation, destinationViewport, sourceViewport, deferred

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public let kind: Kind
    public let priority: Priority

    public init(kind: Kind, priority: Priority) {
        self.kind = kind
        self.priority = priority
    }
}

public nonisolated struct PlayerBrowserGridDetailKey<ID: Hashable>: Hashable {
    public let representationID: ID
    public let sourceItem: Int

    public init(representationID: ID, sourceItem: Int) {
        self.representationID = representationID
        self.sourceItem = sourceItem
    }
}

public nonisolated struct PlayerBrowserGridPromotionKey<ID: Hashable>: Hashable {
    public let representationID: ID
    public let tokenIndex: Int

    public init(representationID: ID, tokenIndex: Int) {
        self.representationID = representationID
        self.tokenIndex = tokenIndex
    }
}

public nonisolated enum PlayerBrowserGridTransitionScope<ID: Hashable> {
    case all
    case sourceItems(Set<Int>)
    case representations(Set<ID>)
    case details(Set<PlayerBrowserGridDetailKey<ID>>)

    public var isEmpty: Bool {
        switch self {
        case .all: false
        case let .sourceItems(items): items.isEmpty
        case let .representations(ids): ids.isEmpty
        case let .details(keys): keys.isEmpty
        }
    }

    public func contains(_ id: ID, sourceItem: Int) -> Bool {
        switch self {
        case .all: true
        case let .sourceItems(items): items.contains(sourceItem)
        case let .representations(ids): ids.contains(id)
        case let .details(keys): keys.contains(.init(representationID: id, sourceItem: sourceItem))
        }
    }
}

public nonisolated protocol PlayerBrowserGridImageCompletion {
    associatedtype RepresentationID: Hashable
    var loadID: UUID { get }
    var representationID: RepresentationID { get }
    var planeID: UUID { get }
    var contentGeneration: UInt { get }
}

public nonisolated struct PlayerBrowserGridWorkQueue<Completion: PlayerBrowserGridImageCompletion> {
    public typealias ID = Completion.RepresentationID
    public typealias Priority = PlayerBrowserGridWork.Priority

    public enum Kind {
        case detail(planeID: UUID, contentGeneration: UInt, representationID: ID, sourceItem: Int)
        case destination(
            planeID: UUID, contentGeneration: UInt, planGeneration: UInt,
            candidate: PlayerBrowserGridPhantomCandidate, requiredImageQuality: CollectionBrowseImageQuality
        )
        case source(
            planeID: UUID?, contentGeneration: UInt, planGeneration: UInt,
            candidate: PlayerBrowserGridPhantomCandidate
        )
        case promotion(contentGeneration: UInt, representationID: ID, tokenIndex: Int)
        case transitionImageCompletion(Completion)

        public var workKind: PlayerBrowserGridWork.Kind {
            switch self {
            case .detail: .detail
            case .destination: .destination
            case .source: .source
            case .promotion: .promotion
            case .transitionImageCompletion: .transitionImageCompletion
            }
        }
    }

    public struct Job {
        public let sessionID: UUID
        public let priority: Priority
        public let sequence: UInt
        public let kind: Kind
    }

    private struct DetailGroup: Hashable {
        let session: UUID
        let plane: UUID
        let generation: UInt
        let representation: ID
    }

    private enum Key: Hashable {
        case detail(DetailGroup, Int)
        case destination(UUID, UUID, UInt, UInt, Int)
        case source(UUID, UUID?, UInt, UInt, Int)
        case promotion(UUID, UInt, ID, Int)
        case completion(UUID, UUID, ID)

        var sessionID: UUID {
            switch self {
            case let .detail(group, _): group.session
            case let .destination(session, _, _, _, _), let .source(session, _, _, _, _),
                 let .promotion(session, _, _, _), let .completion(session, _, _): session
            }
        }

        init(_ session: UUID, _ kind: Kind) {
            switch kind {
            case let .detail(plane, generation, id, item):
                self = .detail(.init(session: session, plane: plane, generation: generation, representation: id), item)
            case let .destination(plane, generation, plan, candidate, _):
                self = .destination(session, plane, generation, plan, candidate.destinationItemIndex)
            case let .source(plane, generation, plan, candidate):
                self = .source(session, plane, generation, plan, candidate.destinationItemIndex)
            case let .promotion(generation, id, item):
                self = .promotion(session, generation, id, item)
            case let .transitionImageCompletion(completion):
                self = .completion(session, completion.loadID, completion.representationID)
            }
        }
    }

    // Jobs can retain images. Only compact ordering entries move through the heap.
    private struct Entry {
        let slot: Int
        let sequence: UInt
        var work: PlayerBrowserGridWork

        func precedes(_ other: Self) -> Bool {
            work.priority == other.work.priority ? sequence < other.sequence : work.priority < other.work.priority
        }
    }

    private struct Slot {
        let key: Key
        var kind: Kind
        var position: Int
    }

    private var heap = [Entry]()
    private var slots = [Slot?]()
    private var freeSlots = [Int]()
    private var slotByKey = [Key: Int]()
    private var detailSlots = [DetailGroup: Set<Int>]()
    private var sequence: UInt = 0
    public private(set) var transitionWorkFilterPassCount: UInt = 0

    public init() {}

    public var count: Int { slotByKey.count }
    public var isEmpty: Bool { heap.isEmpty }
    public var firstWork: PlayerBrowserGridWork? { heap.first?.work }
    public var first: Job? { heap.first.map(job) }
    var heapEntryCount: Int { heap.count }
    var allocatedSlotCount: Int { slots.count }

    private func job(_ entry: Entry) -> Job {
        let slot = slots[entry.slot]!
        return Job(sessionID: slot.key.sessionID, priority: entry.work.priority, sequence: entry.sequence, kind: slot.kind)
    }

    public func count(where predicate: (Job) -> Bool) -> Int {
        heap.reduce(into: 0) { count, entry in
            if predicate(job(entry)) { count += 1 }
        }
    }

    public func representationIDs(where transform: (Job) -> ID?) -> Set<ID> {
        Set(heap.compactMap { transform(job($0)) })
    }

    public func pendingDetailRepresentationKeys() -> Set<PlayerBrowserGridDetailKey<ID>> {
        Set(slotByKey.keys.compactMap { key in
            guard case let .detail(group, item) = key else { return nil }
            return .init(representationID: group.representation, sourceItem: item)
        })
    }

    public func promotionRepresentationKeys() -> Set<PlayerBrowserGridPromotionKey<ID>> {
        Set(slotByKey.keys.compactMap { key in
            guard case let .promotion(_, _, id, item) = key else { return nil }
            return .init(representationID: id, tokenIndex: item)
        })
    }

    @discardableResult
    public mutating func enqueue(sessionID: UUID, priority: Priority, kind: Kind) -> Bool {
        let key = Key(sessionID, kind)
        if let slot = slotByKey[key] {
            guard priority < heap[slots[slot]!.position].work.priority else { return false }
            slots[slot]!.kind = kind
            reprioritize(slot, to: priority)
            return true
        }

        let slot = freeSlots.popLast() ?? slots.count
        let payload = Slot(key: key, kind: kind, position: heap.count)
        if slot == slots.count { slots.append(payload) } else { slots[slot] = payload }
        slotByKey[key] = slot
        if case let .detail(group, _) = key { detailSlots[group, default: []].insert(slot) }
        sequence &+= 1
        let work = PlayerBrowserGridWork(kind: kind.workKind, priority: priority)
        heap.append(Entry(slot: slot, sequence: sequence, work: work))
        siftUp(from: heap.count - 1)
        return true
    }

    public mutating func reprioritizeDetails(
        sessionID: UUID, planeID: UUID, contentGeneration: UInt, representationID: ID, priority: Priority
    ) {
        let group = DetailGroup(
            session: sessionID, plane: planeID, generation: contentGeneration, representation: representationID
        )
        guard let groupSlots = detailSlots[group] else { return }
        for slot in groupSlots { reprioritize(slot, to: priority) }
    }

    public mutating func reprioritizeTransitionImageCompletion(
        sessionID: UUID, loadID: UUID, representationID: ID, priority: Priority
    ) {
        if let slot = slotByKey[.completion(sessionID, loadID, representationID)] {
            reprioritize(slot, to: priority)
        }
    }

    public mutating func reprioritizePromotion(
        sessionID: UUID, contentGeneration: UInt, representationID: ID, tokenIndex: Int, priority: Priority
    ) {
        if let slot = slotByKey[.promotion(sessionID, contentGeneration, representationID, tokenIndex)] {
            reprioritize(slot, to: priority)
        }
    }

    private mutating func reprioritize(_ slot: Int, to priority: Priority) {
        let index = slots[slot]!.position
        let work = heap[index].work
        guard work.priority != priority else { return }
        heap[index].work = .init(kind: work.kind, priority: priority)
        if priority < work.priority { siftUp(from: index) } else { siftDown(from: index) }
    }

    public mutating func removeTransitionWork(
        sessionID: UUID, planeID: UUID?, contentGeneration: UInt,
        details: PlayerBrowserGridTransitionScope<ID>?,
        loads: some Sequence<(id: ID, loadID: UUID)>
    ) {
        guard !isEmpty else { return }
        if let details, !details.isEmpty {
            guard case let .details(keys) = details, let planeID else {
                let loadIDs = Set(loads.lazy.map { $0.loadID })
                transitionWorkFilterPassCount &+= 1
                removeAll { key in
                    guard key.sessionID == sessionID else { return false }
                    switch key {
                    case let .completion(_, loadID, _):
                        return loadIDs.contains(loadID)
                    case let .detail(group, item):
                        return details.contains(group.representation, sourceItem: item)
                    default:
                        return false
                    }
                }
                return
            }
            for key in keys {
                removeDetail(
                    sessionID: sessionID, planeID: planeID, contentGeneration: contentGeneration,
                    representationID: key.representationID, sourceItem: key.sourceItem
                )
            }
        }
        for entry in loads {
            removeTransitionImageCompletion(sessionID: sessionID, loadID: entry.loadID, representationID: entry.id)
        }
    }

    public mutating func removePlan(sessionID: UUID, plane: PlayerBrowserGridPlaneCoverage.Plane) {
        removeAll { key in
            guard key.sessionID == sessionID else { return false }
            switch (plane, key) {
            case (.source, .source), (.destination, .destination): return true
            default: return false
            }
        }
    }

    @discardableResult
    public mutating func removeDetail(
        sessionID: UUID, planeID: UUID, contentGeneration: UInt, representationID: ID, sourceItem: Int
    ) -> Bool {
        let group = DetailGroup(
            session: sessionID, plane: planeID, generation: contentGeneration, representation: representationID
        )
        return remove(.detail(group, sourceItem))
    }

    @discardableResult
    public mutating func removeTransitionImageCompletion(sessionID: UUID, loadID: UUID, representationID: ID) -> Bool {
        remove(.completion(sessionID, loadID, representationID))
    }

    @discardableResult
    public mutating func removePromotion(
        sessionID: UUID, contentGeneration: UInt, representationID: ID, tokenIndex: Int
    ) -> Bool {
        remove(.promotion(sessionID, contentGeneration, representationID, tokenIndex))
    }

    @discardableResult
    public mutating func removeFirst() -> Job {
        precondition(!isEmpty)
        let result = job(heap[0])
        let slot = heap[0].slot
        retire(slot, key: slots[slot]!.key)
        removeEntry(at: 0)
        return result
    }

    @discardableResult
    private mutating func remove(_ key: Key) -> Bool {
        guard let slot = slotByKey[key] else { return false }
        let position = slots[slot]!.position
        retire(slot, key: key)
        removeEntry(at: position)
        return true
    }

    private mutating func retire(_ slot: Int, key: Key) {
        slotByKey[key] = nil
        if case let .detail(group, _) = key {
            detailSlots[group]?.remove(slot)
            if detailSlots[group]?.isEmpty == true { detailSlots[group] = nil }
        }
        slots[slot] = nil
        freeSlots.append(slot)
    }

    private mutating func removeEntry(at index: Int) {
        let last = heap.removeLast()
        guard index < heap.count else { return }
        heap[index] = last
        slots[last.slot]!.position = index
        if index > 0, last.precedes(heap[(index - 1) / 2]) {
            siftUp(from: index)
        } else {
            siftDown(from: index)
        }
    }

    private mutating func removeAll(where shouldRemove: (Key) -> Bool) {
        var kept = 0
        for index in heap.indices {
            let entry = heap[index]
            let key = slots[entry.slot]!.key
            if shouldRemove(key) {
                retire(entry.slot, key: key)
            } else {
                if index != kept {
                    heap[kept] = entry
                    slots[entry.slot]!.position = kept
                }
                kept += 1
            }
        }
        guard kept < heap.count else { return }
        heap.removeLast(heap.count - kept)
        for parent in (0..<(kept / 2)).reversed() { siftDown(from: parent) }
    }

    public mutating func removeAll(keepingCapacity: Bool) {
        heap.removeAll(keepingCapacity: keepingCapacity)
        slots.removeAll(keepingCapacity: keepingCapacity)
        freeSlots.removeAll(keepingCapacity: keepingCapacity)
        slotByKey.removeAll(keepingCapacity: keepingCapacity)
        detailSlots.removeAll(keepingCapacity: keepingCapacity)
    }

    private mutating func swap(_ a: Int, _ b: Int) {
        heap.swapAt(a, b)
        slots[heap[a].slot]!.position = a
        slots[heap[b].slot]!.position = b
    }

    private mutating func siftUp(from index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard heap[child].precedes(heap[parent]) else { break }
            swap(child, parent)
            child = parent
        }
    }

    private mutating func siftDown(from index: Int) {
        var parent = index
        while parent < heap.count / 2 {
            let left = 2 * parent + 1
            let right = left + 1
            let child = right < heap.count && heap[right].precedes(heap[left]) ? right : left
            guard heap[child].precedes(heap[parent]) else { break }
            swap(parent, child)
            parent = child
        }
    }
}
