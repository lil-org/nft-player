import Foundation
import os

nonisolated struct BookmarkStorage {
    typealias Target = PlayerBookmarkPresentationState.Target
    typealias Records = BookmarkPartitions.Records
    typealias Quarantine = BookmarkMerge.Quarantine
    typealias Pending = Set<Target>

    struct Version: Equatable, Sendable {
        let revision: Int
        var stamp = UUID()

        func next() throws -> Version {
            guard revision < Int.max else { throw CocoaError(.fileWriteUnknown) }
            return Version(revision: revision + 1)
        }
    }

    struct Entry: Equatable, Sendable {
        let bookmark: PlayerBookmark?
        let rejected: RejectedBookmarkVersions?
        let pending: Bool
    }

    struct Contents: Equatable, Sendable {
        var version = Version(revision: 0)
        var local = Records()
        var rejected = Quarantine()
        var pending = Pending()

        subscript(_ key: Target) -> Entry {
            get {
                Entry(
                    bookmark: local[key.collectionId]?[key.tokenId], rejected: rejected[key.collectionId]?[key.tokenId],
                    pending: pending.contains(key)
                )
            }
            set {
                let collection = key.collectionId, token = key.tokenId
                local[collection, default: [:]][token] = newValue.bookmark
                if let versions = newValue.rejected {
                    rejected[collection, default: [:]][token] = versions
                } else {
                    rejected[collection]?[token] = nil
                    if rejected[collection]?.isEmpty == true { rejected[collection] = nil }
                }
                if newValue.pending { pending.insert(key) } else { pending.remove(key) }
            }
        }

        func forEachKey(_ visit: (Target) throws -> Void) rethrows {
            for (collection, tokens) in local {
                for id in tokens.keys { try visit(Target(collectionId: collection, tokenId: id)) }
            }
            for (collection, tokens) in rejected {
                for id in tokens.keys where local[collection]?[id] == nil {
                    try visit(Target(collectionId: collection, tokenId: id))
                }
            }
        }
    }

    struct State: Sendable {
        var contents: Contents?
        var isLoaded = false
        var pendingToggleKeys = Set<Target>()
    }

    struct FileVersion: Equatable {
        let number: UInt64
        let size: UInt64
        let modified: Date
        let permissions: UInt16
        let isDirectory: Bool
    }

    static let filename = "Bookmarks.sqlite"
    let state = OSAllocatedUnfairLock(initialState: State())
    private let url: URL
    private let legacy: LegacyBookmarks
    private let recovery: TVBookmarkRecovery?

    private enum Source {
        case initial
        case legacy(LegacyBookmarks.Input)
        case database(BookmarkDatabase, FileVersion)
        case detached

        var hadDatabase: Bool {
            switch self {
            case .database, .detached: true
            default: false
            }
        }
    }

    private var source: Source = .initial
    private(set) var generation: UInt = 0
    var current: Contents? { state.withLock { $0.contents } }

    init(defaults: UserDefaults, databaseURL: URL) {
        url = databaseURL
        legacy = LegacyBookmarks(defaults: defaults, directory: nil)
        recovery = nil
    }

    init(defaults: UserDefaults, overflowDirectory: URL, budgetDomain: String? = nil) {
        url = overflowDirectory.appendingPathComponent(Self.filename)
        legacy = LegacyBookmarks(defaults: defaults, directory: overflowDirectory)
        recovery = TVBookmarkRecovery(defaults: defaults, budgetDomain: budgetDomain)
    }

    static func fileVersion(_ url: URL) throws -> FileVersion? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError,
               cause.domain != NSPOSIXErrorDomain || cause.code != POSIXErrorCode.ENOENT.rawValue {
                throw error
            }
            return nil
        }
        guard let number = attributes[.systemFileNumber] as? UInt64,
              let size = attributes[.size] as? UInt64, let date = attributes[.modificationDate] as? Date,
              let permissions = attributes[.posixPermissions] as? UInt16,
              let type = attributes[.type] as? FileAttributeType, type == .typeRegular || type == .typeDirectory else {
            throw CocoaError(.fileReadUnknown)
        }
        return FileVersion(number: number, size: size, modified: date, permissions: permissions, isDirectory: type == .typeDirectory)
    }

    private mutating func cache(_ contents: Contents) {
        state.withLock { $0.contents = contents }
        generation &+= 1
    }

    mutating func read(forSync: Bool = false) throws -> (contents: Contents, needsMigration: Bool) {
        let previous = current
        if case let .database(_, version) = source, let previous, try Self.fileVersion(url) == version,
           !forSync || recovery?.isCurrent(previous.version) != false {
            if forSync, recovery == nil { legacy.finishMigration() }
            return (previous, false)
        }

        if source.hadDatabase { source = .detached }
        let marker = legacy.defaults.dictionary(forKey: LegacyBookmarks.key)
        if let schema = marker?["database"], schema as? Int != 1 { throw CocoaError(.fileReadCorruptFile) }
        let directory = try Self.fileVersion(url.deletingLastPathComponent())
        if directory?.isDirectory == false, source.hadDatabase || marker?["database"] != nil {
            throw CocoaError(.fileReadUnknown)
        }
        let file = try directory?.isDirectory == true ? Self.fileVersion(url) : nil
        if let file {
            guard !file.isDirectory else { throw CocoaError(.fileReadUnknown) }
            let loaded = try openDatabase(file: file, previous: previous)
            if previous != loaded { cache(loaded) }
            return (loaded, false)
        }

        if let previous, source.hadDatabase {
            guard let recovery else { throw CocoaError(.fileReadNoSuchFile) }
            let restored = try recovery.resolve(previous)
            try install(restored, replacing: marker.flatMap(TVBookmarkRecovery.version))
            if previous != restored { cache(restored) }
            return (restored, false)
        }

        if let marker, marker["database"] != nil {
            guard let recovery else { throw CocoaError(.fileReadCorruptFile) }
            if let previous, previous.version == TVBookmarkRecovery.version(marker) { return (previous, false) }
            let restored = try recovery.read(marker)
            recovery.finishMigration(for: restored)
            source = .initial
            cache(restored)
            return (restored, false)
        }

        let input = try legacy.observe()
        if case let .legacy(observed) = source, let previous, input.matchesIgnoringEvictions(observed) {
            // Retry with the validated data, but check the remaining files again before installation.
            source = .legacy(input)
            return (previous, input.needsMigration || previous.version.revision > 0)
        }
        let contents = try legacy.read(input)
        source = .legacy(input)
        cache(contents)
        return (contents, input.needsMigration)
    }

    private mutating func openDatabase(file: FileVersion, previous: Contents?) throws -> Contents {
        let database = try BookmarkDatabase(url: url, create: false)
        let stored = try database.read()
        let loaded: Contents
        if let recovery {
            var latest = stored
            if source.hadDatabase, let previous, previous.version.revision > stored.version.revision { latest = previous }
            loaded = try recovery.resolve(latest)
            if loaded != stored { try database.replace(with: loaded, previous: stored) }
            try recovery.refresh(for: loaded)
            recovery.finishMigration(for: loaded)
        } else {
            if let previous, previous.version.revision > stored.version.revision {
                throw CocoaError(.fileReadCorruptFile)
            }
            loaded = stored
            legacy.finishMigration()
        }
        attach(database, version: loaded.version, file: file)
        return loaded
    }

    private mutating func attach(_ database: BookmarkDatabase, version: Version, file: FileVersion? = nil) {
        // A second connection may have committed between reading the rows and inspecting the file.
        guard let currentFile = try? Self.fileVersion(url),
              file == nil || file?.number == currentFile.number,
              (try? database.version()) == version else {
            source = .detached
            return
        }
        source = .database(database, currentFile)
    }

    private mutating func install(_ contents: Contents, replacing expected: Version? = nil) throws {
        let destination = url, reader = legacy
        let input: LegacyBookmarks.Input? = if case .legacy(let input) = source { input } else { nil }
        let database = try persist(contents, version: contents.version, replacing: expected) {
            try BookmarkDatabase.install(contents, at: destination) {
                if let input { try reader.validate(input) }
            }
        }
        attach(database, version: contents.version)
        recovery?.finishMigration(for: contents)
        if let input { legacy.retire(input) }
    }

    mutating func save(_ local: Records, rejected: Quarantine, pending: Pending = []) throws {
        if current == nil { _ = try read() }
        guard let previous = current else { throw CocoaError(.fileReadUnknown) }
        let contents = Contents(
            version: try previous.version.next(), local: local, rejected: rejected, pending: recovery == nil ? [] : pending
        )
        if case let .database(database, file) = source {
            try checkFile(file)
            try persist(contents, version: contents.version) {
                try database.replace(with: contents, previous: previous)
            }
            attach(database, version: contents.version, file: file)
        } else {
            try install(contents)
        }
        cache(contents)
    }

    mutating func edit(_ key: Target, bookmark: PlayerBookmark, rejected: RejectedBookmarkVersions?) throws {
        let entry = Entry(bookmark: bookmark, rejected: rejected, pending: recovery != nil)
        guard case let .database(database, file) = source else {
            guard var contents = current else { throw CocoaError(.fileReadUnknown) }
            contents[key] = entry
            try save(contents.local, rejected: contents.rejected, pending: contents.pending)
            return
        }
        guard let previous = current?.version else { throw CocoaError(.fileReadUnknown) }
        let version = try previous.next()
        try checkFile(file)
        try persistEdit(key, entry: entry, version: version, in: database)
        attach(database, version: version, file: file)
        state.withLock {
            $0.contents?.version = version
            $0.contents?[key] = entry
        }
    }

    private func checkFile(_ expected: FileVersion) throws {
        guard try Self.fileVersion(url) == expected else { throw CocoaError(.fileWriteFileExists) }
    }

    private func persistEdit(_ key: Target, entry: Entry, version: Version, in database: BookmarkDatabase) throws {
        guard let previous = current else { throw CocoaError(.fileReadUnknown) }
        try persist(previous, version: version, edit: (key, entry)) {
            try database.edit(key, entry: entry, from: previous.version, to: version)
        }
    }

    private func persist<T>(
        _ contents: Contents, version: Version, replacing expected: Version? = nil,
        edit: (Target, Entry)? = nil, write: () throws -> T
    ) throws -> T {
        guard let recovery else {
            let result = try write()
            if !source.hadDatabase { legacy.finishMigration() }
            return result
        }
        return try recovery.commit(contents, version: version, replacing: expected ?? current?.version,
                                   edit: edit, write: write)
    }

#if SWIFT_PACKAGE
    mutating func clear() {
        source = .initial
        try? FileManager.default.removeItem(at: url)
        legacy.defaults.removeObject(forKey: LegacyBookmarks.key)
        legacy.defaults.removeObject(forKey: LegacyBookmarks.quarantineKey)
        if let archive = legacy.archive { try? FileManager.default.removeItem(at: archive) }
        state.withLock { $0 = State() }
    }
#endif
}
