import CryptoKit
import Foundation
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class BookmarkStorageTests: XCTestCase {
    private typealias Records = BookmarkPartitions.Records
    private let suite = UUID().uuidString
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let key = PlayerSyncDomain.bookmarks.key

    private func open() -> PlayerBookmarksStore {
        PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory)
    }

    private func cleanUp() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func largeRecords(_ value: PlayerBookmark, count: Int = 8000) -> Records {
        var tokens = [String: PlayerBookmark]()
        for _ in 0..<count { tokens[UUID().uuidString] = value }
        return ["collection": tokens]
    }

    private func history(_ store: PlayerBookmarksStore) async throws -> Records {
        let data = await store.syncedBookmarksData()
        return try JSONDecoder().decode(Records.self, from: XCTUnwrap(data))
    }

    private func seedLegacyRecovery(confirmedUpload: Bool = false) throws -> Data {
        let edit: [String: Any] = ["bookmarkedAt": 100, "pending": true]
        var tokens = ["uploaded": edit, "read": edit, "offline": edit]
        var recent = tokens
        if confirmedUpload { recent["uploaded"]?["pending"] = nil }
        tokens["archiveOnly"] = ["bookmarkedAt": 90]
        let snapshot = LegacyBookmarks.Snapshot(
            bookmarks: try JSONSerialization.data(withJSONObject: ["collection": tokens]), quarantine: nil, revision: 2
        )
        let archive = try PropertyListEncoder().encode(snapshot)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set([
            "snapshot": 1, "revision": 2, "complete": false, "archiveSHA256": Data(SHA256.hash(data: archive)),
            "recent": try JSONSerialization.data(withJSONObject: ["collection": recent]), "quarantine": Data("{}".utf8)
        ] as [String: Any], forKey: key)
        return archive
    }

    func testOlderLegacyArchiveDoesNotBlockEditingRecoveredBookmarks() async throws {
        defer { cleanUp() }
        _ = try seedLegacyRecovery()
        let old = LegacyBookmarks.Snapshot(
            bookmarks: Data(#"{"collection":{"obsolete":{"bookmarkedAt":90}}}"#.utf8), quarantine: nil, revision: 1
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(old).write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))

        let added = await open().toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(added)
        let reopened = try await history(open())
        XCTAssertEqual(Set(try XCTUnwrap(reopened["collection"]).keys), ["uploaded", "read", "offline", "new"])
    }

    func testLegacyImportDetectsAnArchiveCreatedAfterReadingDefaults() throws {
        defer { cleanUp() }
        let archive = try seedLegacyRecovery()
        var storage = BookmarkStorage(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), overflowDirectory: directory)
        let subset = try storage.read().contents
        XCTAssertNil(subset.local["collection"]?["archiveOnly"])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try archive.write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))
        XCTAssertThrowsError(try storage.edit(
            .init(collectionId: "collection", tokenId: "new"), bookmark: .init(bookmarkedAt: Date()), rejected: nil
        ))
        XCTAssertNotNil(try storage.read().contents.local["collection"]?["archiveOnly"])
    }

    func testFailedMigrationLeavesLegacyInputsReadableForRetry() async throws {
        try await verifyMigrationRetry(evict: false)
    }

    func testMigrationRetryKeepsPendingEditsIfTheLegacyArchiveWasEvicted() async throws {
        try await verifyMigrationRetry(evict: true)
    }

    private func verifyMigrationRetry(evict: Bool) async throws {
        let files = FileManager.default
        defer {
            try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            cleanUp()
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let recent = Data(#"{"collection":{"token":{"bookmarkedAt":100}}}"#.utf8)
        defaults.set([
            "snapshot": 1, "revision": 2, "complete": false, "recent": recent, "quarantine": Data("{}".utf8)
        ] as [String: Any], forKey: key)
        let bookmarks = Data("""
        {"collection":{
            "token":{"bookmarkedAt":100,"updatedAt":200,"isDeleted":true,"pending":true},
            "archiveOnly":{"bookmarkedAt":201,"pending":true}
        }}
        """.utf8)
        let snapshot = LegacyBookmarks.Snapshot(bookmarks: bookmarks, quarantine: nil, revision: 3)
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let database = directory.appendingPathComponent(BookmarkStorage.filename)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(snapshot).write(to: archive)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)

        let store = open()
        let expected = try JSONDecoder().decode(Records.self, from: bookmarks)
        let initial = try await history(store)
        XCTAssertEqual(initial, expected)
        XCTAssertFalse(files.fileExists(atPath: database.path))
        let recovery = try XCTUnwrap(defaults.dictionary(forKey: key))
        XCTAssertEqual(recovery["snapshot"] as? Int, 1)
        XCTAssertEqual(recovery["revision"] as? Int, 2)
        XCTAssertNil(recovery["database"])
        let untouched = try PropertyListDecoder().decode(LegacyBookmarks.Snapshot.self, from: Data(contentsOf: archive))
        XCTAssertEqual(untouched.bookmarks, bookmarks)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        if evict {
            try files.removeItem(at: archive)
            try await store.prepareForSync()
        } else {
            try await open().prepareForSync()
        }
        XCTAssertFalse(files.fileExists(atPath: archive.path))
        XCTAssertTrue(files.fileExists(atPath: database.path))
        let retried = try await history(open())
        XCTAssertEqual(retried, expected)
        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let restored = try restarted.read().contents
        XCTAssertEqual(restored.local, expected)
        XCTAssertEqual(restored.pending, [
            .init(collectionId: "collection", tokenId: "token"),
            .init(collectionId: "collection", tokenId: "archiveOnly")
        ])
    }

    func testLargeLegacyArchiveMigratesPendingDeletionsUnderDefaultsPressure() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(Data(count: 995_000), forKey: "occupied")
        let pending = Set((0..<180).map { BookmarkStorage.Target(collectionId: "collection", tokenId: "removed-\($0)") })
        let target = try XCTUnwrap(pending.first)
        let deletion = PlayerBookmark(bookmarkedAt: .distantPast, isDeleted: true)
        let rejected = RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture), depth: 2)
        var local = Dictionary(uniqueKeysWithValues: (0..<8_000).map { _ in
            (UUID().uuidString, ["bookmarkedAt": 10] as [String: Any])
        })
        for key in pending {
            local[key.tokenId] = ["bookmarkedAt": Date.distantPast.timeIntervalSinceReferenceDate, "isDeleted": true, "pending": true]
        }
        let snapshot = LegacyBookmarks.Snapshot(
            bookmarks: try JSONSerialization.data(withJSONObject: ["collection": local]),
            quarantine: try JSONEncoder().encode(["collection": [target.tokenId: rejected]]), revision: 3
        )
        let data = try PropertyListEncoder().encode(snapshot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))
        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let (contents, migrate) = try reader.read()
        XCTAssertTrue(migrate)
        try reader.save(contents.local, rejected: contents.rejected, pending: contents.pending)

        try FileManager.default.removeItem(at: directory)
        var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let subset = try cold.read().contents
        XCTAssertEqual(subset.pending, pending)
        XCTAssertEqual(subset[target].bookmark, deletion)
        XCTAssertEqual(subset[target].rejected, rejected)
    }

    func testHealthyDatabaseRepairsDamagedRecoveryBeforeEviction() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let writer = open()
        _ = try await writer.mergeCloudBookmarksData(JSONEncoder().encode(original))
        let added = await writer.toggleBookmark(collectionId: "collection", tokenId: "pending")
        XCTAssertTrue(added)
        let marker = try XCTUnwrap(defaults.dictionary(forKey: key))
        for damaged: Data? in [nil, Data("invalid".utf8)] {
            var broken = marker
            broken["recent"] = damaged
            defaults.set(broken, forKey: key)
            let reader = open()
            try await reader.prepareForSync()
            let full = try await history(reader)
            XCTAssertEqual(full["collection"]?.count, 8001)
            XCTAssertEqual(full["collection"]?["pending"]?.isDeleted, false)
            let repaired = try XCTUnwrap(defaults.dictionary(forKey: key))
            XCTAssertEqual(repaired["stamp"] as? String, marker["stamp"] as? String)
            let recent = try JSONDecoder().decode(Records.self, from: LegacyBookmarks.unpack(repaired["recent"]))
            XCTAssertFalse(recent.isEmpty)
        }

        try FileManager.default.removeItem(at: directory)
        var offline = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let recovered = try offline.read().contents
        XCTAssertEqual(recovered.local["collection"]?["pending"]?.isDeleted, false)
        XCTAssertEqual(recovered.pending, [.init(collectionId: "collection", tokenId: "pending")])
    }

    func testReopenRepairsDamagedRecoveryWithoutPendingEdits() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let local = ["collection": ["old": PlayerBookmark(bookmarkedAt: .distantPast)]]
        let rejected = RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture), depth: 1)
        try writer.save(local, rejected: ["collection": ["old": rejected]])
        let saved = try XCTUnwrap(writer.current)
        XCTAssertTrue(saved.pending.isEmpty)

        for field in ["recent", "quarantine"] {
            var marker = try XCTUnwrap(defaults.dictionary(forKey: key))
            marker[field] = Data("invalid".utf8)
            defaults.set(marker, forKey: key)
            try await open().prepareForSync()
        }

        try FileManager.default.removeItem(at: directory)
        var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        XCTAssertEqual(try cold.read().contents, saved)
    }

    func testFirstEditSurvivesEvictionWithDamagedRecoveryHistory() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for relaunch in [false, true] {
            defer { cleanUp() }
            var store = open()
            let original = ["collection": ["old": PlayerBookmark(bookmarkedAt: .distantPast)]]
            _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(original))
            var marker = try XCTUnwrap(defaults.dictionary(forKey: key))
            marker["recent"] = Data("invalid".utf8)
            defaults.set(marker, forKey: key)

            if relaunch { store = open() }
            let added = await store.toggleBookmark(collectionId: "collection", tokenId: "new")
            XCTAssertTrue(added)
            try FileManager.default.removeItem(at: directory)
            var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
            let restored = try cold.read().contents
            XCTAssertEqual(restored.local["collection"]?["old"], original["collection"]?["old"])
            XCTAssertEqual(restored.local["collection"]?["new"]?.isDeleted, false)
            XCTAssertEqual(restored.pending, [.init(collectionId: "collection", tokenId: "new")])
        }
    }

    func testEvictionPrefersNewerRecoveryOverStaleReader() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let target = BookmarkStorage.Target(collectionId: "collection", tokenId: "one")
        var stale = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        try stale.save(["collection": ["one": PlayerBookmark(bookmarkedAt: .distantPast)]], rejected: [:])
        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        _ = try writer.read()
        try writer.edit(target, bookmark: .init(bookmarkedAt: .distantPast, updatedAt: Date(), isDeleted: true), rejected: nil)
        let latest = try XCTUnwrap(writer.current)

        try FileManager.default.removeItem(at: directory)
        XCTAssertEqual(try stale.read(forSync: true).contents, latest)
        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        XCTAssertEqual(try restarted.read().contents, latest)
    }

    func testMigrationHonorsLegacyConfirmationsForTheMatchingArchive() async throws {
        defer { cleanUp() }
        let archive = try seedLegacyRecovery(confirmedUpload: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try archive.write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))

        let store = open()
        let edit = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100))
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(["collection": ["read": edit]]))
        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let migrated = try reader.read().contents
        XCTAssertEqual(migrated.pending, [.init(collectionId: "collection", tokenId: "offline")])
        XCTAssertEqual(migrated.local["collection"]?.count, 4)
    }

    func testOversizedQuarantineKeepsTheFullCompressedHistoryAfterEviction() throws {
        defer { cleanUp() }
        let bookmark = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100))
        let tokens = Dictionary(uniqueKeysWithValues: (0..<4096).map { ("token-\($0)", bookmark) })
        let local = ["collection": tokens]
        let data = try JSONEncoder().encode(local)
        XCTAssertGreaterThan(data.count, 128 * 1024)
        XCTAssertLessThan(try (data as NSData).compressed(using: .lzfse).length, 128 * 1024)
        let rejected = largeRecords(.init(bookmarkedAt: .distantFuture)).mapValues {
            $0.mapValues { RejectedBookmarkVersions($0, depth: 1) }
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        try writer.save(local, rejected: rejected)
        try FileManager.default.removeItem(at: directory)
        var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let restored = try cold.read().contents
        XCTAssertEqual(restored.local["collection"]?.count, tokens.count)
        XCTAssertTrue(restored.local == local)
        XCTAssertFalse(restored.rejected.isEmpty)
    }

    func testOlderUploadAndPartialReadCannotAcknowledgeANewerDeletion() async throws {
        defer { cleanUp() }
        let target = PlayerBookmarkPresentationState.Target(collectionId: "collection", tokenId: "token")
        let store = open()
        func pending() throws -> BookmarkStorage.Pending {
            var reader = BookmarkStorage(defaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory)
            return try reader.read().contents.pending
        }

        await store.toggleBookmark(collectionId: target.collectionId, tokenId: target.tokenId)
        let first = try await store.cloudBookmarksData(ifDifferentFrom: nil)
        let upload = try XCTUnwrap(first)
        let payload = try JSONSerialization.jsonObject(with: upload) as? [String: [String: [String: Any]]]
        let fields = try XCTUnwrap(payload?[target.collectionId]?[target.tokenId])
        XCTAssertNil(fields["pending"])
        XCTAssertEqual(try pending(), [target])

        await store.toggleBookmark(collectionId: target.collectionId, tokenId: target.tokenId)
        try await store.confirmPublished(upload)
        XCTAssertEqual(try pending(), [target])
        let deletion = try await store.cloudBookmarksData(ifDifferentFrom: nil)
        _ = try await store.mergeCloudBookmarksData(deletion, preservingUnseen: true)
        XCTAssertEqual(try pending(), [target])
        _ = try await store.mergeCloudBookmarksData(deletion)
        XCTAssertTrue(try pending().isEmpty)
    }

    func testInterruptedInlineEditKeepsRejectionEligibilityPairedWithTheBookmark() throws {
        defer { cleanUp() }
        let now = Date()
        let active = ["collection": ["target": PlayerBookmark(bookmarkedAt: now)]]
        let removed = ["collection": ["target": PlayerBookmark(bookmarkedAt: now, isDeleted: true)]]
        let remote = PlayerBookmark(bookmarkedAt: now, updatedAt: now.addingTimeInterval(3600), isDeleted: true)
        let blocked = RejectedBookmarkVersions(remote, depth: 1)
        let eligible = try XCTUnwrap(blocked.reconciled(with: nil, through: nil, retryAt: now))
        XCTAssertNotEqual(eligible, blocked)
        let legacy = [
            key: try JSONEncoder().encode(active),
            key + ".quarantinedRemote": try JSONEncoder().encode(["collection": ["target": eligible]])
        ]
        for location in [nil, directory] {
            defer { try? FileManager.default.removeItem(at: directory) }
            let defaults = RecordingDefaults(domain: suite)
            defaults.setPersistentDomain(legacy, forName: suite)
            defaults.snapshots.removeAll()
            func storage() -> BookmarkStorage {
                if let location { return BookmarkStorage(defaults: defaults, overflowDirectory: location) }
                return BookmarkStorage(defaults: defaults, databaseURL: directory.appendingPathComponent(BookmarkStorage.filename))
            }
            var writer = storage()
            let original = try writer.read().contents
            XCTAssertEqual(original.local, active)
            XCTAssertEqual(original.rejected["collection"]?["target"], eligible)
            try writer.save(removed, rejected: ["collection": ["target": blocked]])
            XCTAssertEqual(try writer.read().contents.local, removed)
            var restarted = storage()
            let final = try restarted.read().contents
            XCTAssertEqual(final.local, removed)
            XCTAssertEqual(final.rejected["collection"]?["target"], blocked)
            XCTAssertFalse(defaults.snapshots.isEmpty)
            for snapshot in defaults.snapshots {
                defaults.setPersistentDomain(snapshot, forName: suite)
                var reader = storage()
                let recovered = try reader.read().contents
                let rejection = recovered.rejected["collection"]?["target"]
                XCTAssertTrue((recovered.local == active && rejection == eligible) ||
                              (recovered.local == removed && rejection == blocked))
            }
        }
    }

    func testMigrationStaysWithinDefaultsLimitAtEveryWrite() throws {
        defer { cleanUp() }
        let defaults = RecordingDefaults(domain: suite)
        let future = PlayerBookmark(bookmarkedAt: .distantFuture)
        let encoder = JSONEncoder()
        let entrySize = try encoder.encode([UUID().uuidString: future]).count - 1
        var records = Records()
        for _ in 0..<(975_000 / entrySize) {
            records["collection", default: [:]][UUID().uuidString] = future
        }
        let legacyKey = key + ".quarantinedRemote"
        defaults.set(try encoder.encode(records), forKey: legacyKey)
        var storage = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let original = try storage.read(forSync: true)
        XCTAssertTrue(original.needsMigration)
        try storage.save(original.contents.local, rejected: original.contents.rejected)
        let sizes = try defaults.snapshots.map {
            try PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0).count
        }
        XCTAssertLessThan(try XCTUnwrap(sizes.max()), 1_000_000)
        XCTAssertNil(defaults.object(forKey: legacyKey))
        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        XCTAssertTrue(try restarted.read().contents.rejected == original.contents.rejected)
    }

    func testColdReadFailureBlocksEditsAndSyncUntilTheArchiveIsAvailable() async throws {
        defer { cleanUp() }
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(original))
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let backup = directory.appendingPathComponent("backup")
        let files = FileManager.default
        try files.moveItem(at: archive, to: backup)
        try files.createDirectory(at: archive, withIntermediateDirectories: false)

        let cold = open()
        let reloaded = expectation(description: "The controller reloads after the archive becomes readable")
        let controller = PlayerBookmarkController(dependencies: .init(
            storedState: { _ in .init(isBookmarked: false, isTogglePending: false, isReady: false) },
            isBookmarked: {
                let value = try await cold.readBookmark(collectionId: $0.collectionId, tokenId: $0.tokenId)
                reloaded.fulfill()
                return value
            },
            enqueueUpdate: { _, _, _ in XCTFail("Cannot edit while the archive is unreadable"); return false }
        ))
        defer { controller.stop() }
        controller.updateTarget(.init(collectionId: "collection", tokenId: try XCTUnwrap(original["collection"]?.keys.first)))
        controller.start()
        await controller.refresh()
        XCTAssertFalse(controller.canToggle)
        XCTAssertFalse(controller.toggle())
        let added = await cold.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertFalse(added)
        do {
            _ = try await cold.cloudBookmarksData(ifDifferentFrom: nil)
            XCTFail("An unreadable archive must not seed a new cloud library")
        } catch is CocoaError {}
        do {
            _ = try await cold.mergeCloudBookmarksData(JSONEncoder().encode(["other": ["remote": PlayerBookmark(bookmarkedAt: Date())]]))
            XCTFail("A cloud read must not overwrite unreadable local data")
        } catch is CocoaError {}
        try files.removeItem(at: archive)
        try files.moveItem(at: backup, to: archive)

        let merge = try await cold.mergeCloudBookmarksData(JSONEncoder().encode(original))
        XCTAssertEqual(merge, .ignored)
        await fulfillment(of: [reloaded], timeout: 2)
        XCTAssertTrue(controller.canToggle)
        XCTAssertTrue(controller.isBookmarked)
        controller.stop()
        let recovered = try await history(cold)
        XCTAssertTrue(recovered == original)
        let retried = await cold.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(retried)
        let relaunched = try await history(open())
        XCTAssertEqual(relaunched["collection"]?.count, 8001)
    }

    func testConfirmationsSurviveRepeatedEvictionWithoutRequeuingUploadedEdits() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        var local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let edit = PlayerBookmark(bookmarkedAt: Date())
        let edits = ["read": edit, "uploaded": edit, "offline": edit]
        local["edits"] = edits
        let pending = Set(edits.keys.map { BookmarkStorage.Target(collectionId: "edits", tokenId: $0) })
        try writer.save(local, rejected: [:], pending: pending)
        try FileManager.default.removeItem(at: directory)

        let cold = open()
        _ = try await cold.mergeCloudBookmarksData(JSONEncoder().encode(["edits": ["read": edit]]))
        try await cold.confirmPublished(["edits": ["uploaded": edit]])
        try FileManager.default.removeItem(at: directory)

        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let recovered = try reader.read().contents
        XCTAssertEqual(recovered.pending, [.init(collectionId: "edits", tokenId: "offline")])
        XCTAssertEqual(recovered.local["edits"], edits)
        let original = try XCTUnwrap(local["collection"])
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(["collection": original]))
        let restored = try await history(open())
        XCTAssertTrue(restored == local)
    }

    func testCacheInstallationCannotOverwriteACompetingDatabase() async throws {
        defer { cleanUp() }
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(local))
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let backup = try Data(contentsOf: archive)
        try FileManager.default.removeItem(at: archive)
        var storage = BookmarkStorage(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), overflowDirectory: directory)
        let subset = try storage.read().contents
        XCTAssertNotEqual(subset.local["collection"]?.count, local["collection"]?.count)
        try backup.write(to: archive, options: .atomic)
        XCTAssertThrowsError(try storage.save(subset.local, rejected: subset.rejected))
        XCTAssertEqual(try Data(contentsOf: archive), backup)
        XCTAssertTrue(try storage.read(forSync: true).contents.local == local)
    }

    func testCorruptArchiveAndNestedRecordsCannotBecomeAnEmptyWritableLibrary() async throws {
        defer { cleanUp() }
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(original))
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let backup = try Data(contentsOf: archive)
        let damaged = Data("invalid".utf8)
        try executeBookmarkSQL("UPDATE bookmarks SET rejected = x'ff' WHERE token = (SELECT token FROM bookmarks LIMIT 1)", in: archive)
        let nested = try Data(contentsOf: archive)
        for invalid in [damaged, nested] {
            try invalid.write(to: archive)
            let cold = open()
            let added = await cold.toggleBookmark(collectionId: "collection", tokenId: "new")
            XCTAssertFalse(added)
            XCTAssertEqual(try Data(contentsOf: archive), invalid)
            try backup.write(to: archive)
            let recovered = try await history(cold)
            XCTAssertTrue(recovered == original)
        }
    }

    func testMigrationUsesAvailableLegacyValuesAndFallbacksForMissingFiles() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let database = directory.appendingPathComponent(BookmarkStorage.filename)
        let records = ["collection": ["old": PlayerBookmark(bookmarkedAt: .distantPast, isDeleted: true)]]
        let rejected = ["collection": ["old": RejectedBookmarkVersions(.init(bookmarkedAt: .distantFuture), depth: 1)]]
        let values = try [key: JSONEncoder().encode(records), LegacyBookmarks.quarantineKey: JSONEncoder().encode(rejected)]

        for missing in values.keys {
            defer { cleanUp() }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, data) in values {
                let recent = name == missing ? data : Data("{}".utf8)
                defaults.set(["cached": true, "recent": recent] as [String: Any], forKey: name)
                if name != missing { try data.write(to: directory.appendingPathComponent(name)) }
            }
            try await open().prepareForSync()
            let migrated = try BookmarkDatabase(url: database, create: false).read()
            XCTAssertEqual(migrated.local, records)
            XCTAssertEqual(migrated.rejected, rejected)
            XCTAssertEqual(defaults.dictionary(forKey: key)?["database"] as? Int, 1)
            XCTAssertNil(defaults.object(forKey: LegacyBookmarks.quarantineKey))
        }
    }

    func testUnreadableLegacyFileDoesNotTriggerMigrationFromTheRecoverySubset() async throws {
        defer { cleanUp() }
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(["cached": true, "recent": Data("{}".utf8)] as [String: Any], forKey: key)
        let archive = directory.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let cold = open()
        let added = await cold.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertFalse(added)
        XCTAssertEqual(defaults.dictionary(forKey: key)?["cached"] as? Bool, true)
        try FileManager.default.removeItem(at: archive)
        try JSONEncoder().encode(original).write(to: archive)
        let recovered = try await history(cold)
        XCTAssertTrue(recovered == original)
        let relaunched = try await history(open())
        XCTAssertTrue(relaunched == original)
    }

    private func legacyFallback(_ recent: Data, paired: Bool) -> [String: Any] {
        paired
            ? ["snapshot": 1, "revision": 2, "complete": false, "recent": recent, "quarantine": Data("{}".utf8)]
            : ["cached": true, "recent": recent]
    }

    func testMigratedTimestampRepairStillHonorsCloudDeletionAfterClockAdvances() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let now = Date(timeIntervalSinceReferenceDate: 765_432_100)
        let future = now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew + 1)
        let recent = try JSONEncoder().encode(["collection": ["old": PlayerBookmark(bookmarkedAt: future)]])
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: now.addingTimeInterval(1), isDeleted: true)
        let remote = try JSONEncoder().encode(["collection": ["old": deletion]])

        for paired in [false, true] {
            defer { cleanUp() }
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
            defaults.set(legacyFallback(recent, paired: paired), forKey: key)
            let store = open()
            try await store.prepareForSync()
            let corrected = try await history(store)
            XCTAssertEqual(corrected["collection"]?["old"]?.updatedAt, .distantPast)

            PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2))
            _ = try await store.mergeCloudBookmarksData(remote)
            let active = try await store.readBookmark(collectionId: "collection", tokenId: "old")
            let upload = try await store.cloudBookmarksData(ifDifferentFrom: remote)
            XCTAssertFalse(active)
            XCTAssertNil(upload)
        }
    }

    func testEditPersistsCorrectedTimestampsFromPartialRecovery() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let recent = try JSONEncoder().encode(["collection": ["old": PlayerBookmark(bookmarkedAt: .distantFuture)]])
        defaults.set(["cached": true, "recent": recent] as [String: Any], forKey: key)
        let store = open()
        try await store.prepareForSync()
        let added = await store.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(added)
        try FileManager.default.removeItem(at: directory)
        var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let saved = try cold.read().contents
        XCTAssertEqual(saved.local["collection"]?["old"]?.updatedAt, .distantPast)
        XCTAssertEqual(saved.pending, [.init(collectionId: "collection", tokenId: "new")])
    }

    func testFailedTimestampRepairRetriesEvenAfterTheOriginalDateBecomesPlausible() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        var local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        local["collection"]?["target"] = PlayerBookmark(bookmarkedAt: future)
        let original = try JSONEncoder().encode(local)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(original, forKey: key)
        try Data("blocked".utf8).write(to: directory)

        let store = open()
        let initial = try await history(store)
        XCTAssertEqual(initial["collection"]?["target"]?.updatedAt, .distantPast)
        do {
            _ = try await store.cloudBookmarksData(ifDifferentFrom: nil)
            XCTFail("Unsaved repairs must not be uploaded")
        } catch is CocoaError {}
        XCTAssertEqual(defaults.data(forKey: key), original)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        try FileManager.default.removeItem(at: directory)
        let repaired = try await history(store)
        XCTAssertTrue(repaired == initial)
        let relaunched = try await history(open())
        XCTAssertTrue(relaunched == repaired)
        XCTAssertEqual(relaunched["collection"]?["target"]?.bookmarkedAt, .distantPast)
        XCTAssertEqual(relaunched["collection"]?["target"]?.updatedAt, .distantPast)
    }

    func testFailedReadMigrationRetainsOriginalDefaultsAndRetries() async throws {
        defer { cleanUp() }
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let encoded = try JSONEncoder().encode(original)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(encoded, forKey: key)
        try Data("blocked".utf8).write(to: directory)

        let first = try await history(open())
        XCTAssertTrue(first == original)
        XCTAssertEqual(defaults.data(forKey: key), encoded)
        let restart = open()
        let restored = try await history(restart)
        XCTAssertTrue(restored == original)
        let attempted = await restart.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertFalse(attempted)
        XCTAssertEqual(defaults.data(forKey: key), encoded)

        try FileManager.default.removeItem(at: directory)
        let retried = try await history(restart)
        XCTAssertTrue(retried == original)
        XCTAssertNil(defaults.data(forKey: key))
        let saved = await restart.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(saved)
        let next = try await history(open())
        XCTAssertEqual(next["collection"]?.count, 8001)
        XCTAssertEqual(next["collection"]?["new"]?.isDeleted, false)
    }

    func testInterruptedFirstMigrationPreservesDeletionAndRepairsRecoveryBeforeEviction() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var initial = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        initial["collection"]?["target"] = PlayerBookmark(bookmarkedAt: Date().addingTimeInterval(-60))
        let legacy = try JSONEncoder().encode(initial)
        defaults.set(legacy, forKey: key)

        let writer = open()
        let active = await writer.toggleBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(active)
        let saved = try await history(writer)
        let deletion = try XCTUnwrap(saved["collection"]?["target"])
        XCTAssertTrue(deletion.isDeleted)

        defaults.setPersistentDomain([key: legacy], forName: suite)
        let restarted = try await history(open())
        XCTAssertTrue(restarted == saved)
        try FileManager.default.removeItem(at: directory)
        let recovered = try await history(open())
        XCTAssertEqual(recovered["collection"]?["target"], deletion)
    }

    func testFirstOverflowSurvivesRestartWithNoDefaultsMarker() async throws {
        defer { cleanUp() }
        let initial = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(initial))
        UserDefaults.standard.removePersistentDomain(forName: suite)

        let restarted = try await history(open())
        XCTAssertTrue(restarted == initial)
    }

    func testCompleteRecoveryCopyDoesNotReviveObsoleteDatabaseOrRejections() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let writer = open()
        let active = ["collection": ["target": PlayerBookmark(bookmarkedAt: .distantPast)]]
        let payload = try JSONEncoder().encode(active)
        _ = try await writer.mergeCloudBookmarksData(payload)
        let rejected = largeRecords(PlayerBookmark(bookmarkedAt: .distantFuture))
        _ = try await writer.mergeCloudBookmarksData(JSONEncoder().encode(rejected))
        let oldMarker = try XCTUnwrap(defaults.dictionary(forKey: key))
        let obsolete = try Data(contentsOf: archive)

        _ = try await writer.mergeCloudBookmarksData(payload)
        let removed = await writer.toggleBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(removed)
        let expected = try await history(writer)
        XCTAssertEqual(expected["collection"]?.count, 1)
        defaults.set(oldMarker, forKey: key)
        let interrupted = try await history(open())
        XCTAssertTrue(interrupted == expected)

        let inline = open()
        let confirmed = try await history(inline)
        XCTAssertTrue(confirmed == expected)
        let added = await inline.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(added)
        try obsolete.write(to: archive, options: .atomic)
        let restarted = try await history(open())
        XCTAssertEqual(restarted["collection"]?.count, 2)
        XCTAssertEqual(restarted["collection"]?["target"]?.isDeleted, true)
        XCTAssertEqual(restarted["collection"]?["new"]?.isDeleted, false)
    }

    func testNewerDatabaseWinsOverInterruptedCompleteRecoveryCopy() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let writer = open()
        let rejected = largeRecords(PlayerBookmark(bookmarkedAt: .distantFuture))
        _ = try await writer.mergeCloudBookmarksData(JSONEncoder().encode(rejected))
        _ = try await writer.mergeCloudBookmarksData(Data("{}".utf8))
        let inline = open()
        let empty = try await inline.readBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(empty)
        let prior = try XCTUnwrap(defaults.dictionary(forKey: key))
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await inline.mergeCloudBookmarksData(JSONEncoder().encode(local))
        defaults.set(prior, forKey: key)
        let recovered = try await history(open())
        XCTAssertTrue(recovered == local)
    }

    func testOlderFileCannotRollBackAValidatedArchiveWhileRunning() async throws {
        defer { cleanUp() }
        var local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        local["collection"]?["target"] = PlayerBookmark(bookmarkedAt: Date().addingTimeInterval(-60))
        let store = open()
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(local))
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let older = try Data(contentsOf: archive)
        let active = await store.toggleBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(active)
        let current = try await history(store)

        try older.write(to: archive, options: .atomic)
        try await store.prepareForSync()
        let restored = try await history(open())
        XCTAssertTrue(restored == current)
        try FileManager.default.removeItem(at: archive)
        let offline = try await open().readBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(offline)
    }

    func testUnmarkedLegacyFileCannotOverrideInlineDefaults() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let local = ["collection": ["kept": PlayerBookmark(bookmarkedAt: .distantPast)]]
        defaults.set(try JSONEncoder().encode(local), forKey: key)
        let stale = ["collection": ["obsolete": PlayerBookmark(bookmarkedAt: Date())]]
        let oldFile = LegacyBookmarks.Snapshot(bookmarks: try JSONEncoder().encode(stale), quarantine: nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(oldFile).write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))
        let restored = try await history(open())
        XCTAssertEqual(restored, local)
    }

    func testFailedReplacementDoesNotPublishChangesOrOrphanPreviousFile() async throws {
        defer { cleanUp() }
        let savedDirectory = directory.appendingPathExtension("saved")
        defer { try? FileManager.default.removeItem(at: savedDirectory) }
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let store = open()
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(original))
        try FileManager.default.moveItem(at: directory, to: savedDirectory)
        try Data("blocked".utf8).write(to: directory)

        let token = try XCTUnwrap(original["collection"]?.keys.first)
        let remainsBookmarked = await store.toggleBookmark(collectionId: "collection", tokenId: token)
        XCTAssertTrue(remainsBookmarked)
        do {
            let remote: Records = ["collection": ["other": PlayerBookmark(bookmarkedAt: Date())]]
            _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(remote))
            XCTFail("Expected the storage error to reach the cloud sync caller")
        } catch is CocoaError {}
        let current = try await history(store)
        XCTAssertTrue(current == original)

        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: savedDirectory, to: directory)
        let restored = try await history(open())
        XCTAssertTrue(restored == original)
    }

    func testWarmArchiveRepairRetriesAfterBlockedDirectoryAndRestoresQuarantine() async throws {
        defer { cleanUp() }
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let rejected = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        let token = try XCTUnwrap(local["collection"]?.keys.first)
        var remote = local
        remote["collection"]?[token] = rejected
        let payload = try JSONEncoder().encode(remote)
        let store = open()
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(local))
        _ = try await store.mergeCloudBookmarksData(payload)
        let files = FileManager.default
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let original = try BookmarkDatabase(url: archive, create: false).read()
        try files.removeItem(at: directory)
        let obstacle = Data("blocked".utf8)
        try obstacle.write(to: directory)

        do {
            _ = try await store.mergeCloudBookmarksData(payload)
            XCTFail("A blocked path must fail the sync")
        } catch is CocoaError {}
        XCTAssertEqual(try Data(contentsOf: directory), obstacle)
        try files.removeItem(at: directory)
        _ = try await store.mergeCloudBookmarksData(payload)
        let repaired = try BookmarkDatabase(url: archive, create: false).read()
        XCTAssertEqual(repaired, original)
        let restarted = open()
        let active = try await restarted.readBookmark(collectionId: "collection", tokenId: token)
        XCTAssertTrue(active)
        let restored = try await history(restarted)
        XCTAssertTrue(restored == remote)
    }

    func testWarmCacheCannotOverwriteAReplacedCorruptArchive() async throws {
        defer { cleanUp() }
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let payload = try JSONEncoder().encode(local)
        let store = open()
        _ = try await store.mergeCloudBookmarksData(payload)
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let original = try Data(contentsOf: archive)
        let corrupt = Data("invalid".utf8)
        try corrupt.write(to: archive, options: .atomic)
        let unavailable = expectation(forNotification: .playerBookmarksDidChange, object: nil)
        let added = await store.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertFalse(added)
        do {
            _ = try await store.mergeCloudBookmarksData(payload)
            XCTFail("A corrupt archive must fail the sync")
        } catch is CocoaError {}
        await fulfillment(of: [unavailable], timeout: 2)
        XCTAssertEqual(try Data(contentsOf: archive), corrupt)
        try original.write(to: archive, options: .atomic)
        let recovered = expectation(forNotification: .playerBookmarksDidChange, object: nil)
        _ = try await store.mergeCloudBookmarksData(payload)
        await fulfillment(of: [recovered], timeout: 2)
        try FileManager.default.removeItem(at: archive)
        _ = try await store.mergeCloudBookmarksData(payload)
        let restored = try await history(open())
        XCTAssertTrue(restored == local)
    }

    func testEvictionAfterInvalidNestedReplacementRestoresTheEntireValidatedPair() async throws {
        defer { cleanUp() }
        let store = open()
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let token = try XCTUnwrap(local["collection"]?.keys.first)
        let deletion = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(local))
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(["collection": [token: deletion]]))
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let original = try BookmarkDatabase(url: archive, create: false).read()
        XCTAssertFalse(original.rejected.isEmpty)

        try executeBookmarkSQL("UPDATE bookmarks SET rejected = x'ff' WHERE rejected IS NOT NULL", in: archive)
        let corrupt = try Data(contentsOf: archive)
        let added = await store.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertFalse(added)
        do {
            _ = try await store.readBookmark(collectionId: "collection", tokenId: token)
            XCTFail("A failed write must force the replacement to be validated on the next read")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
        do {
            _ = try await store.cloudBookmarksData(ifDifferentFrom: nil)
            XCTFail("An invalid replacement must keep blocking uploads")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
        XCTAssertEqual(try Data(contentsOf: archive), corrupt)

        try FileManager.default.removeItem(at: archive)
        let recovered = try await store.readBookmark(collectionId: "collection", tokenId: token)
        XCTAssertTrue(recovered)
        let repaired = try BookmarkDatabase(url: archive, create: false).read()
        XCTAssertEqual(repaired, original)
    }

    func testInterruptedArchiveCommitRepairsRecoveryBeforeColdEviction() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let writer = open()
        var history = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let active = PlayerBookmark(bookmarkedAt: now.addingTimeInterval(-60))
        history["collection"]?["removed"] = active
        history["collection"]?["protected"] = active
        _ = try await writer.mergeCloudBookmarksData(JSONEncoder().encode(history))
        let oldMarker = try XCTUnwrap(defaults.dictionary(forKey: key))

        history["collection"]?["removed"] = PlayerBookmark(
            bookmarkedAt: active.bookmarkedAt, updatedAt: now, isDeleted: true
        )
        history["collection"]?["protected"] = PlayerBookmark(
            bookmarkedAt: active.bookmarkedAt, updatedAt: future, isDeleted: true
        )
        let payload = try JSONEncoder().encode(history)
        _ = try await writer.mergeCloudBookmarksData(payload)
        defaults.set(oldMarker, forKey: key)
        let reader = open()
        let unchanged = try await reader.mergeCloudBookmarksData(payload)
        XCTAssertFalse(unchanged.didChangeLocalValue)

        try FileManager.default.removeItem(at: directory)
        let offline = open()
        let removed = try await offline.readBookmark(collectionId: "collection", tokenId: "removed")
        XCTAssertFalse(removed)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        _ = try await offline.mergeCloudBookmarksData(payload)
        let protected = try await offline.readBookmark(collectionId: "collection", tokenId: "protected")
        XCTAssertTrue(protected)
    }

    func testValidatedReplacementBecomesTheRecoveryCopyEvenWhenSmall() async throws {
        defer { cleanUp() }
        let store = open()
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(original))
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let local = ["other": ["replacement": PlayerBookmark(bookmarkedAt: .distantPast)]]
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let oldMarker = try XCTUnwrap(defaults.dictionary(forKey: key))
        var replacement = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        try replacement.save(local, rejected: [:])
        defaults.set(oldMarker, forKey: key)

        let changed = expectation(forNotification: .playerBookmarksDidChange, object: nil)
        let refreshed = try await store.mergeCloudBookmarksData(JSONEncoder().encode(local))
        XCTAssertEqual(refreshed, .ignored)
        await fulfillment(of: [changed], timeout: 2)
        try FileManager.default.removeItem(at: archive)
        let fallback = try await history(open())
        XCTAssertEqual(fallback, local)
        let restored = try await store.cloudBookmarksData(ifDifferentFrom: nil)
        XCTAssertEqual(try JSONDecoder().decode(Records.self, from: XCTUnwrap(restored)), local)
        let offline = try await history(open())
        XCTAssertEqual(offline, local)
    }

    func testFailedLocalSaveKeepsAnUnseenCloudVersionEligible() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let store = open()
        var history = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        history["collection"]?["target"] = PlayerBookmark(bookmarkedAt: now.addingTimeInterval(48 * 3600))
        let parent = try JSONEncoder().encode(history)
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: now.addingTimeInterval(72 * 3600), isDeleted: true)
        let child = try JSONEncoder().encode(["collection": ["target": deletion]])
        _ = try await store.mergeCloudBookmarksData(parent)
        _ = try await store.mergeCloudBookmarksData(child, preservingUnseen: true)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(50 * 3600))
        _ = try await store.mergeCloudBookmarksData(parent, preservingUnseen: true)

        let savedDirectory = directory.appendingPathExtension("saved")
        defer { try? FileManager.default.removeItem(at: savedDirectory) }
        try FileManager.default.moveItem(at: directory, to: savedDirectory)
        try Data("blocked".utf8).write(to: directory)
        let unchanged = await store.toggleBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertTrue(unchanged)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: savedDirectory, to: directory)

        _ = try await store.mergeCloudBookmarksData(child)
        let active = try await store.readBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(active)
    }

    func testCompleteLegacyReadReplacesSupersededRejections() async throws {
        defer { cleanUp() }
        let now = Date()
        let local = ["collection": ["token": PlayerBookmark(bookmarkedAt: now)]]
        let obsolete = ["collection": ["token": PlayerBookmark(bookmarkedAt: .distantFuture)]]
        let current = ["collection": ["token": PlayerBookmark(bookmarkedAt: now.addingTimeInterval(48 * 3600))]]
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(try JSONEncoder().encode(local), forKey: key)
        defaults.set(try JSONEncoder().encode(obsolete), forKey: key + ".quarantinedRemote")
        let store = open()
        let before = try await history(store)
        XCTAssertEqual(before, obsolete)
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(current))
        let after = try await history(open())
        XCTAssertEqual(after, current)
    }

    func testEvictionPreservesQuarantineForLaterLocalEdits() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let rejectedAt = now.addingTimeInterval(2 * 86400)
        var remote = largeRecords(PlayerBookmark(bookmarkedAt: now, updatedAt: now.addingTimeInterval(70 * 86400)))
        remote["collection"]?["added"] = PlayerBookmark(bookmarkedAt: now, updatedAt: rejectedAt, isDeleted: true)
        remote["collection"]?["removed"] = PlayerBookmark(bookmarkedAt: now, updatedAt: rejectedAt)
        let payload = try JSONEncoder().encode(remote)
        let store = open()
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(local))
        _ = await store.toggleBookmark(collectionId: "collection", tokenId: "removed")
        _ = try await store.mergeCloudBookmarksData(payload)
        let added = await store.toggleBookmark(collectionId: "collection", tokenId: "added")
        let removed = await store.toggleBookmark(collectionId: "collection", tokenId: "removed")
        XCTAssertTrue(added)
        XCTAssertFalse(removed)

        try FileManager.default.removeItem(at: directory)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(rejectedAt)
        let restored = open()
        let result = try await restored.mergeCloudBookmarksData(payload)
        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: false))
        let stillAdded = await restored.isBookmarked(collectionId: "collection", tokenId: "added")
        let stillRemoved = await restored.isBookmarked(collectionId: "collection", tokenId: "removed")
        XCTAssertTrue(stillAdded)
        XCTAssertFalse(stillRemoved)
        let outbound = try await history(restored)
        XCTAssertEqual(outbound["collection"]?["added"], remote["collection"]?["added"])
        XCTAssertEqual(outbound["collection"]?["removed"], remote["collection"]?["removed"])
    }

    func testPendingEditSurvivesEvictionAlongsideTheFullRecentSubset() async throws {
        defer { cleanUp() }
        let store = open()
        let added = await store.toggleBookmark(collectionId: "edits", tokenId: "new")
        XCTAssertTrue(added)
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(local))
        try FileManager.default.removeItem(at: directory)

        var cold = BookmarkStorage(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), overflowDirectory: directory)
        let restored = try cold.read().contents
        XCTAssertEqual(restored.pending, [.init(collectionId: "edits", tokenId: "new")])
        XCTAssertEqual(restored.local["edits"]?["new"]?.isDeleted, false)
        XCTAssertEqual(restored.local["collection"]?.count, 2048)
    }

    func testCompressedHistoryReservesSpaceForTheEarliestUnrelatedRejection() async throws {
        try await checkEarliestRejection(token: "offline")
    }

    func testEarliestRejectionSurvivesWhenItsTokenOnlyFitsAfterCompression() async throws {
        try await checkEarliestRejection(token: String(repeating: "x", count: 60_000))
    }

    private func checkEarliestRejection(token: String) async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: now.addingTimeInterval(2 * 86400), isDeleted: true)
        let later = PlayerBookmark(bookmarkedAt: now.addingTimeInterval(5 * 86400))
        let matching = RejectedBookmarkVersions(later, depth: 0)
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast), count: 4600)
        var rejected = local.mapValues { $0.mapValues { _ in matching } }
        rejected["other"] = largeRecords(later)["collection"]?.mapValues { _ in matching }
        rejected["collection"]?[token] = RejectedBookmarkVersions(deletion, depth: 0)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        try writer.save(local, rejected: rejected)
        try FileManager.default.removeItem(at: directory)

        var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let restored = try cold.read().contents
        XCTAssertTrue(restored.local == local)
        XCTAssertTrue(restored.rejected["collection"] == rejected["collection"])
        try await assertOfflineAddSurvives(deletion, token: token)
    }

    func testCompressedPendingEditsRetainRecentHistoryAndUnrelatedRejectionsAfterEviction() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let bookmark = PlayerBookmark(bookmarkedAt: now)
        var local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        local["collection"]?["recent"] = bookmark
        let edits = Dictionary(uniqueKeysWithValues: (0..<1800).map { _ in (UUID().uuidString, bookmark) })
        local["edits"] = edits
        let pending = Set(edits.keys.map { PlayerBookmarkPresentationState.Target(collectionId: "edits", tokenId: $0) })
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)
        let later = PlayerBookmark(bookmarkedAt: now, updatedAt: future.addingTimeInterval(48 * 3600), isDeleted: true)
        let matching = RejectedBookmarkVersions(later, depth: 0)
        var rejected = largeRecords(later).mapValues { $0.mapValues { _ in matching } }
        rejected["edits"] = edits.mapValues { _ in matching }
        rejected["collection"]?["offline"] = RejectedBookmarkVersions(deletion, depth: 0)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        try writer.save(local, rejected: rejected, pending: pending)
        try FileManager.default.removeItem(at: directory)

        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let recovered = try reader.read().contents
        XCTAssertEqual(recovered.pending, pending)
        XCTAssertEqual(recovered.local["edits"], edits)
        XCTAssertEqual(recovered.local["collection"]?["recent"], bookmark)
        XCTAssertEqual(recovered.rejected["edits"], rejected["edits"])
        XCTAssertEqual(recovered.rejected["collection"]?["offline"], RejectedBookmarkVersions(deletion, depth: 0))
        try await assertOfflineAddSurvives(deletion)
    }

    private func assertOfflineAddSurvives(_ deletion: PlayerBookmark, token: String = "offline") async throws {
        let added = await open().toggleBookmark(collectionId: "collection", tokenId: token)
        XCTAssertTrue(added)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(deletion.updatedAt)
        let restarted = open()
        _ = try await restarted.mergeCloudBookmarksData(JSONEncoder().encode(["collection": [token: deletion]]))
        let retained = try await restarted.readBookmark(collectionId: "collection", tokenId: token)
        XCTAssertTrue(retained)
    }

    func testOverflowingQuarantineProtectsTheEntireInlineHistory() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let rejectedAt = now.addingTimeInterval(2 * 86400)
        let token = String(repeating: "x", count: 24_000)
        var local = Records()
        for index in 0..<1000 {
            local["collection", default: [:]][String(index)] = PlayerBookmark(bookmarkedAt: now)
        }
        local["collection"]?[token] = PlayerBookmark(bookmarkedAt: now.addingTimeInterval(-60))
        var remote = largeRecords(PlayerBookmark(bookmarkedAt: now, updatedAt: now.addingTimeInterval(70 * 86400)))
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: rejectedAt, isDeleted: true)
        remote["collection"]?[token] = deletion
        remote["collection"]?["offline"] = deletion
        let payload = try JSONEncoder().encode(remote)
        let store = open()
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(local))
        _ = try await store.mergeCloudBookmarksData(payload)
        try FileManager.default.removeItem(at: directory)
        let offline = open()
        let added = await offline.toggleBookmark(collectionId: "collection", tokenId: "offline")
        XCTAssertTrue(added)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(rejectedAt)
        let restarted = open()
        _ = try await restarted.mergeCloudBookmarksData(payload)
        for id in [token, "offline"] {
            let retained = await restarted.isBookmarked(collectionId: "collection", tokenId: id)
            XCTAssertTrue(retained)
        }
    }
}
