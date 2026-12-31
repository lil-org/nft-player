import Foundation

public nonisolated struct PlayerMediaFileRevision: Hashable, Sendable {
    public let url: URL
    public let generation: UInt64?

    public init(url: URL, generation: UInt64?) {
        self.url = url
        self.generation = generation
    }
}

public nonisolated struct PlayerMediaFileVersion: Hashable, Sendable {
    public let fileURL: URL
    public let descriptor: PlayerMediaDescriptor
    public let fileSize: Int?
    public let contentModificationDate: Date?
    public let generation: UInt64?

    public init(
        fileURL: URL, descriptor: PlayerMediaDescriptor, fileSize: Int?,
        contentModificationDate: Date?, generation: UInt64? = nil
    ) {
        self.fileURL = fileURL
        self.descriptor = descriptor
        self.fileSize = fileSize
        self.contentModificationDate = contentModificationDate
        self.generation = generation
    }

    public init(descriptor: PlayerMediaDescriptor, revision: PlayerMediaFileRevision) {
        self.init(
            fileURL: revision.url, descriptor: descriptor, fileSize: nil,
            contentModificationDate: nil, generation: revision.generation
        )
    }

    public var revision: PlayerMediaFileRevision {
        PlayerMediaFileRevision(url: fileURL, generation: generation)
    }

    public func withGeneration(_ generation: UInt64?) -> Self {
        Self(
            fileURL: fileURL, descriptor: descriptor, fileSize: fileSize,
            contentModificationDate: contentModificationDate, generation: generation
        )
    }

    public var hasMetadata: Bool { fileSize != nil || contentModificationDate != nil }

    public var imageURL: URL {
        guard fileURL.isFileURL, hasMetadata || generation != nil else { return fileURL }
        let time = contentModificationDate.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "none"
        let prefix = generation.map { "g\($0)-" } ?? ""
        return fileURL.appending(queryItems: [URLQueryItem(name: "v", value: "\(prefix)\(fileSize ?? -1)-\(time)")])
    }

    fileprivate var needsDiskCheck: Bool { fileURL.isFileURL && !hasMetadata }

    @concurrent
    public static func load(fileURL: URL, descriptor: PlayerMediaDescriptor) async -> Self {
        var fileURL = fileURL
        fileURL.removeAllCachedResourceValues()
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return Self(
            fileURL: fileURL,
            descriptor: descriptor,
            fileSize: values?.fileSize,
            contentModificationDate: values?.contentModificationDate
        )
    }
}

@MainActor
public final class PlayerMediaFileVersions {
    public typealias Read = @MainActor (URL, PlayerMediaDescriptor) async -> PlayerMediaFileVersion
    private let knownFile: @MainActor (PlayerMediaDescriptor) -> URL?
    private let generation: @MainActor (URL) -> UInt64?
    private let existingFile: PlayerMediaFileResolver.Lookup?
    private let read: Read
    private var current: (item: PlayerMediaDescriptor, revision: PlayerMediaFileRevision, task: Task<Void, Never>)?
    private var neighbor: Task<Void, Never>?

    public init(
        knownFile: @escaping @MainActor (PlayerMediaDescriptor) -> URL?,
        generation: @escaping @MainActor (URL) -> UInt64? = { _ in nil },
        read: @escaping Read = PlayerMediaFileVersion.load,
        existingFile: PlayerMediaFileResolver.Lookup? = nil
    ) {
        self.knownFile = knownFile
        self.generation = generation
        self.existingFile = existingFile
        self.read = read
    }

    isolated deinit {
        cancelPreparation()
        cancelPreload()
    }

    public func revision(at url: URL) -> PlayerMediaFileRevision {
        PlayerMediaFileRevision(url: url, generation: generation(url))
    }

    public func knownRevision(for item: PlayerMediaDescriptor) -> PlayerMediaFileRevision? {
        knownFile(item).map(revision(at:))
    }

    public func replacement(for item: PlayerMediaDescriptor, since revision: PlayerMediaFileRevision) -> PlayerMediaFileRevision? {
        guard let current = knownRevision(for: item), current != revision else { return nil }
        return current
    }

    private func validated(
        _ metadata: PlayerMediaFileVersion, at revision: PlayerMediaFileRevision, for item: PlayerMediaDescriptor
    ) -> PlayerMediaFileVersion? {
        guard !Task.isCancelled, metadata.fileURL == revision.url, metadata.descriptor == item,
              metadata.generation == nil || metadata.generation == revision.generation,
              knownRevision(for: item) == revision else { return nil }
        return metadata.withGeneration(revision.generation)
    }

    public func readVersion(at url: URL, for item: PlayerMediaDescriptor) async -> PlayerMediaFileVersion? {
        let revision = self.revision(at: url)
        let metadata = await read(url, item)
        return validated(metadata, at: revision, for: item)
    }

    public func prepare(
        _ item: PlayerMediaDescriptor,
        at revision: PlayerMediaFileRevision,
        measure: (@Sendable (URL) async -> CGSize?)? = nil,
        completion: @escaping @MainActor (PlayerMediaFileVersion?, CGSize?) -> Void
    ) {
        guard current?.item != item || current?.revision != revision else { return }
        cancelPreparation()
        let task = Task { [weak self, read, existingFile] in
            guard !Task.isCancelled else { return }
            let url = revision.url
            async let size = measure?(url)
            let version = await read(url, item)
            guard !Task.isCancelled else { return }
            let available = if version.needsDiskCheck, let existingFile {
                await existingFile(item) == url
            } else { true }
            let measured = await size
            guard !Task.isCancelled, let self else { return }
            current = nil
            let result = available ? validated(version, at: revision, for: item) : nil
            completion(result, result == nil ? nil : measured)
        }
        current = (item, revision, task)
    }

    public var preparingRevision: PlayerMediaFileRevision? { current?.revision }

    public func waitForPreparation() async {
        while !Task.isCancelled, let task = current?.task {
            await task.value
        }
    }

    public func isCurrent(_ version: PlayerMediaFileVersion) async -> Bool {
        let item = version.descriptor
        guard knownRevision(for: item) == version.revision else { return false }
        if version.needsDiskCheck, await existingFile?(item) != version.fileURL { return false }
        let latest = await read(version.fileURL, item)
        await waitForPreparation()
        return validated(latest, at: version.revision, for: item) == version
    }

    // Continuous playback can keep an already rendered document after eviction, but a replacement wins.
    func canPresentDocument(
        _ file: PlayerMediaFileVersion, original: PlayerMediaFileVersion?, rendered: Bool
    ) async -> Bool {
        if let original, original.hasMetadata {
            let latest = await readVersion(at: file.fileURL, for: file.descriptor)
            if latest?.hasMetadata == true, latest != original { return false }
        }
        let current = knownRevision(for: file.descriptor) ?? revision(at: file.fileURL)
        return current == file.revision || (rendered && current.url == file.fileURL && current.generation == nil)
    }

    public func refreshPreload(
        _ item: PlayerMediaDescriptor?,
        completion: @escaping @MainActor (PlayerMediaFileVersion?) -> Void
    ) {
        cancelPreload()
        guard let item, let url = knownFile(item) else {
            completion(nil)
            return
        }
        let revision = self.revision(at: url)
        neighbor = Task { [weak self, read] in
            guard !Task.isCancelled else { return }
            let version = await read(url, item)
            guard !Task.isCancelled, let self else { return }
            neighbor = nil
            completion(validated(version, at: revision, for: item))
        }
    }

    public func cancelPreparation() {
        current?.task.cancel()
        current = nil
    }

    public func cancelPreload() {
        neighbor?.cancel()
        neighbor = nil
    }
}
