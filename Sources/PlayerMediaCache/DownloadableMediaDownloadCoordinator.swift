import Foundation
import PlayerMedia

@MainActor
protocol DownloadableMediaDownloadDelegate: AnyObject {
    func fileState(forKey key: DownloadableMediaKey) -> DownloadableMediaFileState
    func isInActiveWindow(_ key: DownloadableMediaKey) -> Bool
    func didResolveFile(at location: DownloadableMediaDiskLocation, origin: DownloadableMediaFileOrigin)
    func didStopDownload(forKey key: DownloadableMediaKey)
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
    private(set) var foregroundKey: DownloadableMediaKey?
    private(set) var foregroundWorkKeys = Set<DownloadableMediaKey>()
    private var windowFailures = [DownloadableMediaKey: WindowFailure]()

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

    func isFinalizing(_ key: DownloadableMediaKey) -> Bool {
        scheduler.ongoing[key]?.isFinalizing == true
    }

    func contains(_ key: DownloadableMediaKey) -> Bool {
        scheduler.contains(key)
    }

    func forEachOngoingDescriptor(_ visit: (Descriptor) -> Void) {
        scheduler.ongoing.values.forEach { visit($0.descriptor) }
    }

    func resetWindowFailures() {
        windowFailures.removeAll(keepingCapacity: true)
    }

    func allowsWindowDownload(forKey key: DownloadableMediaKey) -> Bool {
        windowFailures[key]?.canRetry(on: network?.connectionID) ?? true
    }

    func windowDownloadFailure(forKey key: DownloadableMediaKey) -> (descriptor: Descriptor, reason: PlayerMediaFileResolver.Failure)? {
        guard let failure = windowFailures[key], !failure.canRetry(on: network?.connectionID),
              !scheduler.contains(key), demand[key]?.files.isEmpty != false,
              let descriptor = planner.playbackDescriptor(forKey: key),
              delegate?.isInActiveWindow(key) == true,
              delegate?.fileState(forKey: key) == .missing else { return nil }
        switch failure {
        case .transport: return (descriptor, .transport)
        case .unavailable: return (descriptor, .unavailable)
        case .suppressed: return nil
        }
    }

    func recordCorruptDownload(forKey key: DownloadableMediaKey) {
        recordWindowFailure(.suppressed, forKey: key)
    }

    private func recordWindowFailure(_ failure: WindowFailure, forKey key: DownloadableMediaKey) {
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

    func retainForegroundWork(in keys: Set<DownloadableMediaKey>) {
        if let foregroundKey, !keys.contains(foregroundKey) { self.foregroundKey = nil }
        foregroundWorkKeys.formIntersection(keys)
        updatePriorities()
    }

    func selectForeground(_ key: DownloadableMediaKey) {
        foregroundKey = key
        foregroundWorkKeys.formIntersection([key])
        updatePriorities()
    }

    func beginForegroundWork(forKey key: DownloadableMediaKey) {
        foregroundWorkKeys.insert(key)
        updatePriorities()
    }

    func finishForegroundWork(forKey key: DownloadableMediaKey) {
        if foregroundWorkKeys.remove(key) != nil { updatePriorities() }
    }

    func enqueueDemand(_ descriptor: Descriptor, key: DownloadableMediaKey) {
        if scheduler.ongoing[key] != nil {
            scheduler.updatePriority(priority(forKey: key), for: key, newDemand: true)
        }
        scheduler.enqueue(descriptor, key: key, foreground: true)
    }

    private func hasDemand(_ key: DownloadableMediaKey) -> Bool {
        demand[key]?.needsDownload == true
    }

    private func isNeeded(_ key: DownloadableMediaKey) -> Bool {
        hasDemand(key) || delegate?.isInActiveWindow(key) == true
    }

    private func priority(forKey key: DownloadableMediaKey) -> Float {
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
            eligibility: { key, _ in
                let demanded = hasDemand(key)
                guard demanded || delegate?.isInActiveWindow(key) == true else { return .discard }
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
            if failure.canRetry(on: network?.connectionID), isNeeded(key) {
                scheduler.requeue(key, foreground: hasDemand(key) || foregroundKey == key)
                startIfNeeded()
                return
            }
            stop(key: key, id: id, failure: failure)
            return
        }

#if !os(iOS)
        guard isNeeded(key) else {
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
            window.collectionId == descriptor.collectionId
                && Set(planner.fileNames(for: descriptor)).isSubset(of: window.fileNames)
        } ?? false
        guard isProtected || hasDemand(key) else {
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

    private func stop(key: DownloadableMediaKey, id: UUID, failure: WindowFailure? = nil) {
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

    private func publishWindowFailure(forKey key: DownloadableMediaKey) {
        guard let failed = windowDownloadFailure(forKey: key) else { return }
        files.publisher.notificationCenter.post(name: .downloadableMediaWindowDownloadDidFail, object: failed.descriptor)
    }
#endif

    func discardPending(forKey key: DownloadableMediaKey) {
        scheduler.removePending(key)
        finishForegroundWork(forKey: key)
    }

    func cancelPrefetches(where matches: (DownloadableMediaKey, Descriptor) -> Bool) {
        cancelAll { key, descriptor in
            matches(key, descriptor) && !hasDemand(key)
        }
    }

    func cancelAll(where shouldCancel: (DownloadableMediaKey, Descriptor) -> Bool) {
        scheduler.removePending(where: shouldCancel)
        let keys = scheduler.ongoing.compactMap { key, download in
            shouldCancel(key, download.descriptor) ? key : nil
        }
        keys.forEach(cancel)
    }

    @discardableResult
    func cancelIfUnneeded(_ key: DownloadableMediaKey) -> Bool {
        guard !hasDemand(key) else { return false }
        if foregroundKey == key { foregroundKey = nil }
        finishForegroundWork(forKey: key)
        if delegate?.isInActiveWindow(key) == true {
            updatePriorities()
        } else {
            scheduler.removePending(key)
            cancel(key)
        }
        return true
    }

    private func cancel(_ key: DownloadableMediaKey) {
        guard let download = scheduler.ongoing[key], !download.isCancelling else { return }
        delegate?.didStopDownload(forKey: key)
        scheduler.cancel(key) { [weak self] descriptor in
            guard let self else { return }
            if self.isNeeded(key) {
                self.scheduler.enqueue(descriptor, key: key, foreground: self.hasDemand(key))
            }
            self.startIfNeeded()
        }
    }
}
