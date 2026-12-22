import Foundation
import CoreGraphics
import os
import PlayerCatalog

public nonisolated extension Notification.Name {
    static let collectionCoverDidBecomeAvailable = Notification.Name("CollectionCoverDidBecomeAvailable")
}

public actor PersistentCollectionCoverCache {
    public nonisolated enum Priority: Int, Sendable {
        case visible
        case prefetch
        case background
    }

    public nonisolated enum Failure: Error, Equatable {
        case invalidAssetName
        case httpStatus(Int)
        case invalidImage
        case unsafeCacheFile
    }

    public typealias Transport = @Sendable (URL) async throws -> (data: Data, statusCode: Int)

    public nonisolated static let shared = PersistentCollectionCoverCache()
    nonisolated static let baseURL = URL(string: "https://cdn.lil.org/player/covers/v1/")!

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return ArtworkAssetPolicy.makeSession(configuration: configuration)
    }()

    private typealias Display = (request: CollectionCoverRequest, priority: Priority)
    private typealias Cover = (data: Data, image: CGImage?)

    private struct DisplayLoad {
        var readers = 0
        var bytes: Data?
    }

    private struct DecodeJob {
        let data: Data
        var waiters = [UUID: (priority: Priority, continuation: CheckedContinuation<Cover?, Never>)]()
    }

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

    nonisolated let decoder: CollectionCoverDecoder
    private let rootURL: URL?
    private let transport: Transport
    private nonisolated let recoveryGeneration = OSAllocatedUnfairLock(initialState: UInt(0))
    private var diskReads: [URL: Task<Data?, Error>] = [:]
    private var displayLoads: [String: DisplayLoad] = [:]
    private var decodes: [CollectionCoverRequest: DecodeJob] = [:]
    private(set) var queuedDecodes = [CollectionCoverRequest]()
    private var activeDecodes = Set<Priority>()
    private var pending: [String: Pending] = [:]
    private var queue: [String] = []
    private var activeJobs = 0
    private var activeSpeculativeJobs = 0
    private var activeBackgroundJobs = 0
    private var preloadWindows: [UUID: [String]] = [:]
    private var persistedCovers: Set<String> = []
    private var failedPreloads: Set<String> = []

    public init(rootURL: URL? = nil, transport: Transport? = nil) {
        self.init(rootURL: rootURL, decoder: CollectionCoverDecoder(), transport: transport ?? Self.download)
    }

    init(rootURL: URL?, decoder: CollectionCoverDecoder, transport: @escaping Transport) {
        self.decoder = decoder
#if os(tvOS)
        let storageDirectory: FileManager.SearchPathDirectory = .cachesDirectory
#else
        let storageDirectory: FileManager.SearchPathDirectory = .applicationSupportDirectory
#endif
        self.rootURL = rootURL ?? FileManager.default.urls(for: storageDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CollectionCovers", isDirectory: true)
        self.transport = transport
    }

#if SWIFT_PACKAGE
    func pendingReaderCountForTesting(for assetName: String) -> Int? {
        pending[assetName]?.waiters.count
    }

    func decodeReaderCountForTesting(for request: CollectionCoverRequest) -> Int {
        decodes[request]?.waiters.count ?? 0
    }
#endif

    func data(for assetName: String, priority: Priority = .visible) async throws -> Data {
        do {
            return try await cover(for: assetName, priority: priority).data
        } catch let failure as AttemptFailure {
            throw failure.error
        }
    }

    public func imageForDisplay(for request: CollectionCoverRequest, priority: Priority) async throws -> CGImage? {
        try Task.checkCancellation()
        if let image = decoder.cachedImage(for: request) { return image }
        let name = request.assetName
        displayLoads[name, default: DisplayLoad()].readers += 1
        defer {
            displayLoads[name]?.readers -= 1
            if displayLoads[name]?.readers == 0 { displayLoads[name] = nil }
        }
        let cover = try await cover(for: name, priority: priority, request: request)
        if let image = cover.image { return image }
        let image = await decodeImage(for: request, data: cover.data, priority: priority)
        try Task.checkCancellation()
        return image
    }

    private func cover(
        for assetName: String,
        priority: Priority,
        request: CollectionCoverRequest? = nil
    ) async throws -> Cover {
        try Task.checkCancellation()
        let display = request.map { (request: $0, priority: priority) }
        if request != nil, let data = displayLoads[assetName]?.bytes { return (data, nil) }
        if pending[assetName]?.running == nil, let cached = try await cachedCover(for: assetName, display: display) {
            persistedCovers.insert(assetName)
            failedPreloads.remove(assetName)
            try Task.checkCancellation()
            return cached
        }
        try Task.checkCancellation()
        if request != nil, let data = displayLoads[assetName]?.bytes { return (data, nil) }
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
        return (data, nil)
    }

    func cachedData(for assetName: String) async throws -> Data? {
        try await cachedCover(for: assetName, display: nil)?.data
    }

    private func cachedCover(for assetName: String, display: Display?) async throws -> Cover? {
        try Self.validateAssetName(assetName)
        guard let rootURL else { return nil }
        return try? await existing(Self.file(for: assetName, rootURL: rootURL), display: display)
    }

    public func setPreloadWindow(_ assetNames: [String], owner: UUID) {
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

    public func retryPreloads(owner: UUID) {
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

    public nonisolated func requestRecovery() {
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
            let task = Task.detached(priority: priority == .visible ? .userInitiated : .utility) {
                let result: Result<Loaded, Error>
                do {
                    let loaded = try await self.load(assetName)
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
            if case let .success(loaded) = result { displayLoads[assetName]?.bytes = loaded.data }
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

    private func decodeImage(for request: CollectionCoverRequest, data: Data, priority: Priority) async -> CGImage? {
        while !Task.isCancelled {
            if let image = decoder.cachedImage(for: request) { return image }
            guard let decoded = await sharedDecode(for: request, data: data, priority: priority) else { return nil }
            if let image = decoded.image { return image }
            if decoded.data == data { return nil }
        }
        return nil
    }

    private func sharedDecode(for request: CollectionCoverRequest, data: Data, priority: Priority) async -> Cover? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                if decodes[request] == nil {
                    decodes[request] = DecodeJob(data: data)
                    queuedDecodes.append(request)
                }
                decodes[request]?.waiters[id] = (priority, continuation)
                scheduleDecodes()
            }
        } onCancel: {
            Task { await self.cancelDecode(id, for: request) }
        }
    }

    private func cancelDecode(_ id: UUID, for request: CollectionCoverRequest) {
        guard let waiter = decodes[request]?.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(returning: nil)
        if decodes[request]?.waiters.isEmpty == true, let index = queuedDecodes.firstIndex(of: request) {
            queuedDecodes.remove(at: index)
            decodes[request] = nil
        }
        scheduleDecodes()
    }

    private func decodePriority(for request: CollectionCoverRequest) -> Priority {
        return decodes[request]?.waiters.values.contains { $0.priority == .visible } == true ? .visible : .prefetch
    }

    private func scheduleDecodes() {
        for priority in [Priority.visible, .prefetch] where !activeDecodes.contains(priority) {
            guard let index = queuedDecodes.firstIndex(where: { decodePriority(for: $0) == priority }) else { continue }
            let request = queuedDecodes.remove(at: index)
            guard let data = decodes[request]?.data else { continue }
            activeDecodes.insert(priority)
            Task.detached(priority: priority == .visible ? .userInitiated : .utility) { [decoder] in
                let image = decoder.image(for: request, data: data)
                await self.finishDecode(request, priority: priority, image: image)
            }
        }
    }

    private func finishDecode(_ request: CollectionCoverRequest, priority: Priority, image: CGImage?) {
        activeDecodes.remove(priority)
        if let job = decodes.removeValue(forKey: request) {
            for waiter in job.waiters.values { waiter.continuation.resume(returning: (job.data, image)) }
        }
        scheduleDecodes()
    }

    private nonisolated static func file(for assetName: String, rootURL: URL) -> URL {
        rootURL.appendingPathComponent("v1", isDirectory: true).appendingPathComponent(assetName + ".jpg")
    }

    private func readFile(_ file: URL) async throws -> Data? {
        if let read = diskReads[file] { return try await read.value }
        let read = Task.detached(priority: .utility) { try Self.read(file) }
        diskReads[file] = read
        defer { diskReads.removeValue(forKey: file) }
        return try await read.value
    }

    private nonisolated static func read(_ file: URL) throws -> Data? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return nil }
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw Failure.unsafeCacheFile }
        return try Data(contentsOf: file)
    }

    @concurrent
    private nonisolated func existing(_ file: URL, display: Display?) async throws -> Cover? {
        guard let data = try await readFile(file), !Task.isCancelled else { return nil }
        if let display {
            guard let image = await decodeImage(for: display.request, data: data, priority: display.priority) else { return nil }
            return (data, image)
        }
        guard CollectionCoverDecoder.thumbnail(data, pixelSide: 1) != nil else { return nil }
        return (data, nil)
    }

    private nonisolated static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private nonisolated func load(_ assetName: String) async throws -> Loaded {
        var destination = rootURL.map { Self.file(for: assetName, rootURL: $0) }
        do {
            if let destination, let cached = try await existing(destination, display: nil) {
                return Loaded(data: cached.data, persisted: true, newlyPersisted: false)
            }
        } catch {
            destination = nil
        }
        try Task.checkCancellation()
        let response = try await transport(Self.baseURL.appendingPathComponent(assetName + ".jpg"))
        guard (200..<300).contains(response.statusCode) else { throw Failure.httpStatus(response.statusCode) }
        guard CollectionCoverDecoder.thumbnail(response.data, pixelSide: 1) != nil else { throw Failure.invalidImage }
        var persisted = false
        if let destination, let rootURL {
            do {
                let directory = destination.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Self.excludeFromBackup(rootURL)
                try Self.excludeFromBackup(directory)
                try response.data.write(to: destination, options: .atomic)
                persisted = true
                try? Self.excludeFromBackup(destination)
            } catch {}
        }
        return Loaded(data: response.data, persisted: persisted, newlyPersisted: persisted)
    }
}
