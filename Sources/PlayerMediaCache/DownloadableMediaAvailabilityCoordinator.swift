import Foundation
import PlayerMedia

@MainActor
final class DownloadableMediaAvailabilityCoordinator {
    let publisher: DownloadableMediaAvailabilityPublisher

    private let store: DownloadableMediaDiskStore
    private let eviction: DownloadableMediaEviction
    private(set) var knownFiles = [DownloadableMediaKey: URL]()
    private struct Removal {
        let token: DownloadableMediaFileRemovalToken
        let done = DownloadableMediaAsyncRequest<Void>()
    }
    private var removals = [DownloadableMediaKey: [Removal]]()
    private var windowTask: Task<Void, Never>?
    private var windowGeneration: UInt64 = 0

#if DEBUG
    var beforeCorruptFileRemovalForTesting: (@Sendable () async -> Void)?
#endif
#if DEBUG && (os(iOS) || os(macOS))
    var beforeWindowAvailabilityCommitForTesting: (@Sendable () async -> Void)?
    var beforeDownloadFinalizationCommitForTesting: (@Sendable () async -> Void)?

    func waitForWindowWorkForTesting() async throws {
        while windowTask != nil {
            try Task.checkCancellation()
            await Task.yield()
        }
    }
#endif

    init(
        store: DownloadableMediaDiskStore,
        eviction: DownloadableMediaEviction,
        notificationCenter: NotificationCenter
    ) {
        self.store = store
        self.eviction = eviction
        publisher = DownloadableMediaAvailabilityPublisher(
            layout: store.layout,
            notificationCenter: notificationCenter
        )
    }

    func knownFile(forKey key: DownloadableMediaKey) -> (url: URL, generation: UInt64)? {
        guard let url = knownFiles[key],
              !isRemoving(forKey: key),
              let generation = store.fileGeneration(for: url) else { return nil }
        return (url, generation)
    }

    @discardableResult
    func refreshAvailability(at location: DownloadableMediaDiskLocation, publishDiscovery: Bool = false) async -> Bool {
        let locations = [location]
        while true {
            let snapshot = await store.availabilitySnapshot(for: locations)
            if applySnapshot(snapshot, to: locations, publishDiscoveries: publishDiscovery) {
                return snapshot.availability.availableKeys.contains(location.key)
            }
        }
    }

    func scheduleWindowWork(
        _ plan: DownloadableMediaWindowPlanner.WorkPlan,
        foregroundKey: DownloadableMediaKey,
        prepare: @escaping @MainActor () -> Void,
        apply: @escaping @MainActor () -> Void
    ) {
        cancelScheduledWindowWork()
        let generation = windowGeneration
        prepare()
        windowTask = Task { [weak self, locationsByKey = plan.locationsByKey] in
            guard let self, !Task.isCancelled, generation == windowGeneration else { return }
            let locations = Array(locationsByKey.values)
            while true {
                let snapshot = await store.availabilitySnapshot(
                    for: locations,
                    windowForegroundKey: foregroundKey
                )
#if DEBUG && (os(iOS) || os(macOS))
                if generation == windowGeneration, let pause = beforeWindowAvailabilityCommitForTesting {
                    beforeWindowAvailabilityCommitForTesting = nil
                    await pause()
                }
#endif
                guard !Task.isCancelled, generation == windowGeneration else {
                    await discardWindowSnapshot(snapshot)
                    return
                }
                let applied = applySnapshot(snapshot, to: locations, publishDiscoveries: true) { [self] in
                    windowTask = nil
                    apply()
                }
                if applied { return }
                await discardWindowSnapshot(snapshot)
                guard !Task.isCancelled, generation == windowGeneration else { return }
                prepare()
            }
        }
    }

    func cancelScheduledWindowWork() {
        windowTask?.cancel()
        windowTask = nil
        windowGeneration &+= 1
    }

    private func applySnapshot(
        _ snapshot: DownloadableMediaDiskAvailabilitySnapshot,
        to locations: [DownloadableMediaDiskLocation],
        publishDiscoveries: Bool,
        onCommit: (() -> Void)? = nil
    ) -> Bool {
        store.fileStateRevision.withCurrent(snapshot.mutationGeneration) {
            var discovered = DownloadableMediaAvailabilityPublisher.FileBatch()
            for location in locations {
                guard let available = snapshot.availability.hasFile(forKey: location.key) else { continue }
                if publishDiscoveries, available, knownFiles[location.key] == nil {
                    discovered.insert(location)
                }
                knownFiles[location.key] = available ? location.mediaURL : nil
            }
            if !discovered.keys.isEmpty {
                publisher.post(.becameAvailable, scope: .files(discovered))
            }
            onCommit?()
        }
    }

    private func discardWindowSnapshot(_ snapshot: DownloadableMediaDiskAvailabilitySnapshot) async {
        let missing = snapshot.availability.checkedKeys.subtracting(snapshot.availability.availableKeys)
        let knownURLs = Set(missing.compactMap { knownFiles[$0]?.standardizedFileURL })
        guard !knownURLs.isEmpty else { return }
        if !store.fileStateRevision.withCurrent(snapshot.mutationGeneration, perform: { invalidate(knownURLs) }) {
            await applyRemovedMediaURLs(knownURLs)
        }
    }

    func applyRemovedMediaURLs(_ urls: Set<URL>) async {
        guard !urls.isEmpty else { return }
        let mediaURLs = Set(urls.map(\.standardizedFileURL))
        while true {
            let snapshot = await store.availabilitySnapshot(forMediaURLs: mediaURLs)
            let missing = mediaURLs.subtracting(snapshot.availableURLs)
            let applied = store.fileStateRevision.withCurrent(snapshot.mutationGeneration) {
                invalidate(missing)
            }
            if applied { return }
        }
    }

    private func invalidate(_ urls: Set<URL>) {
        for url in urls {
            let key = DownloadableMediaKey(mediaURL: url)
            if knownFiles[key]?.standardizedFileURL == url { knownFiles[key] = nil }
            publisher.post(.becameUnavailable, scope: .file(url))
        }
    }

    func commit(
        _ finalization: DownloadableMediaDiskFinalization,
        at location: DownloadableMediaDiskLocation
    ) async -> Bool {
        let isCurrent = store.isMutationGenerationCurrent(finalization.mutationGeneration)
        let available = if isCurrent {
            finalization.succeeded
        } else {
            await refreshAvailability(at: location)
        }
#if os(iOS) || os(macOS)
        store.cancelPrune()
#endif
        guard available else {
            if finalization.didRemoveExistingItem {
                await applyRemovedMediaURLs([location.mediaURL])
            } else {
                await refreshAvailability(at: location)
            }
#if os(iOS) || os(macOS)
            eviction.schedulePrune(protecting: location.descriptor)
#endif
            return false
        }
#if DEBUG && (os(iOS) || os(macOS))
        if let pause = beforeDownloadFinalizationCommitForTesting {
            beforeDownloadFinalizationCommitForTesting = nil
            await pause()
        }
#endif
#if os(iOS) || os(macOS)
        defer {
            let addedBytes = isCurrent && !finalization.didRemoveExistingItem ? finalization.cacheBytes : nil
            eviction.schedulePrune(protecting: location.descriptor, addedBytes: addedBytes)
        }
#endif
        let applied = store.fileStateRevision.withCurrent(finalization.mutationGeneration) {
            knownFiles[location.key] = location.mediaURL
        }
        if applied { return true }
        return await refreshAvailability(at: location)
    }

#if os(tvOS) || os(visionOS)
    func forgetFile(forKey key: DownloadableMediaKey) {
        knownFiles[key] = nil
    }
#endif

    func isRemoving(forKey key: DownloadableMediaKey) -> Bool {
        removals[key] != nil
    }

    func cancelRemovals(forKey key: DownloadableMediaKey) {
        removals[key]?.forEach { $0.token.cancel() }
    }

    func cancelAllRemovals() {
        for key in removals.keys { cancelRemovals(forKey: key) }
    }

    @discardableResult
    func removeCorruptFile(
        at location: DownloadableMediaDiskLocation, ifGeneration generation: UInt64,
        matching version: PlayerMediaFileVersion? = nil
    ) async -> DownloadableMediaFileRemovalToken.RemovalResult? {
        let key = location.key
        let previous = removals[key]?.last
        let request = Removal(token: DownloadableMediaFileRemovalToken(expectedVersion: version))
        removals[key, default: []].append(request)
        defer {
            removals[key]?.removeFirst()
            if removals[key]?.isEmpty == true {
                removals[key] = nil
                if version != nil, let url = knownFiles[key], store.fileGeneration(for: url) != nil {
                    publisher.post(.becameAvailable, scope: .file(url))
                }
            }
            request.done.finish(())
        }
        await previous?.done.wait()
        guard request.token.isActive, !Task.isCancelled else { return .cancelled }
        if version != nil {
            guard knownFiles[location.key] == location.mediaURL,
                  store.fileGeneration(for: location.mediaURL) == generation else { return nil }
        }
#if DEBUG
        if let pause = beforeCorruptFileRemovalForTesting {
            beforeCorruptFileRemovalForTesting = nil
            await pause()
        }
#endif
        guard let removal = await store.removePair(at: location, ifGeneration: generation, token: request.token) else { return nil }
        guard removal.mediaURLIsUnavailable else { return removal.result.primary }
        await applyRemovedMediaURLs([location.mediaURL])
#if os(iOS) || os(macOS)
        if removal.didRemoveItem {
            await eviction.pruner.invalidateEstimatedState()
        }
#endif
        return removal.result.primary
    }
}
