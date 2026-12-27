import CryptoKit
import Foundation

nonisolated struct BookmarkStorage {
    typealias Records = BookmarkPartitions.Records
    typealias Quarantine = BookmarkMerge.Quarantine

    struct Snapshot: Codable, Equatable {
        let bookmarks: Data?
        let quarantine: Data?
        var revision: Int? = nil

        var isLarge: Bool {
            max(bookmarks?.count ?? 0, quarantine?.count ?? 0) > BookmarkStorage.inlineLimit
        }

        func decode() throws -> Contents {
            do {
                let decoder = JSONDecoder()
                let local = try bookmarks.map { try decoder.decode(Records.self, from: $0) } ?? [:]
                let rejected = try quarantine.map { try decoder.decode(Quarantine.self, from: $0) } ?? [:]
                return Contents(snapshot: self, local: local, rejected: rejected)
            } catch {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    struct Contents {
        var snapshot: Snapshot
        let local: Records
        let rejected: Quarantine
    }

    private static let inlineLimit = 128 * 1024
    private static let key = PlayerSyncDomain.bookmarks.key
    private static let quarantineKey = "\(key).quarantinedRemote"

    private struct FileVersion: Equatable {
        let number: UInt64
        let size: UInt64
        let modified: Date
        let permissions: UInt16
    }

    private typealias Recovery = (local: Any, rejected: Any, complete: Bool)

    private enum Cache {
        case inline(Contents, migrating: Bool)
        case recovery(Contents, FileVersion?)
        case archive(Contents, FileVersion?, fingerprint: Data)

        var contents: Contents {
            switch self {
            case .inline(let contents, _), .recovery(let contents, _), .archive(let contents, _, _): contents
            }
        }

        var usesArchive: Bool {
            if case .archive = self { return true }
            return false
        }
    }

    private let defaults: UserDefaults
    private let archiveURL: URL?
    private let budget: PlayerDefaultsBudget
    private var cache: Cache?
    var current: Contents? { cache?.contents }

    init(defaults: UserDefaults, overflowDirectory: URL?, budgetDomain: String? = nil) {
        self.defaults = defaults
        archiveURL = overflowDirectory?.appendingPathComponent("BookmarkSnapshot.plist")
        budget = PlayerDefaultsBudget(domain: budgetDomain)
    }

    mutating func read(forSync: Bool = false) throws -> (contents: Contents, needsMigration: Bool) {
        if let url = archiveURL {
            switch cache {
            case .archive(let previous, let version, let fingerprint):
                if !forSync, version != nil { return (previous, false) }
                // Keep the last good pair for eviction recovery, but force revalidation after any read error.
                cache = .archive(previous, nil, fingerprint: fingerprint)
                let file = try Self.version(at: url)
                if let file, file == version {
                    try refreshRecovery(for: previous, fingerprint: fingerprint)
                    cache = .archive(previous, file, fingerprint: fingerprint)
                    return (previous, false)
                }
                if let file, let contents = try adoptArchive(file, replacing: previous.snapshot.revision ?? 0, complete: false) {
                    return (contents, false)
                }
                cache = .archive(previous, file, fingerprint: fingerprint)
                try writeArchive(previous, to: url, recovery: recovery(for: previous))
                return (previous, false)

            case .recovery(let previous, let observed):
                let file = try Self.version(at: url)
                if let file, file != observed,
                   let restored = try adoptArchive(file, replacing: previous.snapshot.revision ?? 0, complete: false) {
                    return (restored, false)
                }
                cache = .recovery(previous, file)
                return (previous, false)

            case .inline(let contents, false) where contents.snapshot.isLarge || contents.snapshot.revision != nil:
                return (contents, false)

            default:
                break
            }
        }

        if let marker = defaults.dictionary(forKey: Self.key), marker["snapshot"] as? Int == 1 {
            let revision = marker["revision"] as? Int ?? 0
            let complete = marker["complete"] as? Bool == true
            let file = try archiveURL.flatMap { try Self.version(at: $0) }
            if let file, let contents = try adoptArchive(file, replacing: revision, complete: complete) {
                return (contents, false)
            }
            let snapshot = try Snapshot(
                bookmarks: Self.unpack(marker["recent"]),
                quarantine: Self.unpack(marker["quarantine"]),
                revision: revision
            )
            let contents = try loadInline(snapshot)
            if !complete {
                cache = .recovery(contents, file)
            } else if let url = archiveURL, file != nil {
                try? FileManager.default.removeItem(at: url)
            }
            return (contents, false)
        }

        if cache == nil, let url = archiveURL, try Self.isDirectory(url.deletingLastPathComponent()),
           let file = try Self.version(at: url),
           let contents = try adoptArchive(file, replacing: 0, complete: true) {
            return (contents, false)
        }

        let local = try legacyData(Self.key)
        let rejected = try legacyData(Self.quarantineKey)
        let snapshot = Snapshot(bookmarks: local.data, quarantine: rejected.data)
        let migrate = local.needsMigration || rejected.needsMigration
        return (try loadInline(snapshot, migrating: migrate), migrate)
    }

    private mutating func loadInline(_ snapshot: Snapshot, migrating: Bool = false) throws -> Contents {
        if case let .inline(contents, pending) = cache, pending == migrating, contents.snapshot == snapshot { return contents }
        let contents = try snapshot.decode()
        cache = .inline(contents, migrating: migrating)
        return contents
    }

    private mutating func adoptArchive(_ file: FileVersion, replacing revision: Int, complete: Bool) throws -> Contents? {
        guard let url = archiveURL, let data = try Self.ifPresent({ try Data(contentsOf: url) }) else { return nil }
        guard let snapshot = try? PropertyListDecoder().decode(Snapshot.self, from: data),
              snapshot.bookmarks != nil || snapshot.quarantine != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Complete defaults win ties. Legacy unnumbered files require an archive marker.
        let candidate = snapshot.revision ?? (complete ? 0 : revision)
        guard candidate > revision || (!complete && candidate == revision) else { return nil }
        let contents = try snapshot.decode()
        let fingerprint = Data(SHA256.hash(data: data))
        try refreshRecovery(for: contents, fingerprint: fingerprint)
        cache = .archive(contents, file, fingerprint: fingerprint)
        return contents
    }

    private static func isDirectory(_ url: URL) throws -> Bool {
        let attributes = try ifPresent { try FileManager.default.attributesOfItem(atPath: url.path) }
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private static func version(at url: URL) throws -> FileVersion? {
        guard let attributes = try ifPresent({ try FileManager.default.attributesOfItem(atPath: url.path) }) else {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let fileNumber = attributes[.systemFileNumber] as? UInt64,
              let size = attributes[.size] as? UInt64,
              let modified = attributes[.modificationDate] as? Date,
              let permissions = attributes[.posixPermissions] as? UInt16 else {
            throw CocoaError(.fileReadUnknown)
        }
        return FileVersion(number: fileNumber, size: size, modified: modified, permissions: permissions)
    }

    private static func ifPresent<T>(_ read: () throws -> T) throws -> T? {
        do {
            return try read()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError,
               cause.domain != NSPOSIXErrorDomain || cause.code != POSIXErrorCode.ENOENT.rawValue {
                throw error
            }
            return nil
        }
    }

    private mutating func writeArchive(_ contents: Contents, to url: URL, recovery: Recovery) throws {
        let data = try PropertyListEncoder().encode(contents.snapshot)
        if case let .archive(previous, version, digest) = cache {
            cache = .archive(previous, nil, fingerprint: digest)
            if let current = try Self.version(at: url), current != version {
                throw CocoaError(.fileWriteFileExists)
            }
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fingerprint = Data(SHA256.hash(data: data))
        try publish(recovery, for: contents, fingerprint: fingerprint) {
            try data.write(to: url, options: .atomic)
        }
        cache = .archive(contents, try? Self.version(at: url), fingerprint: fingerprint)
    }

    private func refreshRecovery(for contents: Contents, fingerprint: Data) throws {
        let marker = defaults.dictionary(forKey: Self.key)
        if marker?["snapshot"] as? Int != 1 || marker?["archiveSHA256"] as? Data != fingerprint ||
            marker?["recent"] == nil || marker?["quarantine"] == nil {
            try publish(recovery(for: contents), for: contents, fingerprint: fingerprint)
        } else if defaults.object(forKey: Self.quarantineKey) != nil {
            defaults.removeObject(forKey: Self.quarantineKey)
        }
    }

    private func publish(
        _ pair: Recovery, for contents: Contents, fingerprint: Data? = nil, writeArchive: () throws -> Void = {}
    ) throws {
        func value(_ pair: Recovery) -> Any? {
            if fingerprint == nil, contents.snapshot.revision == nil {
                return contents.snapshot.bookmarks == nil ? nil : pair.local
            }
            var marker: [String: Any] = [
                "snapshot": 1, "revision": contents.snapshot.revision ?? 0, "complete": pair.complete,
                "recent": pair.local, "quarantine": pair.rejected
            ]
            marker["archiveSHA256"] = fingerprint
            return marker
        }

        let retired = fingerprint == nil ? nil : Self.quarantineKey
        func available(_ candidate: Any?) throws -> Int {
            try budget.availableBytes(afterStoring: candidate, forKey: Self.key, in: defaults, removing: retired)
        }

        func fittingValue() throws -> Any? {
            let original = value(pair)
            if try available(original) >= 0 { return original }
            guard archiveURL != nil else { throw CocoaError(.fileWriteOutOfSpace) }
            let compressed = value((
                Self.compressed(pair.local) ?? pair.local,
                Self.compressed(pair.rejected) ?? pair.rejected,
                pair.complete
            ))
            if try available(compressed) >= 0 { return compressed }
            guard fingerprint != nil else { throw CocoaError(.fileWriteOutOfSpace) }
            let empty = Data("{}".utf8)
            let minimum = value((empty, empty, false))
            let remaining = try available(minimum)
            guard remaining >= 0 else { throw CocoaError(.fileWriteOutOfSpace) }
            var limit = min(Self.inlineLimit, remaining / (contents.rejected.isEmpty ? 1 : 2))
            while limit > empty.count {
                let reduced = try value(recovery(for: contents, limit: limit))
                if try available(reduced) >= 0 { return reduced }
                limit /= 2
            }
            return minimum
        }

        try PlayerDefaultsBudget.publicationLock.withLock {
            let candidate = try fittingValue()
            try writeArchive()
            // Only a durable archive lets us retire a large legacy value before publishing its replacement.
            if let retired { defaults.removeObject(forKey: retired) }
            defaults.set(candidate, forKey: Self.key)
            if fingerprint == nil, contents.snapshot.revision != nil { defaults.removeObject(forKey: Self.quarantineKey) }
        }
    }

    private func legacyData(_ key: String) throws -> (data: Data?, needsMigration: Bool) {
        guard let value = defaults.object(forKey: key) else { return (nil, false) }
        if let data = value as? Data {
            return (data, archiveURL != nil && data.count > Self.inlineLimit)
        }
        guard let directory = archiveURL?.deletingLastPathComponent(),
              let marker = value as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        if let wasCached = marker["cached"] as? Bool {
            if wasCached, let data = try Self.ifPresent({ try Data(contentsOf: directory.appendingPathComponent(key)) }) {
                return (data, true)
            }
            return (try Self.unpack(marker["recent"]), false)
        }
        return (try Self.unpack(marker), false)
    }

    private static func unpack(_ value: Any?) throws -> Data {
        if let data = value as? Data { return data }
        guard let marker = value as? [String: Any], let packed = marker["lzfse"] as? NSData else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try packed.decompressed(using: .lzfse) as Data
    }

    private static func compressed(_ value: Any, limit: Int = Self.inlineLimit) -> [String: NSData]? {
        guard let data = value as? NSData,
              let packed = try? data.compressed(using: .lzfse),
              packed.length < data.length, packed.length <= limit else { return nil }
        return ["lzfse": packed]
    }

    private func inline(_ data: Data?, limit: Int) -> Any? {
        guard let data else { return nil }
        guard archiveURL != nil, data.count > limit else { return data }
        return Self.compressed(data, limit: limit)
    }

    mutating func save(_ local: Records, rejected: Quarantine) throws {
        let revision = current?.snapshot.revision
        let legacyQuarantine = revision == nil ? current?.snapshot.quarantine : nil
        let fileBacked = cache?.usesArchive == true ||
            (archiveURL != nil && (legacyQuarantine?.count ?? 0) > Self.inlineLimit)
        let needsSnapshot = fileBacked || revision != nil || legacyQuarantine != nil || !rejected.isEmpty
        let snapshot = Snapshot(
            bookmarks: local.isEmpty && !needsSnapshot ? nil : try JSONEncoder().encode(local),
            quarantine: rejected.isEmpty ? nil : try JSONEncoder().encode(rejected)
        )
        var contents = Contents(snapshot: snapshot, local: local, rejected: rejected)
        let pair = try recovery(for: contents)
        if case let .recovery(_, observed) = cache, let url = archiveURL,
           let file = try Self.version(at: url), file != observed {
            throw CocoaError(.fileWriteFileExists)
        }
        if needsSnapshot || !pair.complete {
            let previous = revision ?? 0
            guard previous >= 0, previous < Int.max else { throw CocoaError(.fileWriteUnknown) }
            contents.snapshot.revision = previous + 1
            if let archiveURL, fileBacked || !pair.complete {
                try writeArchive(contents, to: archiveURL, recovery: pair)
                return
            }
        }
        do {
            try publish(pair, for: contents)
            cache = .inline(contents, migrating: false)
        } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
            guard let archiveURL, legacyQuarantine != nil else { throw error }
            try writeArchive(contents, to: archiveURL, recovery: pair)
        }
    }

    mutating func clear() {
        defaults.removeObject(forKey: Self.key)
        defaults.removeObject(forKey: Self.quarantineKey)
        if let archiveURL { try? FileManager.default.removeItem(at: archiveURL) }
        cache = nil
    }

    private func recovery(for contents: Contents, limit: Int = Self.inlineLimit) throws -> Recovery {
        let local = contents.local, rejected = contents.rejected
        let primary = inline(contents.snapshot.bookmarks, limit: limit)
        let quarantine = inline(contents.snapshot.quarantine, limit: limit)
        if (local.isEmpty || primary != nil) && (rejected.isEmpty || quarantine != nil) {
            let empty = Data("{}".utf8)
            return (primary ?? empty, quarantine ?? empty, true)
        }
        let encoder = JSONEncoder()
        let entries = local.flatMap { collection, tokens in
            tokens.map { (collection, $0.key, $0.value) }
        }.sorted { $0.2.updatedAt > $1.2.updatedAt }
        // If either side overflows, shorten the same local history prefix on both sides.
        var count = primary == nil ? min(entries.count, 2048) : entries.count
        while true {
            var recent = Records()
            var matches = Quarantine()
            for (collection, token, bookmark) in entries.prefix(count) {
                recent[collection, default: [:]][token] = bookmark
                if let rejection = rejected[collection]?[token] {
                    matches[collection, default: [:]][token] = rejection
                }
            }
            var saved = count == entries.count ? primary : nil
            if saved == nil {
                let history = try encoder.encode(recent)
                if history.count <= limit { saved = history }
                else if count == 1 { saved = inline(history, limit: limit) }
            }
            if let saved {
                if let quarantine { return (saved, quarantine, false) }
                let protected = try encoder.encode(matches)
                if protected.count <= limit {
                    let extra = try Self.fillQuarantine(matches, from: rejected, available: limit - protected.count)
                    return (saved, extra, false)
                }
                if let packed = inline(protected, limit: limit) { return (saved, packed, false) }
            }
            count /= 2
        }
    }

    private static func fillQuarantine(_ matches: Quarantine, from rejected: Quarantine, available: Int) throws -> Data {
        // Preserve the next records that could become plausible before another online refresh.
        let candidates = rejected.flatMap { collection, tokens in
            tokens.map { (collection, $0.key, $0.value) }
        }.sorted { $0.2.earliestUpdate < $1.2.earliestUpdate }
        var result = matches
        var budget = available
        let encoder = JSONEncoder()
        for (collection, token, bookmark) in candidates where matches[collection]?[token] == nil {
            let cost = try encoder.encode([collection: [token: bookmark]]).count
            guard cost <= budget else { break }
            result[collection, default: [:]][token] = bookmark
            budget -= cost
        }
        return try encoder.encode(result)
    }
}
