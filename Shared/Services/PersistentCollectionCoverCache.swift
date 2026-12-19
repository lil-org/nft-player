import Foundation
import ImageIO
import os

nonisolated extension Notification.Name {
    static let collectionCoverDidBecomeAvailable = Notification.Name("CollectionCoverDidBecomeAvailable")
}

actor PersistentCollectionCoverCache {
    nonisolated enum Priority: Int, Sendable {
        case visible
        case prefetch
        case background
    }

    nonisolated enum Failure: Error, Equatable {
        case invalidAssetName
        case httpStatus(Int)
        case invalidImage
        case unsafeCacheFile
    }

    typealias Transport = @Sendable (URL) async throws -> (data: Data, statusCode: Int)

    nonisolated static let shared = PersistentCollectionCoverCache()
    nonisolated static let baseURL = URL(string: "https://cdn.lil.org/player/covers/v1/")!

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return ArtworkAssetPolicy.makeSession(configuration: configuration)
    }()

    private struct Waiter {
        let priority: Priority
        let continuation: CheckedContinuation<Data, Error>
    }

    private struct Running {
        let id: UUID
        let priority: Priority
        let task: Task<Void, Never>
        let generation: UInt
        var preempted = false
    }

    private struct AttemptFailure: Error {
        let error: Error
        let generation: UInt
    }

    private struct Pending {
        var running: Running?
        var waiters: [UUID: Waiter] = [:]
        var preload = false

        var hasDemand: Bool { preload || !waiters.isEmpty }

        var priority: Priority {
            waiters.values.lazy.map(\.priority).min { $0.rawValue < $1.rawValue } ?? .background
        }
    }

    private nonisolated struct Loaded: Sendable {
        let data: Data
        let persisted: Bool
        let newlyPersisted: Bool
    }

    private let rootURL: URL?
    private let transport: Transport
    private nonisolated let recoveryGeneration = OSAllocatedUnfairLock(initialState: UInt(0))
    private var pending: [String: Pending] = [:]
    private var queue: [String] = []
    private var activeJobs = 0
    private var activeSpeculativeJobs = 0
    private var activeBackgroundJobs = 0
    private var preloadWindows: [UUID: [String]] = [:]
    private var persistedCovers: Set<String> = []
    private var failedPreloads: Set<String> = []

    init(rootURL: URL? = nil, transport: @escaping Transport = PersistentCollectionCoverCache.download) {
#if os(tvOS)
        let storageDirectory: FileManager.SearchPathDirectory = .cachesDirectory
#else
        let storageDirectory: FileManager.SearchPathDirectory = .applicationSupportDirectory
#endif
        self.rootURL = rootURL ?? FileManager.default.urls(for: storageDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CollectionCovers", isDirectory: true)
        self.transport = transport
    }

    func data(for assetName: String, priority: Priority = .visible) async throws -> Data {
        do {
            return try await dataForDisplay(for: assetName, priority: priority)
        } catch let failure as AttemptFailure {
            throw failure.error
        }
    }

    func dataForDisplay(for assetName: String, priority: Priority = .visible) async throws -> Data {
        try Task.checkCancellation()
        if pending[assetName]?.running == nil, let data = try await cachedData(for: assetName) {
            persistedCovers.insert(assetName)
            failedPreloads.remove(assetName)
            try Task.checkCancellation()
            return data
        }
        persistedCovers.remove(assetName)
        let waiterID = UUID()
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                do {
                    try Task.checkCancellation()
                    enqueue(assetName)
                    pending[assetName]?.waiters[waiterID] = Waiter(priority: priority, continuation: continuation)
                    schedule()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, assetName: assetName) }
        }
        try Task.checkCancellation()
        return data
    }

    func cachedData(for assetName: String) async throws -> Data? {
        try Self.validateAssetName(assetName)
        guard let rootURL else { return nil }
        return await Task.detached(priority: .utility) {
            try? Self.existing(Self.file(for: assetName, rootURL: rootURL))
        }.value
    }

    func setPreloadWindow(_ assetNames: [String], owner: UUID) {
        guard !Task.isCancelled else { return }
        let previous = preloadWindows[owner] ?? []
        preloadWindows[owner] = assetNames.isEmpty ? nil : assetNames
        let retained = Set(preloadWindows.values.joined())
        for name in previous where !retained.contains(name) {
            failedPreloads.remove(name)
            pending[name]?.preload = false
        }
        discardUnusedQueuedCovers()
        preload(assetNames: assetNames)
    }

    func retryPreloads(owner: UUID) {
        guard let names = preloadWindows[owner] else { return }
        preload(assetNames: names, retryFailures: true)
    }

    func preload(assetNames: [String], retryFailures: Bool = false) {
        for assetName in assetNames {
            guard !persistedCovers.contains(assetName),
                  retryFailures || !failedPreloads.contains(assetName),
                  (try? Self.validateAssetName(assetName)) != nil else { continue }
            enqueue(assetName)
            pending[assetName]?.preload = true
        }
        schedule()
    }

    nonisolated func requestRecovery() {
        recoveryGeneration.withLock { $0 &+= 1 }
    }

    nonisolated func shouldRetryAfterRecovery(_ error: Error) -> Bool {
        guard let failure = error as? AttemptFailure else { return false }
        return recoveryGeneration.withLock { $0 != failure.generation } && Self.isRetryable(failure.error)
    }

    private func enqueue(_ assetName: String) {
        guard pending[assetName] == nil else { return }
        pending[assetName] = Pending()
        queue.append(assetName)
    }

    private func nextJob() -> (index: Int, priority: Priority)? {
        var candidate: (index: Int, priority: Priority)?
        for (index, name) in queue.enumerated() {
            guard let priority = pending[name]?.priority else { continue }
            if priority == .visible { return (index, priority) }
            guard activeSpeculativeJobs < 2, priority != .background || activeBackgroundJobs == 0 else { continue }
            if let candidate, candidate.priority.rawValue <= priority.rawValue { continue }
            candidate = (index, priority)
        }
        return candidate
    }

    private func schedule() {
        while activeJobs < 4 {
            guard let (nextIndex, priority) = nextJob() else { return }
            let assetName = queue.remove(at: nextIndex)
            let runID = UUID()
            let generation = recoveryGeneration.withLock { $0 }
            activeJobs += 1
            if priority != .visible { activeSpeculativeJobs += 1 }
            if priority == .background { activeBackgroundJobs += 1 }
            let rootURL = rootURL
            let transport = transport
            let task = Task.detached(priority: priority == .visible ? .userInitiated : .utility) {
                let result: Result<Loaded, Error>
                do {
                    let loaded = try await Self.load(assetName, rootURL: rootURL, transport: transport)
                    if loaded.newlyPersisted {
                        await MainActor.run {
                            NotificationCenter.default.post(name: .collectionCoverDidBecomeAvailable, object: assetName)
                        }
                    }
                    result = .success(loaded)
                } catch {
                    result = .failure(error)
                }
                await self.finish(assetName, runID: runID, result: result)
            }
            pending[assetName]?.running = Running(id: runID, priority: priority, task: task, generation: generation)
        }
        guard queue.contains(where: { pending[$0]?.priority == .visible }),
              !pending.values.contains(where: { $0.running?.preempted == true }),
              let candidate = pending.first(where: { $0.value.running != nil && $0.value.priority != .visible }) else { return }
        pending[candidate.key]?.running?.preempted = true
        candidate.value.running?.task.cancel()
    }

    private func finish(_ assetName: String, runID: UUID, result: Result<Loaded, Error>) {
        guard var request = pending[assetName], let running = request.running, running.id == runID else { return }
        activeJobs -= 1
        if running.priority != .visible { activeSpeculativeJobs -= 1 }
        if running.priority == .background { activeBackgroundJobs -= 1 }
        let delivery = result.map(\.data).mapError { AttemptFailure(error: $0, generation: running.generation) as Error }
        if case .failure(let error) = delivery, request.hasDemand,
           running.preempted || shouldRetryAfterRecovery(error) {
            request.running = nil
            pending[assetName] = request
            queue.append(assetName)
        } else {
            pending.removeValue(forKey: assetName)
            if case let .success(loaded) = result, loaded.persisted {
                persistedCovers.insert(assetName)
                failedPreloads.remove(assetName)
            } else if request.preload {
                failedPreloads.insert(assetName)
            }
            for waiter in request.waiters.values { waiter.continuation.resume(with: delivery) }
        }
        schedule()
    }

    private func cancelWaiter(_ id: UUID, assetName: String) {
        pending[assetName]?.waiters.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
        discardUnusedQueuedCovers()
        schedule()
    }

    private func discardUnusedQueuedCovers() {
        queue.removeAll { name in
            guard pending[name]?.hasDemand != true else { return false }
            pending.removeValue(forKey: name)
            return true
        }
    }

    private nonisolated static func download(_ url: URL) async throws -> (data: Data, statusCode: Int) {
        try ArtworkAssetPolicy.validateRemoteURL(url)
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private nonisolated static func isRetryable(_ error: Error) -> Bool {
        guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return false }
        guard let failure = error as? Failure else { return true }
        if case .httpStatus(let status) = failure {
            return status == 408 || status == 429 || (500..<600).contains(status)
        }
        return false
    }

    private nonisolated static func validateAssetName(_ assetName: String) throws {
        guard !assetName.isEmpty, assetName != ".", assetName != "..",
              !assetName.contains("/"), !assetName.contains("\\") else { throw Failure.invalidAssetName }
    }

    private nonisolated static func validate(_ data: Data) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 1,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) != nil else {
            throw Failure.invalidImage
        }
    }

    private nonisolated static func file(for assetName: String, rootURL: URL) -> URL {
        rootURL.appendingPathComponent("v1", isDirectory: true).appendingPathComponent(assetName + ".jpg")
    }

    private nonisolated static func existing(_ file: URL) throws -> Data? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return nil }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.unsafeCacheFile }
        let data = try Data(contentsOf: file)
        do {
            try validate(data)
            return data
        } catch {
            return nil
        }
    }

    private nonisolated static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private nonisolated static func load(_ assetName: String, rootURL: URL?, transport: Transport) async throws -> Loaded {
        var destination = rootURL.map { file(for: assetName, rootURL: $0) }
        do {
            if let destination, let data = try existing(destination) {
                return Loaded(data: data, persisted: true, newlyPersisted: false)
            }
        } catch {
            destination = nil
        }
        let response = try await transport(baseURL.appendingPathComponent(assetName + ".jpg"))
        guard (200..<300).contains(response.statusCode) else { throw Failure.httpStatus(response.statusCode) }
        try validate(response.data)
        var persisted = false
        if let destination, let rootURL {
            do {
                let directory = destination.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try excludeFromBackup(rootURL)
                try excludeFromBackup(directory)
                try response.data.write(to: destination, options: .atomic)
                persisted = true
                try? excludeFromBackup(destination)
            } catch {}
        }
        return Loaded(data: response.data, persisted: persisted, newlyPersisted: persisted)
    }
}
