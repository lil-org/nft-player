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

    private func largeRecords(_ value: PlayerBookmark) -> Records {
        var tokens = [String: PlayerBookmark]()
        for _ in 0..<8000 { tokens[UUID().uuidString] = value }
        return ["collection": tokens]
    }

    private func history(_ store: PlayerBookmarksStore) async throws -> Records {
        let data = await store.syncedBookmarksData()
        return try JSONDecoder().decode(Records.self, from: XCTUnwrap(data))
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
            let defaults = RecordingDefaults(domain: suite)
            defaults.setPersistentDomain(legacy, forName: suite)
            defaults.snapshots.removeAll()
            var writer = BookmarkStorage(defaults: defaults, overflowDirectory: location)
            let original = try writer.read().contents
            XCTAssertEqual(original.local, active)
            XCTAssertEqual(original.rejected["collection"]?["target"], eligible)
            try writer.save(removed, rejected: ["collection": ["target": blocked]])
            XCTAssertEqual(try writer.read().contents.local, removed)
            var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: location)
            let final = try restarted.read().contents
            XCTAssertEqual(final.local, removed)
            XCTAssertEqual(final.rejected["collection"]?["target"], blocked)
            XCTAssertFalse(defaults.snapshots.isEmpty)
            for snapshot in defaults.snapshots {
                defaults.setPersistentDomain(snapshot, forName: suite)
                var reader = BookmarkStorage(defaults: defaults, overflowDirectory: location)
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
        var storage = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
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
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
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

    private func restoreArchiveAfterColdFallback() async throws -> (store: PlayerBookmarksStore, original: Records) {
        let original = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(original))
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let backup = try Data(contentsOf: archive)
        try FileManager.default.removeItem(at: archive)
        let cold = open()
        let subset = try await history(cold)
        XCTAssertLessThan(try XCTUnwrap(subset["collection"]?.count), 8000)
        try backup.write(to: archive, options: .atomic)
        return (cold, original)
    }

    func testSyncRechecksArchiveAfterColdFallback() async throws {
        defer { cleanUp() }
        let (store, original) = try await restoreArchiveAfterColdFallback()
        try await store.prepareForSync()
        let restored = try await history(store)
        XCTAssertTrue(restored == original)
    }

    func testConfirmationsDuringRecoveryKeepReturningArchiveReadable() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var writer = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        var local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        let edit = PlayerBookmark(bookmarkedAt: Date())
        let edits = ["read": edit, "uploaded": edit, "offline": edit]
        local["edits"] = edits
        let pending = Set(edits.keys.map { PlayerBookmarkPresentationState.Target(collectionId: "edits", tokenId: $0) })
        try writer.save(local, rejected: [:], pending: pending)
        let revision = try XCTUnwrap(writer.current?.snapshot.revision)
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let backup = try Data(contentsOf: archive)
        try FileManager.default.removeItem(at: archive)

        let cold = open()
        _ = try await cold.mergeCloudBookmarksData(JSONEncoder().encode(["edits": ["read": edit]]))
        try await cold.confirmPublished(["edits": ["uploaded": edit]])
        let marker = try XCTUnwrap(defaults.dictionary(forKey: key))
        XCTAssertEqual(marker["complete"] as? Bool, false)
        XCTAssertEqual(marker["revision"] as? Int, revision)
        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let recovered = try reader.read().contents
        XCTAssertNotEqual(recovered.local, local)
        XCTAssertEqual(recovered.pending, [.init(collectionId: "edits", tokenId: "offline")])

        try backup.write(to: archive, options: .atomic)
        try await cold.prepareForSync()
        let restored = try await history(cold)
        XCTAssertTrue(restored == local)
        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let reopened = try restarted.read().contents
        XCTAssertTrue(reopened.local == local)
        XCTAssertEqual(reopened.pending, recovered.pending)
    }

    func testEditAfterColdFallbackPreservesReturnedArchiveWithoutSync() async throws {
        defer { cleanUp() }
        let (store, original) = try await restoreArchiveAfterColdFallback()
        let added = await store.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(added)
        var persisted = try await history(open())
        XCTAssertEqual(persisted["collection"]?.removeValue(forKey: "new")?.isDeleted, false)
        XCTAssertTrue(persisted == original)
    }

    func testArchiveReturningBetweenReadAndSaveRejectsThePartialWrite() async throws {
        defer { cleanUp() }
        let local = largeRecords(PlayerBookmark(bookmarkedAt: .distantPast))
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(local))
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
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
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let backup = try Data(contentsOf: archive)
        let damaged = Data("invalid".utf8)
        let nested = BookmarkStorage.Snapshot(bookmarks: Data("{}".utf8), quarantine: damaged)
        for invalid in [damaged, try PropertyListEncoder().encode(nested)] {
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

    func testInterruptedReturnToInlineDoesNotReviveObsoleteArchiveOrRejections() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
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
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        let added = await inline.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(added)
        try obsolete.write(to: archive, options: .atomic)
        let restarted = try await history(open())
        XCTAssertEqual(restarted["collection"]?.count, 2)
        XCTAssertEqual(restarted["collection"]?["target"]?.isDeleted, true)
        XCTAssertEqual(restarted["collection"]?["new"]?.isDeleted, false)
    }

    func testInterruptedSecondOverflowRecoversNewerArchiveOverCompleteInlineCopy() async throws {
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
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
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
        let oldFile = BookmarkStorage.Snapshot(bookmarks: try JSONEncoder().encode(stale), quarantine: nil)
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
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let original = try PropertyListDecoder().decode(BookmarkStorage.Snapshot.self, from: Data(contentsOf: archive))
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
        let repaired = try PropertyListDecoder().decode(BookmarkStorage.Snapshot.self, from: Data(contentsOf: archive))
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
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let original = try Data(contentsOf: archive)
        let corrupt = Data("invalid".utf8)
        try corrupt.write(to: archive, options: .atomic)
        let added = await store.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertFalse(added)
        let unavailable = expectation(forNotification: .playerBookmarksDidChange, object: nil)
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
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let decoder = PropertyListDecoder()
        let original = try decoder.decode(BookmarkStorage.Snapshot.self, from: Data(contentsOf: archive))
        XCTAssertNotNil(original.quarantine)

        let replacement = BookmarkStorage.Snapshot(bookmarks: Data("{}".utf8), quarantine: Data("invalid".utf8))
        let corrupt = try PropertyListEncoder().encode(replacement)
        try corrupt.write(to: archive, options: .atomic)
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
        let repaired = try decoder.decode(BookmarkStorage.Snapshot.self, from: Data(contentsOf: archive))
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
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let local = ["other": ["replacement": PlayerBookmark(bookmarkedAt: .distantPast)]]
        let replacement = BookmarkStorage.Snapshot(bookmarks: try JSONEncoder().encode(local), quarantine: nil)
        try PropertyListEncoder().encode(replacement).write(to: archive, options: .atomic)

        let changed = expectation(forNotification: .playerBookmarksDidChange, object: nil)
        let refreshed = try await store.mergeCloudBookmarksData(replacement.bookmarks)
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

        let added = await open().toggleBookmark(collectionId: "collection", tokenId: "offline")
        XCTAssertTrue(added)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        let restarted = open()
        _ = try await restarted.mergeCloudBookmarksData(JSONEncoder().encode(["collection": ["offline": deletion]]))
        let retained = try await restarted.readBookmark(collectionId: "collection", tokenId: "offline")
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
