import Foundation

public nonisolated struct PlayerMediaFileVersion: Hashable, Sendable {
    public let fileURL: URL
    public let descriptor: PlayerMediaDescriptor
    public let fileSize: Int?
    public let contentModificationDate: Date?

    public init(fileURL: URL, descriptor: PlayerMediaDescriptor, fileSize: Int?, contentModificationDate: Date?) {
        self.fileURL = fileURL
        self.descriptor = descriptor
        self.fileSize = fileSize
        self.contentModificationDate = contentModificationDate
    }

    private var hasMetadata: Bool { fileSize != nil || contentModificationDate != nil }

    public var imageURL: URL {
        guard fileURL.isFileURL, hasMetadata else { return fileURL }
        let time = contentModificationDate.map { String($0.timeIntervalSinceReferenceDate.bitPattern) } ?? "none"
        return fileURL.appending(queryItems: [URLQueryItem(name: "v", value: "\(fileSize ?? -1)-\(time)")])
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
    private let existingFile: PlayerMediaFileResolver.Lookup?
    private let read: Read
    private var current: (item: PlayerMediaDescriptor, url: URL, task: Task<Void, Never>)?
    private var neighbor: Task<Void, Never>?

    public init(
        knownFile: @escaping @MainActor (PlayerMediaDescriptor) -> URL?,
        read: @escaping Read = PlayerMediaFileVersion.load,
        existingFile: PlayerMediaFileResolver.Lookup? = nil
    ) {
        self.knownFile = knownFile
        self.existingFile = existingFile
        self.read = read
    }

    isolated deinit {
        cancelPreparation()
        cancelPreload()
    }

    public func prepare(
        _ item: PlayerMediaDescriptor,
        at url: URL,
        measure: (@Sendable (URL) async -> CGSize?)? = nil,
        completion: @escaping @MainActor (PlayerMediaFileVersion?, CGSize?) -> Void
    ) {
        guard current?.item != item || current?.url != url else { return }
        cancelPreparation()
        let task = Task { [weak self, read, existingFile] in
            guard !Task.isCancelled else { return }
            async let size = measure?(url)
            let version = await read(url, item)
            guard !Task.isCancelled else { return }
            let available = if version.needsDiskCheck, let existingFile {
                await existingFile(item) == url
            } else { true }
            let measured = await size
            guard !Task.isCancelled, let self else { return }
            current = nil
            completion(available && knownFile(item) == url ? version : nil, measured)
        }
        current = (item, url, task)
    }

    public func waitForPreparation() async {
        while !Task.isCancelled, let task = current?.task {
            await task.value
        }
    }

    public func isCurrent(_ version: PlayerMediaFileVersion) async -> Bool {
        let item = version.descriptor
        guard knownFile(item) == version.fileURL else { return false }
        if version.needsDiskCheck, await existingFile?(item) != version.fileURL { return false }
        let latest = await read(version.fileURL, item)
        await waitForPreparation()
        return !Task.isCancelled && latest == version && knownFile(item) == version.fileURL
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
        neighbor = Task { [weak self, read] in
            guard !Task.isCancelled else { return }
            let version = await read(url, item)
            guard !Task.isCancelled, let self else { return }
            neighbor = nil
            completion(knownFile(item) == url ? version : nil)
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
