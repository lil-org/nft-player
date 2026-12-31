import Foundation

@MainActor
public protocol PlayerMediaRecoveryPresenter: AnyObject {
    func prepareMediaFile(_ revision: PlayerMediaFileRevision, replacingFailed: Bool)
    func showMediaFallback(_ fallback: PlayerMediaPresentation.Fallback, id: UUID)
    func showMediaRetry(_ id: UUID, presentation: PlayerMediaRecoverySession.RetryPresentation)
    func waitForMediaFile()
    func mediaWillRetry()
    func mediaPreviewUnavailable()
    func resolveMediaInterruption()
}

public extension PlayerMediaRecoveryPresenter {
    func mediaPreviewUnavailable() {}
    func resolveMediaInterruption() {}
}

@MainActor
public final class PlayerMediaRecoverySession {
    public typealias Playback = PlayerMediaPlayback<PlayerMediaFileVersion>

    public enum Mode: Sendable {
        case pager, externalDisplay, desktop, continuous

        public func retainsFile(for descriptor: PlayerMediaDescriptor) -> Bool {
            switch (self, descriptor.media) {
            case (.externalDisplay, _), (.continuous, .animatedImage): true
            default: false
            }
        }
    }

    public enum FailurePolicy: Sendable {
        case allowFallback, preferPreview, preserveDocument, retryImmediately
    }

    public enum RetryPresentation: Sendable {
        case standard, restorePreview, preserveDocument
    }

    private enum FilePhase {
        case idle, fetching, preparing, preparingReplacement, displayed
    }

    public weak var presenter: (any PlayerMediaRecoveryPresenter)?
    public let mode: Mode
    public private(set) var selection: PlayerMediaSelection?
    public private(set) var playback: Playback
    public var versions: PlayerMediaFileVersions { files.versions }
    public var isResolving: Bool { files.isResolving }

    private let files: PlayerMediaFileResolver
    private let canReadVideo: @MainActor (URL) -> Bool
    private var cacheOnly = false
    private var phase = FilePhase.idle
    private var documentTask: Task<Void, Never>?
    private var validatingDocument: PlayerMediaFileRevision?

    public init(
        files: PlayerMediaFileResolver,
        mode: Mode,
        canReadVideo: @escaping @MainActor (URL) -> Bool = { FileManager.default.isReadableFile(atPath: $0.path) }
    ) {
        self.files = files
        self.mode = mode
        self.canReadVideo = canReadVideo
        playback = Playback(observation: mode == .continuous ? .continuous : .oneShot)
    }

    isolated deinit {
        cancelPage()
        cancelFile()
    }

    public func select(_ selection: PlayerMediaSelection, cacheOnly: Bool = false) {
        if let current = self.selection, current.descriptor != selection.descriptor {
            reset()
        } else if cacheOnly && !self.cacheOnly {
            cancelFile(reset: true)
        }
        self.selection = selection
        self.cacheOnly = cacheOnly
    }

    public func reset() {
        cancelPage()
        cancelFile(reset: true)
        selection = nil
        cacheOnly = false
        playback = Playback(observation: mode == .continuous ? .continuous : .oneShot)
    }

    public func cancelFile(reset: Bool = false) {
        phase = .idle
        versions.cancelPreparation()
        versions.cancelPreload()
        if reset { files.reset() } else { files.cancel() }
    }

    public var isValidatingCurrentDocument: Bool {
        guard let validatingDocument, let selection else { return false }
        return versions.replacement(for: selection.descriptor, since: validatingDocument) == nil
    }

    public func cancelPage() {
        documentTask?.cancel()
        documentTask = nil
        validatingDocument = nil
    }

    public func preparePage(
        _ file: PlayerMediaFileVersion, renderDocument: @escaping PlayerMediaPage.RenderDocument,
        completion: @escaping @MainActor (PlayerMediaPage.Preparation) -> Void
    ) {
        guard selection?.descriptor == file.descriptor else { return }
        cancelPage()
        if let page = PlayerMediaPage(version: file, startTime: playback.startTime) {
            return completion(.ready(page))
        }

        documentTask = Task { [weak self, mode, versions] in
            guard !Task.isCancelled else { return }
            let version = mode == .continuous
                ? await versions.readVersion(at: file.fileURL, for: file.descriptor)
                : file
            guard !Task.isCancelled else { return }
            let document = await renderDocument(version ?? file, mode)
            guard !Task.isCancelled else { return }
            let current: Bool
            if mode == .continuous {
                if document != nil { self?.validatingDocument = file.revision }
                current = await versions.canPresentDocument(file, original: version, rendered: document != nil)
            } else {
                current = await versions.isCurrent(file)
            }
            guard !Task.isCancelled, let self else { return }
            documentTask = nil
            validatingDocument = nil
            guard current else { return completion(.changed) }
            let resolved = version ?? file
            guard let document else { return completion(.unreadable(resolved)) }
            completion(.ready(PlayerMediaPage(version: resolved, document: document)))
        }
    }

    public func finishPresentation(_ outcome: PlayerMediaPresentation.Outcome) {
        guard let selection else { return }
        files.finishPresentation(outcome, for: selection.descriptor)
        if outcome.isPresented {
            playback.localPresented()
            phase = .displayed
        }
    }

    public func invalidatePresentation() {
        playback.invalidateFailedVersion()
        if phase == .displayed { phase = .idle }
    }

    public var filePending: Bool {
        switch mode {
        case .pager: phase == .fetching || phase == .preparing || phase == .preparingReplacement
        case .externalDisplay: false
        case .continuous, .desktop: files.isResolving || versions.preparingRevision != nil
        }
    }

    public var canStartFileLookup: Bool {
        playback.source == .local || (mode == .pager && playback.source == .retryingFile && phase == .idle)
    }

    public func refreshPlaybackFile(onMissing: (_ needsPreview: Bool) -> Void, beforeLookup: () -> Void) {
        let state = playback
        guard let selection, !state.isPlayingRemote, phase != .fetching else { return }
        if versions.knownRevision(for: selection.descriptor) == nil {
            if state.source == .local { state.invalidateFailedVersion() }
            let canRequest = canStartFileLookup || filePending
            onMissing(canRequest && state.needsLocalPlayback)
            guard playback === state else { return }
            guard canRequest else { return fileUnavailable() }
            switch phase {
            case .preparingReplacement: return fileUnavailable()
            case .preparing where !cacheOnly:
                resolve(recheckingDisk: true)
                return
            case .preparing, .displayed: phase = .idle
            case .idle, .fetching: break
            }
        }
        if canStartFileLookup { beforeLookup() }
        guard playback === state else { return }
        resolve()
    }

    @discardableResult
    public func resolve(recheckingDisk: Bool = false) -> Bool {
        resolve(recheckingDisk: recheckingDisk, discarding: nil)
    }

    @discardableResult
    private func resolve(recheckingDisk: Bool, discarding failed: PlayerMediaFileVersion?) -> Bool {
        guard let descriptor = selection?.descriptor else { return false }
        let policy: PlayerMediaFileResolver.Policy = cacheOnly ? .cacheOnly
            : (mode == .pager && !recheckingDisk ? .playbackWindow : .download)
        let directDownload = mode == .pager && policy == .download
        let replacing = phase == .preparing
        if directDownload { phase = .fetching }
        return files.resolve(
            descriptor, policy: policy, recheckingDisk: recheckingDisk, discarding: failed
        ) { [weak self, weak playback] outcome in
            guard let self, self.playback === playback else { return }
            switch outcome {
            case let .ready(revision):
                if directDownload { phase = replacing ? .preparingReplacement : .preparing }
                prepare(revision, replacingFailed: false)
            case .waiting: break
            case .failed: fileUnavailable()
            }
        }
    }

    private func prepare(_ revision: PlayerMediaFileRevision, replacingFailed: Bool) {
        guard !playback.isPlayingRemote else { return }
        if mode == .pager {
            let changed = playback.failedVersion?.revision != revision
            if replacingFailed {
                phase = .preparing
            } else if phase == .idle {
                if changed, case let .failed(id) = playback.source, playback.retry(id) {
                    presenter?.waitForMediaFile()
                }
                if playback.needsLocalPlayback || playback.source == .retryingFile || (changed && playback.isRemote) {
                    phase = .preparing
                }
            }
        }
        presenter?.prepareMediaFile(revision, replacingFailed: replacingFailed)
    }

    public func fileUnavailable() {
        if mode == .pager || mode == .externalDisplay { cancelFile() }
        if cacheOnly {
            presenter?.mediaPreviewUnavailable()
            return
        }
        recover(.fileUnavailable)
    }

    public func localFailure(
        _ version: PlayerMediaFileVersion, failure: PlayerMediaFailure,
        policy: FailurePolicy = .allowFallback
    ) {
        guard selection?.descriptor == version.descriptor, playback.source == .local else { return }
        let replacement = versions.replacement(for: version.descriptor, since: version.revision)
        let localPolicy: Playback.LocalFailurePolicy = cacheOnly ? .cacheOnly
            : (policy == .allowFallback ? .allowFallback : .preferRetry)
        if replacement == nil {
            switch mode {
            case .pager, .externalDisplay: cancelFile()
            case .desktop: versions.cancelPreparation()
            case .continuous: break
            }
        }
        let result = recover(
            .local(version, failure: failure, replacement: replacement, policy: localPolicy),
            policy: policy
        )
        if cacheOnly, result == .ignore { presenter?.mediaPreviewUnavailable() }
        if mode == .pager, case .retry = result, case .media(.some) = failure { checkForNewFile() }
    }

    public func fallbackFailed(
        _ id: UUID, position: TimeInterval = 0, policy: FailurePolicy = .allowFallback
    ) {
        let pending = !cacheOnly && policy != .retryImmediately && filePending
        let result = recover(.fallbackFailed(id, position: position, filePending: pending), policy: policy)
        if mode == .pager || mode == .externalDisplay, case .retry = result, playback.failedVersion != nil {
            checkForNewFile()
        }
    }

    private func checkForNewFile() {
        guard let selection, versions.knownRevision(for: selection.descriptor) != nil else { return }
        resolve()
    }

    public func fallbackStalled(_ id: UUID, position: TimeInterval = 0, check: Playback.StallCheck? = nil) {
        recover(.fallbackStalled(id, position: position, check: check))
    }

    @discardableResult
    public func fallbackPresented(_ id: UUID) -> Bool {
        playback.fallbackPresented(id)
    }

    public func replacementUnavailable() {
        if cacheOnly {
            presenter?.mediaPreviewUnavailable()
            return
        }
        recover(.replacementUnavailable(keepStream: mode == .pager))
    }

    public func replace(
        with version: PlayerMediaFileVersion?,
        isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (Playback.Replacement) -> Void
    ) {
        guard let selection, version == nil || version?.descriptor == selection.descriptor else { return }
        playback.replace(
            with: version, waitForFileOnStall: mode == .externalDisplay,
            isCurrent: { [weak self, weak playback] in
                guard let self, self.playback === playback else { return false }
                return isCurrent()
            }
        ) { [weak self, weak playback] result in
            guard let self, self.playback === playback else { return }
            if case .play = result, mode == .pager, phase == .idle { phase = .preparing }
            completion(result)
        }
    }

    public func retry(_ id: UUID) {
        guard let selection, !cacheOnly else { return }
        let descriptor = selection.descriptor
        let needsFile = mode != .pager || (!descriptor.isStaticImage && descriptor.url.scheme != "data")
        playback.retry(id, waitingForFile: needsFile) { [playback] failed in
            cancelFile(reset: true)
            presenter?.mediaWillRetry()
            guard needsFile, self.playback === playback else { return }
            resolve(recheckingDisk: mode != .desktop || failed != nil, discarding: failed)
        }
    }

    @discardableResult
    private func recover(
        _ event: Playback.RecoveryEvent, policy: FailurePolicy = .allowFallback
    ) -> Playback.Recovery {
        guard let selection else { return .ignore }
        let result = playback.recover(event, for: selection)
        switch result {
        case .ignore: break
        case let .replacement(revision): prepare(revision, replacingFailed: true)
        case let .fallback(id, fallback): presenter?.showMediaFallback(fallback, id: id)
        case .waitForFile: presenter?.waitForMediaFile()
        case .resolveInterruption: resolveInterruption(selection)
        case let .retry(id):
            if policy == .retryImmediately {
                retry(id)
                break
            }
            let presentation: RetryPresentation
            if policy == .preserveDocument {
                presentation = .preserveDocument
            } else if policy == .preferPreview {
                presentation = .restorePreview
            } else if case .replacementUnavailable = event, !playback.isStalled {
                presentation = .restorePreview
            } else {
                presentation = .standard
            }
            if mode == .desktop, presentation != .preserveDocument { cancelFile(reset: true) }
            presenter?.showMediaRetry(id, presentation: presentation)
        }
        return result
    }

    private func resolveInterruption(_ selection: PlayerMediaSelection) {
        guard mode == .continuous else {
            presenter?.resolveMediaInterruption()
            return
        }
        let revision = versions.knownRevision(for: selection.descriptor)
        if selection.mediaKind == .image {
            guard revision != nil else { return fileUnavailable() }
            presenter?.waitForMediaFile()
        } else if let revision {
            return prepare(revision, replacingFailed: false)
        }
        resolve()
    }

    public func handleVideoFile(
        _ event: Playback.VideoFileEvent,
        play: @escaping @MainActor (PlayerMediaFileVersion) -> Void
    ) {
        guard let descriptor = selection?.descriptor, descriptor.webMediaKind == .video else { return }
        if case let .resolved(version) = event, version.descriptor != descriptor { return }
        let current: @MainActor () -> PlayerMediaFileVersion? = { [versions] in
            versions.knownRevision(for: descriptor).map { .init(descriptor: descriptor, revision: $0) }
        }
        let access = Playback.FileAccess(
            current: current,
            verify: { [files] in
                let file = await files.existingFile(descriptor)
                guard !Task.isCancelled, let version = current(), version.fileURL == file else { return nil }
                return version
            },
            isReadable: { [canReadVideo] in $0.generation != nil && canReadVideo($0.fileURL) },
            request: { [weak self, weak playback] in
                guard let self, self.playback === playback else { return false }
                return resolve(recheckingDisk: true)
            }
        )
        playback.handleVideoFile(event, using: access) { [weak self, weak playback] version in
            guard let self, self.playback === playback else { return }
            files.cancel()
            play(version)
        }
    }
}
