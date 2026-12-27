import Foundation

public nonisolated struct PlayerVideoInterruption: Equatable, Sendable {
    public let position: TimeInterval
    public let isStall: Bool

    public init(position: TimeInterval, isStall: Bool) {
        self.position = position.isFinite && position > 0 ? position : 0
        self.isStall = isStall
    }
}

public nonisolated struct PlayerMediaPlayback<Version: Equatable & Sendable>: Sendable {
    public enum Source: Equatable, Sendable {
        case local
        case waitingForFile
        case failed(UUID)
        case fallback(UUID)
        case remote(UUID)
        case interrupted(UUID, PlayerVideoInterruption)
    }

    public enum Decision: Equatable, Sendable {
        case play
        case keepRemote
        case skipFailedVersion
        case checkStall(at: TimeInterval)
    }

    private enum LocalFailure: Equatable, Sendable {
        case media(Version)
        case navigation(Version)
        case retryAllowed(Version)
        case retryExhausted(Version)
    }

    public private(set) var source = Source.local
    public private(set) var startTime: TimeInterval = 0
    private var failure: LocalFailure?

    public init() {}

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
        case .local, .waitingForFile, .failed: nil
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

    public mutating func waitForFile() {
        source = .waitingForFile
    }

    public mutating func offerRetry() -> UUID {
        let id = UUID()
        source = .failed(id)
        return id
    }

    public mutating func retry(_ id: UUID) -> Bool {
        guard source == .failed(id) else { return false }
        failure = nil
        source = .local
        return true
    }

    public mutating func beginFallback(_ selection: PlayerMediaSelection) -> PlayerMediaPresentation.Fallback {
        let fallback = PlayerMediaPresentation.Fallback(selection, startTime: startTime)
        source = fallback == .unavailable ? .waitingForFile : .fallback(UUID())
        return fallback
    }

    @discardableResult
    public mutating func fallbackPresented(_ id: UUID) -> Bool {
        guard source == .fallback(id) else { return false }
        if case let .navigation(version) = failure { failure = .retryAllowed(version) }
        source = .remote(id)
        startTime = 0
        return true
    }

    @discardableResult
    public mutating func interrupt(_ interruption: PlayerVideoInterruption, for id: UUID) -> Bool {
        guard remoteID == id else { return false }
        switch source {
        case .fallback where !interruption.isStall:
            if interruption.position > 0 { startTime = interruption.position }
        case .remote:
            startTime = interruption.position
        case let .interrupted(_, previous) where previous.isStall:
            startTime = interruption.position
        default:
            return false
        }
        source = .interrupted(id, interruption)
        return true
    }

    public mutating func beginLocal(_ version: Version? = nil) -> Decision {
        if isPlayingRemote { return .keepRemote }
        if let version, failedVersion == version { return .skipFailedVersion }
        if case let .interrupted(_, interruption) = source, interruption.isStall {
            return .checkStall(at: interruption.position)
        }
        return selectLocal()
    }

    public mutating func resolveStall(at position: TimeInterval?, preservingRemoteID: Bool = false) -> Decision {
        guard case let .interrupted(id, interruption) = source else { return .keepRemote }
        if interruption.isStall {
            guard let position else {
                source = .remote(preservingRemoteID ? id : UUID())
                startTime = 0
                return .keepRemote
            }
            startTime = position
        }
        return selectLocal()
    }

    private mutating func selectLocal() -> Decision {
        source = .local
        if failedVersion != nil { failure = nil }
        return .play
    }

    public mutating func localPresented() {
        guard source == .local else { return }
        failure = nil
        startTime = 0
    }

    public mutating func localFailed(_ version: Version, at position: TimeInterval? = nil) {
        failure = .media(version)
        if let position, position.isFinite, position > 0 { startTime = position }
    }

    public mutating func navigationFailed(_ version: Version) {
        failure = failure == .retryAllowed(version) ? .retryExhausted(version) : .navigation(version)
    }

    public mutating func resetNavigationRetry() {
        if case .media = failure { return }
        failure = nil
    }

    public mutating func invalidateFailedVersion() {
        failure = nil
    }
}
