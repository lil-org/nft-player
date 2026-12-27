import Foundation
import XCTest
@testable import PlayerSync

@MainActor
final class CombinedDefaultsBudgetTests: XCTestCase {
    private let suite = UUID().uuidString
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bookmarkKey = PlayerSyncDomain.bookmarks.key

    private func cleanUp() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func positions() -> ViewingStorage.Records {
        Dictionary(uniqueKeysWithValues: (0..<2_850).map { index in
            let id = "0x0000000000000000000000000000000000000000-\(index)"
            let position = PlayerViewingProgress(
                collectionId: id, collectionName: "Example Collection", tokenId: "6",
                tokenIndex: 6, tokenCount: 200, updatedAt: Date(timeIntervalSinceReferenceDate: Double(index))
            )
            return (id, position)
        })
    }

    private func bookmarks(_ count: Int) -> BookmarkStorage.Records {
        let bookmark = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 1))
        var tokens = [String: PlayerBookmark]()
        for _ in 0..<count { tokens[UUID().uuidString] = bookmark }
        return ["collection": tokens]
    }

    private func size(_ domain: [String: Any]) throws -> Int {
        try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0).count
    }

    private func assertBudget(_ defaults: UserDefaults, line: UInt = #line) throws {
        let domain = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertLessThan(try size(domain), 1_000_000, line: line)
    }

    private func assertRestored(_ positions: ViewingStorage.Records, _ bookmarks: BookmarkStorage.Records) throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var viewing = ViewingStorage(defaults: defaults, budgetDomain: suite)
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        try viewing.refresh()
        XCTAssertTrue(viewing.progress == positions)
        XCTAssertTrue(try library.read(forSync: true).contents.local == bookmarks)
        try assertBudget(defaults)
    }

    func testMigrationLeavesRoomForInlineBookmarksAndSubsequentEdit() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var records = positions()
        var local = bookmarks(2_100)
        let progressKey = PlayerSyncDomain.viewingProgress.key
        let legacy = try JSONEncoder().encode(records)
        let inline = try JSONEncoder().encode(local)
        XCTAssertLessThan(inline.count, 128 * 1024)
        XCTAssertLessThan(try size([progressKey: legacy, bookmarkKey: inline]), 1_000_000)
        defaults.set(legacy, forKey: progressKey)
        var viewing = ViewingStorage(defaults: defaults, budgetDomain: suite)
        try viewing.refresh()
        try viewing.commit()
        XCTAssertNil(defaults.object(forKey: progressKey))
        try assertBudget(defaults)

        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        try library.save(local, rejected: [:])
        try assertBudget(defaults)
        try assertRestored(records, local)
        local["collection"]?["new"] = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 2))
        try library.save(local, rejected: [:])
        try assertBudget(defaults)
        let next = PlayerViewingProgress(
            collectionId: try XCTUnwrap(records.keys.first), collectionName: "Example Collection", tokenId: "7",
            tokenIndex: 7, tokenCount: 200, updatedAt: Date(timeIntervalSinceReferenceDate: 3_000)
        )
        try viewing.refresh()
        viewing.setProgress(next, for: next.collectionId)
        try viewing.commit()
        records[next.collectionId] = next
        try assertRestored(records, local)
    }

    func testRefusedBookmarkGrowthPreservesLastSaveAndCanRetryAfterFreeingSpace() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let record = PlayerViewingProgress(
            collectionId: "collection", collectionName: "Collection", tokenId: "6",
            tokenIndex: 6, tokenCount: 200, updatedAt: Date(timeIntervalSinceReferenceDate: 1)
        )
        let records = [record.collectionId: record]
        var viewing = ViewingStorage(defaults: defaults, budgetDomain: suite)
        try viewing.refresh()
        viewing.setProgress(record, for: record.collectionId)
        try viewing.commit()
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let original = bookmarks(1)
        try library.save(original, rejected: [:])
        let domain = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        defaults.set(Data(count: 999_000 - (try size(domain))), forKey: "occupied")
        try assertBudget(defaults)

        var expanded = original
        expanded["second"] = bookmarks(100)["collection"]
        XCTAssertThrowsError(try library.save(expanded, rejected: [:])) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        XCTAssertEqual(try library.read().contents.local, original)
        try assertRestored(records, original)
        defaults.removeObject(forKey: "occupied")
        try library.save(expanded, rejected: [:])
        try assertRestored(records, expanded)
    }

    func testSpacePressureCompressesInlineBookmarksAndKeepsArchiveRecoveryPaired() throws {
        defer { cleanUp() }
        let defaults = RecordingDefaults(domain: suite)
        defaults.set(Data(count: 960_000), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let inline = bookmarks(1_000)
        try library.save(inline, rejected: [:])
        XCTAssertNotNil(defaults.dictionary(forKey: bookmarkKey)?["lzfse"])
        try assertRestored([:], inline)

        var full = bookmarks(8_000)
        full["collection"]?["new"] = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 2))
        let blocked = RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture), depth: 1)
        let rejected = ["collection": ["new": blocked]]
        try library.save(full, rejected: rejected)
        try assertRestored([:], full)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("BookmarkSnapshot.plist"))
        var reopened = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let recovery = try reopened.read().contents
        XCTAssertEqual(recovery.local["collection"]?["new"], full["collection"]?["new"])
        XCTAssertEqual(recovery.rejected, rejected)
        for snapshot in defaults.snapshots {
            XCTAssertLessThan(try size(snapshot), 1_000_000)
        }
    }

    func testArchiveIsNotPublishedWhenEvenItsMarkerCannotFit() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(Data(count: 999_850), forKey: "occupied")
        try assertBudget(defaults)
        let local = bookmarks(8_000)
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        XCTAssertThrowsError(try library.save(local, rejected: [:])) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        XCTAssertNil(defaults.object(forKey: bookmarkKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("BookmarkSnapshot.plist").path))
        defaults.removeObject(forKey: "occupied")
        try library.save(local, rejected: [:])
        try assertRestored([:], local)
    }

    func testBookmarkMigrationCanReuseTheSpaceHeldByTheLegacyQuarantine() throws {
        defer { cleanUp() }
        let defaults = RecordingDefaults(domain: suite)
        let key = bookmarkKey + ".quarantinedRemote"
        let rejected = bookmarks(1_400).mapValues { $0.mapValues { _ in PlayerBookmark(bookmarkedAt: .distantFuture) } }
        let legacy = try JSONEncoder().encode(rejected)
        defaults.set(legacy, forKey: key)
        defaults.set(Data(count: 999_000 - legacy.count), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let previous = try library.read().contents
        let local = bookmarks(1)
        try library.save(local, rejected: previous.rejected)
        XCTAssertNil(defaults.object(forKey: key))
        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let restored = try reader.read().contents
        XCTAssertEqual(restored.local, local)
        XCTAssertEqual(restored.rejected, previous.rejected)
        for snapshot in defaults.snapshots {
            XCTAssertLessThan(try size(snapshot), 1_000_000)
        }
    }

    func testClearingLegacyRejectionsUnderPressureLeavesAReadableEmptyArchive() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let key = bookmarkKey + ".quarantinedRemote"
        let rejected = bookmarks(100).mapValues { $0.mapValues { _ in PlayerBookmark(bookmarkedAt: .distantFuture) } }
        let legacy = try JSONEncoder().encode(rejected)
        defaults.set(legacy, forKey: key)
        defaults.set(Data(count: 999_900 - (try size([key: legacy]))), forKey: "occupied")
        try assertBudget(defaults)

        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        XCTAssertFalse(try writer.read(forSync: true).contents.rejected.isEmpty)
        try writer.save([:], rejected: [:])
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("BookmarkSnapshot.plist").path))
        try assertBudget(defaults)

        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let restored = try reader.read(forSync: true).contents
        XCTAssertTrue(restored.local.isEmpty)
        XCTAssertTrue(restored.rejected.isEmpty)
    }

    func testBookmarkArchiveRecoveryAlongsideBulkProgressCommit() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let records = positions()
        let local = bookmarks(8_000)
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        try library.save(local, rejected: [:])
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        var viewing = ViewingStorage(defaults: defaults, budgetDomain: suite)
        try viewing.refresh()
        for (id, record) in records { viewing.setProgress(record, for: id) }
        try viewing.commit()
        try assertRestored(records, local)
        try assertBudget(defaults)

        try FileManager.default.removeItem(at: archive)
        XCTAssertTrue(try library.read(forSync: true).contents.local == local)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        try assertBudget(defaults)
        defaults.removeObject(forKey: bookmarkKey)
        try assertRestored(records, local)
        XCTAssertNotNil(defaults.dictionary(forKey: bookmarkKey))
    }
}
