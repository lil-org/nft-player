#if DEBUG && (os(iOS) || os(macOS))
import Foundation
@_spi(Testing) @testable import PlayerMediaCache

nonisolated struct ControlledCountWaiter: Sendable {
    let count: Int
    let signal = DownloadableMediaAsyncRequest<Void>()

    func wait() async {
        await withTaskCancellationHandler {
            await signal.wait()
        } onCancel: {
            signal.cancel(returning: ())
        }
    }

    static func resume(_ waiters: inout [Self], through count: Int) {
        waiters.removeAll { waiter in
            guard waiter.count <= count else { return false }
            waiter.signal.finish(())
            return true
        }
    }
}

actor ControlledDownloadableMediaAsyncGate {
    private struct Waiter {
        let id: UUID
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private var isPaused = false
    private var isOpen = false
    private var pauseWaiter: Waiter?
    private var pausedWaiters = [Waiter]()

    func pause() async {
        isPaused = true
        pausedWaiters.forEach { $0.request.finish(()) }
        pausedWaiters.removeAll()
        guard !isOpen else { return }
        let waiter = Waiter(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<Void>()
        )
        pauseWaiter = waiter
        defer {
            if pauseWaiter?.id == waiter.id {
                pauseWaiter = nil
            }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func waitUntilPaused() async {
        guard !isPaused else { return }
        let waiter = Waiter(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<Void>()
        )
        pausedWaiters.append(waiter)
        defer {
            pausedWaiters.removeAll { $0.id == waiter.id }
        }
        await withTaskCancellationHandler {
            await waiter.request.wait()
        } onCancel: {
            waiter.request.cancel(returning: ())
        }
    }

    func resume() {
        isOpen = true
        pauseWaiter?.request.finish(())
        pauseWaiter = nil
    }
}

nonisolated func waitForControlledTaskValue<Value: Sendable>(
    _ task: Task<Value, Never>,
    event: String,
    timeout: Duration = .seconds(2)
) async throws -> Value {
    try await waitForControlledEvent(event, timeout: timeout) {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

nonisolated struct ControlledEventTimeoutError:
    Error, CustomStringConvertible, Sendable {
    let event: String

    var description: String {
        "Timed out waiting for \(event)"
    }
}

nonisolated func waitForControlledEvent<Value: Sendable>(
    _ event: String,
    timeout: Duration = .seconds(2),
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask {
            try await operation()
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw ControlledEventTimeoutError(event: event)
        }
        guard let value = try await group.next() else {
            throw ControlledEventTimeoutError(event: event)
        }
        group.cancelAll()
        return value
    }
}
#endif
