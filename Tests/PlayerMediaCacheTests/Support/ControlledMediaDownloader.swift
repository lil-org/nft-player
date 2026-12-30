#if DEBUG && (os(iOS) || os(macOS))
import Foundation
@_spi(Testing) @testable import PlayerMediaCache

nonisolated struct ControlledDownloadableMediaDownloaderSnapshot:
    Sendable {
    let startedRequestIDs: [UUID]
    let activeRequestIDs: Set<UUID>
    let cancelledRequestIDs: Set<UUID>
    let priorityEvents: [ControlledDownloadableMediaPriorityEvent]

    var activeRequestCount: Int {
        activeRequestIDs.count
    }
}

nonisolated struct ControlledDownloadableMediaPriorityEvent:
    Equatable, Sendable {
    let priority: Float
    let requestID: UUID
    let revision: UInt64
    let effectivePriority: Float
    let effectiveRevision: UInt64
}

actor ControlledDownloadableMediaDownloader:
    DownloadableMediaDownloading {

    private struct ActiveRequest {
        let request: DownloadableMediaDownloadRequest
        let continuation:
            CheckedContinuation<DownloadableMediaDownloadResult, Never>
    }

    private struct CancellationWaiter {
        let id: UUID
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private struct PriorityEventWaiter {
        let id: UUID
        let requestID: UUID
        let priority: Float
        let afterRevision: UInt64
        let request:
            DownloadableMediaAsyncRequest<ControlledDownloadableMediaPriorityEvent?>
    }

    private var activeRequests = [UUID: ActiveRequest]()
    private var startedRequests = [DownloadableMediaDownloadRequest]()
    private var cancelledRequestIDs = Set<UUID>()
    private var priorityEvents = [ControlledDownloadableMediaPriorityEvent]()
    private var effectivePriorities = [UUID: (priority: Float, revision: UInt64)]()
    private var startedRequestWaiters = [ControlledCountWaiter]()
    private var priorityUpdateWaiters = [ControlledCountWaiter]()
    private var cancellationWaiters = [UUID: [CancellationWaiter]]()
    private var priorityEventWaiters = [PriorityEventWaiter]()

    func download(
        _ request: DownloadableMediaDownloadRequest
    ) async -> DownloadableMediaDownloadResult {
        guard !Task.isCancelled,
              !cancelledRequestIDs.contains(request.id) else {
            return .failure(.cancelled)
        }
        return await withCheckedContinuation { continuation in
            activeRequests[request.id] = ActiveRequest(
                request: request,
                continuation: continuation
            )
            startedRequests.append(request)
            if effectivePriorities[request.id] == nil {
                effectivePriorities[request.id] = (request.priority, 0)
            }
            ControlledCountWaiter.resume(&startedRequestWaiters, through: startedRequests.count)
        }
    }

    func setPriority(
        _ priority: Float,
        for requestID: UUID,
        revision: UInt64
    ) {
        if let current = effectivePriorities[requestID] {
            if revision >= current.revision {
                effectivePriorities[requestID] = (priority, revision)
            }
        } else {
            effectivePriorities[requestID] = (priority, revision)
        }
        let effective = effectivePriorities[requestID]!
        let event = ControlledDownloadableMediaPriorityEvent(
            priority: priority,
            requestID: requestID,
            revision: revision,
            effectivePriority: effective.priority,
            effectiveRevision: effective.revision
        )
        priorityEvents.append(event)
        ControlledCountWaiter.resume(&priorityUpdateWaiters, through: priorityEvents.count)
        resumePriorityEventWaiters(with: event)
    }

    func cancel(requestID: UUID) {
        guard cancelledRequestIDs.insert(requestID).inserted else { return }
        if let activeRequest = activeRequests.removeValue(forKey: requestID) {
            activeRequest.continuation.resume(returning: .failure(.cancelled))
        }
        cancellationWaiters.removeValue(forKey: requestID)?.forEach {
            $0.request.finish(())
        }
    }

    func cancelAll() {
        for requestID in Array(activeRequests.keys) {
            cancel(requestID: requestID)
        }
    }

    func waitForStartedRequestCount(_ count: Int) async {
        guard startedRequests.count < count else { return }
        let waiter = ControlledCountWaiter(count: count)
        startedRequestWaiters.append(waiter)
        defer { startedRequestWaiters.removeAll { $0.signal === waiter.signal } }
        await waiter.wait()
    }

    func waitForPriorityUpdateCount(_ count: Int) async {
        guard priorityEvents.count < count else { return }
        let waiter = ControlledCountWaiter(count: count)
        priorityUpdateWaiters.append(waiter)
        defer { priorityUpdateWaiters.removeAll { $0.signal === waiter.signal } }
        await waiter.wait()
    }

    func waitForCancellation(of requestID: UUID) async {
        guard !cancelledRequestIDs.contains(requestID) else { return }
        let waiter = CancellationWaiter(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<Void>()
        )
        cancellationWaiters[requestID, default: []].append(waiter)
        defer {
            cancellationWaiters[requestID]?.removeAll { $0.id == waiter.id }
            if cancellationWaiters[requestID]?.isEmpty == true {
                cancellationWaiters.removeValue(forKey: requestID)
            }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func waitForEffectivePriority(
        _ priority: Float,
        requestID: UUID,
        afterRevision: UInt64 = 0
    ) async -> ControlledDownloadableMediaPriorityEvent? {
        if let event = matchingPriorityEvent(
            priority,
            requestID: requestID,
            afterRevision: afterRevision
        ) {
            return event
        }
        let waiter = PriorityEventWaiter(
            id: UUID(),
            requestID: requestID,
            priority: priority,
            afterRevision: afterRevision,
            request: DownloadableMediaAsyncRequest<
                ControlledDownloadableMediaPriorityEvent?
            >()
        )
        priorityEventWaiters.append(waiter)
        defer {
            priorityEventWaiters.removeAll { $0.id == waiter.id }
        }
        return await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: nil)
        }
    }

    func startedRequest(
        at index: Int
    ) -> DownloadableMediaDownloadRequest {
        startedRequests[index]
    }

    func startedRequest(
        for sourceURL: URL
    ) -> DownloadableMediaDownloadRequest? {
        startedRequests.first { $0.sourceURL == sourceURL }
    }

    func latestStartedRequest(
        for sourceURL: URL
    ) -> DownloadableMediaDownloadRequest? {
        startedRequests.last { $0.sourceURL == sourceURL }
    }

    func fail(requestID: UUID, reason: DownloadableMediaDownloadFailure = .transport) {
        activeRequests.removeValue(forKey: requestID)?.continuation.resume(returning: .failure(reason))
    }

    func succeed(requestID: UUID, data: Data) -> Bool {
        guard let activeRequest = activeRequests.removeValue(
            forKey: requestID
        ) else {
            return false
        }
        let stagedURL = activeRequest.request.stagingRoot.appendingPathComponent(
            UUID().uuidString
        )
        do {
            try FileManager.default.createDirectory(
                at: activeRequest.request.stagingRoot,
                withIntermediateDirectories: true
            )
            try data.write(to: stagedURL)
            activeRequest.continuation.resume(
                returning: .success(
                    stagedURL: stagedURL,
                    sourceURL: activeRequest.request.sourceURL
                )
            )
            return true
        } catch {
            activeRequest.continuation.resume(returning: .failure(.staging))
            return false
        }
    }

    func snapshot() -> ControlledDownloadableMediaDownloaderSnapshot {
        ControlledDownloadableMediaDownloaderSnapshot(
            startedRequestIDs: startedRequests.map(\.id),
            activeRequestIDs: Set(activeRequests.keys),
            cancelledRequestIDs: cancelledRequestIDs,
            priorityEvents: priorityEvents
        )
    }

    private func matchingPriorityEvent(
        _ priority: Float,
        requestID: UUID,
        afterRevision: UInt64
    ) -> ControlledDownloadableMediaPriorityEvent? {
        priorityEvents.first {
            $0.requestID == requestID
                && $0.effectivePriority == priority
                && $0.effectiveRevision == $0.revision
                && $0.effectiveRevision > afterRevision
        }
    }

    private func resumePriorityEventWaiters(
        with event: ControlledDownloadableMediaPriorityEvent
    ) {
        var pendingWaiters = [PriorityEventWaiter]()
        for waiter in priorityEventWaiters {
            if event.requestID == waiter.requestID,
               event.effectivePriority == waiter.priority,
               event.effectiveRevision == event.revision,
               event.effectiveRevision > waiter.afterRevision {
                waiter.request.finish(event)
            } else {
                pendingWaiters.append(waiter)
            }
        }
        priorityEventWaiters = pendingWaiters
    }
}
#endif
