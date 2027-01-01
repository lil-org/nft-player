import CloudKit
import CryptoKit
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class BookmarkPartitionSyncTests: XCTestCase {
    private typealias History = [String: [String: PlayerBookmark]]
    private let root = "player-bookmarks"
    private let cloud = Cloud()

    @MainActor
    private final class Cloud {
        var records: [String: CKRecord] = [:]
        var downloads: [String] = []
        var probes: [[String]] = []
        var saves: [[String]] = []
        var failedFetch: String?
        var failedSave: String?
        var failedPublication: String?
        var conflict: CKRecord?
        var rejectedLargeRecords = Set<String>()

        func snapshot(_ record: CKRecord) -> CKRecord {
            let copy = CKRecord(recordType: record.recordType, recordID: record.recordID)
            for key in record.allKeys() { copy[key] = record[key] }
            return copy
        }

        var client: PlayerCloudRecords.Client {
            PlayerCloudRecords.Client(
                accountStatus: { .available },
                fetch: { ids in
                    var results = PlayerCloudRecords.RecordResults()
                    for id in ids {
                        self.downloads.append(id.recordName)
                        if id.recordName == self.failedFetch {
                            results[id] = .failure(CKError(.networkFailure))
                        } else if let record = self.records[id.recordName] {
                            results[id] = .success(self.snapshot(record))
                        } else {
                            results[id] = .failure(CKError(.unknownItem))
                        }
                    }
                    return results
                },
                save: { changes in
                    self.saves.append(changes.map(\.recordID.recordName))
                    var results = PlayerCloudRecords.RecordResults()
                    for record in changes {
                        let id = record.recordID
                        if self.rejectedLargeRecords.contains(id.recordName),
                           let data = record["payloadData"] as? Data, data.count > 128 {
                            results[id] = .failure(CKError(.limitExceeded))
                        } else if id.recordName == self.failedSave ||
                                    (id.recordName == self.failedPublication &&
                                     record["payloadData"] as? Data == BookmarkPartitions.branch) {
                            results[id] = .failure(CKError(.networkFailure))
                        } else if let server = self.conflict, server.recordID == id {
                            self.conflict = nil
                            self.records[id.recordName] = self.snapshot(server)
                            results[id] = .failure(CKError(.serverRecordChanged, userInfo: [
                                CKRecordChangedErrorServerRecordKey: server
                            ]))
                        } else {
                            self.records[id.recordName] = self.snapshot(record)
                            results[id] = .success(record)
                        }
                    }
                    return results
                },
                unchanged: { cached in
                    Set(cached.compactMap { record in
                        let name = record.recordID.recordName
                        guard name != self.failedFetch, let server = self.records[name],
                              server["payloadData"] as? Data == record["payloadData"] as? Data,
                              server["schemaVersion"] as? Int == record["schemaVersion"] as? Int else { return nil }
                        return record.recordID
                    })
                },
                metadata: { ids in
                    self.probes.append(ids.map(\.recordName))
                    var results = PlayerCloudRecords.RecordResults()
                    for id in ids {
                        if id.recordName == self.failedFetch {
                            results[id] = .failure(CKError(.networkFailure))
                        } else if let record = self.records[id.recordName] {
                            results[id] = .success(CKRecord(recordType: record.recordType, recordID: id))
                        } else {
                            results[id] = .failure(CKError(.unknownItem))
                        }
                    }
                    return results
                }
            )
        }
    }

    private func device(
        suite: String = "BookmarkPartitionSyncTests-\(UUID().uuidString)", overflowDirectory: URL? = nil
    ) -> (sync: PlayerICloudSync, store: PlayerBookmarksStore) {
        addTeardownBlock { PlayerBookmarksStore.cleanUp(suite: suite) }
        let store = PlayerBookmarksStore(suite: suite, overflowDirectory: overflowDirectory)
        let sync = PlayerICloudSync(
            progressStore: PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!),
            bookmarksStore: store,
            client: cloud.client,
            logRecordFailure: { _ in }
        )
        return (sync, store)
    }

    @discardableResult
    private func seedLegacyHistory(count: Int = 4096) throws -> History {
        let added = Date(timeIntervalSinceReferenceDate: 100)
        let active = PlayerBookmark(bookmarkedAt: added)
        let deleted = PlayerBookmark(bookmarkedAt: added, updatedAt: added.addingTimeInterval(1), isDeleted: true)
        var tokens = [String: PlayerBookmark]()
        for index in 0..<count {
            tokens["token-\(index)"] = index.isMultiple(of: 4) ? deleted : active
        }
        let history = ["collection": tokens, "other": ["token-0": active]]
        let data = try JSONEncoder().encode(history)
        if count == 4096 { XCTAssertGreaterThan(data.count, 128 * 1024) }
        let record = CKRecord(recordType: "PlayerSyncState", recordID: CKRecord.ID(recordName: root))
        record["schemaVersion"] = 1 as NSNumber
        record["domain"] = PlayerSyncDomain.bookmarks.key as NSString
        record["updatedAt"] = Date() as NSDate
        record["payloadData"] = data as NSData
        cloud.records[root] = record
        return history
    }

    private func synchronize(_ sync: PlayerICloudSync, expectFailure: Bool = false, line: UInt = #line) async {
        let result = await sync.syncDomains([.bookmarks])
        XCTAssertEqual(result.failedDomains, expectFailure ? [.bookmarks] : [], line: line)
    }

    private func history(_ store: PlayerBookmarksStore) async throws -> History {
        let data = await store.syncedBookmarksData()
        return try JSONDecoder().decode(History.self, from: XCTUnwrap(data))
    }

    private func pendingEdits(_ suite: String, in directory: URL) throws -> Set<PlayerBookmarkPresentationState.Target> {
        var storage = BookmarkStorage(defaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory)
        return try storage.read().contents.pending
    }

    private func leaf(_ name: String) throws -> History {
        let record = try XCTUnwrap(cloud.records[name])
        XCTAssertEqual(record["schemaVersion"] as? Int, 2)
        let data = try XCTUnwrap(record["payloadData"] as? Data)
        XCTAssertLessThanOrEqual(data.count, 128 * 1024)
        return try JSONDecoder().decode(History.self, from: data)
    }

    func testLargeLegacyHistoryMigratesBeforePublishingAndRestoresWithoutReupload() async throws {
        let expected = try seedLegacyHistory()
        let first = device()
        await synchronize(first.sync)
        let names = (0..<16).map { root + "-" + String($0, radix: 16) }
        XCTAssertEqual(cloud.saves.last, [root])
        XCTAssertEqual(cloud.saves.dropLast().flatMap { $0 }.sorted(), names)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
        let leaves = try names.map { try leaf($0) }
        let count = leaves.flatMap(\.values).reduce(0) { $0 + $1.count }
        XCTAssertEqual(count, 4097)

        cloud.saves.removeAll()
        let second = device()
        await synchronize(second.sync)
        let restored = try await history(second.store)
        XCTAssertTrue(restored == expected)
        let unchanged = await second.sync.syncDomains([.bookmarks])
        XCTAssertFalse(unchanged.didChange)
        XCTAssertTrue(unchanged.failedDomains.isEmpty)
        XCTAssertTrue(cloud.saves.isEmpty)
    }

    func testLegacySnapshotIsReadableBeforeChildFetchesSucceed() async throws {
        let expected = try seedLegacyHistory()
        cloud.failedFetch = root + "-6"
        let fresh = device()
        let result = await fresh.sync.syncDomains([.bookmarks])
        XCTAssertTrue(result.didChange)
        XCTAssertEqual(result.failedDomains, [.bookmarks])
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == expected)
        XCTAssertTrue(cloud.saves.isEmpty)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 1)

        cloud.failedFetch = nil
        await synchronize(fresh.sync)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
    }

    func testCorruptStagedChildCannotHideValidLegacyRoot() async throws {
        let expected = try seedLegacyHistory()
        cloud.failedSave = root
        await synchronize(device().sync, expectFailure: true)
        cloud.failedSave = nil
        cloud.records[root + "-b"]?["payloadData"] = Data("invalid".utf8) as NSData
        cloud.saves.removeAll()
        let reader = device()
        await synchronize(reader.sync, expectFailure: true)
        let local = try await history(reader.store)
        XCTAssertTrue(local == expected)
        XCTAssertTrue(cloud.saves.isEmpty)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 1)
    }

    private func interruptFirstPublication(withLegacyRoot: Bool = false) async throws -> History {
        let expected = try seedLegacyHistory()
        if withLegacyRoot {
            try seedLegacyHistory(count: 8)
        } else {
            cloud.records.removeAll()
        }
        let writer = device()
        _ = try await writer.store.mergeCloudBookmarksData(JSONEncoder().encode(expected))
        cloud.failedSave = root
        await synchronize(writer.sync, expectFailure: true)
        cloud.failedSave = nil
        XCTAssertEqual(cloud.records.keys.filter { $0 != root }.count, 16)
        cloud.saves.removeAll()
        return expected
    }

    func testFreshInstallRecoversAllChildrenAfterFirstPublicationFails() async throws {
        let expected = try await interruptFirstPublication()
        XCTAssertNil(cloud.records[root])
        cloud.downloads.removeAll()
        let fresh = device()
        await synchronize(fresh.sync)
        XCTAssertEqual(cloud.downloads.count, 17)
        XCTAssertEqual(Set(cloud.downloads).count, 17)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == expected)
        XCTAssertEqual(cloud.saves, [[root]])
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
        cloud.saves.removeAll()
        await synchronize(fresh.sync)
        XCTAssertTrue(cloud.saves.isEmpty)
    }

    func testSmallLegacyRootRecoversAllStagedBookmarksAndMergesNewEdits() async throws {
        let expected = try await interruptFirstPublication(withLegacyRoot: true)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 1)
        let fresh = device()
        await fresh.store.toggleBookmark(collectionId: "collection", tokenId: "new")
        await synchronize(fresh.sync)
        var restored = try await history(fresh.store)
        XCTAssertEqual(restored["collection"]?.removeValue(forKey: "new")?.isDeleted, false)
        XCTAssertTrue(restored == expected)
        XCTAssertEqual(cloud.saves.count, 2)
        XCTAssertEqual(cloud.saves.first?.count, 1)
        XCTAssertEqual(cloud.saves.last, [root])
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
    }

    func testPartialFirstUploadIsNotPublishedByAnEmptyReader() async throws {
        let expected = try seedLegacyHistory()
        cloud.records.removeAll()
        let writer = device()
        _ = try await writer.store.mergeCloudBookmarksData(JSONEncoder().encode(expected))
        cloud.failedSave = root + "-6"
        await synchronize(writer.sync, expectFailure: true)
        cloud.failedSave = nil
        cloud.saves.removeAll()

        let fresh = device()
        await synchronize(fresh.sync)
        let partial = await fresh.store.syncedBookmarksData()
        XCTAssertNil(partial)
        XCTAssertNil(cloud.records[root])
        XCTAssertTrue(cloud.saves.isEmpty)
        await synchronize(writer.sync)
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == expected)
    }

    func testFailedDiscoveryDoesNotOverwriteUnpublishedChildrenWithASmallLibrary() async throws {
        let expected = try await interruptFirstPublication()
        let reader = device()
        await reader.store.toggleBookmark(collectionId: "collection", tokenId: "new")
        for suffix in ["0", "c"] {
            cloud.failedFetch = root + "-" + suffix
            await synchronize(reader.sync, expectFailure: true)
            XCTAssertTrue(cloud.saves.isEmpty)
            XCTAssertNil(cloud.records[root])
        }
        cloud.failedFetch = nil
        await synchronize(reader.sync)
        var restored = try await history(reader.store)
        XCTAssertEqual(restored["collection"]?.removeValue(forKey: "new")?.isDeleted, false)
        XCTAssertTrue(restored == expected)
    }

    func testAcceptedLegacyBookmarkCanBeRemovedAfterClockAdvanceAndRestart() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        var legacy = try seedLegacyHistory(count: 1)
        legacy["collection"]?["future"] = PlayerBookmark(bookmarkedAt: future)
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(legacy) as NSData
        let suite = UUID().uuidString
        let reader = device(suite: suite)
        await synchronize(reader.sync)
        let unavailable = try await reader.store.readBookmark(collectionId: "collection", tokenId: "future")
        XCTAssertFalse(unavailable)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        await synchronize(reader.sync)
        let accepted = try await reader.store.readBookmark(collectionId: "collection", tokenId: "future")
        XCTAssertTrue(accepted)
        let restarted = device(suite: suite)
        let removed = await restarted.store.toggleBookmark(collectionId: "collection", tokenId: "future")
        XCTAssertFalse(removed)
        await synchronize(restarted.sync)
        let payload = try XCTUnwrap(cloud.records[root]?["payloadData"] as? Data)
        let published = try JSONDecoder().decode(History.self, from: payload)
        XCTAssertEqual(published["collection"]?["future"]?.isDeleted, true)
    }

    func testLegacyReadDoesNotForgetARejectedDeletionDuringRecoveryRetry() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        _ = try await interruptFirstPublication(withLegacyRoot: true)
        let name = root + "-b"
        var staged = try leaf(name)
        let id = try XCTUnwrap(staged["collection"]?.keys.first { (Int($0.dropFirst(6)) ?? 0) > 8 })
        let future = now.addingTimeInterval(48 * 3600)
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)
        staged["collection"]?[id] = deletion
        cloud.records[name]?["payloadData"] = try JSONEncoder().encode(staged) as NSData
        let reader = device()
        await reader.store.toggleBookmark(collectionId: "collection", tokenId: id)
        cloud.failedSave = root
        await synchronize(reader.sync, expectFailure: true)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        cloud.failedSave = nil
        await synchronize(reader.sync)
        let kept = await reader.store.isBookmarked(collectionId: "collection", tokenId: id)
        XCTAssertTrue(kept)
        XCTAssertEqual(try leaf(name)["collection"]?[id], deletion)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
    }

    func testInterruptedMigrationKeepsLegacyRootAndRetriesOnlyMissingLeaf() async throws {
        let expected = try seedLegacyHistory()
        let missing = root + "-a"
        cloud.failedSave = missing
        let first = device()
        await synchronize(first.sync, expectFailure: true)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 1)
        let original = try XCTUnwrap(cloud.records[root]?["payloadData"] as? Data)
        XCTAssertTrue(try JSONDecoder().decode(History.self, from: original) == expected)
        XCTAssertFalse(cloud.saves.flatMap { $0 }.contains(root))
        XCTAssertNil(cloud.records[missing])

        cloud.failedSave = nil
        cloud.saves.removeAll()
        let retry = device()
        await synchronize(retry.sync)
        XCTAssertEqual(cloud.saves.flatMap { $0 }, [missing, root])
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == expected)
    }

    func testFailedFetchNeverOverwritesUnseenLeafAndRetryWritesOnlyEditedLeaf() async throws {
        try seedLegacyHistory()
        let first = device()
        await synchronize(first.sync)
        let name = root + "-d"
        let before = try leaf(name)
        let token = try XCTUnwrap(before["collection"]?.first { !$0.value.isDeleted }?.key)
        await first.store.toggleBookmark(collectionId: "collection", tokenId: token)
        cloud.saves.removeAll()
        cloud.failedFetch = name
        await synchronize(first.sync, expectFailure: true)
        XCTAssertTrue(cloud.saves.isEmpty)
        XCTAssertTrue(try leaf(name) == before)

        cloud.failedFetch = nil
        await synchronize(first.sync)
        XCTAssertEqual(cloud.saves, [[name]])
        let updated = try leaf(name)
        XCTAssertEqual(updated["collection"]?[token]?.isDeleted, true)
    }

    func testLeafConflictKeepsConcurrentDeletions() async throws {
        try seedLegacyHistory()
        let first = device()
        await synchronize(first.sync)
        let name = root + "-0"
        var remote = try leaf(name)
        let active = try XCTUnwrap(remote["collection"]).filter { !$0.value.isDeleted }.keys.sorted()
        let localID = try XCTUnwrap(active.first)
        let remoteID = try XCTUnwrap(active.last)
        XCTAssertNotEqual(localID, remoteID)
        await first.store.toggleBookmark(collectionId: "collection", tokenId: localID)
        let deleted = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
                                     updatedAt: Date(timeIntervalSinceReferenceDate: 200), isDeleted: true)
        remote["collection"]?[remoteID] = deleted
        let server = cloud.snapshot(try XCTUnwrap(cloud.records[name]))
        server["payloadData"] = try JSONEncoder().encode(remote) as NSData
        cloud.conflict = server
        cloud.saves.removeAll()
        await synchronize(first.sync)
        XCTAssertEqual(cloud.saves, [[name], [name]])
        let merged = try leaf(name)
        XCTAssertEqual(merged["collection"]?[remoteID], deleted)
        XCTAssertEqual(merged["collection"]?[localID]?.isDeleted, true)
        let local = try await history(first.store)
        XCTAssertEqual(local["collection"]?[remoteID], deleted)
    }

    func testFirstUploadConflictPreservesTrustedSeedAndConcurrentEdit() async throws {
        let original = try seedLegacyHistory()
        cloud.records.removeAll()
        let writer = device()
        _ = try await writer.store.mergeCloudBookmarksData(JSONEncoder().encode(original))
        cloud.failedSave = root + "-0"
        await synchronize(writer.sync, expectFailure: true)
        XCTAssertNil(cloud.records[root])
        cloud.failedSave = nil

        let name = root + "-3"
        var staged = try leaf(name)
        let active = try XCTUnwrap(staged["collection"]).filter { !$0.value.isDeleted }.keys.sorted()
        let target = try XCTUnwrap(active.first)
        let other = try XCTUnwrap(active.last)
        XCTAssertNotEqual(target, other)
        staged["collection"]?[target] = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        cloud.records[name]?["payloadData"] = try JSONEncoder().encode(staged) as NSData
        let server = cloud.snapshot(try XCTUnwrap(cloud.records[name]))
        let deletion = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 200), isDeleted: true)
        staged["collection"]?[other] = deletion
        server["payloadData"] = try JSONEncoder().encode(staged) as NSData
        cloud.conflict = server

        await synchronize(writer.sync)
        XCTAssertNil(cloud.conflict)
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertEqual(restored["collection"]?[target], original["collection"]?[target])
        XCTAssertEqual(restored["collection"]?[other], deletion)
    }

    func testLocalHistorySeedsEmptyCloudAndSplitsOnlyTheRejectedChild() async throws {
        let first = device()
        let expected = try seedLegacyHistory(count: 1024)
        cloud.records.removeAll()
        _ = await first.store.mergeSyncedBookmarksData(try JSONEncoder().encode(expected))
        cloud.rejectedLargeRecords = [root, root + "-b"]
        await synchronize(first.sync)
        XCTAssertEqual(cloud.saves.last, [root])
        XCTAssertEqual(cloud.saves.dropLast().last, [root + "-b"])
        let descendants = cloud.records.keys.filter { $0.hasPrefix(root + "-b") && $0 != root + "-b" }
        XCTAssertEqual(descendants.count, 16)
        XCTAssertEqual(cloud.records.count, 33)
        cloud.saves.removeAll()
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == expected)
        XCTAssertTrue(cloud.saves.isEmpty)
    }

    private func interruptNestedSplit() async throws -> (writer: PlayerICloudSync, parent: String, token: String) {
        try seedLegacyHistory()
        let writer = device()
        await synchronize(writer.sync)
        let parent = root + "-b"
        let original = try leaf(parent)
        let token = try XCTUnwrap(original["collection"]?.first { !$0.value.isDeleted }?.key)
        let active = await writer.store.toggleBookmark(collectionId: "collection", tokenId: token)
        XCTAssertFalse(active)
        cloud.rejectedLargeRecords = [parent]
        cloud.failedSave = parent
        await synchronize(writer.sync, expectFailure: true)
        cloud.failedSave = nil
        XCTAssertTrue(try leaf(parent) == original)
        let children = try (0..<16).map { try leaf(parent + String($0, radix: 16)) }
        XCTAssertEqual(children.compactMap { $0["collection"]?[token]?.isDeleted }, [true])
        cloud.saves.removeAll()
        return (writer.sync, parent, token)
    }

    func testFreshDeviceRecoversCompletedNestedSplitAfterParentPublicationFails() async throws {
        let (_, parent, token) = try await interruptNestedSplit()
        cloud.rejectedLargeRecords.removeAll()
        let reader = device()
        await synchronize(reader.sync)
        let recovered = try await history(reader.store)
        XCTAssertEqual(recovered["collection"]?[token]?.isDeleted, true)
        XCTAssertEqual(cloud.saves, [[parent]])
        XCTAssertEqual(cloud.records[parent]?["payloadData"] as? Data, BookmarkPartitions.branch)

        cloud.saves.removeAll()
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == recovered)
        XCTAssertTrue(cloud.saves.isEmpty)
    }

    func testUnpublishedNestedSplitOnlyDelaysConfirmationOfItsOwnEdits() async throws {
        let (_, parent, token) = try await interruptNestedSplit()
        let children = try (0..<16).map { try leaf(parent + String($0, radix: 16)) }
        let staged = try XCTUnwrap(children.compactMap { $0["collection"]?[token] }.first)
        let sibling = try XCTUnwrap(leaf(root + "-a")["collection"]?.first)
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var storage = BookmarkStorage(defaults: defaults, overflowDirectory: directory)
        let edits = [token: staged, sibling.key: sibling.value]
        let pending = Set(edits.keys.map { PlayerBookmarkPresentationState.Target(collectionId: "collection", tokenId: $0) })
        try storage.save(["collection": edits], rejected: [:], pending: pending)

        let reader = device(suite: suite, overflowDirectory: directory)
        cloud.failedPublication = parent
        await synchronize(reader.sync, expectFailure: true)
        XCTAssertEqual(try pendingEdits(suite, in: directory), [.init(collectionId: "collection", tokenId: token)])

        cloud.failedPublication = nil
        await synchronize(reader.sync)
        XCTAssertTrue(try pendingEdits(suite, in: directory).isEmpty)
    }

    func testFailedNestedProbeLeavesPublishedDataReadableAndRetriesOnWarmCache() async throws {
        let (_, parent, token) = try await interruptNestedSplit()
        let reader = device()
        cloud.failedFetch = parent + "0"
        await synchronize(reader.sync, expectFailure: true)
        let before = try await history(reader.store)
        XCTAssertEqual(before["collection"]?[token]?.isDeleted, false)
        XCTAssertTrue(cloud.saves.isEmpty)

        cloud.failedFetch = nil
        await synchronize(reader.sync)
        let after = try await history(reader.store)
        XCTAssertEqual(after["collection"]?[token]?.isDeleted, true)
        XCTAssertEqual(cloud.saves, [[parent]])
    }

    func testFirstUploadCanRecoverAMissingIntermediateParentAtChildZero() async throws {
        let original = try seedLegacyHistory(count: 1024)
        cloud.records.removeAll()
        let writer = device()
        _ = try await writer.store.mergeCloudBookmarksData(JSONEncoder().encode(original))
        let parent = root + "-0"
        cloud.rejectedLargeRecords = [root, parent]
        cloud.failedPublication = parent
        await synchronize(writer.sync, expectFailure: true)
        XCTAssertNil(cloud.records[root])
        XCTAssertEqual(cloud.records[parent]?["payloadData"] as? Data, BookmarkPartitions.staging)
        let last = try XCTUnwrap(cloud.records.removeValue(forKey: parent + "f"))
        cloud.failedPublication = nil
        cloud.rejectedLargeRecords = []
        cloud.saves.removeAll()

        let reader = device()
        await synchronize(reader.sync)
        let partial = await reader.store.syncedBookmarksData()
        XCTAssertNil(partial)
        XCTAssertTrue(cloud.saves.isEmpty)

        cloud.records[last.recordID.recordName] = last
        await synchronize(reader.sync)
        let recovered = try await history(reader.store)
        XCTAssertTrue(recovered == original)
        XCTAssertEqual(cloud.saves, [[parent], [root]])
    }

    func testPartialNestedSplitStaysUnpublishedUntilWriterRetries() async throws {
        let (writer, parent, token) = try await interruptNestedSplit()
        let missing = try leaf(parent + "f")["collection"]?[token] == nil ? parent + "f" : parent + "e"
        cloud.records.removeValue(forKey: missing)
        let reader = device()
        await synchronize(reader.sync)
        let before = try await history(reader.store)
        XCTAssertEqual(before["collection"]?[token]?.isDeleted, false)
        XCTAssertEqual(try leaf(parent)["collection"]?[token]?.isDeleted, false)
        XCTAssertNil(cloud.records[missing])
        XCTAssertTrue(cloud.saves.isEmpty)

        await synchronize(writer)
        XCTAssertNotNil(cloud.records[missing])
        XCTAssertEqual(cloud.records[parent]?["payloadData"] as? Data, BookmarkPartitions.branch)
        await synchronize(reader.sync)
        let after = try await history(reader.store)
        XCTAssertEqual(after["collection"]?[token]?.isDeleted, true)
    }

    func testIncompleteNestedSplitOnlyKeepsEditsInThatLeafPending() async throws {
        let (_, parent, token) = try await interruptNestedSplit()
        let missing = try XCTUnwrap(cloud.records.removeValue(forKey: parent + "f"))
        cloud.rejectedLargeRecords.removeAll()
        let other = root + "-a"
        let otherToken = try XCTUnwrap(leaf(other)["collection"]?.first { !$0.value.isDeleted }?.key)
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let editor = device(suite: suite, overflowDirectory: directory)
        await synchronize(editor.sync)
        await editor.store.toggleBookmark(collectionId: "collection", tokenId: token)
        await editor.store.toggleBookmark(collectionId: "collection", tokenId: otherToken)
        await synchronize(editor.sync)

        XCTAssertEqual(try leaf(other)["collection"]?[otherToken]?.isDeleted, true)
        XCTAssertEqual(try leaf(parent)["collection"]?[token]?.isDeleted, true)
        XCTAssertEqual(try pendingEdits(suite, in: directory), [.init(collectionId: "collection", tokenId: token)])

        cloud.records[missing.recordID.recordName] = missing
        await synchronize(editor.sync)
        XCTAssertTrue(try pendingEdits(suite, in: directory).isEmpty)
    }

    func testConcurrentLegacyEditSurvivesPublicationConflict() async throws {
        var expected = try seedLegacyHistory()
        let legacy = cloud.snapshot(try XCTUnwrap(cloud.records[root]))
        expected["collection"]?["token-1"] = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 300), isDeleted: true
        )
        legacy["payloadData"] = try JSONEncoder().encode(expected) as NSData
        cloud.conflict = legacy
        let migrating = device()
        await synchronize(migrating.sync)
        XCTAssertEqual(cloud.saves.flatMap { $0 }.filter { $0 == root }.count, 2)
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == expected)
    }

    func testMissingCorruptOrMisroutedChildrenDoNotApplyAPartialSnapshot() async throws {
        try seedLegacyHistory()
        await synchronize(device().sync)
        let name = root + "-5"
        let misrouted = cloud.snapshot(try XCTUnwrap(cloud.records[name]))
        misrouted["payloadData"] = cloud.records[root + "-6"]?["payloadData"]
        let corrupt = cloud.snapshot(misrouted)
        corrupt["payloadData"] = Data("not JSON".utf8) as NSData
        cloud.saves.removeAll()
        for badRecord in [nil, corrupt, misrouted] {
            cloud.records[name] = badRecord
            let fresh = device()
            await synchronize(fresh.sync, expectFailure: true)
            let local = await fresh.store.syncedBookmarksData()
            XCTAssertNil(local)
            XCTAssertTrue(cloud.saves.isEmpty)
        }
    }

    func testWarmSyncDownloadsOnlyTheChangedLeafAndWritesNothing() async throws {
        try seedLegacyHistory()
        let first = device()
        await synchronize(first.sync)
        cloud.downloads.removeAll()
        cloud.probes.removeAll()
        let idle = await first.sync.syncDomains([.bookmarks])
        XCTAssertFalse(idle.didChange)
        XCTAssertEqual(cloud.downloads, [root])
        XCTAssertEqual(cloud.probes, [(0..<16).map { root + "-" + String($0, radix: 16) + "0" }])

        let name = root + "-8"
        var remote = try leaf(name)
        let token = try XCTUnwrap(remote["collection"]?.first { !$0.value.isDeleted }?.key)
        remote["collection"]?[token] = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 200), isDeleted: true
        )
        cloud.records[name]?["payloadData"] = try JSONEncoder().encode(remote) as NSData
        cloud.downloads.removeAll()
        cloud.saves.removeAll()
        let changed = await first.sync.syncDomains([.bookmarks])
        XCTAssertTrue(changed.didChange)
        XCTAssertEqual(cloud.downloads, [root, name])
        XCTAssertTrue(cloud.saves.isEmpty)
        let bookmarked = await first.store.isBookmarked(collectionId: "collection", tokenId: token)
        XCTAssertFalse(bookmarked)
    }

    func testUnpublishedFutureDeletionCannotHideTheValidLegacyBookmark() async throws {
        let original = try seedLegacyHistory()
        cloud.failedSave = root + "-f"
        await synchronize(device().sync, expectFailure: true)
        let name = root + "-3"
        var staged = try leaf(name)
        let token = try XCTUnwrap(staged["collection"]?.first { !$0.value.isDeleted }?.key)
        staged["collection"]?[token] = PlayerBookmark(
            bookmarkedAt: .distantFuture, updatedAt: .distantFuture, isDeleted: true
        )
        cloud.records[name]?["payloadData"] = try JSONEncoder().encode(staged) as NSData
        cloud.failedSave = nil
        let retry = device()
        await synchronize(retry.sync)
        let local = await retry.store.isBookmarked(collectionId: "collection", tokenId: token)
        XCTAssertTrue(local)
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == original)
    }

    func testFailedStagedRepairKeepsTheSameLegacyBookmarkAfterClockAdvanceAndRestart() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let original = try seedLegacyHistory()
        cloud.failedSave = root
        await synchronize(device().sync, expectFailure: true)

        let name = root + "-3"
        var staged = try leaf(name)
        let token = try XCTUnwrap(staged["collection"]?.first { !$0.value.isDeleted }?.key)
        let future = now.addingTimeInterval(48 * 3600)
        let deletion = PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)
        staged["collection"]?[token] = deletion
        cloud.records[name]?["payloadData"] = try JSONEncoder().encode(staged) as NSData
        cloud.failedSave = name
        let suite = UUID().uuidString
        let reader = device(suite: suite)
        await synchronize(reader.sync, expectFailure: true)
        let before = await reader.store.isBookmarked(collectionId: "collection", tokenId: token)
        XCTAssertTrue(before)
        XCTAssertEqual(try leaf(name)["collection"]?[token], deletion)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 1)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        cloud.failedSave = nil
        let restarted = device(suite: suite)
        await synchronize(restarted.sync)
        let kept = await restarted.store.isBookmarked(collectionId: "collection", tokenId: token)
        XCTAssertTrue(kept)
        XCTAssertEqual(try leaf(name)["collection"]?[token], original["collection"]?[token])
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = try await history(fresh.store)
        XCTAssertTrue(restored == original)
    }

    func testFailedPublicationRetainsBothRejectedVersionsUntilRetryAfterRestart() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        var legacy = try seedLegacyHistory()
        cloud.failedSave = root
        await synchronize(device().sync, expectFailure: true)

        let name = root + "-3"
        var staged = try leaf(name)
        let tokens = try XCTUnwrap(staged["collection"]?.keys.sorted().prefix(4))
        XCTAssertEqual(tokens.count, 4)
        let suite = UUID().uuidString
        let reader = device(suite: suite)
        let future = now.addingTimeInterval(72 * 3600)
        for (index, token) in tokens.enumerated() {
            if index < 2 {
                await reader.store.toggleBookmark(collectionId: "collection", tokenId: token)
            }
            legacy["collection"]?[token] = PlayerBookmark(
                bookmarkedAt: now, updatedAt: now.addingTimeInterval(48 * 3600), isDeleted: index.isMultiple(of: 2)
            )
            staged["collection"]?[token] = PlayerBookmark(
                bookmarkedAt: now, updatedAt: future, isDeleted: !index.isMultiple(of: 2)
            )
        }
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(legacy) as NSData
        cloud.records[name]?["payloadData"] = try JSONEncoder().encode(staged) as NSData
        cloud.saves.removeAll()
        await synchronize(reader.sync, expectFailure: true)
        XCTAssertEqual(cloud.saves, [[root]])

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        cloud.failedSave = nil
        let restarted = device(suite: suite)
        await synchronize(restarted.sync)
        let published = try leaf(name)
        for (index, token) in tokens.enumerated() {
            let bookmarked = try await restarted.store.readBookmark(collectionId: "collection", tokenId: token)
            XCTAssertEqual(bookmarked, index < 2 || index.isMultiple(of: 2))
            XCTAssertEqual(published["collection"]?[token], staged["collection"]?[token])
        }
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
    }

    func testPartialRetryProtectsInterveningEditsAndAcceptsEligibleUneditedChildren() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        var legacy = try seedLegacyHistory()
        cloud.failedSave = root
        await synchronize(device().sync, expectFailure: true)

        let name = root + "-3"
        var staged = try leaf(name)
        var ids = try XCTUnwrap(staged["collection"]?.keys.sorted().makeIterator())
        let removed = try XCTUnwrap(ids.next())
        let added = try XCTUnwrap(ids.next())
        let untouched = try XCTUnwrap(ids.next())
        let stillFuture = try XCTUnwrap(ids.next())
        for id in [removed, added, untouched, stillFuture] {
            legacy["collection"]?[id] = PlayerBookmark(
                bookmarkedAt: now, updatedAt: now.addingTimeInterval(48 * 3600), isDeleted: id == added
            )
            staged["collection"]?[id] = PlayerBookmark(
                bookmarkedAt: now, updatedAt: now.addingTimeInterval(id == stillFuture ? 96 * 3600 : 72 * 3600),
                isDeleted: id != removed
            )
        }
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(legacy) as NSData
        cloud.records[name]?["payloadData"] = try JSONEncoder().encode(staged) as NSData
        let suite = UUID().uuidString
        await synchronize(device(suite: suite).sync, expectFailure: true)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(50 * 3600))
        cloud.failedSave = nil
        cloud.failedFetch = name
        let partial = device(suite: suite)
        await synchronize(partial.sync, expectFailure: true)
        let wasActive = try await partial.store.readBookmark(collectionId: "collection", tokenId: removed)
        XCTAssertTrue(wasActive)
        let deleted = await partial.store.toggleBookmark(collectionId: "collection", tokenId: removed)
        let created = await partial.store.toggleBookmark(collectionId: "collection", tokenId: added)
        XCTAssertFalse(deleted)
        XCTAssertTrue(created)
        await synchronize(device(suite: suite).sync, expectFailure: true)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(96 * 3600))
        cloud.failedFetch = nil
        let retry = device(suite: suite)
        await synchronize(retry.sync)
        let published = try leaf(name)
        for (id, expected) in [(removed, false), (added, true), (untouched, false), (stillFuture, true)] {
            let local = try await retry.store.readBookmark(collectionId: "collection", tokenId: id)
            XCTAssertEqual(local, expected, id)
            XCTAssertEqual(published["collection"]?[id]?.isDeleted, !expected, id)
        }
        XCTAssertEqual(published["collection"]?[untouched], staged["collection"]?[untouched])
        XCTAssertEqual(published["collection"]?[stillFuture], legacy["collection"]?[stillFuture])
    }

    func testTrustedChildSurvivesARejectedParentDeletion() async throws {
        var original = try seedLegacyHistory()
        cloud.failedSave = root
        await synchronize(device().sync, expectFailure: true)
        cloud.failedSave = nil
        let child = root + "-3"
        let id = try XCTUnwrap(leaf(child)["collection"]?.first { !$0.value.isDeleted }?.key)
        original["collection"]?[id] = PlayerBookmark(bookmarkedAt: .distantFuture, isDeleted: true)
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(original) as NSData
        cloud.saves.removeAll()

        await synchronize(device().sync)
        XCTAssertEqual(cloud.saves, [[root]])
        XCTAssertEqual(try leaf(child)["collection"]?[id]?.isDeleted, false)
        let fresh = device()
        await synchronize(fresh.sync)
        let kept = await fresh.store.isBookmarked(collectionId: "collection", tokenId: id)
        XCTAssertTrue(kept)
    }

    func testMissingRootAndFirstChildDoNotForgetARejectedSiblingOnRetry() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let original = try seedLegacyHistory()
        cloud.records.removeAll()
        let suite = UUID().uuidString
        let writer = device(suite: suite)
        _ = try await writer.store.mergeCloudBookmarksData(JSONEncoder().encode(original))
        cloud.failedSave = root + "-0"
        await synchronize(writer.sync, expectFailure: true)
        cloud.failedSave = nil
        let child = root + "-3"
        var staged = try leaf(child)
        let id = try XCTUnwrap(staged["collection"]?.first { !$0.value.isDeleted }?.key)
        let future = now.addingTimeInterval(48 * 3600)
        staged["collection"]?[id] = PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)
        cloud.records[child]?["payloadData"] = try JSONEncoder().encode(staged) as NSData
        cloud.failedFetch = child + "0"
        await synchronize(writer.sync, expectFailure: true)
        XCTAssertNil(cloud.records[root])
        XCTAssertNil(cloud.records[root + "-0"])

        cloud.failedFetch = nil
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        let retry = device(suite: suite)
        await synchronize(retry.sync)
        XCTAssertEqual(try leaf(child)["collection"]?[id], original["collection"]?[id])
        let kept = await retry.store.isBookmarked(collectionId: "collection", tokenId: id)
        XCTAssertTrue(kept)
    }

    func testLegacyRootShrinkingBelowLimitDoesNotReleaseAnUnseenSibling() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let encoder = JSONEncoder()
        var legacy = try seedLegacyHistory(count: 1)
        let active = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100))
        let cost = try encoder.encode(["token-10000": active]).count - 1
        let budget = BookmarkPartitions.payloadLimit + 4 - (try encoder.encode(legacy).count)
        for index in 0..<(budget / cost) {
            let padding = index == 0 ? String(repeating: "x", count: budget % cost) : ""
            legacy["collection"]?["token-\(10000 + index)" + padding] = active
        }
        let large = try encoder.encode(legacy)
        XCTAssertEqual(large.count, BookmarkPartitions.payloadLimit + 4)
        cloud.records[root]?["payloadData"] = large as NSData
        let suite = UUID().uuidString
        let writer = device(suite: suite)
        let missing = root + "-0"
        cloud.failedSave = missing
        await synchronize(writer.sync, expectFailure: true)

        cloud.failedSave = nil
        let name = root + "-3"
        var staged = try leaf(name)
        let token = try XCTUnwrap(staged["collection"]?.first { !$0.value.isDeleted }?.key)
        let future = now.addingTimeInterval(48 * 3600)
        staged["collection"]?[token] = PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)
        cloud.records[name]?["payloadData"] = try encoder.encode(staged) as NSData
        cloud.failedFetch = name + "0"
        await synchronize(writer.sync, expectFailure: true)
        cloud.failedFetch = nil

        legacy["collection"]?["token-0"] = PlayerBookmark(bookmarkedAt: now)
        let smaller = try encoder.encode(legacy)
        XCTAssertLessThan(smaller.count, BookmarkPartitions.payloadLimit)
        cloud.records[root]?["payloadData"] = smaller as NSData
        await synchronize(device(suite: suite).sync)
        XCTAssertNil(cloud.records[missing])
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 1)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        let retry = device(suite: suite)
        await retry.store.toggleBookmark(collectionId: "collection", tokenId: "new")
        await synchronize(retry.sync)
        let kept = try await retry.store.readBookmark(collectionId: "collection", tokenId: token)
        XCTAssertTrue(kept)
        XCTAssertEqual(try leaf(name)["collection"]?[token], active)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
    }

    func testPlannedNestedCopyRemainsRejectedUntilItsPartitionIsReconciled() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        let future = now.addingTimeInterval(48 * 3600)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let active = ["collection": ["token": PlayerBookmark(bookmarkedAt: now)]]
        let deletion = ["collection": ["token": PlayerBookmark(bookmarkedAt: now, updatedAt: future, isDeleted: true)]]
        let suite = UUID().uuidString
        let writer = device(suite: suite).store
        _ = try await writer.mergeCloudBookmarksData(JSONEncoder().encode(active))

        var shallow = BookmarkPartitions(branches: [""])
        for prefix in try BookmarkPartitions.children(of: "") { shallow.leaves[prefix] = [:] }
        let parent = shallow.leafPrefix(collection: "collection", token: "token")
        var nested = shallow
        nested.branches.insert(parent)
        nested.leaves[parent] = deletion
        let child = nested.leafPrefix(collection: "collection", token: "token")
        let initial = try await writer.partitionPlan(nested, forcing: [], preservingUnseen: false)
        let staged = try XCTUnwrap(initial.uploads[child])
        XCTAssertEqual(try JSONDecoder().decode(History.self, from: staged), deletion)

        let retry = device(suite: suite).store
        shallow.leaves[parent] = deletion
        _ = try await retry.partitionPlan(shallow, forcing: [], preservingUnseen: false)
        shallow.leaves[parent] = active
        let unchanged = try await retry.partitionPlan(shallow, forcing: [], preservingUnseen: false)
        XCTAssertTrue(unchanged.uploads.isEmpty)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        for prefix in try BookmarkPartitions.children(of: parent) { nested.leaves[prefix] = [:] }
        nested.leaves[parent] = active
        nested.leaves[child] = deletion
        let repair = try await retry.partitionPlan(nested, forcing: [], preservingUnseen: false)
        let corrected = try XCTUnwrap(repair.uploads[child])
        XCTAssertEqual(try JSONDecoder().decode(History.self, from: corrected), active)
        nested.leaves[parent] = nil
        nested.leaves[child] = active
        let complete = try await retry.partitionPlan(nested, forcing: [], preservingUnseen: false)
        XCTAssertTrue(complete.uploads.isEmpty)
        let released = try await history(device(suite: suite).store)
        XCTAssertEqual(released, active)
    }

    func testOversizedIndivisibleTokenStillSyncsWithinTheSingleEntryLimit() async throws {
        let token = String(repeating: "x", count: BookmarkPartitions.payloadLimit)
        let first = device()
        await first.store.toggleBookmark(collectionId: "a", tokenId: token)
        await synchronize(first.sync)
        let fresh = device()
        await synchronize(fresh.sync)
        let restored = await fresh.store.isBookmarked(collectionId: "a", tokenId: token)
        XCTAssertTrue(restored)
    }

    func testCompressibleLegacyHistorySurvivesOfflineWithoutAFile() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let key = PlayerSyncDomain.bookmarks.key
        let original = try seedLegacyHistory()
        defaults.set(try JSONEncoder().encode(original), forKey: key)
        let first = device(suite: suite, overflowDirectory: directory)
        let migrated = try await history(first.store)
        XCTAssertTrue(migrated == original)
        let recent = try XCTUnwrap(defaults.dictionary(forKey: key)?["recent"] as? [String: Data])
        let packed = try XCTUnwrap(recent["lzfse"])
        XCTAssertLessThanOrEqual(packed.count, 128 * 1024)
        try FileManager.default.removeItem(at: directory)
        let restarted = device(suite: suite, overflowDirectory: directory)
        let restored = try await history(restarted.store)
        XCTAssertTrue(restored == original)
    }

    func testUnchangedSyncRebuildsEvictedArchiveBeforeOfflineRestart() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        var original = try seedLegacyHistory()
        for _ in 0..<8000 {
            original["random", default: [:]][UUID().uuidString] = PlayerBookmark(bookmarkedAt: .distantPast)
        }
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(original) as NSData
        let first = device(suite: suite, overflowDirectory: directory)
        await synchronize(first.sync)
        try FileManager.default.removeItem(at: directory)
        cloud.saves.removeAll()
        let result = await first.sync.syncDomains([.bookmarks])
        XCTAssertTrue(result.failedDomains.isEmpty)
        XCTAssertFalse(result.didChange)
        XCTAssertTrue(cloud.saves.isEmpty)
        let offline = device(suite: suite, overflowDirectory: directory)
        let restored = try await history(offline.store)
        XCTAssertTrue(restored == original)
    }

    func testSmallRootUploadClearsPendingEditOnlyAfterSuccess() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = device(suite: suite, overflowDirectory: directory)
        await writer.store.toggleBookmark(collectionId: "collection", tokenId: "new")
        cloud.failedSave = root
        await synchronize(writer.sync, expectFailure: true)
        XCTAssertEqual(try pendingEdits(suite, in: directory), [.init(collectionId: "collection", tokenId: "new")])

        cloud.failedSave = nil
        await synchronize(writer.sync)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 1)
        XCTAssertTrue(try pendingEdits(suite, in: directory).isEmpty)
    }

    func testColdEvictionPreservesPendingAdditionAndDeletionAfterNewerCloudChanges() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date()
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        var remote = try seedLegacyHistory(count: 2)
        let writer = device(suite: suite, overflowDirectory: directory)
        await synchronize(writer.sync)
        await writer.store.toggleBookmark(collectionId: "collection", tokenId: "token-1")
        await writer.store.toggleBookmark(collectionId: "collection", tokenId: "new")
        let edited = try await history(writer.store)
        let deletion = try XCTUnwrap(edited["collection"]?["token-1"])
        let addition = try XCTUnwrap(edited["collection"]?["new"])
        XCTAssertTrue(deletion.isDeleted)
        XCTAssertFalse(addition.isDeleted)

        let newer = PlayerBookmark(bookmarkedAt: now.addingTimeInterval(60))
        for index in 0..<3072 {
            let token = Data(SHA512.hash(data: Data(String(index).utf8))).base64EncodedString()
            remote["other", default: [:]][token] = newer
        }
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(remote) as NSData
        cloud.failedFetch = root + "-6"
        await synchronize(writer.sync, expectFailure: true)
        XCTAssertTrue(cloud.saves.isEmpty)
        try FileManager.default.removeItem(at: directory)

        let restarted = device(suite: suite, overflowDirectory: directory)
        let offline = try await history(restarted.store)
        XCTAssertLessThan(offline["other"]?.count ?? 0, 3072)
        XCTAssertEqual(offline["collection"]?["token-1"], deletion)
        XCTAssertEqual(offline["collection"]?["new"], addition)
        let pending: Set<PlayerBookmarkPresentationState.Target> = [
            .init(collectionId: "collection", tokenId: "token-1"),
            .init(collectionId: "collection", tokenId: "new")
        ]
        XCTAssertEqual(try pendingEdits(suite, in: directory), pending)

        cloud.failedFetch = nil
        cloud.failedPublication = root
        await synchronize(restarted.sync, expectFailure: true)
        XCTAssertEqual(try pendingEdits(suite, in: directory), pending)

        cloud.failedPublication = nil
        await synchronize(restarted.sync)
        XCTAssertEqual(cloud.records[root]?["schemaVersion"] as? Int, 2)
        XCTAssertTrue(try pendingEdits(suite, in: directory).isEmpty)
        let reader = device()
        await synchronize(reader.sync)
        let published = try await history(reader.store)
        remote["collection"]?["token-1"] = deletion
        remote["collection"]?["new"] = addition
        XCTAssertTrue(published == remote)
    }

    func testEvictionAfterCorruptReplacementPreservesAndUploadsAnOlderLocalDeletion() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        var expected = try seedLegacyHistory(count: 2)
        let added = try XCTUnwrap(expected["collection"]?["token-1"]?.bookmarkedAt)
        let newer = PlayerBookmark(bookmarkedAt: added.addingTimeInterval(60))
        for _ in 0..<8000 { expected["random", default: [:]][UUID().uuidString] = newer }
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(expected) as NSData

        let deletion = PlayerBookmark(bookmarkedAt: added, updatedAt: added.addingTimeInterval(1), isDeleted: true)
        expected["collection"]?["token-1"] = deletion
        let writer = device(suite: suite, overflowDirectory: directory)
        _ = try await writer.store.mergeCloudBookmarksData(JSONEncoder().encode(expected))
        let marker = UserDefaults(suiteName: suite)?.dictionary(forKey: PlayerSyncDomain.bookmarks.key)
        let recent = try LegacyBookmarks.unpack(marker?["recent"])
        XCTAssertNil(try JSONDecoder().decode(History.self, from: recent)["collection"]?["token-1"])

        let archive = directory.appendingPathComponent(BookmarkStorage.filename)
        let corrupt = Data("corrupt".utf8)
        try corrupt.write(to: archive, options: .atomic)
        await synchronize(writer.sync, expectFailure: true)
        XCTAssertTrue(cloud.saves.isEmpty)
        XCTAssertEqual(try Data(contentsOf: archive), corrupt)
        try FileManager.default.removeItem(at: archive)
        await synchronize(writer.sync)

        let offline = device(suite: suite, overflowDirectory: directory)
        let restored = try await history(offline.store)
        XCTAssertTrue(restored == expected)
        let reader = device()
        await synchronize(reader.sync)
        let published = try await history(reader.store)
        XCTAssertEqual(published["collection"]?["token-1"], deletion)
    }

    func testLargeDefaultsMigrateAndRecoverAfterCacheEvictionWithoutLosingRecentEdits() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let key = PlayerSyncDomain.bookmarks.key
        var original = try seedLegacyHistory()
        for _ in 0..<6000 {
            original["random", default: [:]][UUID().uuidString] = PlayerBookmark(bookmarkedAt: .distantPast)
        }
        cloud.records[root]?["payloadData"] = try JSONEncoder().encode(original) as NSData
        defaults.set(try JSONEncoder().encode(original), forKey: key)
        let first = device(suite: suite, overflowDirectory: directory)
        let migrated = try await history(first.store)
        XCTAssertTrue(migrated == original)
        XCTAssertNil(defaults.data(forKey: key))
        let recent = defaults.dictionary(forKey: key)?["recent"]
        let fallback = try XCTUnwrap(recent as? Data ?? (recent as? [String: Data])?["lzfse"])
        XCTAssertLessThanOrEqual(fallback.count, 128 * 1024)
        let restarted = device(suite: suite, overflowDirectory: directory)
        let before = try await history(restarted.store)
        XCTAssertTrue(before == original)
        await restarted.store.toggleBookmark(collectionId: "collection", tokenId: "token-1")
        await restarted.store.toggleBookmark(collectionId: "collection", tokenId: "new")
        let edited = try await history(restarted.store)
        try FileManager.default.removeItem(at: directory)
        let recovered = device(suite: suite, overflowDirectory: directory)
        let offline = try await history(recovered.store)
        XCTAssertEqual(offline["collection"]?["token-1"]?.isDeleted, true)
        XCTAssertEqual(offline["collection"]?["new"]?.isDeleted, false)
        await synchronize(recovered.sync)
        let restored = try await history(recovered.store)
        XCTAssertTrue(restored == edited)
        let nextLaunch = device(suite: suite, overflowDirectory: directory)
        let offlineAgain = try await history(nextLaunch.store)
        XCTAssertTrue(offlineAgain == edited)
    }
}
