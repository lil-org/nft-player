import Foundation
import PlayerMedia

@MainActor
protocol DownloadableMediaDownloadDelegate: AnyObject {
    func fileState(forKey key: String) -> DownloadableMediaFileState
    func isDescriptorInActiveWindow(_ descriptor: PlayerMediaDescriptor) -> Bool
    func didResolveFile(at location: DownloadableMediaDiskLocation, origin: DownloadableMediaFileOrigin)
    func didStopDownload(forKey key: String)
}

@MainActor
final class DownloadableMediaDownloadCoordinator {
    typealias Descriptor = PlayerMediaDescriptor

    private enum WindowFailure {
        case transport(connectionID: UUID?)
        case unavailable
        case suppressed

        func canRetry(on connectionID: UUID?) -> Bool {
            guard case let .transport(previous) = self, let connectionID else { return false }
            return connectionID != previous
        }
    }

    weak var delegate: (any DownloadableMediaDownloadDelegate)?
    private let demand: DownloadableMediaDemand
    private let scheduler: DownloadableMediaDownloadScheduler
    private let planner: DownloadableMediaWindowPlanner
    private let store: DownloadableMediaDiskStore
    private let eviction: DownloadableMediaEviction
    private let files: DownloadableMediaAvailabilityCoordinator
    private let network: PlayerMediaNetwork?
    private(set) var foregroundKey: String?
    private(set) var foregroundWorkKeys = Set<String>()
    private var windowFailures = [String: WindowFailure]()

    init(
        downloader: any DownloadableMediaDownloading,
        planner: DownloadableMediaWindowPlanner,
        store: DownloadableMediaDiskStore,
        eviction: DownloadableMediaEviction,
        demand: DownloadableMediaDemand,
        files: DownloadableMediaAvailabilityCoordinator,
        network: PlayerMediaNetwork?
    ) {
        self.demand = demand
        scheduler = DownloadableMediaDownloadScheduler(
            downloader: downloader, stagingRoot: store.layout.stagingRoot, demand: demand
        )
        self.planner = planner
        self.store = store
        self.eviction = eviction
        self.files = files
        self.network = network
    }

    func isFinalizing(_ key: String) -> Bool {
        scheduler.ongoing[key]?.isFinalizing == true
    }

    func contains(_ key: String) -> Bool {
        scheduler.contains(key)
    }

    func forEachOngoingDescriptor(_ visit: (Descriptor) -> Void) {
        scheduler.ongoing.values.forEach { visit($0.descriptor) }
    }

    func resetWindowFailures() {
        windowFailures.removeAll(keepingCapacity: true)
    }

    func allowsWindowDownload(forKey key: String) -> Bool {
        windowFailures[key]?.canRetry(on: network?.connectionID) ?? true
    }

    func windowDownloadFailure(forKey key: String) -> (descriptor: Descriptor, reason: PlayerMediaFileResolver.Failure)? {
        guard let failure = windowFailures[key], !failure.canRetry(on: network?.connectionID),
              !scheduler.contains(key), demand[key]?.files.isEmpty != false,
              let descriptor = planner.playbackDescriptor(forKey: key),
              delegate?.isDescriptorInActiveWindow(descriptor) == true,
              delegate?.fileState(forKey: key) == .missing else { return nil }
        switch failure {
        case .transport: return (descriptor, .transport)
        case .unavailable: return (descriptor, .unavailable)
        case .suppressed: return nil
        }
    }

    func recordCorruptDownload(forKey key: String) {
        recordWindowFailure(.suppressed, forKey: key)
    }

    private func recordWindowFailure(_ failure: WindowFailure, forKey key: String) {
        guard planner.hasActivePlayback, planner.activeWindow?.allowedKeys.contains(key) == true else { return }
        windowFailures[key] = failure
    }

    func enqueueWindow(_ descriptors: [Descriptor]) {
        let keys = descriptors.map(planner.key(for:))
        for (key, descriptor) in zip(keys, descriptors) where allowsWindowDownload(forKey: key) {
            if delegate?.fileState(forKey: key) == .missing {
                scheduler.enqueue(descriptor, key: key, foreground: false)
            }
        }
        scheduler.reorder(preferredKeys: keys, hasDemand: hasDemand)
        startIfNeeded()
    }

    func resetForeground() {
        foregroundKey = nil
        foregroundWorkKeys.removeAll()
    }

    func retainForegroundWork(in keys: Set<String>) {
        if let foregroundKey, !keys.contains(foregroundKey) { self.foregroundKey = nil }
        foregroundWorkKeys.formIntersection(keys)
        updatePriorities()
    }

    func selectForeground(_ key: String) {
        foregroundKey = key
        foregroundWorkKeys.formIntersection([key])
        updatePriorities()
    }

    func beginForegroundWork(forKey key: String) {
        foregroundWorkKeys.insert(key)
        updatePriorities()
    }

    func finishForegroundWork(forKey key: String) {
        if foregroundWorkKeys.remove(key) != nil { updatePriorities() }
    }

    func enqueueDemand(_ descriptor: Descriptor, key: String) {
        if scheduler.ongoing[key] != nil {
            scheduler.updatePriority(priority(forKey: key), for: key, newDemand: true)
        }
        scheduler.enqueue(descriptor, key: key, foreground: true)
    }

    private func hasDemand(_ key: String) -> Bool {
        demand[key]?.needsDownload == true
    }

    private func isNeeded(_ descriptor: Descriptor, key: String) -> Bool {
        hasDemand(key) || delegate?.isDescriptorInActiveWindow(descriptor) == true
    }

    private func priority(forKey key: String) -> Float {
        if foregroundKey == key || hasDemand(key) { return 1 }
        return foregroundWorkKeys.isEmpty ? 0.5 : 0
    }

    func updatePriorities() {
        for key in scheduler.ongoing.keys {
            scheduler.updatePriority(priority(forKey: key), for: key)
        }
    }

    func startIfNeeded() {
        if scheduler.needsSlot(for: foregroundWorkKeys),
           let descriptors = planner.work?.downloadDescriptors {
            for descriptor in descriptors.reversed() {
                let key = planner.key(for: descriptor)
                guard scheduler.ongoing[key] != nil, key != foregroundKey, !hasDemand(key) else { continue }
                cancel(key)
                break
            }
        }
        scheduler.startIfNeeded(
            connectionID: network?.connectionID,
            foregroundKey: foregroundKey.flatMap { foregroundWorkKeys.contains($0) ? $0 : nil },
            eligibility: { key, descriptor in
                let demanded = hasDemand(key)
                guard demanded || delegate?.isDescriptorInActiveWindow(descriptor) == true else { return .discard }
                if !foregroundWorkKeys.isEmpty && key != foregroundKey && !demanded { return .wait }
                return delegate?.fileState(forKey: key) == .blocked ? .wait : .start
            },
            priority: priority(forKey:),
            prepare: { [weak self] descriptor, id in
                await self?.prepareDownload(descriptor, id: id) == true
            }
        ) { [weak self] descriptor, id, result, seconds in
            await self?.finish(descriptor, id: id, result: result, seconds: seconds)
        }
    }

    private func prepareDownload(_ descriptor: Descriptor, id: UUID) async -> Bool {
        let location = planner.location(for: descriptor)
        let key = location.key
        if store.fileGeneration(for: location.mediaURL) != nil {
            await files.refreshAvailability(at: location, publishDiscovery: true)
        }
        guard !Task.isCancelled, let delegate else { return false }
        switch delegate.fileState(forKey: key) {
        case .missing:
            return true
        case .blocked:
            scheduler.requeue(key, foreground: hasDemand(key))
        case .available:
            guard scheduler.finish(key: key, id: id) else { return false }
            eviction.touch(descriptor)
            delegate.didResolveFile(at: location, origin: .cachedFile)
        }
        startIfNeeded()
        return false
    }

    private func finish(
        _ descriptor: Descriptor,
        id: UUID,
        result: DownloadableMediaDownloadResult,
        seconds: TimeInterval
    ) async {
        let key = planner.key(for: descriptor)
        guard let download = scheduler.ongoing[key], download.id == id, !download.isCancelling else {
            if case let .success(stagedURL, _) = result {
                await store.discardStagedFile(at: stagedURL)
            }
            return
        }

        guard case let .success(stagedURL, sourceURL) = result else {
            let failure: WindowFailure
            switch result {
            case .failure(.transport): failure = .transport(connectionID: download.connectionID)
            case .failure(.cancelled): failure = .suppressed
            default: failure = .unavailable
            }
            if failure.canRetry(on: network?.connectionID), isNeeded(descriptor, key: key) {
                scheduler.requeue(key, foreground: hasDemand(key) || foregroundKey == key)
                startIfNeeded()
                return
            }
            stop(key: key, id: id, failure: failure)
            return
        }

#if !os(iOS)
        guard isNeeded(descriptor, key: key) else {
            guard scheduler.finish(key: key, id: id) else { return }
            finishForegroundWork(forKey: key)
            await store.discardStagedFile(at: stagedURL)
            startIfNeeded()
            return
        }
#endif
        let location = planner.location(for: descriptor)
        scheduler.markFinalizing(key)
#if os(iOS) || os(macOS)
        store.cancelPrune()
#endif
        let finalization = await store.finalizeDownload(at: stagedURL, location: location, sourceURL: sourceURL)
        if finalization.succeeded {
            network?.recordTransfer(bytes: finalization.cacheBytes, seconds: seconds)
        }
        guard await files.commit(finalization, at: location) else {
            stop(key: key, id: id, failure: .unavailable)
            return
        }
#if os(tvOS) || os(visionOS)
        let isProtected = planner.activeWindow.map { window in
            store.layout.sharesDirectory(window.collectionId, descriptor.collectionId)
                && Set(planner.fileNames(for: descriptor)).isSubset(of: window.fileNames)
        } ?? false
        guard isProtected || hasDemand(key) || demand.hasLease(atPath: location.mediaPath, in: planner) else {
            files.forgetFile(forKey: key)
            if let generation = finalization.fileGeneration {
                eviction.removeFinalizedFile(descriptor, generation: generation)
            }
            stop(key: key, id: id)
            return
        }
#endif
        guard scheduler.finish(key: key, id: id) else { return }
        windowFailures.removeValue(forKey: key)
        files.publisher.post(.becameAvailable, scope: .file(location.mediaURL))
        delegate?.didResolveFile(at: location, origin: .freshDownload)
        startIfNeeded()
    }

    private func stop(key: String, id: UUID, failure: WindowFailure? = nil) {
        guard scheduler.finish(key: key, id: id) else { return }
        if let failure { recordWindowFailure(failure, forKey: key) }
        delegate?.didStopDownload(forKey: key)
        finishForegroundWork(forKey: key)
        startIfNeeded()
#if os(iOS)
        if failure != nil { publishWindowFailure(forKey: key) }
#endif
    }

#if os(iOS)
    func connectionDidEnd(_ connectionID: UUID) {
        for (key, failure) in windowFailures where failure.canRetry(on: connectionID) {
            publishWindowFailure(forKey: key)
        }
    }

    private func publishWindowFailure(forKey key: String) {
        guard let failed = windowDownloadFailure(forKey: key) else { return }
        files.publisher.notificationCenter.post(name: .downloadableMediaWindowDownloadDidFail, object: failed.descriptor)
    }
#endif

    func discardPending(forKey key: String) {
        scheduler.removePending(key)
        finishForegroundWork(forKey: key)
    }

    func cancelPrefetches(where matches: (String, Descriptor) -> Bool) {
        cancelAll { key, descriptor in
            matches(key, descriptor) && !hasDemand(key)
        }
    }

    func cancelAll(where shouldCancel: (String, Descriptor) -> Bool) {
        scheduler.removePending(where: shouldCancel)
        let keys = scheduler.ongoing.compactMap { key, download in
            shouldCancel(key, download.descriptor) ? key : nil
        }
        keys.forEach(cancel)
    }

    @discardableResult
    func cancelIfUnneeded(_ descriptor: Descriptor, key: String) -> Bool {
        guard !hasDemand(key) else { return false }
        if foregroundKey == key { foregroundKey = nil }
        finishForegroundWork(forKey: key)
        if delegate?.isDescriptorInActiveWindow(descriptor) == true {
            updatePriorities()
        } else {
            scheduler.removePending(key)
            cancel(key)
        }
        return true
    }

    private func cancel(_ key: String) {
        guard let download = scheduler.ongoing[key], !download.isCancelling else { return }
        delegate?.didStopDownload(forKey: key)
        scheduler.cancel(key) { [weak self] descriptor in
            guard let self else { return }
            if self.isNeeded(descriptor, key: key) {
                self.scheduler.enqueue(descriptor, key: key, foreground: self.hasDemand(key))
            }
            self.startIfNeeded()
        }
    }
}
