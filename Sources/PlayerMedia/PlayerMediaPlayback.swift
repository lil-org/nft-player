import Foundation

public nonisolated enum PlayerMediaFailure: Equatable, Sendable {
    case navigation
    case media(position: TimeInterval? = nil)
}

@MainActor
public protocol PlayerVideoObserving: AnyObject {
    func observeVideoFailure(includingStalls: Bool, _ onFailure: @escaping @MainActor (PlayerVideoInterruption) -> Void)
    func checkVideoStall(at position: TimeInterval, completion: @escaping @MainActor (TimeInterval?) -> Void)
}

public nonisolated struct PlayerVideoInterruption: Equatable, Sendable {
    public let position: TimeInterval
    public let isStall: Bool

    public init(position: TimeInterval, isStall: Bool) {
        self.position = position.isFinite && position > 0 ? position : 0
        self.isStall = isStall
    }
}

@MainActor
public final class PlayerMediaPlayback<Version: Equatable & Sendable> {
    public typealias StallCheck = @MainActor (@escaping @MainActor (TimeInterval?) -> Void) -> Void

    public enum Observation {
        case oneShot
        case continuous
    }

    public enum Source: Equatable, Sendable {
        case local
        case waitingForFile
        case retryingFile
        case failed(UUID)
        case fallback(UUID)
        case remote(UUID)
        case interrupted(UUID, PlayerVideoInterruption)
    }

    public enum Replacement: Equatable, Sendable {
        case play(Version)
        case ignore
        case resumed
        case unavailable
    }

    public enum LocalFailurePolicy: Sendable {
        case allowFallback
        case preferRetry
        case cacheOnly
    }

    public enum RecoveryEvent: Sendable {
        case local(
            Version, failure: PlayerMediaFailure, replacement: PlayerMediaFileRevision?,
            policy: LocalFailurePolicy = .allowFallback
        )
        case fileUnavailable
        case fallbackFailed(UUID, position: TimeInterval = 0, filePending: Bool = false)
        case fallbackStalled(UUID, position: TimeInterval = 0, check: StallCheck? = nil)
        case replacementUnavailable(keepStream: Bool)
    }

    public enum Recovery: Equatable, Sendable {
        case ignore
        case replacement(PlayerMediaFileRevision)
        case fallback(UUID, PlayerMediaPresentation.Fallback)
        case waitForFile
        case resolveInterruption
        case retry(UUID)
    }

    public enum VideoFileEvent {
        case available
        case evicted
        case resolved(Version)
    }

    public struct FileAccess {
        let current: @MainActor () -> Version?
        let verify: @MainActor () async -> Version?
        let isReadable: @MainActor (Version) -> Bool
        let request: @MainActor () -> Bool

        public init(
            current: @escaping @MainActor () -> Version?,
            verify: @escaping @MainActor () async -> Version?,
            isReadable: @escaping @MainActor (Version) -> Bool,
            request: @escaping @MainActor () -> Bool
        ) {
            self.current = current
            self.verify = verify
            self.isReadable = isReadable
            self.request = request
        }
    }

    private enum LocalFailure: Equatable, Sendable {
        case media(Version)
        case navigation(Version)
        case retryAllowed(Version)
        case retryExhausted(Version)
    }

    private enum EvictionRetry {
        case inactive, available, requested
    }

    private let observation: Observation
    public private(set) var source = Source.local {
        didSet {
            cancelCheck()
            sourceGeneration &+= 1
            if source == .local {
                availabilityLookup?.cancel()
                availabilityLookup = nil
            }
            videoObservation = nil
            stallCheck = nil
            streamRetry = nil
            evictionRetry = .inactive
        }
    }
    public private(set) var startTime: TimeInterval = 0
    private var failure: LocalFailure?
    private var videoObservation: UUID?
    private var sourceGeneration: UInt = 0
    private var availabilityLookup: Task<Void, Never>?
    private var stallCheck: StallCheck?
    private var pendingCheck: UUID?
    private var verification: Task<Void, Never>?
    private var streamRetry: UUID?
    private var evictionRetry = EvictionRetry.inactive

    public init(observation: Observation = .oneShot) {
        self.observation = observation
    }

    isolated deinit {
        verification?.cancel()
        availabilityLookup?.cancel()
    }

    public var failedVersion: Version? {
        switch failure {
        case let .media(version), let .navigation(version), let .retryExhausted(version): version
        case .retryAllowed, nil: nil
        }
    }

    public var versionToDiscard: Version? {
        guard case let .media(version) = failure else { return nil }
        return version
    }

    public var remoteID: UUID? {
        switch source {
        case let .fallback(id), let .remote(id), let .interrupted(id, _): id
        case .local, .waitingForFile, .retryingFile, .failed: nil
        }
    }

    public var isRemote: Bool {
        switch source {
        case .fallback, .remote: true
        default: false
        }
    }

    public var isPlayingRemote: Bool {
        if case .remote = source { return true }
        return false
    }

    public var isStalled: Bool { stallCheck != nil }

    public var needsLocalPlayback: Bool {
        switch source {
        case .local: true
        case let .interrupted(_, interruption): !interruption.isStall
        default: false
        }
    }

    public var shouldRecheckDisk: Bool {
        isRemote || isStalled || evictionRetry == .requested
    }

    public func offerRetry(whileStreaming: Bool = false) -> UUID {
        let id = UUID()
        if whileStreaming, remoteID != nil {
            streamRetry = id
        } else {
            source = .failed(id)
        }
        return id
    }

    @discardableResult
    public func retry(_ id: UUID, waitingForFile: Bool = false, resolve: (Version?) -> Void = { _ in }) -> Bool {
        guard source == .failed(id) || streamRetry == id else { return false }
        let discard = versionToDiscard
        failure = waitingForFile ? discard.map(LocalFailure.media) : nil
        source = waitingForFile ? .retryingFile : .local
        resolve(discard)
        return true
    }

    public func resumeStream(insteadOfRetrying id: UUID) -> Bool {
        guard streamRetry == id, isStalled else { return false }
        resumeStream()
        return true
    }

    public func recover(_ event: RecoveryEvent, for selection: PlayerMediaSelection) -> Recovery {
        switch event {
        case let .local(version, failure, replacement, policy):
            guard source == .local else { return .ignore }
            switch failure {
            case .navigation: navigationFailed(version)
            case let .media(position): localFailed(version, at: position)
            }
            if let replacement { return .replacement(replacement) }
            switch policy {
            case .cacheOnly: return .ignore
            case .preferRetry: return .retry(offerRetry())
            case .allowFallback: break
            }
        case .fileUnavailable:
            switch source {
            case .fallback, .remote, .failed: return .ignore
            case .interrupted: return observation == .continuous ? .ignore : .resolveInterruption
            case .waitingForFile: return .retry(offerRetry())
            case .local, .retryingFile: break
            }
        case let .fallbackStalled(id, position, check):
            guard selection.mediaKind == .video else { return .ignore }
            if observation == .oneShot {
                guard source == .fallback(id), streamRetry == nil else { return .ignore }
                return .retry(offerRetry(whileStreaming: true))
            }
            let stall = PlayerVideoInterruption(position: position, isStall: true)
            return interrupt(stall, for: id, check: check) ? .resolveInterruption : .ignore
        case let .fallbackFailed(id, position, filePending):
            if observation == .continuous, selection.mediaKind == .video {
                let error = PlayerVideoInterruption(position: position, isStall: false)
                return interrupt(error, for: id) ? .resolveInterruption : .ignore
            }
            let activeImage = selection.mediaKind == .image && observation == .continuous && source == .remote(id)
            guard source == .fallback(id) || activeImage else { return .ignore }
            if filePending || activeImage {
                source = .waitingForFile
                return filePending ? .waitForFile : .resolveInterruption
            }
            return .retry(offerRetry())
        case let .replacementUnavailable(keepStream):
            switch source {
            case .local:
                guard failedVersion != nil else { return .ignore }
            case .waitingForFile, .retryingFile, .interrupted:
                return .retry(offerRetry(whileStreaming: keepStream && isStalled))
            case .fallback, .remote, .failed: return .ignore
            }
        }
        let fallback = beginFallback(selection)
        guard let id = remoteID else { return .retry(offerRetry()) }
        return .fallback(id, fallback)
    }

    public func beginFallback(_ selection: PlayerMediaSelection) -> PlayerMediaPresentation.Fallback {
        let fallback = PlayerMediaPresentation.Fallback(selection, startTime: startTime)
        source = fallback == .unavailable ? .waitingForFile : .fallback(UUID())
        return fallback
    }

    @discardableResult
    public func fallbackPresented(_ id: UUID) -> Bool {
        guard source == .fallback(id) else { return false }
        if case let .navigation(version) = failure { failure = .retryAllowed(version) }
        source = .remote(id)
        startTime = 0
        return true
    }

    public func observeVideo(
        on renderer: any PlayerVideoObserving,
        interrupted: @escaping @MainActor (PlayerVideoInterruption) -> Void
    ) {
        guard observation == .oneShot, source == .local || isPlayingRemote || isStalled else { return }
        let token = UUID()
        videoObservation = token
        let id = remoteID
        let includingStalls = isPlayingRemote
        renderer.observeVideoFailure(includingStalls: includingStalls) { [weak self, weak renderer] event in
            guard let self, let renderer, videoObservation == token, !event.isStall || includingStalls else { return }
            videoObservation = nil
            if let id {
                guard interrupt(event, for: id, check: { [weak renderer] finish in
                    guard let renderer else { return finish(nil) }
                    renderer.checkVideoStall(at: event.position, completion: finish)
                }) else { return }
                if event.isStall { observeVideo(on: renderer, interrupted: interrupted) }
            }
            interrupted(event)
        }
    }

    @discardableResult
    public func interrupt(_ interruption: PlayerVideoInterruption, for id: UUID, check: StallCheck? = nil) -> Bool {
        guard remoteID == id, !interruption.isStall || check != nil else { return false }
        switch source {
        case .fallback where interruption.isStall:
            guard observation == .continuous else { return false }
            cancelCheck()
            evictionRetry = .available
            return true
        case .fallback:
            if interruption.position > 0 { startTime = interruption.position }
        case .remote:
            startTime = interruption.position
        case let .interrupted(_, previous) where previous.isStall:
            guard !interruption.isStall || observation == .continuous else { return false }
            startTime = interruption.position
        default:
            return false
        }
        source = .interrupted(id, interruption)
        evictionRetry = .available
        if interruption.isStall { stallCheck = check }
        return true
    }

    private func cancelCheck() {
        pendingCheck = nil
        verification?.cancel()
        verification = nil
    }

    public func retryEvictedFile(_ request: () -> Bool) {
        guard evictionRetry == .available else { return }
        evictionRetry = .requested
        if !request(), evictionRetry == .requested { evictionRetry = .available }
    }

    public func handleVideoFile(
        _ event: VideoFileEvent, using files: FileAccess,
        play: @escaping @MainActor (Version) -> Void
    ) {
        guard !isPlayingRemote else { return }
        let select: @MainActor (Replacement) -> Void = { result in
            if case let .play(version) = result { play(version) }
        }
        switch event {
        case let .resolved(version):
            replace(with: version, validating: files, completion: select)
        case .evicted:
            if failedVersion != nil, files.current() == nil { retryEvictedFile(files.request) }
        case .available:
            if let current = files.current() {
                replace(with: current, validating: files, completion: select)
                return
            }
            availabilityLookup?.cancel()
            availabilityLookup = Task { [weak self, sourceGeneration] in
                guard !Task.isCancelled else { return }
                let verified = await files.verify()
                guard let self, !Task.isCancelled else { return }
                availabilityLookup = nil
                if let verified {
                    replace(with: verified, validating: files, completion: select)
                } else if case .interrupted = source, self.sourceGeneration == sourceGeneration, files.current() == nil {
                    replace(with: nil, validating: files, completion: select)
                }
            }
        }
    }

    public func replace(
        with candidate: Version?,
        validating files: FileAccess? = nil,
        waitForFileOnStall: Bool = false,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        completion: @escaping @MainActor (Replacement) -> Void
    ) {
        guard isCurrent() else { return }
        guard !isPlayingRemote else { return completion(.ignore) }
        let rejected = candidate != nil && candidate == failedVersion
        if rejected, source == .waitingForFile || source == .retryingFile {
            return completion(.unavailable)
        }
        if files != nil, pendingCheck != nil, isStalled || rejected { return }
        if files == nil { cancelCheck() }
        if rejected, let files {
            if evictionRetry != .inactive { verify(files, isCurrent: isCurrent, completion: completion) }
            return
        }
        let version = rejected ? nil : candidate
        if isStalled {
            if waitForFileOnStall, version == nil { return completion(.ignore) }
            confirmStall(isCurrent: isCurrent, completion: completion) { [weak self] position in
                guard let self else { return }
                if let files {
                    verify(files, isCurrent: isCurrent, completion: completion)
                } else {
                    startTime = position
                    select(version, completion: completion)
                }
            }
        } else if version == nil, let files {
            retryEvictedFile(files.request)
        } else {
            select(version, files: files, completion: completion)
        }
    }

    private func verify(
        _ files: FileAccess,
        isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (Replacement) -> Void
    ) {
        let id = UUID()
        pendingCheck = id
        verification = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let verified = await files.verify()
            guard let self, pendingCheck == id else { return }
            pendingCheck = nil
            verification = nil
            guard isCurrent() else { return }
            guard let verified else { return retryEvictedFile(files.request) }
            guard verified != failedVersion else { return }
            guard isStalled else { return select(verified, files: files, completion: completion) }
            confirmStall(isCurrent: isCurrent, completion: completion) { [weak self] position in
                guard let self else { return }
                guard let current = files.current() else { return retryEvictedFile(files.request) }
                guard current == verified else {
                    return replace(with: current, validating: files, isCurrent: isCurrent, completion: completion)
                }
                startTime = position
                select(verified, files: files, completion: completion)
            }
        }
    }

    private func confirmStall(
        isCurrent: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (Replacement) -> Void,
        stalled: @escaping @MainActor (TimeInterval) -> Void
    ) {
        let id = UUID()
        pendingCheck = id
        stallCheck? { [weak self] position in
            guard let self, pendingCheck == id else { return }
            pendingCheck = nil
            guard isCurrent() else { return }
            guard let position else {
                resumeStream()
                return completion(.resumed)
            }
            stalled(position)
        }
    }

    private func resumeStream() {
        guard let id = remoteID else { return }
        source = .remote(observation == .continuous ? id : UUID())
        startTime = 0
    }

    private func select(
        _ version: Version?, files: FileAccess? = nil, completion: (Replacement) -> Void
    ) {
        guard let version else {
            if case .interrupted = source { return completion(.unavailable) }
            return completion(.ignore)
        }
        if remoteID != nil, let files, !files.isReadable(version) {
            if evictionRetry == .inactive { evictionRetry = .available }
            return retryEvictedFile(files.request)
        }
        guard beginLocal() else { return completion(.ignore) }
        completion(.play(version))
    }

    public func beginLocal(_ version: Version? = nil) -> Bool {
        guard !isPlayingRemote else { return false }
        if let version, version == failedVersion, !isRemote { return false }
        source = .local
        if failedVersion != nil { failure = nil }
        return true
    }

    public func localPresented() {
        guard source == .local else { return }
        failure = nil
        startTime = 0
    }

    public func localFailed(_ version: Version, at position: TimeInterval? = nil) {
        failure = .media(version)
        if let position, position.isFinite, position > 0 { startTime = position }
    }

    public func navigationFailed(_ version: Version) {
        failure = failure == .retryAllowed(version) ? .retryExhausted(version) : .navigation(version)
    }

    public func resetNavigationRetry() {
        if case .media = failure { return }
        failure = nil
    }

    public func invalidateFailedVersion() {
        failure = nil
    }
}
