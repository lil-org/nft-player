import Foundation
import SQLite3
import XCTest
@_spi(Testing) @testable import PlayerSync

func executeBookmarkSQL(_ sql: String, in url: URL) throws {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
        throw CocoaError(.fileWriteUnknown)
    }
}

@MainActor
final class BookmarkDatabaseTests: XCTestCase {
    private let suite = UUID().uuidString
    private let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let key = PlayerSyncDomain.bookmarks.key
    private var url: URL { directory.appendingPathComponent(BookmarkStorage.filename) }
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private let bookmark = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100))

    private func open() -> PlayerBookmarksStore {
        PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!, databaseURL: url)
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    func testMigrationPreservesDeletionsAndRejectionsAndIgnoresStaleDefaults() async throws {
        defer { cleanUp() }
        let removed = PlayerBookmark(bookmarkedAt: bookmark.bookmarkedAt, updatedAt: Date(), isDeleted: true)
        let records = ["art": ["live": bookmark, "removed": removed]]
        let rejected = RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture), depth: 2)
        let versions = ["art": ["live": rejected, "cloudOnly": rejected]]
        let legacy: [String: Any] = [
            "snapshot": 1, "revision": 15, "complete": true,
            "recent": try JSONEncoder().encode(records), "quarantine": try JSONEncoder().encode(versions)
        ]
        defaults.set(legacy, forKey: key)
        let store = open()
        try await store.prepareForSync()
        let migrated = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertEqual(migrated.local, records)
        XCTAssertEqual(migrated.rejected, versions)
        XCTAssertTrue(migrated.pending.isEmpty)
        XCTAssertNil(defaults.dictionary(forKey: key)?["recent"])

        let removedLive = await store.toggleBookmark(collectionId: "art", tokenId: "live")
        XCTAssertFalse(removedLive)
        defaults.set(legacy, forKey: key)
        let restarted = open()
        let active = try await restarted.readBookmark(collectionId: "art", tokenId: "live")
        XCTAssertFalse(active)
        let stored = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertEqual(stored.local["art"]?["removed"], removed)
        XCTAssertEqual(stored.rejected, versions)
        let payload = try await restarted.cloudBookmarksData(ifDifferentFrom: nil)
        let decoded = try JSONDecoder().decode(BookmarkPartitions.Records.self, from: XCTUnwrap(payload))
        XCTAssertEqual(decoded, stored.local)
    }

    func testFailedImportKeepsOriginalDataForRetry() async throws {
        defer { cleanUp() }
        let original = try JSONEncoder().encode(["art": ["one": bookmark]])
        let quarantine = try JSONEncoder().encode(["art": ["one": RejectedBookmarkVersions(.init(bookmarkedAt: .distantFuture), depth: 0)]])
        defaults.set(original, forKey: key)
        defaults.set(quarantine, forKey: key + ".quarantinedRemote")
        try Data("blocked".utf8).write(to: directory)
        let store = open()
        let readable = try await store.readBookmark(collectionId: "art", tokenId: "one")
        XCTAssertTrue(readable)
        let stillActive = await store.toggleBookmark(collectionId: "art", tokenId: "one")
        XCTAssertTrue(stillActive)
        XCTAssertEqual(defaults.data(forKey: key), original)
        XCTAssertEqual(defaults.data(forKey: key + ".quarantinedRemote"), quarantine)

        try FileManager.default.removeItem(at: directory)
        try await store.prepareForSync()
        XCTAssertNil(defaults.data(forKey: key))
        XCTAssertNil(defaults.object(forKey: key + ".quarantinedRemote"))
        let committed = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertEqual(committed.local["art"]?["one"], bookmark)
        XCTAssertEqual(committed.rejected["art"]?["one"]?.latest.bookmarkedAt, .distantFuture)
    }

    func testAmbiguousOrDamagedDataDoesNotBecomeAnEmptyWritableLibrary() async throws {
        defer { cleanUp() }
        let broken = Data("broken".utf8)
        defaults.set(broken, forKey: key)
        let store = open()
        try await assertUnavailable(store)
        XCTAssertEqual(defaults.data(forKey: key), broken)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        defaults.set(try JSONEncoder().encode(["art": ["one": bookmark]]), forKey: key)
        try await store.prepareForSync()
        let backup = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        let cold = open()
        try await assertUnavailable(cold)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try broken.write(to: url)
        try await assertUnavailable(cold)
        XCTAssertEqual(try Data(contentsOf: url), broken)
        try backup.write(to: url, options: .atomic)
        let restored = try await cold.readBookmark(collectionId: "art", tokenId: "one")
        XCTAssertTrue(restored)
    }

    private func assertUnavailable(_ store: PlayerBookmarksStore) async throws {
        do {
            _ = try await store.cloudBookmarksData(ifDifferentFrom: nil)
            XCTFail("Damaged data must block uploads")
        } catch is CocoaError {}
        let added = await store.toggleBookmark(collectionId: "art", tokenId: "new")
        XCTAssertFalse(added)
    }

    func testSingleEditCannotRewriteUnrelatedRowsAndFailedCommitRollsBack() async throws {
        defer { cleanUp() }
        var local = Dictionary(uniqueKeysWithValues: (0..<10_000).map { (String($0), bookmark) })
        local["target"] = bookmark
        defaults.set(try JSONEncoder().encode(["art": local]), forKey: key)
        try await open().prepareForSync()
        try executeBookmarkSQL("""
            CREATE TRIGGER untouched_insert BEFORE INSERT ON bookmarks WHEN new.token != 'target'
            BEGIN SELECT RAISE(ABORT, 'unrelated insert'); END;
            CREATE TRIGGER untouched_update BEFORE UPDATE ON bookmarks WHEN old.token != 'target'
            BEGIN SELECT RAISE(ABORT, 'unrelated update'); END;
            CREATE TRIGGER untouched_delete BEFORE DELETE ON bookmarks WHEN old.token != 'target'
            BEGIN SELECT RAISE(ABORT, 'unrelated delete'); END;
            """, in: url)
        let edited = await open().toggleBookmark(collectionId: "art", tokenId: "target")
        XCTAssertFalse(edited)
        let saved = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertEqual(saved.local["art"]?["target"]?.isDeleted, true)
        XCTAssertEqual(saved.local["art"]?.count, local.count)
        try executeBookmarkSQL("""
            CREATE TRIGGER stop_commit BEFORE INSERT ON library
            BEGIN SELECT RAISE(ABORT, 'failure after changing rows'); END;
            """, in: url)
        let store = open()
        let failed = await store.toggleBookmark(collectionId: "art", tokenId: "target")
        XCTAssertFalse(failed)
        let stillRemoved = try await store.readBookmark(collectionId: "art", tokenId: "target")
        XCTAssertFalse(stillRemoved)
        XCTAssertEqual(try BookmarkDatabase(url: url, create: false).read(), saved)
        try executeBookmarkSQL("DROP TRIGGER stop_commit", in: url)
        try await store.prepareForSync()
        let retry = await store.toggleBookmark(collectionId: "art", tokenId: "target")
        XCTAssertTrue(retry)
    }

    func testEquivalentAndEmbeddedNullIDsKeepSwiftIdentity() async throws {
        defer { cleanUp() }
        let store = open()
        for token in ["a", "a\0b", "e\u{301}", "é", "'?%"] {
            await store.toggleBookmark(collectionId: "a\0collection", tokenId: token)
        }
        let reader = open()
        let payload = try await reader.cloudBookmarksData(ifDifferentFrom: nil)
        let decoded = try JSONDecoder().decode(BookmarkPartitions.Records.self, from: XCTUnwrap(payload))
        let values = try XCTUnwrap(decoded["a\0collection"])
        XCTAssertEqual(values.count, 4)
        XCTAssertEqual(values["é"]?.isDeleted, true)
        for id in ["a", "a\0b", "'?%"] { XCTAssertEqual(values[id]?.isDeleted, false) }
    }

    func testRejectedCloudCommitLeavesBothDatabaseAndTVRecoveryUntouched() async throws {
        defer { cleanUp() }
        let store = PlayerBookmarksStore(suite: suite, overflowDirectory: directory)
        await store.toggleBookmark(collectionId: "art", tokenId: "one")
        let marker = try XCTUnwrap(defaults.dictionary(forKey: key))
        let before = try BookmarkDatabase(url: url, create: false).read()
        try executeBookmarkSQL("""
            CREATE TRIGGER stop_commit BEFORE INSERT ON library
            BEGIN SELECT RAISE(ABORT, 'reject cloud changes'); END;
            """, in: url)
        let incoming = [
            "art": ["one": PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true), "two": bookmark]
        ]
        let payload = try JSONEncoder().encode(incoming)
        do {
            _ = try await store.mergeCloudBookmarksData(payload)
            XCTFail("An interrupted cloud merge must fail")
        } catch is CocoaError {}
        XCTAssertEqual(try BookmarkDatabase(url: url, create: false).read(), before)
        XCTAssertTrue(NSDictionary(dictionary: marker).isEqual(to: try XCTUnwrap(defaults.dictionary(forKey: key))))
        try executeBookmarkSQL("DROP TRIGGER stop_commit", in: url)
        _ = try await store.mergeCloudBookmarksData(payload)
        let saved = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertEqual(saved.local["art"]?["two"], bookmark)
        XCTAssertEqual(saved.rejected["art"]?["one"]?.latest, incoming["art"]?["one"])
        XCTAssertEqual(saved.pending, before.pending)
    }

    func testTVEditsReuseRecentHistoryAndSurviveEviction() async throws {
        defer { cleanUp() }
        let store = PlayerBookmarksStore(suite: suite, overflowDirectory: directory)
        let records = Dictionary(uniqueKeysWithValues: (0..<8_000).map { _ in (UUID().uuidString, bookmark) })
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(["art": records]))
        let marker = try XCTUnwrap(defaults.dictionary(forKey: key))
        let recent = try LegacyBookmarks.unpack(marker["recent"])
        let deleted = try XCTUnwrap(records.keys.first)
        await store.toggleBookmark(collectionId: "art", tokenId: deleted)
        await store.toggleBookmark(collectionId: "art", tokenId: "new")
        let edited = try XCTUnwrap(defaults.dictionary(forKey: key))
        XCTAssertEqual(try LegacyBookmarks.unpack(edited["recent"]), recent)
        XCTAssertNotEqual(edited["stamp"] as? String, marker["stamp"] as? String)
        try FileManager.default.removeItem(at: directory)
        var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let restored = try cold.read().contents
        XCTAssertEqual(restored.local["art"]?[deleted]?.isDeleted, true)
        XCTAssertEqual(restored.local["art"]?["new"]?.isDeleted, false)
        XCTAssertEqual(restored.pending, [
            .init(collectionId: "art", tokenId: deleted), .init(collectionId: "art", tokenId: "new")
        ])
    }

    func testOpenReadersSeeOtherCommitsAndStaleWritersCannotReplaceThem() async throws {
        defer { cleanUp() }
        let first = open()
        await first.toggleBookmark(collectionId: "art", tokenId: "one")
        let second = open()
        let original = try await second.readBookmark(collectionId: "art", tokenId: "one")
        XCTAssertTrue(original)
        var stale = BookmarkStorage(defaults: defaults, databaseURL: url)
        let before = try stale.read().contents

        await first.toggleBookmark(collectionId: "art", tokenId: "one")
        let changed = try await second.readBookmark(collectionId: "art", tokenId: "one")
        XCTAssertFalse(changed)
        await second.toggleBookmark(collectionId: "art", tokenId: "two")
        XCTAssertThrowsError(try stale.save(before.local, rejected: before.rejected))
        let stored = try stale.read().contents
        XCTAssertEqual(stored.local["art"]?["one"]?.isDeleted, true)
        XCTAssertEqual(stored.local["art"]?["two"]?.isDeleted, false)
    }

    func testCommitDuringOpenCannotLeaveTheReaderPermanentlyStale() throws {
        defer { cleanUp() }
        var writer = BookmarkStorage(defaults: defaults, databaseURL: url)
        try writer.save(["art": ["one": bookmark]], rejected: [:])
        defaults.removeObject(forKey: key)

        let observer = try XCTUnwrap(DefaultsDuringOpen(suiteName: suite))
        let other = BookmarkStorage.Target(collectionId: "art", tokenId: "two")
        observer.onPublish = { [bookmark] in
            do { try writer.edit(other, bookmark: bookmark, rejected: nil) }
            catch { XCTFail("Competing edit failed: \(error)") }
        }
        var reader = BookmarkStorage(defaults: observer, databaseURL: url)
        _ = try reader.read()
        XCTAssertEqual(try reader.read(forSync: true).contents[other].bookmark, bookmark)
        try reader.edit(.init(collectionId: "art", tokenId: "three"), bookmark: bookmark, rejected: nil)
        XCTAssertEqual(try writer.read().contents.local["art"]?.count, 3)
    }

    func testLegacyTVArchiveMigratesPendingDeletionsAndQuarantineBeforeEviction() async throws {
        defer { cleanUp() }
        let deletion = Data(#"{"art":{"deleted":{"bookmarkedAt":100,"updatedAt":200,"isDeleted":true,"pending":true}}}"#.utf8)
        let rejected = RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture), depth: 2)
        let quarantine = try JSONEncoder().encode(["art": ["deleted": rejected]])
        let snapshot = LegacyBookmarks.Snapshot(bookmarks: deletion, quarantine: quarantine, revision: 12)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = directory.appendingPathComponent("BookmarkSnapshot.plist")
        try PropertyListEncoder().encode(snapshot).write(to: legacy)
        defaults.set([
            "snapshot": 1, "revision": 11, "complete": false,
            "recent": Data("{}".utf8), "quarantine": Data("{}".utf8)
        ] as [String: Any], forKey: key)

        let store = PlayerBookmarksStore(suite: suite, overflowDirectory: directory)
        try await store.prepareForSync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        let committed = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertEqual(committed.version.revision, 13)
        XCTAssertEqual(committed.local["art"]?["deleted"]?.isDeleted, true)
        XCTAssertEqual(committed.rejected["art"]?["deleted"], rejected)
        XCTAssertEqual(committed.pending, [.init(collectionId: "art", tokenId: "deleted")])
        try FileManager.default.removeItem(at: directory)
        var offline = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        XCTAssertEqual(try offline.read().contents, committed)
    }
}

nonisolated private final class DefaultsDuringOpen: UserDefaults {
    var onPublish: (() -> Void)?

    override func set(_ value: Any?, forKey key: String) {
        super.set(value, forKey: key)
        if key == PlayerSyncDomain.bookmarks.key { onPublish?() }
    }
}
