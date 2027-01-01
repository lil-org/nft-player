import Foundation
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class TVBookmarkRecoveryTests: XCTestCase {
    private typealias Target = BookmarkStorage.Target
    private let suite = UUID().uuidString
    private let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let files = FileManager.default
    private let key = LegacyBookmarks.key
    private let pending = Target(collectionId: "art", tokenId: "pending")
    private let bookmark = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 10))
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private var url: URL { directory.appendingPathComponent(BookmarkStorage.filename) }
    private var archive: URL { directory.appendingPathComponent("BookmarkSnapshot.plist") }

    private func storage() -> BookmarkStorage {
        BookmarkStorage(defaults: defaults, overflowDirectory: directory, budgetDomain: suite)
    }

    private func open() -> PlayerBookmarksStore {
        PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory, budgetDomain: suite)
    }

    private func cleanUp() {
        PlayerSyncLogicalClock.resetForTesting()
        defaults.removePersistentDomain(forName: suite)
        try? files.removeItem(at: directory)
    }

    private func tokens(_ count: Int) -> [String: PlayerBookmark] {
        Dictionary(uniqueKeysWithValues: (0..<count).map { _ in (UUID().uuidString, bookmark) })
    }

    private func confirmUpload(_ store: PlayerBookmarksStore) async throws {
        let data = try await store.cloudBookmarksData(ifDifferentFrom: nil)
        try await store.confirmPublished(XCTUnwrap(data))
    }

    func testEvictedTombstoneReaddedOfflineDoesNotBlockCloudRefill() async throws {
        defer { cleanUp() }
        let deleted = PlayerBookmark(bookmarkedAt: .distantPast, isDeleted: true)
        let original = ["art": ["pending": deleted], "other": tokens(8_000)]
        var writer = storage()
        try writer.save(original, rejected: [:])
        try files.removeItem(at: directory)
        var fallback = storage()
        XCTAssertNil(try fallback.read().contents[pending].bookmark)

        let store = open()
        let added = await store.toggleBookmark(collectionId: "art", tokenId: "pending")
        XCTAssertTrue(added)
        var tree = BookmarkPartitions(branches: [BookmarkPartitions.root])
        let seed = try tree.plan(for: original, forcing: [])
        for (prefix, data) in seed.uploads {
            tree.leaves[prefix] = try await BookmarkPartitions.decode(data, at: prefix)
        }
        let plan = try await store.partitionPlan(tree, forcing: [], preservingUnseen: false)
        XCTAssertEqual(plan.uploads.count, 1)
        try await store.confirmPublished(plan.versionsToConfirm)

        var cold = storage()
        let restored = try cold.read().contents
        XCTAssertTrue(restored.local["other"] == original["other"])
        XCTAssertEqual(restored[pending].bookmark?.isDeleted, false)
        XCTAssertTrue(restored.pending.isEmpty)
    }

    func testCloudRefillPreservesCachedRowsMissingFromTheDownload() async throws {
        defer { cleanUp() }
        defaults.set(Data(count: 999_000), forKey: "occupied")
        var writer = storage()
        var original = tokens(64)
        try writer.save(["art": original], rejected: [:])
        let old = try Data(contentsOf: url)
        original[try XCTUnwrap(original.keys.first)] = PlayerBookmark(bookmarkedAt: Date())
        try writer.save(["art": original], rejected: [:])
        try old.write(to: url, options: .atomic)
        defaults.removeObject(forKey: "occupied")

        let extra = tokens(64)
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(["other": extra]))
        var cold = storage()
        let restored = try cold.read().contents
        XCTAssertEqual(restored.local["art"], original)
        XCTAssertEqual(restored.local["other"], extra)
    }

    func testSmallDownloadsAreCachedEvenWhenMostOfTheLibraryIsMissing() async throws {
        defer { cleanUp() }
        var writer = storage()
        let local = ["art": tokens(8_000)]
        try writer.save(local, rejected: [:])
        try files.removeItem(at: directory)
        var fallback = storage()
        let recent = try fallback.read().contents.local
        XCTAssertLessThan(try XCTUnwrap(recent["art"]?.count), 8_000)

        let store = open()
        await store.toggleBookmark(collectionId: "art", tokenId: "pending")
        let download = ["other": tokens(3_000)]
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(download), preservingUnseen: true)

        var cold = storage()
        var recovered = try cold.read().contents
        XCTAssertEqual(recovered.pending, [pending])
        XCTAssertTrue(recovered.local["other"] == download["other"])
        recovered.local["art"]?["pending"] = nil
        XCTAssertTrue(recovered.local["art"] == recent["art"])
    }

    func testLegacyImportKeepsPendingDeletionOfFutureDatedBookmark() async throws {
        try await verifyLegacyDeletion(confirmed: false)
    }

    func testLegacyImportKeepsConfirmedDeletionAfterClockAdvance() async throws {
        try await verifyLegacyDeletion(confirmed: true)
    }

    private func verifyLegacyDeletion(confirmed: Bool) async throws {
        defer { cleanUp() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let skewed = PlayerBookmark(bookmarkedAt: now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew + 1))
        let recent = try JSONEncoder().encode(["art": ["pending": skewed]])
        defaults.set(["cached": true, "recent": recent] as [String: Any], forKey: key)
        let store = open()
        await store.toggleBookmark(collectionId: "art", tokenId: "pending")
        if confirmed { try await confirmUpload(store) }
        var offline = storage()
        let deletion = try offline.read().contents[pending]
        XCTAssertEqual(deletion.pending, !confirmed)
        XCTAssertEqual(deletion.bookmark?.isDeleted, true)

        if confirmed { PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2)) }
        try files.removeItem(at: directory)
        var reopened = storage()
        XCTAssertEqual(try reopened.read().contents[pending], deletion)
    }

    func testConfirmationPersistsCorrectedDatesAcrossRestartAndClockAdvance() async throws {
        defer { cleanUp() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let skewed = PlayerBookmark(bookmarkedAt: now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew + 1))
        var writer = storage()
        var records = tokens(8_000)
        records["pending"] = skewed
        try writer.save(["art": records], rejected: [:], pending: [pending])
        try files.removeItem(at: url)
        try await confirmUpload(open())
        var confirmed = storage()
        let saved = try confirmed.read().contents
        XCTAssertTrue(saved.pending.isEmpty)
        XCTAssertEqual(saved[pending].bookmark?.updatedAt, .distantPast)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2))
        let cold = open()
        let removed = PlayerBookmark(bookmarkedAt: .distantPast, updatedAt: now.addingTimeInterval(1), isDeleted: true)
        _ = try await cold.mergeCloudBookmarksData(JSONEncoder().encode(["art": ["pending": removed]]))
        let active = try await cold.readBookmark(collectionId: "art", tokenId: "pending")
        XCTAssertFalse(active)
    }

    func testAnAcceptedCloudBookmarkCanBeRemovedAfterAnotherEviction() async throws {
        defer { cleanUp() }
        let remote = PlayerBookmark(bookmarkedAt: Date())
        var writer = storage()
        try writer.save(["art": tokens(8_000)], rejected: ["art": ["pending": .init(remote, depth: 0)]])
        try files.removeItem(at: directory)
        let data = try JSONEncoder().encode(["art": ["pending": remote]])
        _ = try await open().mergeCloudBookmarksData(data)
        XCTAssertNil(try BookmarkDatabase(url: url, create: false).read()[pending].rejected)
        try files.removeItem(at: directory)
        let store = open()
        await store.toggleBookmark(collectionId: "art", tokenId: "pending")
        let upload = try await store.cloudBookmarksData(ifDifferentFrom: data)
        let records = try JSONDecoder().decode(BookmarkStorage.Records.self, from: XCTUnwrap(upload))
        XCTAssertEqual(records["art"]?["pending"]?.isDeleted, true)
    }

    func testConfirmationsDoNotDependOnHowMuchRecentHistoryFits() async throws {
        defer { cleanUp() }
        var writer = storage()
        let edits = tokens(4_400)
        let pending = Set(edits.keys.map { Target(collectionId: "edits", tokenId: $0) })
        let local = ["art": tokens(8_000), "edits": edits]
        try writer.save(local, rejected: [:], pending: pending)
        try files.removeItem(at: url)
        var reader = storage()
        let subset = try reader.read().contents
        XCTAssertEqual(subset.pending.count, edits.count)
        let history = try JSONEncoder().encode(subset.local)
        XCTAssertGreaterThan(try (history as NSData).compressed(using: .lzfse).length, 128 * 1024)

        let store = open()
        try await store.prepareForSync()
        try await store.confirmPublished(subset.local)
        var cold = storage()
        XCTAssertTrue(try cold.read().contents.pending.isEmpty)
        let id = (0..<1800).map { _ in UUID().uuidString }.joined()
        let added = await store.toggleBookmark(collectionId: "art", tokenId: id)
        XCTAssertTrue(added)

        try files.removeItem(at: directory)
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(local))
        var restarted = storage()
        let merged = try restarted.read().contents
        XCTAssertEqual(merged.pending, [Target(collectionId: "art", tokenId: id)])
        XCTAssertEqual(merged.local["art"]?.count, 8_001)
        XCTAssertTrue(merged.local["edits"] == edits)
    }

    func testPublishedCloudHistoryCanUseSQLiteWhenDefaultsAreNearlyFull() async throws {
        defer { cleanUp() }
        defaults.set(Data(count: 995_000), forKey: "occupied")
        let cloud = ["art": tokens(800)]
        _ = try await open().mergeCloudBookmarksData(JSONEncoder().encode(cloud))
        let saved = try BookmarkDatabase(url: url, create: false).read()
        XCTAssertTrue(saved.local == cloud)
        let marker = try XCTUnwrap(defaults.dictionary(forKey: key))
        XCTAssertEqual(marker["outbox"] as? Int, 0)
        let budget = PlayerDefaultsBudget(domain: suite)
        XCTAssertGreaterThanOrEqual(try budget.availableBytes(afterStoring: marker, forKey: key, in: defaults), 0)
    }

    func testMissingOutboxIsRepairedBeforeEviction() async throws {
        defer { cleanUp() }
        var writer = storage()
        try writer.save(["art": ["one": bookmark]], rejected: [:])
        try writer.edit(pending, bookmark: bookmark, rejected: nil)
        for missing in [true, false] {
            var broken = try XCTUnwrap(defaults.dictionary(forKey: key))
            broken["edits"] = missing ? nil : Data("{}".utf8)
            broken["protected"] = missing ? nil : Data("{}".utf8)
            broken["outbox"] = 0
            defaults.set(broken, forKey: key)
            try await open().prepareForSync()
            XCTAssertEqual(defaults.dictionary(forKey: key)?["outbox"] as? Int, 1)
        }
        try files.removeItem(at: url)
        var reader = storage()
        let restored = try reader.read().contents
        XCTAssertEqual(restored[pending].bookmark, bookmark)
        XCTAssertEqual(restored.pending, [pending])
    }

    func testDamagedHistoryDoesNotBlockRecoveringTheOutbox() throws {
        defer { cleanUp() }
        var writer = storage()
        let deletion = PlayerBookmark(bookmarkedAt: .distantPast, isDeleted: true)
        let rejected = RejectedBookmarkVersions(bookmark, depth: 2)
        let local = ["art": tokens(100)]
        try writer.save(local, rejected: [:])
        try writer.edit(pending, bookmark: deletion, rejected: rejected)
        let original = try XCTUnwrap(defaults.dictionary(forKey: key))
        for damaged in [Data("invalid".utf8), Data("{}".utf8)] {
            try files.removeItem(at: url)
            var broken = original
            broken["recent"] = damaged
            defaults.set(broken, forKey: key)
            var cold = storage()
            let restored = try cold.read().contents
            XCTAssertEqual(restored[pending].bookmark, deletion)
            XCTAssertEqual(restored[pending].rejected, rejected)
            XCTAssertEqual(restored.pending, [pending])
            try cold.edit(.init(collectionId: "art", tokenId: "other"), bookmark: bookmark, rejected: nil)
            let saved = try BookmarkDatabase(url: url, create: false).read()
            XCTAssertEqual(saved.pending.count, 2)
            XCTAssertEqual(saved[pending], restored[pending])
        }
        try files.removeItem(at: directory)
        var broken = original
        broken["edits"] = nil
        defaults.set(broken, forKey: key)
        var unavailable = storage()
        XCTAssertThrowsError(try unavailable.read())
    }

    func testLocalEditCanDisplaceRecentHistoryUnderPressure() throws {
        defer { cleanUp() }
        var writer = storage()
        try writer.save(["art": tokens(3000)], rejected: [:])
        let marker = try XCTUnwrap(defaults.dictionary(forKey: key))
        let recent = try JSONDecoder().decode(BookmarkStorage.Records.self, from: LegacyBookmarks.unpack(marker["recent"]))
        XCTAssertEqual(recent["art"]?.count, 3000)
        let budget = PlayerDefaultsBudget(domain: suite)
        let available = try budget.availableBytes(afterStoring: marker, forKey: key, in: defaults)
        defaults.set(Data(count: available - 300), forKey: "occupied")
        let id = (0..<100).map { _ in UUID().uuidString }.joined()
        let target = Target(collectionId: "art", tokenId: id)
        try writer.edit(target, bookmark: bookmark, rejected: nil)
        XCTAssertEqual(try BookmarkDatabase(url: url, create: false).read().local["art"]?.count, 3001)
        let updated = try XCTUnwrap(defaults.dictionary(forKey: key))
        XCTAssertGreaterThanOrEqual(try budget.availableBytes(afterStoring: updated, forKey: key, in: defaults), 0)
        try files.removeItem(at: directory)
        var cold = storage()
        XCTAssertEqual(try cold.read().contents.pending, [target])
    }

    func testStaleInstallationCannotReplaceAnotherWritersEdits() throws {
        defer { cleanUp() }
        var initial = storage()
        try initial.save(["art": ["one": bookmark]], rejected: [:])
        try files.removeItem(at: directory)
        var stale = storage()
        var writer = storage()
        _ = try stale.read()
        _ = try writer.read()
        try writer.edit(pending, bookmark: bookmark, rejected: nil)
        try files.removeItem(at: directory)
        let other = Target(collectionId: "art", tokenId: "other")
        XCTAssertThrowsError(try stale.edit(other, bookmark: bookmark, rejected: nil))
        var cold = storage()
        XCTAssertEqual(try cold.read().contents.pending, [pending])
    }

    func testMigrationRejectsChangedLegacyArchive() throws {
        defer { cleanUp() }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        func write(_ revision: Int) throws {
            var local = ["one": ["bookmarkedAt": 10] as [String: Any]]
            if revision > 1 { local["pending"] = ["bookmarkedAt": 20, "pending": true] }
            let data = try JSONSerialization.data(withJSONObject: ["art": local])
            let snapshot = LegacyBookmarks.Snapshot(bookmarks: data, quarantine: nil, revision: revision)
            try PropertyListEncoder().encode(snapshot).write(to: archive, options: .atomic)
        }
        try write(1)
        var writer = storage()
        let original = try writer.read().contents
        try write(2)
        XCTAssertThrowsError(try writer.save(original.local, rejected: original.rejected, pending: original.pending))
        XCTAssertFalse(files.fileExists(atPath: url.path))
        XCTAssertTrue(files.fileExists(atPath: archive.path))
        XCTAssertEqual(try writer.read().contents.pending, [pending])
        var reader = storage()
        XCTAssertEqual(try reader.read().contents.pending, [pending])
    }

    func testLegacyCacheReturningDuringAnEditIsNotIgnored() throws {
        defer { cleanUp() }
        defaults.set(["cached": true, "recent": Data("{}".utf8)] as [String: Any], forKey: key)
        var writer = storage()
        XCTAssertTrue(try writer.read().needsMigration)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(["art": ["old": bookmark]]).write(to: directory.appendingPathComponent(key))
        XCTAssertThrowsError(try writer.edit(pending, bookmark: bookmark, rejected: nil))
        var cold = storage()
        XCTAssertEqual(try cold.read().contents.local["art"]?["old"], bookmark)
    }

    func testInterruptedMigrationRetainsRejectionsEvenAfterEviction() throws {
        defer { cleanUp() }
        let recording = RecordingDefaults(domain: suite)
        let rejected = RejectedBookmarkVersions(PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true), depth: 1)
        recording.set(try JSONEncoder().encode(["art": ["pending": bookmark]]), forKey: key)
        recording.set(try JSONEncoder().encode(["art": ["pending": rejected]]), forKey: LegacyBookmarks.quarantineKey)
        recording.snapshots.removeAll()
        var writer = BookmarkStorage(defaults: recording, overflowDirectory: directory, budgetDomain: suite)
        let original = try writer.read().contents
        try writer.save(original.local, rejected: original.rejected, pending: original.pending)
        try files.removeItem(at: directory)
        XCTAssertFalse(recording.snapshots.isEmpty)
        for domain in recording.snapshots {
            defaults.setPersistentDomain(domain, forName: suite)
            var reader = storage()
            XCTAssertEqual(try reader.read().contents[pending].rejected, rejected)
        }
    }

    func testReopeningFinishesInterruptedQuarantineCleanup() throws {
        defer { cleanUp() }
        let recording = RecordingDefaults(domain: suite)
        let retired = LegacyBookmarks.quarantineKey
        let rejected = ["art": ["pending": RejectedBookmarkVersions(bookmark, depth: 1)]]
        recording.set(try JSONEncoder().encode(rejected), forKey: retired)
        var writer = BookmarkStorage(defaults: recording, overflowDirectory: directory, budgetDomain: suite)
        try writer.save(["art": ["pending": bookmark]], rejected: rejected, pending: [pending])
        let interrupted = try XCTUnwrap(recording.snapshots.first { $0[key] != nil && $0[retired] != nil })
        for evict in [false, true] {
            if evict { try files.removeItem(at: directory) }
            defaults.setPersistentDomain(interrupted, forName: suite)
            var reader = storage()
            let recovered = try reader.read(forSync: true).contents
            XCTAssertEqual(recovered.pending, [pending])
            XCTAssertEqual(recovered.rejected, rejected)
            XCTAssertNil(defaults.object(forKey: retired))
        }
    }

    func testBlockedCacheDirectoryDoesNotSeedCloudFromDefaults() async throws {
        defer { cleanUp() }
        var writer = storage()
        try writer.save(["art": ["pending": bookmark]], rejected: [:], pending: [pending])
        try files.removeItem(at: directory)
        try Data("blocked".utf8).write(to: directory)
        let store = open()
        do {
            _ = try await store.cloudBookmarksData(ifDifferentFrom: nil)
            XCTFail("A blocked directory must fail the read")
        } catch is CocoaError {}
        try files.removeItem(at: directory)
        let restored = try await store.readBookmark(collectionId: "art", tokenId: "pending")
        XCTAssertTrue(restored)
    }
}
