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

public extension Notification.Name {
    nonisolated static let downloadableMediaCacheFileAvailabilityDidChange = Notification.Name("DownloadableMediaCacheFileAvailabilityDidChange")
    nonisolated static let downloadableMediaCacheDecodedImageDidBecomeAvailable = Notification.Name("DownloadableMediaCacheDecodedImageDidBecomeAvailable")
    nonisolated static let downloadableMediaWindowDownloadDidFail = Notification.Name("DownloadableMediaWindowDownloadDidFail")
}

public nonisolated enum DownloadableMediaCacheFileAvailabilityChange: Equatable, Sendable {
    case becameAvailable
    case becameUnavailable
}

@MainActor
public final class DownloadableMediaCache {

    public typealias PrefetchDirection = PlayerMediaPrefetchDirection
    public typealias PreviewHandler = @MainActor (DownloadableMediaImageEntry) -> Void

    public nonisolated enum WindowOwnership: Hashable, Sendable {
        public nonisolated enum CooperativeGroup: Hashable, Sendable {
            case macPlayerPager
            case macCollectionBrowser
        }

        case exclusive
        case cooperative(CooperativeGroup)
    }

    public static let shared = DownloadableMediaCache()

    private let memoryCache: DownloadableMediaMemoryCache
    private let planner: DownloadableMediaWindowPlanner
    private let layout: DownloadableMediaCacheLayout
    private let diskStore: DownloadableMediaDiskStore
    private let eviction: DownloadableMediaEviction
    private let downloads: DownloadableMediaDownloadCoordinator
    private let decodes: DownloadableMediaDecodeCoordinator
    private let files: DownloadableMediaAvailabilityCoordinator
    private let network: PlayerMediaNetwork?
    public var notificationCenter: NotificationCenter { files.publisher.notificationCenter }
#if DEBUG && (os(iOS) || os(macOS))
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

    private typealias Descriptor = PlayerMediaDescriptor
    private typealias ImageRequest = DownloadableMediaDemand.ImageRequest
    private let demand: DownloadableMediaDemand

    private struct FailedDecode {
        let generation: UInt64
        var locations = Set<DownloadableMediaDiskLocation>()
        var removalID: UUID?
    }
    private var failedDecodes = [String: FailedDecode]()

    private var activeWindow: ActiveWindow? { planner.activeWindow }
#if os(iOS)
    private var isPrefetchPaused = false
#endif
    var foregroundKey: String? { downloads.foregroundKey }
#if os(iOS)
    private var memoryWarningObserver: NSObjectProtocol?
#endif
#if DEBUG && (os(iOS) || os(macOS))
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

    @_spi(Testing) public init(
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

#if DEBUG
    var beforeCorruptFileRemovalForTesting: (@Sendable () async -> Void)? {
        get { files.beforeCorruptFileRemovalForTesting }
        set { files.beforeCorruptFileRemovalForTesting = newValue }
    }
#endif

#if DEBUG && (os(iOS) || os(macOS))
    func installRecoveryHooksForTesting(
        beforeCorruptFileRemoval: (@Sendable () async -> Void)?,
        afterCorruptFileRecovery: (@Sendable () async -> Void)?,
        afterRetainedDecodeFailure: (@Sendable () async -> Void)?,
        beforeDownloadFinalizationCommit: (@Sendable () async -> Void)?
    ) {
        beforeCorruptFileRemovalForTesting = beforeCorruptFileRemoval
        afterCorruptFileRecoveryForTesting = afterCorruptFileRecovery
        afterRetainedDecodeFailureForTesting = afterRetainedDecodeFailure
        files.beforeDownloadFinalizationCommitForTesting = beforeDownloadFinalizationCommit
    }
#endif

    @discardableResult
    public func prepareWindow(
        at position: PlayerMediaWindowBuilder.Position,
        ownerId: UUID,
        direction: PrefetchDirection,
        ownership: WindowOwnership = .exclusive,
        using builder: PlayerMediaWindowBuilder
    ) -> PlayerDownloadableMediaWindow? {
        guard let window = builder.makeWindow(
            at: position, direction: direction, capacity: network?.capacity
        ) else { return nil }
        return prepareWindow(window, ownerId: ownerId, ownership: ownership)
    }

    @discardableResult
    public func prepareWindow(
        _ window: PlayerDownloadableMediaWindow,
        ownerId: UUID,
        ownership: WindowOwnership = .exclusive
    ) -> PlayerDownloadableMediaWindow {
        let previous = activeWindow
        let current = network.flatMap { window.playback?.resized(for: $0.capacity) } ?? window
        downloads.resetWindowFailures()
        planner.install(current, ownerId: ownerId, ownership: ownership)
        reconcileWindows(previous: previous)
        return current
    }

    private func updatePlayback(for capacity: PlayerMediaWindowBuilder.Capacity, previousConnectionID: UUID?) {
        let reconnected = previousConnectionID == nil && network?.connectionID != nil
        let previous = activeWindow
        let resized = planner.resizePlayback(for: capacity)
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

    public func clearActiveWindow(ownerId: UUID) {
        let previous = activeWindow
        guard planner.remove(ownerId: ownerId) else { return }
        reconcileWindows(previous: previous)
    }

    public func suspendActiveWindow(ownerId: UUID) {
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

    public func cancelAllDownloads() {
        files.cancelScheduledWindowWork()
        downloads.resetWindowFailures()
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
#if os(tvOS) || os(visionOS)
        eviction.cancelWindowEviction()
#endif
        cancelUnretainedDownloadsAndPendingWork()
        files.cancelAllRemovals()
        for (path, failure) in failedDecodes where !deferCleanupIfLeased(failure, atPath: path) {
            failedDecodes[path] = nil
        }
        decodes.invalidateAll()
        downloads.resetForeground()
        memoryCache.clear()
        planner.clear()
        eviction.setWindowPaths([])
        downloads.updatePriorities()
        downloads.startIfNeeded()
    }

    public func fileGeneration(for url: URL) -> UInt64? {
        diskStore.fileGeneration(for: url)
    }

    public func windowDownloadFailure(
        for descriptor: PlayerMediaDescriptor
    ) -> PlayerMediaFileResolver.Failure? {
        downloads.windowDownloadFailure(forKey: cacheKey(for: descriptor))?.reason
    }

    public func knownLocalFileURL(
        for descriptor: PlayerMediaDescriptor
    ) -> URL? {
        let key = cacheKey(for: descriptor)
        guard fileState(forKey: key) == .available else { return nil }
        let url = planner.location(for: descriptor).mediaURL
        eviction.touch(descriptor)
        return url
    }

    public func existingFileURL(
        for descriptor: PlayerMediaDescriptor
    ) async -> URL? {
        let location = planner.location(for: descriptor)
        guard !downloads.isFinalizing(location.key), !files.isRemoving(atPath: location.mediaPath),
              await files.refreshAvailability(at: location) else { return nil }
        return knownLocalFileURL(for: descriptor)
    }

    public func discardFailedWebMedia(_ version: PlayerMediaFileVersion) async {
        let descriptor = version.descriptor
        guard !Task.isCancelled, !descriptor.isStaticImage, let generation = version.generation else { return }
        let location = planner.location(for: descriptor)
        guard location.mediaURL == version.fileURL, !hasLease(atPath: location.mediaPath) else { return }
        if !files.isRemoving(atPath: location.mediaPath) {
            guard let file = files.knownFile(forKey: location.key), file.url == location.mediaURL,
                  file.generation == generation else { return }
        }
        await files.removeCorruptFile(at: location, ifGeneration: generation, matching: version)
        downloads.startIfNeeded()
    }

    public func image(
        for descriptor: PlayerMediaDescriptor,
        policy: DownloadableMediaImagePolicy = .foreground,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) async -> DownloadableMediaImage? {
        await imageEntry(
            for: descriptor,
            policy: policy,
            variant: variant
        )?.image
    }

    public func imageEntry(
        for descriptor: PlayerMediaDescriptor,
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

    public func file(
        for descriptor: PlayerMediaDescriptor
    ) async -> URL? {
        let result = DownloadableMediaDemand.FileRequest()
        return await load(descriptor, result: result) { asset, id in
            asset.files[id] = result
        }
    }

    public func downloadedSourceURL(
        for descriptor: PlayerMediaDescriptor
    ) async -> URL {
        await diskStore.sourceURL(
            at: planner.location(for: descriptor)
        ) ?? descriptor.url
    }

    public func fileLease(
        for descriptor: PlayerMediaDescriptor
    ) -> DownloadableMediaFileLease {
        let release = makeFileRelease(for: descriptor)
        return DownloadableMediaFileLease(release: release)
    }

    private func protectFromEviction(_ descriptor: PlayerMediaDescriptor) {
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
#if DEBUG && (os(iOS) || os(macOS))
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
        } else if state == .blocked, let failure = failedDecodes[location.mediaPath],
                  failure.removalID == nil, failure.generation == diskStore.fileGeneration(atPath: location.mediaPath) {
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
        files.cancelRemovals(atPath: location.mediaPath)
        protectFromEviction(descriptor)
        demand.acquire(descriptor, key: key) { $0.leases += 1 }
#if os(tvOS) || os(visionOS)
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        downloads.updatePriorities()
        downloads.startIfNeeded()

        return { [weak self] in
            Task { @MainActor [weak self] in
                await self?.releaseLease(at: location)
            }
        }
    }

    private func releaseLease(at location: DownloadableMediaDiskLocation) async {
        let key = location.key
        let descriptor = location.descriptor
        demand.release(key) { $0.leases -= 1 }
        let count = demand[key]?.leases ?? 0
#if DEBUG && (os(iOS) || os(macOS))
        resumeFileLeaseCountWaitersForTesting(forKey: key, count: count)
#endif
        if count == 0 {
            if failedDecodes[location.mediaPath] != nil, !hasLease(atPath: location.mediaPath) {
                await recoverFailedDecode(atPath: location.mediaPath)
            }
            downloads.cancelIfUnneeded(descriptor, key: key)
        }
#if os(iOS) || os(macOS)
        if let activeWindow, layout.sharesDirectory(activeWindow.collectionId, descriptor.collectionId),
           !Set(fileNames(for: descriptor)).isSubset(of: activeWindow.fileNames) {
            eviction.schedulePrune()
        }
#else
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        downloads.updatePriorities()
        downloads.startIfNeeded()
    }

    public func decodedImageSnapshot() -> DownloadableMediaImageSnapshot? {
        memoryCache.snapshot(layout: layout)
    }

    public func cachedDecodedImage(
        for descriptor: PlayerMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) -> DownloadableMediaImage? {
        cachedDecodedImageEntry(
            for: descriptor,
            variant: variant
        )?.image
    }

    public func cachedDecodedImageEntry(
        for descriptor: PlayerMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) -> DownloadableMediaImageEntry? {
        let lookup = memoryCache.lookup(forKey: cacheKey(for: descriptor), variant: variant)
        return cachedEntry(lookup, for: descriptor)
    }

    public func anyCachedDecodedImageEntry(
        for descriptor: PlayerMediaDescriptor
    ) -> DownloadableMediaImageEntry? {
        let lookup = memoryCache.lookup(forKey: cacheKey(for: descriptor), variant: nil)
        return cachedEntry(lookup, for: descriptor)
    }

    public func sharpestCachedDecodedImageEntry(
        for descriptor: PlayerMediaDescriptor
    ) -> DownloadableMediaImageEntry? {
        let lookup = memoryCache.sharpestLookup(forKey: cacheKey(for: descriptor))
        return cachedEntry(lookup, for: descriptor)
    }

    private func cachedEntry(
        _ lookup: DownloadableMediaMemoryCache.Lookup?,
        for descriptor: PlayerMediaDescriptor
    ) -> DownloadableMediaImageEntry? {
        guard let lookup else { return nil }
        if lookup.recordsDiskAccess {
            eviction.touch(descriptor)
        }
        return lookup.entry
    }

    public var webViewHTMLDirectoryURL: URL {
        layout.webViewHTMLDirectoryURL
    }

    public var webViewReadAccessURL: URL {
        layout.webViewReadAccessURL
    }

    public nonisolated func fileAvailabilityChange(
        _ notification: Notification,
        affects descriptor: PlayerMediaDescriptor,
        or adjacent: PlayerMediaDescriptor? = nil
    ) -> Bool {
        if files.publisher.change(notification, affects: descriptor) { return true }
        guard let adjacent else { return false }
        return files.publisher.change(notification, affects: adjacent)
    }

    public func fileAvailabilityChange(
        _ notification: Notification,
        affectsCollection collectionId: String
    ) -> Bool {
        files.publisher.change(
            notification,
            affectsCollection: collectionId
        )
    }

    public func fileAvailabilityTokenIndices(
        _ notification: Notification,
        inCollection collectionId: String
    ) -> Set<Int>? {
        files.publisher.tokenIndices(notification, inCollection: collectionId)
    }

    public func fileAvailabilityTokenIndex(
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
        _ descriptor: PlayerMediaDescriptor,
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
        demand.hasLease(atPath: path, in: planner)
    }

    private func fileNamesProtectedFromEviction(
        collectionId: String,
        allowedFileNames: Set<String>
    ) -> Set<String> {
        var protectedFileNames = allowedFileNames
        func protect(_ descriptor: PlayerMediaDescriptor) {
            guard layout.sharesDirectory(descriptor.collectionId, collectionId) else { return }
            protectedFileNames.formUnion(fileNames(for: descriptor))
        }

        downloads.forEachOngoingDescriptor(protect)
        for asset in demand.assets.values where asset.hasConsumers { protect(asset.descriptor) }
        return protectedFileNames
    }

#if DEBUG && (os(iOS) || os(macOS))
    private func resumeFileLeaseCountWaitersForTesting(forKey key: String, count: Int) {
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

    private func deferCleanupIfLeased(_ failure: FailedDecode, atPath path: String) -> Bool {
        guard hasLease(atPath: path), failure.generation == diskStore.fileGeneration(atPath: path) else { return false }
        failedDecodes[path] = FailedDecode(generation: failure.generation, locations: failure.locations)
        var keys = Set(failure.locations.map(\.key))
        for (reader, asset) in demand.assets where !asset.files.isEmpty {
            if planner.location(for: asset.descriptor).mediaPath == path {
                keys.insert(reader)
            }
        }
        for reader in keys {
            finishFiles(forKey: reader, with: nil)
            if demand[reader]?.needsImageDownload != true { downloads.discardPending(forKey: reader) }
        }
        return true
    }

    private func recoverFailedDecode(atPath path: String) async {
        guard let failure = failedDecodes[path], failure.removalID == nil,
              let location = failure.locations.first else { return }
        let id = UUID()
        failedDecodes[path]?.removalID = id
        while !Task.isCancelled, !hasLease(atPath: path), diskStore.fileGeneration(atPath: path) == failure.generation {
            let result = await files.removeCorruptFile(at: location, ifGeneration: failure.generation)
            guard let current = failedDecodes[path] else {
                _ = deferCleanupIfLeased(failure, atPath: path)
                return
            }
            guard current.removalID == id else { return }
            guard result == .cancelled else { break }
        }
        guard let pending = failedDecodes.removeValue(forKey: path),
              !deferCleanupIfLeased(pending, atPath: path) else { return }
        let unchanged = diskStore.fileGeneration(atPath: path) == pending.generation
        for item in pending.locations {
            if unchanged {
                downloads.discardPending(forKey: item.key)
                didStopDownload(forKey: item.key)
            } else {
                requestReplacementIfNeeded(at: item)
            }
        }
    }

    private func requestReplacementIfNeeded(at location: DownloadableMediaDiskLocation) {
        if demand[location.key]?.needsImageDownload == true {
            downloads.beginForegroundWork(forKey: location.key)
            downloads.enqueueDemand(location.descriptor, key: location.key)
        } else {
            downloads.finishForegroundWork(forKey: location.key)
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
        for descriptors: [PlayerMediaDescriptor]
    ) {
        guard let activeWindow,
              descriptors.contains(where: { descriptor in
                  layout.sharesDirectory(descriptor.collectionId, activeWindow.collectionId)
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
        for descriptor: PlayerMediaDescriptor,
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

    private func shouldKeepDecodedImage(_ descriptor: PlayerMediaDescriptor, key: String) -> Bool {
#if os(iOS)
        guard !isPrefetchPaused else { return false }
#endif
        return activeWindow?.collectionId == descriptor.collectionId
            && activeWindow?.decodedKeys.contains(key) == true
    }

    private func shouldCacheDecodedImage(
        _ descriptor: PlayerMediaDescriptor,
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

    private func cacheKey(for descriptor: PlayerMediaDescriptor) -> String {
        planner.key(for: descriptor)
    }

    private func fileNames(for descriptor: PlayerMediaDescriptor) -> [String] {
        planner.fileNames(for: descriptor)
    }
}

extension DownloadableMediaCache: DownloadableMediaDownloadDelegate {
    func fileState(forKey key: String) -> DownloadableMediaFileState {
        if downloads.isFinalizing(key) { return .blocked }
        let known = files.knownFiles[key]
        guard let url = known ?? demand[key].map({ planner.location(for: $0.descriptor).mediaURL }) else { return .missing }
        let path = layout.diskPath(for: url)
        if files.isRemoving(atPath: path) { return .blocked }
        guard let generation = diskStore.fileGeneration(atPath: path) else { return .missing }
        if failedDecodes[path]?.generation == generation { return .blocked }
        return known == nil ? .missing : .available
    }

    func isDescriptorInActiveWindow(_ descriptor: PlayerMediaDescriptor) -> Bool {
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
        for descriptor: PlayerMediaDescriptor,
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
#if DEBUG && (os(iOS) || os(macOS))
        let isLeased = hasLease(atPath: location.mediaPath)
#endif
        let path = location.mediaPath
        if let generation {
            if failedDecodes[path]?.generation != generation {
                failedDecodes[path] = FailedDecode(generation: generation, locations: failedDecodes[path]?.locations ?? [])
            }
            failedDecodes[path]?.locations.insert(location)
            await recoverFailedDecode(atPath: path)
        } else {
            requestReplacementIfNeeded(at: location)
        }
        downloads.startIfNeeded()
#if DEBUG && (os(iOS) || os(macOS))
        if !isLeased { await runAfterCorruptFileRecoveryForTestingIfNeeded() }
        if let generation, failedDecodes[path]?.generation == generation {
            await runAfterRetainedDecodeFailureForTestingIfNeeded()
        }
#endif
    }

#if DEBUG && (os(iOS) || os(macOS))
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

#if DEBUG
@_spi(Testing) public extension DownloadableMediaCache {
    static var maximumConcurrentDownloads: Int { DownloadableMediaDownloadScheduler.maximumConcurrentDownloads }

    func hasScheduledFileWorkForTesting(for descriptor: PlayerMediaDescriptor) -> Bool {
        downloads.contains(cacheKey(for: descriptor))
    }
}
#endif

#if DEBUG && (os(iOS) || os(macOS))
@_spi(Testing) public extension DownloadableMediaCache {
    func fileDemandCountForTesting(for descriptor: PlayerMediaDescriptor) -> Int {
        demand[cacheKey(for: descriptor)]?.files.values.filter { !$0.isCancelled }.count ?? 0
    }

#if os(iOS)
    func installDecodedImageForTesting(
        _ image: DownloadableMediaImage,
        for descriptor: PlayerMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) {
        memoryCache.installInjectedImage(
            image,
            forKey: cacheKey(for: descriptor),
            collectionId: descriptor.collectionId,
            variant: variant
        )
    }
#endif

    func setDecodedImageCacheAcceptsInsertionsForTesting(_ acceptsInsertions: Bool) {
        memoryCache.setAcceptsInsertionsForTesting(acceptsInsertions)
    }

    func installMemoryCachedImageForTesting(
        _ image: DownloadableMediaImage,
        for descriptor: PlayerMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) {
        cache(image, for: descriptor, variant: variant)
    }

#if os(iOS)
    func removeMemoryCachedImageForTesting(
        for descriptor: PlayerMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) {
        memoryCache.removeImageForTesting(
            forKey: cacheKey(for: descriptor),
            variant: variant
        )
    }

    func removeDecodedImageForTesting(
        for descriptor: PlayerMediaDescriptor,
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
#endif

    func cachedFileURLForTesting(
        for descriptor: PlayerMediaDescriptor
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
        _ descriptors: [PlayerMediaDescriptor]
    ) {
        for descriptor in descriptors {
            let key = cacheKey(for: descriptor)
            demand.acquire(descriptor, key: key) { _ in }
            demand.release(key) { _ in }
        }
    }

#if os(iOS)
    func handleMemoryWarningForTesting() {
        handleMemoryWarning()
    }
#endif

    func waitForWindowWorkForTesting() async throws {
        try await files.waitForWindowWorkForTesting()
    }

    func hasPendingWindowDecodeVariantForTesting(
        for descriptor: PlayerMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant
    ) -> Bool {
        decodes.hasPendingWindowDecodeVariantForTesting(for: descriptor, variant: variant)
    }

    func hasActiveImageDecodeForTesting(
        for descriptor: PlayerMediaDescriptor
    ) -> Bool {
        decodes.hasActiveImageDecodeForTesting(for: descriptor)
    }

#if os(iOS)
    func decodedVariantMetadataCountsForTesting() -> (
        count: Int,
        capacity: Int
    ) {
        memoryCache.metadataCountsForTesting
    }
#endif

    func hasForegroundFileWorkForTesting(
        for descriptor: PlayerMediaDescriptor
    ) -> Bool {
        let key = cacheKey(for: descriptor)
        return foregroundKey == key && downloads.foregroundWorkKeys.contains(key) && downloads.contains(key)
    }

    func hasForegroundWorkForTesting(
        for descriptor: PlayerMediaDescriptor
    ) -> Bool {
        let key = cacheKey(for: descriptor)
        return foregroundKey == key && downloads.foregroundWorkKeys.contains(key)
    }

    func prioritizeForegroundImageForTesting(
        _ descriptor: PlayerMediaDescriptor,
        requiredDecodeVariant: DownloadableMediaImageDecodeVariant
    ) {
        prioritizeForegroundImageIfNeeded(
            descriptor,
            requiredDecodeVariant: requiredDecodeVariant,
            state: .available
        )
    }

    func imageDemandCountForTesting(
        for descriptor: PlayerMediaDescriptor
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
        for descriptor: PlayerMediaDescriptor,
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
        for descriptor: PlayerMediaDescriptor
    ) async {
        _ = await diskStore.removePair(
            at: planner.location(for: descriptor)
        )
    }

    func waitForFileLeaseCountForTesting(
        for descriptor: PlayerMediaDescriptor,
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
