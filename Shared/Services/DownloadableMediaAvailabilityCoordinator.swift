import Foundation

@MainActor
final class DownloadableMediaAvailabilityCoordinator {
    let publisher: DownloadableMediaAvailabilityPublisher

    private let store: DownloadableMediaDiskStore
    private let eviction: DownloadableMediaEviction
    private var knownFiles: DownloadableMediaFileIndex
    private var corruptRemovals = [String: DownloadableMediaFileRemovalToken]()
    private var windowTask: Task<Void, Never>?
    private var windowGeneration: UInt64 = 0

#if DEBUG && os(iOS)
    var beforeWindowAvailabilityCommitForTesting: (@Sendable () async -> Void)?
    var beforeCorruptFileRemovalForTesting: (@Sendable () async -> Void)?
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
        knownFiles = DownloadableMediaFileIndex(layout: store.layout)
        publisher = DownloadableMediaAvailabilityPublisher(
            layout: store.layout,
            notificationCenter: notificationCenter
        )
    }

    func hasFile(forKey key: String) -> Bool {
        knownFiles[key] != nil
    }

    func knownURL(forKey key: String) -> URL? {
        guard corruptRemovals[key] == nil,
              let url = knownFiles[key],
              !store.isMediaURLUnavailable(url) else { return nil }
        return url
    }

    func existingURL(at location: DownloadableMediaDiskLocation) async -> URL? {
        guard corruptRemovals[location.key] == nil else { return nil }
        let availability = await currentFileAvailability(for: location)
        guard availability.hasFile(forKey: location.key) == true else { return nil }
        return knownURL(forKey: location.key)
    }

    func currentFileAvailability(
        for location: DownloadableMediaDiskLocation
    ) async -> DownloadableMediaFileAvailability {
        let locations = [location]
        while true {
            let snapshot = await store.availabilitySnapshot(for: locations)
            if applySnapshot(snapshot, to: locations) { return snapshot.availability }
        }
    }

    func scheduleWindowWork(
        _ plan: DownloadableMediaWindowPlanner.WorkPlan,
        foregroundKey: String,
        prepare: @escaping @MainActor () -> Void,
        apply: @escaping @MainActor (DownloadableMediaFileAvailability) -> Void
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
#if DEBUG && os(iOS)
                if generation == windowGeneration, let pause = beforeWindowAvailabilityCommitForTesting {
                    beforeWindowAvailabilityCommitForTesting = nil
                    await pause()
                }
#endif
                guard !Task.isCancelled, generation == windowGeneration else {
                    await discardWindowSnapshot(snapshot)
                    return
                }
                let applied = applySnapshot(snapshot, to: locations) { [self] discovered in
                    windowTask = nil
                    if !discovered.keys.isEmpty {
                        publisher.post(.becameAvailable, scope: .files(discovered))
                    }
                    apply(snapshot.availability)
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
        onCommit: ((DownloadableMediaAvailabilityPublisher.FileBatch) -> Void)? = nil
    ) -> Bool {
        store.fileStateRevision.withCurrent(snapshot.mutationGeneration) {
            var discovered = DownloadableMediaAvailabilityPublisher.FileBatch()
            for location in locations {
                guard let available = snapshot.availability.hasFile(forKey: location.key) else { continue }
                if onCommit != nil, available, knownFiles[location.key] == nil {
                    discovered.insert(location)
                }
                knownFiles[location.key] = available ? location.mediaURL : nil
            }
            onCommit?(discovered)
            store.acknowledgeUnavailablePaths(snapshot.unavailablePathClaims)
        }
    }

    private func discardWindowSnapshot(_ snapshot: DownloadableMediaDiskAvailabilitySnapshot) async {
        let claims = snapshot.unavailablePathClaims
        guard !claims.isEmpty else { return }
        let knownURLs = Set(claims.compactMap { knownFiles.url(forPath: $0.path)?.standardizedFileURL })
        let applied = store.fileStateRevision.withCurrent(snapshot.mutationGeneration) {
            invalidate(knownURLs)
            store.acknowledgeUnavailablePaths(claims)
        }
        guard !applied else { return }
        store.acknowledgeUnavailablePaths(claims.filter { knownFiles.url(forPath: $0.path) == nil })
        await applyRemovedMediaURLs(knownURLs)
    }

    func applyRemovedMediaURLs(_ urls: Set<URL>) async {
        guard !urls.isEmpty else { return }
        let mediaURLs = Set(urls.map(\.standardizedFileURL))
        while true {
            let snapshot = await store.availabilitySnapshot(forMediaURLs: mediaURLs)
            let missing = snapshot.checkedURLs.subtracting(snapshot.availableURLs)
            let applied = store.fileStateRevision.withCurrent(snapshot.mutationGeneration) {
                invalidate(missing)
                store.acknowledgeUnavailablePaths(snapshot.unavailablePathClaims)
            }
            if applied { return }
        }
    }

    private func invalidate(_ urls: Set<URL>) {
        for url in urls {
            knownFiles.removeAll(forPath: url.path)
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
            await currentFileAvailability(for: location).hasFile(forKey: location.key) == true
        }
#if os(iOS) || os(macOS)
        store.cancelPrune()
#endif
        guard available else {
            if finalization.didRemoveExistingItem {
                await applyRemovedMediaURLs([location.mediaURL])
            } else {
                _ = await currentFileAvailability(for: location)
            }
#if os(iOS) || os(macOS)
            eviction.schedulePrune(protecting: location.descriptor)
#endif
            return false
        }
#if DEBUG && os(iOS)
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
        return await currentFileAvailability(for: location).hasFile(forKey: location.key) == true
    }

#if os(tvOS) || os(visionOS)
    func forgetFile(forKey key: String) {
        knownFiles[key] = nil
    }
#endif

    func isRemovingCorruptFile(forKey key: String) -> Bool {
        corruptRemovals[key] != nil
    }

    func cancelCorruptRemoval(forKey key: String) {
        corruptRemovals[key]?.cancel()
    }

    func cancelAllCorruptRemovals() {
        corruptRemovals.values.forEach { $0.cancel() }
    }

    func removeCorruptFile(at location: DownloadableMediaDiskLocation) async {
        let token = DownloadableMediaFileRemovalToken()
        corruptRemovals.updateValue(token, forKey: location.key)?.cancel()
#if DEBUG && os(iOS)
        if let pause = beforeCorruptFileRemovalForTesting {
            beforeCorruptFileRemovalForTesting = nil
            await pause()
        }
#endif
        let removal = await store.removeCorruptFile(at: location, token: token)
        if corruptRemovals[location.key] === token { corruptRemovals[location.key] = nil }
        guard removal.mediaURLIsUnavailable else { return }
        await applyRemovedMediaURLs([location.mediaURL])
#if os(iOS) || os(macOS)
        if removal.didRemoveItem {
            await eviction.pruner.invalidateEstimatedState()
        }
#endif
    }
}
