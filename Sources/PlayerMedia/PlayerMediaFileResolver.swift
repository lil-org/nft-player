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
    public enum Policy {
        case cacheOnly
        case download
    }

    private enum Recovery {
        case awaitingFile
        case eligible
        case attempted
    }

    public typealias Lookup = @MainActor (PlayerMediaDescriptor) async -> URL?
    private let knownFile: @MainActor (PlayerMediaDescriptor) -> URL?
    private let existingFile: Lookup
    private let file: Lookup
    private let retainFile: @MainActor (PlayerMediaDescriptor) -> PlayerMediaFileLease?
    private var lease: PlayerMediaFileLease?
    private var descriptor: PlayerMediaDescriptor?
    private var pending: (policy: Policy, discarding: Bool, task: Task<Void, Never>)?
    private var recovery = Recovery.awaitingFile

    public init(
        knownFile: @escaping @MainActor (PlayerMediaDescriptor) -> URL?,
        existingFile: @escaping Lookup,
        file: @escaping Lookup,
        retainFile: @escaping @MainActor (PlayerMediaDescriptor) -> PlayerMediaFileLease? = { _ in nil }
    ) {
        self.knownFile = knownFile
        self.existingFile = existingFile
        self.file = file
        self.retainFile = retainFile
    }

    isolated deinit { cancel() }

    public func resolve(
        _ item: PlayerMediaDescriptor,
        policy: Policy,
        recheckingDisk: Bool = false,
        discard: (@MainActor () async -> Void)? = nil,
        completion: @escaping @MainActor (URL?) -> Void
    ) {
        if descriptor == item, pending?.policy == policy, pending?.discarding == true { return }
        if descriptor != item || discard != nil {
            reset()
            descriptor = item
        }
        let cached = recheckingDisk || discard != nil ? nil : knownFile(item)
        guard cached != nil || pending?.policy != policy else { return }
        pending?.task.cancel()
        if cached == nil, policy == .download, case .animatedImage = item.media {
            guard recovery != .attempted else { return finish(nil, completion) }
            if recovery == .eligible { recovery = .attempted }
        }
        if discard == nil, lease == nil { lease = retainFile(item) }
        if let cached { return finish(cached, completion) }
        let lookup = policy == .download ? file : existingFile
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            if let discard {
                await discard()
                guard !Task.isCancelled else { return }
                self?.pending?.discarding = false
                self?.lease = self?.retainFile(item)
            }
            let url = await lookup(item)
            guard !Task.isCancelled, let self else { return }
            finish(recheckingDisk ? url : knownFile(item) ?? url, completion)
        }
        pending = (policy, discard != nil, task)
    }

    private func finish(_ url: URL?, _ completion: (URL?) -> Void) {
        pending = nil
        if url == nil { lease = nil }
        else if recovery == .awaitingFile { recovery = .eligible }
        completion(url)
    }

    public func didPresent() { recovery = .eligible }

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
