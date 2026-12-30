import CloudKit
import os
import XCTest
@_spi(Testing) @testable import PlayerSync

#if os(macOS)
import AppKit
private typealias TestApplication = NSApplication
#else
import UIKit
private typealias TestApplication = UIApplication
#endif

@MainActor
final class PlayerICloudSyncTests: XCTestCase {
    private let bookmarks = Data(#"{"collection":{"local":{"bookmarkedAt":100}}}"#.utf8)

    private typealias Results = PlayerCloudRecords.RecordResults

    @MainActor
    private final class Cloud {
        var status: CKAccountStatus = .available
        var accountQuery: (() throws -> CKAccountStatus)?
        var fetch: (([CKRecord.ID]) async throws -> Results)?
        var save: (([CKRecord]) throws -> Results)?
        var fetches: [[CKRecord.ID]] = []
        var saves: [[CKRecord]] = []
        var failures: [String] = []

        var client: PlayerCloudRecords.Client {
            PlayerCloudRecords.Client(
                accountStatus: { try self.accountQuery?() ?? self.status },
                fetch: { ids in
                    self.fetches.append(ids)
                    if let fetch = self.fetch { return try await fetch(ids) }
                    return Dictionary(uniqueKeysWithValues: ids.map { ($0, .failure(CKError(.unknownItem))) })
                },
                save: { records in
                    self.saves.append(records)
                    if let save = self.save { return try save(records) }
                    return Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) })
                }
            )
        }
    }

    private let probe = CKRecord.ID(recordName: "player-bookmarks-0")
    private var allFetchIDs: [CKRecord.ID] { PlayerSyncDomain.allCases.map(id) + [probe] }
    private let cloud = Cloud()
    private let notifications = NotificationCenter()
    private let allDomains = Set(PlayerSyncDomain.allCases)

    private func id(_ domain: PlayerSyncDomain) -> CKRecord.ID {
        CKRecord.ID(recordName: domain.cloudKitRecordName)
    }

    func testMissingRecordsSeedOnlyFetchedDomainsAndDeriveContinueViewing() async throws {
        let sync = try makeSync()
        let domains: Set<PlayerSyncDomain> = [.viewingProgress, .continueViewingState]
        let result = await sync.syncDomains(domains)
        XCTAssertTrue(result.failedDomains.isEmpty)
        XCTAssertEqual(cloud.fetches, [[id(.viewingProgress), id(.continueViewingState)]])
        XCTAssertEqual(cloud.saves.count, 1)
        let saves = try XCTUnwrap(cloud.saves.first)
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
        let bookmarkID = id(.bookmarks)
        cloud.save = { records in
            Dictionary(uniqueKeysWithValues: records.map { record in
                (record.recordID, record.recordID == bookmarkID ? .failure(CKError(.networkFailure)) : .success(record))
            })
        }
        let result = await sync.syncDomains(allDomains)
        XCTAssertEqual(result.failedDomains, [.bookmarks])
        XCTAssertEqual(cloud.fetches.count, 1)
        XCTAssertEqual(cloud.saves.map(\.count), [3])
        XCTAssertEqual(cloud.failures, [
            "CloudKit save failed for bookmark (\(CKErrorDomain) code \(CKError.Code.networkFailure.rawValue))"
        ])
    }

    func testOversizedRequestsSplitUntilAllRecordsSucceed() async throws {
        let sync = try makeSync()
        cloud.fetch = { ids in
            guard ids.count == 1 else { throw CKError(.limitExceeded) }
            throw CKError(.unknownItem)
        }
        cloud.save = { records in
            guard records.count == 1 else { throw CKError(.limitExceeded) }
            return [records[0].recordID: .success(records[0])]
        }
        let result = await sync.syncDomains(allDomains)
        XCTAssertTrue(result.failedDomains.isEmpty)
        let ids = PlayerSyncDomain.allCases.map(id)
        let expected = [ids, [ids[0]], Array(ids.suffix(2)), [ids[1]], [ids[2]]]
        XCTAssertEqual(cloud.fetches, [
            allFetchIDs, Array(ids.prefix(2)), [ids[0]], [ids[1]], [ids[2], probe], [ids[2]], [probe]
        ])
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, expected)
        XCTAssertTrue(cloud.failures.isEmpty)
    }

    func testSplitReportsMissingResultAfterSizeError() async throws {
        let sync = try makeSync()
        let bookmarkID = id(.bookmarks)
        cloud.save = { records in
            if records.count > 1 { throw CKError(.limitExceeded) }
            let record = records[0]
            return record.recordID == bookmarkID ? [:] : [record.recordID: .success(record)]
        }
        let result = await sync.syncDomains([.viewingProgress, .bookmarks])
        XCTAssertEqual(result.failedDomains, [.bookmarks])
        XCTAssertEqual(cloud.failures, ["CloudKit save failed for bookmark (missing result)"])
    }

    func testSingleOversizedSaveRetriesAloneWithoutResubmittingSuccessfulRecords() async throws {
        let sync = try makeSync()
        let bookmarks = id(.bookmarks)
        cloud.save = { records in
            Dictionary(uniqueKeysWithValues: records.map { record in
                let rejected = records.count > 1 && record.recordID == bookmarks
                return (record.recordID, rejected ? .failure(CKError(.limitExceeded)) : .success(record))
            })
        }
        let result = await sync.syncDomains([.viewingProgress, .bookmarks])
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [[id(.viewingProgress), bookmarks], [bookmarks]])
        XCTAssertTrue(result.failedDomains.isEmpty)
        XCTAssertTrue(cloud.failures.isEmpty)
    }

    func testSingleOversizedFetchStopsAfterOneStandaloneAttempt() async throws {
        let sync = try makeSync()
        let bookmarks = id(.bookmarks)
        cloud.fetch = { ids in
            Dictionary(uniqueKeysWithValues: ids.map { id in
                (id, .failure(CKError(id == bookmarks ? .limitExceeded : .unknownItem)))
            })
        }
        let result = await sync.syncDomains([.viewingProgress, .bookmarks])
        XCTAssertEqual(cloud.fetches, [[id(.viewingProgress), bookmarks, probe], [bookmarks]])
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [[id(.viewingProgress)]])
        XCTAssertEqual(result.failedDomains, [.bookmarks])
        XCTAssertEqual(cloud.failures, [
            "CloudKit fetch failed for bookmark (\(CKErrorDomain) code \(CKError.Code.limitExceeded.rawValue))"
        ])
    }

    func testSplittingOversizedItemsDoesNotResubmitSuccessfulSaves() async throws {
        let sync = try makeSync()
        let progress = id(.viewingProgress)
        cloud.save = { records in
            Dictionary(uniqueKeysWithValues: records.map { record in
                let rejected = records.count > 1 && record.recordID != progress
                return (record.recordID, rejected ? .failure(CKError(.limitExceeded)) : .success(record))
            })
        }
        let result = await sync.syncDomains(allDomains)
        XCTAssertTrue(result.failedDomains.isEmpty)
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [
            PlayerSyncDomain.allCases.map(id), [id(.continueViewingState)], [id(.bookmarks)]
        ])
    }

    func testOversizedBookmarkRecordDoesNotBlockOtherSavesOrConflictRecovery() async throws {
        let sync = try makeSync()
        let oversized = id(.bookmarks)
        let server = record(for: .viewingProgress)
        cloud.save = { records in
            if records.contains(where: { $0.recordID == oversized }) { throw CKError(.limitExceeded) }
            if records.contains(where: { $0.recordID == server.recordID && $0 !== server }) {
                throw CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: server])
            }
            return Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) })
        }
        let result = await sync.syncDomains(allDomains)
        XCTAssertEqual(result.failedDomains, [.bookmarks])
        let singleSaves = cloud.saves.filter { $0.count == 1 }.map { $0[0] }
        XCTAssertEqual(singleSaves.map(\.recordID), PlayerSyncDomain.allCases.map(id) + [server.recordID])
        XCTAssertTrue(singleSaves.last === server)
    }

    func testMixedFetchOnlySeedsExplicitlyMissingRecords() async throws {
        let sync = try makeSync()
        let missing = id(.viewingProgress)
        let existing = record(data: bookmarks)
        cloud.fetch = { [probe] _ in
            [missing: .failure(CKError(.unknownItem)), existing.recordID: .success(existing),
             probe: .failure(CKError(.unknownItem))]
        }
        let result = await sync.syncDomains(allDomains)
        XCTAssertEqual(result.failedDomains, [.continueViewingState])
        XCTAssertEqual(cloud.fetches, [allFetchIDs])
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [[missing]])
    }

    func testUnchangedRemoteStateIsNotUploadedAgain() async throws {
        let sync = try makeSync()
        let first = await sync.syncDomains(allDomains)
        XCTAssertTrue(first.didChange)
        let snapshot = try XCTUnwrap(cloud.saves.first)
        let response = legacyResponse(snapshot)
        cloud.fetch = { _ in response }
        let unchanged = await sync.syncDomains(allDomains)
        XCTAssertFalse(unchanged.didChange)
        XCTAssertTrue(unchanged.failedDomains.isEmpty)
        XCTAssertEqual(cloud.saves.count, 1)
    }

    func testContinueViewingConvergesAcrossDevicesWithANewerLegacyClear() async throws {
        let active = PlayerContinueViewingState(entries: [
            .init(collectionId: "collection", updatedAt: Date(timeIntervalSinceReferenceDate: 100))
        ])
        let clear = PlayerContinueViewingState(entries: [], updatedAt: Date(timeIntervalSinceReferenceDate: 300))
        try await assertContinueViewingConverges(active, clear, expected: active)
    }

    func testContinueViewingConvergesAcrossDevicesWithSimultaneousEdits() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let first = PlayerContinueViewingEntry(collectionId: "a", updatedAt: date)
        let second = PlayerContinueViewingEntry(collectionId: "b", updatedAt: date)
        let removal = PlayerContinueViewingEntry(collectionId: "z", updatedAt: date, isRemoved: true)
        try await assertContinueViewingConverges(
            .init(entries: [first]), .init(entries: [removal, second]),
            expected: .init(entries: [removal, first, second])
        )
    }

    func testContinueViewingConvergesWhenTheWinningRemovalFallsOutsideTheNewestTwenty() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 300)
        let recent = (100..<120).map {
            PlayerContinueViewingEntry(collectionId: String($0), updatedAt: date, isRemoved: true)
        }
        let unrelated = PlayerContinueViewingEntry(collectionId: "other", updatedAt: date.addingTimeInterval(-200))
        for removedAt in [date, date.addingTimeInterval(-10)] {
            let removal = PlayerContinueViewingEntry(collectionId: "z", updatedAt: removedAt, isRemoved: true)
            let stale = PlayerContinueViewingEntry(collectionId: "z", updatedAt: date.addingTimeInterval(-100))
            try await assertContinueViewingConverges(
                .init(entries: [removal]),
                .init(entries: recent + [stale, unrelated]),
                expected: .init(entries: recent + [unrelated], earlierRemovals: ["z": removedAt])
            )
        }
    }

    func testQuarantinedEntryCannotMoveTheRecentListBoundaryBetweenClients() async throws {
        for removed in [false, true] {
            func entry(_ id: String, _ date: Date) -> PlayerContinueViewingEntry {
                .init(collectionId: id, updatedAt: date, isRemoved: removed)
            }
            let now = Date(timeIntervalSinceReferenceDate: 300)
            let common = (0..<20).map { entry("collection-\($0)", now.addingTimeInterval(-Double($0))) }
            let visible = entry("X", now.addingTimeInterval(-4.5))
            let earlier = entry("X", now.addingTimeInterval(-50))
            let rejected = entry("X", .distantFuture)
            let server = PlayerContinueViewingState(entries: [rejected] + common).normalized()
            let a = try makeSync(continueViewing: .init(entries: common + [visible]))
            let b = try makeSync(continueViewing: .init(entries: common + [earlier]))
            try await assertContinueViewingConverges([a, b, a], from: server, expected: server, uploads: 0)

            let noncanonical = PlayerContinueViewingState(entries: [rejected] + common, updatedAt: now)
            try await assertContinueViewingConverges([b, a, b], from: noncanonical, expected: server, uploads: 1)
        }
    }

    func testThreeDevicesRestoreADisplacedReopeningWhenAnotherCollectionIsRemoved() async throws {
        let recent = Date(timeIntervalSinceReferenceDate: 300)
        let active = (100..<120).map { PlayerContinueViewingEntry(collectionId: "a\($0)", updatedAt: recent) }
        let removed = (100..<120).map {
            PlayerContinueViewingEntry(collectionId: "r\($0)", updatedAt: recent, isRemoved: true)
        }
        let full = PlayerContinueViewingState(
            entries: removed + active, earlierRemovals: ["z": Date(timeIntervalSinceReferenceDate: 100)]
        )
        let reopening = PlayerContinueViewingEntry(collectionId: "z", updatedAt: Date(timeIntervalSinceReferenceDate: 200))
        let removal = PlayerContinueViewingEntry(
            collectionId: "a100", updatedAt: Date(timeIntervalSinceReferenceDate: 400), isRemoved: true
        )
        let expected = PlayerContinueViewingState(
            entries: [removal] + Array(removed.dropLast()) + Array(active.dropFirst()) + [reopening],
            earlierRemovals: ["r119": recent]
        )

        for (first, second) in [(reopening, removal), (removal, reopening)] {
            let a = try makeSync(continueViewing: full)
            let b = try makeSync(continueViewing: .init(entries: [first]))
            let c = try makeSync(continueViewing: .init(entries: [second]))
            try await assertContinueViewingConverges([b, c, a, b], from: full, expected: expected, uploads: 2)
        }
    }

    private func assertContinueViewingConverges(
        _ lhs: PlayerContinueViewingState,
        _ rhs: PlayerContinueViewingState,
        expected: PlayerContinueViewingState,
        line: UInt = #line
    ) async throws {
        for (local, remote) in [(lhs, rhs), (rhs, lhs)] {
            let a = try makeSync(continueViewing: local)
            let b = try makeSync(continueViewing: remote)
            try await assertContinueViewingConverges(
                [a, b], from: remote, expected: expected, uploads: remote == expected ? 0 : 1, line: line
            )
        }
    }

    private func assertContinueViewingConverges(
        _ clients: [PlayerICloudSync],
        from remote: PlayerContinueViewingState,
        expected: PlayerContinueViewingState,
        uploads: Int,
        line: UInt = #line
    ) async throws {
        let initial = record(for: .continueViewingState, data: try JSONEncoder().encode(remote))
        cloud.saves.removeAll()
        for (index, client) in (clients + clients).enumerated() {
            let fetched = try XCTUnwrap((cloud.saves.last?.first ?? initial).copy() as? CKRecord)
            cloud.fetch = { _ in [fetched.recordID: .success(fetched)] }
            let result = await client.syncDomains([.continueViewingState])
            XCTAssertTrue(result.failedDomains.isEmpty, line: line)
            if index >= clients.count { XCTAssertFalse(result.didChange, line: line) }
        }
        XCTAssertEqual(cloud.saves.count, uploads, line: line)
        let server = cloud.saves.last?.first ?? initial
        let data = try XCTUnwrap(server["payloadData"] as? Data)
        XCTAssertEqual(try JSONDecoder().decode(PlayerContinueViewingState.self, from: data), expected, line: line)
    }

    func testValidUpdatesAlongsideQuarantinedBookmarksResetPollingOnlyOnce() async throws {
        let sync = try makeSync()
        _ = await sync.syncDomains(allDomains)
        let snapshot = try XCTUnwrap(cloud.saves.first)
        let bookmarks = try XCTUnwrap(snapshot.first { $0.recordID == id(.bookmarks) })
        let invalid = PlayerBookmark(bookmarkedAt: .distantFuture, updatedAt: .distantFuture, isDeleted: true)
        let valid = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 200))
        let data = try JSONEncoder().encode(["collection": ["local": invalid, "remote": valid]])
        bookmarks["payloadData"] = data as NSData
        let response = legacyResponse(snapshot)
        cloud.fetch = { _ in response }
        var polling = PlayerICloudSync.Polling()
        polling.record(.init(), fullSync: true)
        polling.record(.init(), fullSync: true)
        XCTAssertEqual(polling.interval, 120)

        let changed = await sync.syncDomains(allDomains)
        XCTAssertTrue(changed.failedDomains.isEmpty)
        XCTAssertTrue(changed.didChange)
        polling.record(changed, fullSync: true)
        XCTAssertEqual(polling.interval, 60)

        let unchanged = await sync.syncDomains(allDomains)
        XCTAssertFalse(unchanged.didChange)
        polling.record(unchanged, fullSync: true)
        XCTAssertEqual(polling.interval, 120)
        XCTAssertEqual(cloud.saves.count, 1)
    }

    func testConflictRetryBatchesOnlyDomainsWithOutstandingChanges() async throws {
        let sync = try makeSync()
        let progress = record(for: .viewingProgress)
        let remoteBookmarks = record()
        let state = id(.continueViewingState)
        cloud.save = { [weak cloud] _ in
            cloud?.save = nil
            return [
                progress.recordID: .failure(CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: progress])),
                remoteBookmarks.recordID: .failure(CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: remoteBookmarks])),
                state: .failure(CKError(.networkUnavailable))
            ]
        }
        let result = await sync.syncDomains(allDomains)
        XCTAssertEqual(result.failedDomains, [.continueViewingState])
        XCTAssertEqual(cloud.saves.map(\.count), [3, 2])
        let retry = try XCTUnwrap(cloud.saves.last)
        XCTAssertTrue(retry.first === progress)
        XCTAssertTrue(retry.last === remoteBookmarks)
    }

    func testSecondConflictAndMissingSaveResultAreRetriedLater() async throws {
        let sync = try makeSync()
        let conflict = record()
        cloud.save = { _ in
            [conflict.recordID: .failure(CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: conflict]))]
        }
        let result = await sync.syncDomains([.viewingProgress, .bookmarks])
        XCTAssertEqual(result.failedDomains, [.viewingProgress, .bookmarks])
        XCTAssertEqual(cloud.saves.map(\.count), [2, 1])
        XCTAssertEqual(cloud.failures, [
            "CloudKit save failed for viewing progress (missing result)",
            "CloudKit save retry failed for bookmark (\(CKErrorDomain) code \(CKError.Code.serverRecordChanged.rawValue))"
        ])
    }

    func testPartialFetchAndThrownSaveDoNotUploadUnfetchedSnapshots() async throws {
        let sync = try makeSync()
        let missing = id(.bookmarks)
        let progress = id(.viewingProgress)
        cloud.fetch = { [probe] _ in
            throw CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [
                missing: CKError(.unknownItem), progress: CKError(.networkFailure), probe: CKError(.unknownItem)
            ]])
        }
        cloud.save = { _ in throw CKError(.networkUnavailable) }
        let result = await sync.syncDomains(allDomains)
        XCTAssertEqual(result.failedDomains, allDomains)
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [[missing]])
        XCTAssertEqual(cloud.failures, [
            "CloudKit fetch failed for viewing progress (\(CKErrorDomain) code \(CKError.Code.networkFailure.rawValue))",
            "CloudKit fetch failed for continue viewing state (missing result)",
            "CloudKit save failed for bookmark (\(CKErrorDomain) code \(CKError.Code.networkUnavailable.rawValue))"
        ])
    }

    func testWholeFetchFailureCannotSeedLocalValues() async throws {
        let sync = try makeSync()
        for code in [CKError.Code.networkFailure, .unknownItem] {
            cloud.failures.removeAll()
            cloud.fetch = { _ in throw CKError(code, userInfo: [NSLocalizedDescriptionKey: "private record details"]) }
            let result = await sync.syncDomains(allDomains)
            XCTAssertEqual(result.failedDomains, allDomains)
            XCTAssertTrue(cloud.saves.isEmpty)
            XCTAssertEqual(cloud.failures, PlayerSyncDomain.allCases.map {
                "CloudKit fetch failed for \($0.logLabel) (\(CKErrorDomain) code \(code.rawValue))"
            })
        }
    }

    func testPollingBacksOffOnlyAfterUnchangedFullSyncsAndResetsOnActivity() {
        var polling = PlayerICloudSync.Polling()
        for interval: TimeInterval in [60, 120, 240, 300, 300] {
            polling.record(.init(), fullSync: true)
            XCTAssertEqual(polling.interval, interval)
            polling.record(.init(), fullSync: false)
            XCTAssertEqual(polling.interval, interval)
        }
        polling.record(.init(didChange: true), fullSync: false)
        XCTAssertEqual(polling.interval, 60)
        polling.record(.init(pausePolling: true), fullSync: true)
        XCTAssertNil(polling.interval)
    }

    private func flush(_ sync: PlayerICloudSync) async {
        let flushed = expectation(description: "Synced all pending changes")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 2)
    }

    func testBackgroundFlushWaitsForFollowUpWritesAcrossBothQueues() async throws {
        let sync = try makeSync()
        let (bookmarkGate, releaseBookmark) = AsyncStream<Void>.makeStream()
        let (pageGate, releasePage) = AsyncStream<Void>.makeStream()
        let pageStarted = expectation(description: "Follow-up page write started")
        let flushed = expectation(description: "Background flush returned")
        var events = [String]()
        PlayerPersistenceUpdates.bookmarks.enqueue {
            for await _ in bookmarkGate {}
            events.append("first bookmark")
        }
        PlayerPersistenceUpdates.bookmarks.enqueue {
            events.append("second bookmark")
            PlayerPersistenceUpdates.viewing.enqueue {
                pageStarted.fulfill()
                for await _ in pageGate {}
                events.append("page")
            }
        }
        Task.immediate { @MainActor in
            await sync.flushPendingPersistenceAndChanges()
            events.append("flush")
            flushed.fulfill()
        }
        releaseBookmark.finish()
        await fulfillment(of: [pageStarted], timeout: 2)
        XCTAssertEqual(events, ["first bookmark", "second bookmark"])
        XCTAssertTrue(cloud.fetches.isEmpty)
        releasePage.finish()
        await fulfillment(of: [flushed], timeout: 2)
        XCTAssertEqual(events, ["first bookmark", "second bookmark", "page", "flush"])
        await flush(sync)
    }

    func testCancellationAfterRemoteCommitReportsChangeWithoutUploading() async throws {
        let suite = UUID().uuidString
        let store = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!)
        let sync = try makeSync(suite: suite, progressStore: store)
        let page = PlayerViewingProgress(
            collectionId: "other", collectionName: "Other", tokenId: "remote",
            tokenIndex: 4, tokenCount: 10, updatedAt: Date(timeIntervalSinceReferenceDate: 200)
        )
        let remote = try record(for: .viewingProgress, data: JSONEncoder().encode([page.collectionId: page]))
        cloud.fetch = { _ in [remote.recordID: .success(remote)] }
        let task = Task { @MainActor in await sync.syncDomains([.viewingProgress]) }
        let observer = NotificationCenter.default.addObserver(
            forName: .playerViewingProgressDidChange, object: nil, queue: nil
        ) { _ in task.cancel() }
        defer { NotificationCenter.default.removeObserver(observer) }

        let result = await task.value
        let saved = await store.progress(collectionId: page.collectionId)
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(saved, page)
        XCTAssertTrue(result.didChange)
        XCTAssertTrue(cloud.saves.isEmpty)
    }

    func testRemoteViewingBatchPublishesOneCompleteSnapshotWithoutSchedulingAnotherSync() async throws {
        let suite = UUID().uuidString
        let store = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!)
        let sync = try makeSync(suite: suite, progressStore: store)
        let before = await store.progressSnapshot()
        XCTAssertTrue(before.recentContinueViewingProgresses.isEmpty)
        let page = PlayerViewingProgress(
            collectionId: "collection", collectionName: "Collection", tokenId: "remote",
            tokenIndex: 4, tokenCount: 10, updatedAt: Date(timeIntervalSinceReferenceDate: 200)
        )
        let list = PlayerContinueViewingState(entries: [.init(collectionId: page.collectionId, updatedAt: page.updatedAt)])
        let server = try legacyResponse([
            record(for: .viewingProgress, data: JSONEncoder().encode([page.collectionId: page])),
            record(for: .continueViewingState, data: JSONEncoder().encode(list)),
            record(data: bookmarks)
        ])
        cloud.fetch = { _ in server }
        let snapshots = OSAllocatedUnfairLock(initialState: [PlayerViewingProgressSnapshot]())
        let observer = NotificationCenter.default.addObserver(
            forName: .playerViewingProgressDidChange, object: nil, queue: nil
        ) { _ in
            var reader = ViewingStorage(defaults: UserDefaults(suiteName: suite)!)
            try? reader.refresh()
            let snapshot = reader.snapshot()
            snapshots.withLock { $0.append(snapshot) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        await flush(sync)
        XCTAssertEqual(cloud.fetches, [allFetchIDs])
        XCTAssertTrue(cloud.saves.isEmpty)
        let after = await store.progressSnapshot()
        XCTAssertEqual(after.recentContinueViewingProgresses, [page])
        XCTAssertEqual(after.percentagesByCollectionId, [page.collectionId: 50])
        let repeated = await sync.syncDomains(allDomains)
        XCTAssertFalse(repeated.didChange)
        XCTAssertEqual(snapshots.withLock { $0 }, [after])
    }

    func testLocalStoreEditsScheduleOnlyTheirOwnCoordinatorAndChangedDomains() async throws {
        let suite = UUID().uuidString
        let progressStore = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!)
        let bookmarksStore = PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!)
        let sync = try makeSync(suite: suite, progressStore: progressStore, bookmarksStore: bookmarksStore)
        let otherCloud = Cloud()
        let other = try makeSync(cloud: otherCloud)
        await flush(sync)
        await flush(other)
        XCTAssertEqual(otherCloud.fetches, [allFetchIDs])
        let snapshot = legacyResponse(try XCTUnwrap(cloud.saves.first))
        cloud.fetch = { _ in snapshot }
        for client in [cloud, otherCloud] {
            client.fetches.removeAll()
            client.saves.removeAll()
        }

        let page = PlayerViewingProgress(
            collectionId: "collection", collectionName: "Collection", tokenId: "next",
            tokenIndex: 2, tokenCount: 10, updatedAt: Date(timeIntervalSinceReferenceDate: 200)
        )
        await progressStore.markViewed(page, expectedCollectionId: page.collectionId)
        await flush(other)
        XCTAssertTrue(otherCloud.fetches.isEmpty)
        XCTAssertTrue(otherCloud.saves.isEmpty)
        await flush(sync)
        let viewingIDs = [id(.viewingProgress), id(.continueViewingState)]
        XCTAssertEqual(cloud.fetches, [viewingIDs])

        await bookmarksStore.toggleBookmark(collectionId: page.collectionId, tokenId: page.tokenId)
        await flush(other)
        XCTAssertTrue(otherCloud.fetches.isEmpty)
        XCTAssertTrue(otherCloud.saves.isEmpty)
        await flush(sync)
        XCTAssertEqual(cloud.fetches, [viewingIDs, [id(.bookmarks), probe]])
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [viewingIDs, [id(.bookmarks)]])
    }

    func testClockRepairsOnReadScheduleOnlyRepairedDomains() async throws {
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let suite = UUID().uuidString
        let progressStore = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!)
        let bookmarksStore = PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!)
        let sync = try makeSync(suite: suite, progressStore: progressStore, bookmarksStore: bookmarksStore) { delay in
            XCTAssertEqual(delay, 1.5)
        }
        await flush(sync)
        let viewing = expectation(description: "Synced repaired viewing history")
        let bookmarks = expectation(description: "Synced repaired bookmarks")
        let viewingIDs = [id(.viewingProgress), id(.continueViewingState)]
        let bookmarkIDs = [id(.bookmarks), probe]
        cloud.fetch = { ids in
            if ids == viewingIDs { viewing.fulfill() }
            if ids == bookmarkIDs { bookmarks.fulfill() }
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, .failure(CKError(.unknownItem))) })
        }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(
            Date(timeIntervalSinceReferenceDate: -PlayerSyncTimestampPolicy.maximumFutureSkew)
        )
        _ = await progressStore.progressSnapshot()
        await fulfillment(of: [viewing], timeout: 2)
        await flush(sync)
        _ = try await bookmarksStore.readBookmark(collectionId: "collection", tokenId: "local")
        await fulfillment(of: [bookmarks], timeout: 2)
        await flush(sync)
        XCTAssertEqual(cloud.fetches, [allFetchIDs, viewingIDs, bookmarkIDs])
    }

    func testQueuedFullSyncPreservesActivityUntilTheNextPoll() async throws {
        let sync = try makeSync()
        func queueAllDomains() {
            sync.scheduleLocalSync(for: [.viewingProgress, .continueViewingState])
            sync.scheduleLocalSync(for: [.bookmarks])
        }

        sync.start()
        await flush(sync)
        let records = try XCTUnwrap(cloud.saves.first)
        let snapshot = legacyResponse(records)
        cloud.fetch = { _ in snapshot }
        for _ in 0..<3 {
            queueAllDomains()
            await flush(sync)
        }
        XCTAssertEqual(sync.polling.interval, 300)

        let bookmarks = try XCTUnwrap(records.first { $0.recordID == id(.bookmarks) })
        bookmarks["payloadData"] = Data(#"{"collection":{"local":{"bookmarkedAt":100},"remote":{"bookmarkedAt":200}}}"#.utf8) as NSData
        cloud.fetch = { [weak cloud] _ in
            cloud?.fetch = { _ in snapshot }
            queueAllDomains()
            return snapshot
        }
        let previousFetches = cloud.fetches.count
        queueAllDomains()
        await flush(sync)
        XCTAssertEqual(cloud.fetches.count, previousFetches + 2)
        XCTAssertEqual(cloud.saves.count, 1)
        XCTAssertEqual(sync.polling.interval, 60)

        queueAllDomains()
        await flush(sync)
        XCTAssertEqual(sync.polling.interval, 120)
    }

    func testUnavailableAccountsPauseAndTransientStatusesRetry() async throws {
        let sync = try makeSync()
        for status in [CKAccountStatus.noAccount, .restricted, .temporarilyUnavailable, .couldNotDetermine] {
            cloud.status = status
            let result = await sync.syncDomains([.bookmarks])
            let shouldPause = status == .noAccount || status == .restricted
            XCTAssertEqual(result.pausePolling, shouldPause)
            XCTAssertEqual(result.failedDomains, shouldPause ? [] : [.bookmarks])
        }
        XCTAssertTrue(cloud.fetches.isEmpty)
    }

    func testSignedOutRefreshRestoresEvictedBookmarksAndPausesPolling() async throws {
        cloud.status = .noAccount
        try await assertOfflineArchiveRecovery(pausePolling: true)
        XCTAssertTrue(cloud.fetches.isEmpty)
    }

    func testAccountQueryFailureRestoresEvictedBookmarksAndKeepsRetryPending() async throws {
        cloud.accountQuery = { throw CKError(.networkUnavailable) }
        try await assertOfflineArchiveRecovery(pausePolling: false)
        XCTAssertTrue(cloud.fetches.isEmpty)
    }

    func testFailedCloudFetchStillRestoresEvictedBookmarks() async throws {
        cloud.fetch = { _ in throw CKError(.networkUnavailable) }
        try await assertOfflineArchiveRecovery(pausePolling: false)
        XCTAssertEqual(cloud.fetches, [allFetchIDs])
    }

    func testCorruptBookmarkArchiveDoesNotBlockOtherDomains() async throws {
        let (sync, archive, _) = try await makeArchivedSync()
        let corrupt = Data("invalid".utf8)
        try corrupt.write(to: archive, options: .atomic)
        let result = await sync.syncDomains(allDomains)
        XCTAssertEqual(result.failedDomains, [.bookmarks])
        XCTAssertFalse(result.pausePolling)
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [[id(.viewingProgress), id(.continueViewingState)]])
        XCTAssertEqual(try Data(contentsOf: archive), corrupt)
    }

    func testUnreadableViewingHistoryRetriesBothDomainsBeforeFinishingFlush() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let corrupt = Data("truncated".utf8)
        defaults.set(corrupt, forKey: ViewingStorage.commitKey)
        let sync = try makeSync(suite: suite) { [cloud] delay in
            XCTAssertEqual(delay, 5)
            XCTAssertEqual(cloud.saves.flatMap { $0 }.map(\.recordID.recordName),
                           [PlayerSyncDomain.bookmarks.cloudKitRecordName])
            XCTAssertEqual(defaults.data(forKey: ViewingStorage.commitKey), corrupt)
            defaults.removeObject(forKey: ViewingStorage.commitKey)
        }
        let progress = record(for: .viewingProgress)
        cloud.fetch = { ids in
            Dictionary(uniqueKeysWithValues: ids.map { id in
                (id, id == progress.recordID ? .success(progress) : .failure(CKError(.unknownItem)))
            })
        }

        sync.start()
        let flushed = expectation(description: "Viewing history was readable again before the flush completed")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 2)

        let viewingIDs = [id(.viewingProgress), id(.continueViewingState)]
        XCTAssertEqual(cloud.fetches, [allFetchIDs, viewingIDs])
        XCTAssertEqual(cloud.saves.map { $0.map(\.recordID) }, [[id(.bookmarks)], viewingIDs])
        XCTAssertEqual(cloud.failures.count, 2)
    }

    func testActivationCoalescesWithLaunchWithoutLosingLocalEditsOrFlush() async throws {
        let sync = try makeSync()
        sync.start()
        notifications.post(name: TestApplication.didBecomeActiveNotification, object: nil)
        sync.scheduleLocalSync(for: [.bookmarks])
        let flushed = expectation(description: "Initial and subsequent changes synced")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 2)
        XCTAssertEqual(cloud.fetches, [allFetchIDs, [id(.bookmarks), probe]])
    }

    func testReactivationDuringSaveFetchesFreshRecordsBeforeFlushing() async throws {
        let sync = try makeSync()
        cloud.save = { [weak cloud, notifications] records in
            cloud?.save = nil
            notifications.post(name: TestApplication.willResignActiveNotification, object: nil)
            notifications.post(name: TestApplication.didBecomeActiveNotification, object: nil)
            return Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) })
        }
        sync.start()
        let flushed = expectation(description: "Refreshed after reactivation")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 2)
        XCTAssertEqual(cloud.fetches, [allFetchIDs, allFetchIDs])
    }

    func testContinuousEditsCannotPostponeARetry() async throws {
        weak var scheduler: PlayerICloudSync?
        let sync = try makeSync { delay in
            if delay == 5 {
                for _ in 0..<20 { scheduler?.scheduleLocalSync(for: [.viewingProgress]) }
            } else {
                try await Task.sleep(for: .seconds(30))
            }
        }
        scheduler = sync
        let bookmarks = id(.bookmarks)
        cloud.save = { [weak cloud] records in
            cloud?.save = nil
            return Dictionary(uniqueKeysWithValues: records.map { record in
                (record.recordID, record.recordID == bookmarks ? .failure(CKError(.networkFailure)) : .success(record))
            })
        }
        sync.start()
        let flushed = expectation(description: "Retried before edits settled")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 2)
        XCTAssertEqual(cloud.fetches, [allFetchIDs, [id(.viewingProgress), bookmarks, probe]])
    }

    func testSettledEditCanSyncBeforeRetryAndCancelsOldTimer() async throws {
        let cancelled = expectation(description: "Cancelled the outstanding retry")
        weak var scheduler: PlayerICloudSync?
        let sync = try makeSync { delay in
            if delay == 5 {
                scheduler?.scheduleLocalSync(for: [.bookmarks])
                defer { if Task.isCancelled { cancelled.fulfill() } }
                try await Task.sleep(for: .seconds(30))
            } else {
                XCTAssertEqual(delay, 1.5)
            }
        }
        scheduler = sync
        cloud.fetch = { [weak cloud] _ in
            cloud?.fetch = nil
            throw CKError(.networkUnavailable)
        }
        sync.start()
        let flushed = expectation(description: "Synced after edit")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed, cancelled], timeout: 2)
        XCTAssertEqual(cloud.fetches, [allFetchIDs, allFetchIDs])
    }

    func testAccountChangeDiscardsThePreviousAccountsFetchBeforeAnyWrite() async throws {
        let sync = try makeSync()
        cloud.fetch = { [weak cloud, notifications] ids in
            cloud?.status = .noAccount
            notifications.post(name: .CKAccountChanged, object: nil)
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, .failure(CKError(.unknownItem))) })
        }
        sync.start()
        let flushed = expectation(description: "Completed the replacement account check")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 2)
        XCTAssertEqual(cloud.fetches.count, 1)
        XCTAssertTrue(cloud.saves.isEmpty)
        XCTAssertNil(sync.polling.interval)
    }

    func testAccountChangeResumesAFullSyncAfterSignIn() async throws {
        cloud.status = .noAccount
        let sync = try makeSync()
        sync.start()
        let initial = expectation(description: "Signed out")
        sync.flushPendingChanges { initial.fulfill() }
        await fulfillment(of: [initial], timeout: 2)
        XCTAssertTrue(cloud.fetches.isEmpty)
        cloud.status = .available
        notifications.post(name: .CKAccountChanged, object: nil)
        let refreshed = expectation(description: "Signed in")
        sync.flushPendingChanges { refreshed.fulfill() }
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertEqual(cloud.fetches, [allFetchIDs])
    }

    func testLocalEditDuringSignInSurvivesAnEarlierSignedOutResponse() async throws {
        let sync = try makeSync()
        cloud.accountQuery = { [weak cloud, notifications] in
            cloud?.accountQuery = nil
            notifications.post(name: .CKAccountChanged, object: nil)
            return .noAccount
        }
        cloud.save = { [weak sync, weak cloud] records in
            cloud?.save = nil
            sync?.scheduleLocalSync(for: [.bookmarks])
            return Dictionary(uniqueKeysWithValues: records.map { ($0.recordID, .success($0)) })
        }
        sync.start()
        let flushed = expectation(description: "Signed in and saved edits made during sync")
        sync.flushPendingChanges { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 2)
        XCTAssertEqual(cloud.fetches, [allFetchIDs, [id(.bookmarks), probe]])
    }

    private func legacyResponse(_ records: [CKRecord]) -> Results {
        var response: Results = [probe: .failure(CKError(.unknownItem))]
        for record in records { response[record.recordID] = .success(record) }
        return response
    }

    private func assertSkipped(_ record: CKRecord, for domain: PlayerSyncDomain, sync: PlayerICloudSync) async {
        let requestedID = id(domain)
        cloud.fetch = { _ in [requestedID: .success(record)] }
        cloud.saves.removeAll()
        let result = await sync.syncDomains([domain])
        XCTAssertTrue(result.failedDomains.isEmpty)
        XCTAssertFalse(result.didChange)
        XCTAssertTrue(cloud.saves.isEmpty)
        let saves = await savesOnConflict(with: record, for: domain, sync: sync)
        XCTAssertEqual(saves.count, 1)
    }

    private func savesOnConflict(
        with server: CKRecord,
        for domain: PlayerSyncDomain,
        sync: PlayerICloudSync
    ) async -> [CKRecord] {
        cloud.fetch = nil
        cloud.saves.removeAll()
        cloud.save = { [weak cloud] records in
            cloud?.save = nil
            XCTAssertEqual(records.count, 1)
            throw CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: server])
        }
        let result = await sync.syncDomains([domain])
        XCTAssertTrue(result.failedDomains.isEmpty)
        XCTAssertTrue(cloud.saves.allSatisfy { $0.count == 1 })
        return cloud.saves.flatMap { $0 }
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

    private func makeArchivedSync() async throws -> (sync: PlayerICloudSync, archive: URL, suite: String) {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: directory)
        let newer = PlayerBookmark(bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100))
        var tokens = ["oldest": PlayerBookmark(bookmarkedAt: .distantPast)]
        for _ in 0..<8000 { tokens[UUID().uuidString] = newer }
        _ = try await store.mergeCloudBookmarksData(JSONEncoder().encode(["collection": tokens]))
        return (try makeSync(bookmarksStore: store), directory.appendingPathComponent("BookmarkSnapshot.plist"), suite)
    }

    private func assertOfflineArchiveRecovery(pausePolling: Bool, line: UInt = #line) async throws {
        let (sync, archive, suite) = try await makeArchivedSync()
        try FileManager.default.removeItem(at: archive)
        let result = await sync.syncDomains(allDomains)
        XCTAssertEqual(result.pausePolling, pausePolling, line: line)
        XCTAssertEqual(result.failedDomains, pausePolling ? [] : allDomains, line: line)
        XCTAssertFalse(result.didChange, line: line)
        XCTAssertTrue(cloud.saves.isEmpty, line: line)
        let restarted = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: archive.deletingLastPathComponent()
        )
        let restored = try await restarted.readBookmark(collectionId: "collection", tokenId: "oldest")
        XCTAssertTrue(restored, line: line)
    }

    private func makeSync(
        suite: String = "PlayerICloudSyncTests-\(UUID().uuidString)",
        progressStore: PlayerViewingProgressStore? = nil,
        bookmarksStore: PlayerBookmarksStore? = nil,
        continueViewing: PlayerContinueViewingState? = nil,
        cloud: Cloud? = nil,
        waitForSync: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) throws -> PlayerICloudSync {
        let cloud = cloud ?? self.cloud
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
        if let continueViewing {
            defaults.set(try JSONEncoder().encode(continueViewing), forKey: PlayerSyncDomain.continueViewingState.key)
        }
        defaults.set(bookmarks, forKey: PlayerSyncDomain.bookmarks.key)
        return PlayerICloudSync(
            progressStore: progressStore ?? PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!),
            bookmarksStore: bookmarksStore ?? PlayerBookmarksStore(userDefaults: UserDefaults(suiteName: suite)!),
            client: cloud.client,
            notificationCenter: notifications,
            logRecordFailure: { [cloud] in cloud.failures.append($0) },
            waitForSync: waitForSync
        )
    }
}
