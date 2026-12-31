import Foundation
import PlayerCatalog
import XCTest
@testable import PlayerPlayback

final class PlayerBrowserGridWorkQueueTests: XCTestCase {
    private final class Image {}

    private struct Completion: PlayerBrowserGridImageCompletion {
        let loadID: UUID
        let representationID: Int
        let planeID: UUID
        let contentGeneration: UInt
        var image: Image?
    }

    private typealias Queue = PlayerBrowserGridWorkQueue<Completion>
    private let session = UUID()
    private let plane = UUID()

    private func promotion(_ token: Int) -> Queue.Kind {
        .promotion(contentGeneration: 1, representationID: 0, tokenIndex: token)
    }

    private func detail(_ token: Int, id: Int = 0, generation: UInt = 1) -> Queue.Kind {
        .detail(planeID: plane, contentGeneration: generation, representationID: id, sourceItem: token)
    }

    func testRepeatedPriorityChangesKeepOneEntryPerJobAndStableOrdering() {
        var queue = Queue()
        for token in 0..<128 {
            queue.enqueue(sessionID: session, priority: .deferred, kind: promotion(token))
        }
        for step in 0..<2_000 {
            queue.reprioritizePromotion(
                sessionID: session, contentGeneration: 1, representationID: 0, tokenIndex: 1,
                priority: step.isMultiple(of: 2) ? .visibleRepresentation : .deferred
            )
        }
        XCTAssertTrue(queue.enqueue(sessionID: session, priority: .visibleRepresentation, kind: promotion(2)))
        XCTAssertFalse(queue.enqueue(sessionID: session, priority: .deferred, kind: promotion(2)))
        XCTAssertEqual(queue.count, 128)
        XCTAssertEqual(queue.heapEntryCount, queue.count)
        XCTAssertEqual(queue.allocatedSlotCount, queue.count)

        var tokens = [Int]()
        while !queue.isEmpty {
            guard case let .promotion(_, _, token) = queue.removeFirst().kind else {
                return XCTFail("Unexpected job")
            }
            tokens.append(token)
        }
        XCTAssertEqual(tokens, [2, 0, 1] + Array(3..<128))
        XCTAssertEqual(queue.heapEntryCount, 0)
    }

    func testInterleavedEditsMatchStablePrioritySort() {
        var queue = Queue()
        var expected = [Int: (priority: Queue.Priority, sequence: UInt)]()
        var sequence: UInt = 0
        var seed: UInt32 = 123
        func next(_ upperBound: Int) -> Int {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Int(seed >> 16) % upperBound
        }
        func firstToken() -> Int? {
            expected.min {
                $0.value.priority == $1.value.priority
                    ? $0.value.sequence < $1.value.sequence
                    : $0.value.priority < $1.value.priority
            }?.key
        }
        for _ in 0..<2_000 {
            let token = next(40)
            let priority = Queue.Priority.allCases[next(Queue.Priority.allCases.count)]
            switch next(10) {
            case 0...4:
                let existing = expected[token]
                let accepted = existing.map { priority < $0.priority } ?? true
                XCTAssertEqual(queue.enqueue(sessionID: session, priority: priority, kind: promotion(token)), accepted)
                if accepted {
                    if existing == nil { sequence += 1 }
                    expected[token] = (priority, existing?.sequence ?? sequence)
                }
            case 5...7:
                queue.reprioritizePromotion(
                    sessionID: session, contentGeneration: 1, representationID: 0, tokenIndex: token, priority: priority
                )
                expected[token]?.priority = priority
            case 8:
                let removed = queue.removePromotion(
                    sessionID: session, contentGeneration: 1, representationID: 0, tokenIndex: token
                )
                XCTAssertEqual(removed, expected.removeValue(forKey: token) != nil)
            default:
                if let first = firstToken() {
                    XCTAssertEqual(queue.removeFirst().sequence, expected.removeValue(forKey: first)?.sequence)
                }
            }
            XCTAssertEqual(queue.count, expected.count)
            XCTAssertEqual(queue.heapEntryCount, expected.count)
            XCTAssertEqual(queue.first?.sequence, firstToken().flatMap { expected[$0]?.sequence })
            XCTAssertLessThanOrEqual(queue.allocatedSlotCount, 40)
        }
    }

    func testCancellingDetailsReclaimsSlotsWhileOtherWorkStaysQueued() {
        var queue = Queue()
        queue.enqueue(sessionID: session, priority: .visibleRepresentation, kind: promotion(0))
        for _ in 0..<3 {
            for token in 0..<500 {
                queue.enqueue(sessionID: session, priority: .deferred, kind: detail(token))
            }
            XCTAssertEqual(queue.count, 501)
            XCTAssertEqual(queue.allocatedSlotCount, 501)
            for token in 0..<500 {
                XCTAssertTrue(queue.removeDetail(
                    sessionID: session, planeID: plane, contentGeneration: 1, representationID: 0, sourceItem: token
                ))
            }
            XCTAssertEqual(queue.heapEntryCount, 1)
            XCTAssertTrue(queue.pendingDetailRepresentationKeys().isEmpty)
        }
        XCTAssertEqual(queue.removeFirst().priority, .visibleRepresentation)
        XCTAssertNil(queue.first)
        XCTAssertNil(queue.firstWork)
    }

    func testReprioritizingDetailsTargetsOnlyTheMatchingSessionPlaneAndGeneration() {
        var queue = Queue()
        queue.enqueue(sessionID: UUID(), priority: .deferred, kind: detail(0))
        queue.enqueue(sessionID: session, priority: .deferred, kind: detail(1, generation: 2))
        queue.enqueue(sessionID: session, priority: .deferred, kind: .detail(
            planeID: UUID(), contentGeneration: 1, representationID: 0, sourceItem: 2
        ))
        queue.enqueue(sessionID: session, priority: .deferred, kind: detail(3, id: 1))
        queue.enqueue(sessionID: session, priority: .deferred, kind: detail(4))
        queue.enqueue(sessionID: session, priority: .deferred, kind: detail(5))
        queue.reprioritizeDetails(
            sessionID: session, planeID: plane, contentGeneration: 1, representationID: 0,
            priority: .visibleRepresentation
        )
        XCTAssertEqual(queue.firstWork, .init(kind: .detail, priority: .visibleRepresentation))
        XCTAssertEqual((0..<6).map { _ in queue.removeFirst().sequence }, [5, 6, 1, 2, 3, 4])
    }

    func testExactInvalidationSpansCellReuseWithoutDiscardingNewContent() {
        var queue = Queue()
        let old = UUID()
        let new = UUID()
        weak var retired: Image?
        do {
            let image = Image()
            retired = image
            queue.enqueue(sessionID: session, priority: .deferred, kind: .transitionImageCompletion(
                Completion(loadID: old, representationID: 7, planeID: plane, contentGeneration: 1, image: image)
            ))
        }
        queue.enqueue(sessionID: session, priority: .deferred, kind: .transitionImageCompletion(
            Completion(loadID: new, representationID: 7, planeID: plane, contentGeneration: 2)
        ))
        queue.enqueue(sessionID: session, priority: .deferred, kind: detail(3, id: 7))
        queue.enqueue(sessionID: session, priority: .deferred, kind: detail(3, id: 7, generation: 2))
        queue.enqueue(sessionID: session, priority: .deferred, kind: detail(8, id: 7))
        XCTAssertNotNil(retired)
        queue.removeTransitionWork(
            sessionID: session, planeID: plane, contentGeneration: 1,
            details: .details([.init(representationID: 7, sourceItem: 3)]), loads: [(id: 7, loadID: old)]
        )
        XCTAssertNil(retired)
        XCTAssertEqual(queue.transitionWorkFilterPassCount, 0)
        XCTAssertEqual(queue.count, 3)
        queue.reprioritizeTransitionImageCompletion(
            sessionID: session, loadID: new, representationID: 7, priority: .visibleRepresentation
        )
        XCTAssertEqual(queue.firstWork, .init(kind: .transitionImageCompletion, priority: .visibleRepresentation))
        XCTAssertEqual((0..<3).map { _ in queue.removeFirst().sequence }, [2, 4, 5])
    }

    func testBulkInvalidationRetainsUnrelatedDetailsAndPromotions() {
        var queue = Queue()
        let loadID = UUID()
        let other = UUID()
        let completion = Completion(loadID: loadID, representationID: 5, planeID: plane, contentGeneration: 1)
        for id in [session, other] {
            queue.enqueue(sessionID: id, priority: .deferred, kind: detail(1, id: 5))
            queue.enqueue(sessionID: id, priority: .deferred, kind: detail(2, id: 6))
            queue.enqueue(sessionID: id, priority: .sourceViewport, kind: promotion(4))
            queue.enqueue(sessionID: id, priority: .visibleRepresentation, kind: .transitionImageCompletion(completion))
        }
        queue.removeTransitionWork(
            sessionID: session, planeID: plane, contentGeneration: 1,
            details: .sourceItems([1]), loads: [(id: 5, loadID: loadID)]
        )
        XCTAssertEqual(queue.transitionWorkFilterPassCount, 1)
        XCTAssertEqual(queue.count, 6)
        queue.reprioritizeDetails(
            sessionID: session, planeID: plane, contentGeneration: 1, representationID: 6,
            priority: .visibleRepresentation
        )
        XCTAssertEqual((0..<6).map { _ in queue.removeFirst().sequence }, [2, 8, 3, 7, 5, 6])
    }

    func testReplanRemovesOnlyItsPlaneAndSession() {
        var queue = Queue()
        let candidate = PlayerBrowserGridPhantomCandidate(
            destinationItemIndex: 4, sourceFrame: .zero, destinationFrame: .zero
        )
        let other = UUID()
        for id in [session, other] {
            for generation: UInt in [1, 2] {
                queue.enqueue(sessionID: id, priority: .sourceViewport, kind: .source(
                    planeID: nil, contentGeneration: 1, planGeneration: generation, candidate: candidate
                ))
                queue.enqueue(sessionID: id, priority: .destinationViewport, kind: .destination(
                    planeID: plane, contentGeneration: 1, planGeneration: generation,
                    candidate: candidate, requiredImageQuality: .thumbnail
                ))
            }
        }
        queue.removePlan(sessionID: session, plane: .source)
        queue.removePlan(sessionID: other, plane: .destination)
        XCTAssertEqual(queue.count, 4)
        XCTAssertEqual((0..<4).map { _ in queue.removeFirst().sequence }, [2, 4, 5, 7])
    }

    func testStaleWorkIsRejectedAfterPlaneReplacementReplanningAndContentChanges() {
        var queue = Queue()
        let candidate = PlayerBrowserGridPhantomCandidate(
            destinationItemIndex: 2, sourceFrame: .zero, destinationFrame: .zero
        )
        var generations = PlayerBrowserGridPlanGenerations()
        generations.invalidateContent()
        let content = generations.content
        let jobs: [Queue.Kind] = [
            .source(planeID: plane, contentGeneration: content, planGeneration: generations.source, candidate: candidate),
            .destination(
                planeID: plane, contentGeneration: content, planGeneration: generations.destination,
                candidate: candidate, requiredImageQuality: .thumbnail
            ),
            .detail(planeID: plane, contentGeneration: content, representationID: 1, sourceItem: 0),
            .promotion(contentGeneration: content, representationID: 1, tokenIndex: 0),
            .transitionImageCompletion(.init(
                loadID: UUID(), representationID: 1, planeID: plane, contentGeneration: content
            ))
        ]
        for kind in jobs { queue.enqueue(sessionID: session, priority: .deferred, kind: kind) }
        let queued = jobs.map { _ in queue.removeFirst() }
        func current(_ sessionID: UUID, _ planeID: UUID?) -> [PlayerBrowserGridWork.Kind] {
            queued.compactMap {
                $0.isCurrent(sessionID: sessionID, planeID: planeID, generations: generations) ? $0.kind.workKind : nil
            }
        }
        XCTAssertEqual(current(session, plane), jobs.map(\.workKind))
        XCTAssertTrue(current(UUID(), plane).isEmpty)
        XCTAssertEqual(current(session, UUID()), [.promotion])
        XCTAssertEqual(current(session, nil), [.promotion])
        _ = generations.advance(.source)
        XCTAssertEqual(current(session, plane), [.destination, .detail, .promotion, .transitionImageCompletion])
        _ = generations.advance(.destination)
        XCTAssertEqual(current(session, plane), [.detail, .promotion, .transitionImageCompletion])
        generations.invalidateContent()
        XCTAssertTrue(current(session, plane).isEmpty)
    }
}
