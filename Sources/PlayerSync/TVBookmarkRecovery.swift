import Foundation

nonisolated final class TVBookmarkRecovery {
    typealias Contents = BookmarkStorage.Contents
    typealias Version = BookmarkStorage.Version
    typealias Records = BookmarkStorage.Records
    typealias Quarantine = BookmarkStorage.Quarantine
    typealias Target = BookmarkStorage.Target
    typealias Marker = [String: Any]

    private static let limit = 128 * 1024
    private static let fallbackCount = 2_048
    private let defaults: UserDefaults
    private let budget: PlayerDefaultsBudget
    private var validated: Marker?

    init(defaults: UserDefaults, budgetDomain: String?) {
        self.defaults = defaults
        budget = PlayerDefaultsBudget(domain: budgetDomain)
    }

    private var marker: Marker? {
        guard let value = defaults.dictionary(forKey: LegacyBookmarks.key), value["database"] as? Int == 1 else { return nil }
        return value
    }

    static func version(_ marker: Marker) -> Version? {
        guard marker["database"] as? Int == 1, let revision = marker["revision"] as? Int, revision > 0,
              let id = marker["stamp"] as? String, let stamp = UUID(uuidString: id) else { return nil }
        return Version(revision: revision, stamp: stamp)
    }

    func isCurrent(_ version: Version) -> Bool {
        guard let validated, Self.version(validated) == version, let marker else { return false }
        return NSDictionary(dictionary: validated).isEqual(to: marker)
    }

    func read(_ marker: Marker) throws -> Contents {
        validated = nil
        guard let version = Self.version(marker) else { throw CocoaError(.fileReadCorruptFile) }
        let outbox: TVBookmarkOutbox
        do { outbox = try TVBookmarkOutbox(marker) }
        catch { throw CocoaError(.fileReadCorruptFile) }

        var contents = Contents(version: version)
        let decoder = JSONDecoder()
        if let local = try? decoder.decode(Records.self, from: LegacyBookmarks.unpack(marker["recent"])),
           let rejected = try? decoder.decode(Quarantine.self, from: LegacyBookmarks.unpack(marker["quarantine"])) {
            contents.local = local
            contents.rejected = rejected
            validated = marker
        }
        outbox.apply(to: &contents)
        return contents
    }

    func resolve(_ cache: Contents) throws -> Contents {
        validated = nil
        guard let marker, let saved = Self.version(marker) else { return cache }
        if saved.revision > cache.version.revision {
            var newer = try read(marker)
            for (collection, tokens) in cache.local {
                newer.local[collection, default: [:]].merge(tokens) { current, _ in current }
            }
            return newer
        }

        // SQLite mirrors the outbox in its transaction so an interrupted publication can be repaired.
        if saved == cache.version, let copy = try? read(marker),
           copy.pending != cache.pending || !cache.pending.allSatisfy({ copy[$0] == cache[$0] }) {
            validated = nil
        }
        return cache
    }

    func finishMigration(for contents: Contents) {
        PlayerDefaultsBudget.publicationLock.withLock {
            let retired = LegacyBookmarks.quarantineKey
            guard defaults.object(forKey: retired) != nil, isCurrent(contents.version) else { return }
            defaults.removeObject(forKey: retired)
            // The verified snapshot is usable even if refilling the freed space fails.
            if let expanded = try? prepare(contents, version: contents.version) {
                defaults.set(expanded, forKey: LegacyBookmarks.key)
                validated = expanded
            }
        }
    }

    func refresh(for contents: Contents) throws {
        try PlayerDefaultsBudget.publicationLock.withLock {
            if isCurrent(contents.version) { return }
            if let marker, let saved = Self.version(marker), saved.revision > contents.version.revision {
                throw CocoaError(.fileWriteFileExists)
            }
            try publish(prepare(contents, version: contents.version)) {}
        }
    }

    func commit<T>(
        _ contents: Contents, version: Version, replacing previous: Version?,
        edit: (Target, BookmarkStorage.Entry)?, write: () throws -> T
    ) throws -> T {
        try PlayerDefaultsBudget.publicationLock.withLock {
            if let marker, Self.version(marker) != previous { throw CocoaError(.fileWriteFileExists) }
            let next = try prepare(contents, version: version, edit: edit)
            return try publish(next, write: write)
        }
    }

    static func packed(_ data: Data) -> Any? {
        if data.count > 64,
           let packed = try? (data as NSData).compressed(using: .lzfse), packed.length < data.count, packed.length <= limit {
            return ["lzfse": packed]
        }
        return data.count <= limit ? data : nil
    }

    private func compactQuarantine(_ old: Any?) -> Marker? {
        guard let data = old as? Data, let packed = try? (data as NSData).compressed(using: .lzfse),
              packed.length < data.count else { return nil }
        return ["lzfse": packed]
    }

    private func available(_ candidate: Marker) throws -> Int {
        let key = LegacyBookmarks.key, retired = LegacyBookmarks.quarantineKey
        let spare = try budget.availableBytes(afterStoring: candidate, forKey: key, in: defaults)
        guard spare < 0, let compact = compactQuarantine(defaults.object(forKey: retired)) else { return spare }
        return try budget.availableBytes(afterStoring: candidate, forKey: key, in: defaults, replacing: retired, with: compact)
    }

    private func prepare(
        _ contents: Contents, version: Version, edit: (Target, BookmarkStorage.Entry)? = nil
    ) throws -> Marker {
        var result: Marker = ["database": 1, "revision": version.revision, "stamp": version.stamp.uuidString]
        let outbox = try TVBookmarkOutbox(contents, edit: edit)
        try outbox.encode(into: &result)

        var history = contents
        if edit != nil, let previous = validated, Self.version(previous) == contents.version {
            result["recent"] = previous["recent"]
            result["quarantine"] = previous["quarantine"]
            if try available(result) >= 0 { return result }
            history = try read(previous)
        }

        let empty = Data("{}".utf8)
        result["recent"] = empty
        result["quarantine"] = empty
        guard try available(result) >= 0 else { throw CocoaError(.fileWriteOutOfSpace) }
        outbox.removeFromHistory(&history)
        return try fit(history.local, rejected: history.rejected, into: result)
    }

    private func fit(_ local: Records, rejected: Quarantine, into result: Marker) throws -> Marker {
        let encoder = JSONEncoder()
        func candidate(_ bookmarks: Any, _ versions: Any) throws -> Marker? {
            var value = result
            value["recent"] = bookmarks
            value["quarantine"] = versions
            return try available(value) >= 0 ? value : nil
        }
        let full = Self.packed(try encoder.encode(local))
        let blocked = Self.packed(try encoder.encode(rejected))
        if let full, let blocked, let value = try candidate(full, blocked) { return value }

        let recent = local.flatMap { collection, tokens in
            tokens.map { (collection, $0.key, $0.value) }
        }.sorted { $0.2.updatedAt > $1.2.updatedAt }
        var count = full == nil ? min(Self.fallbackCount, recent.count) : recent.count
        while true {
            var records = Records()
            var needed = Quarantine()
            for (collection, id, value) in recent.prefix(count) {
                records[collection, default: [:]][id] = value
                if let versions = rejected[collection]?[id] { needed[collection, default: [:]][id] = versions }
            }
            let bookmarks = try count == recent.count ? full : Self.packed(encoder.encode(records))
            if let bookmarks {
                if let blocked, let value = try candidate(bookmarks, blocked) { return value }
                if let required = Self.packed(try encoder.encode(needed)), let minimum = try candidate(bookmarks, required) {
                    return try fillRemainingSpace(in: minimum, keeping: needed, from: rejected)
                }
            }
            if count == 0 { return result }
            count /= 2
        }
    }

    private func fillRemainingSpace(in minimum: Marker, keeping needed: Quarantine, from rejected: Quarantine) throws -> Marker {
        // Keep the rejected versions that could become plausible first.
        let extra = rejected.flatMap { collection, tokens in
            tokens.compactMap { id, versions in
                needed[collection]?[id] == nil ? (collection, id, versions) : nil
            }
        }.sorted { $0.2.earliestUpdate < $1.2.earliestUpdate }
        var count = min(Self.fallbackCount, extra.count)
        while count > 0 {
            var filled = needed
            for (collection, id, value) in extra.prefix(count) {
                filled[collection, default: [:]][id] = value
            }
            if let packed = Self.packed(try JSONEncoder().encode(filled)) {
                var candidate = minimum
                candidate["quarantine"] = packed
                if try available(candidate) >= 0 { return candidate }
            }
            count /= 2
        }
        return minimum
    }

    private func publish<T>(_ next: Marker, write: () throws -> T) throws -> T {
        let key = LegacyBookmarks.key
        let retired = LegacyBookmarks.quarantineKey
        let old = defaults.object(forKey: retired)
        var compact: Marker?
        if let old, try budget.availableBytes(afterStoring: next, forKey: key, in: defaults) < 0 {
            guard let packed = compactQuarantine(old),
                  try budget.availableBytes(afterStoring: packed, forKey: retired, in: defaults) >= 0 else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            compact = packed
        }
        let result = try write()
        if let compact {
            defaults.set(compact, forKey: retired)
            guard try LegacyBookmarks.unpack(defaults.object(forKey: retired)) == old as? Data else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        defaults.set(next, forKey: key)
        if old != nil {
            guard let saved = defaults.dictionary(forKey: key), NSDictionary(dictionary: next).isEqual(to: saved) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        validated = next
        return result
    }
}
