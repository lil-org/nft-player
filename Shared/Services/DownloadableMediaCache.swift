// ∅ 2026 lil org

import CoreGraphics
import Foundation
import os
import PlayerMedia

#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension Notification.Name {
    nonisolated static let downloadableMediaCacheFileAvailabilityDidChange = Notification.Name("DownloadableMediaCacheFileAvailabilityDidChange")
    nonisolated static let downloadableMediaCacheDecodedImageDidBecomeAvailable = Notification.Name("DownloadableMediaCacheDecodedImageDidBecomeAvailable")
    nonisolated static let downloadableMediaWindowDownloadDidFail = Notification.Name("DownloadableMediaWindowDownloadDidFail")
}

nonisolated enum DownloadableMediaCacheFileAvailabilityChange: Equatable, Sendable {
    case becameAvailable
    case becameUnavailable
}

@MainActor
final class DownloadableMediaCache {

    typealias PrefetchDirection = PlayerMediaPrefetchDirection
    typealias PreviewHandler = @MainActor (DownloadableMediaImageEntry) -> Void

    nonisolated enum WindowOwnership: Hashable, Sendable {
        nonisolated enum CooperativeGroup: Hashable, Sendable {
            case macPlayerPager
            case macCollectionBrowser
        }

        case exclusive
        case cooperative(CooperativeGroup)
    }

    static let shared = DownloadableMediaCache()

    private let memoryCache: DownloadableMediaMemoryCache
    private let planner: DownloadableMediaWindowPlanner
    private let windowBuilder = PlayerMediaWindowBuilder()
    private let layout: DownloadableMediaCacheLayout
    private let diskStore: DownloadableMediaDiskStore
    private let eviction: DownloadableMediaEviction
    private let downloads: DownloadableMediaDownloadCoordinator
    private let decodes: DownloadableMediaDecodeCoordinator
    private let files: DownloadableMediaAvailabilityCoordinator
    private let network: PlayerMediaNetwork?
    var notificationCenter: NotificationCenter { files.publisher.notificationCenter }
#if DEBUG && os(iOS)
    private struct FileLeaseCountWaiter {
        let id: UUID
        let expectedCount: Int
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private var afterCorruptFileRecoveryForTesting:
        (@Sendable () async -> Void)?
    private var afterRetainedDecodeFailureForTesting:
        (@Sendable () async -> Void)?
    var beforeWindowAvailabilityCommitForTesting: (@Sendable () async -> Void)? {
        get { files.beforeWindowAvailabilityCommitForTesting }
        set { files.beforeWindowAvailabilityCommitForTesting = newValue }
    }
    private var fileLeaseCountWaitersForTesting =
        [String: [FileLeaseCountWaiter]]()
#endif

    private typealias WindowWorkPlan = DownloadableMediaWindowPlanner.WorkPlan
    private typealias ActiveWindow = DownloadableMediaWindowPlanner.ActiveWindow

    private typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor
    private typealias ImageRequest = DownloadableMediaDemand.ImageRequest
    private let demand: DownloadableMediaDemand
    private var deferredRemovals = [String: (location: DownloadableMediaDiskLocation, generation: UInt64)]()

    private var activeWindow: ActiveWindow? { planner.activeWindow }
#if os(iOS)
    private var isPrefetchPaused = false
#endif
    var foregroundKey: String? { downloads.foregroundKey }
#if os(iOS)
    private var memoryWarningObserver: NSObjectProtocol?
#endif
#if DEBUG && os(iOS)
    private var imageRequestCountForTesting = 0
#endif
    private static let signposter = OSSignposter(
        subsystem: "org.lil.nft-player",
        category: "media-cache"
    )

    private convenience init() {
        self.init(
            layout: .live,
            downloader: DownloadableMediaDownloader(
                maximumConcurrentDownloads: DownloadableMediaDownloadScheduler.maximumConcurrentDownloads
            ),
            network: .shared
        )
    }

    init(
        layout: DownloadableMediaCacheLayout,
        downloader: any DownloadableMediaDownloading,
        imageDecoder: any DownloadableMediaImageDecoding = DownloadableMediaImageDecoder(),
        prefetchImageDecoder: any DownloadableMediaImageDecoding = DownloadableMediaImageDecoder(),
        notificationCenter: NotificationCenter = .default,
        observesMemoryWarnings: Bool = true,
        network: PlayerMediaNetwork? = nil
    ) {
        let diskStore = DownloadableMediaDiskStore(layout: layout)
        memoryCache = DownloadableMediaMemoryCache()
        self.layout = layout
        self.diskStore = diskStore
        self.network = network
        let planner = DownloadableMediaWindowPlanner(layout: layout)
        self.planner = planner
        let eviction = DownloadableMediaEviction(store: diskStore, planner: planner)
        self.eviction = eviction
        demand = DownloadableMediaDemand(eviction: eviction)
        files = DownloadableMediaAvailabilityCoordinator(
            store: diskStore, eviction: eviction, notificationCenter: notificationCenter
        )
        downloads = DownloadableMediaDownloadCoordinator(
            downloader: downloader, planner: planner, store: diskStore,
            eviction: eviction, demand: demand, files: files, network: network
        )
        decodes = DownloadableMediaDecodeCoordinator(
            foregroundDecoder: imageDecoder, prefetchDecoder: prefetchImageDecoder,
            memoryCache: memoryCache, planner: planner,
            diskStore: diskStore, demand: demand
        )
        downloads.delegate = self
        decodes.delegate = self
        eviction.didRemove = { [weak files] urls in
            await files?.applyRemovedMediaURLs(urls)
        }
        network?.onPathChange = { [weak self] capacity, previousConnectionID in
            self?.updatePlayback(for: capacity, previousConnectionID: previousConnectionID)
        }
        Task {
            _ = await diskStore.prepare()
        }

#if os(iOS)
        if observesMemoryWarnings {
            memoryWarningObserver = notificationCenter.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleMemoryWarning()
                }
            }
        }
#endif
    }

#if os(iOS)
    isolated deinit {
        if let memoryWarningObserver { notificationCenter.removeObserver(memoryWarningObserver) }
    }
#endif

#if DEBUG && os(iOS)
    func installRecoveryHooksForTesting(
        beforeCorruptFileRemoval: (@Sendable () async -> Void)?,
        afterCorruptFileRecovery: (@Sendable () async -> Void)?,
        afterRetainedDecodeFailure: (@Sendable () async -> Void)?,
        beforeDownloadFinalizationCommit: (@Sendable () async -> Void)?
    ) {
        files.beforeCorruptFileRemovalForTesting = beforeCorruptFileRemoval
        afterCorruptFileRecoveryForTesting = afterCorruptFileRecovery
        afterRetainedDecodeFailureForTesting = afterRetainedDecodeFailure
        files.beforeDownloadFinalizationCommitForTesting = beforeDownloadFinalizationCommit
    }
#endif

    @discardableResult
    func prepareWindow(
        for context: PlayerTokenContext?,
        ownerId: UUID,
        direction: PrefetchDirection,
        ownership: WindowOwnership = .exclusive
    ) -> PlayerDownloadableMediaWindow? {
        guard let context, let window = windowBuilder.makeWindow(
            context: context, direction: direction, capacity: (network ?? .shared).capacity
        ) else {
            return nil
        }
        return prepareWindow(window, ownerId: ownerId, ownership: ownership)
    }

    @discardableResult
    func prepareWindow(
        _ window: PlayerDownloadableMediaWindow,
        ownerId: UUID,
        ownership: WindowOwnership = .exclusive
    ) -> PlayerDownloadableMediaWindow {
        let previous = activeWindow
        let current = network.map { windowBuilder.resized(window, for: $0.capacity) } ?? window
        downloads.resetWindowFailures()
        planner.install(current, ownerId: ownerId, ownership: ownership)
        reconcileWindows(previous: previous)
        return current
    }

    private func updatePlayback(for capacity: PlayerMediaWindowBuilder.Capacity, previousConnectionID: UUID?) {
        let reconnected = previousConnectionID == nil && network?.connectionID != nil
        let previous = activeWindow
        let resized = planner.resizePlayback(for: capacity, using: windowBuilder)
#if os(iOS)
        if let previousConnectionID, network?.connectionID == nil {
            downloads.connectionDidEnd(previousConnectionID)
        }
#endif
        guard resized || (reconnected && planner.hasActivePlayback) else { return }
#if os(iOS)
        if isPrefetchPaused {
            if let activeWindow { reconcileActiveWindow(activeWindow, previousWindow: previous) }
            if reconnected, let current = planner.foreground?.currentDescriptor,
               downloads.allowsWindowDownload(forKey: cacheKey(for: current)) {
                prioritizeForegroundImageIfNeeded(current, requiredDecodeVariant: nil)
                downloads.startIfNeeded()
            }
            return
        }
#endif
        reconcileWindows(previous: previous)
    }

    func clearActiveWindow(ownerId: UUID) {
        let previous = activeWindow
        guard planner.remove(ownerId: ownerId) else { return }
        reconcileWindows(previous: previous)
    }

    func suspendActiveWindow(ownerId: UUID) {
        let previous = activeWindow
        guard planner.suspend(ownerId: ownerId) else { return }
        reconcileWindows(previous: previous)
    }

    private func reconcileWindows(previous: ActiveWindow?) {
        guard let activeWindow else {
            clearActiveWindowState()
            return
        }
        reconcileActiveWindow(activeWindow, previousWindow: previous)
        if let plan = planner.work {
            scheduleWindowWork(plan)
        } else {
            reconcileInactiveWindowWork()
        }
    }

    private func reconcileActiveWindow(_ nextWindow: ActiveWindow, previousWindow: ActiveWindow?) {
        let didChangeCollection = previousWindow?.collectionId != nextWindow.collectionId
        if didChangeCollection {
            downloads.cancelPrefetches { _, descriptor in descriptor.collectionId != nextWindow.collectionId }
#if !os(iOS)
            memoryCache.evictOutsideActiveCollection(nextWindow.collectionId)
#endif
        }

        memoryCache.configureLimits(decodedDescriptorCount: nextWindow.decodedKeys.count)
        let didChangeFileWindow = didChangeCollection || previousWindow?.fileNames != nextWindow.fileNames
        let didChangeAllowedWindow = didChangeCollection || previousWindow?.allowedKeys != nextWindow.allowedKeys
        let didChangeDecodedWindow = didChangeCollection || previousWindow?.decodedKeys != nextWindow.decodedKeys
#if os(iOS) || os(macOS)
        if didChangeFileWindow {
            diskStore.cancelPrune()
        }
#elseif os(tvOS) || os(visionOS)
        if didChangeFileWindow {
            eviction.cancelWindowEviction()
        }
        eviction.cancelRemovals(collectionId: nextWindow.collectionId, fileNames: nextWindow.fileNames)
#endif
        eviction.setWindowPaths(nextWindow.protectedPaths)

        if didChangeFileWindow {
#if os(iOS) || os(macOS)
            eviction.schedulePrune()
#elseif os(tvOS) || os(visionOS)
            scheduleFileEvictionOutsideWindow(
                collectionId: nextWindow.collectionId,
                allowedFileNames: nextWindow.fileNames
            )
#endif
        }
        if didChangeAllowedWindow {
            downloads.cancelPrefetches { key, descriptor in
                descriptor.collectionId == nextWindow.collectionId && !nextWindow.allowedKeys.contains(key)
            }
        }
        var retainedKeys = nextWindow.allowedKeys
        for (key, asset) in demand.assets where !asset.images.isEmpty || !asset.files.isEmpty {
            retainedKeys.insert(key)
        }
        downloads.retainForegroundWork(in: retainedKeys)
#if !os(iOS)
        if didChangeDecodedWindow {
            memoryCache.evictOutsideWindow(
                collectionId: nextWindow.collectionId,
                allowedMediaKeys: nextWindow.decodedKeys
            )
        }
#endif
    }

    private func reconcileInactiveWindowWork() {
        files.cancelScheduledWindowWork()
        decodes.clearWindow()
        downloads.resetForeground()
        downloads.updatePriorities()
        downloads.startIfNeeded()
    }

    private func scheduleWindowWork(_ plan: WindowWorkPlan) {
#if os(iOS)
        isPrefetchPaused = false
#endif
        let key = cacheKey(for: plan.foregroundDescriptor)
        files.scheduleWindowWork(plan, foregroundKey: key, prepare: { [weak self] in
            self?.decodes.setWindow(plan.decodedRequests)
        }) { [weak self] in
            guard let self else { return }
            if self.downloads.allowsWindowDownload(forKey: key) {
                self.prioritizeForegroundImageIfNeeded(
                    plan.foregroundDescriptor,
                    requiredDecodeVariant: plan.foregroundDecodeVariant
                )
            }
            self.decodes.decodeWindow(plan.decodedRequests)
            self.downloads.enqueueWindow(plan.downloadDescriptors)
        }
    }

    func cancelAllDownloads() {
        files.cancelScheduledWindowWork()
        downloads.resetWindowFailures()
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
#if os(tvOS) || os(visionOS)
        eviction.cancelWindowEviction()
#endif
        cancelUnretainedDownloadsAndPendingWork()
        files.cancelAllCorruptRemovals()
        decodes.invalidateAll()
        downloads.resetForeground()
        memoryCache.clear()
        planner.clear()
        eviction.setWindowPaths([])
        downloads.updatePriorities()
        downloads.startIfNeeded()
    }

    func fileGeneration(for url: URL) -> UInt64? {
        diskStore.fileGeneration(for: url)
    }

    func windowDownloadFailure(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> PlayerMediaFileResolver.Failure? {
        downloads.windowDownloadFailure(forKey: cacheKey(for: descriptor))?.reason
    }

    func knownLocalFileURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> URL? {
        let key = cacheKey(for: descriptor)
        guard fileState(forKey: key) == .available else { return nil }
        let url = planner.location(for: descriptor).mediaURL
        eviction.touch(descriptor)
        return url
    }

    func existingFileURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) async -> URL? {
        let key = cacheKey(for: descriptor)
        guard !isUpdatingFile(forKey: key),
              await files.refreshAvailability(at: planner.location(for: descriptor)) else { return nil }
        return knownLocalFileURL(for: descriptor)
    }

    func discardFailedWebMedia(_ version: PlayerMediaFileVersion) async {
        let descriptor = version.descriptor
        let key = cacheKey(for: descriptor)
        guard !Task.isCancelled, !descriptor.isStaticImage,
              let file = files.knownFile(forKey: key), file.url == version.fileURL,
              version.generation == file.generation, !downloads.contains(key),
              !hasLease(atPath: layout.diskPath(for: file.url)) else { return }
        await files.removeCorruptFile(
            at: planner.location(for: descriptor), ifGeneration: file.generation, matching: version
        )
        if fileState(forKey: key) == .available {
            files.publisher.post(.becameAvailable, scope: .file(file.url))
        }
        downloads.startIfNeeded()
    }

    func image(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        policy: DownloadableMediaImagePolicy = .foreground,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) async -> DownloadableMediaImage? {
        await imageEntry(
            for: descriptor,
            policy: policy,
            variant: variant
        )?.image
    }

    func imageEntry(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        policy: DownloadableMediaImagePolicy = .foreground,
        variant: DownloadableMediaImageDecodeVariant = .full,
        onPreview: PreviewHandler? = nil
    ) async -> DownloadableMediaImageEntry? {
        if let entry = cachedDecodedImageEntry(
            for: descriptor,
            variant: variant
        ) {
            return entry
        }

        if variant == .full, let onPreview, !Task.isCancelled,
           let preview = cachedDecodedImageEntry(for: descriptor, variant: .playbackPreview) {
            onPreview(preview)
        }
        guard descriptor.isStaticImage else { return nil }
        let image = ImageRequest(
            variant: variant.normalized, policy: policy, onPreview: onPreview,
            result: DownloadableMediaAsyncRequest()
        )
        return await load(descriptor, result: image.result) { asset, id in
            asset.images[id] = image
        }
    }

    func file(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) async -> URL? {
        let result = DownloadableMediaDemand.FileRequest()
        return await load(descriptor, result: result) { asset, id in
            asset.files[id] = result
        }
    }

    func downloadedSourceURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) async -> URL {
        await diskStore.sourceURL(
            at: planner.location(for: descriptor)
        ) ?? descriptor.url
    }

    func fileLease(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> DownloadableMediaFileLease {
        let release = makeFileRelease(for: descriptor)
        return DownloadableMediaFileLease(release: release)
    }

    private func protectFromEviction(_ descriptor: CollectionCatalogDownloadableMediaDescriptor) {
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#else
        eviction.cancelRemovals(collectionId: descriptor.collectionId, fileNames: Set(fileNames(for: descriptor)))
#endif
    }

    private func load<Value: Sendable>(
        _ descriptor: Descriptor,
        result: DownloadableMediaAsyncRequest<Value?>,
        register: (inout DownloadableMediaDemand.Asset, UUID) -> Void
    ) async -> Value? {
        let key = cacheKey(for: descriptor)
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !result.isCancelled else { return nil }
            protectFromEviction(descriptor)
            demand.acquire(descriptor, key: key) { register(&$0, id) }
            let image = demand[key]?.images[id]
            if let image {
#if DEBUG && os(iOS)
                imageRequestCountForTesting += 1
#endif
                Self.signposter.emitEvent("Image Request", id: .exclusive)
                decodes.demandChanged(forKey: key, addedForegroundDemand: image.policy == .foreground)
            }
#if os(tvOS) || os(visionOS)
            rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
            let isImage = image != nil
            result.installCancellation { [weak self] in
                guard let self, self.demand.removeRequest(id, key: key) else { return }
                let didEnd = self.downloads.cancelIfUnneeded(descriptor, key: key)
                if isImage { self.decodes.demandChanged(forKey: key) }
                guard didEnd else { return }
#if os(tvOS) || os(visionOS)
                self.rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
                self.downloads.startIfNeeded()
            }
            Task { @MainActor [weak self] in
                await self?.resolveRequest(id, for: descriptor, key: key)
            }
            return await result.wait()
        } onCancel: {
            result.cancel(returning: nil)
        }
    }

    private func resolveRequest(_ id: UUID, for descriptor: Descriptor, key: String) async {
        guard demand[key]?.isPending(id) == true else { return }
        if let image = demand[key]?.images[id],
           let entry = cachedDecodedImageEntry(for: descriptor, variant: image.variant) {
            finishImage(image, id: id, key: key, descriptor: descriptor, with: entry)
            return
        }
        let location = planner.location(for: descriptor)
        await files.refreshAvailability(at: location)
        guard demand[key]?.isPending(id) == true else { return }
        let state = fileState(forKey: key)
        if let image = demand[key]?.images[id] {
            switch image.policy {
            case .localOnly:
                guard state == .available else {
                    finishImage(image, id: id, key: key, descriptor: descriptor, with: nil)
                    return
                }
            case .foreground:
                prioritizeForegroundImageIfNeeded(
                    descriptor, requiredDecodeVariant: image.variant, state: state
                )
            case .preservingPrefetch:
                if state != .available { downloads.enqueueDemand(descriptor, key: key) }
            }
            if state == .available {
                eviction.touch(descriptor)
                decodes.requestCachedImage(at: location, variant: image.variant)
                return
            }
        } else if state == .blocked && !isUpdatingFile(forKey: key) {
            finishFiles(forKey: key, with: nil)
            return
        } else if state == .available, let file = demand[key]?.files[id] {
            demand.removeRequest(id, key: key)
            eviction.touch(descriptor)
            deliver([file], location.mediaURL, for: descriptor, keepFile: true)
            return
        } else {
            prioritizeForegroundImageIfNeeded(descriptor, requiredDecodeVariant: nil, state: state)
        }
        downloads.startIfNeeded()
    }

    private func finishImage(
        _ image: ImageRequest, id: UUID, key: String, descriptor: Descriptor, with entry: DownloadableMediaImageEntry?
    ) {
        guard demand.removeRequest(id, key: key) else { return }
        decodes.demandChanged(forKey: key)
        deliver([image.result], entry, for: descriptor)
    }

    private func completeCachedImageCallbacksIfPossible(forKey key: String) {
        guard let asset = demand[key] else { return }
        var completed = false
        for (id, image) in asset.images {
            guard let entry = cachedDecodedImageEntry(for: asset.descriptor, variant: image.variant),
                  demand.removeRequest(id, key: key) else { continue }
            deliver([image.result], entry, for: asset.descriptor)
            completed = true
        }
        if completed { decodes.demandChanged(forKey: key) }
    }

    private func makeFileRelease(for descriptor: Descriptor) -> @Sendable () -> Void {
        let location = planner.location(for: descriptor)
        let key = location.key
        let path = layout.diskPath(for: location.mediaURL)
        files.cancelCorruptRemovals(atPath: path)
        protectFromEviction(descriptor)
        demand.acquire(descriptor, key: key) { $0.leases += 1 }
#if os(tvOS) || os(visionOS)
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        downloads.updatePriorities()
        downloads.startIfNeeded()

        return { [weak self] in
            Task { @MainActor [weak self] in
                await self?.releaseLease(for: descriptor, key: key, path: path)
            }
        }
    }

    private func releaseLease(for descriptor: Descriptor, key: String, path: String) async {
        demand.release(key) { $0.leases -= 1 }
#if DEBUG && os(iOS)
        resumeFileLeaseCountWaitersForTesting(forKey: key)
#endif
        if !hasRetainedFile(forKey: key) {
            if !deferredRemovals.isEmpty, !hasLease(atPath: path) {
                for (failedKey, failure) in deferredRemovals
                where layout.diskPath(for: failure.location.mediaURL) == path {
                    guard deferredRemovals[failedKey]?.generation == failure.generation else { continue }
                    deferredRemovals[failedKey] = nil
                    await recoverFailedDecode(at: failure.location, generation: failure.generation)
                }
            }
            downloads.cancelIfUnneeded(descriptor, key: key)
        }
#if os(iOS) || os(macOS)
        if let activeWindow, activeWindow.collectionId == descriptor.collectionId,
           !Set(fileNames(for: descriptor)).isSubset(of: activeWindow.fileNames) {
            eviction.schedulePrune()
        }
#else
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        downloads.updatePriorities()
        downloads.startIfNeeded()
    }

    func decodedImageSnapshot() -> DownloadableMediaMemoryCache.Snapshot? {
        memoryCache.snapshot(layout: layout)
    }

    func cachedDecodedImage(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) -> DownloadableMediaImage? {
        cachedDecodedImageEntry(
            for: descriptor,
            variant: variant
        )?.image
    }

    func cachedDecodedImageEntry(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) -> DownloadableMediaImageEntry? {
        let lookup = memoryCache.lookup(forKey: cacheKey(for: descriptor), variant: variant)
        return cachedEntry(lookup, for: descriptor)
    }

    func anyCachedDecodedImageEntry(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> DownloadableMediaImageEntry? {
        let lookup = memoryCache.lookup(forKey: cacheKey(for: descriptor), variant: nil)
        return cachedEntry(lookup, for: descriptor)
    }

    func sharpestCachedDecodedImageEntry(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> DownloadableMediaImageEntry? {
        let lookup = memoryCache.sharpestLookup(forKey: cacheKey(for: descriptor))
        return cachedEntry(lookup, for: descriptor)
    }

    private func cachedEntry(
        _ lookup: DownloadableMediaMemoryCache.Lookup?,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> DownloadableMediaImageEntry? {
        guard let lookup else { return nil }
        if lookup.recordsDiskAccess {
            eviction.touch(descriptor)
        }
        return lookup.entry
    }

    var webViewHTMLDirectoryURL: URL {
        layout.webViewHTMLDirectoryURL
    }

    var webViewReadAccessURL: URL {
        layout.webViewReadAccessURL
    }

    nonisolated func fileAvailabilityChange(
        _ notification: Notification,
        affects descriptor: CollectionCatalogDownloadableMediaDescriptor,
        or adjacent: CollectionCatalogDownloadableMediaDescriptor? = nil
    ) -> Bool {
        if files.publisher.change(notification, affects: descriptor) { return true }
        guard let adjacent else { return false }
        return files.publisher.change(notification, affects: adjacent)
    }

    func fileAvailabilityChange(
        _ notification: Notification,
        affectsCollection collectionId: String
    ) -> Bool {
        files.publisher.change(
            notification,
            affectsCollection: collectionId
        )
    }

    func fileAvailabilityTokenIndices(
        _ notification: Notification,
        inCollection collectionId: String
    ) -> Set<Int>? {
        files.publisher.tokenIndices(notification, inCollection: collectionId)
    }

    func fileAvailabilityTokenIndex(
        _ notification: Notification,
        inCollection collectionId: String
    ) -> Int? {
        guard let indices = fileAvailabilityTokenIndices(notification, inCollection: collectionId),
              indices.count == 1 else { return nil }
        return indices.first
    }

#if os(iOS)
    private func handleMemoryWarning() {
        let foregroundDescriptor = planner.foreground?
            .currentDescriptor
        let preservedForegroundKey = foregroundDescriptor.map(cacheKey(for:))
        files.cancelScheduledWindowWork()
        isPrefetchPaused = true
        memoryCache.clear()
        decodes.clearWindow()
        downloads.cancelPrefetches { key, _ in key != preservedForegroundKey }
        guard let foregroundDescriptor, let preservedForegroundKey,
              downloads.allowsWindowDownload(forKey: preservedForegroundKey) else {
            downloads.resetForeground()
            return
        }
        prioritizeForegroundImageIfNeeded(
            foregroundDescriptor,
            requiredDecodeVariant: nil
        )
        downloads.startIfNeeded()
    }

#endif

    private func prioritizeForegroundImageIfNeeded(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        requiredDecodeVariant: DownloadableMediaImageDecodeVariant?,
        state: DownloadableMediaFileState? = nil
    ) {
        let key = cacheKey(for: descriptor)
        downloads.selectForeground(key)
        decodes.promoteForeground()
        let available = (state ?? fileState(forKey: key)) == .available
        let isReady: Bool
        if descriptor.isStaticImage,
           let required = strongestForegroundDecodeRequirement(forKey: key, including: requiredDecodeVariant) {
            isReady = memoryCache.image(forKey: key, variant: required) != nil
        } else {
            isReady = available
        }
        if isReady {
            downloads.finishForegroundWork(forKey: key)
        } else {
            downloads.beginForegroundWork(forKey: key)
            if !available { downloads.enqueueDemand(descriptor, key: key) }
        }
    }

    private func strongestForegroundDecodeRequirement(
        forKey key: String,
        including proposed: DownloadableMediaImageDecodeVariant? = nil
    ) -> DownloadableMediaImageDecodeVariant? {
        guard foregroundKey == key else { return nil }
        var variants = demand.requestedVariants(forKey: key)
        if let proposed { variants.insert(proposed.normalized) }
        if let windowVariant = activeForegroundWindowDecodeRequirement(forKey: key) {
            variants.insert(windowVariant)
        }
        return variants.min(by: DownloadableMediaImageDecodeVariant.higherPriority)
    }

    private func activeForegroundWindowDecodeRequirement(
        forKey key: String
    ) -> DownloadableMediaImageDecodeVariant? {
#if os(iOS)
        guard !isPrefetchPaused else { return nil }
#endif
        guard let mediaWindow = planner.foreground,
              cacheKey(for: mediaWindow.currentDescriptor) == key else {
            return nil
        }
        return mediaWindow.foregroundDecodeVariant?.normalized
    }

    private func hasRetainedFile(forKey key: String) -> Bool {
        (demand[key]?.leases ?? 0) > 0
    }

    private func hasLease(atPath path: String) -> Bool {
        demand.assets.values.contains { asset in
            asset.leases > 0 && layout.diskPath(for: planner.location(for: asset.descriptor).mediaURL) == path
        }
    }

    private func fileNamesProtectedFromEviction(
        collectionId: String,
        allowedFileNames: Set<String>
    ) -> Set<String> {
        var protectedFileNames = allowedFileNames
        func protect(_ descriptor: CollectionCatalogDownloadableMediaDescriptor) {
            guard descriptor.collectionId == collectionId else { return }
            protectedFileNames.formUnion(fileNames(for: descriptor))
        }

        downloads.forEachOngoingDescriptor(protect)
        for asset in demand.assets.values where asset.hasConsumers { protect(asset.descriptor) }
        return protectedFileNames
    }

#if DEBUG && os(iOS)
    private func resumeFileLeaseCountWaitersForTesting(forKey key: String) {
        let count = demand[key]?.leases ?? 0
        var pendingWaiters = [FileLeaseCountWaiter]()
        for waiter in fileLeaseCountWaitersForTesting.removeValue(forKey: key)
            ?? [] {
            if count <= waiter.expectedCount {
                waiter.request.finish(())
            } else {
                pendingWaiters.append(waiter)
            }
        }
        if !pendingWaiters.isEmpty {
            fileLeaseCountWaitersForTesting[key] = pendingWaiters
        }
    }
#endif

    private func rejectFileRequests(atPath path: String, forKey key: String) {
        var keys: Set<String> = [key]
        for (reader, asset) in demand.assets where !asset.files.isEmpty {
            if layout.diskPath(for: planner.location(for: asset.descriptor).mediaURL) == path {
                keys.insert(reader)
            }
        }
        for reader in keys {
            finishFiles(forKey: reader, with: nil)
            if demand[reader]?.needsImageDownload != true { downloads.discardPending(forKey: reader) }
        }
    }

    private func recoverFailedDecode(at location: DownloadableMediaDiskLocation, generation: UInt64?) async {
        let key = location.key
        if let generation, fileGeneration(for: location.mediaURL) == generation {
            let path = layout.diskPath(for: location.mediaURL)
            while !hasLease(atPath: path) {
                let result = await files.removeCorruptFile(at: location, ifGeneration: generation)
                guard result == .cancelled, demand[key]?.needsImageDownload == true else { break }
            }
            if fileGeneration(for: location.mediaURL) == generation {
                if hasLease(atPath: path) {
                    deferredRemovals[key] = (location, generation)
                    rejectFileRequests(atPath: path, forKey: key)
                } else {
                    downloads.discardPending(forKey: key)
                    didStopDownload(forKey: key)
                }
                return
            }
        }
        if demand[key]?.needsImageDownload == true {
            downloads.beginForegroundWork(forKey: key)
            downloads.enqueueDemand(location.descriptor, key: key)
        } else {
            downloads.finishForegroundWork(forKey: key)
        }
    }

    private func deliver<Value: Sendable>(
        _ requests: [DownloadableMediaAsyncRequest<Value?>],
        _ value: Value?,
        for descriptor: Descriptor,
        keepFile: Bool = false
    ) {
        guard !requests.isEmpty else { return }
        Task { @MainActor [weak self] in
            var delivered = false
            for request in requests where !request.isCancelled {
                request.finish(value)
                delivered = true
            }
#if os(tvOS) || os(visionOS)
            if !keepFile || !delivered {
                self?.rescheduleFileEvictionIfNeeded(for: [descriptor])
            }
#endif
        }
    }

    private func finishFiles(forKey key: String, with url: URL?) {
        guard let asset = demand[key], !asset.files.isEmpty else { return }
        deliver(demand.detachFiles(forKey: key), url, for: asset.descriptor, keepFile: url != nil)
    }

    private func finishImages(forKey key: String) {
        guard let asset = demand[key], !asset.images.isEmpty else { return }
        let images = demand.detachImages(forKey: key)
        decodes.updatePendingDemand(forKey: key)
        deliver(images.map(\.result), nil, for: asset.descriptor)
    }

    private func cancelUnretainedDownloadsAndPendingWork() {
        downloads.cancelAll { key, _ in !self.hasRetainedFile(forKey: key) }
        for key in Array(demand.assets.keys) {
            finishImages(forKey: key)
            if !hasRetainedFile(forKey: key) { finishFiles(forKey: key, with: nil) }
        }
    }

    private func clearActiveWindowState() {
        files.cancelScheduledWindowWork()
        downloads.resetWindowFailures()
#if os(tvOS) || os(visionOS)
        eviction.cancelWindowEviction()
#endif
        decodes.clearWindow()
        downloads.resetForeground()
        eviction.setWindowPaths([])
#if !os(iOS)
        memoryCache.clear()
#endif
        downloads.cancelPrefetches { _, _ in true }
        downloads.updatePriorities()
        downloads.startIfNeeded()
    }

#if os(tvOS) || os(visionOS)
    private func rescheduleFileEvictionIfNeeded(
        for descriptors: [CollectionCatalogDownloadableMediaDescriptor]
    ) {
        guard let activeWindow,
              descriptors.contains(where: { descriptor in
                  descriptor.collectionId == activeWindow.collectionId
                      && !Set(fileNames(for: descriptor)).isSubset(of: activeWindow.fileNames)
              }) else {
            return
        }
        eviction.cancelWindowEviction()
        scheduleFileEvictionOutsideWindow(
            collectionId: activeWindow.collectionId,
            allowedFileNames: activeWindow.fileNames
        )
    }

    private func scheduleFileEvictionOutsideWindow(
        collectionId: String,
        allowedFileNames: Set<String>
    ) {
        eviction.evictOutsideWindow(
            collectionId: collectionId,
            protectedFileNames: fileNamesProtectedFromEviction(
                collectionId: collectionId, allowedFileNames: allowedFileNames
            )
        )
    }
#endif

    @discardableResult
    private func cache(
        _ image: DownloadableMediaImage,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) -> Bool {
        guard memoryCache.insert(
            image,
            forKey: cacheKey(for: descriptor),
            collectionId: descriptor.collectionId,
            variant: variant
        ) else { return false }
        files.publisher.postDecodedImageAvailable(for: descriptor)
        return true
    }

    private func shouldKeepDecodedImage(_ descriptor: CollectionCatalogDownloadableMediaDescriptor, key: String) -> Bool {
#if os(iOS)
        guard !isPrefetchPaused else { return false }
#endif
        return activeWindow?.collectionId == descriptor.collectionId
            && activeWindow?.decodedKeys.contains(key) == true
    }

    private func shouldCacheDecodedImage(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String,
        hasDemandCallbacks: Bool
    ) -> Bool {
#if os(iOS)
        hasDemandCallbacks
            || shouldKeepDecodedImage(descriptor, key: key)
            || (!isPrefetchPaused
                && isDescriptorInActiveWindow(descriptor))
#else
        shouldKeepDecodedImage(descriptor, key: key)
#endif
    }

    private func cacheKey(for descriptor: CollectionCatalogDownloadableMediaDescriptor) -> String {
        planner.key(for: descriptor)
    }

    private func fileNames(for descriptor: CollectionCatalogDownloadableMediaDescriptor) -> [String] {
        planner.fileNames(for: descriptor)
    }
}

extension DownloadableMediaCache: DownloadableMediaDownloadDelegate {
    private func isUpdatingFile(forKey key: String) -> Bool {
        downloads.isFinalizing(key) || files.isRemovingCorruptFile(
            forKey: key, unindexedURL: demand[key].map { planner.location(for: $0.descriptor).mediaURL }
        )
    }

    func fileState(forKey key: String) -> DownloadableMediaFileState {
        if isUpdatingFile(forKey: key) { return .blocked }
        guard let file = files.knownFile(forKey: key) else {
            return deferredRemovals[key] == nil ? .missing : .blocked
        }
        if deferredRemovals.values.contains(where: { $0.generation == file.generation }) {
            return .blocked
        }
        return .available
    }

    func isDescriptorInActiveWindow(_ descriptor: CollectionCatalogDownloadableMediaDescriptor) -> Bool {
#if os(iOS)
        if isPrefetchPaused { return descriptor == planner.foreground?.currentDescriptor }
#endif
        guard let activeWindow,
              activeWindow.collectionId == descriptor.collectionId else {
            return false
        }
        return activeWindow.allowedKeys.contains(cacheKey(for: descriptor))
    }

    func didStopDownload(forKey key: String) {
        finishImages(forKey: key)
        finishFiles(forKey: key, with: nil)
    }

    func didResolveFile(at location: DownloadableMediaDiskLocation, origin: DownloadableMediaFileOrigin) {
        let key = location.key
        let descriptor = location.descriptor
        finishFiles(forKey: key, with: location.mediaURL)
        if !descriptor.isStaticImage {
            finishImages(forKey: key)
        } else if demand.hasImageDemand(forKey: key) || shouldKeepDecodedImage(descriptor, key: key) {
            completeCachedImageCallbacksIfPossible(forKey: key)
            if decodes.requestImage(at: location, origin: origin) { return }
        }
        downloads.finishForegroundWork(forKey: key)
    }
}

extension DownloadableMediaCache: DownloadableMediaDecodeDelegate {
    func didDecodeImage(
        _ entry: DownloadableMediaImageEntry,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String
    ) -> Bool {
        let callbacks = demand.detachImages(forKey: key, satisfying: entry.variant)
        if !callbacks.isEmpty && !demand.hasImageDemand(forKey: key) { decodes.updatePendingDemand(forKey: key) }
        let shouldCache = shouldCacheDecodedImage(
            descriptor, key: key, hasDemandCallbacks: callbacks.contains { !$0.result.isCancelled }
        )
        let cached = shouldCache && cache(entry.image, for: descriptor, variant: entry.variant)
        if entry.variant == .playbackPreview, let pending = demand[key]?.images {
            for callback in pending.values where callback.variant == .full && !callback.result.isCancelled {
                callback.onPreview?(entry)
            }
        }
        let required = strongestForegroundDecodeRequirement(forKey: key)
        if required.map(entry.variant.satisfies) ?? true {
            downloads.finishForegroundWork(forKey: key)
        }
        deliver(callbacks.map(\.result), entry, for: descriptor)
        downloads.startIfNeeded()
        return cached
    }

    func didFailToDecode(
        at location: DownloadableMediaDiskLocation,
        generation: UInt64?,
        origin: DownloadableMediaFileOrigin
    ) async {
        let key = location.key
        if downloads.isFinalizing(key) { return }
        if let current = fileGeneration(for: location.mediaURL), current != generation {
            if decodes.requestImage(at: location, origin: origin) { return }
            downloads.finishForegroundWork(forKey: key)
            downloads.startIfNeeded()
            return
        }
        if origin == .freshDownload {
            downloads.recordCorruptDownload(forKey: key)
            finishImages(forKey: key)
        } else {
            for (id, callback) in demand[key]?.images ?? [:] where callback.policy == .localOnly {
                finishImage(callback, id: id, key: key, descriptor: location.descriptor, with: nil)
            }
        }
#if DEBUG && os(iOS)
        let isLeased = hasLease(atPath: layout.diskPath(for: location.mediaURL))
#endif
        await recoverFailedDecode(at: location, generation: generation)
        downloads.startIfNeeded()
#if DEBUG && os(iOS)
        if !isLeased { await runAfterCorruptFileRecoveryForTestingIfNeeded() }
        if deferredRemovals[key] != nil { await runAfterRetainedDecodeFailureForTestingIfNeeded() }
#endif
    }

#if DEBUG && os(iOS)
    private func runAfterCorruptFileRecoveryForTestingIfNeeded() async {
        guard let afterCorruptFileRecoveryForTesting else { return }
        self.afterCorruptFileRecoveryForTesting = nil
        await afterCorruptFileRecoveryForTesting()
    }

    private func runAfterRetainedDecodeFailureForTestingIfNeeded() async {
        guard let afterRetainedDecodeFailureForTesting else { return }
        self.afterRetainedDecodeFailureForTesting = nil
        await afterRetainedDecodeFailureForTesting()
    }
#endif
}

#if DEBUG && (os(iOS) || os(visionOS))
extension DownloadableMediaCache {
    func hasScheduledFileWorkForTesting(for descriptor: CollectionCatalogDownloadableMediaDescriptor) -> Bool {
        downloads.contains(cacheKey(for: descriptor))
    }
}
#endif

#if DEBUG && os(iOS)
extension DownloadableMediaCache {
    func fileDemandCountForTesting(for descriptor: CollectionCatalogDownloadableMediaDescriptor) -> Int {
        demand[cacheKey(for: descriptor)]?.files.values.filter { !$0.isCancelled }.count ?? 0
    }

    func installDecodedImageForTesting(
        _ image: DownloadableMediaImage,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) {
        memoryCache.installInjectedImage(
            image,
            forKey: cacheKey(for: descriptor),
            collectionId: descriptor.collectionId,
            variant: variant
        )
    }

    func setDecodedImageCacheAcceptsInsertionsForTesting(_ acceptsInsertions: Bool) {
        memoryCache.setAcceptsInsertionsForTesting(acceptsInsertions)
    }

    func installMemoryCachedImageForTesting(
        _ image: DownloadableMediaImage,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) {
        cache(image, for: descriptor, variant: variant)
    }

    func removeMemoryCachedImageForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) {
        memoryCache.removeImageForTesting(
            forKey: cacheKey(for: descriptor),
            variant: variant
        )
    }

    func removeDecodedImageForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) {
        memoryCache.removeInjectedImage(forKey: cacheKey(for: descriptor), variant: variant)
    }

    func resetDecodedImagesForTesting() {
        memoryCache.clear()
    }

    func waitForDecodedImageRetirementForTesting() async -> Bool? {
        await memoryCache.waitForRetirementForTesting()
    }

    func cachedFileURLForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> URL {
        planner.location(for: descriptor).mediaURL
    }

    func fileNamesProtectedFromEvictionForTesting(
        collectionId: String,
        allowedFileNames: Set<String>
    ) -> Set<String> {
        fileNamesProtectedFromEviction(
            collectionId: collectionId,
            allowedFileNames: allowedFileNames
        )
    }

    func protectedDiskPathsForTesting() -> Set<String> {
        diskStore.protectedPathsForTesting()
    }

    func exerciseImageDemandProtectionForTesting(
        _ descriptors: [CollectionCatalogDownloadableMediaDescriptor]
    ) {
        for descriptor in descriptors {
            let key = cacheKey(for: descriptor)
            demand.acquire(descriptor, key: key) { $0.leases += 1 }
            demand.release(key) { $0.leases -= 1 }
        }
    }

    func handleMemoryWarningForTesting() {
        handleMemoryWarning()
    }

    func waitForWindowWorkForTesting() async throws {
        try await files.waitForWindowWorkForTesting()
    }

    func hasPendingWindowDecodeVariantForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant
    ) -> Bool {
        decodes.hasPendingWindowDecodeVariantForTesting(for: descriptor, variant: variant)
    }

    func hasActiveImageDecodeForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Bool {
        decodes.hasActiveImageDecodeForTesting(for: descriptor)
    }

    func decodedVariantMetadataCountsForTesting() -> (
        count: Int,
        capacity: Int
    ) {
        memoryCache.metadataCountsForTesting
    }

    func hasForegroundFileWorkForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Bool {
        let key = cacheKey(for: descriptor)
        return foregroundKey == key && downloads.foregroundWorkKeys.contains(key) && downloads.contains(key)
    }

    func hasForegroundWorkForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Bool {
        let key = cacheKey(for: descriptor)
        return foregroundKey == key && downloads.foregroundWorkKeys.contains(key)
    }

    func prioritizeForegroundImageForTesting(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        requiredDecodeVariant: DownloadableMediaImageDecodeVariant
    ) {
        prioritizeForegroundImageIfNeeded(
            descriptor,
            requiredDecodeVariant: requiredDecodeVariant,
            state: .available
        )
    }

    func imageDemandCountForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Int {
        let key = cacheKey(for: descriptor)
        return demand[key]?.images.count ?? 0
    }

    func instrumentationCountsForTesting() -> (
        imageRequests: Int,
        imageDecodes: Int,
        protectionDeltas: Int,
        protectionWindowUpdates: Int,
        protectionPathAdjustments: Int
    ) {
        (
            imageRequestCountForTesting,
            decodes.imageDecodeCountForTesting,
            eviction.deltas,
            eviction.windowUpdates,
            eviction.pathAdjustments
        )
    }

    func waitForImageDemandCountForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        expectedCount: Int
    ) async throws {
        while imageDemandCountForTesting(for: descriptor) != expectedCount {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    func applyRemovedMediaURLsForTesting(
        _ removedMediaURLs: Set<URL>
    ) async {
        await files.applyRemovedMediaURLs(removedMediaURLs)
    }

    func removeCachedFileForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) async {
        _ = await diskStore.removePair(
            at: planner.location(for: descriptor)
        )
    }

    func waitForFileLeaseCountForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        expectedCount: Int
    ) async {
        let key = cacheKey(for: descriptor)
        guard (demand[key]?.leases ?? 0) > expectedCount else { return }
        let waiterID = UUID()
        let request = DownloadableMediaAsyncRequest<Void>()
        await withTaskCancellationHandler {
            guard (demand[key]?.leases ?? 0) > expectedCount else { return }
            fileLeaseCountWaitersForTesting[key, default: []].append(
                FileLeaseCountWaiter(
                    id: waiterID,
                    expectedCount: expectedCount,
                    request: request
                )
            )
            defer {
                removeFileLeaseCountWaiterForTesting(
                    id: waiterID,
                    forKey: key
                )
            }
            await request.wait()
        } onCancel: {
            request.cancel(returning: ())
        }
    }

    private func removeFileLeaseCountWaiterForTesting(
        id: UUID,
        forKey key: String
    ) {
        guard var waiters = fileLeaseCountWaitersForTesting[key] else {
            return
        }
        waiters.removeAll { $0.id == id }
        if waiters.isEmpty {
            _ = fileLeaseCountWaitersForTesting.removeValue(forKey: key)
        } else {
            fileLeaseCountWaitersForTesting[key] = waiters
        }
    }
}
#endif
