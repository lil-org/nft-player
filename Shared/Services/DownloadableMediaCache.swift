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
    private let imageDecodeLane: any DownloadableMediaImageDecoding
    private let planner: DownloadableMediaWindowPlanner
    private let windowBuilder = PlayerMediaWindowBuilder()
    private let layout: DownloadableMediaCacheLayout
    private let diskStore: DownloadableMediaDiskStore
    private let eviction: DownloadableMediaEviction
    private let downloads: DownloadableMediaDownloadScheduler
    private let network: PlayerMediaNetwork?
    private let availabilityPublisher: DownloadableMediaAvailabilityPublisher
    var notificationCenter: NotificationCenter { availabilityPublisher.notificationCenter }
#if DEBUG && os(iOS)
    private struct FileLeaseCountWaiter {
        let id: UUID
        let expectedCount: Int
        let request: DownloadableMediaAsyncRequest<Void>
    }

    private var beforeCorruptFileRemovalForTesting:
        (@Sendable () async -> Void)?
    private var afterCorruptFileRecoveryForTesting:
        (@Sendable () async -> Void)?
    private var afterRetainedDecodeFailureForTesting:
        (@Sendable () async -> Void)?
    private var beforeDownloadFinalizationCommitForTesting:
        (@Sendable () async -> Void)?
    var beforeWindowAvailabilityCommitForTesting: (@Sendable () async -> Void)?
    private var fileLeaseCountWaitersForTesting =
        [String: [FileLeaseCountWaiter]]()
#endif

    private typealias WindowFileAvailability = DownloadableMediaFileAvailability
    private typealias DecodedImageRequest = DownloadableMediaWindowPlanner.DecodeRequest
    private typealias WindowWorkPlan = DownloadableMediaWindowPlanner.WorkPlan
    private typealias ActiveWindow = DownloadableMediaWindowPlanner.ActiveWindow

    private enum WindowDownloadFailure {
        case transport(connectionID: UUID?)
        case terminal

        func canRetry(on connectionID: UUID?) -> Bool {
            guard case let .transport(previous) = self, let connectionID else { return false }
            return connectionID != previous
        }
    }

    private nonisolated enum ImageLoadScheduling: Sendable {
        case foreground
        case preservingPrefetch
    }

    private nonisolated enum ImageDecodeOrigin: Equatable, Sendable {
        case cachedFile
        case freshDownload
    }

    private typealias ImageDecodeGeneration =
        DownloadableMediaImageDecodeGeneration

    private struct ActiveDecode {
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        let fileURL: URL
        let variant: DownloadableMediaImageDecodeVariant
        let generation: ImageDecodeGeneration
        let origin: ImageDecodeOrigin
    }

    private struct RunningDecode {
        let key: String
        let generation: ImageDecodeGeneration
        let signpostState: OSSignpostIntervalState
    }

    private final class LoadRequest {
        let id = UUID()
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func cancelIfNeeded() -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                cancelled = true
                return true
            }
        }
    }

    nonisolated private final class OneShotToken: @unchecked Sendable {
        private let lock = NSLock()
        private var wasTaken = false

        func take() -> Bool {
            lock.withLock {
                guard !wasTaken else { return false }
                wasTaken = true
                return true
            }
        }
    }

    typealias CancellableFileRemovalToken =
        DownloadableMediaFileRemovalToken

    private nonisolated struct RetainedFileNameKey: Hashable, Sendable {
        let collectionId: String
        let fileName: String
    }

    private struct ImageLoadRequest {
        let request: LoadRequest
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        let variant: DownloadableMediaImageDecodeVariant
        let result: DownloadableMediaAsyncRequest<DownloadableMediaImageEntry?>
    }
    private typealias ImageLoadRequests = [UUID: ImageLoadRequest]

    private struct FileLoadRequest {
        let request: LoadRequest
        let descriptor: CollectionCatalogDownloadableMediaDescriptor
        let result: DownloadableMediaAsyncRequest<URL?>
    }
    private typealias FileLoadRequests = [UUID: FileLoadRequest]

    private var activeWindow: ActiveWindow? { planner.activeWindow }
    private var windowDownloadFailures = [String: WindowDownloadFailure]()
    private var windowWorkTask: Task<Void, Never>?
    private var windowWorkGeneration: UInt64 = 0
#if os(iOS)
    private var isPrefetchPaused = false
#endif
    private var activeDecodesByKey = [String: ActiveDecode]()
    private var pendingDecodeKeys = [String]()
    private var runningDecode: RunningDecode?
    private var foregroundKey: String?
    private var foregroundWorkKeys = Set<String>()
    private var completions = [String: ImageLoadRequests]()
    private var fileCompletions = [String: FileLoadRequests]()
    private var retainedFileKeys = [String: Int]()
    private var retainedFileNameKeys = [RetainedFileNameKey: Int]()
    private var retainedDecodeFailureDescriptors = [String: CollectionCatalogDownloadableMediaDescriptor]()
    private var pendingCorruptFileRemovals = [String: CancellableFileRemovalToken]()
    private var memoryWarningObserver: NSObjectProtocol?
    private var knownAvailableFileURLs = [String: URL]()
    private var pendingWindowDecodeVariantsByMediaKey =
        [String: Set<DownloadableMediaImageDecodeVariant>]()
#if DEBUG && os(iOS)
    private var imageRequestCountForTesting = 0
    private var imageDecodeCountForTesting = 0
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
            imageDecoder: DownloadableMediaImageDecoder(),
            network: .shared
        )
    }

    init(
        layout: DownloadableMediaCacheLayout,
        downloader: any DownloadableMediaDownloading,
        imageDecoder: any DownloadableMediaImageDecoding,
        notificationCenter: NotificationCenter = .default,
        observesMemoryWarnings: Bool = true,
        network: PlayerMediaNetwork? = nil
    ) {
        let diskStore = DownloadableMediaDiskStore(layout: layout)
        memoryCache = DownloadableMediaMemoryCache()
        imageDecodeLane = imageDecoder
        self.layout = layout
        self.diskStore = diskStore
        self.network = network
        let planner = DownloadableMediaWindowPlanner(layout: layout)
        self.planner = planner
        let eviction = DownloadableMediaEviction(store: diskStore, planner: planner)
        self.eviction = eviction
        downloads = DownloadableMediaDownloadScheduler(
            downloader: downloader, stagingRoot: layout.stagingRoot, eviction: eviction
        )
        availabilityPublisher = DownloadableMediaAvailabilityPublisher(
            layout: layout,
            notificationCenter: notificationCenter
        )
        eviction.didRemove = { [weak self] urls in
            await self?.applyRemovedMediaURLs(urls)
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

#if DEBUG && os(iOS)
    convenience init(
        layout: DownloadableMediaCacheLayout,
        downloader: any DownloadableMediaDownloading,
        imageDecoder: any DownloadableMediaImageDecoding,
        notificationCenter: NotificationCenter = .default,
        beforeCorruptFileRemovalForTesting:
            (@Sendable () async -> Void)? = nil,
        afterCorruptFileRecoveryForTesting:
            (@Sendable () async -> Void)? = nil,
        afterRetainedDecodeFailureForTesting:
            (@Sendable () async -> Void)? = nil,
        beforeDownloadFinalizationCommitForTesting:
            (@Sendable () async -> Void)? = nil
    ) {
        self.init(
            layout: layout,
            downloader: downloader,
            imageDecoder: imageDecoder,
            notificationCenter: notificationCenter,
            observesMemoryWarnings: false
        )
        self.beforeCorruptFileRemovalForTesting =
            beforeCorruptFileRemovalForTesting
        self.afterCorruptFileRecoveryForTesting =
            afterCorruptFileRecoveryForTesting
        self.afterRetainedDecodeFailureForTesting =
            afterRetainedDecodeFailureForTesting
        self.beforeDownloadFinalizationCommitForTesting =
            beforeDownloadFinalizationCommitForTesting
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
        windowDownloadFailures.removeAll(keepingCapacity: true)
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
               allowsWindowDownload(forKey: cacheKey(for: current)) {
                prioritizeForegroundImageIfNeeded(current, requiredDecodeVariant: nil)
                startDownloadsIfNeeded()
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
            cancelDownloadsOutsideActiveCollection(collectionId: nextWindow.collectionId)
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
            cancelDownloadsOutsideWindow(
                collectionId: nextWindow.collectionId,
                allowedKeys: nextWindow.allowedKeys
            )
        }
        pruneForegroundTracking(allowedKeys: nextWindow.allowedKeys)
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
        cancelScheduledWindowWork()
        pendingWindowDecodeVariantsByMediaKey.removeAll(keepingCapacity: false)
        reconcileImageDecodeRequirements()
        foregroundKey = nil
        foregroundWorkKeys.removeAll()
        updateOngoingDownloadPriorities()
        startDownloadsIfNeeded()
    }

    private func scheduleWindowWork(_ plan: WindowWorkPlan) {
#if os(iOS)
        isPrefetchPaused = false
#endif
        windowWorkTask?.cancel()
        pendingWindowDecodeVariantsByMediaKey = Dictionary(
            grouping: plan.decodedRequests,
            by: { cacheKey(for: $0.descriptor) }
        ).mapValues { Set($0.map { $0.variant.normalized }) }
        settleCachedPendingWindowDecodeVariants()
        reconcileImageDecodeRequirements()
        windowWorkGeneration &+= 1
        let generation = windowWorkGeneration
        let locationsByKey = plan.locationsByKey
        windowWorkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot = await self.diskStore.availabilitySnapshot(
                for: Array(locationsByKey.values),
                windowForegroundKey: self.cacheKey(for: plan.foregroundDescriptor)
            )
#if DEBUG && os(iOS)
            if self.windowWorkGeneration == generation, let pause = self.beforeWindowAvailabilityCommitForTesting {
                self.beforeWindowAvailabilityCommitForTesting = nil
                await pause()
            }
#endif
            let unavailableKeys = snapshot.availability.checkedKeys
                .subtracting(snapshot.availability.availableKeys)
            let unavailableMediaURLs = Set(unavailableKeys.compactMap {
                locationsByKey[$0]?.mediaURL
            })
            guard !Task.isCancelled,
                  self.windowWorkGeneration == generation else {
                await self.discardWindowAvailabilitySnapshot(
                    snapshot,
                    unavailableMediaURLs: unavailableMediaURLs
                )
                return
            }
            let didApply = self.diskStore.fileStateRevision.withCurrent(
                snapshot.mutationGeneration
            ) {
                self.windowWorkTask = nil
                self.applyWindowWork(
                    plan,
                    availability: snapshot.availability
                )
                self.diskStore.acknowledgeUnavailablePaths(
                    snapshot.unavailablePathClaims
                )
            }
            guard didApply else {
                await self.discardWindowAvailabilitySnapshot(
                    snapshot,
                    unavailableMediaURLs: unavailableMediaURLs
                )
                guard !Task.isCancelled,
                      self.windowWorkGeneration == generation else {
                    return
                }
                self.scheduleWindowWork(plan)
                return
            }
        }
    }

    private func discardWindowAvailabilitySnapshot(
        _ snapshot: DownloadableMediaDiskAvailabilitySnapshot,
        unavailableMediaURLs: Set<URL>
    ) async {
        let knownMediaURLs = Set(
            knownAvailableFileURLs.values.map(\.standardizedFileURL)
        )
        let knownUnavailableMediaURLs = unavailableMediaURLs.intersection(
            knownMediaURLs
        )
        let didApply = diskStore.fileStateRevision.withCurrent(
            snapshot.mutationGeneration
        ) {
            invalidateKnownAvailability(
                for: knownUnavailableMediaURLs
            )
            diskStore.acknowledgeUnavailablePaths(
                snapshot.unavailablePathClaims
            )
        }
        guard !didApply else { return }

        let knownUnavailablePaths = Set(
            knownUnavailableMediaURLs.map { layout.diskPath(for: $0) }
        )
        diskStore.acknowledgeUnavailablePaths(
            Set(snapshot.unavailablePathClaims.filter {
                !knownUnavailablePaths.contains($0.path)
            })
        )
        await applyRemovedMediaURLs(knownUnavailableMediaURLs)
    }

    private func cancelScheduledWindowWork() {
        windowWorkTask?.cancel()
        windowWorkTask = nil
        windowWorkGeneration &+= 1
    }

    private func allowsWindowDownload(forKey key: String) -> Bool {
        guard let failure = windowDownloadFailures[key] else { return true }
        return failure.canRetry(on: network?.connectionID)
    }

    private func recordWindowFailure(_ failure: WindowDownloadFailure, forKey key: String) {
        guard planner.hasActivePlayback, activeWindow?.allowedKeys.contains(key) == true else { return }
        windowDownloadFailures[key] = failure
    }

    private func applyWindowWork(_ plan: WindowWorkPlan, availability: WindowFileAvailability) {
        var discoveredAvailableFile = false
        for (key, location) in plan.locationsByKey {
            if availability.hasFile(forKey: key) == true {
                discoveredAvailableFile = discoveredAvailableFile
                    || knownAvailableFileURLs[key] == nil
                knownAvailableFileURLs[key] = location.mediaURL
            } else if availability.hasFile(forKey: key) == false {
                knownAvailableFileURLs.removeValue(forKey: key)
            }
        }
        if discoveredAvailableFile {
            availabilityPublisher.post(.becameAvailable)
        }
        let currentKey = cacheKey(for: plan.foregroundDescriptor)
        if allowsWindowDownload(forKey: currentKey) {
            prioritizeForegroundImageIfNeeded(
                plan.foregroundDescriptor,
                requiredDecodeVariant: plan.foregroundDecodeVariant,
                hasFile: availability.hasFile(forKey: currentKey)
            )
        }
        decodeCachedImagesIfNeeded(plan.decodedRequests, availability: availability)
        for descriptor in plan.downloadDescriptors {
            let key = cacheKey(for: descriptor)
            guard allowsWindowDownload(forKey: key) else { continue }
            enqueueDownloadIfNeeded(
                descriptor,
                isForegroundRequest: false,
                hasFile: availability.hasFile(forKey: key)
            )
        }
        downloads.reorder(
            preferredKeys: plan.downloadDescriptors.map(cacheKey(for:)),
            hasDemand: hasDemandCallbacksOrRetainedFile(forKey:)
        )
        startDownloadsIfNeeded(fileAvailability: availability)
    }

    func cancelAllDownloads() {
        cancelScheduledWindowWork()
        windowDownloadFailures.removeAll()
        pendingWindowDecodeVariantsByMediaKey.removeAll(keepingCapacity: false)
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
#if os(tvOS) || os(visionOS)
        eviction.cancelWindowEviction()
#endif
        cancelUnretainedDownloadsAndPendingWork()
        pendingCorruptFileRemovals.values.forEach { $0.cancel() }

        invalidateAllImageDecodes()
        foregroundKey = nil
        foregroundWorkKeys.removeAll()
        memoryCache.clear()
        planner.clear()
        eviction.setWindowPaths([])
        updateOngoingDownloadPriorities()
        startDownloadsIfNeeded()
    }

    func knownLocalFileURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> URL? {
        let key = cacheKey(for: descriptor)
        guard downloads.ongoing[key]?.isFinalizing != true,
              pendingCorruptFileRemovals[key] == nil else {
            return nil
        }
        guard let url = knownAvailableFileURLs[key] else { return nil }
        guard !diskStore.isMediaURLUnavailable(url) else { return nil }
        eviction.touch(descriptor)
        return url
    }

    func existingFileURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) async -> URL? {
        let key = cacheKey(for: descriptor)
        guard downloads.ongoing[key]?.isFinalizing != true,
              pendingCorruptFileRemovals[key] == nil else {
            return nil
        }
        let location = planner.location(for: descriptor)
        let availability = await currentFileAvailability(for: location)
        guard downloads.ongoing[key]?.isFinalizing != true,
              pendingCorruptFileRemovals[key] == nil,
              availability.hasFile(forKey: key) == true,
              !diskStore.isMediaURLUnavailable(location.mediaURL) else {
            return nil
        }
        eviction.touch(descriptor)
        return location.mediaURL
    }

    func image(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        priority: DownloadableMediaRequestPriority = .foreground,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) async -> DownloadableMediaImage? {
        await imageEntry(
            for: descriptor,
            priority: priority,
            variant: variant
        )?.image
    }

    func imageEntry(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        priority: DownloadableMediaRequestPriority = .foreground,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) async -> DownloadableMediaImageEntry? {
        if let entry = cachedDecodedImageEntry(
            for: descriptor,
            variant: variant
        ) {
            return entry
        }

        let request = DownloadableMediaAsyncRequest<DownloadableMediaImageEntry?>()
        return await withTaskCancellationHandler {
            let scheduling: ImageLoadScheduling = priority == .foreground
                ? .foreground
                : .preservingPrefetch
            let cancellation = beginImageRequest(
                for: descriptor,
                scheduling: scheduling,
                variant: variant,
                result: request
            )
            request.installCancellation(cancellation ?? {})
            return await request.wait()
        } onCancel: {
            request.cancel(returning: nil)
        }
    }

    func image(
        for token: GeneratedToken,
        priority: DownloadableMediaRequestPriority = .foreground,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) async -> DownloadableMediaImage? {
        await imageEntry(
            for: token,
            priority: priority,
            variant: variant
        )?.image
    }

    func imageEntry(
        for token: GeneratedToken,
        priority: DownloadableMediaRequestPriority = .foreground,
        variant: DownloadableMediaImageDecodeVariant = .full
    ) async -> DownloadableMediaImageEntry? {
        let context = CollectionCatalog.tokenContext(for: token)
        guard let descriptor = CollectionCatalog.downloadableMediaDescriptor(for: context) else {
            return nil
        }
        return await imageEntry(
            for: descriptor,
            priority: priority,
            variant: variant
        )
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

    private func beginImageRequest(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        scheduling: ImageLoadScheduling,
        variant: DownloadableMediaImageDecodeVariant,
        result: DownloadableMediaAsyncRequest<DownloadableMediaImageEntry?>
    ) -> (@MainActor @Sendable () -> Void)? {
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
#if os(tvOS) || os(visionOS)
        eviction.cancelRemovals(
            collectionId: descriptor.collectionId,
            fileNames: Set(fileNames(for: descriptor))
        )
#endif
        guard descriptor.isStaticImage else {
            result.finish(nil)
            return nil
        }

        let request = LoadRequest()
        let key = cacheKey(for: descriptor)
        let callback = ImageLoadRequest(
            request: request,
            descriptor: descriptor,
            variant: variant.normalized,
            result: result
        )
#if DEBUG && os(iOS)
        imageRequestCountForTesting += 1
#endif
        Self.signposter.emitEvent(
            "Image Request",
            id: .exclusive
        )
        let didBeginImageDemand = completions[key]?.isEmpty != false
        completions[key, default: [:]][request.id] = callback
        if didBeginImageDemand {
            eviction.retain(descriptor)
        }
        reconcileImageDecodeRequirement(forKey: key)
        reorderPendingImageDecodes()
#if os(tvOS) || os(visionOS)
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !request.isCancelled,
                  self.completions[key]?[request.id] != nil else {
                return
            }

            if let lookup = self.memoryCache.lookup(forKey: key, variant: variant) {
                guard self.removeCompletion(forKey: key, requestId: request.id) else {
                    return
                }
                self.updateQueuedImageDecodeAfterDemandChange(forKey: key)
                if lookup.recordsDiskAccess {
                    self.eviction.touch(descriptor)
                }
                self.complete([callback], with: lookup.entry)
                return
            }

            let location = self.planner.location(for: descriptor)
            let fileURL = location.mediaURL
            let availability = await self.currentFileAvailability(for: location)
            guard !request.isCancelled,
                  self.completions[key]?[request.id] != nil else {
                return
            }
            let hasFile = availability.hasFile(forKey: key) == true
            switch scheduling {
            case .foreground:
                self.prioritizeForegroundImageIfNeeded(
                    descriptor,
                    requiredDecodeVariant: variant,
                    hasFile: hasFile
                )
            case .preservingPrefetch:
                self.enqueueDownloadIfNeeded(
                    descriptor,
                    isForegroundRequest: true,
                    hasFile: hasFile
                )
            }
            if hasFile {
                self.eviction.touch(descriptor)
                if self.activeDecodesByKey[key] == nil {
                    self.startImageDecode(
                        at: fileURL,
                        descriptor: descriptor,
                        key: key,
                        variant: self.preferredImageDecodeVariant(forKey: key)
                            ?? variant,
                        origin: .cachedFile
                    )
                } else {
                    self.updateQueuedImageDecodeAfterDemandChange(forKey: key)
                }
                return
            }

            self.startDownloadsIfNeeded(fileAvailability: availability)
        }

        return { [weak self, request] in
            guard request.cancelIfNeeded() else { return }
            self?.cancelImageLoad(for: descriptor, requestId: request.id)
        }
    }

    private func beginFileRequest(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        result: DownloadableMediaAsyncRequest<URL?>
    ) -> (@MainActor @Sendable () -> Void)? {
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
#if os(tvOS) || os(visionOS)
        eviction.cancelRemovals(
            collectionId: descriptor.collectionId,
            fileNames: Set(fileNames(for: descriptor))
        )
#endif
        let request = LoadRequest()
        let key = cacheKey(for: descriptor)
        let callback = FileLoadRequest(
            request: request,
            descriptor: descriptor,
            result: result
        )
        let didBeginFileDemand = fileCompletions[key]?.isEmpty != false
        fileCompletions[key, default: [:]][request.id] = callback
        if didBeginFileDemand {
            eviction.retain(descriptor)
        }
#if os(tvOS) || os(visionOS)
        rescheduleFileEvictionIfNeeded(for: [descriptor])
#endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !request.isCancelled,
                  self.fileCompletions[key]?[request.id] != nil else {
                return
            }
            let location = self.planner.location(for: descriptor)
            let fileURL = location.mediaURL
            let availability = await self.currentFileAvailability(for: location)
            guard !request.isCancelled,
                  self.fileCompletions[key]?[request.id] != nil else {
                return
            }
            let hasFile = self.downloads.ongoing[key]?.isFinalizing != true
                && availability.hasFile(forKey: key) == true
            guard !hasFile else {
                _ = self.removeFileCompletion(forKey: key, requestId: request.id)
                self.eviction.touch(descriptor)
                self.completeFile([callback], with: fileURL)
                return
            }

            self.prioritizeForegroundImageIfNeeded(
                descriptor,
                requiredDecodeVariant: nil,
                hasFile: false
            )
            self.startDownloadsIfNeeded(fileAvailability: availability)
        }

        return { [weak self, request] in
            guard request.cancelIfNeeded() else { return }
            self?.cancelFileLoad(for: descriptor, requestId: request.id)
        }
    }

    private func cancelImageLoad(for descriptor: CollectionCatalogDownloadableMediaDescriptor, requestId: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.cancelLoad(
                for: descriptor,
                requestId: requestId,
                updatesImageDecodePriority: true
            ) { key, requestId in
                self.removeCompletion(forKey: key, requestId: requestId)
            }
        }
    }

    private func currentFileAvailability(
        for location: DownloadableMediaDiskLocation
    ) async -> WindowFileAvailability {
        while true {
            let snapshot = await diskStore.availabilitySnapshot(
                for: [location]
            )
            let didApply = diskStore.fileStateRevision.withCurrent(
                snapshot.mutationGeneration
            ) {
                if snapshot.availability.hasFile(forKey: location.key)
                    == true {
                    knownAvailableFileURLs[location.key] = location.mediaURL
                } else if snapshot.availability.hasFile(forKey: location.key)
                    == false {
                    knownAvailableFileURLs.removeValue(forKey: location.key)
                }
                diskStore.acknowledgeUnavailablePaths(
                    snapshot.unavailablePathClaims
                )
            }
            if didApply {
                return snapshot.availability
            }
        }
    }

    private func cancelFileLoad(for descriptor: CollectionCatalogDownloadableMediaDescriptor, requestId: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.cancelLoad(
                for: descriptor,
                requestId: requestId,
                updatesImageDecodePriority: false
            ) { key, requestId in
                self.removeFileCompletion(forKey: key, requestId: requestId)
            }
        }
    }

    private func cancelLoad(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        requestId: UUID,
        updatesImageDecodePriority: Bool,
        removeCallback: (String, UUID) -> Bool
    ) {
        let key = cacheKey(for: descriptor)
        guard removeCallback(key, requestId) else { return }
        let didEndFileDemand = cancelFileWorkIfNoLongerNeeded(for: descriptor, key: key)
        if updatesImageDecodePriority {
            updateQueuedImageDecodeAfterDemandChange(forKey: key)
        }
#if os(tvOS) || os(visionOS)
        if didEndFileDemand {
            rescheduleFileEvictionIfNeeded(for: [descriptor])
        }
#endif
        guard didEndFileDemand else { return }
        startDownloadsIfNeeded()
    }

    private func removeCompletion(forKey key: String, requestId: UUID) -> Bool {
        let descriptor = completions[key]?[requestId]?.descriptor
        let didEndDemand = completions[key]?.count == 1
        let removed = removeCallback(
            forKey: key,
            requestId: requestId,
            from: &completions
        )
        if removed {
            if didEndDemand, let descriptor {
                eviction.release(descriptor)
            }
        }
        return removed
    }

    private func detachImageCallbacks(
        forKey key: String,
        variant: DownloadableMediaImageDecodeVariant? = nil
    ) -> ImageLoadRequests {
        guard let storedCallbacks = completions[key] else { return [:] }
        let callbacks: ImageLoadRequests
        let didEndDemand: Bool
        if let variant {
            let normalizedVariant = variant.normalized
            callbacks = storedCallbacks.filter {
                normalizedVariant.satisfies($0.value.variant)
            }
            let remainingCallbacks = storedCallbacks.filter {
                !normalizedVariant.satisfies($0.value.variant)
            }
            if remainingCallbacks.isEmpty {
                completions.removeValue(forKey: key)
                didEndDemand = true
            } else {
                completions[key] = remainingCallbacks
                didEndDemand = false
            }
        } else {
            callbacks = storedCallbacks
            completions.removeValue(forKey: key)
            didEndDemand = true
        }
        guard !callbacks.isEmpty else { return [:] }
        if didEndDemand, let descriptor = callbacks.values.first?.descriptor {
            eviction.release(descriptor)
        }
        return callbacks
    }

    private func activeImageCallbacks(forKey key: String) -> ImageLoadRequests {
        (completions[key] ?? [:]).filter {
            !$0.value.request.isCancelled
        }
    }

    private func completeCachedImageCallbacksIfPossible(forKey key: String) {
        let callbacks = Array((completions[key] ?? [:]).values)
        var didCompleteCallback = false
        for callback in callbacks {
            guard let entry = cachedDecodedImageEntry(
                for: callback.descriptor,
                variant: callback.variant
            ), removeCompletion(
                forKey: key,
                requestId: callback.request.id
            ) else {
                continue
            }
            didCompleteCallback = true
            complete([callback], with: entry)
        }
        if didCompleteCallback {
            updateQueuedImageDecodeAfterDemandChange(forKey: key)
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
        let descriptor = fileCompletions[key]?[requestId]?.descriptor
        let didEndDemand = fileCompletions[key]?.count == 1
        let removed = removeCallback(
            forKey: key,
            requestId: requestId,
            from: &fileCompletions
        )
        if removed {
            if didEndDemand, let descriptor {
                eviction.release(descriptor)
            }
        }
        return removed
    }

    private func removeCallback<Callback>(
        forKey key: String,
        requestId: UUID,
        from callbacksByKey: inout [String: [UUID: Callback]]
    ) -> Bool {
        guard var callbacks = callbacksByKey[key],
              callbacks.removeValue(forKey: requestId) != nil else {
            return false
        }

        if callbacks.isEmpty {
            callbacksByKey.removeValue(forKey: key)
        } else {
            callbacksByKey[key] = callbacks
        }
        return true
    }

    private func makeFileRelease(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> @Sendable () -> Void {
        let key = cacheKey(for: descriptor)
        pendingCorruptFileRemovals[key]?.cancel()
        let collectionId = descriptor.collectionId
        let fileNameKeys = fileNames(for: descriptor).map {
            RetainedFileNameKey(collectionId: collectionId, fileName: $0)
        }
        let releaseToken = OneShotToken()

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
        updateOngoingDownloadPriorities()
        startDownloadsIfNeeded()

        return { [weak self, releaseToken] in
            guard releaseToken.take() else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.releaseRetainedFile(
                    for: descriptor,
                    key: key,
                    fileNameKeys: fileNameKeys
                )
                if !self.hasRetainedFile(forKey: key) {
                    await self.handleRetainedDecodeFailureIfNeeded(forKey: key)
                    self.cancelFileWorkIfNoLongerNeeded(for: descriptor, key: key)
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
                self.updateOngoingDownloadPriorities()
                self.startDownloadsIfNeeded()
            }
        }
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
        cachedEntry(for: descriptor, variant: variant)
    }

    func anyCachedDecodedImageEntry(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> DownloadableMediaImageEntry? {
        cachedEntry(for: descriptor, variant: nil)
    }

    private func cachedEntry(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant?
    ) -> DownloadableMediaImageEntry? {
        guard let lookup = memoryCache.lookup(
            forKey: cacheKey(for: descriptor),
            variant: variant
        ) else { return nil }
        if lookup.recordsDiskAccess {
            eviction.touch(descriptor)
        }
        return lookup.entry
    }

#if DEBUG && os(iOS)
    nonisolated static func orderedPendingImageDecodeKeysForTesting(
        pendingKeys: [String],
        imageDemandKeys: Set<String>,
        foregroundKey: String?,
        preferredKeys: [String]
    ) -> [String] {
        orderedPendingImageDecodeKeys(
            pendingKeys: pendingKeys,
            imageDemandKeys: imageDemandKeys,
            foregroundKey: foregroundKey,
            preferredKeys: preferredKeys
        )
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
        while windowWorkTask != nil {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    func hasPendingWindowDecodeVariantForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        variant: DownloadableMediaImageDecodeVariant
    ) -> Bool {
        pendingWindowDecodeVariantsByMediaKey[cacheKey(for: descriptor)]?
            .contains(variant.normalized) == true
    }

    func hasActiveImageDecodeForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Bool {
        let key = cacheKey(for: descriptor)
        return activeDecodesByKey[key] != nil
            || runningDecode?.key == key
            || pendingDecodeKeys.contains(key)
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
        return foregroundKey == key
            && foregroundWorkKeys.contains(key)
            && downloads.contains(key)
    }

    func hasForegroundWorkForTesting(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Bool {
        foregroundKey == cacheKey(for: descriptor)
            && foregroundWorkKeys.contains(cacheKey(for: descriptor))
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
        return completions[key]?.count ?? 0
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
            imageDecodeCountForTesting,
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
            !$0.request.isCancelled
        }.count ?? 0
    }

    func applyRemovedMediaURLsForTesting(
        _ removedMediaURLs: Set<URL>
    ) async {
        await applyRemovedMediaURLs(removedMediaURLs)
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
#endif

    var webViewHTMLDirectoryURL: URL {
        layout.webViewHTMLDirectoryURL
    }

    var webViewReadAccessURL: URL {
        layout.webViewReadAccessURL
    }

    private func makeFileRemovalToken() -> CancellableFileRemovalToken {
        CancellableFileRemovalToken()
    }

    func fileAvailabilityChange(
        _ notification: Notification,
        affects descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> Bool {
        availabilityPublisher.change(
            notification,
            affects: descriptor
        )
    }

    func fileAvailabilityChange(
        _ notification: Notification,
        affectsCollection collectionId: String
    ) -> Bool {
        availabilityPublisher.change(
            notification,
            affectsCollection: collectionId
        )
    }

    func fileAvailabilityTokenIndex(
        _ notification: Notification,
        inCollection collectionId: String
    ) -> Int? {
        availabilityPublisher.tokenIndex(
            notification,
            inCollection: collectionId
        )
    }

#if os(iOS)
    private func handleMemoryWarning() {
        let foregroundDescriptor = planner.foreground?
            .currentDescriptor
        let preservedForegroundKey = foregroundDescriptor.map(cacheKey(for:))
        cancelScheduledWindowWork()
        pendingWindowDecodeVariantsByMediaKey.removeAll(keepingCapacity: false)
        isPrefetchPaused = true
        memoryCache.clear()
        reconcileImageDecodeRequirements()
        cancelPrefetchDownloadsAndPendingWork(
            preservingForegroundKey: preservedForegroundKey
        )
        guard let foregroundDescriptor, let preservedForegroundKey,
              allowsWindowDownload(forKey: preservedForegroundKey) else {
            foregroundKey = nil
            foregroundWorkKeys.removeAll()
            return
        }
        prioritizeForegroundImageIfNeeded(
            foregroundDescriptor,
            requiredDecodeVariant: nil
        )
        startDownloadsIfNeeded()
    }

#endif

    private func updateQueuedImageDecodeAfterDemandChange(forKey key: String) {
        reconcileImageDecodeRequirement(forKey: key)
        reorderPendingImageDecodes()
    }

    private func invalidateAllImageDecodes() {
        for decode in activeDecodesByKey.values {
            decode.generation.invalidate()
            eviction.release(decode.descriptor)
        }
        activeDecodesByKey.removeAll()
        pendingDecodeKeys.removeAll()
    }

    private func applyRemovedMediaURLs(
        _ removedMediaURLs: Set<URL>
    ) async {
        let mediaURLs = Set(removedMediaURLs.map(\.standardizedFileURL))
        guard !mediaURLs.isEmpty else { return }
        while true {
            let snapshot = await diskStore.availabilitySnapshot(
                forMediaURLs: mediaURLs
            )
            let unavailableMediaURLs = snapshot.checkedURLs.subtracting(
                snapshot.availableURLs
            )
            let didApply = diskStore.fileStateRevision.withCurrent(
                snapshot.mutationGeneration
            ) {
                invalidateKnownAvailability(for: unavailableMediaURLs)
                diskStore.acknowledgeUnavailablePaths(
                    snapshot.unavailablePathClaims
                )
            }
            if didApply {
                return
            }
        }
    }

    private func invalidateKnownAvailability(for standardizedURLs: Set<URL>) {
        guard !standardizedURLs.isEmpty else { return }
        knownAvailableFileURLs = knownAvailableFileURLs.filter {
            !standardizedURLs.contains($0.value.standardizedFileURL)
        }
        for mediaURL in standardizedURLs {
            availabilityPublisher.post(.becameUnavailable, scope: .file(mediaURL))
        }
    }

    private func enqueueDownloadIfNeeded(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        isForegroundRequest: Bool,
        hasFile knownFileAvailability: Bool? = nil
    ) {
        let key = cacheKey(for: descriptor)
        if isForegroundRequest, downloads.ongoing[key] != nil {
            downloads.updatePriority(downloadTaskPriority(forKey: key), for: key, newDemand: true)
        }
        downloads.enqueue(
            descriptor, key: key, foreground: isForegroundRequest,
            hasFile: knownFileAvailability ?? (knownAvailableFileURLs[key] != nil)
        )
    }

    private func startDownloadsIfNeeded(fileAvailability: WindowFileAvailability? = nil) {
        downloads.startIfNeeded(
            connectionID: network?.connectionID,
            eligibility: { key, descriptor in
                let hasDemand = hasDemandCallbacksOrRetainedFile(forKey: key)
                guard hasDemand || isDescriptorInActiveWindow(descriptor) else { return .discard }
                if !foregroundWorkKeys.isEmpty && !isForegroundKey(key) && !hasDemand { return .wait }
                let available = fileAvailability?.hasFile(forKey: key) ?? (knownAvailableFileURLs[key] != nil)
                return available ? .discard : .start
            },
            priority: downloadTaskPriority(forKey:)
        ) { [weak self] descriptor, id, result, seconds in
            await self?.finishDownload(
                descriptor: descriptor, downloadId: id, result: result, seconds: seconds
            )
        }
    }

    private func finishDownload(
        descriptor: CollectionCatalogDownloadableMediaDescriptor,
        downloadId: UUID,
        result: DownloadableMediaDownloadResult,
        seconds: TimeInterval
    ) async {
        let key = cacheKey(for: descriptor)
        guard let download = downloads.ongoing[key],
              download.id == downloadId,
              !download.isCancelling else {
            if case let .success(stagedURL, _) = result {
                await diskStore.discardStagedFile(at: stagedURL)
            }
            return
        }

        guard case let .success(stagedURL, sourceURL) = result else {
            let failure: WindowDownloadFailure = if case .failure(.transport) = result {
                .transport(connectionID: download.connectionID)
            } else {
                .terminal
            }
            let hasDemand = hasDemandCallbacksOrRetainedFile(forKey: key)
            if failure.canRetry(on: network?.connectionID),
               hasDemand || isDescriptorInActiveWindow(descriptor) {
                downloads.requeue(key, foreground: hasDemand || isForegroundKey(key))
                startDownloadsIfNeeded()
                return
            }
            finishFailedDownload(forKey: key, downloadId: downloadId, failure: failure)
            return
        }

#if !os(iOS)
        guard isDescriptorInActiveWindow(descriptor)
                || hasDemandCallbacksOrRetainedFile(forKey: key) else {
            guard removeDownloadState(forKey: key, downloadId: downloadId) != nil else { return }
            markForegroundWorkFinished(forKey: key)
            await diskStore.discardStagedFile(at: stagedURL)
            startDownloadsIfNeeded()
            return
        }
#endif

        let location = planner.location(for: descriptor)
        downloads.markFinalizing(key)
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
        let finalization = await diskStore.finalizeDownload(
            at: stagedURL,
            location: location,
            sourceURL: sourceURL
        )
        if finalization.succeeded {
            network?.recordTransfer(bytes: finalization.cacheBytes, seconds: seconds)
        }
        await applyDownloadFinalization(finalization, at: location, downloadId: downloadId)
    }

    private func applyDownloadFinalization(
        _ finalization: DownloadableMediaDiskFinalization,
        at location: DownloadableMediaDiskLocation,
        downloadId: UUID
    ) async {
        let key = location.key
        let finalizationIsCurrent = diskStore
            .isMutationGenerationCurrent(finalization.mutationGeneration)
        let finalizedFileIsAvailable: Bool
        if finalizationIsCurrent {
            finalizedFileIsAvailable = finalization.succeeded
        } else {
            finalizedFileIsAvailable = await currentFileAvailability(
                for: location
            ).hasFile(forKey: key) == true
        }
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
        guard finalizedFileIsAvailable else {
            if finalization.didRemoveExistingItem {
                await applyRemovedMediaURLs([location.mediaURL])
            } else {
                _ = await currentFileAvailability(for: location)
            }
#if os(iOS) || os(macOS)
            eviction.schedulePrune(protecting: location.descriptor)
#endif
            finishFailedDownload(forKey: key, downloadId: downloadId)
            return
        }

#if DEBUG && os(iOS)
        await runBeforeDownloadFinalizationCommitForTestingIfNeeded()
#endif

#if os(iOS) || os(macOS)
        defer {
            if finalization.didRemoveExistingItem || !finalizationIsCurrent {
                eviction.schedulePrune(protecting: location.descriptor)
            } else {
                eviction.schedulePrune(
                    protecting: location.descriptor,
                    addedBytes: finalization.cacheBytes
                )
            }
        }
#endif
        let didApplyFinalization = diskStore.fileStateRevision.withCurrent(
            finalization.mutationGeneration
        ) {
            knownAvailableFileURLs[key] = location.mediaURL
        }
        if !didApplyFinalization {
            let availability = await currentFileAvailability(for: location)
            guard availability.hasFile(forKey: key) == true else {
                finishFailedDownload(forKey: key, downloadId: downloadId)
                return
            }
        }
        publishDownloadedFile(at: location, downloadId: downloadId)
    }

    private func publishDownloadedFile(
        at location: DownloadableMediaDiskLocation,
        downloadId: UUID
    ) {
        let key = location.key
#if os(tvOS) || os(visionOS)
        let descriptor = location.descriptor
        let isInActiveFileWindow = activeWindow?.collectionId == descriptor.collectionId
            && Set(fileNames(for: descriptor)).isSubset(of: activeWindow?.fileNames ?? [])
        guard isInActiveFileWindow || hasDemandCallbacksOrRetainedFile(forKey: key) else {
            knownAvailableFileURLs.removeValue(forKey: key)
            guard removeDownloadState(
                forKey: key,
                downloadId: downloadId
            ) != nil else { return }
            eviction.removeFinalizedFile(descriptor)
            finishForegroundWork(forKey: key)
            return
        }
#endif

        guard removeOngoingDownloadState(
            forKey: key,
            downloadId: downloadId
        ) else { return }
        windowDownloadFailures.removeValue(forKey: key)
        let fileCallbacks = detachFileCallbacks(forKey: key)
        availabilityPublisher.post(.becameAvailable, scope: .file(location.mediaURL))
        completeFile(fileCallbacks, with: location.mediaURL)
        decodeDownloadedImageIfNeeded(at: location)
    }

    private func decodeDownloadedImageIfNeeded(at location: DownloadableMediaDiskLocation) {
        let key = location.key
        let descriptor = location.descriptor
        guard descriptor.isStaticImage else {
            let callbacks = detachImageCallbacks(forKey: key)
            finishForegroundWork(forKey: key, callbacks: callbacks)
            return
        }

        let shouldDecodeForPrefetch = shouldKeepDecodedImage(descriptor, key: key)
        guard completions[key]?.isEmpty == false || shouldDecodeForPrefetch else {
            finishForegroundWork(forKey: key)
            return
        }

        completeCachedImageCallbacksIfPossible(forKey: key)
        guard let decodeVariant = preferredImageDecodeVariant(forKey: key) else {
            finishForegroundWork(forKey: key)
            return
        }

        startImageDecode(
            at: location.mediaURL,
            descriptor: descriptor,
            key: key,
            variant: decodeVariant,
            origin: .freshDownload,
            replacingExisting: true
        )
        startDownloadsIfNeeded()
    }

    private func finishFailedDownload(
        forKey key: String,
        downloadId: UUID,
        failure: WindowDownloadFailure = .terminal
    ) {
        guard let (callbacks, fileCallbacks) = removeDownloadState(
            forKey: key,
            downloadId: downloadId
        ) else { return }
        recordWindowFailure(failure, forKey: key)
        completeFile(fileCallbacks, with: nil)
        finishForegroundWork(forKey: key, callbacks: callbacks)
    }

    private func removeDownloadState(
        forKey key: String,
        downloadId: UUID
    ) -> (ImageLoadRequests, FileLoadRequests)? {
        guard removeOngoingDownloadState(
            forKey: key,
            downloadId: downloadId
        ) else { return nil }
        return (
            detachImageCallbacks(forKey: key),
            detachFileCallbacks(forKey: key)
        )
    }

    private func removeOngoingDownloadState(
        forKey key: String,
        downloadId: UUID
    ) -> Bool {
        downloads.finish(key: key, id: downloadId)
    }

    private func startImageDecode(
        at fileURL: URL,
        descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String,
        variant: DownloadableMediaImageDecodeVariant = .full,
        origin: ImageDecodeOrigin,
        replacingExisting: Bool = false,
        startsDrain: Bool = true
    ) {
        var replacesActiveDecode = false
        if let activeDecode = activeDecodesByKey[key] {
            guard replacingExisting,
                  activeDecode.origin != .freshDownload else {
                reorderPendingImageDecodes()
                return
            }
            activeDecode.generation.invalidate()
            activeDecodesByKey.removeValue(forKey: key)
            pendingDecodeKeys.removeAll { $0 == key }
            replacesActiveDecode = true
        }
#if os(iOS) || os(macOS)
        diskStore.cancelPrune()
#endif
        let generation = ImageDecodeGeneration()
        activeDecodesByKey[key] = ActiveDecode(
            descriptor: descriptor,
            fileURL: fileURL,
            variant: variant.normalized,
            generation: generation,
            origin: origin
        )
        if !replacesActiveDecode {
            eviction.retain(descriptor)
        }
        pendingDecodeKeys.append(key)
        if startsDrain {
            reorderPendingImageDecodes()
            startNextImageDecodeIfNeeded()
        }
    }

    private func reorderPendingImageDecodes(preferredKeys: [String] = []) {
        guard !pendingDecodeKeys.isEmpty else { return }
        let foregroundDecodeKey = foregroundKey.flatMap { key in
            activeWindow?.decodedKeys.contains(key) == true ? key : nil
        }
        pendingDecodeKeys = Self.orderedPendingImageDecodeKeys(
            pendingKeys: pendingDecodeKeys,
            imageDemandKeys: Set(completions.keys),
            foregroundKey: foregroundDecodeKey,
            preferredKeys: preferredKeys
        )
    }

    private func reconcileImageDecodeRequirements() {
        Array(activeDecodesByKey.keys).forEach {
            reconcileImageDecodeRequirement(forKey: $0)
        }
    }

    private func reconcileImageDecodeRequirement(forKey key: String) {
        guard let activeDecode = activeDecodesByKey[key] else {
            return
        }
        let preferredVariant = preferredImageDecodeVariant(forKey: key)?
            .normalized
        guard preferredVariant != activeDecode.variant,
              activeDecode.generation.invalidateIfPending() else { return }

        guard let preferredVariant else {
            activeDecodesByKey.removeValue(forKey: key)
            pendingDecodeKeys.removeAll { $0 == key }
            eviction.release(activeDecode.descriptor)
            return
        }

        activeDecodesByKey[key] = ActiveDecode(
            descriptor: activeDecode.descriptor,
            fileURL: activeDecode.fileURL,
            variant: preferredVariant,
            generation: ImageDecodeGeneration(),
            origin: activeDecode.origin
        )
        if !pendingDecodeKeys.contains(key) {
            pendingDecodeKeys.append(key)
        }
    }

    nonisolated private static func orderedPendingImageDecodeKeys(
        pendingKeys: [String],
        imageDemandKeys: Set<String>,
        foregroundKey: String?,
        preferredKeys: [String]
    ) -> [String] {
        let pendingKeySet = Set(pendingKeys)
        var reorderedKeys = [String]()
        var usedKeys = Set<String>()

        func append(_ key: String) {
            guard pendingKeySet.contains(key),
                  usedKeys.insert(key).inserted else {
                return
            }
            reorderedKeys.append(key)
        }

        for key in pendingKeys where imageDemandKeys.contains(key) {
            append(key)
        }
        if let foregroundKey {
            append(foregroundKey)
        }
        preferredKeys.forEach(append)
        pendingKeys.forEach(append)
        return reorderedKeys
    }

    private func startNextImageDecodeIfNeeded() {
        guard runningDecode == nil else { return }
        while !pendingDecodeKeys.isEmpty {
            let key = pendingDecodeKeys.removeFirst()
            guard let activeDecode = activeDecodesByKey[key] else { continue }
            let generation = activeDecode.generation
            let signpostState = Self.signposter.beginInterval(
                "Decode",
                id: .exclusive
            )
#if DEBUG && os(iOS)
            imageDecodeCountForTesting += 1
#endif
            runningDecode = RunningDecode(
                key: key,
                generation: generation,
                signpostState: signpostState
            )
            Task(priority: .utility) { @MainActor [weak self] in
                guard let self else { return }
                let transfer: DownloadableMediaDecodedImageTransfer?
                let fallbackVariant: DownloadableMediaImageDecodeVariant
                if let variantDecoder = self.imageDecodeLane
                    as? any DownloadableMediaVariantImageDecoding {
                    fallbackVariant = activeDecode.variant
                    transfer = await variantDecoder.decode(
                        at: activeDecode.fileURL,
                        variant: activeDecode.variant,
                        generation: generation
                    )
                } else {
                    fallbackVariant = .full
                    transfer = await self.imageDecodeLane.decode(
                        at: activeDecode.fileURL,
                        generation: generation
                    )
                }
                guard let runningDecode = self.runningDecode,
                      runningDecode.key == key,
                      runningDecode.generation === generation else {
                    return
                }
                self.runningDecode = nil
                Self.signposter.endInterval("Decode", runningDecode.signpostState)
                if let transfer {
                    await self.finishImageDecode(
                        transfer.image,
                        variant: transfer.variant ?? fallbackVariant,
                        key: key,
                        generation: generation
                    )
                }
                self.startNextImageDecodeIfNeeded()
            }
            return
        }
    }

    private func finishImageDecode(
        _ image: DownloadableMediaImage?,
        variant decodedVariant: DownloadableMediaImageDecodeVariant,
        key: String,
        generation: ImageDecodeGeneration
    ) async {
        guard let activeDecode = activeDecodesByKey[key],
              activeDecode.generation === generation else { return }
        activeDecodesByKey.removeValue(forKey: key)
        eviction.release(activeDecode.descriptor)
        if let image {
            let callbacks = detachImageCallbacks(
                forKey: key,
                variant: decodedVariant
            )
            let hasDemandCallbacks = callbacks.values.contains {
                !$0.request.isCancelled
            }
            var cachedVariant: DownloadableMediaImageDecodeVariant?
            if shouldCacheDecodedImage(
                activeDecode.descriptor,
                key: key,
                hasDemandCallbacks: hasDemandCallbacks
            ) {
                if cache(
                    image,
                    for: activeDecode.descriptor,
                    variant: decodedVariant
                ) {
                    cachedVariant = decodedVariant
                }
            }
            settlePendingWindowDecodeVariants(
                forKey: key,
                attemptedVariant: activeDecode.variant,
                cachedVariant: cachedVariant
            )
            finishForegroundWork(
                forKey: key,
                callbacks: callbacks,
                entry: DownloadableMediaImageEntry(
                    image: image,
                    variant: decodedVariant
                )
            )
            if let nextVariant = preferredImageDecodeVariant(forKey: key) {
                startImageDecode(
                    at: activeDecode.fileURL,
                    descriptor: activeDecode.descriptor,
                    key: key,
                    variant: nextVariant,
                    origin: .cachedFile,
                    startsDrain: false
                )
            }
            reorderPendingImageDecodes()
            return
        }

        if activeDecode.origin == .freshDownload {
            recordWindowFailure(.terminal, forKey: key)
        }
        let shouldRedownloadOnFailure = activeDecode.origin == .cachedFile
        if hasRetainedFile(forKey: key) {
            deferDecodeFailureForRetainedFile(
                activeDecode.descriptor,
                key: key,
                redownloadsWhenReleased: shouldRedownloadOnFailure
            )
#if DEBUG && os(iOS)
            await runAfterRetainedDecodeFailureForTestingIfNeeded()
#endif
            return
        }

        await removeCachedFileAfterDecodeFailure(
            for: activeDecode.descriptor,
            fileURL: activeDecode.fileURL
        )
        if hasRetainedFile(forKey: key) {
            deferDecodeFailureForRetainedFile(
                activeDecode.descriptor,
                key: key,
                redownloadsWhenReleased: shouldRedownloadOnFailure
            )
#if DEBUG && os(iOS)
            await runAfterCorruptFileRecoveryForTestingIfNeeded()
            await runAfterRetainedDecodeFailureForTestingIfNeeded()
#endif
            return
        }

        let currentCallbacks = activeImageCallbacks(forKey: key)
        guard shouldRedownloadOnFailure, !currentCallbacks.isEmpty else {
            let callbacks = detachImageCallbacks(forKey: key)
            finishForegroundWork(forKey: key, callbacks: callbacks)
#if DEBUG && os(iOS)
            await runAfterCorruptFileRecoveryForTestingIfNeeded()
#endif
            return
        }

        startForegroundDownload(for: activeDecode.descriptor, key: key)
        startDownloadsIfNeeded()
#if DEBUG && os(iOS)
        await runAfterCorruptFileRecoveryForTestingIfNeeded()
#endif
    }

    private func deferDecodeFailureForRetainedFile(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String,
        redownloadsWhenReleased: Bool
    ) {
        if retainedDecodeFailureDescriptors.updateValue(descriptor, forKey: key) == nil {
            eviction.retain(descriptor)
        }
        guard redownloadsWhenReleased,
              !activeImageCallbacks(forKey: key).isEmpty else {
            let callbacks = detachImageCallbacks(forKey: key)
            finishForegroundWork(forKey: key, callbacks: callbacks)
            return
        }
    }

#if DEBUG && os(iOS)
    private func runBeforeDownloadFinalizationCommitForTestingIfNeeded() async {
        guard let beforeDownloadFinalizationCommitForTesting else { return }
        self.beforeDownloadFinalizationCommitForTesting = nil
        await beforeDownloadFinalizationCommitForTesting()
    }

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

    private func pruneForegroundTracking(allowedKeys: Set<String>) {
        var retainedKeys = allowedKeys
        retainedKeys.formUnion(completions.keys)
        retainedKeys.formUnion(fileCompletions.keys)
        if let foregroundKey, !retainedKeys.contains(foregroundKey) {
            self.foregroundKey = nil
        }
        foregroundWorkKeys.formIntersection(retainedKeys)
        updateOngoingDownloadPriorities()
    }

    private func prioritizeForegroundImageIfNeeded(
        _ descriptor: CollectionCatalogDownloadableMediaDescriptor,
        requiredDecodeVariant: DownloadableMediaImageDecodeVariant?,
        hasFile knownFileAvailability: Bool? = nil
    ) {
        let key = cacheKey(for: descriptor)
        foregroundKey = key
        foregroundWorkKeys.formIntersection([key])
        reorderPendingImageDecodes()
        updateOngoingDownloadPriorities()

        let strongestRequiredVariant = strongestForegroundDecodeRequirement(
            forKey: key,
            including: requiredDecodeVariant
        )

        let hasFile = knownFileAvailability
            ?? (knownAvailableFileURLs[key] != nil)
        let isReady: Bool
        if descriptor.isStaticImage {
            if let strongestRequiredVariant {
                isReady = memoryCache.image(
                    forKey: key,
                    variant: strongestRequiredVariant
                ) != nil
            } else {
                isReady = hasFile
            }
        } else {
            isReady = hasFile
        }
        guard !isReady else {
            markForegroundWorkFinished(forKey: key)
            return
        }

        if hasFile {
            markForegroundWorkStarted(forKey: key)
        } else {
            startForegroundDownload(for: descriptor, key: key)
        }
    }

    private func isForegroundKey(_ key: String) -> Bool {
        foregroundKey == key
    }

    private func hasDemandCallbacks(forKey key: String) -> Bool {
        completions[key]?.isEmpty == false || fileCompletions[key]?.isEmpty == false
    }

    private func strongestForegroundDecodeRequirement(
        forKey key: String,
        including proposedVariant: DownloadableMediaImageDecodeVariant? = nil
    ) -> DownloadableMediaImageDecodeVariant? {
        guard foregroundKey == key else { return nil }
        var variants = Set(activeImageCallbacks(forKey: key).values.map {
            $0.variant.normalized
        })
        if let proposedVariant {
            variants.insert(proposedVariant.normalized)
        }
        if let windowVariant = activeForegroundWindowDecodeRequirement(
            forKey: key
        ) {
            variants.insert(windowVariant)
        }
        return orderedDecodeVariants(variants).first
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

    private func preferredImageDecodeVariant(
        forKey key: String
    ) -> DownloadableMediaImageDecodeVariant? {
        settleCachedPendingWindowDecodeVariants(forKey: key)
        return nextDesiredDecodeVariant(forKey: key)
    }

    private func nextDesiredDecodeVariant(
        forKey key: String
    ) -> DownloadableMediaImageDecodeVariant? {
        let callbackVariants = Set(activeImageCallbacks(forKey: key).values.map {
            $0.variant.normalized
        })
        if let callbackVariant = orderedDecodeVariants(callbackVariants).first(where: {
            memoryCache.image(forKey: key, variant: $0) == nil
        }) {
            return callbackVariant
        }

        return orderedDecodeVariants(
            pendingWindowDecodeVariantsByMediaKey[key] ?? []
        ).first
    }

    private func settleCachedPendingWindowDecodeVariants() {
        for key in Array(pendingWindowDecodeVariantsByMediaKey.keys) {
            settleCachedPendingWindowDecodeVariants(forKey: key)
        }
    }

    private func settleCachedPendingWindowDecodeVariants(forKey key: String) {
        guard let pendingVariants = pendingWindowDecodeVariantsByMediaKey[key]
        else { return }
        let remainingVariants = pendingVariants.filter {
            memoryCache.image(forKey: key, variant: $0) == nil
        }
        updatePendingWindowDecodeVariants(remainingVariants, forKey: key)
    }

    private func settlePendingWindowDecodeVariants(
        forKey key: String,
        attemptedVariant: DownloadableMediaImageDecodeVariant,
        cachedVariant: DownloadableMediaImageDecodeVariant?
    ) {
        guard var pendingVariants = pendingWindowDecodeVariantsByMediaKey[key]
        else { return }
        pendingVariants.remove(attemptedVariant.normalized)
        if let cachedVariant {
            pendingVariants = pendingVariants.filter {
                !cachedVariant.normalized.satisfies($0)
            }
        }
        updatePendingWindowDecodeVariants(pendingVariants, forKey: key)
    }

    private func updatePendingWindowDecodeVariants(
        _ variants: Set<DownloadableMediaImageDecodeVariant>,
        forKey key: String
    ) {
        if variants.isEmpty {
            pendingWindowDecodeVariantsByMediaKey.removeValue(forKey: key)
        } else {
            pendingWindowDecodeVariantsByMediaKey[key] = variants
        }
    }

    private func orderedDecodeVariants(
        _ variants: Set<DownloadableMediaImageDecodeVariant>
    ) -> [DownloadableMediaImageDecodeVariant] {
        variants.sorted { lhs, rhs in
            switch (lhs, rhs) {
            case (.full, .full): return false
            case (.full, _): return true
            case (_, .full): return false
            case let (.downsampled(left), .downsampled(right)):
                return left > right
            }
        }
    }

    private func hasRetainedFile(forKey key: String) -> Bool {
        (retainedFileKeys[key] ?? 0) > 0
    }

    private func hasDemandCallbacksOrRetainedFile(forKey key: String) -> Bool {
        hasDemandCallbacks(forKey: key) || hasRetainedFile(forKey: key)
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

        downloads.ongoing.values.forEach { protect($0.descriptor) }
        completions.values.forEach { callbacks in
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
        await removeCachedFileAfterDecodeFailure(
            for: descriptor,
            fileURL: fileURL(for: descriptor)
        )
        if hasRetainedFile(forKey: key) {
            if retainedDecodeFailureDescriptors.updateValue(descriptor, forKey: key) == nil {
                eviction.retain(descriptor)
            }
            return
        }

        if completions[key]?.isEmpty == false {
            startForegroundDownload(for: descriptor, key: key)
        } else {
            finishForegroundWork(forKey: key)
        }
    }

    private func removeCachedFileAfterDecodeFailure(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        fileURL: URL
    ) async {
        let location = planner.location(for: descriptor)
        let token = makeFileRemovalToken()
        pendingCorruptFileRemovals[location.key]?.cancel()
        pendingCorruptFileRemovals[location.key] = token
#if DEBUG && os(iOS)
        if let beforeCorruptFileRemovalForTesting {
            self.beforeCorruptFileRemovalForTesting = nil
            await beforeCorruptFileRemovalForTesting()
        }
#endif
        let removal = await diskStore.removeCorruptFile(
            at: location,
            token: token
        )
        if pendingCorruptFileRemovals[location.key] === token {
            pendingCorruptFileRemovals.removeValue(forKey: location.key)
        }
        guard removal.mediaURLIsUnavailable else { return }
        await applyRemovedMediaURLs([fileURL])
#if os(iOS) || os(macOS)
        if removal.didRemoveItem {
            await eviction.pruner.invalidateEstimatedState()
        }
#endif
    }

    private func decrementRetainedCount<Key: Hashable>(for value: Key, in counts: inout [Key: Int]) {
        guard let count = counts[value] else { return }
        if count <= 1 {
            counts.removeValue(forKey: value)
        } else {
            counts[value] = count - 1
        }
    }

    private func downloadTaskPriority(forKey key: String) -> Float {
        if isForegroundKey(key) || hasDemandCallbacksOrRetainedFile(forKey: key) {
            return 1
        }

        return foregroundWorkKeys.isEmpty ? 0.5 : 0
    }

    private func updateOngoingDownloadPriorities() {
        for key in downloads.ongoing.keys {
            downloads.updatePriority(downloadTaskPriority(forKey: key), for: key)
        }
    }

    private func markForegroundWorkFinished(forKey key: String) {
        guard foregroundWorkKeys.remove(key) != nil else { return }
        updateOngoingDownloadPriorities()
    }

    private func markForegroundWorkStarted(forKey key: String) {
        foregroundWorkKeys.insert(key)
        updateOngoingDownloadPriorities()
    }

    private func startForegroundDownload(for descriptor: CollectionCatalogDownloadableMediaDescriptor, key: String) {
        markForegroundWorkStarted(forKey: key)
        if downloads.ongoing[key] == nil {
            cancelOngoingPrefetchDownloadsForForeground()
        }
        enqueueDownloadIfNeeded(descriptor, isForegroundRequest: true, hasFile: false)
    }

    private func finishForegroundWork(
        forKey key: String,
        callbacks: ImageLoadRequests = [:],
        entry: DownloadableMediaImageEntry? = nil
    ) {
        let completedRequiredVariant = entry.map { entry in
            guard let requiredVariant = strongestForegroundDecodeRequirement(
                forKey: key
            ) else {
                return true
            }
            return entry.variant.satisfies(requiredVariant)
        } ?? true
        if completedRequiredVariant {
            markForegroundWorkFinished(forKey: key)
        }
        complete(callbacks, with: entry)
        startDownloadsIfNeeded()
    }

    private func cancelOngoingPrefetchDownloadsForForeground() {
        let keysToCancel = downloads.ongoing.keys.filter { key in
            !isForegroundKey(key) && !hasDemandCallbacksOrRetainedFile(forKey: key)
        }

        for key in keysToCancel {
            cancelOngoingPrefetchDownloadForForeground(forKey: key)
        }
    }

    private func cancelOngoingPrefetchDownloadForForeground(forKey key: String) {
        guard !isForegroundKey(key),
              !hasDemandCallbacksOrRetainedFile(forKey: key),
              let descriptor = downloads.ongoing[key]?.descriptor else {
            return
        }

        cancelDownload(forKey: key)
        guard isDescriptorInActiveWindow(descriptor) else { return }
        enqueueDownloadIfNeeded(descriptor, isForegroundRequest: false)
    }

    private func decodeCachedImagesIfNeeded(
        _ requests: [DecodedImageRequest],
        availability: WindowFileAvailability? = nil
    ) {
        for request in requests {
            let descriptor = request.descriptor
            let key = cacheKey(for: descriptor)
            settleCachedPendingWindowDecodeVariants(forKey: key)
            guard activeWindow?.decodedKeys.contains(key) == true,
                  pendingWindowDecodeVariantsByMediaKey[key]?
                    .contains(request.variant.normalized) == true else {
                continue
            }

            let fileURL = fileURL(for: descriptor)
            let hasFile = availability?.hasFile(forKey: key)
                ?? (knownAvailableFileURLs[key] != nil)
            guard hasFile else {
                continue
            }

            if activeDecodesByKey[key] == nil {
                startImageDecode(
                    at: fileURL,
                    descriptor: descriptor,
                    key: key,
                    variant: preferredImageDecodeVariant(forKey: key)
                        ?? request.variant,
                    origin: .cachedFile,
                    startsDrain: false
                )
            } else {
                reconcileImageDecodeRequirement(forKey: key)
            }
        }
        reorderPendingImageDecodes(
            preferredKeys: requests.map { cacheKey(for: $0.descriptor) }
        )
        startNextImageDecodeIfNeeded()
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
        let activeCallbacks = callbacks.filter { !$0.request.isCancelled }
        guard !activeCallbacks.isEmpty else {
#if os(tvOS) || os(visionOS)
            rescheduleFileEvictionIfNeeded(for: callbacks.map(\.descriptor))
#endif
            return
        }
        Task { @MainActor [weak self] in
            activeCallbacks.forEach { callback in
                guard !callback.request.isCancelled else { return }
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
        let activeCallbacks = callbacks.filter { !$0.request.isCancelled }
        guard !activeCallbacks.isEmpty else {
#if os(tvOS) || os(visionOS)
            rescheduleFileEvictionIfNeeded(for: callbacks.map(\.descriptor))
#endif
            return
        }
        Task { @MainActor [weak self] in
            var didDeliverFile = false
            activeCallbacks.forEach { callback in
                guard !callback.request.isCancelled else { return }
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

    private func cancelDownloadsOutsideWindow(collectionId: String, allowedKeys: Set<String>) {
        cancelUnneededDownloads { key, descriptor in
            descriptor.collectionId == collectionId
                && !allowedKeys.contains(key)
        }
    }

    private func cancelDownloadsOutsideActiveCollection(collectionId: String) {
        cancelUnneededDownloads { _, descriptor in
            descriptor.collectionId != collectionId
        }
    }

    private func cancelUnneededDownloads(
        where matchesScope: (String, CollectionCatalogDownloadableMediaDescriptor) -> Bool
    ) {
        cancelPendingAndOngoingDownloads { key, descriptor in
            matchesScope(key, descriptor)
                && !hasDemandCallbacksOrRetainedFile(forKey: key)
        }
    }

    private func cancelDownload(forKey key: String) {
        guard let download = downloads.ongoing[key], !download.isCancelling else { return }
        complete(detachImageCallbacks(forKey: key), with: nil)
        completeFile(detachFileCallbacks(forKey: key), with: nil)
        downloads.cancel(key) { [weak self] descriptor in
            guard let self else { return }
            let hasDemand = self.hasDemandCallbacksOrRetainedFile(forKey: key)
            if hasDemand || self.isDescriptorInActiveWindow(descriptor) {
                self.enqueueDownloadIfNeeded(descriptor, isForegroundRequest: hasDemand, hasFile: false)
            }
            self.startDownloadsIfNeeded()
        }
    }

    @discardableResult
    private func cancelFileWorkIfNoLongerNeeded(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        key: String
    ) -> Bool {
        guard !hasDemandCallbacksOrRetainedFile(forKey: key) else { return false }

        if foregroundKey == key {
            foregroundKey = nil
        }
        markForegroundWorkFinished(forKey: key)

        if !isDescriptorInActiveWindow(descriptor) {
            downloads.removePending(key)
            cancelDownload(forKey: key)
        } else if !foregroundWorkKeys.isEmpty {
            cancelOngoingPrefetchDownloadForForeground(forKey: key)
        } else {
            updateOngoingDownloadPriorities()
        }
        return true
    }

    private func cancelUnretainedDownloadsAndPendingWork() {
        let retainedKeys = Set(retainedFileKeys.keys)

        cancelPendingAndOngoingDownloads { key, _ in !retainedKeys.contains(key) }

        for key in Array(completions.keys) {
            complete(detachImageCallbacks(forKey: key), with: nil)
        }
        for key in Array(fileCompletions.keys) where !retainedKeys.contains(key) {
            completeFile(detachFileCallbacks(forKey: key), with: nil)
        }
    }

    private func cancelPrefetchDownloadsAndPendingWork(
        preservingForegroundKey: String? = nil
    ) {
        cancelUnneededDownloads { key, _ in key != preservingForegroundKey }
    }

    private func cancelPendingAndOngoingDownloads(
        where shouldCancel: (String, CollectionCatalogDownloadableMediaDescriptor) -> Bool
    ) {
        downloads.removePending(where: shouldCancel)
        let keysToCancel = downloads.ongoing.compactMap { key, download in
            shouldCancel(key, download.descriptor) ? key : nil
        }
        keysToCancel.forEach(cancelDownload)
    }

    private func clearActiveWindowState() {
        cancelScheduledWindowWork()
        windowDownloadFailures.removeAll()
        pendingWindowDecodeVariantsByMediaKey.removeAll(keepingCapacity: false)
#if os(tvOS) || os(visionOS)
        eviction.cancelWindowEviction()
#endif
        reconcileImageDecodeRequirements()
        foregroundKey = nil
        foregroundWorkKeys.removeAll()
        eviction.setWindowPaths([])
#if !os(iOS)
        memoryCache.clear()
#endif
        cancelPrefetchDownloadsAndPendingWork()
        updateOngoingDownloadPriorities()
        startDownloadsIfNeeded()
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
        availabilityPublisher.postDecodedImageAvailable(for: descriptor)
        return true
    }

    private func isDescriptorInActiveWindow(_ descriptor: CollectionCatalogDownloadableMediaDescriptor) -> Bool {
#if os(iOS)
        if isPrefetchPaused { return descriptor == planner.foreground?.currentDescriptor }
#endif
        guard let activeWindow,
              activeWindow.collectionId == descriptor.collectionId else {
            return false
        }
        return activeWindow.allowedKeys.contains(cacheKey(for: descriptor))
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
