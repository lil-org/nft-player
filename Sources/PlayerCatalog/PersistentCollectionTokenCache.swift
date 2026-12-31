import Darwin
import Foundation
import os

public actor PersistentCollectionTokenCache {
    public typealias Transport = @Sendable (URL) async throws -> (data: Data, statusCode: Int)
    nonisolated struct BackgroundActivity: Sendable {
        let perform: @Sendable (@escaping @Sendable (Bool) -> Void) -> Void
    }

    nonisolated static var backgroundActivity: BackgroundActivity? {
#if os(macOS)
        nil
#else
        BackgroundActivity { handler in
            ProcessInfo.processInfo.performExpiringActivity(
                withReason: "Download collection data", using: handler
            )
        }
#endif
    }

    public nonisolated enum Failure: LocalizedError, Equatable {
        case sharedContainerUnavailable
        case invalidResourceName
        case httpStatus(Int)
        case invalidManifest
        case unsafeCacheFile
        case lockTimeout

        public var errorDescription: String? {
            switch self {
            case .sharedContainerUnavailable:
                String(localized: "Shared collection storage is unavailable.")
            case .invalidResourceName:
                String(localized: "This collection has an invalid resource name.")
            case let .httpStatus(status):
                String(localized: "Collection data could not be downloaded (HTTP \(status)).")
            case .invalidManifest:
                String(localized: "The downloaded collection data is invalid.")
            case .unsafeCacheFile:
                String(localized: "The saved collection data could not be accessed safely.")
            case .lockTimeout:
                String(localized: "Another download is using this collection. Please try again.")
            }
        }
    }

    public nonisolated static let appGroupIdentifier = "group.org.lil.nft-folder"
    public nonisolated static let baseURL = URL(string: "https://cdn.lil.org/player/collections/")!
    public nonisolated static let shared = PersistentCollectionTokenCache()

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return ArtworkAssetPolicy.makeSession(configuration: configuration)
    }()

    public nonisolated struct Resource: Hashable, Sendable {
        enum MediaRequirement: Hashable, Sendable {
            case none
            case webGenerative
            case native
            case downloadable(urlPrefix: String)
        }

        let name: String
        let expectedCount: Int
        let requiredMedia: MediaRequirement

        public init(name: String, expectedCount: Int) {
            self.init(name: name, expectedCount: expectedCount, requiredMedia: .none)
        }

        public init?(collection: CatalogCollection) {
            guard let count = collection.manifestTokenCount else { return nil }
            self.init(
                name: collection.resourceName, expectedCount: count,
                requiredMedia: collection.playback == .native ? .native : .none
            )
        }

        init(name: String, expectedCount: Int, requiredMedia: MediaRequirement) {
            self.name = name
            self.expectedCount = expectedCount
            self.requiredMedia = requiredMedia
        }

        fileprivate func accepts(_ manifest: CompactTokenManifest) -> Bool {
            guard manifest.media.count == expectedCount else { return false }
            switch requiredMedia {
            case .none:
                return true
            case .webGenerative:
                return manifest.media.hasWebGenerativeHash
            case .native:
                return manifest.media.hasNativeCardIDs
            case let .downloadable(urlPrefix):
                return CollectionTokens(manifest: manifest).downloadableItems.contains { item in
                    guard let suffix = item.urlSuffix else { return false }
                    return ArtworkMediaResolver.resolveDownloadable(urlPrefix + suffix) != nil
                }
            }
        }
    }

    private struct Pending {
        let id: UUID
        var waiters: [UUID: CheckedContinuation<CompactTokenManifest, Error>]
        var task: Task<Void, Never>?
    }

    private let rootURL: URL?
    private let transport: Transport
    private let activity: BackgroundActivity?
    private let lockTimeout: Duration
    private var pending: [Resource: Pending] = [:]

    var pendingReaderCountForTesting: Int {
        pending.values.reduce(0) { $0 + $1.waiters.count }
    }

    public init(rootURL: URL? = nil, transport: @escaping Transport) {
        self.init(rootURL: rootURL, activity: Self.backgroundActivity, transport: transport)
    }

    init(
        rootURL: URL? = nil,
        activity: BackgroundActivity? = PersistentCollectionTokenCache.backgroundActivity,
        transport: @escaping Transport = PersistentCollectionTokenCache.download,
        lockTimeout: Duration = .seconds(65)
    ) {
        self.rootURL = rootURL ?? Self.sharedRootURL()
        self.transport = transport
        self.activity = activity
        self.lockTimeout = lockTimeout
    }

    public func manifest(for resource: Resource) async throws -> CompactTokenManifest {
        try Self.validateResourceName(resource.name)
        let waiterID = UUID()
        let manifest = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CompactTokenManifest, Error>) in
                do {
                    try Task.checkCancellation()
                    if pending[resource] != nil {
                        pending[resource]?.waiters[waiterID] = continuation
                        return
                    }
                    guard let rootURL else { throw Failure.sharedContainerUnavailable }
                    let requestID = UUID()
                    pending[resource] = Pending(id: requestID, waiters: [waiterID: continuation])
                    let transport = transport
                    let activity = activity
                    let lockTimeout = lockTimeout
                    pending[resource]?.task = Task.detached(priority: .utility) {
                        let result: Result<CompactTokenManifest, Error>
                        do {
                            result = .success(try await Self.load(
                                resource,
                                rootURL: rootURL,
                                transport: transport,
                                activity: activity,
                                lockTimeout: lockTimeout,
                                preparing: { $0 }
                            ))
                        } catch {
                            result = .failure(error)
                        }
                        await self.finish(resource, requestID: requestID, result: result)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, resource: resource) }
        }
        try Task.checkCancellation()
        return manifest
    }

    public func cachedManifest(for resource: Resource) async throws -> CompactTokenManifest? {
        try Task.checkCancellation()
        try Self.validateResourceName(resource.name)
        guard let rootURL else { throw Failure.sharedContainerUnavailable }
        let manifest = try await Task.detached(priority: .utility) {
            try Self.existing(resource, rootURL: rootURL)
        }.value
        try Task.checkCancellation()
        return manifest
    }

    @concurrent
    public nonisolated func repairManifest(
        for resource: Resource,
        validating isUsable: @escaping @Sendable (CompactTokenManifest) async -> Bool
    ) async throws -> CompactTokenManifest {
        try await repairManifest(for: resource, preparing: { $0 }, validating: isUsable)
    }

    @concurrent
    public nonisolated func repairManifest<Prepared: Sendable>(
        for resource: Resource,
        preparing prepare: @escaping @Sendable (CompactTokenManifest) -> Prepared,
        validating isUsable: @escaping @Sendable (Prepared) async -> Bool
    ) async throws -> Prepared {
        try Self.validateResourceName(resource.name)
        guard let rootURL else { throw Failure.sharedContainerUnavailable }
        return try await Self.load(
            resource, rootURL: rootURL, transport: transport, activity: activity,
            lockTimeout: lockTimeout, preparing: prepare, isUsable: isUsable
        )
    }

    private func cancelWaiter(_ id: UUID, resource: Resource) {
        guard var request = pending[resource],
              let waiter = request.waiters.removeValue(forKey: id) else { return }
        if request.waiters.isEmpty {
            pending.removeValue(forKey: resource)
            request.task?.cancel()
        } else {
            pending[resource] = request
        }
        waiter.resume(throwing: CancellationError())
    }

    private func finish(_ resource: Resource, requestID: UUID, result: Result<CompactTokenManifest, Error>) {
        guard pending[resource]?.id == requestID,
              let request = pending.removeValue(forKey: resource) else { return }
        for waiter in request.waiters.values { waiter.resume(with: result) }
    }

    private nonisolated static func sharedRootURL() -> URL? {
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
#if os(tvOS)
        return container?.appendingPathComponent("Library/Caches/CollectionTokens", isDirectory: true)
#else
        return container?.appendingPathComponent("Library/Application Support/CollectionTokens", isDirectory: true)
#endif
    }

    private nonisolated static func download(_ url: URL) async throws -> (data: Data, statusCode: Int) {
        try ArtworkAssetPolicy.validateRemoteURL(url)
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private nonisolated static func validateResourceName(_ resourceName: String) throws {
        guard !resourceName.isEmpty, resourceName.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw Failure.invalidResourceName }
    }

    private nonisolated static func decode(_ data: Data, for resource: Resource) throws -> CompactTokenManifest {
        guard let manifest = try? JSONDecoder().decode(CompactTokenManifest.self, from: data),
              resource.accepts(manifest) else {
            throw Failure.invalidManifest
        }
        return manifest
    }

    private nonisolated static func file(for resourceName: String, rootURL: URL) -> URL {
        rootURL.appendingPathComponent(resourceName + ".json")
    }

    private nonisolated static func existing(_ resource: Resource, rootURL: URL) throws -> CompactTokenManifest? {
        let url = file(for: resource.name, rootURL: rootURL)
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.unsafeCacheFile }
        let data = try Data(contentsOf: url)
        return try? decode(data, for: resource)
    }

    private nonisolated static func acquireLock(at url: URL, timeout: Duration) async throws -> Int32 {
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw posixError() }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw posixError() }
            guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.unsafeCacheFile }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while true {
                try Task.checkCancellation()
                if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
                guard errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR else { throw posixError() }
                guard clock.now < deadline else { throw Failure.lockTimeout }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            close(descriptor)
            throw error
        }
    }

    private nonisolated static func excludeFromBackup(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private nonisolated static func synchronizeDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw posixError() }
    }

    private nonisolated static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private nonisolated static func load<Prepared: Sendable>(
        _ resource: Resource,
        rootURL: URL,
        transport: @escaping Transport,
        activity: BackgroundActivity?,
        lockTimeout: Duration,
        preparing prepare: @escaping @Sendable (CompactTokenManifest) -> Prepared,
        isUsable: (@Sendable (Prepared) async -> Bool)? = nil
    ) async throws -> Prepared {
        try Task.checkCancellation()
        if isUsable == nil, let manifest = try existing(resource, rootURL: rootURL) { return prepare(manifest) }
        let operation: @Sendable () async throws -> Prepared = {
            try await loadLocked(resource, rootURL: rootURL, transport: transport, lockTimeout: lockTimeout) { manifest in
                let prepared = prepare(manifest)
                let usable = await isUsable?(prepared) ?? true
                try Task.checkCancellation()
                return usable ? prepared : nil
            }
        }
        if let activity {
            let load = ExpiringLoad<Prepared>()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    load.start(continuation: continuation, activity: activity, operation: operation)
                }
            } onCancel: {
                load.cancel()
            }
        }
        return try await operation()
    }

    private nonisolated static func loadLocked<Prepared: Sendable>(
        _ resource: Resource,
        rootURL: URL,
        transport: Transport,
        lockTimeout: Duration,
        prepareIfUsable: @Sendable (CompactTokenManifest) async throws -> Prepared?
    ) async throws -> Prepared {
        try Task.checkCancellation()
        let resourceName = resource.name
        let destination = file(for: resourceName, rootURL: rootURL)
        let manager = FileManager.default
        try manager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try excludeFromBackup(rootURL)
        let descriptor = try await acquireLock(
            at: rootURL.appendingPathComponent(resourceName + ".lock"),
            timeout: lockTimeout
        )
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        try Task.checkCancellation()
        if let manifest = try existing(resource, rootURL: rootURL),
           let prepared = try await prepareIfUsable(manifest) { return prepared }
        let stagingPrefix = ".\(resourceName)."
        for file in try manager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix(stagingPrefix) && file.pathExtension == "partial" {
            try manager.removeItem(at: file)
        }
        let response = try await transport(baseURL.appendingPathComponent(resourceName + ".json"))
        try Task.checkCancellation()
        guard response.statusCode == 200 else { throw Failure.httpStatus(response.statusCode) }
        let manifest = try decode(response.data, for: resource)
        guard let prepared = try await prepareIfUsable(manifest) else { throw Failure.invalidManifest }
        let staging = rootURL.appendingPathComponent(stagingPrefix + UUID().uuidString + ".partial")
        defer { try? manager.removeItem(at: staging) }
        try response.data.write(to: staging, options: .withoutOverwriting)
        try excludeFromBackup(staging)
        let handle = try FileHandle(forWritingTo: staging)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try Task.checkCancellation()
        guard rename(staging.path, destination.path) == 0 else { throw posixError() }
        try synchronizeDirectory(rootURL)
        try synchronizeDirectory(rootURL.deletingLastPathComponent())
        return prepared
    }
}

nonisolated private final class ExpiringLoad<Value: Sendable>: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var continuation: CheckedContinuation<Value, Error>?
        var isCancelled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let finished = DispatchGroup()

    init() {
        finished.enter()
    }

    func start(
        continuation: CheckedContinuation<Value, Error>,
        activity: PersistentCollectionTokenCache.BackgroundActivity,
        operation: @escaping @Sendable () async throws -> Value
    ) {
        state.withLock { $0.continuation = continuation }
        activity.perform { [self] expired in
            if expired {
                cancel()
            } else {
                state.withLock { state in
                    guard !state.isCancelled, state.continuation != nil, state.task == nil else { return }
                    state.task = Task.detached(priority: .utility) {
                        let result: Result<Value, Error>
                        do { result = .success(try await operation()) }
                        catch { result = .failure(error) }
                        self.complete(result)
                    }
                }
            }
            if state.withLock({ $0.isCancelled && $0.task == nil }) {
                complete(.failure(CancellationError()))
            }
            // ProcessInfo owns this callback queue; keep its assertion until the file lock is released.
            finished.wait()
        }
    }

    func cancel() {
        state.withLock { state in
            state.isCancelled = true
            state.task?.cancel()
        }
    }

    private func complete(_ result: Result<Value, Error>) {
        let continuation = state.withLock { state in
            defer {
                state.continuation = nil
                state.task = nil
            }
            return state.continuation
        }
        guard let continuation else { return }
        finished.leave()
        continuation.resume(with: result)
    }
}
