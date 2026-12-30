import Foundation
import PlayerMedia
import os

@MainActor
final class DownloadableMediaEviction {
    typealias Descriptor = PlayerMediaDescriptor
    private let store: DownloadableMediaDiskStore
    private let planner: DownloadableMediaWindowPlanner
    var didRemove: @MainActor (Set<URL>) async -> Void = { _ in }

    init(
        store: DownloadableMediaDiskStore,
        planner: DownloadableMediaWindowPlanner
    ) {
        self.store = store
        self.planner = planner
#if os(iOS) || os(macOS)
        pruner = DownloadableMediaDiskPruner(layout: store.layout, store: store)
#endif
    }

#if os(iOS) || os(macOS)
    let pruner: DownloadableMediaDiskPruner
    private let signposter = OSSignposter(subsystem: "org.lil.nft-player", category: "media-cache")
    private var revision: UInt64 = 0
    private var windowPaths = Set<String>()
#if DEBUG && (os(iOS) || os(macOS))
    private(set) var windowUpdates = 0
    private(set) var deltas = 0
    private(set) var pathAdjustments = 0
#endif

    func schedulePrune(protecting descriptor: Descriptor? = nil, addedBytes: Int64? = nil) {
        let paths = descriptor.map { Set(planner.paths(for: $0)) } ?? []
        Task { [pruner, didRemove] in
            let result: DownloadableMediaDiskPruneResult
            if let addedBytes {
                result = await pruner.recordWrite(cacheBytes: addedBytes, protecting: paths)
            } else {
                result = await pruner.prune(protecting: paths, reason: descriptor == nil ? .routine : .afterWrite)
            }
            await didRemove(result.removedMediaURLs)
        }
    }

    func setWindowPaths(_ paths: Set<String>) {
        guard paths != windowPaths else { return }
#if DEBUG && (os(iOS) || os(macOS))
        windowUpdates += 1
#endif
        apply(adding: paths.subtracting(windowPaths), removing: windowPaths.subtracting(paths))
        windowPaths = paths
    }

    func retain(_ descriptor: Descriptor) {
        apply(adding: Set(planner.paths(for: descriptor)), removing: [])
    }

    func release(_ descriptor: Descriptor) {
        apply(adding: [], removing: Set(planner.paths(for: descriptor)))
    }

    private func apply(adding added: Set<String>, removing removed: Set<String>) {
        guard !added.isEmpty || !removed.isEmpty else { return }
        revision &+= 1
        store.applyProtectedPathDelta(adding: added, removing: removed, revision: revision)
#if DEBUG && (os(iOS) || os(macOS))
        deltas += 1
        pathAdjustments += added.count + removed.count
#endif
        signposter.emitEvent("Protection Delta", id: .exclusive)
    }

    func touch(_ descriptor: Descriptor) {
        let location = planner.location(for: descriptor)
        Task { await store.touch(location) }
    }
#else
    private struct PendingRemoval {
        let collectionId: String
        let fileNames: Set<String>
        let token: DownloadableMediaFileRemovalToken
    }

    private var windowTask: Task<Void, Never>?
    private var windowToken: DownloadableMediaFileRemovalToken?
    private var pending = [UUID: PendingRemoval]()

    func setWindowPaths(_: Set<String>) {}
    func retain(_: Descriptor) {}
    func release(_: Descriptor) {}
    func touch(_: Descriptor) {}

    func removeFinalizedFile(_ descriptor: Descriptor, generation: UInt64) {
        let id = UUID()
        let token = DownloadableMediaFileRemovalToken()
        pending[id] = PendingRemoval(
            collectionId: descriptor.collectionId,
            fileNames: Set(planner.fileNames(for: descriptor)),
            token: token
        )
        let location = planner.location(for: descriptor)
        Task {
            let removal = await store.removePair(at: location, ifGeneration: generation, token: token)
            if removal?.mediaURLIsUnavailable == true { await didRemove([location.mediaURL]) }
            pending.removeValue(forKey: id)
        }
    }

    func cancelRemovals(collectionId: String, fileNames: Set<String>) {
        for removal in pending.values
        where store.layout.sharesDirectory(removal.collectionId, collectionId) && removal.fileNames.isSubset(of: fileNames) {
            removal.token.cancel()
        }
    }

    func evictOutsideWindow(collectionId: String, protectedFileNames: Set<String>) {
        cancelWindowEviction()
        let token = DownloadableMediaFileRemovalToken()
        windowToken = token
        windowTask = Task {
            let result = await store.evictFilesOutsideWindow(
                collectionId: collectionId, protectedFileNames: protectedFileNames, token: token
            )
            await didRemove(result.removedMediaURLs)
            guard windowToken === token else { return }
            windowTask = nil
            windowToken = nil
        }
    }

    func cancelWindowEviction() {
        windowToken?.cancel()
        windowToken = nil
        windowTask?.cancel()
        windowTask = nil
    }
#endif
}
