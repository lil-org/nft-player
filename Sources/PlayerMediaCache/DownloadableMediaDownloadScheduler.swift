import Foundation
import PlayerMedia

@MainActor
final class DownloadableMediaDownloadScheduler {
    typealias Descriptor = PlayerMediaDescriptor

    enum Eligibility {
        case start, wait, discard
    }

    struct Download {
        let descriptor: Descriptor
        let id: UUID
        let connectionID: UUID?
        let operation: Task<Void, Never>
        var priority: Float
        var priorityRevision: UInt64 = 0
        var isFinalizing = false
        var isCancelling = false
    }

    static let maximumConcurrentDownloads = 4

    private let downloader: any DownloadableMediaDownloading
    private let stagingRoot: URL
    private let demand: DownloadableMediaDemand
    private var pending = DownloadableMediaPendingQueue()
    private(set) var ongoing = [DownloadableMediaKey: Download]()

    init(downloader: any DownloadableMediaDownloading, stagingRoot: URL, demand: DownloadableMediaDemand) {
        self.downloader = downloader
        self.stagingRoot = stagingRoot
        self.demand = demand
    }

    func contains(_ key: DownloadableMediaKey) -> Bool {
        pending.contains(key) || ongoing[key] != nil
    }

    func needsSlot(for foregroundKeys: Set<DownloadableMediaKey>) -> Bool {
        ongoing.count == Self.maximumConcurrentDownloads
            && foregroundKeys.contains(where: pending.contains)
            && !ongoing.values.contains { $0.isCancelling || $0.isFinalizing }
    }

    func enqueue(_ descriptor: Descriptor, key: DownloadableMediaKey, foreground: Bool) {
        guard ongoing[key] == nil else { return }
        if pending.enqueue(descriptor, forKey: key, at: foreground ? .front : .back) {
            demand.acquire(descriptor, key: key) { $0.downloading = true }
        }
    }

    func reorder(preferredKeys: [DownloadableMediaKey], hasDemand: (DownloadableMediaKey) -> Bool) {
        guard !pending.entries.isEmpty else { return }
        let priority = Set(pending.entries.lazy.map(\.key).filter(hasDemand))
        pending.reorder(priorityKeys: priority, preferredKeys: preferredKeys)
    }

    func startIfNeeded(
        connectionID: UUID?,
        foregroundKey: DownloadableMediaKey?,
        eligibility: (DownloadableMediaKey, Descriptor) -> Eligibility,
        priority: (DownloadableMediaKey) -> Float,
        prepare: @escaping @MainActor (Descriptor, UUID) async -> Bool,
        completed: @escaping @MainActor (Descriptor, UUID, DownloadableMediaDownloadResult, TimeInterval) async -> Void
    ) {
        guard ongoing.count < Self.maximumConcurrentDownloads else { return }
        if let foregroundKey { pending.promote(foregroundKey) }
        for entry in pending.entries {
            let descriptor = entry.descriptor
            let key = entry.key
            switch eligibility(key, descriptor) {
            case .wait: continue
            case .discard:
                removePending(key)
                continue
            case .start: break
            }
            let request = DownloadableMediaDownloadRequest(
                id: UUID(), sourceURL: descriptor.url, priority: priority(key), stagingRoot: stagingRoot
            )
            let operation = Task { [downloader] in
                guard !Task.isCancelled, await prepare(descriptor, request.id) else { return }
                let start = ProcessInfo.processInfo.systemUptime
                let result = await downloader.download(request)
                await completed(descriptor, request.id, result, ProcessInfo.processInfo.systemUptime - start)
            }
            pending.remove(forKey: key)
            ongoing[key] = Download(
                descriptor: descriptor, id: request.id, connectionID: connectionID,
                operation: operation, priority: request.priority
            )
            if ongoing.count == Self.maximumConcurrentDownloads { break }
        }
    }

    func requeue(_ key: DownloadableMediaKey, foreground: Bool) {
        guard let download = ongoing.removeValue(forKey: key) else { return }
        pending.enqueue(download.descriptor, forKey: key, at: foreground ? .front : .back)
    }

    func updatePriority(_ priority: Float, for key: DownloadableMediaKey, newDemand: Bool = false) {
        guard var download = ongoing[key], newDemand || download.priority != priority else { return }
        download.priority = priority
        download.priorityRevision &+= 1
        ongoing[key] = download
        let revision = download.priorityRevision
        let id = download.id
        Task { await downloader.setPriority(priority, for: id, revision: revision) }
    }

    func markFinalizing(_ key: DownloadableMediaKey) {
        ongoing[key]?.isFinalizing = true
    }

    func removePending(_ key: DownloadableMediaKey) {
        if pending.remove(forKey: key) != nil { demand.release(key) { $0.downloading = false } }
    }

    func removePending(where shouldRemove: (DownloadableMediaKey, Descriptor) -> Bool) {
        for removed in pending.removeAll(where: { shouldRemove($0.key, $0.descriptor) }) {
            demand.release(removed.key) { $0.downloading = false }
        }
    }

    func finish(key: DownloadableMediaKey, id: UUID) -> Bool {
        guard let download = ongoing[key], download.id == id else { return false }
        ongoing.removeValue(forKey: key)
        demand.release(key) { $0.downloading = false }
        return true
    }

    func cancel(_ key: DownloadableMediaKey, completion: @escaping @MainActor (Descriptor) -> Void) {
        guard let download = ongoing[key], !download.isCancelling, !download.isFinalizing else { return }
        ongoing[key]?.isCancelling = true
        download.operation.cancel()
        Task {
            await downloader.cancel(requestID: download.id)
            guard finish(key: key, id: download.id) else { return }
            completion(download.descriptor)
        }
    }
}
