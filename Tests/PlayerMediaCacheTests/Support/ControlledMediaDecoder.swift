#if DEBUG && (os(iOS) || os(macOS))
import Foundation
@_spi(Testing) @testable import PlayerMediaCache

actor ControlledDownloadableMediaImageDecoder:
    DownloadableMediaVariantImageDecoding {

    private struct PendingDecode {
        let id: UUID
        let request: DownloadableMediaAsyncRequest<
            DownloadableMediaDecodedImageTransfer?
        >
    }

    private var pendingDecodes = [PendingDecode]()
    private var decodeStartGate: DownloadableMediaAsyncRequest<Void>?
    private var decodeAttemptCountValue = 0
    private var startedVariants = [DownloadableMediaImageDecodeVariant]()
    private var startedFileURLs = [URL]()
    private var decodeAttemptWaiters = [ControlledCountWaiter]()
    private var startedDecodeWaiters = [ControlledCountWaiter]()

    func decode(
        at fileURL: URL,
        variant: DownloadableMediaImageDecodeVariant,
        generation: DownloadableMediaImageDecodeGeneration
    ) async -> DownloadableMediaDecodedImageTransfer? {
        decodeAttemptCountValue += 1
        ControlledCountWaiter.resume(&decodeAttemptWaiters, through: decodeAttemptCountValue)
        if let decodeStartGate {
            await decodeStartGate.wait()
        }
        guard generation.beginIfCurrent() else { return nil }
        let pendingDecode = PendingDecode(
            id: UUID(),
            request: DownloadableMediaAsyncRequest<
                DownloadableMediaDecodedImageTransfer?
            >()
        )
        pendingDecodes.append(pendingDecode)
        startedVariants.append(variant.normalized)
        startedFileURLs.append(fileURL)
        ControlledCountWaiter.resume(&startedDecodeWaiters, through: startedVariants.count)
        defer {
            pendingDecodes.removeAll { $0.id == pendingDecode.id }
        }
        return await withTaskCancellationHandler {
            await pendingDecode.request.wait()
        } onCancel: {
            pendingDecode.request.cancel(returning: nil)
        }
    }

    func waitForStartedDecodeCount(_ count: Int) async {
        guard startedVariants.count < count else { return }
        let waiter = ControlledCountWaiter(count: count)
        startedDecodeWaiters.append(waiter)
        defer { startedDecodeWaiters.removeAll { $0.signal === waiter.signal } }
        await waiter.wait()
    }

    func suspendDecodeStarts() {
        guard decodeStartGate == nil else { return }
        decodeStartGate = DownloadableMediaAsyncRequest<Void>()
    }

    func resumeDecodeStarts() {
        decodeStartGate?.finish(())
        decodeStartGate = nil
    }

    func waitForDecodeAttemptCount(_ count: Int) async {
        guard decodeAttemptCountValue < count else { return }
        let waiter = ControlledCountWaiter(count: count)
        decodeAttemptWaiters.append(waiter)
        defer { decodeAttemptWaiters.removeAll { $0.signal === waiter.signal } }
        await waiter.wait()
    }

    func startedDecodeCount() -> Int {
        startedVariants.count
    }

    func startedDecodeVariants() -> [DownloadableMediaImageDecodeVariant] {
        startedVariants
    }

    func startedDecodeFileURLs() -> [URL] {
        startedFileURLs
    }

    func completeNext(
        with transfer: DownloadableMediaDecodedImageTransfer?
    ) -> Bool {
        guard !pendingDecodes.isEmpty else { return false }
        pendingDecodes.removeFirst().request.finish(transfer)
        return true
    }

    func cancelAll() {
        resumeDecodeStarts()
        let decodes = pendingDecodes
        pendingDecodes.removeAll()
        decodes.forEach { $0.request.cancel(returning: nil) }
    }
}
#endif
