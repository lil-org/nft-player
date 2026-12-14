import CloudKit
import XCTest
@testable import NftPlayerSyncCore

@MainActor
final class PlayerICloudSyncTests: XCTestCase {
    private let bookmarks = Data(#"{"collection":{"local":{"bookmarkedAt":100}}}"#.utf8)

    func testMissingRecordsSeedOnlyFetchedDomainsAndDeriveContinueViewing() async throws {
        let sync = try makeSync()
        var saves: [CKRecord] = []
        let domains: Set<PlayerSyncDomain> = [.viewingProgress, .continueViewingState]
        let failed = await sync.syncFetchedRecords([:], for: domains) { saves.append($0) }
        XCTAssertTrue(failed.isEmpty)
        XCTAssertEqual(Set(saves.map(\.recordID.recordName)), Set(domains.map(\.cloudKitRecordName)))
        let state = saves.first { $0["domain"] as? String == PlayerSyncDomain.continueViewingState.key }
        let data = try XCTUnwrap(state?["payloadData"] as? Data)
        let entries = try JSONDecoder().decode(PlayerContinueViewingState.self, from: data).entries
        XCTAssertEqual(entries.map(\.collectionId), ["collection"])
    }

    func testIncompatibleRecordsAreSkippedOnFetchAndConflict() async throws {
        let sync = try makeSync()
        let future = record()
        future["schemaVersion"] = 2 as NSNumber
        let wrongDomain = record()
        wrongDomain["domain"] = PlayerSyncDomain.viewingProgress.key as NSString
        let empty = record()
        empty["payloadData"] = nil
        let wrongType = record()
        wrongType["payloadData"] = "invalid" as NSString
        let missingDate = record()
        missingDate["updatedAt"] = nil
        let wrongID = record(for: .viewingProgress)
        wrongID["domain"] = PlayerSyncDomain.bookmarks.key as NSString
        for invalid in [future, wrongDomain, empty, wrongType, missingDate, wrongID, record(type: "Other")] {
            await assertSkipped(invalid, for: .bookmarks, sync: sync)
        }
    }

    func testUndecodablePayloadsAreSkippedOnFetchAndConflict() async throws {
        let sync = try makeSync()
        for domain in PlayerSyncDomain.allCases {
            await assertSkipped(record(for: domain, data: Data("invalid".utf8)), for: domain, sync: sync)
        }
    }

    func testConflictDoesNotRewriteMatchingOrNewerServerValues() async throws {
        let sync = try makeSync()
        let newer = Data(#"{"collection":{"local":{"bookmarkedAt":100,"updatedAt":200,"isDeleted":false}}}"#.utf8)
        for payload in [bookmarks, newer] {
            let saves = await savesOnConflict(with: record(data: payload), for: .bookmarks, sync: sync)
            XCTAssertEqual(saves.count, 1)
        }
        let saved = await savesOnConflict(with: record(data: bookmarks), for: .bookmarks, sync: sync)
        XCTAssertEqual(saved.count, 2)
        let data = try XCTUnwrap(saved.last?["payloadData"] as? Data)
        let records = try JSONDecoder().decode([String: [String: PlayerBookmark]].self, from: data)
        XCTAssertEqual(records["collection"]?["local"]?.updatedAt, Date(timeIntervalSinceReferenceDate: 200))
    }

    func testConflictRetriesWithMergedBookmarks() async throws {
        let sync = try makeSync()
        let remote = Data(#"{"collection":{"remote":{"bookmarkedAt":200}}}"#.utf8)
        let server = record(data: remote)
        let saves = await savesOnConflict(with: server, for: .bookmarks, sync: sync)
        XCTAssertEqual(saves.count, 2)
        XCTAssertTrue(saves.last === server)
        let data = try XCTUnwrap(saves.last?["payloadData"] as? Data)
        let records = try JSONDecoder().decode([String: [String: PlayerBookmark]].self, from: data)
        XCTAssertEqual(records["collection"]?.keys.sorted(), ["local", "remote"])
    }

    func testTransientSaveFailureRetriesOnlyTheAffectedDomain() async throws {
        let sync = try makeSync()
        let failed = await sync.syncFetchedRecords([:], for: Set(PlayerSyncDomain.allCases)) { record in
            if record["domain"] as? String == PlayerSyncDomain.bookmarks.key {
                throw CKError(.networkFailure)
            }
        }
        XCTAssertEqual(failed, [.bookmarks])
    }

    private func assertSkipped(_ record: CKRecord, for domain: PlayerSyncDomain, sync: PlayerICloudSync) async {
        let failed = await sync.syncFetchedRecords([domain: record], for: [domain]) { _ in
            XCTFail("Unexpected upload on fetch")
        }
        XCTAssertTrue(failed.isEmpty)
        let saves = await savesOnConflict(with: record, for: domain, sync: sync)
        XCTAssertEqual(saves.count, 1)
    }

    private func savesOnConflict(
        with server: CKRecord,
        for domain: PlayerSyncDomain,
        sync: PlayerICloudSync
    ) async -> [CKRecord] {
        var saves: [CKRecord] = []
        let failed = await sync.syncFetchedRecords([:], for: [domain]) { record in
            saves.append(record)
            if saves.count == 1 {
                throw CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: server])
            }
        }
        XCTAssertTrue(failed.isEmpty)
        return saves
    }

    private func record(
        for domain: PlayerSyncDomain = .bookmarks,
        data: Data = Data("{}".utf8),
        type: String = "PlayerSyncState"
    ) -> CKRecord {
        let record = CKRecord(recordType: type, recordID: CKRecord.ID(recordName: domain.cloudKitRecordName))
        record["schemaVersion"] = 1 as NSNumber
        record["domain"] = domain.key as NSString
        record["updatedAt"] = Date() as NSDate
        record["payloadData"] = data as NSData
        return record
    }

    private func makeSync() throws -> PlayerICloudSync {
        let suite = "PlayerICloudSyncTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let progress = PlayerViewingProgress(
            collectionId: "collection",
            collectionName: "Collection",
            tokenId: "local",
            tokenIndex: 1,
            tokenCount: 10,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        defaults.set(try JSONEncoder().encode(["collection": progress]), forKey: PlayerSyncDomain.viewingProgress.key)
        defaults.set(bookmarks, forKey: PlayerSyncDomain.bookmarks.key)
        return PlayerICloudSync(
            progressStore: PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!),
            bookmarksStore: PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!)
        )
    }
}
