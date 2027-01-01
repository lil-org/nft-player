import CryptoKit
import Foundation

nonisolated struct LegacyBookmarks {
    typealias Contents = BookmarkStorage.Contents

    struct Snapshot: Codable {
        var bookmarks: Data?
        let quarantine: Data?
        var revision: Int?
    }

    struct Input: Equatable {
        let files: [URL: BookmarkStorage.FileVersion]
        let values: NSDictionary

        var marker: [String: Any]? { values[LegacyBookmarks.key] as? [String: Any] }

        var needsMigration: Bool { values.count > 0 || !files.isEmpty }

        func matchesIgnoringEvictions(_ previous: Input) -> Bool {
            values == previous.values && files.allSatisfy { previous.files[$0.key] == $0.value }
        }
    }

    private struct StoredBookmark: Decodable {
        let value: PlayerBookmark
        let pending: Bool

        private enum CodingKeys: CodingKey { case pending }

        init(from decoder: Decoder) throws {
            value = try PlayerBookmark(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            pending = try fields.decodeIfPresent(Bool.self, forKey: .pending) ?? false
        }
    }

    private typealias StoredRecords = [String: [String: StoredBookmark]]

    static let key = PlayerSyncDomain.bookmarks.key
    static let quarantineKey = "\(key).quarantinedRemote"

    let defaults: UserDefaults
    let directory: URL?

    var archive: URL? { directory?.appendingPathComponent("BookmarkSnapshot.plist") }

    func observe() throws -> Input {
        var files = [URL: BookmarkStorage.FileVersion]()
        var values = [String: Any]()
        for key in [Self.key, Self.quarantineKey] { values[key] = defaults.object(forKey: key) }
        if let directory, try BookmarkStorage.fileVersion(directory)?.isDirectory == true {
            for name in ["BookmarkSnapshot.plist", Self.key, Self.quarantineKey] {
                let url = directory.appendingPathComponent(name)
                files[url] = try BookmarkStorage.fileVersion(url)
            }
        }
        return Input(files: files, values: values as NSDictionary)
    }

    func validate(_ observed: Input) throws {
        guard try observe() == observed else { throw CocoaError(.fileWriteFileExists) }
    }

    func retire(_ observed: Input) {
        for (url, file) in observed.files where !file.isDirectory {
            if (try? BookmarkStorage.fileVersion(url)) == file { try? FileManager.default.removeItem(at: url) }
        }
    }

    func finishMigration() {
        if defaults.dictionary(forKey: Self.key)?["database"] as? Int != 1 {
            defaults.set(["database": 1], forKey: Self.key)
        }
        if defaults.object(forKey: Self.quarantineKey) != nil { defaults.removeObject(forKey: Self.quarantineKey) }
    }

    func read(_ input: Input) throws -> Contents {
        let marker = input.marker
        let paired = marker?["snapshot"] as? Int == 1
        let revision = paired ? marker?["revision"] as? Int ?? 0 : 0
        let complete = !paired || marker?["complete"] as? Bool == true
        guard revision >= 0 else { throw CocoaError(.fileReadCorruptFile) }

        if let archive, input.files[archive] != nil {
            let (snapshot, fingerprint) = try readArchive(archive)
            let candidate = snapshot.revision ?? (complete ? 0 : revision)
            if candidate > revision || (!complete && candidate == revision) {
                var contents = try decode(snapshot, revision: candidate)
                if candidate == revision, !contents.pending.isEmpty,
                   marker?["archiveSHA256"] as? Data == fingerprint,
                   let recent = try? Self.unpack(marker?["recent"]),
                   let recovered = try? JSONDecoder().decode(StoredRecords.self, from: recent) {
                    contents.pending = contents.pending.filter { target in
                        guard let entry = recovered[target.collectionId]?[target.tokenId] else { return true }
                        return entry.pending || entry.value != contents.local[target.collectionId]?[target.tokenId]
                    }
                }
                return contents
            }
        }

        if paired {
            let snapshot = try Snapshot(
                bookmarks: Self.unpack(marker?["recent"]), quarantine: Self.unpack(marker?["quarantine"]), revision: revision
            )
            return try decode(snapshot, revision: revision)
        }
        let snapshot = try Snapshot(bookmarks: data(Self.key, input: input), quarantine: data(Self.quarantineKey, input: input))
        return try decode(snapshot, revision: 0)
    }

    private func readArchive(_ url: URL) throws -> (Snapshot, Data) {
        let data = try Data(contentsOf: url)
        guard let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: data),
              snapshot.bookmarks != nil || snapshot.quarantine != nil else { throw CocoaError(.fileReadCorruptFile) }
        return (snapshot, Data(SHA256.hash(data: data)))
    }

    private func decode(_ snapshot: Snapshot, revision: Int) throws -> Contents {
        do {
            var contents = Contents(version: .init(revision: revision))
            let decoder = JSONDecoder()
            if let bookmarks = snapshot.bookmarks {
                if directory == nil {
                    contents.local = try decoder.decode(BookmarkStorage.Records.self, from: bookmarks)
                } else {
                    let stored = try decoder.decode(StoredRecords.self, from: bookmarks)
                    for (collection, tokens) in stored {
                        for (id, entry) in tokens where entry.pending {
                            contents.pending.insert(.init(collectionId: collection, tokenId: id))
                        }
                    }
                    contents.local = stored.mapValues { $0.mapValues(\.value) }
                }
            }
            if let quarantine = snapshot.quarantine {
                contents.rejected = try decoder.decode(BookmarkStorage.Quarantine.self, from: quarantine)
            }
            return contents
        } catch {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func data(_ key: String, input: Input) throws -> Data? {
        guard let value = input.values[key] else { return nil }
        if let marker = value as? [String: Any], let cached = marker["cached"] as? Bool {
            guard let directory else { throw CocoaError(.fileReadCorruptFile) }
            let file = directory.appendingPathComponent(key)
            if cached, input.files[file] != nil { return try Data(contentsOf: file) }
            return try Self.unpack(marker["recent"])
        }
        return try Self.unpack(value)
    }

    static func unpack(_ value: Any?) throws -> Data {
        if let data = value as? Data { return data }
        guard let marker = value as? [String: Any], let packed = marker["lzfse"] as? NSData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try packed.decompressed(using: .lzfse) as Data
    }
}
