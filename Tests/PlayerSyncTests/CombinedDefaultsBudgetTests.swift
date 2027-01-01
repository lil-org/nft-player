import Foundation
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class CombinedDefaultsBudgetTests: XCTestCase {
    private let suite = UUID().uuidString
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let bookmarkKey = PlayerSyncDomain.bookmarks.key
    private var pressureDomain: String { suite + ".pressure" }

    private func cleanUp() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        UserDefaults.standard.removePersistentDomain(forName: pressureDomain)
        try? FileManager.default.removeItem(at: directory)
    }

    private func exhaustBudget(in defaults: UserDefaults) {
        defaults.setPersistentDomain(["occupied": Data(count: 999_850)], forName: pressureDomain)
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

    func testPartialLegacyRecoveryAllowsMigrationAndEditsUnderPressure() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(Data(count: 995_000), forKey: "occupied")
        let original = bookmarks(801)
        let archive = LegacyBookmarks.Snapshot(bookmarks: try JSONEncoder().encode(original), quarantine: nil, revision: 2)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(archive).write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))

        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let legacy = try library.read().contents
        XCTAssertNil(defaults.object(forKey: bookmarkKey))
        try library.save(legacy.local, rejected: legacy.rejected, pending: legacy.pending)

        // Simulate a restart between installing SQLite and publishing its recovery copy.
        defaults.removeObject(forKey: bookmarkKey)
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        try await store.prepareForSync()
        XCTAssertEqual(defaults.dictionary(forKey: bookmarkKey)?["database"] as? Int, 1)
        let added = await store.toggleBookmark(collectionId: "collection", tokenId: "new")
        XCTAssertTrue(added)
        let url = directory.appendingPathComponent(BookmarkStorage.filename)
        var saved = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertEqual(saved.local["collection"]?.removeValue(forKey: "new")?.isDeleted, false)
        XCTAssertEqual(saved.local, original)
        let recovered = try recoverAfterEviction()
        XCTAssertEqual(recovered.pending, [.init(collectionId: "collection", tokenId: "new")])
    }

    func testRefusedPendingEditsPreserveLastSaveAndCanRetryAfterFreeingSpace() throws {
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
        let pending = Set(try XCTUnwrap(expanded["second"]).keys.map { BookmarkStorage.Target(collectionId: "second", tokenId: $0) })
        XCTAssertThrowsError(try library.save(expanded, rejected: [:], pending: pending)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        XCTAssertEqual(try library.read().contents.local, original)
        try assertRestored(records, original)
        defaults.removeObject(forKey: "occupied")
        try library.save(expanded, rejected: [:], pending: pending)
        try assertRestored(records, expanded)
        XCTAssertEqual(try recoverAfterEviction().pending, pending)
    }

    func testSpacePressureCompressesInlineBookmarksAndKeepsArchiveRecoveryPaired() throws {
        defer { cleanUp() }
        let defaults = RecordingDefaults(domain: suite)
        defaults.set(Data(count: 960_000), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let inline = bookmarks(1_000)
        try library.save(inline, rejected: [:])
        let recent = defaults.dictionary(forKey: bookmarkKey)?["recent"] as? [String: Data]
        XCTAssertNotNil(recent?["lzfse"])
        try assertRestored([:], inline)

        var full = bookmarks(8_000)
        full["collection"]?["new"] = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 2))
        let blocked = RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture), depth: 1)
        let rejected = ["collection": ["new": blocked]]
        try library.save(full, rejected: rejected)
        try assertRestored([:], full)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(BookmarkStorage.filename))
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

    private var skewedBookmark: PlayerBookmark {
        let now = PlayerSyncTimestampPolicy.currentDate
        return PlayerBookmark(bookmarkedAt: now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew + 1))
    }

    private func savePendingEdits(
        defaults: UserDefaults, rejected: BookmarkStorage.Quarantine = [:], skewedEdits: Bool = false
    ) throws -> (local: BookmarkStorage.Records, pending: BookmarkStorage.Pending) {
        defaults.set(Data(count: 995_000), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        var local = bookmarks(8_000)
        var edits = try XCTUnwrap(bookmarks(140)["collection"])
        if skewedEdits { edits = edits.mapValues { _ in skewedBookmark } }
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

    func testConfirmationPreservesThePreviousOutboxWhenRemainingEditsCannotFit() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { cleanUp() }
        let deletion = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        let rejected = ["collection": ["new": RejectedBookmarkVersions(deletion, depth: 1)]]
        let (_, pending) = try savePendingEdits(defaults: defaults, rejected: rejected)
        try FileManager.default.removeItem(at: directory)
        let marker = try XCTUnwrap(defaults.dictionary(forKey: bookmarkKey))
        var storage = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: pressureDomain)
        let original = try storage.read().contents
        defaults.setPersistentDomain(["occupied": Data(count: 999_000)], forName: pressureDomain)
        XCTAssertThrowsError(try storage.save(original.local, rejected: rejected, pending: Set(pending.dropFirst()))) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        XCTAssertEqual(storage.current?.pending, pending)
        XCTAssertTrue(NSDictionary(dictionary: marker).isEqual(to: try XCTUnwrap(defaults.dictionary(forKey: bookmarkKey))))

        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: pressureDomain)
        let recovered = try restarted.read().contents
        XCTAssertTrue(recovered.local == original.local)
        XCTAssertEqual(recovered.rejected, rejected)
        XCTAssertEqual(recovered.pending, pending)

        defaults.removePersistentDomain(forName: pressureDomain)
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
        defaults: UserDefaults, remote: PlayerBookmark, evict: Bool = false, skewedEdits: Bool = false
    ) async throws -> (store: PlayerBookmarksStore, payload: Data, edits: [String: PlayerBookmark]) {
        let (local, _) = try savePendingEdits(defaults: defaults, skewedEdits: skewedEdits)
        var edits = try XCTUnwrap(local["edits"])
        if skewedEdits { edits = edits.mapValues { _ in PlayerBookmark(bookmarkedAt: .distantPast) } }
        if evict { try FileManager.default.removeItem(at: directory) }
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        var cloud = local
        cloud["edits"] = edits.mapValues { _ in remote }
        let payload = try JSONEncoder().encode(cloud)
        await assertMergeOutOfSpace(payload, in: store, preservingUnseen: evict)
        let outbound = try await store.cloudBookmarksData(ifDifferentFrom: payload)
        XCTAssertEqual(try JSONDecoder().decode(BookmarkStorage.Records.self, from: XCTUnwrap(outbound))["edits"], edits)
        defaults.removeObject(forKey: "occupied")
        return (store, payload, edits)
    }

    func testFailedRejectionSaveStillProtectsPendingEditsWhenCloudDatesBecomePlausible() async throws {
        try await verifyRejectionRetry(evict: false)
    }

    func testFailedRejectionSaveAfterEvictionProtectsRepairedEditsOnRetry() async throws {
        try await verifyRejectionRetry(evict: true)
    }

    private func verifyRejectionRetry(evict: Bool) async throws {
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
        let (store, payload, edits) = try await storeAfterFailedRejectionSave(
            defaults: defaults, remote: deleted, evict: evict, skewedEdits: evict
        )
        let expected = Set(edits.keys.map { BookmarkStorage.Target(collectionId: "edits", tokenId: $0) })
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        _ = try await store.mergeCloudBookmarksData(payload)
        var restarted = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let recovered = try restarted.read().contents
        XCTAssertTrue(recovered.local["edits"] == edits)
        XCTAssertEqual(recovered.local["collection"]?.count, 8_000)
        XCTAssertEqual(recovered.pending, expected)
        XCTAssertEqual(recovered.rejected["edits"]?.count, edits.count)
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
        try FileManager.default.removeItem(at: directory)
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
        let original = try XCTUnwrap(local["collection"])
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(["collection": original]), preservingUnseen: true)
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

    func testUnnumberedLegacyArchiveMigratesWithTimestampRepair() async throws {
        defer { cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let marker: [String: Any] = [
            "snapshot": 1, "complete": false, "quarantine": Data("{}".utf8), "recent": Data("{}".utf8)
        ]
        defaults.set(marker, forKey: bookmarkKey)
        var original = bookmarks(8_000)
        original["collection"]?["target"] = PlayerBookmark(bookmarkedAt: .distantFuture)
        let snapshot = LegacyBookmarks.Snapshot(bookmarks: try JSONEncoder().encode(original), quarantine: nil)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(snapshot).write(to: directory.appendingPathComponent("BookmarkSnapshot.plist"))
        let store = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite
        )
        try await store.prepareForSync()
        var migrated = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let local = try migrated.read().contents.local
        XCTAssertEqual(local["collection"]?.count, 8_001)
        XCTAssertEqual(local["collection"]?["target"]?.updatedAt, .distantPast)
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
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: pressureDomain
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
        exhaustBudget(in: defaults)
        await assertMergeOutOfSpace(try JSONEncoder().encode(replacement), in: store)
        defaults.removePersistentDomain(forName: pressureDomain)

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
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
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
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(BookmarkStorage.filename).path))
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
        try FileManager.default.removeItem(at: directory)
        for snapshot in defaults.snapshots {
            XCTAssertLessThan(try size(snapshot), 1_000_000)
            defaults.setPersistentDomain(snapshot, forName: suite)
            var cold = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
            XCTAssertTrue(try cold.read().contents.rejected == previous.rejected)
        }
    }

    func testMigrationFitsAlongsideALegacyQuarantineDictionary() throws {
        defer { cleanUp() }
        let defaults = RecordingDefaults(domain: suite)
        let key = LegacyBookmarks.quarantineKey
        let rejected = bookmarks(1_400).mapValues { $0.mapValues { _ in PlayerBookmark(bookmarkedAt: .distantFuture) } }
        let legacy: [String: Any] = ["cached": false, "recent": try JSONEncoder().encode(rejected)]
        defaults.set(legacy, forKey: key)
        let spare = try PlayerDefaultsBudget(domain: suite).availableBytes(afterStoring: legacy, forKey: key, in: defaults)
        defaults.set(Data(count: spare - 4_000), forKey: "occupied")
        var library = BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
        let original = try library.read().contents
        let target = BookmarkStorage.Target(collectionId: "collection", tokenId: "new")
        try library.edit(target, bookmark: PlayerBookmark(bookmarkedAt: Date()), rejected: nil)
        let url = directory.appendingPathComponent(BookmarkStorage.filename)
        XCTAssertTrue(try BookmarkDatabase(url: url, create: false).read().rejected == original.rejected)
        XCTAssertNil(defaults.object(forKey: key))
        for snapshot in defaults.snapshots { XCTAssertLessThan(try size(snapshot), 1_000_000) }
        let fallback = try recoverAfterEviction()
        XCTAssertEqual(fallback.pending, [target])
        XCTAssertTrue(fallback.rejected == original.rejected)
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
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(BookmarkStorage.filename).path))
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
        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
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
