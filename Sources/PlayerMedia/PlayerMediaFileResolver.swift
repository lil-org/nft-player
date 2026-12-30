import Foundation
import os

public nonisolated final class PlayerMediaFileLease: Sendable {
    private let action: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    public init(release: @escaping @Sendable () -> Void) {
        action = OSAllocatedUnfairLock(initialState: release)
    }

    public func release() {
        let release = action.withLock { pending in
            defer { pending = nil }
            return pending
        }
        release?()
    }

    deinit { release() }
}

@MainActor
public final class PlayerMediaFileResolver {
    public enum Policy: Equatable, Sendable {
        case cacheOnly
        case playbackWindow
        case download
    }

    public enum Failure: Equatable, Sendable {
        case transport
        case unavailable
        case retryExhausted
    }

    public enum Outcome: Equatable, Sendable {
        case ready(PlayerMediaFileRevision)
        case waiting
        case failed(Failure)
    }

    public typealias Lookup = @MainActor (PlayerMediaDescriptor) async -> URL?

    private struct PendingLookup {
        let policy: Policy
        let initialRevision: PlayerMediaFileRevision?
        var discarding: Bool
        let task: Task<Void, Never>
    }

    public let versions: PlayerMediaFileVersions
    private let existingFile: Lookup
    private let file: Lookup
    private let windowFailure: @MainActor (PlayerMediaDescriptor) -> Failure?
    private let discardFile: @MainActor (PlayerMediaFileVersion) async -> Void
    private let retainFile: @MainActor (PlayerMediaDescriptor) -> PlayerMediaFileLease?
    private var lease: PlayerMediaFileLease?
    private var descriptor: PlayerMediaDescriptor?
    private var pending: PendingLookup?
    private var recovery = PlayerMediaPresentation.Recovery.awaitingFile

    public var isResolving: Bool { pending != nil }

    public init(
        knownFile: @escaping @MainActor (PlayerMediaDescriptor) -> URL?,
        generation: @escaping @MainActor (URL) -> UInt64? = { _ in nil },
        existingFile: @escaping Lookup,
        file: @escaping Lookup,
        readVersion: @escaping PlayerMediaFileVersions.Read = PlayerMediaFileVersion.load,
        verifyMissingMetadata: Bool = false,
        windowFailure: @escaping @MainActor (PlayerMediaDescriptor) -> Failure? = { _ in nil },
        discardFile: @escaping @MainActor (PlayerMediaFileVersion) async -> Void = { _ in },
        retainFile: @escaping @MainActor (PlayerMediaDescriptor) -> PlayerMediaFileLease? = { _ in nil }
    ) {
        versions = PlayerMediaFileVersions(
            knownFile: knownFile, generation: generation, read: readVersion,
            existingFile: verifyMissingMetadata ? existingFile : nil
        )
        self.existingFile = existingFile
        self.file = file
        self.windowFailure = windowFailure
        self.retainFile = retainFile
        self.discardFile = discardFile
    }

    isolated deinit { cancel() }

    @discardableResult
    public func resolve(
        _ item: PlayerMediaDescriptor,
        policy: Policy,
        recheckingDisk: Bool = false,
        discarding failed: PlayerMediaFileVersion? = nil,
        completion: @escaping @MainActor (Outcome) -> Void
    ) -> Bool {
        if descriptor == item, let pending,
           (pending.policy == policy && pending.discarding)
            || (policy == .playbackWindow && pending.policy == .download) { return false }
        let discard = policy == .download && failed?.descriptor == item ? failed : nil
        if descriptor != item || discard != nil {
            reset()
            descriptor = item
        }
        let initialRevision = versions.knownRevision(for: item)
        let cached = recheckingDisk || discard != nil ? nil : initialRevision
        if let pending, pending.policy == policy,
           cached == nil || cached == pending.initialRevision { return false }
        pending?.task.cancel()
        if cached == nil, policy == .download, !recovery.beginDownload(for: item) {
            finish(.failed(.retryExhausted), completion)
            return false
        }
        if discard == nil, lease == nil { lease = retainFile(item) }
        if let cached {
            finish(.ready(cached), completion)
            return false
        }
        let lookup = policy == .download ? file : existingFile
        let task = Task { [weak self, discardFile] in
            guard !Task.isCancelled else { return }
            if let discard {
                await discardFile(discard)
                guard !Task.isCancelled else { return }
                self?.pending?.discarding = false
                self?.lease = self?.retainFile(item)
            }
            let url = await lookup(item)
            guard !Task.isCancelled, let self else { return }
            let indexed = recheckingDisk ? nil : versions.knownRevision(for: item)
            if let revision = indexed ?? url.map(versions.revision(at:)) {
                finish(.ready(revision), completion)
            } else if policy == .download {
                finish(.failed(windowFailure(item) ?? .unavailable), completion)
            } else if policy == .playbackWindow, let failure = windowFailure(item) {
                finish(.failed(failure), completion)
            } else {
                finish(.waiting, completion)
            }
        }
        pending = PendingLookup(
            policy: policy, initialRevision: initialRevision, discarding: discard != nil, task: task
        )
        return true
    }

    private func finish(_ outcome: Outcome, _ completion: (Outcome) -> Void) {
        pending = nil
        if case .ready = outcome { recovery.receivedFile() }
        else { lease = nil }
        completion(outcome)
    }

    public func finishPresentation(_ outcome: PlayerMediaPresentation.Outcome, for item: PlayerMediaDescriptor) {
        guard item == descriptor else { return }
        recovery.finish(outcome)
    }

    public func cancel() {
        pending?.task.cancel()
        pending = nil
        lease = nil
    }

    public func reset() {
        cancel()
        descriptor = nil
        recovery = .awaitingFile
    }
}
