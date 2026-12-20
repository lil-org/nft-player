// ∅ 2026 lil org

import CoreGraphics
import Foundation
import os

#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension Notification.Name {
    nonisolated static let downloadableMediaCacheFileAvailabilityDidChange = Notification.Name("DownloadableMediaCacheFileAvailabilityDidChange")
    nonisolated static let downloadableMediaCacheDecodedImageDidBecomeAvailable = Notification.Name("DownloadableMediaCacheDecodedImageDidBecomeAvailable")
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

    nonisolated static func adjacentDescriptor(
        collectionId: String,
        currentTokenIndex: Int,
        tokenCount: Int,
        direction: PrefetchDirection
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        let targetTokenIndex = currentTokenIndex + direction.adjacentOffset
        guard targetTokenIndex >= 0, targetTokenIndex < tokenCount else { return nil }
        return CollectionCatalog.downloadableMediaDescriptor(
            specificCollectionId: collectionId,
            tokenIndex: targetTokenIndex
        )
    }

    nonisolated static func adjacentDescriptor(
        for context: PlayerTokenContext?,
        direction: PrefetchDirection
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard let context else { return nil }
        return adjacentDescriptor(
            collectionId: context.collectionId,
            currentTokenIndex: context.tokenIndex,
            tokenCount: context.tokenCount,
            direction: direction
        )
    }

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

    private nonisolated struct RetainedFileNameKey: Hashable, Sendable {
        let collectionId: String
        let fileName: String
    }

    private struct ImageLoadRequest {
        let id = UUID()
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        let variant: DownloadableMediaImageDecodeVariant
        let policy: DownloadableMediaImagePolicy
        let onPreview: PreviewHandler?
        let result: DownloadableMediaAsyncRequest<DownloadableMediaImageEntry?>
    }
    private typealias ImageLoadRequests = [UUID: ImageLoadRequest]

    private struct FileLoadRequest {
        let id = UUID()
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        let result: DownloadableMediaAsyncRequest<URL?>
    }
    private typealias FileLoadRequests = [UUID: FileLoadRequest]

    private var activeWindow: ActiveWindow? { planner.activeWindow }
#if os(iOS)
    private var isPrefetchPaused = false
#endif
    var foregroundKey: String? { downloads.foregroundKey }
    private var imageCompletions = [String: ImageLoadRequests]()
    private var fileCompletions = [String: FileLoadRequests]()
    private var retainedFileKeys = [String: Int]()
    private var retainedFileNameKeys = [RetainedFileNameKey: Int]()
    private var retainedDecodeFailureDescriptors = [String: CollectionCatalogDownloadableMediaDescriptor]()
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
        files = DownloadableMediaAvailabilityCoordinator(
            store: diskStore, eviction: eviction, notificationCenter: notificationCenter
        )
        downloads = DownloadableMediaDownloadCoordinator(
            downloader: downloader, planner: planner, store: diskStore,
            eviction: eviction, files: files, network: network
        )
        decodes = DownloadableMediaDecodeCoordinator(
            foregroundDecoder: imageDecoder, prefetchDecoder: prefetchImageDecoder,
            memoryCache: memoryCache, planner: planner,
            diskStore: diskStore, eviction: eviction
        )
        downloads.delegate = self
        decodes.delegate = self
        eviction.didRemove = { [weak files] urls in
            await files?.applyRemovedMediaURLs(urls)
        }
        network?.onPathChange = { [weak self] capacity, reconnected in
            self?.updatePlayback(for: capacity, reconnected: reconnected)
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
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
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
    ) -> CollectionCatalogDownloadableMediaDescriptor {
        let previous = activeWindow
        let current = network.map { windowBuilder.resized(window, for: $0.capacity) } ?? window
        downloads.resetWindowFailures()
        planner.install(current, ownerId: ownerId, ownership: ownership)
        reconcileWindows(previous: previous)
        return current.currentDescriptor
    }

    private func updatePlayback(for capacity: PlayerMediaWindowBuilder.Capacity, reconnected: Bool) {
        let previous = activeWindow
        guard planner.resizePlayback(for: capacity, using: windowBuilder)
            || (reconnected && planner.hasActivePlayback) else { return }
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
        retainedKeys.formUnion(imageCompletions.keys)
        retainedKeys.formUnion(fileCompletions.keys)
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
        }) { [weak self] availability in
            guard let self else { return }
            if self.downloads.allowsWindowDownload(forKey: key) {
                self.prioritizeForegroundImageIfNeeded(
                    plan.foregroundDescriptor,
                    requiredDecodeVariant: plan.foregroundDecodeVariant,
                    hasFile: availability.hasFile(forKey: key)
                )
            }
            self.decodes.decodeWindow(plan.decodedRequests, availability: availability)
            self.downloads.enqueueWindow(plan.downloadDescriptors, availability: availability)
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

    func knownLocalFileURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> URL? {
        let key = cacheKey(for: descriptor)
        guard !downloads.isFinalizing(key), let url = files.knownURL(forKey: key) else { return nil }
        eviction.touch(descriptor)
        return url
    }

    func existingFileURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) async -> URL? {
        let key = cacheKey(for: descriptor)
        guard !downloads.isFinalizing(key),
              let url = await files.existingURL(at: planner.location(for: descriptor)),
              !downloads.isFinalizing(key) else { return nil }
        eviction.touch(descriptor)
        return url
    }

#if os(macOS)
    func discardFailedWebMedia(_ version: PlayerMediaMetadata.FileVersion) async {
        let descriptor = version.descriptor
        let key = cacheKey(for: descriptor)
        guard !descriptor.isStaticImage,
              files.knownURL(forKey: key) == version.fileURL,
              await PlayerMediaMetadata.FileVersion.load(fileURL: version.fileURL, descriptor: descriptor) == version,
              !Task.isCancelled, !hasRetainedFile(forKey: key), !downloads.contains(key),
              files.knownURL(forKey: key) == version.fileURL else { return }
        await files.removeCorruptFile(at: planner.location(for: descriptor))
    }
#endif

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
        let request = DownloadableMediaAsyncRequest<DownloadableMediaImageEntry?>()
        return await withTaskCancellationHandler {
            let cancellation = beginImageRequest(
                for: descriptor,
                policy: policy,
                variant: variant,
                onPreview: onPreview,
                result: request
            )
            request.installCancellation(cancellation ?? {})
            return await request.wait()
        } onCancel: {
            request.cancel(returning: nil)
        }
    }

    func file(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) async -> URL? {
        let request = DownloadableMediaAsyncRequest<URL?>()
        return await withTaskCancellationHandler {
            let cancellation = beginFileRequest(
                for: descriptor,
                result: request
            )
            request.installCancellation(cancellation ?? {})
            return await request.wait()
        } onCancel: {
            request.cancel(returning: nil)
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

    private func beginImageRequest(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        policy: DownloadableMediaImagePolicy,
        variant: DownloadableMediaImageDecodeVariant,
        onPreview: PreviewHandler?,
        result: DownloadableMediaAsyncRequest<DownloadableMediaImageEntry?>
    ) -> (@MainActor @Sendable () -> Void)? {
        protectFromEviction(descriptor)
        guard descriptor.isStaticImage else {
            result.finish(nil)
            return nil
        }

        let key = cacheKey(for: descriptor)
        let callback = ImageLoadRequest(
            descriptor: descriptor,
            variant: variant.normalized,
            policy: policy,
            onPreview: onPreview,
            result: result
        )
#if DEBUG && os(iOS)
        imageRequestCountForTesting += 1
#endif
        Self.signposter.emitEvent("Image Request", id: .exclusive)
        if imageCompletions[key] == nil { eviction.retain(descriptor) }
        imageCompletions[key, default: [:]][callback.id] = callback
        decodes.demandChanged(forKey: key, addedForegroundDemand: policy == .foreground)
#if os(tvOS) || os(visionOS)
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        Task { @MainActor [weak self] in
            guard let self, !result.isCancelled,
                  self.imageCompletions[key]?[callback.id] != nil else {
                return
            }

            if let entry = self.cachedDecodedImageEntry(for: descriptor, variant: variant) {
                guard self.removeImageCompletion(forKey: key, requestId: callback.id) else { return }
                self.decodes.demandChanged(forKey: key)
                self.complete([callback], with: entry)
                return
            }

            let location = self.planner.location(for: descriptor)
            let availability = await self.files.currentFileAvailability(for: location)
            guard !result.isCancelled,
                  self.imageCompletions[key]?[callback.id] != nil else {
                return
            }
            let hasFile = availability.hasFile(forKey: key) == true
            switch policy {
            case .localOnly:
                guard hasFile, !self.files.isRemovingCorruptFile(forKey: key),
                      self.retainedDecodeFailureDescriptors[key] == nil else {
                    self.finishLocalImageRequest(callback, key: key)
                    return
                }
            case .foreground:
                self.prioritizeForegroundImageIfNeeded(
                    descriptor,
                    requiredDecodeVariant: variant,
                    hasFile: hasFile
                )
            case .preservingPrefetch:
                self.downloads.enqueueDemand(descriptor, key: key, hasFile: hasFile)
            }
            if hasFile {
                self.eviction.touch(descriptor)
                self.decodes.requestCachedImage(at: location, variant: variant)
                return
            }
            self.downloads.startIfNeeded(availability: availability)
        }

        return { [weak self, id = callback.id] in
            guard let self, self.removeImageCompletion(forKey: key, requestId: id) else { return }
            self.demandEnded(for: descriptor, key: key, image: true)
        }
    }

    private func beginFileRequest(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        result: DownloadableMediaAsyncRequest<URL?>
    ) -> (@MainActor @Sendable () -> Void)? {
        protectFromEviction(descriptor)
        let key = cacheKey(for: descriptor)
        let callback = FileLoadRequest(descriptor: descriptor, result: result)
        if fileCompletions[key] == nil { eviction.retain(descriptor) }
        fileCompletions[key, default: [:]][callback.id] = callback
#if os(tvOS) || os(visionOS)
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        Task { @MainActor [weak self] in
            guard let self, !result.isCancelled,
                  self.fileCompletions[key]?[callback.id] != nil else {
                return
            }
            let location = self.planner.location(for: descriptor)
            let fileURL = location.mediaURL
            let availability = await self.files.currentFileAvailability(for: location)
            guard !result.isCancelled,
                  self.fileCompletions[key]?[callback.id] != nil else {
                return
            }
            let hasFile = !self.downloads.isFinalizing(key)
                && availability.hasFile(forKey: key) == true
            guard !hasFile else {
                _ = self.removeFileCompletion(forKey: key, requestId: callback.id)
                self.eviction.touch(descriptor)
                self.completeFile([callback], with: fileURL)
                return
            }

            self.prioritizeForegroundImageIfNeeded(
                descriptor,
                requiredDecodeVariant: nil,
                hasFile: false
            )
            self.downloads.startIfNeeded(availability: availability)
        }

        return { [weak self, id = callback.id] in
            guard let self, self.removeFileCompletion(forKey: key, requestId: id) else { return }
            self.demandEnded(for: descriptor, key: key, image: false)
        }
    }

    private func demandEnded(for descriptor: CollectionCatalogDownloadableMediaDescriptor, key: String, image: Bool) {
        let didEnd = downloads.cancelIfUnneeded(descriptor, key: key)
        if image { decodes.demandChanged(forKey: key) }
        guard didEnd else { return }
#if os(tvOS) || os(visionOS)
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        downloads.startIfNeeded()
    }

    private func removeImageCompletion(forKey key: String, requestId: UUID) -> Bool {
        guard let callback = imageCompletions[key]?.removeValue(forKey: requestId) else { return false }
        if imageCompletions[key]?.isEmpty == true {
            imageCompletions[key] = nil
            eviction.release(callback.descriptor)
        }
        return true
    }

    private func finishLocalImageRequest(_ callback: ImageLoadRequest, key: String) {
        guard removeImageCompletion(forKey: key, requestId: callback.id) else { return }
        decodes.demandChanged(forKey: key)
        complete([callback], with: nil)
    }

    private func detachImageCallbacks(
        forKey key: String,
        variant: DownloadableMediaImageDecodeVariant? = nil
    ) -> ImageLoadRequests {
        guard let stored = imageCompletions.removeValue(forKey: key) else { return [:] }
        var matching = stored
        if let variant {
            for (id, callback) in stored where !variant.satisfies(callback.variant) {
                matching.removeValue(forKey: id)
                imageCompletions[key, default: [:]][id] = callback
            }
        }
        if imageCompletions[key] == nil, let descriptor = stored.values.first?.descriptor {
            eviction.release(descriptor)
            decodes.updatePendingDemand(forKey: key)
        }
        return matching
    }

    private func completeCachedImageCallbacksIfPossible(forKey key: String) {
        let callbacks = Array((imageCompletions[key] ?? [:]).values)
        var didCompleteCallback = false
        for callback in callbacks {
            guard let entry = cachedDecodedImageEntry(
                for: callback.descriptor,
                variant: callback.variant
            ), removeImageCompletion(
                forKey: key,
                requestId: callback.id
            ) else {
                continue
            }
            didCompleteCallback = true
            complete([callback], with: entry)
        }
        if didCompleteCallback {
            decodes.demandChanged(forKey: key)
        }
    }

    private func detachFileCallbacks(forKey key: String) -> FileLoadRequests {
        guard let callbacks = fileCompletions.removeValue(forKey: key) else {
            return [:]
        }
        if let descriptor = callbacks.values.first?.descriptor {
            eviction.release(descriptor)
        }
        return callbacks
    }

    private func removeFileCompletion(forKey key: String, requestId: UUID) -> Bool {
        guard let callback = fileCompletions[key]?.removeValue(forKey: requestId) else { return false }
        if fileCompletions[key]?.isEmpty == true {
            fileCompletions[key] = nil
            eviction.release(callback.descriptor)
        }
        return true
    }

    private func makeFileRelease(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> @Sendable () -> Void {
        let key = cacheKey(for: descriptor)
        files.cancelCorruptRemoval(forKey: key)
        let collectionId = descriptor.collectionId
        let fileNameKeys = fileNames(for: descriptor).map {
            RetainedFileNameKey(collectionId: collectionId, fileName: $0)
        }

#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
#if os(tvOS) || os(visionOS)
        eviction.cancelWindowEviction()
        eviction.cancelRemovals(
            collectionId: collectionId,
            fileNames: Set(fileNameKeys.map(\.fileName))
        )
#endif
        retainedFileKeys[key, default: 0] += 1
        for fileNameKey in fileNameKeys {
            retainedFileNameKeys[fileNameKey, default: 0] += 1
        }
        eviction.retain(descriptor)
#if os(tvOS) || os(visionOS)
        if let activeWindow {
            scheduleFileEvictionOutsideWindow(
                collectionId: activeWindow.collectionId,
                allowedFileNames: activeWindow.fileNames
            )
        }
#endif
        downloads.updatePriorities()
        downloads.startIfNeeded()

        return { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.releaseRetainedFile(
                    for: descriptor,
                    key: key,
                    fileNameKeys: fileNameKeys
                )
                if !self.hasRetainedFile(forKey: key) {
                    await self.handleRetainedDecodeFailureIfNeeded(forKey: key)
                    self.downloads.cancelIfUnneeded(descriptor, key: key)
                }
                if let activeWindow,
                   activeWindow.collectionId == collectionId,
                   !Set(self.fileNames(for: descriptor)).isSubset(of: activeWindow.fileNames) {
#if os(iOS) || os(macOS)
                    self.eviction.schedulePrune()
#elseif os(tvOS) || os(visionOS)
                    self.eviction.cancelWindowEviction()
                    self.scheduleFileEvictionOutsideWindow(
                        collectionId: collectionId,
                        allowedFileNames: activeWindow.fileNames
                    )
#endif
                }
                self.downloads.updatePriorities()
                self.downloads.startIfNeeded()
            }
        }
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
        hasFile knownFileAvailability: Bool? = nil
    ) {
        let key = cacheKey(for: descriptor)
        downloads.selectForeground(key)
        decodes.promoteForeground()
        let hasFile = knownFileAvailability ?? files.hasFile(forKey: key)
        let isReady: Bool
        if descriptor.isStaticImage,
           let required = strongestForegroundDecodeRequirement(forKey: key, including: requiredDecodeVariant) {
            isReady = memoryCache.image(forKey: key, variant: required) != nil
        } else {
            isReady = hasFile
        }
        if isReady {
            downloads.finishForegroundWork(forKey: key)
        } else {
            downloads.beginForegroundWork(descriptor, key: key, hasFile: hasFile)
        }
    }

    private func strongestForegroundDecodeRequirement(
        forKey key: String,
        including proposed: DownloadableMediaImageDecodeVariant? = nil
    ) -> DownloadableMediaImageDecodeVariant? {
        guard foregroundKey == key else { return nil }
        var variants = requestedVariants(forKey: key)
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
        (retainedFileKeys[key] ?? 0) > 0
    }

    private func fileNamesProtectedFromEviction(
        collectionId: String,
        allowedFileNames: Set<String>
    ) -> Set<String> {
        var protectedFileNames = allowedFileNames
        protectedFileNames.formUnion(retainedFileNameKeys.keys.compactMap { key in
            key.collectionId == collectionId ? key.fileName : nil
        })

        func protect(_ descriptor: CollectionCatalogDownloadableMediaDescriptor) {
            guard descriptor.collectionId == collectionId else { return }
            protectedFileNames.formUnion(fileNames(for: descriptor))
        }

        downloads.forEachOngoingDescriptor(protect)
        imageCompletions.values.forEach { callbacks in
            callbacks.values.forEach { protect($0.descriptor) }
        }
        fileCompletions.values.forEach { callbacks in
            callbacks.values.forEach { protect($0.descriptor) }
        }
        return protectedFileNames
    }

    private func releaseRetainedFile(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String,
        fileNameKeys: [RetainedFileNameKey]
    ) {
        decrementRetainedCount(for: key, in: &retainedFileKeys)
        for fileNameKey in fileNameKeys {
            decrementRetainedCount(for: fileNameKey, in: &retainedFileNameKeys)
        }
#if DEBUG && os(iOS)
        resumeFileLeaseCountWaitersForTesting(forKey: key)
#endif
        eviction.release(descriptor)
    }

#if DEBUG && os(iOS)
    private func resumeFileLeaseCountWaitersForTesting(forKey key: String) {
        let count = retainedFileKeys[key] ?? 0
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

    private func handleRetainedDecodeFailureIfNeeded(
        forKey key: String
    ) async {
        guard let descriptor = retainedDecodeFailureDescriptors.removeValue(forKey: key) else { return }
        eviction.release(descriptor)
        await files.removeCorruptFile(at: planner.location(for: descriptor))
        if hasRetainedFile(forKey: key) {
            retainFailedDecode(descriptor, key: key)
            return
        }

        if hasImageDownloadDemand(forKey: key) {
            downloads.beginForegroundWork(descriptor, key: key, hasFile: false)
        } else {
            downloads.finishForegroundWork(forKey: key)
            downloads.startIfNeeded()
        }
    }

    private func decrementRetainedCount<Key: Hashable>(for value: Key, in counts: inout [Key: Int]) {
        guard let count = counts[value] else { return }
        if count <= 1 {
            counts.removeValue(forKey: value)
        } else {
            counts[value] = count - 1
        }
    }

    private func complete(
        _ callbacks: ImageLoadRequests,
        with entry: DownloadableMediaImageEntry?
    ) {
        complete(Array(callbacks.values), with: entry)
    }

    private func complete(
        _ callbacks: [ImageLoadRequest],
        with entry: DownloadableMediaImageEntry?
    ) {
        let activeCallbacks = callbacks.filter { !$0.result.isCancelled }
        guard !activeCallbacks.isEmpty else {
#if os(tvOS) || os(visionOS)
            rescheduleFileEvictionIfNeeded(for: callbacks.map(\.descriptor))
#endif
            return
        }
        Task { @MainActor [weak self] in
            activeCallbacks.forEach { callback in
                guard !callback.result.isCancelled else { return }
                callback.result.finish(entry)
            }
#if os(tvOS) || os(visionOS)
            self?.rescheduleFileEvictionIfNeeded(for: callbacks.map(\.descriptor))
#endif
        }
    }

    private func completeFile(_ callbacks: FileLoadRequests, with fileURL: URL?) {
        completeFile(Array(callbacks.values), with: fileURL)
    }

    private func completeFile(_ callbacks: [FileLoadRequest], with fileURL: URL?) {
        let activeCallbacks = callbacks.filter { !$0.result.isCancelled }
        guard !activeCallbacks.isEmpty else {
#if os(tvOS) || os(visionOS)
            rescheduleFileEvictionIfNeeded(for: callbacks.map(\.descriptor))
#endif
            return
        }
        Task { @MainActor [weak self] in
            var didDeliverFile = false
            activeCallbacks.forEach { callback in
                guard !callback.result.isCancelled else { return }
                didDeliverFile = true
                callback.result.finish(fileURL)
            }
            guard didDeliverFile else {
#if os(tvOS) || os(visionOS)
                self?.rescheduleFileEvictionIfNeeded(for: callbacks.map(\.descriptor))
#endif
                return
            }
#if os(tvOS) || os(visionOS)
            if fileURL == nil {
                self?.rescheduleFileEvictionIfNeeded(for: callbacks.map(\.descriptor))
            }
#endif
        }
    }

    private func cancelUnretainedDownloadsAndPendingWork() {
        let retainedKeys = Set(retainedFileKeys.keys)

        downloads.cancelAll { key, _ in !retainedKeys.contains(key) }

        for key in Array(imageCompletions.keys) {
            complete(detachImageCallbacks(forKey: key), with: nil)
        }
        for key in Array(fileCompletions.keys) where !retainedKeys.contains(key) {
            completeFile(detachFileCallbacks(forKey: key), with: nil)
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

    private func fileURL(for descriptor: CollectionCatalogDownloadableMediaDescriptor) -> URL {
        planner.location(for: descriptor).mediaURL
    }

    private func fileNames(for descriptor: CollectionCatalogDownloadableMediaDescriptor) -> [String] {
        planner.fileNames(for: descriptor)
    }
}

extension DownloadableMediaCache: DownloadableMediaDownloadDelegate {
    private func hasImageDownloadDemand(forKey key: String) -> Bool {
        imageCompletions[key]?.values.contains {
            $0.policy != .localOnly && !$0.result.isCancelled
        } == true
    }

    func hasDownloadDemand(forKey key: String) -> Bool {
        hasImageDownloadDemand(forKey: key) || fileCompletions[key]?.isEmpty == false || hasRetainedFile(forKey: key)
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
        complete(detachImageCallbacks(forKey: key), with: nil)
        completeFile(detachFileCallbacks(forKey: key), with: nil)
    }

    func didDownloadFile(at location: DownloadableMediaDiskLocation) {
        let key = location.key
        let descriptor = location.descriptor
        completeFile(detachFileCallbacks(forKey: key), with: location.mediaURL)
        if !descriptor.isStaticImage {
            complete(detachImageCallbacks(forKey: key), with: nil)
        } else if imageCompletions[key] != nil || shouldKeepDecodedImage(descriptor, key: key) {
            completeCachedImageCallbacksIfPossible(forKey: key)
            if decodes.requestDownloadedImage(at: location) { return }
        }
        downloads.finishForegroundWork(forKey: key)
    }
}

extension DownloadableMediaCache: DownloadableMediaDecodeDelegate {
    func hasImageDemand(forKey key: String) -> Bool {
        imageCompletions[key] != nil
    }

    func hasForegroundImageDemand(forKey key: String) -> Bool {
        imageCompletions[key]?.values.contains {
            $0.policy == .foreground && !$0.result.isCancelled
        } == true
    }

    func requestedVariants(forKey key: String) -> Set<DownloadableMediaImageDecodeVariant> {
        guard let callbacks = imageCompletions[key] else { return [] }
        return Set(callbacks.values.compactMap { $0.result.isCancelled ? nil : $0.variant })
    }

    func didDecodeImage(
        _ entry: DownloadableMediaImageEntry,
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String
    ) -> Bool {
        let callbacks = detachImageCallbacks(forKey: key, variant: entry.variant)
        let shouldCache = shouldCacheDecodedImage(
            descriptor, key: key, hasDemandCallbacks: callbacks.values.contains { !$0.result.isCancelled }
        )
        let cached = shouldCache && cache(entry.image, for: descriptor, variant: entry.variant)
        if entry.variant == .playbackPreview, let pending = imageCompletions[key] {
            for callback in pending.values where callback.variant == .full && !callback.result.isCancelled {
                callback.onPreview?(entry)
            }
        }
        let required = strongestForegroundDecodeRequirement(forKey: key)
        if required.map(entry.variant.satisfies) ?? true {
            downloads.finishForegroundWork(forKey: key)
        }
        complete(callbacks, with: entry)
        downloads.startIfNeeded()
        return cached
    }

    func didFailToDecode(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String,
        origin: DownloadableMediaDecodeCoordinator.Origin
    ) async {
        for callback in (imageCompletions[key] ?? [:]).values
        where callback.policy == .localOnly && !callback.result.isCancelled {
            finishLocalImageRequest(callback, key: key)
        }
        if origin == .freshDownload {
            downloads.recordCorruptDownload(forKey: key)
        }
        let isLeased = hasRetainedFile(forKey: key)
        if !isLeased {
            await files.removeCorruptFile(at: planner.location(for: descriptor))
        }
        let retained = hasRetainedFile(forKey: key)
        if retained { retainFailedDecode(descriptor, key: key) }
        if origin == .cachedFile, hasImageDownloadDemand(forKey: key) {
            if !retained {
                downloads.beginForegroundWork(descriptor, key: key, hasFile: false)
                downloads.startIfNeeded()
            }
        } else {
            downloads.finishForegroundWork(forKey: key)
            complete(detachImageCallbacks(forKey: key), with: nil)
            downloads.startIfNeeded()
        }
#if DEBUG && os(iOS)
        if !isLeased { await runAfterCorruptFileRecoveryForTestingIfNeeded() }
        if retained { await runAfterRetainedDecodeFailureForTestingIfNeeded() }
#endif
    }

    private func retainFailedDecode(_ descriptor: CollectionCatalogDownloadableMediaDescriptor, key: String) {
        if retainedDecodeFailureDescriptors.updateValue(descriptor, forKey: key) == nil {
            eviction.retain(descriptor)
        }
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

#if DEBUG && os(iOS)
extension DownloadableMediaCache {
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
        fileURL(for: descriptor)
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
            eviction.retain(descriptor)
            eviction.release(descriptor)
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
            hasFile: true
        )
    }

    func hasScheduledFileWorkForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Bool {
        let key = cacheKey(for: descriptor)
        return downloads.contains(key)
    }

    func imageDemandCountForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Int {
        let key = cacheKey(for: descriptor)
        return imageCompletions[key]?.count ?? 0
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

    func fileDemandCountForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Int {
        let key = cacheKey(for: descriptor)
        return fileCompletions[key]?.values.filter {
            !$0.result.isCancelled
        }.count ?? 0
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
        guard (retainedFileKeys[key] ?? 0) > expectedCount else { return }
        let waiterID = UUID()
        let request = DownloadableMediaAsyncRequest<Void>()
        await withTaskCancellationHandler {
            guard (retainedFileKeys[key] ?? 0) > expectedCount else { return }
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
