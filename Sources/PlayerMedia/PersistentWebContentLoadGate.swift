import Foundation

@MainActor
public final class PersistentWebContentLoadGate<Source: Equatable & Sendable, Content: Sendable> {
    public typealias PreparationCheck = @Sendable (Source) -> Bool
    public typealias Resolver = @Sendable (Source, PersistentArtworkDependencyCache, Bool) async throws -> Content

    public var cache: PersistentArtworkDependencyCache = .shared

    private let requiresPreparation: PreparationCheck
    private let resolveContent: Resolver

    private struct Request: Equatable {
        let source: Source
        let context: String
        let allowsDownloads: Bool
    }

    private struct Prepared {
        let request: Request
        let content: Content
    }

    private struct Callbacks {
        let ready: @MainActor (Content) -> Void
        let failure: @MainActor (Error) -> Void
    }

    private var generation = UUID()
    private var pending: Request?
    private var prepared: Prepared?
    private var callbacks: Callbacks?
    private var task: Task<Void, Never>?

    public init(requiresPreparation: @escaping PreparationCheck, resolve: @escaping Resolver) {
        self.requiresPreparation = requiresPreparation
        self.resolveContent = resolve
    }

    convenience init() where Source == String, Content == String {
        self.init(
            requiresPreparation: { !PersistentJavaScriptLibrary.requiredDependencies(in: $0).isEmpty },
            resolve: { try await PersistentJavaScriptLibrary.resolve($0, cache: $1, allowsDownloads: $2) }
        )
    }

    deinit {
        task?.cancel()
    }

    @discardableResult
    public func load(
        _ source: Source,
        context: String,
        allowsDownloads: Bool = true,
        forcePreparation: Bool = false,
        onStart: @MainActor () -> Void,
        onReady: @escaping @MainActor (Content) -> Void,
        onFailure: @escaping @MainActor (Error) -> Void
    ) -> Bool {
        guard forcePreparation || requiresPreparation(source) else {
            cancel()
            return false
        }
        let request = Request(source: source, context: context, allowsDownloads: allowsDownloads)
        if pending == request {
            callbacks = Callbacks(ready: onReady, failure: onFailure)
            return true
        }
        cancel()
        if let prepared, prepared.request == request {
            onReady(prepared.content)
            return true
        }
        pending = request
        callbacks = Callbacks(ready: onReady, failure: onFailure)
        let generation = generation
        let cache = cache
        let resolveContent = resolveContent
        onStart()
        guard self.generation == generation, pending == request else { return true }
        task = Task { [weak self] in
            do {
                let resolved = try await resolveContent(source, cache, allowsDownloads)
                guard let self, !Task.isCancelled, self.generation == generation, self.pending == request else { return }
                let callback = self.callbacks?.ready
                self.prepared = Prepared(request: request, content: resolved)
                self.pending = nil
                self.callbacks = nil
                self.task = nil
                callback?(resolved)
            } catch {
                guard let self, !Task.isCancelled, self.generation == generation, self.pending == request else { return }
                let callback = self.callbacks?.failure
                self.pending = nil
                self.callbacks = nil
                self.task = nil
                callback?(error)
            }
        }
        return true
    }

    public func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        pending = nil
        callbacks = nil
    }

    public func reset() {
        cancel()
        prepared = nil
    }
}
