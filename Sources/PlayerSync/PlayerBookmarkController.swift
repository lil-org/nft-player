import Foundation
import Observation

@MainActor
@Observable
public final class PlayerBookmarkController {
    public typealias Target = PlayerBookmarkPresentationState.Target
    public typealias ToggleCompletion = @MainActor @Sendable (Target, ToggleResult) -> Void

    public enum ToggleResult: Equatable, Sendable {
        case applied(isBookmarked: Bool)
        case notApplied
    }

    @_spi(Testing) public struct Dependencies: Sendable {
        var storedState: @MainActor (Target) -> PlayerStoredBookmarkState
        var isBookmarked: @MainActor (Target) async throws -> Bool
        var enqueueUpdate: @MainActor (
            Target,
            Bool,
            @escaping @MainActor @Sendable (Bool) -> Void
        ) -> Bool

        public init(
            storedState: @escaping @MainActor (Target) -> PlayerStoredBookmarkState,
            isBookmarked: @escaping @MainActor (Target) async throws -> Bool,
            enqueueUpdate: @escaping @MainActor (Target, Bool, @escaping @MainActor @Sendable (Bool) -> Void) -> Bool
        ) {
            self.storedState = storedState
            self.isBookmarked = isBookmarked
            self.enqueueUpdate = enqueueUpdate
        }

        static let live = Dependencies(
            storedState: {
                PlayerBookmarksStore.storedBookmarkState(
                    collectionId: $0.collectionId,
                    tokenId: $0.tokenId
                )
            },
            isBookmarked: {
                try await PlayerBookmarksStore.shared.readBookmark(
                    collectionId: $0.collectionId,
                    tokenId: $0.tokenId
                )
            },
            enqueueUpdate: {
                PlayerBookmarksStore.enqueueBookmarkUpdate(
                    collectionId: $0.collectionId,
                    tokenId: $0.tokenId,
                    isBookmarked: $1,
                    completion: $2
                )
            }
        )
    }

    private let dependencies: Dependencies
    private let notificationCenter: NotificationCenter
    private var presentationState = PlayerBookmarkPresentationState()
    private var isStarted = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var changesObserver: NSObjectProtocol?

    public convenience init() {
        self.init(dependencies: .live)
    }

    @_spi(Testing) public init(
        dependencies: Dependencies,
        notificationCenter: NotificationCenter = .default
    ) {
        self.dependencies = dependencies
        self.notificationCenter = notificationCenter
    }

    isolated deinit {
        loadTask?.cancel()
        if let changesObserver {
            notificationCenter.removeObserver(changesObserver)
        }
    }

    public var canToggle: Bool {
        isStarted && presentationState.canToggle
    }

    public var isBookmarked: Bool {
        presentationState.isBookmarked
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        changesObserver = notificationCenter.addObserver(
            forName: .playerBookmarksDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isStarted else { return }
                self.scheduleRefresh(for: self.presentationState.target)
            }
        }
        scheduleRefresh(for: presentationState.target)
    }

    public func stop() {
        isStarted = false
        cancelLoading()
        if let changesObserver {
            notificationCenter.removeObserver(changesObserver)
            self.changesObserver = nil
        }
    }

    public func updateTarget(_ target: Target?) {
        let target = target.flatMap {
            $0.collectionId.isEmpty || $0.tokenId.isEmpty ? nil : $0
        }
        scheduleRefresh(for: target)
    }

    public func refresh() async {
        guard isStarted,
              let task = scheduleRefresh(for: presentationState.target) else {
            return
        }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @discardableResult
    public func toggle(completion: ToggleCompletion? = nil) -> Bool {
        setBookmarked(!presentationState.isBookmarked, completion: completion)
    }

    @discardableResult
    public func setBookmarked(
        _ isBookmarked: Bool,
        completion: ToggleCompletion? = nil
    ) -> Bool {
        guard isStarted,
              let request = presentationState.beginUpdate(
                isBookmarked: isBookmarked
              ) else {
            return false
        }
        cancelLoading()
        let admitted = dependencies.enqueueUpdate(
            request.target,
            request.isBookmarked
        ) { [weak self] isBookmarked in
            guard let self else { return }
            let storedState = self.dependencies.storedState(request.target)
            if self.isStarted, self.presentationState.target == request.target {
                self.presentationState.applySnapshot(target: request.target, storedState: storedState)
            }
            let result: ToggleResult
            if storedState.isReady, storedState.isBookmarked == isBookmarked, isBookmarked == request.isBookmarked {
                result = .applied(isBookmarked: isBookmarked)
            } else {
                result = .notApplied
            }
            completion?(request.target, result)
        }
        if !admitted {
            scheduleRefresh(for: presentationState.target)
        }
        return admitted
    }

    @discardableResult
    private func scheduleRefresh(for target: Target?) -> Task<Void, Never>? {
        cancelLoading()
        let storedState = target.map(dependencies.storedState)
            ?? PlayerStoredBookmarkState(
                isBookmarked: false,
                isTogglePending: false,
                isReady: true
            )
        let request = presentationState.applySnapshot(
            target: target,
            storedState: storedState
        )
        guard isStarted, let request else { return nil }
        let isBookmarked = dependencies.isBookmarked
        let task = Task { [weak self] in
            let result = try? await isBookmarked(request.target)
            guard !Task.isCancelled, let self, self.isStarted else { return }
            self.presentationState.applyLoadedState(
                isBookmarked: result,
                for: request
            )
        }
        loadTask = task
        return task
    }

    private func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
    }
}
