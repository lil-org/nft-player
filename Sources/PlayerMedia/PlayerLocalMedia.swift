#if os(iOS) || os(macOS)
import Foundation

@MainActor
public protocol PlayerLocalMediaPresenter: PlayerMediaRecoveryPresenter {
    func presentLocalMedia(_ load: PlayerLocalMedia.Load, replacing source: PlayerMediaRecoverySession.Playback.Source)
    func resumeRemoteMedia()
    func localMediaDidChange()
    func preloadLocalImage(_ version: PlayerMediaFileVersion, completion: @escaping (Bool) -> Void)
    func applyVideoSize(_ size: CGSize)
}

@MainActor
public final class PlayerLocalMedia {
    public struct Load: Equatable, Sendable {
        let id = UUID()
        public let version: PlayerMediaFileVersion
        public let imageSize: CGSize?
    }

    private enum State {
        case pending(Load)
        case displayed(Load)
    }

    public weak var presenter: (any PlayerLocalMediaPresenter)? {
        didSet { recovery.presenter = presenter }
    }
    public let recovery: PlayerMediaRecoverySession
    private let renderDocument: PlayerMediaPage.RenderDocument
    private let measureVideo: @MainActor (URL) async -> CGSize?
    private var state: State?
    public var versions: PlayerMediaFileVersions { recovery.versions }
    private var videoTask: Task<Void, Never>?
    private var videoSizes = PlayerMediaMetadata.VideoSizeCache()
    private var preloadTarget: (id: UUID, version: PlayerMediaFileVersion)?

    public init(
        recovery: PlayerMediaRecoverySession,
        renderDocument: @escaping PlayerMediaPage.RenderDocument,
        measureVideo: @escaping @MainActor (URL) async -> CGSize? = PlayerMediaMetadata.videoSize(at:)
    ) {
        self.recovery = recovery
        self.renderDocument = renderDocument
        self.measureVideo = measureVideo
    }

    isolated deinit {
        reset()
    }

    public var current: Load? {
        switch state {
        case .pending(let load), .displayed(let load): load
        case nil: nil
        }
    }

    public var isDisplayed: Bool {
        if case .displayed = state { return true }
        return false
    }

    public func reset() {
        recovery.reset()
        clearPresentation()
    }

    public func cancel() {
        recovery.cancelFile()
        clearPresentation()
    }

    public func clearPresentation(keepingPreparation: Bool = false) {
        if !keepingPreparation { versions.cancelPreparation() }
        recovery.cancelPage()
        videoTask?.cancel()
        videoTask = nil
        versions.cancelPreload()
        preloadTarget = nil
        state = nil
    }

    public func preparedReplacement() -> Load? {
        guard let load = current else { return nil }
        guard versions.knownRevision(for: load.version.descriptor) == load.version.revision else {
            clearPresentation(keepingPreparation: true)
            return nil
        }
        return load
    }

    public func recover(
        _ load: Load, failure: PlayerMediaFailure,
        policy: PlayerMediaRecoverySession.FailurePolicy = .allowFallback
    ) {
        guard current == load, recovery.selection?.descriptor == load.version.descriptor else { return }
        clearPresentation(keepingPreparation: true)
        recovery.localFailure(load.version, failure: failure, policy: policy)
    }

    public func resolveReplacement(_ load: Load?) {
        let playback = recovery.playback
        if let load, recovery.mode != .desktop, load.version == playback.failedVersion, playback.isStalled {
            clearPresentation()
            return recovery.fileUnavailable()
        }
        let previous = playback.source
        recovery.replace(with: load?.version, isCurrent: { [weak self] in
            guard let self, current == load else { return false }
            guard let preparing = versions.preparingRevision else { return true }
            return preparing == load?.version.revision
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .play:
                if let load { presenter?.presentLocalMedia(load, replacing: previous) }
            case .resumed:
                clearPresentation()
                presenter?.resumeRemoteMedia()
            case .ignore, .unavailable:
                if recovery.mode == .desktop {
                    clearPresentation()
                } else if load != nil {
                    cancel()
                }
                if result == .unavailable || (recovery.mode == .desktop && recovery.playback.source == .local) {
                    recovery.replacementUnavailable()
                }
            }
        }
    }

    public func prepare(_ revision: PlayerMediaFileRevision) {
        guard let selection = recovery.selection else { return }
        let measureImage = recovery.mode == .desktop && selection.mediaKind == .image && current == nil
        let measure: (@Sendable (URL) async -> CGSize?)? = if measureImage {
            { url in await PlayerMediaMetadata.imageSize(at: url, allowSVGFallback: true) }
        } else { nil }
        versions.prepare(selection.descriptor, at: revision, measure: measure) { [weak self] version, size in
            guard let self else { return }
            guard let version else { return invalidate() }
            if current?.version == version { return }
            guard current == nil else { return invalidate() }
            let load = Load(version: version, imageSize: size)
            state = .pending(load)
            resolveReplacement(load)
        }
    }

    public func refreshPreload(_ neighbor: PlayerMediaDescriptor?) {
        guard isDisplayed else { return }
        if preloadTarget?.version.descriptor != neighbor { preloadTarget = nil }
        versions.refreshPreload(neighbor) { [weak self] version in
            guard let self else { return }
            guard let version else {
                preloadTarget = nil
                return
            }
            preload(version)
        }
    }

    private func preload(_ next: PlayerMediaFileVersion) {
        guard preloadTarget?.version != next else { return }
        let id = UUID()
        preloadTarget = (id, next)
        presenter?.preloadLocalImage(next) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                guard let self, preloadTarget?.id == id else { return }
                let version = await versions.readVersion(at: next.fileURL, for: next.descriptor)
                guard preloadTarget?.id == id else { return }
                guard let version else {
                    preloadTarget = nil
                    return
                }
                if version != next {
                    preload(version)
                } else if !succeeded {
                    preloadTarget = nil
                }
            }
        }
    }

    private func invalidate() {
        clearPresentation()
        presenter?.localMediaDidChange()
    }

    public func validate(_ load: Load, outcome: PlayerMediaPresentation.Outcome? = nil) async -> Bool {
        guard outcome != .stale, !isDisplayed, current == load else { return false }
        let valid = await versions.isCurrent(load.version)
        guard !Task.isCancelled, !isDisplayed, current == load else { return false }
        if !valid {
            invalidate()
        } else if let outcome {
            recovery.finishPresentation(outcome)
            if outcome.isPresented { state = .displayed(load) }
        }
        return valid
    }

    public func preparePage(_ load: Load, completion: @escaping (PlayerMediaPage?) -> Void) {
        guard current == load, !isDisplayed else { return }
        recovery.preparePage(load.version, renderDocument: renderDocument) { [weak self] result in
            guard let self, current == load, !isDisplayed else { return }
            switch result {
            case let .ready(page): completion(page)
            case .unreadable: completion(nil)
            case .changed: invalidate()
            }
        }
    }

    @discardableResult
    public func reapplyVideoSize() -> Bool {
        guard let version = current?.version, let size = videoSizes[version],
              versions.knownRevision(for: version.descriptor) == version.revision else { return false }
        presenter?.applyVideoSize(size)
        return true
    }

    public func loadVideoSize(_ load: Load, priority: TaskPriority? = nil, onMiss: () -> Void = {}) {
        guard !reapplyVideoSize(), videoTask == nil else { return }
        onMiss()
        videoTask = Task(priority: priority) { [weak self, measureVideo] in
            guard !Task.isCancelled else { return }
            let size = await measureVideo(load.version.fileURL)
            guard !Task.isCancelled, let self, current == load else { return }
            let valid = await versions.isCurrent(load.version)
            guard !Task.isCancelled, current == load else { return }
            videoTask = nil
            guard valid else {
                invalidate()
                return
            }
            guard let size else { return }
            videoSizes.insert(size, for: load.version)
            presenter?.applyVideoSize(size)
        }
    }
}
#endif
