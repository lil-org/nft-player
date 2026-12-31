import Darwin
import Foundation

nonisolated struct DownloadableMediaLegacyCache: Sendable {
    private let root: URL

    init?(layout: DownloadableMediaCacheLayout, now: Date = Date()) {
        guard let root = layout.legacyRoot,
              FileManager.default.fileExists(atPath: root.path),
              let created = try? layout.cacheRoot.resourceValues(forKeys: [.creationDateKey]).creationDate else {
            return nil
        }
        guard now.timeIntervalSince(created) < 7 * 24 * 60 * 60 else {
            Task.detached(priority: .background) { Self.trim(root) }
            return nil
        }
        self.root = root
    }

    func importIfPresent(_ location: DownloadableMediaDiskLocation) {
        let descriptor = location.descriptor
        guard let name = DownloadableMediaKey.legacyFileName(for: descriptor) else { return }
        let directory = root.appendingPathComponent(descriptor.collectionId, isDirectory: true)
        let media = directory.appendingPathComponent(name)
        guard isExactFile(media) else { return }
        let metadata = directory.appendingPathComponent(name + DownloadableMediaCacheLayout.downloadedMediaMetadataFileSuffix)
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
            let hasMetadata = isExactFile(metadata)
            if hasMetadata {
                try Data(contentsOf: metadata).write(to: location.metadataURL, options: .atomic)
            } else if manager.fileExists(atPath: location.metadataURL.path) {
                try manager.removeItem(at: location.metadataURL)
            }
            try manager.moveItem(at: media, to: location.mediaURL)
            if hasMetadata { try? manager.removeItem(at: metadata) }
        } catch {
            return
        }
    }

    private func isExactFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .canonicalPathKey]),
              values.isRegularFile == true, let path = values.canonicalPath else { return false }
        return path.hasSuffix("/\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent)")
    }

    static func trim(_ root: URL, limit: Int = 2_048) {
        guard let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.includesDirectoriesPostOrder]
        ) else { return }
        for case let url as URL in entries.prefix(limit) {
            guard !Task.isCancelled else { return }
            _ = Darwin.remove(url.path)
        }
        _ = Darwin.rmdir(root.path)
    }
}
