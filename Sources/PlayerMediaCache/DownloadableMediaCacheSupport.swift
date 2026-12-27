// ∅ 2026 lil org

import Foundation
import PlayerMedia

#if os(macOS)
import AppKit
public typealias DownloadableMediaImage = NSImage
#else
import UIKit
public typealias DownloadableMediaImage = UIImage
#endif

public nonisolated enum DownloadableMediaImagePolicy: Sendable {
    case foreground, preservingPrefetch, localOnly
}

nonisolated struct DownloadableMediaPendingQueue {
    struct Entry {
        let key: String
        let descriptor: PlayerMediaDescriptor
    }

    enum Position {
        case front
        case back
    }

    private(set) var entries = [Entry]()
    private var keys = Set<String>()

    func contains(_ key: String) -> Bool {
        keys.contains(key)
    }

    mutating func promote(_ key: String) {
        guard keys.contains(key), entries.first?.key != key,
              let index = entries.firstIndex(where: { $0.key == key }) else { return }
        let entry = entries.remove(at: index)
        entries.insert(entry, at: 0)
    }

    @discardableResult
    mutating func enqueue(
        _ descriptor: PlayerMediaDescriptor,
        forKey key: String,
        at position: Position
    ) -> Bool {
        let inserted = keys.insert(key).inserted
        if !inserted {
            guard position == .front else { return false }
            entries.removeAll { $0.key == key }
        }
        let entry = Entry(key: key, descriptor: descriptor)
        switch position {
        case .front:
            entries.insert(entry, at: 0)
        case .back:
            entries.append(entry)
        }
        return inserted
    }

    @discardableResult
    mutating func remove(forKey key: String) -> Entry? {
        guard keys.contains(key),
              let index = entries.firstIndex(where: { $0.key == key }) else {
            return nil
        }
        keys.remove(key)
        return entries.remove(at: index)
    }

    @discardableResult
    mutating func removeAll(where shouldRemove: (Entry) -> Bool) -> [Entry] {
        var removed = [Entry]()
        var retained = [Entry]()
        for entry in entries {
            if shouldRemove(entry) {
                removed.append(entry)
                keys.remove(entry.key)
            } else {
                retained.append(entry)
            }
        }
        entries = retained
        return removed
    }

    mutating func reorder(
        priorityKeys: Set<String>,
        preferredKeys: [String]
    ) {
        guard !entries.isEmpty else { return }
        var remaining = Dictionary(uniqueKeysWithValues: entries.map {
            ($0.key, $0)
        })
        var reordered = [Entry]()

        func append(forKey key: String) {
            guard let entry = remaining.removeValue(forKey: key) else { return }
            reordered.append(entry)
        }

        for entry in entries where priorityKeys.contains(entry.key) {
            append(forKey: entry.key)
        }
        preferredKeys.forEach { append(forKey: $0) }
        entries.forEach { append(forKey: $0.key) }
        entries = reordered
    }
}

public nonisolated enum DownloadableMediaImageDecodeVariant: Hashable, Sendable {
    case full
    case playbackPreview
    case downsampled(maxPixelWidth: Int)

    public var normalized: Self {
        switch self {
        case .full, .playbackPreview:
            return self
        case let .downsampled(maxPixelWidth):
            return .downsampled(maxPixelWidth: max(maxPixelWidth, 1))
        }
    }

    var cacheKeyComponent: String {
        switch normalized {
        case .full:
            return "full"
        case .playbackPreview:
            return "playback-preview"
        case let .downsampled(maxPixelWidth):
            return "downsampled-\(maxPixelWidth)"
        }
    }

    func cacheKey(forMediaKey mediaKey: String) -> String {
        "\(mediaKey)|decode|\(cacheKeyComponent)"
    }

    public func satisfies(_ requestedVariant: Self) -> Bool {
        switch (normalized, requestedVariant.normalized) {
        case (.full, _):
            return true
        case (.playbackPreview, .playbackPreview):
            return true
        case (.playbackPreview, _), (.downsampled, .full), (.downsampled, .playbackPreview):
            return false
        case let (
            .downsampled(maxPixelWidth: availableWidth),
            .downsampled(maxPixelWidth: requestedWidth)
        ):
            return availableWidth >= requestedWidth
        }
    }

    static func higherPriority(_ lhs: Self, _ rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.full, .full), (.playbackPreview, .playbackPreview): return false
        case (.full, _), (.playbackPreview, .downsampled): return true
        case (_, .full), (.downsampled, .playbackPreview): return false
        case let (.downsampled(left), .downsampled(right)): return left > right
        }
    }
}

@_spi(Testing) public nonisolated struct DownloadableMediaCacheLayout: Sendable {
    static let webViewHTMLDirectoryName = "_WebViewHTML"
    static let downloadedMediaMetadataFileSuffix = ".metadata.json"
    static let fileRemovalTombstonePrefix = ".nft-player-removing-"
    static let fileRemovalTrashDirectoryName = ".FileRemovalTrash"

    public let cacheRoot: URL
    public let stagingRoot: URL

    public init(cacheRoot: URL, stagingRoot: URL) {
        self.cacheRoot = cacheRoot
        self.stagingRoot = stagingRoot
    }

    public static var live: Self {
        let fileManager = FileManager.default
        let applicationSupportDirectory = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return Self(
            cacheRoot: applicationSupportDirectory.appendingPathComponent(
                "DownloadableTokenMedia",
                isDirectory: true
            ),
            stagingRoot: fileManager.temporaryDirectory.appendingPathComponent(
                "DownloadableTokenMedia",
                isDirectory: true
            )
        )
    }

    var webViewHTMLDirectoryURL: URL {
        cacheRoot.appendingPathComponent(
            Self.webViewHTMLDirectoryName,
            isDirectory: true
        )
    }

    var webViewReadAccessURL: URL {
        cacheRoot
    }

    var fileRemovalTrashDirectoryURL: URL {
        cacheRoot.appendingPathComponent(
            Self.fileRemovalTrashDirectoryName,
            isDirectory: true
        )
    }

    public func location(
        for descriptor: PlayerMediaDescriptor
    ) -> DownloadableMediaDiskLocation {
        let directoryURL = collectionDirectory(
            collectionId: descriptor.collectionId
        )
        let mediaFileName = fileName(for: descriptor)
        return DownloadableMediaDiskLocation(
            key: cacheKey(for: descriptor),
            descriptor: descriptor,
            collectionDirectoryURL: directoryURL,
            mediaURL: directoryURL.appendingPathComponent(mediaFileName),
            metadataURL: directoryURL.appendingPathComponent(
                Self.metadataFileName(forFileName: mediaFileName)
            )
        )
    }

    public func cacheKey(
        for descriptor: PlayerMediaDescriptor
    ) -> String {
        "\(descriptor.collectionId)|\(descriptor.tokenIndex)|\(descriptor.tokenId)|\(sourceURLHash(for: descriptor))|\(descriptor.fileExtension)"
    }

    func sharesDirectory(_ first: String, _ second: String) -> Bool {
        first == second || safePathComponent(first) == safePathComponent(second)
    }

    public func collectionDirectory(collectionId: String) -> URL {
        cacheRoot.appendingPathComponent(
            safePathComponent(collectionId),
            isDirectory: true
        )
    }

    func fileNames(
        for descriptor: PlayerMediaDescriptor
    ) -> [String] {
        let mediaFileName = fileName(for: descriptor)
        return [
            mediaFileName,
            Self.metadataFileName(forFileName: mediaFileName),
        ]
    }

    public func diskPaths(
        for descriptor: PlayerMediaDescriptor
    ) -> [String] {
        let location = location(for: descriptor)
        return [location.mediaURL, location.metadataURL].map(diskPath(for:))
    }

    func diskPath(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    func tokenIndex(forMediaURL mediaURL: URL) -> Int? {
        let fileName = mediaURL.lastPathComponent
        guard let separator = fileName.firstIndex(of: "-"),
              separator != fileName.startIndex,
              fileName.index(after: separator) != fileName.endIndex else {
            return nil
        }
        let tokenIndex = fileName[..<separator]
        guard tokenIndex.utf8.allSatisfy({ (48...57).contains($0) }) else {
            return nil
        }
        return Int(tokenIndex)
    }

    private func fileName(
        for descriptor: PlayerMediaDescriptor
    ) -> String {
        let paddedIndex = String(format: "%06d", descriptor.tokenIndex)
        return "\(paddedIndex)-\(safePathComponent(descriptor.tokenId))-\(sourceURLHash(for: descriptor)).\(descriptor.fileExtension)"
    }

    private static func metadataFileName(forFileName fileName: String) -> String {
        "\(fileName)\(downloadedMediaMetadataFileSuffix)"
    }

    private func safePathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-_")
        )
        return String(value.unicodeScalars.map {
            allowed.contains($0) ? Character($0) : "-"
        })
    }

    private func sourceURLHash(
        for descriptor: PlayerMediaDescriptor
    ) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in descriptor.url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

nonisolated enum DownloadableMediaFileState {
    case missing, available, blocked
}

nonisolated enum DownloadableMediaFileOrigin: Sendable {
    case cachedFile, freshDownload
}

@_spi(Testing) public nonisolated struct DownloadableMediaDiskLocation: Hashable, Sendable {
    public let key: String
    public let descriptor: PlayerMediaDescriptor
    public let collectionDirectoryURL: URL
    public let mediaURL: URL
    public let metadataURL: URL

    var mediaPath: String { mediaURL.standardizedFileURL.path }
}

nonisolated struct DownloadableMediaFileAvailability: Sendable {
    let checkedKeys: Set<String>
    let availableKeys: Set<String>

    func hasFile(forKey key: String) -> Bool? {
        checkedKeys.contains(key) ? availableKeys.contains(key) : nil
    }
}

nonisolated struct DownloadableMediaFileIndex {
    private let layout: DownloadableMediaCacheLayout
    private var urlsByKey = [String: URL]()
    private var keysByPath = [String: Set<String>]()

    init(layout: DownloadableMediaCacheLayout) {
        self.layout = layout
    }

    subscript(key: String) -> URL? {
        get { urlsByKey[key] }
        set {
            let previous = urlsByKey[key]
            guard previous != newValue else { return }
            if let previous {
                let path = layout.diskPath(for: previous)
                keysByPath[path]?.remove(key)
                if keysByPath[path]?.isEmpty == true { keysByPath[path] = nil }
            }
            urlsByKey[key] = newValue
            if let newValue {
                keysByPath[layout.diskPath(for: newValue), default: []].insert(key)
            }
        }
    }

    func url(forPath path: String) -> URL? {
        guard let key = keysByPath[path]?.first else { return nil }
        return urlsByKey[key]
    }

    mutating func removeAll(forPath path: String) {
        guard let keys = keysByPath.removeValue(forKey: path) else { return }
        for key in keys { urlsByKey[key] = nil }
    }
}

@_spi(Testing) public nonisolated struct DownloadableMediaDownloadRequest: Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let priority: Float
    public let stagingRoot: URL
}

@_spi(Testing) public nonisolated enum DownloadableMediaDownloadFailure: Sendable {
    case cancelled
    case transport
    case invalidResponse
    case staging
}

@_spi(Testing) public nonisolated enum DownloadableMediaDownloadResult: Sendable {
    case success(stagedURL: URL, sourceURL: URL)
    case failure(DownloadableMediaDownloadFailure)
}

@_spi(Testing) public nonisolated final class DownloadableMediaImageDecodeGeneration:
    @unchecked Sendable {

    private enum State: Equatable {
        case pending
        case decoding
        case invalidated
    }

    private let lock = NSLock()
    private var state = State.pending

    public init() {}

    public func beginIfCurrent() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .decoding
            return true
        }
    }

    public func invalidateIfPending() -> Bool {
        lock.withLock {
            guard state == .pending else { return false }
            state = .invalidated
            return true
        }
    }

    public func invalidate() {
        lock.withLock {
            state = .invalidated
        }
    }
}

@_spi(Testing) public nonisolated struct DownloadableMediaDecodedImageTransfer:
    @unchecked Sendable {
    public let image: DownloadableMediaImage?
    public let variant: DownloadableMediaImageDecodeVariant?

    public init(
        image: DownloadableMediaImage?,
        variant: DownloadableMediaImageDecodeVariant? = nil
    ) {
        self.image = image
        self.variant = variant?.normalized
    }
}

public nonisolated struct DownloadableMediaImageEntry: @unchecked Sendable {
    public let image: DownloadableMediaImage
    public let variant: DownloadableMediaImageDecodeVariant

    public init(image: DownloadableMediaImage, variant: DownloadableMediaImageDecodeVariant) {
        self.image = image
        self.variant = variant
    }
}

public nonisolated struct DownloadableMediaCacheDecodedImageAvailability:
    Equatable, Sendable {
    public let collectionId: String
    public let tokenIndex: Int

    @_spi(Testing) public init(collectionId: String, tokenIndex: Int) {
        self.collectionId = collectionId
        self.tokenIndex = tokenIndex
    }
}

public typealias DownloadableMediaFileLease = PlayerMediaFileLease

nonisolated final class DownloadableMediaAsyncRequest<Value: Sendable>:
    @unchecked Sendable {

    private enum State {
        case pending
        case completed(Value, cancelled: Bool)
    }

    private let lock = NSLock()
    private var state = State.pending
    private var continuation: CheckedContinuation<Value, Never>?
    private var cancellation: (@MainActor @Sendable () -> Void)?

    var isCancelled: Bool {
        lock.withLock {
            if case .completed(_, cancelled: true) = state { return true }
            return false
        }
    }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let completed = lock.withLock { () -> (Bool, Value?) in
                switch state {
                case .pending:
                    self.continuation = continuation
                    return (false, nil)
                case let .completed(value, _):
                    return (true, value)
                }
            }
            if completed.0 {
                continuation.resume(returning: completed.1!)
            }
        }
    }

    func installCancellation(
        _ cancellation: @escaping @MainActor @Sendable () -> Void
    ) {
        let shouldCancel = lock.withLock {
            switch state {
            case .pending:
                self.cancellation = cancellation
                return false
            case let .completed(_, cancelled):
                return cancelled
            }
        }
        if shouldCancel {
            Task { @MainActor in
                cancellation()
            }
        }
    }

    func finish(_ value: Value) {
        complete(value, cancelled: false)
    }

    func cancel(returning value: Value) {
        complete(value, cancelled: true)
    }

    private func complete(_ value: Value, cancelled: Bool) {
        let completion = lock.withLock { () -> (
            CheckedContinuation<Value, Never>?,
            (@MainActor @Sendable () -> Void)?
        )? in
            guard case .pending = state else { return nil }
            state = .completed(value, cancelled: cancelled)
            let continuation = self.continuation
            self.continuation = nil
            let cancellation = cancelled ? self.cancellation : nil
            self.cancellation = nil
            return (continuation, cancellation)
        }
        guard let completion else { return }
        if let cancellation = completion.1 {
            Task { @MainActor in
                cancellation()
            }
        }
        completion.0?.resume(returning: value)
    }
}

nonisolated final class DownloadableMediaFileRemovalToken:
    @unchecked Sendable {

    private enum RemovalClaim {
        case claimed(URL)
        case notRemoved
        case cancelled
    }

    enum RemovalResult: Equatable, Sendable {
        case removed
        case stagedForCleanup
        case notRemoved
        case cancelled

        var removedFromCache: Bool {
            self == .removed || self == .stagedForCleanup
        }

        var freedStorage: Bool {
            self == .removed
        }
    }

    struct PairRemovalResult: Equatable, Sendable {
        let primary: RemovalResult
        let sidecar: RemovalResult?
    }

    private let lock = NSLock()
    private let tombstoneDirectoryURL: URL?
    private let expectedVersion: PlayerMediaFileVersion?
    private let willClaimRemoval: @Sendable () -> Void
    private let didClaimRemoval: @Sendable () -> Void
    private let removeItem: @Sendable (URL) throws -> Void
    private var isCancelled = false

    init(
        tombstoneDirectoryURL: URL? = nil,
        expectedVersion: PlayerMediaFileVersion? = nil,
        willClaimRemoval: @escaping @Sendable () -> Void = {},
        didClaimRemoval: @escaping @Sendable () -> Void = {},
        removeItem: @escaping @Sendable (URL) throws -> Void = {
            try FileManager.default.removeItem(at: $0)
        }
    ) {
        self.tombstoneDirectoryURL = tombstoneDirectoryURL
        self.expectedVersion = expectedVersion
        self.willClaimRemoval = willClaimRemoval
        self.didClaimRemoval = didClaimRemoval
        self.removeItem = removeItem
    }

    var isActive: Bool {
        lock.withLock { !isCancelled }
    }

    func cancel() {
        lock.withLock { isCancelled = true }
    }

    func removeIfActive(
        at url: URL,
        onCleanupFailure: (URL) -> Void = { _ in }
    ) -> RemovalResult {
        switch claimRemoval(at: url) {
        case let .claimed(tombstoneURL):
            do {
                try removeItem(tombstoneURL)
                return .removed
            } catch {
                onCleanupFailure(tombstoneURL)
                return .stagedForCleanup
            }
        case .notRemoved:
            return .notRemoved
        case .cancelled:
            return .cancelled
        }
    }

    func removePairIfActive(
        primaryURL: URL,
        sidecarURL: URL?,
        onCleanupFailure: (URL) -> Void = { _ in }
    ) -> PairRemovalResult {
        let primaryResult = removeIfActive(at: primaryURL, onCleanupFailure: onCleanupFailure)
        guard primaryResult.removedFromCache, let sidecarURL else {
            return PairRemovalResult(primary: primaryResult, sidecar: nil)
        }
        return PairRemovalResult(
            primary: primaryResult,
            sidecar: removeIfActive(at: sidecarURL, onCleanupFailure: onCleanupFailure)
        )
    }

    private func matches(_ version: PlayerMediaFileVersion, at url: URL) -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              values.fileSize != nil || values.contentModificationDate != nil else { return false }
        return values.fileSize == version.fileSize && values.contentModificationDate == version.contentModificationDate
    }

    private func claimRemoval(at url: URL) -> RemovalClaim {
        lock.withLock {
            guard !isCancelled else { return .cancelled }
            willClaimRemoval()
            defer { didClaimRemoval() }
            let directoryURL = tombstoneDirectoryURL
                ?? url.deletingLastPathComponent()
            let tombstoneURL = directoryURL.appendingPathComponent(
                DownloadableMediaCacheLayout.fileRemovalTombstonePrefix
                    + UUID().uuidString
            )
            let expected = expectedVersion?.fileURL == url ? expectedVersion : nil
            if let expected {
                guard matches(expected, at: url) else { return .notRemoved }
                guard !Task.isCancelled else { return .cancelled }
            }
            do {
                try FileManager.default.moveItem(at: url, to: tombstoneURL)
                if let expected, Task.isCancelled || !matches(expected, at: tombstoneURL) {
                    try FileManager.default.moveItem(at: tombstoneURL, to: url)
                    return Task.isCancelled ? .cancelled : .notRemoved
                }
                return .claimed(tombstoneURL)
            } catch {
                return .notRemoved
            }
        }
    }
}

@_spi(Testing) public protocol DownloadableMediaDownloading: Actor {
    func download(
        _ request: DownloadableMediaDownloadRequest
    ) async -> DownloadableMediaDownloadResult
    func setPriority(
        _ priority: Float,
        for requestID: UUID,
        revision: UInt64
    )
    func cancel(requestID: UUID)
    func cancelAll()
}

@_spi(Testing) public protocol DownloadableMediaImageDecoding: Actor {
    func decode(
        at fileURL: URL,
        generation: DownloadableMediaImageDecodeGeneration
    ) async -> DownloadableMediaDecodedImageTransfer?
}

@_spi(Testing) public protocol DownloadableMediaVariantImageDecoding:
    DownloadableMediaImageDecoding {
    func decode(
        at fileURL: URL,
        variant: DownloadableMediaImageDecodeVariant,
        generation: DownloadableMediaImageDecodeGeneration
    ) async -> DownloadableMediaDecodedImageTransfer?
}

@_spi(Testing) public extension DownloadableMediaVariantImageDecoding {
    func decode(
        at fileURL: URL,
        generation: DownloadableMediaImageDecodeGeneration
    ) async -> DownloadableMediaDecodedImageTransfer? {
        await decode(at: fileURL, variant: .full, generation: generation)
    }
}

@MainActor
@_spi(Testing) public final class DownloadableMediaAvailabilityPublisher {
    public struct FileBatch: Sendable {
        private(set) var keys = Set<String>()
        private(set) var tokenIndicesByCollection = [String: Set<Int>]()

        public init() {}

        public mutating func insert(_ location: DownloadableMediaDiskLocation) {
            keys.insert(location.key)
            let descriptor = location.descriptor
            tokenIndicesByCollection[descriptor.collectionId, default: []].insert(descriptor.tokenIndex)
        }
    }

    public enum Scope: Sendable {
        case file(URL)
        case files(FileBatch)
        case collection(URL)
        case all
    }

    private nonisolated static let scopeUserInfoKey =
        "DownloadableMediaCacheFileAvailabilityScope"

    private let layout: DownloadableMediaCacheLayout
    let notificationCenter: NotificationCenter

    public init(
        layout: DownloadableMediaCacheLayout,
        notificationCenter: NotificationCenter = .default
    ) {
        self.layout = layout
        self.notificationCenter = notificationCenter
    }

    public func post(
        _ change: DownloadableMediaCacheFileAvailabilityChange,
        scope: Scope
    ) {
        Task { @MainActor [notificationCenter] in
            notificationCenter.post(
                name: .downloadableMediaCacheFileAvailabilityDidChange,
                object: change,
                userInfo: [Self.scopeUserInfoKey: scope]
            )
        }
    }

    public func postDecodedImageAvailable(
        for descriptor: PlayerMediaDescriptor
    ) {
        let availability = DownloadableMediaCacheDecodedImageAvailability(
            collectionId: descriptor.collectionId,
            tokenIndex: descriptor.tokenIndex
        )
        Task { @MainActor [notificationCenter] in
            notificationCenter.post(
                name: .downloadableMediaCacheDecodedImageDidBecomeAvailable,
                object: availability
            )
        }
    }

    nonisolated func change(
        _ notification: Notification,
        affects descriptor: PlayerMediaDescriptor
    ) -> Bool {
        guard let scope = notification.userInfo?[Self.scopeUserInfoKey]
            as? Scope else {
            return true
        }
        switch scope {
        case let .file(fileURL):
            return fileURL.standardizedFileURL
                == layout.location(for: descriptor).mediaURL.standardizedFileURL
        case let .files(batch):
            return batch.keys.contains(layout.cacheKey(for: descriptor))
        case let .collection(directoryURL):
            return directoryURL.standardizedFileURL
                == layout.collectionDirectory(
                    collectionId: descriptor.collectionId
                ).standardizedFileURL
        case .all:
            return true
        }
    }

    func tokenIndices(
        _ notification: Notification,
        inCollection collectionId: String
    ) -> Set<Int>? {
        guard let scope = notification.userInfo?[Self.scopeUserInfoKey]
            as? Scope else { return nil }
        switch scope {
        case let .file(fileURL):
            guard fileURL.deletingLastPathComponent().standardizedFileURL
                == layout.collectionDirectory(collectionId: collectionId).standardizedFileURL,
                  let index = layout.tokenIndex(forMediaURL: fileURL) else { return nil }
            return [index]
        case let .files(batch):
            return batch.tokenIndicesByCollection[collectionId]
        case .collection, .all:
            return nil
        }
    }

    func change(
        _ notification: Notification,
        affectsCollection collectionId: String
    ) -> Bool {
        guard let scope = notification.userInfo?[Self.scopeUserInfoKey]
            as? Scope else {
            return true
        }
        switch scope {
        case let .file(fileURL):
            return fileURL.deletingLastPathComponent().standardizedFileURL
                == layout.collectionDirectory(collectionId: collectionId).standardizedFileURL
        case let .files(batch):
            return batch.tokenIndicesByCollection[collectionId] != nil
        case let .collection(changedDirectoryURL):
            return changedDirectoryURL.standardizedFileURL
                == layout.collectionDirectory(collectionId: collectionId).standardizedFileURL
        case .all:
            return true
        }
    }
}
