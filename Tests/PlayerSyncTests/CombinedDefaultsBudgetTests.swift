import Foundation
import XCTest
@_spi(Testing) @testable import PlayerSync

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

    func testEvictionUnderBudgetPressureKeepsOlderPendingEditsAndTheirRejections() throws {
        defer { cleanUp() }
        let defaults = RecordingDefaults(domain: suite)
        defaults.set(Data(count: 995_000), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        var local = bookmarks(8_000)
        let edits = [
            "added": PlayerBookmark(bookmarkedAt: .distantPast),
            "removed": PlayerBookmark(bookmarkedAt: .distantPast, isDeleted: true)
        ]
        local["edits"] = edits
        let pending = Set(edits.keys.map { PlayerBookmarkPresentationState.Target(collectionId: "edits", tokenId: $0) })
        let rejected = [
            "added": RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true), depth: 1),
            "removed": RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture), depth: 2)
        ]
        let earlier = PlayerBookmark(bookmarkedAt: Date.distantFuture.addingTimeInterval(-60))
        var quarantine = bookmarks(500).mapValues { $0.mapValues { _ in RejectedBookmarkVersions(earlier, depth: 1) } }
        quarantine["edits"] = rejected
        try library.save(local, rejected: quarantine, pending: pending)

        let recovered = try recoverAfterEviction()
        XCTAssertEqual(recovered.pending, pending)
        XCTAssertEqual(recovered.local["edits"], edits)
        XCTAssertEqual(recovered.rejected["edits"], rejected)
        for snapshot in defaults.snapshots {
            XCTAssertLessThan(try size(snapshot), 1_000_000)
        }
    }

    private func savePendingEdits(
        defaults: UserDefaults, rejected: BookmarkStorage.Quarantine = [:]
    ) throws -> (local: BookmarkStorage.Records, pending: BookmarkStorage.Pending) {
        defaults.set(Data(count: 995_000), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        var local = bookmarks(8_000)
        let edits = try XCTUnwrap(bookmarks(140)["collection"])
        local["edits"] = edits
        let pending = Set(edits.keys.map { PlayerBookmarkPresentationState.Target(collectionId: "edits", tokenId: $0) })
        try library.save(local, rejected: rejected, pending: pending)
        return (local, pending)
    }

    private func recoverAfterEviction() throws -> BookmarkStorage.Contents {
        try FileManager.default.removeItem(at: directory)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try assertBudget(defaults)
        var reopened = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        return try reopened.read().contents
    }

    func testEvictionKeepsUnrelatedRejectionWhenPendingEditsNeedMostOfTheBudget() throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deletion = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        let rejected = ["collection": ["new": RejectedBookmarkVersions(deletion, depth: 1)]]
        let (local, pending) = try savePendingEdits(defaults: defaults, rejected: rejected)

        let recovered = try recoverAfterEviction()
        XCTAssertEqual(recovered.pending, pending)
        XCTAssertEqual(recovered.local["edits"], local["edits"])
        XCTAssertEqual(recovered.rejected, rejected)
    }

    func testConfirmationPreservesTheOnlyRecoveryCopyUntilSpaceIsAvailable() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let budgetDomain = suite + ".pressure"
        defer {
            defaults.removePersistentDomain(forName: budgetDomain)
            cleanUp()
        }
        let deletion = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        let rejected = ["collection": ["new": RejectedBookmarkVersions(deletion, depth: 1)]]
        let (_, pending) = try savePendingEdits(defaults: defaults, rejected: rejected)
        try FileManager.default.removeItem(at: directory)
        let marker = try XCTUnwrap(defaults.dictionary(forKey: bookmarkKey))
        var storage = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: budgetDomain)
        let original = try storage.read().contents
        defaults.setPersistentDomain(["occupied": Data(count: 999_000)], forName: budgetDomain)
        try storage.save(original.local, rejected: rejected, pending: [])
        XCTAssertEqual(storage.current?.pending, pending)
        XCTAssertTrue(NSDictionary(dictionary: marker).isEqual(to: try XCTUnwrap(defaults.dictionary(forKey: bookmarkKey))))

        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: budgetDomain)
        let recovered = try restarted.read().contents
        XCTAssertTrue(recovered.local == original.local)
        XCTAssertEqual(recovered.rejected, rejected)
        XCTAssertEqual(recovered.pending, pending)

        defaults.removePersistentDomain(forName: budgetDomain)
        defaults.removeObject(forKey: "occupied")
        try restarted.save(recovered.local, rejected: rejected, pending: [])
        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let confirmed = try reader.read().contents
        XCTAssertTrue(confirmed.pending.isEmpty)
        XCTAssertTrue(confirmed.local == original.local)
        XCTAssertEqual(confirmed.rejected, rejected)
    }

    func testPublishedPartitionsConfirmMatchingEditsBeforeSavingRejectionsUnderPressure() async throws {
        try await verifyPublishedEdits(needsUpload: false)
    }

    func testPublishedEditsFreeSpaceEvenWhenOneUploadRemains() async throws {
        try await verifyPublishedEdits(needsUpload: true)
    }

    private func verifyPublishedEdits(needsUpload: Bool) async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let (local, pending) = try savePendingEdits(defaults: defaults)
        let conflicts = Set(pending.prefix(66))
        let deletion = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        var cloud = local
        var expectedPending = conflicts
        if needsUpload {
            let missing = try XCTUnwrap(pending.subtracting(conflicts).first)
            cloud["edits"]?[missing.tokenId] = nil
            expectedPending.insert(missing)
        }
        var rejected = BookmarkStorage.Quarantine()
        for target in conflicts {
            cloud["edits"]?[target.tokenId] = deletion
            rejected["edits", default: [:]][target.tokenId] = RejectedBookmarkVersions(deletion, depth: 1)
        }
        var tree = BookmarkPartitions(branches: [BookmarkPartitions.root])
        let seed = try tree.plan(for: cloud, forcing: [])
        for (prefix, data) in seed.uploads {
            tree.leaves[prefix] = try await BookmarkPartitions.decode(data, at: prefix)
        }
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        do {
            _ = try await store.partitionPlan(tree, forcing: [], preservingUnseen: false, unpublished: [BookmarkPartitions.root])
            XCTFail("Unpublished partitions must keep all pending edits")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        let plan = try await store.partitionPlan(tree, forcing: [], preservingUnseen: false)
        XCTAssertEqual(plan.uploads.count, needsUpload ? 1 : 0)
        XCTAssertTrue(plan.splits.isEmpty)

        let recovered = try recoverAfterEviction()
        XCTAssertEqual(recovered.pending, expectedPending)
        XCTAssertEqual(recovered.rejected, rejected)
        for target in expectedPending {
            XCTAssertEqual(recovered.local["edits"]?[target.tokenId], local["edits"]?[target.tokenId])
        }
    }

    private func assertMergeOutOfSpace(
        _ payload: Data, in store: PlayerBookmarksStore, preservingUnseen: Bool = false, line: UInt = #line
    ) async {
        do {
            _ = try await store.mergeCloudBookmarksData(payload, preservingUnseen: preservingUnseen)
            XCTFail("Expected the bookmark merge to exceed the remaining defaults budget", line: line)
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace, line: line)
        }
    }

    private func storeAfterFailedRejectionSave(
        defaults: UserDefaults, remote: PlayerBookmark, archiveBackup: URL? = nil, rejected: BookmarkStorage.Quarantine = [:]
    ) async throws -> (store: PlayerBookmarksStore, payload: Data, edits: [String: PlayerBookmark]) {
        let (local, _) = try savePendingEdits(defaults: defaults, rejected: rejected)
        let edits = try XCTUnwrap(local["edits"])
        var cloud = ["edits": edits.mapValues { _ in remote }]
        if let archiveBackup {
            cloud["offline"] = ["new": remote]
            try FileManager.default.moveItem(at: directory.appendingPathComponent("BookmarkSnapshot.plist"), to: archiveBackup)
        }
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        let payload = try JSONEncoder().encode(cloud)
        await assertMergeOutOfSpace(payload, in: store, preservingUnseen: archiveBackup != nil)
        let outbound = try await store.cloudBookmarksData(ifDifferentFrom: payload)
        XCTAssertEqual(try JSONDecoder().decode(BookmarkStorage.Records.self, from: XCTUnwrap(outbound))["edits"], edits)

        defaults.removeObject(forKey: "occupied")
        return (store, payload, edits)
    }

    func testFailedRejectionSaveStillProtectsPendingEditsWhenCloudDatesBecomePlausible() async throws {
        try await verifyRejectionRetry(restoringArchive: false)
    }

    func testRestoringSameArchiveKeepsArchivedAndRetriedRejections() async throws {
        try await verifyRejectionRetry(restoringArchive: true)
    }

    private func verifyRejectionRetry(restoringArchive: Bool) async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let deleted = PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)
        let archived = PlayerBookmark(bookmarkedAt: now, updatedAt: now.addingTimeInterval(72 * 3600), isDeleted: true)
        let backup = restoringArchive ? directory.appendingPathComponent("backup") : nil
        var rejected = BookmarkStorage.Quarantine()
        if restoringArchive {
            rejected = bookmarks(500).mapValues { $0.mapValues { _ in RejectedBookmarkVersions(deleted, depth: 1) } }
            rejected["offline"] = ["new": RejectedBookmarkVersions(archived, depth: 1)]
        }
        let (store, payload, edits) = try await storeAfterFailedRejectionSave(
            defaults: defaults, remote: deleted, archiveBackup: backup, rejected: rejected
        )
        var expected = Set(edits.keys.map { PlayerBookmarkPresentationState.Target(collectionId: "edits", tokenId: $0) })
        if let backup {
            var subset = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
            XCTAssertNil(try subset.read().contents.rejected["offline"]?["new"])
            try FileManager.default.moveItem(at: backup, to: directory.appendingPathComponent("BookmarkSnapshot.plist"))
            try await store.prepareForSync()
            let added = await store.toggleBookmark(collectionId: "offline", tokenId: "new")
            XCTAssertTrue(added)
            expected.insert(.init(collectionId: "offline", tokenId: "new"))
        }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        _ = try await store.mergeCloudBookmarksData(payload)
        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let recovered = try restarted.read().contents
        XCTAssertTrue(recovered.local["edits"] == edits)
        XCTAssertEqual(recovered.local["collection"]?.count, 8_000)
        XCTAssertEqual(recovered.pending, expected)
        XCTAssertEqual(recovered.rejected["edits"]?.count, edits.count)
        if restoringArchive {
            XCTAssertEqual(recovered.local["offline"]?["new"]?.isDeleted, false)
            let versions = try XCTUnwrap(recovered.rejected["offline"]?["new"])
            XCTAssertEqual(versions[archived]?.depth, 1)
            XCTAssertEqual(versions[deleted]?.depth, 0)
            let next = PlayerBookmarksStore(
                userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
            )
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(archived.updatedAt)
            _ = try await next.mergeCloudBookmarksData(JSONEncoder().encode(["offline": ["new": archived]]))
            let kept = try await next.readBookmark(collectionId: "offline", tokenId: "new")
            XCTAssertTrue(kept)
        }
    }

    func testRestoringBookmarkOmittedFromRecoveryProtectsSubsequentDeletion() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let (local, _) = try savePendingEdits(defaults: defaults)
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let backup = directory.appendingPathComponent("backup")
        try FileManager.default.moveItem(at: archive, to: backup)
        var subset = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let recovered = try subset.read().contents.local
        let token = try XCTUnwrap(local["collection"]?.keys.first { recovered["collection"]?[$0] == nil })
        let remote = PlayerBookmark(bookmarkedAt: now, updatedAt: future)
        let edits = try XCTUnwrap(local["edits"]).mapValues { _ in remote }
        let payload = try JSONEncoder().encode(["edits": edits, "collection": [token: remote]])
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        await assertMergeOutOfSpace(payload, in: store, preservingUnseen: true)

        defaults.removeObject(forKey: "occupied")
        try FileManager.default.moveItem(at: backup, to: archive)
        let active = try await store.readBookmark(collectionId: "collection", tokenId: token)
        XCTAssertTrue(active)
        let bookmarked = await store.toggleBookmark(collectionId: "collection", tokenId: token)
        XCTAssertFalse(bookmarked)

        let restarted = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        _ = try await restarted.mergeCloudBookmarksData(payload)
        let restored = try await restarted.readBookmark(collectionId: "collection", tokenId: token)
        XCTAssertFalse(restored)
    }

    func testRestoringUnnumberedArchiveProtectsLocalDeletionAfterRestart() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let active = PlayerBookmark(bookmarkedAt: now)
        let marker: [String: Any] = [
            "snapshot": 1, "complete": false, "quarantine": Data("{}".utf8),
            "recent": try JSONEncoder().encode(["collection": ["target": active]])
        ]
        defaults.set(marker, forKey: bookmarkKey)
        defaults.set(Data(count: 995_000), forKey: "occupied")
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        var remote = bookmarks(900)
        remote["collection"]?["target"] = PlayerBookmark(bookmarkedAt: now, updatedAt: future)
        let payload = try JSONEncoder().encode(remote)
        await assertMergeOutOfSpace(payload, in: store, preservingUnseen: true)

        defaults.removeObject(forKey: "occupied")
        var original = bookmarks(8_000)
        let archiveOnly = try XCTUnwrap(original["collection"]?.keys.first)
        original["collection"]?["target"] = active
        let snapshot = BookmarkStorage.Snapshot(bookmarks: try JSONEncoder().encode(original), quarantine: nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(snapshot).write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))
        try await store.prepareForSync()
        let restored = try await store.readBookmark(collectionId: "collection", tokenId: archiveOnly)
        XCTAssertTrue(restored)
        let bookmarked = await store.toggleBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(bookmarked)

        let restarted = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        _ = try await restarted.mergeCloudBookmarksData(payload)
        let resurrected = try await restarted.readBookmark(collectionId: "collection", tokenId: "target")
        XCTAssertFalse(resurrected)
    }

    func testRetryProtectsBookmarksAddedBeforeAndAfterAFailedMerge() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)
        let payload = try JSONEncoder().encode(["collection": ["before": deletion, "after": deletion]])
        _ = try await store.mergeCloudBookmarksData(payload)
        let before = await store.toggleBookmark(collectionId: "collection", tokenId: "before")
        XCTAssertTrue(before)

        var replacement = bookmarks(900)
        replacement["collection"]?["before"] = PlayerBookmark(
            bookmarkedAt: now, updatedAt: future.addingTimeInterval(-3600), isDeleted: true
        )
        defaults.set(Data(count: 995_000), forKey: "occupied")
        await assertMergeOutOfSpace(try JSONEncoder().encode(replacement), in: store)
        defaults.removeObject(forKey: "occupied")

        let after = await store.toggleBookmark(collectionId: "collection", tokenId: "after")
        XCTAssertTrue(after)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        _ = try await store.mergeCloudBookmarksData(payload)
        for token in ["before", "after"] {
            let retained = try await store.readBookmark(collectionId: "collection", tokenId: token)
            XCTAssertTrue(retained, token)
        }
    }

    func testLocalDeletionAfterFailedRejectionSaveSurvivesRestartBeforeSync() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            cleanUp()
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let active = PlayerBookmark(bookmarkedAt: now, updatedAt: future)
        let (store, payload, edits) = try await storeAfterFailedRejectionSave(defaults: defaults, remote: active)
        let token = try XCTUnwrap(edits.keys.first)
        let bookmarked = await store.toggleBookmark(collectionId: "edits", tokenId: token)
        XCTAssertFalse(bookmarked)
        var reader = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let saved = try reader.read().contents
        XCTAssertEqual(saved.local["edits"]?[token]?.isDeleted, true)
        XCTAssertEqual(saved.rejected, ["edits": [token: RejectedBookmarkVersions(active, depth: 0)]])

        let restarted = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        _ = try await restarted.mergeCloudBookmarksData(payload)
        let restored = try await restarted.readBookmark(collectionId: "edits", tokenId: token)
        XCTAssertFalse(restored)
    }

    func testOversizedPendingEditsLeaveTheArchiveAndRecoveryUntouched() throws {
        defer { cleanUp() }
        let defaults = RecordingDefaults(domain: suite)
        defaults.set(Data(count: 995_000), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        var local = bookmarks(8_000)
        let previous = PlayerBookmarkPresentationState.Target(collectionId: "edits", tokenId: "original")
        local["edits"] = ["original": PlayerBookmark(bookmarkedAt: .distantPast, isDeleted: true)]
        try library.save(local, rejected: [:], pending: [previous])
        let archive = directory.appendingPathComponent("BookmarkSnapshot.plist")
        let saved = try Data(contentsOf: archive)
        defaults.snapshots.removeAll()

        var pending: Set<PlayerBookmarkPresentationState.Target> = [previous]
        for _ in 0..<500 {
            let id = UUID().uuidString
            local["edits"]?[id] = PlayerBookmark(bookmarkedAt: .distantPast)
            pending.insert(.init(collectionId: "edits", tokenId: id))
        }
        XCTAssertThrowsError(try library.save(local, rejected: [:], pending: pending)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        XCTAssertTrue(defaults.snapshots.isEmpty)
        XCTAssertEqual(try Data(contentsOf: archive), saved)
        XCTAssertEqual(try library.read().contents.pending, [previous])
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
