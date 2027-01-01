import Foundation
import SQLite3

nonisolated final class BookmarkDatabase {
    typealias Target = PlayerBookmarkPresentationState.Target
    typealias Contents = BookmarkStorage.Contents
    typealias Version = BookmarkStorage.Version
    typealias Entry = BookmarkStorage.Entry

    private let handle: OpaquePointer

    init(url: URL, create: Bool) throws {
        var connection: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        let result = sqlite3_open_v2(url.path, &connection, flags, nil)
        guard result == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw Self.error(result)
        }
        handle = connection
        sqlite3_busy_timeout(connection, 1_000)
    }

    deinit { sqlite3_close(handle) }

    private static func error(_ code: Int32) -> CocoaError {
        switch code & 0xff {
        case SQLITE_FULL: CocoaError(.fileWriteOutOfSpace)
        case SQLITE_BUSY, SQLITE_LOCKED: CocoaError(.fileWriteFileExists)
        case SQLITE_READONLY, SQLITE_PERM: CocoaError(.fileWriteNoPermission)
        case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_ERROR, SQLITE_CONSTRAINT: CocoaError(.fileReadCorruptFile)
        default: CocoaError(.fileReadUnknown)
        }
    }

    private func execute(_ sql: String) throws {
        let result = sqlite3_exec(handle, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw Self.error(result) }
    }

    private func transaction<T>(_ begin: String, _ operation: () throws -> T) throws -> T {
        try execute(begin)
        do {
            let result = try operation()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func createTables() throws {
        try execute("""
            CREATE TABLE library (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                revision INTEGER NOT NULL,
                stamp TEXT NOT NULL
            ) STRICT;
            CREATE TABLE bookmarks (
                collection TEXT NOT NULL,
                token TEXT NOT NULL,
                bookmarked REAL,
                updated REAL,
                deleted INTEGER,
                rejected BLOB,
                pending INTEGER NOT NULL CHECK (pending IN (0, 1)),
                PRIMARY KEY (collection, token),
                CHECK ((bookmarked IS NOT NULL AND updated IS NOT NULL AND deleted IS NOT NULL AND deleted IN (0, 1)) OR
                       (bookmarked IS NULL AND updated IS NULL AND deleted IS NULL AND rejected IS NOT NULL AND pending = 0))
            ) STRICT, WITHOUT ROWID;
            PRAGMA user_version = 1;
            """)
    }

    func version() throws -> Version {
        let schema = try Statement(handle, "PRAGMA user_version")
        guard try schema.step(), sqlite3_column_int(schema.raw, 0) == 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let row = try Statement(handle, "SELECT revision, stamp FROM library WHERE id = 1")
        guard try row.step(), let revision = Int(exactly: sqlite3_column_int64(row.raw, 0)), revision > 0,
              let stamp = UUID(uuidString: try row.string(1)) else { throw CocoaError(.fileReadCorruptFile) }
        return Version(revision: revision, stamp: stamp)
    }

    func read() throws -> Contents {
        try transaction("BEGIN") {
            var contents = Contents(version: try version())
            let rows = try Statement(handle, "SELECT collection, token, bookmarked, updated, deleted, rejected, pending FROM bookmarks")
            let decoder = JSONDecoder()
            while try rows.step() {
                let collection = try rows.string(0)
                let token = try rows.string(1)
                let key = Target(collectionId: collection, tokenId: token)
                guard contents.local[collection]?[token] == nil, contents.rejected[collection]?[token] == nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if sqlite3_column_type(rows.raw, 2) != SQLITE_NULL {
                    let created = sqlite3_column_double(rows.raw, 2)
                    let updated = sqlite3_column_double(rows.raw, 3)
                    let deleted = sqlite3_column_int(rows.raw, 4)
                    guard created.isFinite, updated.isFinite, sqlite3_column_type(rows.raw, 3) != SQLITE_NULL,
                          sqlite3_column_type(rows.raw, 4) == SQLITE_INTEGER, deleted == 0 || deleted == 1 else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    contents.local[collection, default: [:]][token] = PlayerBookmark(
                        bookmarkedAt: Date(timeIntervalSinceReferenceDate: created),
                        updatedAt: Date(timeIntervalSinceReferenceDate: updated), isDeleted: deleted == 1
                    )
                    if sqlite3_column_int(rows.raw, 6) != 0 { contents.pending.insert(key) }
                }
                if sqlite3_column_type(rows.raw, 5) != SQLITE_NULL {
                    guard let bytes = sqlite3_column_blob(rows.raw, 5) else { throw CocoaError(.fileReadCorruptFile) }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(rows.raw, 5)))
                    guard let versions = try? decoder.decode(RejectedBookmarkVersions.self, from: data) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    contents.rejected[collection, default: [:]][token] = versions
                } else if contents.local[collection]?[token] == nil {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            return contents
        }
    }

    static func install(_ contents: Contents, at url: URL, validate: () throws -> Void = {}) throws -> BookmarkDatabase {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            let fresh = try BookmarkDatabase(url: temporary, create: true)
            try fresh.replace(with: contents, previous: nil)
        }
        try validate()
        try FileManager.default.moveItem(at: temporary, to: url)
        let installed = try BookmarkDatabase(url: url, create: false)
        guard try installed.version() == contents.version else { throw CocoaError(.fileWriteUnknown) }
        return installed
    }

    func replace(with contents: Contents, previous: Contents?) throws {
        try write(from: previous?.version, to: contents.version) { writer in
            try contents.forEachKey { key in
                let entry = contents[key]
                if previous?[key] != entry { try writer.set(entry, for: key) }
            }
            try previous?.forEachKey { key in
                let entry = contents[key]
                if entry.bookmark == nil && entry.rejected == nil { try writer.set(entry, for: key) }
            }
        }
    }

    func edit(_ key: Target, entry: Entry, from previous: Version, to next: Version) throws {
        try write(from: previous, to: next) { try $0.set(entry, for: key) }
    }

    private func write(from previous: Version?, to next: Version, changes: (Writer) throws -> Void) throws {
        try transaction("BEGIN IMMEDIATE") {
            if let previous {
                guard try version() == previous else { throw CocoaError(.fileWriteFileExists) }
            } else {
                try createTables()
            }
            try changes(Writer(handle))
            let metadata = try Statement(handle, "INSERT OR REPLACE INTO library VALUES (1, ?, ?)")
            try metadata.check(sqlite3_bind_int64(metadata.raw, 1, Int64(next.revision)))
            try metadata.bind(next.stamp.uuidString, at: 2)
            try metadata.run()
        }
    }

    private final class Writer {
        private let put: Statement
        private let remove: Statement
        private let encoder = JSONEncoder()

        init(_ handle: OpaquePointer) throws {
            put = try Statement(handle, "INSERT OR REPLACE INTO bookmarks VALUES (?, ?, ?, ?, ?, ?, ?)")
            remove = try Statement(handle, "DELETE FROM bookmarks WHERE collection = ? AND token = ?")
        }

        func set(_ entry: Entry, for key: Target) throws {
            let statement = entry.bookmark == nil && entry.rejected == nil ? remove : put
            try statement.bind(key.collectionId.precomposedStringWithCanonicalMapping, at: 1)
            try statement.bind(key.tokenId.precomposedStringWithCanonicalMapping, at: 2)
            if entry.bookmark != nil || entry.rejected != nil {
                if let value = entry.bookmark {
                    try put.check(sqlite3_bind_double(put.raw, 3, value.bookmarkedAt.timeIntervalSinceReferenceDate))
                    try put.check(sqlite3_bind_double(put.raw, 4, value.updatedAt.timeIntervalSinceReferenceDate))
                    try put.check(sqlite3_bind_int(put.raw, 5, value.isDeleted ? 1 : 0))
                }
                if let versions = entry.rejected {
                    let data = try encoder.encode(versions)
                    try data.withUnsafeBytes { buffer in
                        try put.check(sqlite3_bind_blob64(put.raw, 6, buffer.baseAddress, UInt64(buffer.count), Statement.transient))
                    }
                }
                try put.check(sqlite3_bind_int(put.raw, 7, entry.pending ? 1 : 0))
            }
            try statement.run()
        }
    }

    private final class Statement {
        static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let raw: OpaquePointer

        init(_ handle: OpaquePointer, _ sql: String) throws {
            var statement: OpaquePointer?
            let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
            guard result == SQLITE_OK, let statement else { throw BookmarkDatabase.error(result) }
            raw = statement
        }

        deinit { sqlite3_finalize(raw) }

        func check(_ code: Int32) throws {
            guard code == SQLITE_OK else { throw BookmarkDatabase.error(code) }
        }

        func bind(_ value: String, at index: Int32) throws {
            guard let count = Int32(exactly: value.utf8.count) else { throw CocoaError(.fileWriteOutOfSpace) }
            try check(sqlite3_bind_text(raw, index, value, count, Self.transient))
        }

        func string(_ index: Int32) throws -> String {
            guard let bytes = sqlite3_column_text(raw, index),
                  let value = String(validating: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(raw, index))), as: UTF8.self)
            else { throw CocoaError(.fileReadCorruptFile) }
            return value
        }

        func step() throws -> Bool {
            switch sqlite3_step(raw) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let result: throw BookmarkDatabase.error(result)
            }
        }

        func run() throws {
            guard try !step() else { throw CocoaError(.fileWriteUnknown) }
            try check(sqlite3_reset(raw))
            try check(sqlite3_clear_bindings(raw))
        }
    }
}
