// ∅ 2026 lil org

import XCTest
@testable import PlayerSync

@MainActor
final class PlayerPresentationRequestGateTests: XCTestCase {

    func testCancellationRejectsStagingWithoutEffects() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()

        gate.cancel()
        let didStage = gate.stage(
            request,
            present: { recorder.events.append("present") },
            persist: { recorder.events.append("persist") }
        )
        await PlayerPersistenceUpdates.flush()

        XCTAssertFalse(didStage)
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testSupersededRequestIsRejected() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let firstRequest = gate.begin()
        let secondRequest = gate.begin()

        let didStageFirst = gate.stage(
            firstRequest,
            present: { recorder.events.append("present-first") },
            persist: { recorder.events.append("persist-first") }
        )
        let didStageSecond = gate.stage(
            secondRequest,
            present: { recorder.events.append("present-second") },
            persist: { recorder.events.append("persist-second") }
        )
        secondRequest.didPresent()
        await PlayerPersistenceUpdates.flush()

        XCTAssertFalse(didStageFirst)
        XCTAssertTrue(didStageSecond)
        XCTAssertEqual(recorder.events, ["present-second", "persist-second"])
    }

    func testCompletedResolutionRejectsCapturedRequest() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        let resolution = gate.resolutionForPendingRequest()

        resolution?(true)
        let didStage = gate.stage(
            request,
            present: { recorder.events.append("present") },
            persist: { recorder.events.append("persist") }
        )
        await PlayerPersistenceUpdates.flush()

        XCTAssertFalse(didStage)
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testCompletedResolutionPreservesReplacementRequest() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        _ = gate.begin()
        let resolution = gate.resolutionForPendingRequest()
        let replacementRequest = gate.begin()

        resolution?(true)
        let didStage = gate.stage(
            replacementRequest,
            present: { recorder.events.append("present") },
            persist: { recorder.events.append("persist") }
        )
        replacementRequest.didPresent()
        await PlayerPersistenceUpdates.flush()

        XCTAssertTrue(didStage)
        XCTAssertEqual(recorder.events, ["present", "persist"])
    }

    func testCompletedResolutionCancelsCapturedRequestOnce() {
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        let resolution = gate.resolutionForPendingRequest {
            recorder.events.append("cancel")
        }

        resolution?(true)
        resolution?(true)

        XCTAssertFalse(gate.isPending(request))
        XCTAssertEqual(recorder.events, ["cancel"])
    }

    func testCancelledResolutionDoesNotCancelCapturedRequest() {
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        let resolution = gate.resolutionForPendingRequest {
            recorder.events.append("cancel")
        }

        resolution?(false)

        XCTAssertTrue(gate.isPending(request))
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testSupersededResolutionDoesNotRunCancellationHook() {
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        _ = gate.begin()
        let resolution = gate.resolutionForPendingRequest {
            recorder.events.append("cancel")
        }
        let replacementRequest = gate.begin()

        resolution?(true)

        XCTAssertTrue(gate.isPending(replacementRequest))
        XCTAssertTrue(recorder.events.isEmpty)
    }

    func testDeferredPresentationRunsAfterCancelledResolution() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        let resolution = gate.resolutionForPendingRequest()

        XCTAssertTrue(
            gate.stage(
                request,
                present: { recorder.events.append("present") },
                persist: { recorder.events.append("persist") }
            )
        )
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertFalse(gate.isAwaitingPresentation)

        resolution?(false)
        XCTAssertTrue(gate.isAwaitingPresentation)
        XCTAssertFalse(request.isPresented)
        request.didPresent()
        XCTAssertFalse(gate.isAwaitingPresentation)
        XCTAssertTrue(request.isPresented)
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(recorder.events, ["present", "persist"])
    }

    func testDeferredPresentationIsDroppedAfterCompletedResolution() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        let resolution = gate.resolutionForPendingRequest()

        XCTAssertTrue(
            gate.stage(
                request,
                present: { recorder.events.append("present") },
                persist: { recorder.events.append("persist") },
                discard: { recorder.events.append("discard") }
            )
        )
        resolution?(true)
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(recorder.events, ["discard"])
    }

    func testDeferredPresentationRunsDiscardWhenCancelled() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        _ = gate.resolutionForPendingRequest()

        XCTAssertTrue(
            gate.stage(
                request,
                present: { recorder.events.append("present") },
                persist: { recorder.events.append("persist") },
                discard: { recorder.events.append("discard") }
            )
        )

        gate.cancel()
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(recorder.events, ["discard"])
    }

    func testSupersedingRequestDiscardsDeferredPresentation() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        _ = gate.resolutionForPendingRequest()

        XCTAssertTrue(
            gate.stage(
                request,
                present: { recorder.events.append("present") },
                persist: { recorder.events.append("persist") },
                discard: { recorder.events.append("discard") }
            )
        )

        _ = gate.begin()
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(recorder.events, ["discard"])
    }

    func testDeferredRequestCanOnlyStageOnce() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        let resolution = gate.resolutionForPendingRequest()

        XCTAssertTrue(
            gate.stage(
                request,
                present: { recorder.events.append("present") },
                persist: { recorder.events.append("persist") }
            )
        )
        XCTAssertFalse(
            gate.stage(
                request,
                present: { recorder.events.append("present-again") },
                persist: { recorder.events.append("persist-again") }
            )
        )
        resolution?(false)
        request.didPresent()
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(recorder.events, ["present", "persist"])
    }

    func testReadyRequestCanOnlyStageOnce() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()

        let didStageFirst = gate.stage(
            request,
            present: { recorder.events.append("present") },
            persist: { recorder.events.append("persist") }
        )
        let didStageSecond = gate.stage(
            request,
            present: { recorder.events.append("present-again") },
            persist: { recorder.events.append("persist-again") }
        )
        request.didPresent()
        await PlayerPersistenceUpdates.flush()

        XCTAssertTrue(didStageFirst)
        XCTAssertFalse(didStageSecond)
        XCTAssertEqual(recorder.events, ["present", "persist"])
    }

    func testOnlyFirstConfirmationReleasesPersistence() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()

        XCTAssertTrue(
            gate.stage(
                request,
                present: { recorder.events.append("present") },
                persist: { recorder.events.append("persist") }
            )
        )
        await PlayerPersistenceUpdates.flush()
        XCTAssertEqual(recorder.events, ["present"])
        request.didPresent()
        request.didPresent()
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(recorder.events, ["present", "persist"])
    }

    func testBackOrReplacementDropsReadyOpeningAndEarlyPageUpdates() async {
        for replace in [false, true] {
            let gate = PlayerPresentationRequestGate()
            let recorder = PlayerPresentationRecorder()
            let request = gate.begin()
            gate.stage(request, present: {}, persist: { recorder.events.append("opening") })
            request.enqueueWhenPresented { recorder.events.append("first page") }
            if replace {
                _ = gate.begin()
            } else {
                gate.cancel()
            }
            XCTAssertFalse(gate.isAwaitingPresentation)
            request.didPresent()
            XCTAssertFalse(request.isPresented)
            request.enqueueWhenPresented { recorder.events.append("teardown") }
            await PlayerPersistenceUpdates.flush()
            XCTAssertTrue(recorder.events.isEmpty)
        }
    }

    func testConfirmedOpeningPrecedesBufferedAndSubsequentPages() async {
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let request = gate.begin()
        request.didPresent()
        gate.stage(request, present: {
            request.enqueueWhenPresented { recorder.events.append("first page") }
        }, persist: { recorder.events.append("opening") })
        await PlayerPersistenceUpdates.flush()
        XCTAssertTrue(recorder.events.isEmpty)

        request.didPresent()
        gate.cancel()
        XCTAssertTrue(request.isPresented)
        request.enqueueWhenPresented { recorder.events.append("last page") }
        await PlayerPersistenceUpdates.flush()
        XCTAssertEqual(recorder.events, ["opening", "first page", "last page"])
    }

    func testCommittedPersistenceRunsInFIFOOrder() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let blocker = PlayerPresentationPersistenceBlocker()

        let firstRequest = gate.begin()
        XCTAssertTrue(
            gate.stage(
                firstRequest,
                present: { recorder.events.append("present-first") },
                persist: {
                    await blocker.wait()
                    recorder.events.append("persist-first")
                }
            )
        )

        firstRequest.didPresent()
        let secondRequest = gate.begin()
        XCTAssertTrue(
            gate.stage(
                secondRequest,
                present: { recorder.events.append("present-second") },
                persist: { recorder.events.append("persist-second") }
            )
        )
        XCTAssertEqual(recorder.events, ["present-first", "present-second"])

        secondRequest.didPresent()
        await blocker.open()
        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(
            recorder.events,
            ["present-first", "present-second", "persist-first", "persist-second"]
        )
    }

    func testNestedPresentationPreservesConfirmedWriteOrder() async {
        await PlayerPersistenceUpdates.flush()
        let gate = PlayerPresentationRequestGate()
        let recorder = PlayerPresentationRecorder()
        let firstRequest = gate.begin()

        XCTAssertTrue(
            gate.stage(
                firstRequest,
                present: {
                    recorder.events.append("present-first")
                    firstRequest.didPresent()
                    let secondRequest = gate.begin()
                    XCTAssertTrue(
                        gate.stage(
                            secondRequest,
                            present: {
                                recorder.events.append("present-second")
                                secondRequest.didPresent()
                            },
                            persist: { recorder.events.append("persist-second") }
                        )
                    )
                },
                persist: { recorder.events.append("persist-first") }
            )
        )
        XCTAssertEqual(recorder.events, ["present-first", "present-second"])

        await PlayerPersistenceUpdates.flush()

        XCTAssertEqual(
            recorder.events,
            ["present-first", "present-second", "persist-first", "persist-second"]
        )
    }
}

@MainActor
private final class PlayerPresentationRecorder {
    var events = [String]()
}

private actor PlayerPresentationPersistenceBlocker {
    private var isOpen = false
    private var continuations = [CheckedContinuation<Void, Never>]()

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let waitingContinuations = continuations
        continuations.removeAll()
        waitingContinuations.forEach { $0.resume() }
    }
}
