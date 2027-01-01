// ∅ 2026 lil org

import XCTest
import os
@_spi(Testing) @testable import PlayerSync

final class PlayerSyncMergeTests: XCTestCase {

    private let userDefaultsSuiteName = "PlayerSyncMergeTests-\(UUID().uuidString)"
    private var userDefaults: UserDefaults { UserDefaults(suiteName: userDefaultsSuiteName)! }
    private lazy var progressStore = PlayerViewingProgressStore(
        userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!
    )
    private lazy var bookmarksStore = PlayerBookmarksStore(
        userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!
    )

    override func setUp() async throws {
        try await super.setUp()
        PlayerSyncLogicalClock.resetForTesting()
        await resetStores()
    }

    override func tearDown() async throws {
        await resetStores()
        userDefaults.removePersistentDomain(forName: userDefaultsSuiteName)
        try await super.tearDown()
    }

    func testLogicalClockKeepsBookmarksSeparateFromViewingActivity() {
        let observedTimestamp = Date().addingTimeInterval(3_600)
        PlayerSyncLogicalClock.observe(observedTimestamp, for: .bookmarks)

        let viewingTimestamp = PlayerSyncLogicalClock.next(for: .viewingProgress)
        let bookmarkTimestamp = PlayerSyncLogicalClock.next(for: .bookmarks)

        XCTAssertLessThan(viewingTimestamp, observedTimestamp)
        XCTAssertGreaterThan(bookmarkTimestamp, observedTimestamp)
    }

    func testLogicalClockSharesProgressAndContinueViewingOrdering() {
        let observedTimestamp = Date().addingTimeInterval(3_600)
        PlayerSyncLogicalClock.observe(observedTimestamp, for: .viewingProgress)

        let continueViewingTimestamp = PlayerSyncLogicalClock.next(for: .continueViewingState)
        let explicitTimestamp = continueViewingTimestamp.addingTimeInterval(3_600)
        let progressTimestamp = PlayerSyncLogicalClock.next(
            for: .viewingProgress,
            after: explicitTimestamp
        )

        XCTAssertGreaterThan(continueViewingTimestamp, observedTimestamp)
        XCTAssertGreaterThan(progressTimestamp, explicitTimestamp)
    }

    func testViewingUpdatesCaptureOneTimestampPerEventBeforeDeferredPersistence() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        let saved = progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: now)
        await progressStore.save(saved)
        let previous = PlayerSyncLogicalClock.next(for: .continueViewingState)
        let position = saved.position
        XCTAssertEqual(position, saved.position)
        XCTAssertFalse(position.hasBeenViewedToEnd)
        XCTAssertEqual(position.recorded(at: saved.updatedAt), saved)
        await tracker.enqueueViewed(nil)
        let opening = await tracker.prepareViewingUpdate(position)
        let completion = progress(
            collectionId: "A", tokenId: "7", tokenIndex: 7, updatedAt: now, hasViewedToEnd: true
        ).position
        XCTAssertFalse(completion.isComplete)
        XCTAssertTrue(completion.hasBeenViewedToEnd)
        let finished = await tracker.prepareViewingUpdate(completion)

        let pending = await progressStore.progress(collectionId: "A")
        XCTAssertEqual(pending, saved)
        await finished()
        await opening()
        let snapshot = await progressStore.progressSnapshot()
        let latest = try XCTUnwrap(snapshot.progress(collectionId: "A"))
        XCTAssertEqual(latest.position, completion)
        XCTAssertEqual(latest.updatedAt.timeIntervalSinceReferenceDate,
                       previous.timeIntervalSinceReferenceDate.nextUp.nextUp)
        XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
        XCTAssertTrue(snapshot.viewedToEndCollectionIds.contains("A"))
        let state = try await syncedContinueViewingState()
        XCTAssertEqual(state.entries.first?.updatedAt, latest.updatedAt)
        XCTAssertEqual(state.entries.first?.isRemoved, true)
    }

    func testLogicalClockBoundsImplausibleFutureTimestamps() {
        let implausibleTimestamp = Date().addingTimeInterval(365 * 24 * 60 * 60)
        PlayerSyncLogicalClock.observe(implausibleTimestamp, for: .viewingProgress)

        let observedTimestamp = PlayerSyncLogicalClock.next(for: .continueViewingState)
        let explicitTimestamp = PlayerSyncLogicalClock.next(
            for: .bookmarks,
            after: implausibleTimestamp
        )
        XCTAssertLessThan(observedTimestamp, implausibleTimestamp)
        XCTAssertLessThan(explicitTimestamp, implausibleTimestamp)
        XCTAssertLessThan(abs(observedTimestamp.timeIntervalSinceNow), 5)
        XCTAssertLessThan(abs(explicitTimestamp.timeIntervalSinceNow), 5)
    }

    func testProgressSnapshotReturnsProgressAndObservesContinueViewingTimestamp() async {
        let collectionId = "collection"
        let savedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )
        let futureTimestamp = PlayerSyncLogicalClock.next(
            for: .continueViewingState
        ).addingTimeInterval(3_600)
        writeProgress([collectionId: savedProgress])
        writeContinueViewing(
            PlayerContinueViewingState(entries: [], updatedAt: futureTimestamp)
        )

        let snapshot = await progressStore.progressSnapshot()
        let nextTimestamp = PlayerSyncLogicalClock.next(for: .viewingProgress)

        XCTAssertEqual(snapshot.progress(collectionId: collectionId), savedProgress)
        XCTAssertGreaterThan(nextTimestamp, futureTimestamp)
    }

    func testCachedContinueViewingHonorsNewerRemovalAfterClockCorrection() async {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let nearLimit = now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew - 60)
        writeProgress([
            "A": progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: now),
            "B": progress(collectionId: "B", tokenId: "2", tokenIndex: 2, updatedAt: now),
            "C": progress(collectionId: "C", tokenId: "3", tokenIndex: 3, updatedAt: nearLimit)
        ])
        writeContinueViewing(PlayerContinueViewingState(entries: [
            .init(collectionId: "A", updatedAt: now.addingTimeInterval(3_600), isRemoved: true),
            .init(collectionId: "B", updatedAt: now)
        ]))
        let before = await continueViewingCollectionIds()
        XCTAssertEqual(before, ["B"])

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(-300))
        _ = await progressStore.progress(collectionId: "A")
        await progressStore.setContinueViewingCollectionId("A")
        let after = await continueViewingCollectionIds()
        XCTAssertEqual(after, ["A", "B"])
    }

    func testClockRepairSurvivesSavingOneCollectionAndReopeningHistory() async {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let future = now.addingTimeInterval(25 * 3600)
        let other = progress(collectionId: "B", tokenId: "1", tokenIndex: 1, updatedAt: now)
        writeProgress([
            "A": progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: future),
            "B": other
        ])
        let viewed = progress(collectionId: "A", tokenId: "7", tokenIndex: 7, updatedAt: now)
        await progressStore.markViewed(viewed, expectedCollectionId: "A")

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2 * 3600))
        let reopened = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        let snapshot = await reopened.progressSnapshot()
        XCTAssertEqual(snapshot.progress(collectionId: "A"), viewed)
        XCTAssertEqual(snapshot.progress(collectionId: "B"), other)
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [viewed])
    }

    func testProgressStoresRevalidateBeforeLocalWritesAndCloudMerges() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let early = progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: now)
        let stale = progress(collectionId: "A", tokenId: "3", tokenIndex: 3, updatedAt: now.addingTimeInterval(1))
        let completed = progress(collectionId: "A", tokenId: "9", tokenIndex: 9, updatedAt: now.addingTimeInterval(2))
        let other = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        await progressStore.save(early)
        await other.save(completed)
        let saved = await progressStore.save(stale)
        XCTAssertFalse(saved)
        let first = await progressStore.progress(collectionId: "A")
        XCTAssertTrue(first?.hasBeenViewedToEnd == true)

        let newest = progress(collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: now.addingTimeInterval(4))
        await other.save(newest)
        let remote = progress(collectionId: "A", tokenId: "4", tokenIndex: 4, updatedAt: now.addingTimeInterval(3))
        let result = await progressStore.mergeSyncedProgressData(try encodedProgress(["A": remote]))
        XCTAssertEqual(result, .remoteWasStale)
        let restarted = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        let persisted = await restarted.progress(collectionId: "A")
        XCTAssertEqual(persisted?.tokenIndex, 0)
        XCTAssertTrue(persisted?.hasBeenViewedToEnd == true)
    }

    func testWarmProgressStoreDiscoversExternalChangesOnSingleAndAggregateReads() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let first = progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: now)
        let second = progress(collectionId: "B", tokenId: "2", tokenIndex: 2, updatedAt: now)
        let newer = progress(collectionId: "A", tokenId: "3", tokenIndex: 3, updatedAt: now.addingTimeInterval(1))
        let other = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        _ = await progressStore.progressSnapshot()
        await other.save(first)
        let current = await progressStore.progress(collectionId: "A")
        XCTAssertEqual(current, first)
        await other.save(second)
        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(snapshot.progress(collectionId: "B"), second)
        await other.save(newer)
        let cloud = await progressStore.syncedProgressData()
        XCTAssertEqual(try JSONDecoder().decode([String: PlayerViewingProgress].self, from: XCTUnwrap(cloud)), [
            "A": newer, "B": second
        ])
    }

    func testConcurrentProgressWritersPreserveCompletionAndLatestPosition() async {
        let first = progressStore
        let second = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let completion = progress(collectionId: "A", tokenId: "9", tokenIndex: 9, updatedAt: now)
        let stop = progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: now.addingTimeInterval(1))
        async let a = first.save(completion)
        async let b = second.save(stop)
        _ = await (a, b)

        let restarted = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        let persisted = await restarted.progress(collectionId: "A")
        var expected = stop
        expected.hasViewedToEnd = true
        XCTAssertEqual(persisted, expected)
    }

    func testProgressMergeKeepsNewerLocalProgressOverStaleRemoteForwardProgress() async throws {
        let collectionId = "collection"
        let newerLocalProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )
        let olderRemoteProgress = progress(
            collectionId: collectionId,
            tokenId: "token-6",
            tokenIndex: 6,
            updatedAt: Date(timeIntervalSinceReferenceDate: 200)
        )

        writeProgress([collectionId: newerLocalProgress])

        let result = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: olderRemoteProgress])
        )

        XCTAssertEqual(result, .remoteWasStale)
        let savedTokenIndex = await progressStore.progress(collectionId: collectionId)?.tokenIndex
        XCTAssertEqual(savedTokenIndex, 2)
    }

    func testProgressMergeAppliesNewerRemoteProgressEvenWhenItMovesBackward() async throws {
        let collectionId = "collection"
        let olderLocalProgress = progress(
            collectionId: collectionId,
            tokenId: "token-6",
            tokenIndex: 6,
            updatedAt: Date(timeIntervalSinceReferenceDate: 200)
        )
        let newerRemoteProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )

        writeProgress([collectionId: olderLocalProgress])

        let result = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: newerRemoteProgress])
        )

        XCTAssertEqual(result, .localChanged)
        let savedTokenIndex = await progressStore.progress(collectionId: collectionId)?.tokenIndex
        XCTAssertEqual(savedTokenIndex, 2)
    }

    func testProgressMergeUsesFurthestProgressWhenTimestampsMatch() async throws {
        let collectionId = "collection"
        let updatedAt = Date(timeIntervalSinceReferenceDate: 300)
        let localProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: updatedAt
        )
        let remoteProgress = progress(
            collectionId: collectionId,
            tokenId: "token-6",
            tokenIndex: 6,
            updatedAt: updatedAt
        )

        writeProgress([collectionId: localProgress])

        let result = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: remoteProgress])
        )

        XCTAssertEqual(result, .localChanged)
        let savedTokenIndex = await progressStore.progress(collectionId: collectionId)?.tokenIndex
        XCTAssertEqual(savedTokenIndex, 6)
    }

    func testProgressMergeBreaksPositionTiesConsistentlyAndKeepsCompletion() {
        func entry(_ id: String, name: String = "Collection", count: Int = 10, completed: Bool = false) -> PlayerViewingProgress {
            PlayerViewingProgress(
                collectionId: "collection", collectionName: name, tokenId: id,
                tokenIndex: 2, tokenCount: count, updatedAt: Date(timeIntervalSinceReferenceDate: 300),
                hasViewedToEnd: completed
            )
        }

        for (a, b, expected) in [
            (entry("a", completed: true), entry("b"), entry("b", completed: true)),
            (entry("a", name: "A"), entry("a", name: "B"), entry("a", name: "B")),
            (entry("a", count: 2), entry("a", count: 3), entry("a", count: 3, completed: true))
        ] {
            XCTAssertEqual(a.merged(with: b), expected)
            XCTAssertEqual(b.merged(with: a), expected)
            XCTAssertEqual(expected.merged(with: a), expected)
            XCTAssertEqual(expected.merged(with: b), expected)
        }
    }

    func testProgressMergeKeepsViewedToEndStateWhileUsingLatestStopPosition() async throws {
        let collectionId = "collection"
        let viewedToEndProgress = progress(
            collectionId: collectionId,
            tokenId: "token-6",
            tokenIndex: 6,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100),
            hasViewedToEnd: true
        )
        let remoteProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )

        writeProgress([collectionId: viewedToEndProgress])

        _ = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: remoteProgress])
        )

        let savedProgress = await progressStore.progress(collectionId: collectionId)
        let mergedProgress = try XCTUnwrap(savedProgress)
        XCTAssertEqual(mergedProgress.tokenIndex, 2)
        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(
            snapshot.viewedToEndCollectionIds,
            [collectionId]
        )
    }

    func testProgressSaveKeepsNewerStoredProgressOverStaleSave() async throws {
        let collectionId = "collection"
        let newerProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )
        let staleProgress = progress(
            collectionId: collectionId,
            tokenId: "token-6",
            tokenIndex: 6,
            updatedAt: Date(timeIntervalSinceReferenceDate: 200),
            hasViewedToEnd: true
        )

        _ = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: newerProgress])
        )
        await progressStore.save(staleProgress)

        let storedProgress = await progressStore.progress(collectionId: collectionId)
        let savedProgress = try XCTUnwrap(storedProgress)
        XCTAssertEqual(savedProgress.tokenId, "token-2")
        XCTAssertEqual(savedProgress.updatedAt, newerProgress.updatedAt)
        XCTAssertTrue(savedProgress.hasViewedToEnd)
    }

    func testProgressSaveRejectsUnchangedStaleSave() async throws {
        let collectionId = "collection"
        let newerProgress = progress(
            collectionId: collectionId,
            tokenId: "token-4",
            tokenIndex: 4,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )
        _ = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: newerProgress])
        )

        let didSave = await progressStore.save(
            progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 200)
            )
        )

        XCTAssertFalse(didSave)
        let storedProgress = await progressStore.progress(collectionId: collectionId)
        XCTAssertEqual(storedProgress, newerProgress)
    }

    func testFreshProgressAdvancesPastFutureSyncedTimestamp() async throws {
        let collectionId = "collection"
        let futureTimestamp = PlayerSyncLogicalClock.next(
            for: .viewingProgress
        ).addingTimeInterval(3_600)
        let remoteProgress = progress(
            collectionId: collectionId,
            tokenId: "token-8",
            tokenIndex: 8,
            updatedAt: futureTimestamp,
            hasViewedToEnd: true
        )
        _ = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: remoteProgress])
        )

        let localProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        await progressStore.save(localProgress)

        let storedProgress = await progressStore.progress(collectionId: collectionId)
        let savedProgress = try XCTUnwrap(storedProgress)
        XCTAssertEqual(savedProgress.tokenId, localProgress.tokenId)
        XCTAssertGreaterThan(savedProgress.updatedAt, futureTimestamp)
        XCTAssertTrue(savedProgress.hasViewedToEnd)
    }

    func testFreshProgressRebasesImplausiblyFutureStoredTimestamp() async throws {
        let collectionId = "collection"
        let futureTimestamp = Date().addingTimeInterval(365 * 24 * 60 * 60)
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-8",
                tokenIndex: 8,
                updatedAt: futureTimestamp
            )
        ])
        _ = await progressStore.progress(collectionId: collectionId)

        let localProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let didSave = await progressStore.save(localProgress)

        let savedProgress = await progressStore.progress(collectionId: collectionId)
        let storedProgress = try XCTUnwrap(savedProgress)
        XCTAssertTrue(didSave)
        XCTAssertEqual(storedProgress.tokenId, localProgress.tokenId)
        XCTAssertLessThan(storedProgress.updatedAt, futureTimestamp)
        XCTAssertLessThan(abs(storedProgress.updatedAt.timeIntervalSinceNow), 5)
    }

    func testProgressMergeFiltersInvalidRemoteEntryAndKeepsValidRemoteEntry() async throws {
        let now = Date()
        let localCollectionId = "local"
        let remoteCollectionId = "remote"
        let localProgress = progress(
            collectionId: localCollectionId,
            tokenId: "local-token",
            tokenIndex: 2,
            updatedAt: now.addingTimeInterval(-100)
        )
        let invalidRemoteProgress = progress(
            collectionId: localCollectionId,
            tokenId: "invalid-remote-token",
            tokenIndex: 8,
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60)
        )
        let validRemoteProgress = progress(
            collectionId: remoteCollectionId,
            tokenId: "valid-remote-token",
            tokenIndex: 4,
            updatedAt: now.addingTimeInterval(-50)
        )
        writeProgress([localCollectionId: localProgress])

        let remoteData = try encodedProgress([
            localCollectionId: invalidRemoteProgress,
            remoteCollectionId: validRemoteProgress,
        ])
        let result = await progressStore.mergeSyncedProgressData(remoteData)
        let repeated = await progressStore.mergeSyncedProgressData(remoteData)

        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: true))
        XCTAssertTrue(result.didChangeLocalValue)
        XCTAssertFalse(repeated.didChangeLocalValue)
        XCTAssertTrue(result.shouldMirrorLocalValue)
        let storedLocalProgress = await progressStore.progress(
            collectionId: localCollectionId
        )
        let storedRemoteProgress = await progressStore.progress(
            collectionId: remoteCollectionId
        )
        XCTAssertEqual(storedLocalProgress, localProgress)
        XCTAssertEqual(storedRemoteProgress, validRemoteProgress)
        let encodedSyncedProgress = await progressStore.syncedProgressData()
        let syncedData = try XCTUnwrap(encodedSyncedProgress)
        let syncedProgress = try JSONDecoder().decode(
            [String: PlayerViewingProgress].self,
            from: syncedData
        )
        XCTAssertEqual(syncedProgress[localCollectionId], invalidRemoteProgress)
        XCTAssertEqual(syncedProgress[remoteCollectionId], validRemoteProgress)
    }

    func testInvalidOnlyRemoteProgressIsQuarantined() async throws {
        let invalidRemoteProgress = progress(
            collectionId: "collection",
            tokenId: "token",
            tokenIndex: 8,
            updatedAt: Date().addingTimeInterval(365 * 24 * 60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }

        let result = await progressStore.mergeSyncedProgressData(
            try encodedProgress(["collection": invalidRemoteProgress])
        )
        let syncedData = await progressStore.syncedProgressData()
        let data = try XCTUnwrap(syncedData)
        let syncedProgress = try JSONDecoder().decode(
            [String: PlayerViewingProgress].self,
            from: data
        )

        XCTAssertEqual(result, .ignored)
        XCTAssertFalse(result.shouldMirrorLocalValue)
        XCTAssertEqual(syncedProgress["collection"], invalidRemoteProgress)

        _ = await progressStore.mergeSyncedProgressData(try encodedProgress([:]))
        let releasedProgressData = await progressStore.syncedProgressData()
        XCTAssertNil(releasedProgressData)

        _ = await progressStore.mergeSyncedProgressData(
            try encodedProgress(["collection": invalidRemoteProgress])
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(
            invalidRemoteProgress.updatedAt
        )
        let agedResult = await progressStore.mergeSyncedProgressData(
            try encodedProgress(["collection": invalidRemoteProgress])
        )
        let agedProgress = await progressStore.progress(collectionId: "collection")
        XCTAssertEqual(agedResult, .localChanged)
        XCTAssertEqual(agedProgress, invalidRemoteProgress)
    }

    func testRepeatedRejectionRestoresQuarantineClearedByAnotherStore() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let local = progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: now)
        writeProgress(["A": local])
        writeContinueViewing(PlayerContinueViewingState(entries: [.init(collectionId: "A", updatedAt: now)]))
        let future = now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew + 3_600)
        let position = try encodedProgress([
            "A": progress(collectionId: "A", tokenId: "5", tokenIndex: 5, updatedAt: future)
        ])
        let removal = try JSONEncoder().encode(PlayerContinueViewingState(entries: [
            .init(collectionId: "A", updatedAt: future, isRemoved: true)
        ]))
        func mergeRemoteRecords(into store: PlayerViewingProgressStore) async {
            _ = await store.mergeSyncedProgressData(position)
            _ = await store.mergeSyncedContinueViewingStateData(removal)
        }

        await mergeRemoteRecords(into: progressStore)
        let other = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        _ = await other.mergeSyncedProgressData(nil)
        _ = await other.mergeSyncedContinueViewingStateData(nil)
        await mergeRemoteRecords(into: progressStore)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        let reopened = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
        await mergeRemoteRecords(into: reopened)
        let snapshot = await reopened.progressSnapshot()
        XCTAssertEqual(snapshot.progress(collectionId: "A"), local)
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [local])
    }

    func testQuarantinedProgressPreservesValidSiblingSync() async throws {
        let sourceSuiteName = "PlayerSyncMergeSource-\(UUID().uuidString)"
        let sourceStore = PlayerViewingProgressStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: sourceSuiteName))
        )
        let actualNow = Date()
        let fastNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let rejectedProgress = progress(
            collectionId: "rejected",
            tokenId: "rejected-token",
            tokenIndex: 8,
            updatedAt: fastNow
        )
        let validProgress = progress(
            collectionId: "valid",
            tokenId: "valid-token",
            tokenIndex: 4,
            updatedAt: actualNow
        )
        defer {
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil)
            UserDefaults(suiteName: sourceSuiteName)?
                .removePersistentDomain(forName: sourceSuiteName)
        }

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(fastNow)
        _ = await sourceStore.save(rejectedProgress)
        let encodedInitialSource = await sourceStore.syncedProgressData()
        let initialSourceData = try XCTUnwrap(encodedInitialSource)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        _ = await progressStore.save(validProgress)
        let destinationResult = await progressStore.mergeSyncedProgressData(
            initialSourceData
        )
        let encodedDestination = await progressStore.syncedProgressData()
        let destinationData = try XCTUnwrap(encodedDestination)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(fastNow)
        let sourceResult = await sourceStore.mergeSyncedProgressData(destinationData)
        let encodedSource = await sourceStore.syncedProgressData()
        let sourceData = try XCTUnwrap(encodedSource)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        let repeatedDestinationResult = await progressStore.mergeSyncedProgressData(
            sourceData
        )
        let encodedRepeatedDestination = await progressStore.syncedProgressData()
        let repeatedDestinationData = try XCTUnwrap(encodedRepeatedDestination)

        XCTAssertEqual(destinationResult, .remoteWasStale)
        XCTAssertTrue(destinationResult.shouldMirrorLocalValue)
        XCTAssertEqual(sourceResult, .localChanged)
        XCTAssertEqual(repeatedDestinationResult, .ignored)
        XCTAssertEqual(
            try JSONDecoder().decode([String: PlayerViewingProgress].self, from: sourceData),
            try JSONDecoder().decode(
                [String: PlayerViewingProgress].self,
                from: repeatedDestinationData
            )
        )
    }

    func testQuarantinedProgressKeepsSameKeyUpdatePending() async throws {
        let now = Date()
        let localProgress = progress(
            collectionId: "collection",
            tokenId: "local-token",
            tokenIndex: 2,
            updatedAt: now
        )
        let rejectedProgress = progress(
            collectionId: "collection",
            tokenId: "remote-token",
            tokenIndex: 8,
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        _ = await progressStore.save(localProgress)

        let result = await progressStore.mergeSyncedProgressData(
            try encodedProgress(["collection": rejectedProgress])
        )
        let restartedStore = PlayerViewingProgressStore(
            userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(rejectedProgress.updatedAt)
        let repeatedResult = await restartedStore.mergeSyncedProgressData(
            try encodedProgress(["collection": rejectedProgress])
        )
        let storedProgress = await restartedStore.progress(collectionId: "collection")
        let encodedProgress = await restartedStore.syncedProgressData()
        let data = try XCTUnwrap(encodedProgress)
        let outboundProgress = try JSONDecoder().decode(
            [String: PlayerViewingProgress].self,
            from: data
        )

        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: false))
        XCTAssertTrue(result.shouldMirrorLocalValue)
        XCTAssertEqual(repeatedResult, result)
        XCTAssertEqual(storedProgress, localProgress)
        XCTAssertEqual(outboundProgress["collection"], rejectedProgress)
    }

    func testValidRemoteProgressBeatsImplausiblyFutureLocalProgress() async throws {
        let now = Date()
        let collectionId = "collection"
        let invalidLocalProgress = progress(
            collectionId: collectionId,
            tokenId: "local-token",
            tokenIndex: 2,
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60)
        )
        let validRemoteProgress = progress(
            collectionId: collectionId,
            tokenId: "remote-token",
            tokenIndex: 6,
            updatedAt: now.addingTimeInterval(60 * 60)
        )
        writeProgress([collectionId: invalidLocalProgress])

        let result = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: validRemoteProgress])
        )

        XCTAssertEqual(result, .localChanged)
        let storedProgress = await progressStore.progress(collectionId: collectionId)
        XCTAssertEqual(storedProgress, validRemoteProgress)
    }

    func testCachedProgressCanUpdateAfterClockCorrection() async throws {
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let collectionId = "collection"
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "cached-token",
                tokenIndex: 8,
                updatedAt: incorrectNow
            )
        ])
        _ = await progressStore.progress(collectionId: collectionId)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        let updatedProgress = progress(
            collectionId: collectionId,
            tokenId: "updated-token",
            tokenIndex: 2,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let didSave = await progressStore.save(updatedProgress)

        XCTAssertTrue(didSave)
        let storedProgress = await progressStore.progress(collectionId: collectionId)
        XCTAssertEqual(storedProgress?.tokenId, updatedProgress.tokenId)
    }

    func testSavedProgressIsRevalidatedWhenClockCrossesSkewLimit() async {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let saved = progress(
            collectionId: "collection",
            tokenId: "token",
            tokenIndex: 2,
            updatedAt: now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew)
        )
        await progressStore.save(saved)
        let atLimit = await progressStore.progress(collectionId: saved.collectionId)
        XCTAssertEqual(atLimit, saved)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(-1))
        let corrected = await progressStore.progress(collectionId: saved.collectionId)
        XCTAssertEqual(corrected?.updatedAt, PlayerSyncTimestampPolicy.invalidLocalTimestamp)
    }

    func testDelayedProgressEventNormalizesAfterClockCorrection() async throws {
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let collectionId = "collection"
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)
        let delayedProgress = progress(
            collectionId: collectionId,
            tokenId: "token",
            tokenIndex: 2,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        let didSave = await progressStore.save(delayedProgress)

        let storedProgress = await progressStore.progress(collectionId: collectionId)
        XCTAssertTrue(didSave)
        let updatedAt = try XCTUnwrap(storedProgress?.updatedAt)
        XCTAssertGreaterThanOrEqual(updatedAt, actualNow)
        XCTAssertLessThan(updatedAt, actualNow.addingTimeInterval(1))
    }

    func testDelayedProgressEventAdvancesPastPlausibleFutureState() async throws {
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let collectionId = "collection"
        let existingProgress = progress(
            collectionId: collectionId,
            tokenId: "existing-token",
            tokenIndex: 2,
            updatedAt: actualNow.addingTimeInterval(60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)
        let delayedProgress = progress(
            collectionId: collectionId,
            tokenId: "delayed-token",
            tokenIndex: 4,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        writeProgress([collectionId: existingProgress])

        let didSave = await progressStore.save(delayedProgress)

        let savedProgress = await progressStore.progress(collectionId: collectionId)
        let storedProgress = try XCTUnwrap(savedProgress)
        XCTAssertTrue(didSave)
        XCTAssertEqual(storedProgress.tokenId, delayedProgress.tokenId)
        XCTAssertGreaterThan(storedProgress.updatedAt, existingProgress.updatedAt)
    }

    func testBookmarkMergeKeepsNewerLocalDeleteOverStaleRemoteActiveBookmark() async throws {
        let collectionId = "collection"
        let tokenId = "token"
        let localDeletedBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 200),
            isDeleted: true
        )
        let remoteActiveBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 150)
        )

        writeBookmarks([collectionId: [tokenId: localDeletedBookmark]])

        let result = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks([collectionId: [tokenId: remoteActiveBookmark]])
        )

        XCTAssertEqual(result, .remoteWasStale)
        let isBookmarked = await bookmarksStore.isBookmarked(collectionId: collectionId, tokenId: tokenId)
        XCTAssertFalse(isBookmarked)
    }

    func testBookmarkMergeUsesActiveRecordWhenTimestampsMatch() async throws {
        let collectionId = "collection"
        let tokenId = "token"
        let updatedAt = Date(timeIntervalSinceReferenceDate: 200)
        let localDeletedBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: updatedAt,
            isDeleted: true
        )
        let remoteActiveBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: updatedAt
        )
        writeBookmarks([collectionId: [tokenId: localDeletedBookmark]])

        _ = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks([collectionId: [tokenId: remoteActiveBookmark]])
        )

        let isBookmarked = await bookmarksStore.isBookmarked(
            collectionId: collectionId,
            tokenId: tokenId
        )
        XCTAssertTrue(isBookmarked)
    }

    func testBookmarkMergeRestoresNewerRemoteActiveBookmarkAfterLocalDelete() async throws {
        let collectionId = "collection"
        let tokenId = "token"
        let localDeletedBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 200),
            isDeleted: true
        )
        let remoteActiveBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )

        writeBookmarks([collectionId: [tokenId: localDeletedBookmark]])

        let result = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks([collectionId: [tokenId: remoteActiveBookmark]])
        )

        XCTAssertEqual(result, .localChanged)
        let isBookmarked = await bookmarksStore.isBookmarked(collectionId: collectionId, tokenId: tokenId)
        XCTAssertTrue(isBookmarked)
    }

    func testBookmarkPresentationClearsPreviousTokenWhileNextTokenLoads() throws {
        let firstTarget = PlayerBookmarkPresentationState.Target(
            collectionId: "collection",
            tokenId: "first"
        )
        let secondTarget = PlayerBookmarkPresentationState.Target(
            collectionId: "collection",
            tokenId: "second"
        )
        var state = PlayerBookmarkPresentationState()
        let firstRequest = try XCTUnwrap(
            state.applySnapshot(
                target: firstTarget,
                storedState: PlayerStoredBookmarkState(
                    isBookmarked: true,
                    isTogglePending: false,
                    isReady: true
                )
            )
        )

        state.applySnapshot(
            target: secondTarget,
            storedState: PlayerStoredBookmarkState(
                isBookmarked: false,
                isTogglePending: false,
                isReady: false
            )
        )

        XCTAssertFalse(state.isBookmarked)
        XCTAssertFalse(state.isReady)
        XCTAssertFalse(state.canToggle)
        XCTAssertFalse(
            state.applyLoadedState(
                isBookmarked: true,
                for: firstRequest
            )
        )
        XCTAssertEqual(state.target, secondTarget)
        XCTAssertFalse(state.isBookmarked)
    }

    func testBookmarkPresentationRejectsDuplicateToggleUntilCompletion() throws {
        let target = PlayerBookmarkPresentationState.Target(
            collectionId: "collection",
            tokenId: "token"
        )
        var state = PlayerBookmarkPresentationState()
        state.applySnapshot(
            target: target,
            storedState: PlayerStoredBookmarkState(
                isBookmarked: false,
                isTogglePending: false,
                isReady: true
            )
        )

        let request = try XCTUnwrap(state.beginUpdate(isBookmarked: true))
        XCTAssertEqual(request.target, target)
        XCTAssertTrue(request.isBookmarked)
        XCTAssertTrue(state.isTogglePending)
        XCTAssertFalse(state.canToggle)
        XCTAssertNil(state.beginUpdate(isBookmarked: true))
        state.applySnapshot(
            target: target,
            storedState: PlayerStoredBookmarkState(
                isBookmarked: true,
                isTogglePending: false,
                isReady: true
            )
        )
        XCTAssertTrue(state.isBookmarked)
        XCTAssertFalse(state.isTogglePending)
        XCTAssertTrue(state.canToggle)
    }

    func testOversizedBookmarkIDsAreRejectedBeforeTheyCanBlockSync() async throws {
        let half = String(repeating: "x", count: 256 * 1024)
        let escaped = String(repeating: "\u{1}", count: 100_000)
        for (collection, token) in [("collection", half + half), (half, half), ("collection", escaped)] {
            let admitted = await PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: collection, tokenId: token, isBookmarked: true
            )
            XCTAssertFalse(admitted)
            let added = await bookmarksStore.toggleBookmark(collectionId: collection, tokenId: token)
            XCTAssertFalse(added)
        }

        let valid = await bookmarksStore.toggleBookmark(collectionId: "collection", tokenId: "valid")
        XCTAssertTrue(valid)
        let payload = try await bookmarksStore.cloudBookmarksData(ifDifferentFrom: nil)
        let records = try JSONDecoder().decode(BookmarkPartitions.Records.self, from: XCTUnwrap(payload))
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records["collection"]?.count, 1)
        XCTAssertEqual(records["collection"]?["valid"]?.isDeleted, false)
    }

    func testBookmarkToggleAdmissionRejectsConcurrentDuplicate() async {
        await PlayerBookmarksStore.shared.resetForTesting()
        let target = PlayerBookmarkPresentationState.Target(
            collectionId: "collection",
            tokenId: "token"
        )

        let admission = await MainActor.run {
            let first = PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: target.collectionId,
                tokenId: target.tokenId,
                isBookmarked: true
            )
            let pendingState = PlayerBookmarksStore.storedBookmarkState(
                collectionId: target.collectionId,
                tokenId: target.tokenId
            )
            let second = PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: target.collectionId,
                tokenId: target.tokenId,
                isBookmarked: true
            )
            return (first, second, pendingState)
        }

        XCTAssertTrue(admission.0)
        XCTAssertFalse(admission.1)
        XCTAssertTrue(admission.2.isTogglePending)
        var secondPresentation = PlayerBookmarkPresentationState()
        secondPresentation.applySnapshot(
            target: target,
            storedState: admission.2
        )
        XCTAssertFalse(secondPresentation.canToggle)

        await PlayerPersistenceUpdates.flush()
        let finalState = PlayerBookmarksStore.storedBookmarkState(
            collectionId: target.collectionId,
            tokenId: target.tokenId
        )
        XCTAssertTrue(finalState.isBookmarked)
        XCTAssertFalse(finalState.isTogglePending)
        await PlayerBookmarksStore.shared.resetForTesting()
    }

    @MainActor
    func testBookmarkSaveDoesNotWaitForPendingViewingWrites() async {
        await PlayerPersistenceUpdates.flush()
        await PlayerBookmarksStore.shared.resetForTesting()
        let gate = PlayerSyncTestGate()
        PlayerPersistenceUpdates.viewing.enqueue { await gate.wait() }
        let saved = expectation(description: "Bookmark saved while the viewing queue is blocked")
        let admitted = PlayerBookmarksStore.enqueueBookmarkUpdate(
            collectionId: "collection", tokenId: "token", isBookmarked: true
        ) { isBookmarked in
            XCTAssertTrue(isBookmarked)
            saved.fulfill()
        }
        XCTAssertTrue(admitted)
        await fulfillment(of: [saved], timeout: 2)
        await gate.open()
        await PlayerPersistenceUpdates.flush()
        await PlayerBookmarksStore.shared.resetForTesting()
    }

    func testQueuedBookmarkTogglePreservesIntentAcrossInterveningMerge() async throws {
        await PlayerPersistenceUpdates.flush()
        await PlayerBookmarksStore.shared.resetForTesting()
        let gate = PlayerSyncTestGate()
        let completion = await MainActor.run { BookmarkToggleCompletionRecorder() }
        let collectionId = "collection"
        let tokenId = "token"

        let admitted = await MainActor.run {
            PlayerPersistenceUpdates.bookmarks.enqueue {
                await gate.wait()
            }
            return PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: collectionId,
                tokenId: tokenId,
                isBookmarked: true
            ) { isBookmarked in
                completion.value = isBookmarked
            }
        }
        XCTAssertTrue(admitted)

        let remoteBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        _ = await PlayerBookmarksStore.shared.mergeSyncedBookmarksData(
            try encodedBookmarks([collectionId: [tokenId: remoteBookmark]])
        )

        await gate.open()
        await PlayerPersistenceUpdates.flush()

        let isBookmarked = await PlayerBookmarksStore.shared.isBookmarked(
            collectionId: collectionId,
            tokenId: tokenId
        )
        let completedState = await MainActor.run { completion.value }
        XCTAssertTrue(isBookmarked)
        XCTAssertEqual(completedState, true)
        await PlayerBookmarksStore.shared.resetForTesting()
    }

    func testBookmarkUpdateUsesPresentedIntentAfterInterveningMerge() async throws {
        await PlayerPersistenceUpdates.flush()
        await PlayerBookmarksStore.shared.resetForTesting()
        let collectionId = "collection"
        let tokenId = "token"
        let target = PlayerBookmarkPresentationState.Target(
            collectionId: collectionId,
            tokenId: tokenId
        )
        var presentationState = PlayerBookmarkPresentationState()
        presentationState.applySnapshot(
            target: target,
            storedState: PlayerStoredBookmarkState(
                isBookmarked: false,
                isTogglePending: false,
                isReady: true
            )
        )
        _ = await PlayerBookmarksStore.shared.mergeSyncedBookmarksData(
            try encodedBookmarks([
                collectionId: [
                    tokenId: PlayerBookmark(
                        bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100)
                    ),
                ],
            ])
        )

        let request = try XCTUnwrap(presentationState.beginUpdate(isBookmarked: !presentationState.isBookmarked))
        let admitted = await MainActor.run {
            PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: request.target.collectionId,
                tokenId: request.target.tokenId,
                isBookmarked: request.isBookmarked
            )
        }
        await PlayerPersistenceUpdates.flush()
        let isBookmarked = await PlayerBookmarksStore.shared.isBookmarked(
            collectionId: collectionId,
            tokenId: tokenId
        )

        XCTAssertTrue(admitted)
        XCTAssertTrue(request.isBookmarked)
        XCTAssertTrue(isBookmarked)
        await PlayerBookmarksStore.shared.resetForTesting()
    }

    func testBookmarkToggleAdvancesPastFutureStoredTimestamp() async throws {
        await PlayerPersistenceUpdates.flush()
        await PlayerBookmarksStore.shared.resetForTesting()
        let collectionId = "collection"
        let tokenId = "token"
        let futureDate = PlayerSyncLogicalClock.next(for: .bookmarks).addingTimeInterval(3_600)
        let futureBookmark = PlayerBookmark(
            bookmarkedAt: futureDate,
            updatedAt: futureDate
        )
        _ = await PlayerBookmarksStore.shared.mergeSyncedBookmarksData(
            try encodedBookmarks([collectionId: [tokenId: futureBookmark]])
        )

        let admitted = await MainActor.run {
            PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: collectionId,
                tokenId: tokenId,
                isBookmarked: false
            )
        }
        XCTAssertTrue(admitted)
        await PlayerPersistenceUpdates.flush()

        let isBookmarked = await PlayerBookmarksStore.shared.isBookmarked(
            collectionId: collectionId,
            tokenId: tokenId
        )
        let syncedData = await PlayerBookmarksStore.shared.syncedBookmarksData()
        let data = try XCTUnwrap(syncedData)
        let bookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: data
        )
        XCTAssertFalse(isBookmarked)
        XCTAssertGreaterThan(
            try XCTUnwrap(bookmarks[collectionId]?[tokenId]?.updatedAt),
            futureDate
        )
        await PlayerBookmarksStore.shared.resetForTesting()
    }

    func testBookmarkToggleRebasesImplausiblyFutureStoredTimestamp() async throws {
        let collectionId = "collection"
        let tokenId = "token"
        let futureTimestamp = Date().addingTimeInterval(365 * 24 * 60 * 60)
        writeBookmarks([
            collectionId: [
                tokenId: PlayerBookmark(
                    bookmarkedAt: futureTimestamp,
                    updatedAt: futureTimestamp
                )
            ]
        ])
        let initialIsBookmarked = await bookmarksStore.isBookmarked(
            collectionId: collectionId,
            tokenId: tokenId
        )
        XCTAssertTrue(initialIsBookmarked)

        let isBookmarked = await bookmarksStore.toggleBookmark(
            collectionId: collectionId,
            tokenId: tokenId
        )
        let encodedBookmarks = await bookmarksStore.syncedBookmarksData()
        let syncedData = try XCTUnwrap(encodedBookmarks)
        let bookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: syncedData
        )
        let updatedBookmark = try XCTUnwrap(bookmarks[collectionId]?[tokenId])
        XCTAssertFalse(isBookmarked)
        XCTAssertTrue(updatedBookmark.isDeleted)
        XCTAssertLessThan(updatedBookmark.updatedAt, futureTimestamp)
        XCTAssertLessThan(abs(updatedBookmark.updatedAt.timeIntervalSinceNow), 5)
    }

    func testBookmarkMergeFiltersInvalidRemoteRecordAndKeepsValidRemoteRecord() async throws {
        let now = Date()
        let localCollectionId = "local"
        let remoteCollectionId = "remote"
        let localTokenId = "local-token"
        let remoteTokenId = "remote-token"
        let localBookmark = PlayerBookmark(
            bookmarkedAt: now.addingTimeInterval(-100)
        )
        let invalidRemoteBookmark = PlayerBookmark(
            bookmarkedAt: now.addingTimeInterval(365 * 24 * 60 * 60),
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60),
            isDeleted: true
        )
        let validRemoteBookmark = PlayerBookmark(
            bookmarkedAt: now.addingTimeInterval(-50)
        )
        writeBookmarks([
            localCollectionId: [localTokenId: localBookmark],
        ])

        let remoteData = try encodedBookmarks([
            localCollectionId: [localTokenId: invalidRemoteBookmark],
            remoteCollectionId: [remoteTokenId: validRemoteBookmark],
        ])
        let result = await bookmarksStore.mergeSyncedBookmarksData(remoteData)
        let repeated = await bookmarksStore.mergeSyncedBookmarksData(remoteData)

        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: true))
        XCTAssertTrue(result.didChangeLocalValue)
        XCTAssertFalse(repeated.didChangeLocalValue)
        XCTAssertTrue(result.shouldMirrorLocalValue)
        let isLocalBookmarked = await bookmarksStore.isBookmarked(
            collectionId: localCollectionId,
            tokenId: localTokenId
        )
        let isRemoteBookmarked = await bookmarksStore.isBookmarked(
            collectionId: remoteCollectionId,
            tokenId: remoteTokenId
        )
        XCTAssertTrue(isLocalBookmarked)
        XCTAssertTrue(isRemoteBookmarked)
        let encodedSyncedBookmarks = await bookmarksStore.syncedBookmarksData()
        let syncedData = try XCTUnwrap(encodedSyncedBookmarks)
        let syncedBookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: syncedData
        )
        XCTAssertEqual(
            syncedBookmarks[localCollectionId]?[localTokenId],
            invalidRemoteBookmark
        )
        XCTAssertEqual(
            syncedBookmarks[remoteCollectionId]?[remoteTokenId],
            validRemoteBookmark
        )
    }

    func testInvalidOnlyRemoteBookmarksAreQuarantined() async throws {
        let futureTimestamp = Date().addingTimeInterval(365 * 24 * 60 * 60)
        let invalidRemoteBookmark = PlayerBookmark(
            bookmarkedAt: futureTimestamp,
            updatedAt: futureTimestamp
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }

        let result = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks(["collection": ["token": invalidRemoteBookmark]])
        )
        let syncedData = await bookmarksStore.syncedBookmarksData()
        let data = try XCTUnwrap(syncedData)
        let syncedBookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: data
        )

        XCTAssertEqual(result, .ignored)
        XCTAssertFalse(result.shouldMirrorLocalValue)
        XCTAssertEqual(
            syncedBookmarks["collection"]?["token"],
            invalidRemoteBookmark
        )

        _ = await bookmarksStore.mergeSyncedBookmarksData(try encodedBookmarks([:]))
        let releasedBookmarkData = await bookmarksStore.syncedBookmarksData()
        XCTAssertNil(releasedBookmarkData)

        _ = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks(["collection": ["token": invalidRemoteBookmark]])
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(futureTimestamp)
        let agedResult = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks(["collection": ["token": invalidRemoteBookmark]])
        )
        let agedIsBookmarked = await bookmarksStore.isBookmarked(
            collectionId: "collection",
            tokenId: "token"
        )
        XCTAssertEqual(agedResult, .localChanged)
        XCTAssertTrue(agedIsBookmarked)
    }

    func testQuarantinedBookmarkKeepsSameKeyTogglePending() async throws {
        let futureTimestamp = Date().addingTimeInterval(365 * 24 * 60 * 60)
        let rejectedBookmark = PlayerBookmark(
            bookmarkedAt: futureTimestamp,
            updatedAt: futureTimestamp
        )
        let remoteData = try encodedBookmarks([
            "collection": ["token": rejectedBookmark],
        ])
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        _ = await bookmarksStore.mergeSyncedBookmarksData(remoteData)
        let isBookmarked = await bookmarksStore.toggleBookmark(
            collectionId: "collection",
            tokenId: "token"
        )

        let result = await bookmarksStore.mergeSyncedBookmarksData(remoteData)
        let restartedStore = PlayerBookmarksStore(
            userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(futureTimestamp)
        let repeatedResult = await restartedStore.mergeSyncedBookmarksData(remoteData)
        let encodedBookmarks = await restartedStore.syncedBookmarksData()
        let data = try XCTUnwrap(encodedBookmarks)
        let outboundBookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: data
        )

        XCTAssertTrue(isBookmarked)
        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: false))
        XCTAssertTrue(result.shouldMirrorLocalValue)
        XCTAssertEqual(repeatedResult, result)
        XCTAssertEqual(outboundBookmarks["collection"]?["token"], rejectedBookmark)
    }

    func testBookmarkMergeAcceptsDeletionWithInvalidBookmarkedAt() async throws {
        let now = Date()
        let collectionId = "collection"
        let tokenId = "token"
        let remoteUpdatedAt = now.addingTimeInterval(-10)
        writeBookmarks([
            collectionId: [
                tokenId: PlayerBookmark(
                    bookmarkedAt: now.addingTimeInterval(-100),
                    updatedAt: now.addingTimeInterval(-50)
                ),
            ],
        ])

        let result = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks([
                collectionId: [
                    tokenId: PlayerBookmark(
                        bookmarkedAt: now.addingTimeInterval(365 * 24 * 60 * 60),
                        updatedAt: remoteUpdatedAt,
                        isDeleted: true
                    ),
                ],
            ])
        )

        let syncedData = await bookmarksStore.syncedBookmarksData()
        let data = try XCTUnwrap(syncedData)
        let bookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: data
        )
        let bookmark = try XCTUnwrap(bookmarks[collectionId]?[tokenId])
        XCTAssertEqual(result, .localChanged)
        XCTAssertTrue(result.shouldMirrorLocalValue)
        XCTAssertTrue(bookmark.isDeleted)
        XCTAssertEqual(bookmark.updatedAt, remoteUpdatedAt)
        XCTAssertEqual(
            bookmark.bookmarkedAt,
            PlayerSyncTimestampPolicy.invalidLocalTimestamp
        )
    }

    func testBookmarkMergeAcceptsActiveRecordWithInvalidBookmarkedAt() async throws {
        let now = Date()
        let remoteUpdatedAt = now.addingTimeInterval(-10)
        let result = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks([
                "collection": [
                    "token": PlayerBookmark(
                        bookmarkedAt: now.addingTimeInterval(365 * 24 * 60 * 60),
                        updatedAt: remoteUpdatedAt
                    ),
                ],
            ])
        )

        let encodedBookmarks = await bookmarksStore.syncedBookmarksData()
        let data = try XCTUnwrap(encodedBookmarks)
        let bookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: data
        )
        let bookmark = try XCTUnwrap(bookmarks["collection"]?["token"])
        XCTAssertEqual(result, .localChanged)
        XCTAssertFalse(bookmark.isDeleted)
        XCTAssertEqual(bookmark.updatedAt, remoteUpdatedAt)
        XCTAssertEqual(
            bookmark.bookmarkedAt,
            PlayerSyncTimestampPolicy.invalidLocalTimestamp
        )
    }

    func testBookmarkLogicalClockIgnoresHistoricalBookmarkDate() async throws {
        let now = Date()
        let futureBookmarkedAt = now.addingTimeInterval(60 * 60)
        _ = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks([
                "collection": [
                    "token": PlayerBookmark(
                        bookmarkedAt: futureBookmarkedAt,
                        updatedAt: now.addingTimeInterval(-60)
                    ),
                ],
            ])
        )

        let nextTimestamp = PlayerSyncLogicalClock.next(for: .bookmarks)

        XCTAssertLessThan(nextTimestamp, futureBookmarkedAt)
    }

    func testCachedBookmarkCanToggleAfterClockCorrection() async throws {
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let collectionId = "collection"
        let tokenId = "token"
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)
        writeBookmarks([
            collectionId: [
                tokenId: PlayerBookmark(
                    bookmarkedAt: incorrectNow,
                    updatedAt: incorrectNow
                ),
            ],
        ])
        let initialIsBookmarked = await bookmarksStore.isBookmarked(
            collectionId: collectionId,
            tokenId: tokenId
        )
        XCTAssertTrue(initialIsBookmarked)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        let isBookmarked = await bookmarksStore.toggleBookmark(
            collectionId: collectionId,
            tokenId: tokenId
        )

        XCTAssertFalse(isBookmarked)
    }

    func testCachedBookmarkRevalidatesCreationDateIndependentlyOfUpdateDate() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let bookmark = PlayerBookmark(
            bookmarkedAt: now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew),
            updatedAt: now
        )
        _ = await bookmarksStore.mergeSyncedBookmarksData(
            try encodedBookmarks(["collection": ["token": bookmark]])
        )

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(-1))
        let syncedData = await bookmarksStore.syncedBookmarksData()
        let records = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: XCTUnwrap(syncedData)
        )
        let corrected = try XCTUnwrap(records["collection"]?["token"])
        XCTAssertEqual(corrected.bookmarkedAt, PlayerSyncTimestampPolicy.invalidLocalTimestamp)
        XCTAssertEqual(corrected.updatedAt, now)
    }

    func testQueuedBookmarkEventNormalizesAfterClockCorrection() async throws {
        await PlayerPersistenceUpdates.flush()
        await PlayerBookmarksStore.shared.resetForTesting()
        let gate = PlayerSyncTestGate()
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)

        let admitted = await MainActor.run {
            PlayerPersistenceUpdates.bookmarks.enqueue {
                await gate.wait()
            }
            return PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: "collection",
                tokenId: "token",
                isBookmarked: true
            )
        }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        await gate.open()
        await PlayerPersistenceUpdates.flush()

        let syncedData = await PlayerBookmarksStore.shared.syncedBookmarksData()
        let data = try XCTUnwrap(syncedData)
        let bookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: data
        )
        let bookmark = try XCTUnwrap(bookmarks["collection"]?["token"])
        XCTAssertTrue(admitted)
        XCTAssertEqual(bookmark.bookmarkedAt, bookmark.updatedAt)
        XCTAssertGreaterThanOrEqual(bookmark.updatedAt, actualNow)
        XCTAssertLessThan(bookmark.updatedAt, actualNow.addingTimeInterval(1))
        await PlayerBookmarksStore.shared.resetForTesting()
    }

    func testQueuedBookmarkEventAdvancesPastPlausibleFutureState() async throws {
        await PlayerPersistenceUpdates.flush()
        await PlayerBookmarksStore.shared.resetForTesting()
        let gate = PlayerSyncTestGate()
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let existingBookmark = PlayerBookmark(
            bookmarkedAt: actualNow.addingTimeInterval(-100),
            updatedAt: actualNow.addingTimeInterval(60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        _ = await PlayerBookmarksStore.shared.mergeSyncedBookmarksData(
            try encodedBookmarks(["collection": ["token": existingBookmark]])
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)

        let admitted = await MainActor.run {
            PlayerPersistenceUpdates.bookmarks.enqueue {
                await gate.wait()
            }
            return PlayerBookmarksStore.enqueueBookmarkUpdate(
                collectionId: "collection",
                tokenId: "token",
                isBookmarked: false
            )
        }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        await gate.open()
        await PlayerPersistenceUpdates.flush()

        let syncedData = await PlayerBookmarksStore.shared.syncedBookmarksData()
        let data = try XCTUnwrap(syncedData)
        let bookmarks = try JSONDecoder().decode(
            [String: [String: PlayerBookmark]].self,
            from: data
        )
        let bookmark = try XCTUnwrap(bookmarks["collection"]?["token"])
        XCTAssertTrue(admitted)
        XCTAssertTrue(bookmark.isDeleted)
        XCTAssertEqual(bookmark.bookmarkedAt, existingBookmark.bookmarkedAt)
        XCTAssertGreaterThan(bookmark.updatedAt, existingBookmark.updatedAt)
        await PlayerBookmarksStore.shared.resetForTesting()
    }

    func testDeletedBookmarkIsEncodedForSync() async throws {
        let collectionId = "collection"
        let tokenId = "token"
        let deletedBookmark = PlayerBookmark(
            bookmarkedAt: Date(timeIntervalSinceReferenceDate: 100),
            updatedAt: Date(timeIntervalSinceReferenceDate: 200),
            isDeleted: true
        )
        writeBookmarks([collectionId: [tokenId: deletedBookmark]])

        let syncedData = await bookmarksStore.syncedBookmarksData()
        let data = try XCTUnwrap(syncedData)
        let bookmarks = try JSONDecoder().decode([String: [String: PlayerBookmark]].self, from: data)
        XCTAssertEqual(bookmarks[collectionId]?[tokenId], deletedBookmark)
    }

    func testCurrentCompactRecordsDecodeMissingOptionalFields() async throws {
        let bookmarkData = Data(#"{"bookmarkedAt":100}"#.utf8)
        let bookmark = try JSONDecoder().decode(PlayerBookmark.self, from: bookmarkData)
        XCTAssertEqual(bookmark.updatedAt, bookmark.bookmarkedAt)
        XCTAssertFalse(bookmark.isDeleted)

        let stateData = Data(
            #"{"entries":[{"collectionId":"collection","updatedAt":200}]}"#.utf8
        )
        let state = try JSONDecoder().decode(PlayerContinueViewingState.self, from: stateData)
        XCTAssertEqual(state.entries.map(\.collectionId), ["collection"])
        XCTAssertFalse(try XCTUnwrap(state.entries.first).isRemoved)
        XCTAssertEqual(state.updatedAt, Date(timeIntervalSinceReferenceDate: 200))
        let encodedState = try JSONEncoder().encode(state)
        let stateObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedState) as? [String: Any]
        )
        XCTAssertNil(stateObject["collectionId"])

        let progressData = Data(
            #"{"collectionId":"collection","collectionName":"Collection","tokenId":"token","tokenIndex":2,"tokenCount":10,"updatedAt":300}"#.utf8
        )
        let decodedProgress = try JSONDecoder().decode(PlayerViewingProgress.self, from: progressData)
        XCTAssertFalse(decodedProgress.hasViewedToEnd)
    }

    func testLegacyBookmarkRootPayloadIsIgnored() async throws {
        let legacyData = Data(
            #"{"collection":{"tokenId":"token","bookmarkedAt":100}}"#.utf8
        )

        let result = await bookmarksStore.mergeSyncedBookmarksData(legacyData)
        let isBookmarked = await bookmarksStore.isBookmarked(collectionId: "collection", tokenId: "token")
        XCTAssertEqual(result, .ignored)
        XCTAssertFalse(isBookmarked)
    }

    func testContinueViewingIgnoresRemoteClearWhenLocalProgressIsUseful() async throws {
        let collectionId = "collection"
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [
                    PlayerContinueViewingEntry(
                        collectionId: collectionId,
                        updatedAt: Date(timeIntervalSinceReferenceDate: 100)
                    )
                ]
            )
        )

        let remoteClear = PlayerContinueViewingState(
            entries: [],
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )
        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(remoteClear)
        )

        XCTAssertEqual(result, .remoteWasStale)
        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses.first?.collectionId, collectionId)
    }

    func testClearedContinueViewingStateIsEncodedForSync() async throws {
        let clearedState = PlayerContinueViewingState(
            entries: [],
            updatedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        writeContinueViewing(clearedState)

        let syncedData = await progressStore.syncedContinueViewingStateData()
        let data = try XCTUnwrap(syncedData)
        let state = try JSONDecoder().decode(PlayerContinueViewingState.self, from: data)
        XCTAssertEqual(state, clearedState)
    }

    func testLegacySingleContinueViewingPayloadIsIgnored() async throws {
        let legacyData = Data(
            #"{"collectionId":"legacy","updatedAt":200}"#.utf8
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(legacyData)
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(result, .ignored)
        XCTAssertTrue(collectionIds.isEmpty)
    }

    func testLegacyUserDefaultsKeysAreIgnored() async throws {
        let legacyKeys = [
            "mobileViewingProgressByCollectionId",
            "playerContinueViewingCollectionId",
            "mobileContinueViewingCollectionId",
            "mobileBookmarksByCollectionId"
        ]
        defer {
            legacyKeys.forEach(userDefaults.removeObject(forKey:))
        }

        let legacyProgress = progress(
            collectionId: "legacy",
            tokenId: "token",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        userDefaults.set(Data(), forKey: PlayerSyncDomain.viewingProgress.key)
        userDefaults.set(
            try encodedProgress(["legacy": legacyProgress]),
            forKey: legacyKeys[0]
        )
        userDefaults.set(Data(), forKey: PlayerSyncDomain.continueViewingState.key)
        userDefaults.set("legacy", forKey: legacyKeys[1])
        userDefaults.set("legacy", forKey: legacyKeys[2])
        userDefaults.set(Data(#"{"legacy":{"tokenId":"token","bookmarkedAt":100}}"#.utf8), forKey: legacyKeys[3])
        userDefaults.set(Data(), forKey: PlayerSyncDomain.bookmarks.key)

        let savedLegacyProgress = await progressStore.progress(collectionId: "legacy")
        let collectionIds = await continueViewingCollectionIds()
        let isBookmarked = await bookmarksStore.isBookmarked(collectionId: "legacy", tokenId: "token")
        XCTAssertNil(savedLegacyProgress)
        XCTAssertTrue(collectionIds.isEmpty)
        XCTAssertFalse(isBookmarked)
    }

    func testContinueViewingMergeSeedsRecentListFromProgressWhenStateIsMissing() async throws {
        let collectionIds = (0..<25).map { "collection-\($0)" }
        let progressByCollectionId = Dictionary(
            uniqueKeysWithValues: collectionIds.enumerated().map { index, collectionId in
                (
                    collectionId,
                    progress(
                        collectionId: collectionId,
                        tokenId: "token-\(index)",
                        tokenIndex: min(index, 8),
                        updatedAt: Date(timeIntervalSinceReferenceDate: TimeInterval(index)),
                        hasViewedToEnd: index == 24
                    )
                )
            }
        )
        writeProgress(progressByCollectionId)

        let result = await progressStore.mergeSyncedContinueViewingStateData(nil)

        let expectedCollectionIds = Array((4...23).reversed()).map { "collection-\($0)" }
        XCTAssertEqual(result, .localChanged)
        let recentCollectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(recentCollectionIds, expectedCollectionIds)

        let syncedData = await progressStore.syncedContinueViewingStateData()
        let data = try XCTUnwrap(syncedData)
        let state = try JSONDecoder().decode(PlayerContinueViewingState.self, from: data)
        XCTAssertEqual(state.entries.filter { !$0.isRemoved }.map(\.collectionId), expectedCollectionIds)
        XCTAssertEqual(state.entries.first(where: { !$0.isRemoved })?.collectionId, "collection-23")
    }

    func testContinueViewingMergeDoesNotSeedFromProgressAfterExplicitLocalClear() async throws {
        let collectionId = "collection"
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [],
                updatedAt: Date(timeIntervalSinceReferenceDate: 200)
            )
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(nil)

        XCTAssertEqual(result, .ignored)
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, [])
    }

    func testContinueViewingMergeStoresRemoteClearWhenLocalStateIsMissing() async throws {
        let collectionId = "collection"
        let remoteClearUpdatedAt = Date(timeIntervalSinceReferenceDate: 300)
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        ])

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(
                PlayerContinueViewingState(entries: [], updatedAt: remoteClearUpdatedAt)
            )
        )

        XCTAssertEqual(result, .localChanged)
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, [])

        let state = try await syncedContinueViewingState()
        XCTAssertTrue(state.entries.isEmpty)
        XCTAssertEqual(state.updatedAt, remoteClearUpdatedAt)
    }

    func testContinueViewingMergeAcceptsNewerRemoteClearOverOlderLocalClear() async throws {
        let localClearUpdatedAt = Date(timeIntervalSinceReferenceDate: 100)
        let remoteClearUpdatedAt = Date(timeIntervalSinceReferenceDate: 300)
        writeContinueViewing(
            PlayerContinueViewingState(entries: [], updatedAt: localClearUpdatedAt)
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(
                PlayerContinueViewingState(entries: [], updatedAt: remoteClearUpdatedAt)
            )
        )

        XCTAssertEqual(result, .localChanged)

        let state = try await syncedContinueViewingState()
        XCTAssertTrue(state.entries.isEmpty)
        XCTAssertEqual(state.updatedAt, remoteClearUpdatedAt)
    }

    func testContinueViewingMergeKeepsNewerLocalClearOverStaleRemoteClear() async throws {
        let localClearUpdatedAt = Date(timeIntervalSinceReferenceDate: 300)
        let remoteClearUpdatedAt = Date(timeIntervalSinceReferenceDate: 100)
        writeContinueViewing(
            PlayerContinueViewingState(entries: [], updatedAt: localClearUpdatedAt)
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(
                PlayerContinueViewingState(entries: [], updatedAt: remoteClearUpdatedAt)
            )
        )

        XCTAssertEqual(result, .remoteWasStale)

        let state = try await syncedContinueViewingState()
        XCTAssertTrue(state.entries.isEmpty)
        XCTAssertEqual(state.updatedAt, localClearUpdatedAt)
    }

    func testContinueViewingSnapshotReturnsRecentEntriesNewestFirst() async throws {
        let older = "older"
        let middle = "middle"
        let newer = "newer"
        writeProgress([
            older: progress(
                collectionId: older,
                tokenId: "token-1",
                tokenIndex: 1,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            ),
            middle: progress(
                collectionId: middle,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 200)
            ),
            newer: progress(
                collectionId: newer,
                tokenId: "token-3",
                tokenIndex: 3,
                updatedAt: Date(timeIntervalSinceReferenceDate: 300)
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [
                    PlayerContinueViewingEntry(
                        collectionId: newer,
                        updatedAt: Date(timeIntervalSinceReferenceDate: 300)
                    ),
                    PlayerContinueViewingEntry(
                        collectionId: middle,
                        updatedAt: Date(timeIntervalSinceReferenceDate: 200)
                    ),
                    PlayerContinueViewingEntry(
                        collectionId: older,
                        updatedAt: Date(timeIntervalSinceReferenceDate: 100)
                    )
                ]
            )
        )

        let collectionIds = await continueViewingCollectionIds()
        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(collectionIds, [newer, middle, older])
        XCTAssertEqual(snapshot.recentContinueViewingProgresses.first?.collectionId, newer)
    }

    func testContinueViewingSnapshotOrdersByCollectionIDWhenTimestampsMatch() async throws {
        let storedCollectionIds = ["z", "m", "a"]
        let expectedCollectionIds = storedCollectionIds.sorted()
        let updatedAt = Date(timeIntervalSinceReferenceDate: 300)
        writeProgress(
            Dictionary(
                uniqueKeysWithValues: storedCollectionIds.enumerated().map { index, collectionId in
                    (
                        collectionId,
                        progress(
                            collectionId: collectionId,
                            tokenId: "token-\(index)",
                            tokenIndex: index + 1,
                            updatedAt: updatedAt
                        )
                    )
                }
            )
        )
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: storedCollectionIds.map { collectionId in
                    PlayerContinueViewingEntry(collectionId: collectionId, updatedAt: updatedAt)
                }
            )
        )

        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, expectedCollectionIds)

        let state = try await syncedContinueViewingState()
        XCTAssertEqual(state.entries.filter { !$0.isRemoved }.map(\.collectionId), expectedCollectionIds)
    }

    func testSetContinueViewingMovesDuplicateCollectionToFront() async throws {
        let first = "first"
        let second = "second"
        writeProgress([
            first: progress(
                collectionId: first,
                tokenId: "token-1",
                tokenIndex: 1,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            ),
            second: progress(
                collectionId: second,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 200)
            )
        ])

        await progressStore.setContinueViewingCollectionId(first)
        await progressStore.setContinueViewingCollectionId(second)
        await progressStore.setContinueViewingCollectionId(first)

        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, [first, second])
    }

    func testSetContinueViewingCapsActiveRecentListAtTwentyCollections() async throws {
        let collectionIds = (0..<25).map { "collection-\($0)" }
        let progressByCollectionId = Dictionary(
            uniqueKeysWithValues: collectionIds.enumerated().map { index, collectionId in
                (
                    collectionId,
                    progress(
                        collectionId: collectionId,
                        tokenId: "token-\(index)",
                        tokenIndex: min(index, 8),
                        updatedAt: Date(timeIntervalSinceReferenceDate: TimeInterval(index))
                    )
                )
            }
        )
        writeProgress(progressByCollectionId)

        for collectionId in collectionIds {
            await progressStore.setContinueViewingCollectionId(collectionId)
        }

        let recentCollectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(recentCollectionIds.count, 20)
        XCTAssertEqual(recentCollectionIds.first, "collection-24")
        XCTAssertEqual(recentCollectionIds.last, "collection-5")
        XCTAssertFalse(recentCollectionIds.contains("collection-4"))
    }

    func testFreshContinueViewingSetAdvancesPastFutureClear() async throws {
        let collectionId = "collection"
        let futureTimestamp = PlayerSyncLogicalClock.next(
            for: .continueViewingState
        ).addingTimeInterval(3_600)
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: futureTimestamp
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(entries: [], updatedAt: futureTimestamp)
        )

        await progressStore.setContinueViewingCollectionId(collectionId)

        let state = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == collectionId })
        )
        XCTAssertFalse(entry.isRemoved)
        XCTAssertGreaterThan(entry.updatedAt, futureTimestamp)
    }

    func testImplausiblyFutureLocalContinueViewingStateAllowsSetAndRemove() async throws {
        let now = Date()
        let futureTimestamp = now.addingTimeInterval(365 * 24 * 60 * 60)
        let setCollectionId = "set-collection"
        writeContinueViewing(
            PlayerContinueViewingState(entries: [], updatedAt: futureTimestamp)
        )

        await progressStore.setContinueViewingCollectionId(setCollectionId)

        var state = try await syncedContinueViewingState()
        var entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == setCollectionId })
        )
        XCTAssertFalse(entry.isRemoved)
        XCTAssertLessThan(entry.updatedAt, futureTimestamp)

        let removeCollectionId = "remove-collection"
        await progressStore.resetForTesting()
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [
                    PlayerContinueViewingEntry(
                        collectionId: removeCollectionId,
                        updatedAt: futureTimestamp
                    ),
                ]
            )
        )

        await progressStore.removeContinueViewingCollectionId(removeCollectionId)

        state = try await syncedContinueViewingState()
        entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == removeCollectionId })
        )
        XCTAssertTrue(entry.isRemoved)
        XCTAssertLessThan(entry.updatedAt, futureTimestamp)
    }

    func testDelayedContinueViewingUpdateNormalizesAfterClockCorrection() async throws {
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let collectionId = "collection"
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)
        let delayedUpdate = await progressStore.prepareContinueViewingUpdate(
            collectionId: collectionId
        )

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        await progressStore.applyContinueViewingUpdate(
            try XCTUnwrap(delayedUpdate)
        )

        let state = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == collectionId })
        )
        XCTAssertGreaterThanOrEqual(entry.updatedAt, actualNow)
        XCTAssertLessThan(entry.updatedAt, actualNow.addingTimeInterval(1))
    }

    func testDelayedContinueViewingUpdateAdvancesPastPlausibleFutureState() async throws {
        let actualNow = Date()
        let incorrectNow = actualNow.addingTimeInterval(365 * 24 * 60 * 60)
        let collectionId = "collection"
        let existingEntry = PlayerContinueViewingEntry(
            collectionId: collectionId,
            updatedAt: actualNow.addingTimeInterval(60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        writeContinueViewing(PlayerContinueViewingState(entries: [existingEntry]))
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(incorrectNow)
        let delayedUpdate = await progressStore.prepareContinueViewingUpdate(
            collectionId: collectionId,
            isRemoved: true
        )

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(actualNow)
        await progressStore.applyContinueViewingUpdate(
            try XCTUnwrap(delayedUpdate)
        )

        let state = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == collectionId })
        )
        XCTAssertTrue(entry.isRemoved)
        XCTAssertGreaterThan(entry.updatedAt, existingEntry.updatedAt)
    }

    func testInvalidRemoteContinueViewingClearCannotOverwriteLocalEntry() async throws {
        let now = Date()
        let collectionId = "collection"
        let localEntry = PlayerContinueViewingEntry(
            collectionId: collectionId,
            updatedAt: now.addingTimeInterval(-100)
        )
        writeContinueViewing(PlayerContinueViewingState(entries: [localEntry]))
        let invalidRemoteClear = PlayerContinueViewingState(
            entries: [],
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(invalidRemoteClear)
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(invalidRemoteClear.updatedAt)
        let repeatedResult = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(invalidRemoteClear)
        )

        let state = try await syncedContinueViewingState()
        XCTAssertEqual(result, .remoteWasUntrusted(localChanged: false))
        XCTAssertEqual(repeatedResult, result)
        XCTAssertFalse(result.shouldMirrorLocalValue)
        XCTAssertEqual(state.entries, [localEntry])
    }

    func testRejectedClearReportsDerivedContinueViewingChangeOnlyOnce() async throws {
        let localProgress = progress(
            collectionId: "collection",
            tokenId: "local",
            tokenIndex: 2,
            updatedAt: Date()
        )
        writeProgress(["collection": localProgress])
        let remote = try JSONEncoder().encode(PlayerContinueViewingState(entries: [], updatedAt: .distantFuture))
        let result = await progressStore.mergeSyncedContinueViewingStateData(remote)
        let repeated = await progressStore.mergeSyncedContinueViewingStateData(remote)

        XCTAssertEqual(result, .remoteWasUntrusted(localChanged: true))
        XCTAssertTrue(result.didChangeLocalValue)
        XCTAssertFalse(result.shouldMirrorLocalValue)
        XCTAssertEqual(repeated, .remoteWasUntrusted(localChanged: false))
        XCTAssertFalse(repeated.didChangeLocalValue)
    }

    func testInvalidOnlyRemoteContinueViewingIsQuarantined() async throws {
        let invalidRemoteClear = PlayerContinueViewingState(
            entries: [],
            updatedAt: Date().addingTimeInterval(365 * 24 * 60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(invalidRemoteClear)
        )
        let syncedData = await progressStore.syncedContinueViewingStateData()

        XCTAssertEqual(result, .ignored)
        XCTAssertFalse(result.shouldMirrorLocalValue)
        XCTAssertNil(syncedData)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(invalidRemoteClear.updatedAt)
        let agedResult = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(invalidRemoteClear)
        )
        let agedState = try await syncedContinueViewingState()
        XCTAssertEqual(agedResult, .localChanged)
        XCTAssertEqual(agedState, invalidRemoteClear)
    }

    func testInvalidContinueViewingEntryIsQuarantinedWhileValidSiblingMerges() async throws {
        let now = Date()
        let validEntry = PlayerContinueViewingEntry(
            collectionId: "valid",
            updatedAt: now.addingTimeInterval(-10)
        )
        let invalidEntry = PlayerContinueViewingEntry(
            collectionId: "invalid",
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60)
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(
                PlayerContinueViewingState(entries: [validEntry, invalidEntry])
            )
        )
        let storedState = try XCTUnwrap(readStorage().continueViewing)

        XCTAssertEqual(result, .localChanged)
        XCTAssertTrue(result.shouldMirrorLocalValue)
        XCTAssertEqual(storedState.entries, [validEntry])
        let encodedSyncedState = await progressStore.syncedContinueViewingStateData()
        let syncedData = try XCTUnwrap(encodedSyncedState)
        let syncedState = try JSONDecoder().decode(
            PlayerContinueViewingState.self,
            from: syncedData
        )
        XCTAssertEqual(Set(syncedState.entries), Set([validEntry, invalidEntry]))

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(invalidEntry.updatedAt)
        let agedResult = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(
                PlayerContinueViewingState(entries: [validEntry, invalidEntry])
            )
        )
        let agedStoredState = try XCTUnwrap(readStorage().continueViewing)
        XCTAssertEqual(agedResult, .localChanged)
        XCTAssertTrue(agedStoredState.entries.contains(invalidEntry))
    }

    func testQuarantinedContinueViewingEntryReportsValidSiblingChangeOnlyOnce() async throws {
        let local = PlayerContinueViewingEntry(collectionId: "local", updatedAt: Date())
        writeContinueViewing(PlayerContinueViewingState(entries: [local]))
        let rejected = PlayerContinueViewingEntry(collectionId: "local", updatedAt: .distantFuture)
        let valid = PlayerContinueViewingEntry(collectionId: "remote", updatedAt: Date())
        let remote = try JSONEncoder().encode(PlayerContinueViewingState(entries: [rejected, valid]))

        let result = await progressStore.mergeSyncedContinueViewingStateData(remote)
        let repeated = await progressStore.mergeSyncedContinueViewingStateData(remote)

        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: true))
        XCTAssertTrue(result.didChangeLocalValue)
        XCTAssertTrue(result.shouldMirrorLocalValue)
        XCTAssertEqual(repeated, .remoteWasPartiallyUntrusted(localChanged: false))
        XCTAssertFalse(repeated.didChangeLocalValue)
    }

    func testQuarantinedContinueViewingEntryKeepsSameKeyUpdatePending() async throws {
        let now = Date()
        let rejectedEntry = PlayerContinueViewingEntry(
            collectionId: "collection",
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60)
        )
        let remoteData = try JSONEncoder().encode(
            PlayerContinueViewingState(entries: [rejectedEntry])
        )
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        _ = await progressStore.mergeSyncedContinueViewingStateData(remoteData)
        await progressStore.setContinueViewingCollectionId("collection")

        let result = await progressStore.mergeSyncedContinueViewingStateData(remoteData)
        let restartedStore = PlayerViewingProgressStore(
            userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(rejectedEntry.updatedAt)
        let repeatedResult = await restartedStore.mergeSyncedContinueViewingStateData(
            remoteData
        )
        let encodedState = await restartedStore.syncedContinueViewingStateData()
        let data = try XCTUnwrap(encodedState)
        let outboundState = try JSONDecoder().decode(
            PlayerContinueViewingState.self,
            from: data
        )

        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: false))
        XCTAssertTrue(result.shouldMirrorLocalValue)
        XCTAssertEqual(repeatedResult, result)
        XCTAssertEqual(outboundState.entries, [rejectedEntry])
    }

    func testInvalidContinueViewingEntryBlocksLocalClear() async throws {
        let localClear = PlayerContinueViewingState(
            entries: [],
            updatedAt: Date().addingTimeInterval(-10)
        )
        writeContinueViewing(localClear)
        let invalidEntry = PlayerContinueViewingEntry(
            collectionId: "invalid",
            updatedAt: Date().addingTimeInterval(365 * 24 * 60 * 60)
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(
                PlayerContinueViewingState(entries: [invalidEntry])
            )
        )
        let storedState = try XCTUnwrap(readStorage().continueViewing)

        XCTAssertEqual(result, .remoteWasUntrusted(localChanged: false))
        XCTAssertFalse(result.shouldMirrorLocalValue)
        XCTAssertEqual(storedState, localClear)
    }

    func testInvalidRemoteContinueViewingRootKeepsValidRemoteEntries() async throws {
        let now = Date()
        let localEntry = PlayerContinueViewingEntry(
            collectionId: "local",
            updatedAt: now.addingTimeInterval(-100)
        )
        let remoteEntry = PlayerContinueViewingEntry(
            collectionId: "remote",
            updatedAt: now.addingTimeInterval(-50)
        )
        writeContinueViewing(PlayerContinueViewingState(entries: [localEntry]))
        let remoteState = PlayerContinueViewingState(
            entries: [remoteEntry],
            updatedAt: now.addingTimeInterval(365 * 24 * 60 * 60)
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(remoteState)
        )

        let state = try await syncedContinueViewingState()
        XCTAssertEqual(result, .localChanged)
        XCTAssertEqual(Set(state.entries), Set([localEntry, remoteEntry]))
    }

    func testDeferredOpeningCannotRollBackAnotherWindowsPageTurn() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        for hasHistory in [true, false] {
            let id = hasHistory ? "with-history" : "empty"
            let initial = PlayerViewingPosition(
                collectionId: id, collectionName: id, tokenId: "4", tokenIndex: 4, tokenCount: 30
            )
            if hasHistory { await progressStore.save(initial.recorded(at: now)) }
            let saved = try await progressStore.readProgress(collectionId: id)
            let opening = PlayerViewingOpening(collectionId: id, progress: saved)

            let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: id, progressStore: progressStore)
            let advanced = PlayerViewingPosition(
                collectionId: id, collectionName: id, tokenId: "20", tokenIndex: 20, tokenCount: 30
            )
            let turn = await tracker.prepareViewingUpdate(advanced)
            await turn()
            let before = await progressStore.progressSnapshot()
            let current = try XCTUnwrap(before.progress(collectionId: id))
            XCTAssertEqual(current.tokenIndex, 20)
            XCTAssertGreaterThan(current.updatedAt, opening.update.updatedAt)
            XCTAssertEqual(before.recentContinueViewingProgresses.first, current)

            let applied = await progressStore.applyOpening(opening, position: initial)
            XCTAssertNil(applied)
            let after = await progressStore.progressSnapshot()
            XCTAssertEqual(after, before)
        }
    }

    func testAutomaticCompletionUsesTheActualOpeningAfterClockCorrection() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2 * 86_400))
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let opening = PlayerViewingOpening(collectionId: "A", progress: nil)
        let position = progress(collectionId: "A", tokenId: "4", tokenIndex: 4, updatedAt: now).position
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let result = await progressStore.applyOpening(opening, position: position)
        let applied = try XCTUnwrap(result)
        XCTAssertLessThan(applied.updatedAt, opening.update.updatedAt)
        XCTAssertEqual(applied.position, position)
        await progressStore.completeOpening(applied)
        let snapshot = await progressStore.progressSnapshot()
        var completed = applied
        completed.hasViewedToEnd = true
        XCTAssertEqual(snapshot.progress(collectionId: "A"), completed)
        XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
        let state = try await syncedContinueViewingState()
        XCTAssertEqual(state.entries, [
            PlayerContinueViewingEntry(collectionId: "A", updatedAt: applied.updatedAt, isRemoved: true)
        ])
    }

    func testClockRepairAfterOpeningAllowsCompletionBeforeAQueuedPageTurn() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2 * 86_400))
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let opening = PlayerViewingOpening(collectionId: "A", progress: nil)
        let first = progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: now)
        let result = await progressStore.applyOpening(opening, position: first.position)
        let applied = try XCTUnwrap(result)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let repaired = try await progressStore.readProgress(collectionId: "A")
        XCTAssertEqual(repaired?.updatedAt, PlayerSyncTimestampPolicy.invalidLocalTimestamp)
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        let next = progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: now)
        let turn = await tracker.prepareViewingUpdate(next.position)
        await progressStore.completeOpening(applied)
        let snapshot = await progressStore.progressSnapshot()
        var completed = try XCTUnwrap(repaired)
        completed.hasViewedToEnd = true
        XCTAssertEqual(snapshot.progress(collectionId: "A"), completed)
        XCTAssertTrue(snapshot.viewedToEndCollectionIds.contains("A"))
        XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
        let state = try await syncedContinueViewingState()
        XCTAssertTrue(try XCTUnwrap(state.entry(for: "A")).isRemoved)

        await turn()
        let moved = await progressStore.progress(collectionId: "A")
        XCTAssertEqual(moved?.tokenIndex, 2)
        XCTAssertEqual(moved?.hasBeenViewedToEnd, true)
    }

    func testClockCorrectionKeepsAQueuedPageTurnAheadOfTheOpening() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        defer { PlayerSyncLogicalClock.resetForTesting() }
        for offset: TimeInterval? in [nil, -3600, 0, 3600] {
            await progressStore.resetForTesting()
            PlayerSyncLogicalClock.resetForTesting()
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2 * 86_400))
            let initial = progress(collectionId: "A", tokenId: "4", tokenIndex: 4, updatedAt: now).position
            if let offset {
                await progressStore.markViewed(initial.recorded(at: now.addingTimeInterval(offset)), expectedCollectionId: "A")
            }
            let saved = try await progressStore.readProgress(collectionId: "A")
            let opening = PlayerViewingOpening(collectionId: "A", progress: saved)

            PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
            let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
            let next = progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: now)
            let turn = await tracker.prepareViewingUpdate(next.position)
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(1))
            let result = await progressStore.applyOpening(opening, position: initial)
            let applied = try XCTUnwrap(result)
            XCTAssertEqual(applied.position, initial)
            if let saved { XCTAssertGreaterThan(applied.updatedAt, saved.updatedAt) }
            await turn()

            let snapshot = await progressStore.progressSnapshot()
            let moved = try XCTUnwrap(snapshot.progress(collectionId: "A"))
            XCTAssertEqual(moved.position, next.position)
            XCTAssertGreaterThan(moved.updatedAt, applied.updatedAt)
            XCTAssertEqual(snapshot.recentContinueViewingProgresses.first, moved)
            let state = try await syncedContinueViewingState()
            XCTAssertEqual(state.entry(for: "A")?.updatedAt, moved.updatedAt)
        }
    }

    func testClockRepairDoesNotReviveAPendingOpeningAheadOfAQueuedPageTurn() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        let future = now.addingTimeInterval(2 * 86_400)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let initial = progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: future)
        await progressStore.save(initial)
        let opening = PlayerViewingOpening(collectionId: "A", progress: initial)

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        let next = progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: now)
        let turn = await tracker.prepareViewingUpdate(next.position)
        let stale = await progressStore.applyOpening(opening, position: initial.position)
        XCTAssertNil(stale)
        await turn()
        let stored = await progressStore.progress(collectionId: "A")
        XCTAssertEqual(stored?.position, next.position)
    }

    func testClockRepairDoesNotLetAnOldOpeningCompleteANewerVisit() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        let future = now.addingTimeInterval(2 * 86_400)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        for visitAfterRepair in [false, true] {
            for index in [1, 2] {
                let id = "collection-\(index)-\(visitAfterRepair)"
                PlayerSyncTimestampPolicy.setCurrentDateForTesting(future)
                let opening = PlayerViewingOpening(collectionId: id, progress: nil)
                let first = progress(collectionId: id, tokenId: "1", tokenIndex: 1, updatedAt: future)
                let result = await progressStore.applyOpening(opening, position: first.position)
                let applied = try XCTUnwrap(result)
                if visitAfterRepair {
                    PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
                    _ = try await progressStore.readProgress(collectionId: id)
                }
                let newer = progress(
                    collectionId: id, tokenId: String(index), tokenIndex: index,
                    updatedAt: visitAfterRepair ? now : future.addingTimeInterval(60)
                )
                await progressStore.save(newer)
                PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
                await progressStore.completeOpening(applied)
                let stored = await progressStore.progress(collectionId: id)
                XCTAssertEqual(stored?.position, newer.position)
            }
        }
    }

    func testWidgetOpeningRejectsSyncChangesEvenWhenTheyPredateItsReservedTimestamp() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        defer { PlayerSyncTimestampPolicy.setCurrentDateForTesting(nil) }
        let previous = progress(collectionId: "A", tokenId: "7", tokenIndex: 7, updatedAt: now.addingTimeInterval(-60))
        await progressStore.save(previous)
        let prepared = await progressStore.prepareWidgetOpening(collectionId: "A")
        let opening = try XCTUnwrap(prepared)
        XCTAssertEqual(opening.progress, previous)
        let incoming = progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: now.addingTimeInterval(-1))
        XCTAssertGreaterThan(opening.update.updatedAt, incoming.updatedAt)
        let removal = PlayerContinueViewingEntry(collectionId: "A", updatedAt: incoming.updatedAt, isRemoved: true)
        _ = await progressStore.mergeSyncedProgressData(try encodedProgress(["A": incoming]))
        _ = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(PlayerContinueViewingState(entries: [removal]))
        )

        await progressStore.applyWidgetOpening(opening, anchor: previous.position)

        let stored = await progressStore.progress(collectionId: "A")
        let state = try await syncedContinueViewingState()
        XCTAssertEqual(stored, incoming)
        XCTAssertEqual(state.entries, [removal])
    }

    func testWidgetOpeningHandlesAnEmptyOrUnresolvedAnchorWithoutClobberingProgress() async throws {
        let prepared = await progressStore.prepareWidgetOpening(collectionId: "A")
        let opening = try XCTUnwrap(prepared)
        XCTAssertNil(opening.progress)
        await progressStore.applyWidgetOpening(opening, anchor: nil)
        let untouched = await progressStore.syncedContinueViewingStateData()
        XCTAssertNil(untouched)

        let first = progress(collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: .distantPast)
        await progressStore.applyWidgetOpening(opening, anchor: first.position)
        let saved = await progressStore.progress(collectionId: "A")
        XCTAssertEqual(saved, first.position.recorded(at: opening.update.updatedAt))
        let state = try await syncedContinueViewingState()
        XCTAssertEqual(state.entries, [PlayerContinueViewingEntry(collectionId: "A", updatedAt: opening.update.updatedAt)])

        let later = progress(collectionId: "A", tokenId: "5", tokenIndex: 5,
                             updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress))
        _ = await progressStore.mergeSyncedProgressData(try encodedProgress(["A": later]))
        await progressStore.applyWidgetOpening(opening, anchor: first.position)
        let current = await progressStore.progress(collectionId: "A")
        XCTAssertEqual(current, later)
    }

    func testWidgetOpeningRecordsStickyCompletionAndRemovalWithOneTimestamp() async throws {
        let previous = progress(collectionId: "A", tokenId: "2", tokenIndex: 2,
                                updatedAt: Date().addingTimeInterval(60), hasViewedToEnd: true)
        await progressStore.save(previous)
        let prepared = await progressStore.prepareWidgetOpening(collectionId: "A")
        let opening = try XCTUnwrap(prepared)
        XCTAssertGreaterThan(opening.update.updatedAt, previous.updatedAt)
        await progressStore.applyWidgetOpening(opening, anchor: previous.position)
        let saved = await progressStore.progress(collectionId: "A")
        let state = try await syncedContinueViewingState()
        XCTAssertEqual(saved, previous.position.recorded(at: opening.update.updatedAt))
        XCTAssertEqual(state.entries, [
            PlayerContinueViewingEntry(collectionId: "A", updatedAt: opening.update.updatedAt, isRemoved: true)
        ])
    }

    func testDeferredOpeningUpdateDoesNotOverrideLaterCompletedProgress() async throws {
        let collectionId = "collection"
        let preparedOpeningUpdate = await progressStore.prepareContinueViewingUpdate(
            collectionId: collectionId
        )
        let openingUpdate = try XCTUnwrap(preparedOpeningUpdate)
        let completedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-9",
            tokenIndex: 9,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )

        await tracker.markViewed(completedProgress)
        await progressStore.applyContinueViewingUpdate(openingUpdate)

        let state = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == collectionId })
        )
        XCTAssertTrue(entry.isRemoved)
        XCTAssertEqual(entry.updatedAt, completedProgress.updatedAt)
        XCTAssertGreaterThan(completedProgress.updatedAt, openingUpdate.updatedAt)
    }

    @MainActor
    func testRestartOrdersPageWidgetAndCollectionOpeningsBeforeTheFirstNewPage() async throws {
        enum Opening: CaseIterable { case page, widget, collection }
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let store = progressStore
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let anchor = progress(collectionId: "A", tokenId: "3", tokenIndex: 3, updatedAt: now)
        let zero = progress(collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: now)
        let first = progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: now)

        for kind in Opening.allCases {
            await store.resetForTesting()
            PlayerSyncLogicalClock.resetForTesting()
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2 * 86_400))
            let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: store)
            await store.save(anchor)
            switch kind {
            case .page:
                tracker.enqueueViewed(anchor.position)
            case .widget:
                let prepared = await store.prepareWidgetOpening(collectionId: "A")
                let opening = try XCTUnwrap(prepared)
                PlayerPersistenceUpdates.viewing.enqueue { await store.applyWidgetOpening(opening, anchor: anchor.position) }
            case .collection:
                let prepared = await store.prepareContinueViewingUpdate(collectionId: "A")
                let opening = try XCTUnwrap(prepared)
                PlayerPersistenceUpdates.viewing.enqueue { await store.applyContinueViewingUpdate(opening) }
            }
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
            let restart = await tracker.prepareRestartUpdate(collectionId: "A")
            PlayerPersistenceUpdates.viewing.enqueue { await tracker.beginRestart(update: restart) }
            tracker.enqueueViewed(zero.position)
            await PlayerPersistenceUpdates.flush()
            let restarted = await store.progressSnapshot()
            XCTAssertEqual(restarted.progress(collectionId: "A")?.position, zero.position)
            XCTAssertTrue(restarted.recentContinueViewingProgresses.isEmpty)
            tracker.enqueueViewed(first.position)
            await PlayerPersistenceUpdates.flush()
            let moved = await store.progressSnapshot()
            XCTAssertEqual(moved.recentContinueViewingProgresses.map(\.position), [first.position])
        }
    }

    func testRestartRemovalAdvancesPastFutureContinueViewingEntry() async throws {
        let collectionId = "collection"
        let futureTimestamp = PlayerSyncLogicalClock.next(
            for: .continueViewingState
        ).addingTimeInterval(3_600)
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [
                    PlayerContinueViewingEntry(
                        collectionId: collectionId,
                        updatedAt: futureTimestamp
                    )
                ]
            )
        )
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )

        let preparedUpdate = await tracker.prepareRestartUpdate(collectionId: collectionId)
        await tracker.beginRestart(update: try XCTUnwrap(preparedUpdate))

        let state = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == collectionId })
        )
        XCTAssertTrue(entry.isRemoved)
        XCTAssertGreaterThan(entry.updatedAt, futureTimestamp)
    }

    func testRestartAfterClockCorrectionOrdersBothPositionAndListAfterTheKnownOpening() async throws {
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let prior = progress(collectionId: "A", tokenId: "4", tokenIndex: 4, updatedAt: now.addingTimeInterval(3600))
        writeProgress(["A": prior])
        writeContinueViewing(.init(entries: [.init(collectionId: "A", updatedAt: prior.updatedAt)]))
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2 * 86_400))
        let restart = await tracker.prepareRestartUpdate(collectionId: "A")
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        await tracker.beginRestart(update: restart)
        for index in 0...1 {
            let page = progress(collectionId: "A", tokenId: String(index), tokenIndex: index, updatedAt: now)
            await tracker.markViewed(page)
            let snapshot = await progressStore.progressSnapshot()
            XCTAssertEqual(snapshot.progress(collectionId: "A")?.position, page.position)
            XCTAssertEqual(snapshot.recentContinueViewingProgresses.map(\.tokenIndex), index == 0 ? [] : [1])
        }
    }

    func testRestartKeepsTheFirstPlayableRowOutOfContinueViewingUntilMovement() async throws {
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        func page(_ index: Int) -> PlayerViewingProgress {
            progress(
                collectionId: "A", tokenId: String(index), tokenIndex: index,
                updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
            )
        }
        await tracker.markViewed(page(6))
        let restart = await tracker.prepareRestartUpdate(collectionId: "A")
        await tracker.beginRestart(update: try XCTUnwrap(restart), firstTokenIndex: 2)
        for _ in 0..<2 {
            let first = page(2)
            await tracker.markViewed(first)
            let snapshot = await progressStore.progressSnapshot()
            XCTAssertEqual(snapshot.progress(collectionId: "A"), first)
            XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
        }
        let next = page(3)
        await tracker.markViewed(next)
        let moved = await progressStore.progressSnapshot()
        XCTAssertEqual(moved.recentContinueViewingProgresses, [next])
    }

    func testPreparedRestartUpdateLetsQueuedMovementResumeContinueViewing() async throws {
        let collectionId = "collection"
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )
        let queuedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-3",
            tokenIndex: 3,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let preparedRestartUpdate = await tracker.prepareRestartUpdate(collectionId: collectionId)
        let restartUpdate = try XCTUnwrap(preparedRestartUpdate)
        let restartedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-0",
            tokenIndex: 0,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let movementProgress = progress(
            collectionId: collectionId,
            tokenId: "token-1",
            tokenIndex: 1,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )

        await tracker.markViewed(queuedProgress)
        await tracker.beginRestart(update: restartUpdate)
        await tracker.markViewed(restartedProgress)
        await tracker.markViewed(movementProgress)

        let state = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == collectionId })
        )
        XCTAssertFalse(entry.isRemoved)
        XCTAssertGreaterThanOrEqual(entry.updatedAt, movementProgress.updatedAt)
        XCTAssertGreaterThan(movementProgress.updatedAt, restartUpdate.updatedAt)
    }

    func testPreparedRestartUpdateWinsTieWithLaterQueuedProgress() async throws {
        let collectionId = "collection"
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )
        let preparedRestartUpdate = await tracker.prepareRestartUpdate(
            collectionId: collectionId
        )
        let restartUpdate = try XCTUnwrap(preparedRestartUpdate)
        let queuedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-3",
            tokenIndex: 3,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let restartedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-0",
            tokenIndex: 0,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )

        await tracker.markViewed(queuedProgress)
        await tracker.beginRestart(update: restartUpdate)
        await tracker.markViewed(restartedProgress)

        let state = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(
            state.entries.first(where: { $0.collectionId == collectionId })
        )
        XCTAssertTrue(entry.isRemoved)
        XCTAssertEqual(entry.updatedAt, queuedProgress.updatedAt)
    }

    func testRestartRespectsAnOpeningOneClockTickAfterTheQueuedPageInAnyOrder() async throws {
        enum Arrival: CaseIterable {
            case beforePage, beforeRestart, afterRestart, afterPageZero
        }
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let restart = PlayerContinueViewingUpdate(collectionId: "A", updatedAt: start, isRemoved: true)
        let queuedAt = start.addingTimeInterval(1)
        let remoteAt = Date(timeIntervalSinceReferenceDate: queuedAt.timeIntervalSinceReferenceDate.nextUp)
        let remote = PlayerContinueViewingEntry(collectionId: "A", updatedAt: remoteAt)
        let data = try JSONEncoder().encode(PlayerContinueViewingState(entries: [remote]))
        let queued = progress(collectionId: "A", tokenId: "4", tokenIndex: 4, updatedAt: queuedAt)
        let zero = progress(collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: start.addingTimeInterval(2))

        for arrival in Arrival.allCases {
            await progressStore.resetForTesting()
            let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
            if arrival == .beforePage { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
            await tracker.markViewed(queued)
            if arrival == .beforeRestart { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
            await tracker.beginRestart(update: restart)
            if arrival == .afterRestart { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
            await tracker.markViewed(zero)
            if arrival == .afterPageZero { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
            let state = try await syncedContinueViewingState()
            XCTAssertEqual(state.entries, [remote], "arrival=\(arrival)")
        }
    }

    func testRestartSuppressesTheRepairedOpeningOfAPageQueuedBeforeClockCorrection() async throws {
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2 * 86_400))
        let queued = progress(
            collectionId: "A", tokenId: "4", tokenIndex: 4,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let prepared = await tracker.prepareRestartUpdate(collectionId: "A")
        let restart = try XCTUnwrap(prepared)
        await tracker.markViewed(queued)
        let opened = try await syncedContinueViewingState()
        let repaired = try XCTUnwrap(opened.entry(for: "A"))
        XCTAssertFalse(repaired.isRemoved)
        XCTAssertGreaterThan(repaired.updatedAt, restart.updatedAt)
        XCTAssertLessThan(repaired.updatedAt, queued.updatedAt)

        await tracker.beginRestart(update: restart)
        await tracker.markViewed(progress(
            collectionId: "A", tokenId: "0", tokenIndex: 0,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        ))
        let suppressed = try await syncedContinueViewingState()
        XCTAssertEqual(suppressed.entries, [.init(collectionId: "A", updatedAt: repaired.updatedAt, isRemoved: true)])

        let movedAt = PlayerSyncLogicalClock.next(for: .viewingProgress)
        await tracker.markViewed(progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: movedAt))
        let moved = try await syncedContinueViewingState()
        XCTAssertEqual(moved.entries, [.init(collectionId: "A", updatedAt: movedAt)])
    }

    func testQueuedMovementResumesViewingWhenClockChangesBeforeRestartDrains() async throws {
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(Date(timeIntervalSinceReferenceDate: 200_000))
        let restart = await tracker.prepareRestartUpdate(collectionId: "A")
        let now = Date(timeIntervalSinceReferenceDate: 100)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let zero = progress(
            collectionId: "A", tokenId: "0", tokenIndex: 0,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let first = progress(
            collectionId: "A", tokenId: "1", tokenIndex: 1,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(1))
        await tracker.beginRestart(update: try XCTUnwrap(restart))
        let removal = try await syncedContinueViewingState()
        await tracker.markViewed(zero)
        let suppressed = try await syncedContinueViewingState()
        XCTAssertTrue(try XCTUnwrap(removal.entry(for: "A")).isRemoved)
        XCTAssertEqual(suppressed, removal)

        await tracker.markViewed(first)
        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [first])
    }

    func testRestartReplayPreservesNewerOpeningAcrossClockCorrection() async throws {
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date(timeIntervalSinceReferenceDate: 100)
        for correctBeforeRestart in [true, false] {
            await progressStore.resetForTesting()
            PlayerSyncLogicalClock.resetForTesting()
            let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(Date(timeIntervalSinceReferenceDate: 200_000))
            let restart = await tracker.prepareRestartUpdate(collectionId: "A")
            if correctBeforeRestart { PlayerSyncTimestampPolicy.setCurrentDateForTesting(now) }
            await tracker.beginRestart(update: try XCTUnwrap(restart))
            if !correctBeforeRestart { PlayerSyncTimestampPolicy.setCurrentDateForTesting(now) }

            let saved = try await syncedContinueViewingState()
            let removal = try XCTUnwrap(saved.entry(for: "A"))
            XCTAssertTrue(removal.isRemoved)
            let nextTick = max(now, removal.updatedAt).timeIntervalSinceReferenceDate.nextUp
            let opening = PlayerContinueViewingEntry(
                collectionId: "A", updatedAt: Date(timeIntervalSinceReferenceDate: nextTick)
            )
            _ = try await progressStore.mergeCloudContinueViewingStateData(
                JSONEncoder().encode(PlayerContinueViewingState(entries: [opening]))
            )
            let zero = progress(collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: now)
            await tracker.markViewed(zero)
            PlayerSyncTimestampPolicy.setCurrentDateForTesting(Date(timeIntervalSinceReferenceDate: 200_000))
            await tracker.markViewed(zero)
            let result = try await syncedContinueViewingState()
            XCTAssertEqual(result.entries, [opening])
        }
    }

    func testRejectedQueuedPageKeepsTheLastSuccessfulOpeningForRestart() async throws {
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(Date(timeIntervalSinceReferenceDate: 200_000))
        let initial = progress(
            collectionId: "A", tokenId: "3", tokenIndex: 3,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(Date(timeIntervalSinceReferenceDate: 100))
        let queued = progress(
            collectionId: "A", tokenId: "4", tokenIndex: 4,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        )
        let prepared = await tracker.prepareRestartUpdate(collectionId: "A")
        let restart = try XCTUnwrap(prepared)
        await tracker.markViewed(initial)
        let state = try await syncedContinueViewingState()
        let opening = try XCTUnwrap(state.entry(for: "A"))
        XCTAssertGreaterThan(opening.updatedAt, restart.updatedAt)
        await tracker.markViewed(queued)
        await tracker.beginRestart(update: restart)
        await tracker.markViewed(progress(
            collectionId: "A", tokenId: "0", tokenIndex: 0,
            updatedAt: PlayerSyncLogicalClock.next(for: .viewingProgress)
        ))

        let result = try await syncedContinueViewingState()
        XCTAssertEqual(result.entries, [.init(collectionId: "A", updatedAt: opening.updatedAt, isRemoved: true)])
    }

    func testQueuedViewingOrdersRestartAndMovementWithoutPassingALaterCloudEdit() async throws {
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let restart = PlayerContinueViewingUpdate(collectionId: "A", updatedAt: start, isRemoved: true)
        let queuedAt = start.addingTimeInterval(1)
        let movementAt = Date(timeIntervalSinceReferenceDate: queuedAt.timeIntervalSinceReferenceDate.nextUp)
        await tracker.markViewed(progress(collectionId: "A", tokenId: "4", tokenIndex: 4, updatedAt: queuedAt))
        let later = PlayerContinueViewingEntry(collectionId: "B", updatedAt: start.addingTimeInterval(100))
        _ = try await progressStore.mergeCloudContinueViewingStateData(
            JSONEncoder().encode(PlayerContinueViewingState(entries: [later]))
        )

        await tracker.beginRestart(update: restart)
        let suppressed = try await syncedContinueViewingState()
        let removal = try XCTUnwrap(suppressed.entry(for: "A"))
        XCTAssertTrue(removal.isRemoved)
        XCTAssertEqual(removal.updatedAt, queuedAt)
        await tracker.markViewed(progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: movementAt))
        let moved = try await syncedContinueViewingState()
        let opening = try XCTUnwrap(moved.entry(for: "A"))
        XCTAssertFalse(opening.isRemoved)
        XCTAssertEqual(opening.updatedAt, movementAt)
        XCTAssertLessThan(opening.updatedAt, later.updatedAt)
    }

    func testWidgetOpeningAndLegacyClearHaveTheSameResultInEitherOrder() async throws {
        for clearFirst in [true, false] {
            await progressStore.resetForTesting()
            let prepared = await progressStore.prepareWidgetOpening(collectionId: "A")
            let opening = try XCTUnwrap(prepared)
            let timestamp = opening.update.updatedAt
            let clear = try JSONEncoder().encode(PlayerContinueViewingState(
                entries: [], updatedAt: timestamp.addingTimeInterval(40)
            ))
            let anchor = progress(collectionId: "A", tokenId: "2", tokenIndex: 2, updatedAt: timestamp)
            if clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }
            await progressStore.applyWidgetOpening(opening, anchor: anchor.position)
            if !clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }

            let reopened = PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: userDefaultsSuiteName)!)
            let snapshot = await reopened.progressSnapshot()
            XCTAssertEqual(snapshot.progress(collectionId: "A"), anchor)
            XCTAssertEqual(snapshot.recentContinueViewingProgresses, [anchor])
            let state = try await syncedContinueViewingState()
            XCTAssertEqual(state.entries, [.init(collectionId: "A", updatedAt: timestamp)])
        }
    }

    func testLegacyClearDoesNotRedateAQueuedRemovalPastANewerOpening() async throws {
        let removedAt = Date(timeIntervalSinceReferenceDate: 100)
        let opening = PlayerContinueViewingEntry(collectionId: "A", updatedAt: removedAt.addingTimeInterval(100))
        let clear = try JSONEncoder().encode(PlayerContinueViewingState(
            entries: [], updatedAt: removedAt.addingTimeInterval(200)
        ))
        for clearFirst in [true, false] {
            await progressStore.resetForTesting()
            if clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }
            await progressStore.applyContinueViewingUpdate(.init(collectionId: "A", updatedAt: removedAt, isRemoved: true))
            if !clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }
            let removal = try await syncedContinueViewingState()
            XCTAssertEqual(removal.entries, [.init(collectionId: "A", updatedAt: removedAt, isRemoved: true)])
            _ = try await progressStore.mergeCloudContinueViewingStateData(
                JSONEncoder().encode(PlayerContinueViewingState(entries: [opening]))
            )
            let final = try await syncedContinueViewingState()
            XCTAssertEqual(final.entries, [opening])
        }
    }

    func testRestartAndFirstMovementKeepTheirCapturedTimesAfterALegacyClear() async throws {
        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        let prepared = await tracker.prepareRestartUpdate(collectionId: "A")
        let restart = try XCTUnwrap(prepared)
        let clearAt = restart.updatedAt.addingTimeInterval(3)
        let clear = PlayerContinueViewingState(entries: [], updatedAt: clearAt)
        _ = try await progressStore.mergeCloudContinueViewingStateData(JSONEncoder().encode(clear))
        await tracker.beginRestart(update: restart)
        await tracker.markViewed(progress(
            collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: restart.updatedAt.addingTimeInterval(1)
        ))
        let suppressed = try await syncedContinueViewingState()
        XCTAssertEqual(suppressed.entries, [.init(collectionId: "A", updatedAt: restart.updatedAt, isRemoved: true)])

        await tracker.markViewed(progress(
            collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: restart.updatedAt.addingTimeInterval(2)
        ))
        let moved = try await syncedContinueViewingState()
        let entry = try XCTUnwrap(moved.entry(for: "A"))
        XCTAssertFalse(entry.isRemoved)
        XCTAssertEqual(entry.updatedAt, restart.updatedAt.addingTimeInterval(2))
    }

    func testNewerRemoteEditWinsAcrossRestartAndQueuedMovementRegardlessOfArrivalOrder() async throws {
        enum Arrival: CaseIterable {
            case beforeRestart, afterRestart, afterPageZero, afterMovement
        }
        defer { PlayerSyncLogicalClock.resetForTesting() }
        let now = Date(timeIntervalSinceReferenceDate: 100)
        let clear = try JSONEncoder().encode(PlayerContinueViewingState(
            entries: [], updatedAt: now.addingTimeInterval(200)
        ))
        let zero = progress(collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: now.addingTimeInterval(1))
        let first = progress(collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: now.addingTimeInterval(2))

        for removed in [false, true] {
            let remote = PlayerContinueViewingEntry(
                collectionId: "A", updatedAt: now.addingTimeInterval(100), isRemoved: removed
            )
            let data = try JSONEncoder().encode(PlayerContinueViewingState(entries: [remote]))
            for clearFirst in [false, true] {
                for arrival in Arrival.allCases {
                    await progressStore.resetForTesting()
                    PlayerSyncLogicalClock.resetForTesting()
                    PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
                    let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
                    let prepared = await tracker.prepareRestartUpdate(collectionId: "A")
                    XCTAssertEqual(prepared?.updatedAt, now)
                    if clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }
                    if arrival == .beforeRestart { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
                    await tracker.beginRestart(update: prepared)
                    if !clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }
                    if arrival == .afterRestart { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
                    await tracker.markViewed(zero)
                    if arrival == .afterPageZero { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
                    if arrival != .afterMovement {
                        let suppressed = try await syncedContinueViewingState()
                        XCTAssertEqual(suppressed.entries, [remote])
                    }
                    await tracker.markViewed(first)
                    if arrival == .afterMovement { _ = try await progressStore.mergeCloudContinueViewingStateData(data) }
                    let final = try await syncedContinueViewingState()
                    XCTAssertEqual(final.entries, [remote], "arrival=\(arrival) clearFirst=\(clearFirst)")
                }
            }
        }
    }

    func testRestartRetriesSuppressionAtPageZeroAfterHistoryRecovers() async throws {
        let old = progress(collectionId: "A", tokenId: "3", tokenIndex: 3, updatedAt: .distantPast)
        await progressStore.markViewed(old, expectedCollectionId: "A")
        let commit = try XCTUnwrap(userDefaults.data(forKey: ViewingStorage.commitKey))
        let damaged = Data(commit.prefix(3))
        userDefaults.set(damaged, forKey: ViewingStorage.commitKey)

        let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
        let prepared = await tracker.prepareRestartUpdate(collectionId: "A")
        let restart = try XCTUnwrap(prepared)
        await tracker.beginRestart(update: restart)
        XCTAssertEqual(userDefaults.data(forKey: ViewingStorage.commitKey), damaged)
        userDefaults.set(commit, forKey: ViewingStorage.commitKey)
        let zero = progress(
            collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: restart.updatedAt.addingTimeInterval(1)
        )
        await tracker.markViewed(zero)
        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(snapshot.progress(collectionId: "A"), zero)
        XCTAssertTrue(snapshot.recentContinueViewingProgresses.isEmpty)
        let list = try await syncedContinueViewingState()
        XCTAssertEqual(list.entries, [.init(collectionId: "A", updatedAt: restart.updatedAt, isRemoved: true)])

        await tracker.markViewed(progress(
            collectionId: "A", tokenId: "1", tokenIndex: 1, updatedAt: restart.updatedAt.addingTimeInterval(2)
        ))
        let resumed = await continueViewingCollectionIds()
        XCTAssertEqual(resumed, ["A"])
    }

    func testRestartAndLegacyClearPreserveANewerOpeningInEitherOrder() async throws {
        let removedAt = Date(timeIntervalSinceReferenceDate: 100)
        let restart = PlayerContinueViewingUpdate(collectionId: "A", updatedAt: removedAt, isRemoved: true)
        let clear = try JSONEncoder().encode(PlayerContinueViewingState(
            entries: [], updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        ))
        let opening = PlayerContinueViewingEntry(collectionId: "A", updatedAt: Date(timeIntervalSinceReferenceDate: 200))
        let pageZero = progress(
            collectionId: "A", tokenId: "0", tokenIndex: 0, updatedAt: Date(timeIntervalSinceReferenceDate: 101)
        )
        for clearFirst in [true, false] {
            await progressStore.resetForTesting()
            let tracker = PlayerViewingSessionTracker(continueViewingCollectionId: "A", progressStore: progressStore)
            if clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }
            await tracker.beginRestart(update: restart)
            if !clearFirst { _ = try await progressStore.mergeCloudContinueViewingStateData(clear) }
            await tracker.markViewed(pageZero)
            for timestamp in [removedAt.addingTimeInterval(-1), removedAt] {
                let stale = PlayerContinueViewingState(entries: [.init(collectionId: "A", updatedAt: timestamp)])
                let result = try await progressStore.mergeCloudContinueViewingStateData(JSONEncoder().encode(stale))
                XCTAssertEqual(result, .remoteWasStale)
            }
            let suppressed = await progressStore.progressSnapshot()
            XCTAssertTrue(suppressed.recentContinueViewingProgresses.isEmpty)
            XCTAssertEqual(suppressed.progress(collectionId: "A"), pageZero)

            _ = try await progressStore.mergeCloudContinueViewingStateData(
                JSONEncoder().encode(PlayerContinueViewingState(entries: [opening]))
            )
            await tracker.markViewed(pageZero)
            let final = try await syncedContinueViewingState()
            XCTAssertEqual(final.entries, [opening])
        }
    }

    func testRemovingMostRecentContinueViewingCollectionRevealsOlderCollection() async throws {
        let recent = "recent"
        let older = "older"
        writeProgress([
            recent: progress(
                collectionId: recent,
                tokenId: "token-9",
                tokenIndex: 9,
                updatedAt: Date(timeIntervalSinceReferenceDate: 200),
                hasViewedToEnd: true
            ),
            older: progress(
                collectionId: older,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [
                    PlayerContinueViewingEntry(
                        collectionId: recent,
                        updatedAt: Date(timeIntervalSinceReferenceDate: 200)
                    ),
                    PlayerContinueViewingEntry(
                        collectionId: older,
                        updatedAt: Date(timeIntervalSinceReferenceDate: 100)
                    )
                ]
            )
        )

        await progressStore.markViewed(
            progress(
                collectionId: recent,
                tokenId: "token-9",
                tokenIndex: 9,
                updatedAt: Date(timeIntervalSinceReferenceDate: 300)
            ),
            expectedCollectionId: recent
        )

        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, [older])
    }

    func testContinueViewingMergeKeepsNewerLocalRemovalOverStaleRemoteActiveEntry() async throws {
        let collectionId = "collection"
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [
                    PlayerContinueViewingEntry(
                        collectionId: collectionId,
                        updatedAt: Date(timeIntervalSinceReferenceDate: 300),
                        isRemoved: true
                    )
                ]
            )
        )
        let remoteState = PlayerContinueViewingState(
            entries: [
                PlayerContinueViewingEntry(
                    collectionId: collectionId,
                    updatedAt: Date(timeIntervalSinceReferenceDate: 100)
                )
            ]
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(remoteState)
        )

        XCTAssertEqual(result, .remoteWasStale)
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, [])
    }

    func testRemovingAlreadyRemovedContinueViewingCollectionRefreshesTombstone() async throws {
        let collectionId = "collection"
        let removedAt = Date(timeIntervalSinceReferenceDate: 300)
        let removedEntry = PlayerContinueViewingEntry(
            collectionId: collectionId,
            updatedAt: removedAt,
            isRemoved: true
        )
        writeContinueViewing(
            PlayerContinueViewingState(entries: [removedEntry])
        )

        await progressStore.removeContinueViewingCollectionId(collectionId)

        let syncedData = await progressStore.syncedContinueViewingStateData()
        let data = try XCTUnwrap(syncedData)
        let state = try JSONDecoder().decode(PlayerContinueViewingState.self, from: data)
        let refreshedEntry = try XCTUnwrap(state.entries.first)
        XCTAssertTrue(refreshedEntry.isRemoved)
        XCTAssertGreaterThan(refreshedEntry.updatedAt, removedAt)
        XCTAssertEqual(state.updatedAt, refreshedEntry.updatedAt)
    }

    func testNewerLocalRemovalPreventsIntermediateRemoteEntryFromResurrecting() async throws {
        let collectionId = "collection"
        let initialRemovalAt = Date(timeIntervalSinceReferenceDate: 100)
        let remoteEntryAt = Date(timeIntervalSinceReferenceDate: 200)
        let localRemovalAt = Date(timeIntervalSinceReferenceDate: 300)
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: remoteEntryAt
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [
                    PlayerContinueViewingEntry(
                        collectionId: collectionId,
                        updatedAt: initialRemovalAt,
                        isRemoved: true
                    )
                ]
            )
        )

        await progressStore.applyContinueViewingUpdate(
            PlayerContinueViewingUpdate(
                collectionId: collectionId,
                updatedAt: localRemovalAt,
                isRemoved: true
            )
        )
        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(
                PlayerContinueViewingState(
                    entries: [
                        PlayerContinueViewingEntry(
                            collectionId: collectionId,
                            updatedAt: remoteEntryAt
                        )
                    ]
                )
            )
        )

        let state = try await syncedContinueViewingState()
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(result, .remoteWasStale)
        XCTAssertEqual(
            state.entries,
            [
                PlayerContinueViewingEntry(
                    collectionId: collectionId,
                    updatedAt: localRemovalAt,
                    isRemoved: true
                )
            ]
        )
        XCTAssertTrue(collectionIds.isEmpty)
    }

    func testContinueViewingMergeKeepsExplicitEntryOverNewerLegacyLocalClear() async throws {
        let collectionId = "collection"
        let localClearUpdatedAt = Date(timeIntervalSinceReferenceDate: 300)
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [],
                updatedAt: localClearUpdatedAt
            )
        )
        let remoteState = PlayerContinueViewingState(
            entries: [
                PlayerContinueViewingEntry(
                    collectionId: collectionId,
                    updatedAt: Date(timeIntervalSinceReferenceDate: 100)
                )
            ]
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(remoteState)
        )

        XCTAssertEqual(result, .localChanged)
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, [collectionId])
        let state = try await syncedContinueViewingState()
        XCTAssertEqual(state, remoteState)
    }

    func testContinueViewingMergePreservesRemovalOverLegacyClearAndActiveEntryAtSameTime() {
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let active = PlayerContinueViewingState(entries: [.init(collectionId: "A", updatedAt: date)])
        let removed = PlayerContinueViewingState(entries: [.init(collectionId: "A", updatedAt: date, isRemoved: true)])
        let clear = PlayerContinueViewingState(entries: [], updatedAt: date.addingTimeInterval(1))
        for state in [active, clear] {
            XCTAssertEqual(removed.merged(with: state), removed)
            XCTAssertEqual(state.merged(with: removed), removed)
        }
    }

    func testContinueViewingMergeBreaksTiesBeforeCappingEachList() {
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let entries = (0..<24).flatMap { index in
            [
                PlayerContinueViewingEntry(collectionId: "active-\(index)", updatedAt: date),
                PlayerContinueViewingEntry(collectionId: "removed-\(index)", updatedAt: date, isRemoved: true)
            ]
        }
        let a = PlayerContinueViewingState(entries: Array(entries.prefix(24)))
        let b = PlayerContinueViewingState(entries: Array(entries.suffix(24).reversed()))
        let merged = a.merged(with: b)
        XCTAssertEqual(merged, b.merged(with: a))
        XCTAssertEqual(merged.merged(with: a), merged)
        XCTAssertEqual(merged.merged(with: b), merged)
        for removed in [false, true] {
            let expected = entries.filter { $0.isRemoved == removed }.map(\.collectionId).sorted().prefix(20)
            XCTAssertEqual(merged.entries.filter { $0.isRemoved == removed }.map(\.collectionId), Array(expected))
        }
    }

    func testContinueViewingMergeAcceptsRemoteEntryNewerThanLocalClear() async throws {
        let collectionId = "collection"
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        ])
        writeContinueViewing(
            PlayerContinueViewingState(
                entries: [],
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        )
        let remoteState = PlayerContinueViewingState(
            entries: [
                PlayerContinueViewingEntry(
                    collectionId: collectionId,
                    updatedAt: Date(timeIntervalSinceReferenceDate: 300)
                )
            ]
        )

        let result = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(remoteState)
        )

        XCTAssertEqual(result, .localChanged)
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(collectionIds, [collectionId])
    }

    func testContinueViewingStateCapsRemovedEntriesAtTwentyCollections() async throws {
        let entries = (0..<25).map { index in
            PlayerContinueViewingEntry(
                collectionId: "collection-\(index)",
                updatedAt: Date(timeIntervalSinceReferenceDate: TimeInterval(index)),
                isRemoved: true
            )
        }
        writeContinueViewing(PlayerContinueViewingState(entries: entries))

        let syncedData = await progressStore.syncedContinueViewingStateData()
        let data = try XCTUnwrap(syncedData)
        let state = try JSONDecoder().decode(PlayerContinueViewingState.self, from: data)

        XCTAssertFalse(state.entries.contains { !$0.isRemoved })
        XCTAssertEqual(state.entries.count, 20)
        XCTAssertEqual(
            state.entries.map(\.collectionId),
            Array((5...24).reversed()).map { "collection-\($0)" }
        )
        XCTAssertTrue(state.entries.allSatisfy(\.isRemoved))
        XCTAssertEqual(state.earlierRemovals, Dictionary(uniqueKeysWithValues: entries.prefix(5).map {
            ($0.collectionId, $0.updatedAt)
        }))
    }

    func testContinueViewingPreservesEarlierRemovalAcrossEditsUntilANewerOpening() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 300)
        let recent = (100..<120).map {
            PlayerContinueViewingEntry(collectionId: String($0), updatedAt: date, isRemoved: true)
        }
        let removal = PlayerContinueViewingEntry(collectionId: "z", updatedAt: date, isRemoved: true)
        writeContinueViewing(.init(entries: recent + [removal]))
        await progressStore.applyContinueViewingUpdate(.init(
            collectionId: "other", updatedAt: date.addingTimeInterval(-1), isRemoved: false
        ))

        let saved = try await syncedContinueViewingState()
        XCTAssertEqual(saved.earlierRemovals, ["z": date])
        XCTAssertEqual(saved.entries.filter { !$0.isRemoved }.map(\.collectionId), ["other"])
        XCTAssertEqual(try readStorage().continueViewing, saved)

        let tied = PlayerContinueViewingEntry(collectionId: "z", updatedAt: date)
        let replay = try JSONEncoder().encode(PlayerContinueViewingState(entries: [tied]))
        let result = await progressStore.mergeSyncedContinueViewingStateData(replay)
        XCTAssertEqual(result, .remoteWasStale)
        XCTAssertEqual(try readStorage().continueViewing, saved)

        await progressStore.applyContinueViewingUpdate(.init(
            collectionId: "z", updatedAt: date.addingTimeInterval(1), isRemoved: false
        ))
        let reopened = try await syncedContinueViewingState()
        XCTAssertTrue(reopened.earlierRemovals.isEmpty)
        XCTAssertEqual(reopened.entries.filter { !$0.isRemoved }.map(\.collectionId), ["z", "other"])
        XCTAssertEqual(saved.merged(with: reopened), reopened)
        XCTAssertEqual(reopened.merged(with: saved), reopened)
    }

    func testContinueViewingQuarantinesFutureEarlierRemovals() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 300)
        let local = PlayerContinueViewingEntry(collectionId: "local", updatedAt: date)
        let valid = PlayerContinueViewingEntry(collectionId: "valid", updatedAt: date)
        writeContinueViewing(.init(entries: [local]))
        let remote = PlayerContinueViewingState(entries: [valid], earlierRemovals: ["local": .distantFuture])
        let result = await progressStore.mergeSyncedContinueViewingStateData(try JSONEncoder().encode(remote))
        XCTAssertEqual(result, .remoteWasPartiallyUntrusted(localChanged: true))
        XCTAssertEqual(try readStorage().continueViewing, PlayerContinueViewingState(entries: [local, valid]))
        let outbound = try await syncedContinueViewingState()
        XCTAssertEqual(outbound.allEntries, [
            .init(collectionId: "local", updatedAt: .distantFuture, isRemoved: true), valid
        ])
    }

    func testContinueViewingUpdateKeepsViewedToEndCollectionCleared() async throws {
        let collectionId = "collection"
        writeProgress([
            collectionId: progress(
                collectionId: collectionId,
                tokenId: "token-6",
                tokenIndex: 6,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100),
                hasViewedToEnd: true
            )
        ])

        await progressStore.markViewed(
            progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 200)
            ),
            expectedCollectionId: collectionId
        )

        let snapshot = await progressStore.progressSnapshot()
        XCTAssertNil(snapshot.recentContinueViewingProgresses.first)
        try await assertSyncedContinueViewingCleared()
    }

    func testStaleProgressUpdateKeepsNewerContinueViewingRemoval() async throws {
        let collectionId = "collection"
        let newerProgress = progress(
            collectionId: collectionId,
            tokenId: "token-4",
            tokenIndex: 4,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300)
        )
        let removal = PlayerContinueViewingEntry(
            collectionId: collectionId,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300),
            isRemoved: true
        )
        _ = await progressStore.mergeSyncedProgressData(
            try encodedProgress([collectionId: newerProgress])
        )
        _ = await progressStore.mergeSyncedContinueViewingStateData(
            try JSONEncoder().encode(PlayerContinueViewingState(entries: [removal]))
        )
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )

        await tracker.markViewed(
            progress(
                collectionId: collectionId,
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 200)
            )
        )

        let savedProgress = await progressStore.progress(collectionId: collectionId)
        let state = try await syncedContinueViewingState()
        let collectionIds = await continueViewingCollectionIds()
        XCTAssertEqual(savedProgress?.tokenId, newerProgress.tokenId)
        XCTAssertEqual(state.entries, [removal])
        XCTAssertTrue(collectionIds.isEmpty)
    }

    func testViewingEventsPublishOnceAfterCommitAndIgnoreDuplicates() async throws {
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: "collection",
            progressStore: progressStore
        )
        let viewed = progress(
            collectionId: "collection",
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let suite = userDefaultsSuiteName
        let observations = OSAllocatedUnfairLock(initialState: [Bool]())
        let observer = NotificationCenter.default.addObserver(
            forName: .playerViewingProgressDidChange, object: nil, queue: nil
        ) { _ in
            let defaults = UserDefaults(suiteName: suite)!
            var storage = ViewingStorage(defaults: defaults)
            let loaded = (try? storage.refresh()) != nil
            let complete = loaded && storage.progress[viewed.collectionId] == viewed
                && storage.continueViewing?.entries.first?.collectionId == viewed.collectionId
            observations.withLock { $0.append(complete) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        await tracker.markViewed(viewed)
        await tracker.markViewed(viewed)
        XCTAssertEqual(observations.withLock { $0 }, [true])
    }

    func testViewingEventIncludesClockRepairInSameNotification() async {
        let id = "collection"
        let invalid = progress(collectionId: id, tokenId: "0", tokenIndex: 0, updatedAt: .distantFuture)
        writeProgress([id: invalid])
        writeContinueViewing(PlayerContinueViewingState(entries: [
            PlayerContinueViewingEntry(collectionId: id, updatedAt: .distantFuture)
        ]))
        let events = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .playerViewingProgressDidChange, object: nil, queue: nil
        ) { _ in events.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        let viewed = progress(collectionId: id, tokenId: "1", tokenIndex: 1, updatedAt: Date())
        await progressStore.markViewed(viewed, expectedCollectionId: id)

        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [viewed])
        XCTAssertEqual(events.withLock { $0 }, 1)
    }

    func testSessionTrackerSavesProgressAndSetsContinueViewingForExpectedCollection() async throws {
        let collectionId = "collection"
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )
        let viewedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-2",
            tokenIndex: 2,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100)
        )

        await tracker.markViewed(viewedProgress)
        let savedProgress = await progressStore.progress(collectionId: collectionId)
        let snapshot = await progressStore.progressSnapshot()
        XCTAssertEqual(savedProgress, viewedProgress)
        XCTAssertEqual(snapshot.recentContinueViewingProgresses.first?.collectionId, collectionId)
    }

    func testSessionTrackerClearsContinueViewingWhenExpectedCollectionDoesNotMatch() async throws {
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: "expected",
            progressStore: progressStore
        )

        await tracker.markViewed(
            progress(
                collectionId: "other",
                tokenId: "token-2",
                tokenIndex: 2,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        )

        let snapshot = await progressStore.progressSnapshot()
        XCTAssertNil(snapshot.recentContinueViewingProgresses.first)
        try await assertSyncedContinueViewingCleared()
    }

    func testSessionTrackerClearsContinueViewingWhenCollectionIsViewedToEnd() async throws {
        let collectionId = "collection"
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )

        await tracker.markViewed(
            progress(
                collectionId: collectionId,
                tokenId: "token-9",
                tokenIndex: 9,
                updatedAt: Date(timeIntervalSinceReferenceDate: 100)
            )
        )

        let snapshot = await progressStore.progressSnapshot()
        XCTAssertNil(snapshot.recentContinueViewingProgresses.first)
        try await assertSyncedContinueViewingCleared()
    }

    func testSessionTrackerKeepsContinueViewingClearedAtRestartedTokenZero() async throws {
        let collectionId = "collection"
        let tracker = PlayerViewingSessionTracker(
            continueViewingCollectionId: collectionId,
            progressStore: progressStore
        )
        let viewedProgress = progress(
            collectionId: collectionId,
            tokenId: "token-3",
            tokenIndex: 3,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        await tracker.markViewed(viewedProgress)

        let preparedUpdate = await tracker.prepareRestartUpdate(collectionId: collectionId)
        await tracker.beginRestart(update: try XCTUnwrap(preparedUpdate))
        await tracker.markViewed(
            progress(
                collectionId: collectionId,
                tokenId: "token-0",
                tokenIndex: 0,
                updatedAt: Date(timeIntervalSinceReferenceDate: 200)
            )
        )

        let snapshot = await progressStore.progressSnapshot()
        XCTAssertNil(snapshot.recentContinueViewingProgresses.first)
        try await assertSyncedContinueViewingCleared()
    }

    private func assertSyncedContinueViewingCleared() async throws {
        let state = try await syncedContinueViewingState()
        XCTAssertFalse(state.entries.contains { !$0.isRemoved })
    }

    private func syncedContinueViewingState(
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> PlayerContinueViewingState {
        let syncedData = await progressStore.syncedContinueViewingStateData()
        let data = try XCTUnwrap(
            syncedData,
            file: file,
            line: line
        )
        return try JSONDecoder().decode(PlayerContinueViewingState.self, from: data)
    }

    private func continueViewingCollectionIds() async -> [String] {
        await progressStore.progressSnapshot()
            .recentContinueViewingProgresses
            .map(\.collectionId)
    }

    private func progress(
        collectionId: String,
        tokenId: String,
        tokenIndex: Int,
        updatedAt: Date,
        hasViewedToEnd: Bool = false
    ) -> PlayerViewingProgress {
        PlayerViewingProgress(
            collectionId: collectionId,
            collectionName: "Collection",
            tokenId: tokenId,
            tokenIndex: tokenIndex,
            tokenCount: 10,
            updatedAt: updatedAt,
            hasViewedToEnd: hasViewedToEnd
        )
    }

    private func resetStores() async {
        await progressStore.resetForTesting()
        await bookmarksStore.resetForTesting()
    }

    private func readStorage() throws -> ViewingStorage {
        var storage = ViewingStorage(defaults: userDefaults)
        try storage.refresh()
        return storage
    }

    private func writeProgress(_ progress: [String: PlayerViewingProgress]) {
        userDefaults.set(try! encodedProgress(progress), forKey: PlayerSyncDomain.viewingProgress.key)
    }

    private func writeBookmarks(_ bookmarks: [String: [String: PlayerBookmark]]) {
        userDefaults.set(try! encodedBookmarks(bookmarks), forKey: PlayerSyncDomain.bookmarks.key)
    }

    private func writeContinueViewing(_ state: PlayerContinueViewingState) {
        userDefaults.set(
            try! JSONEncoder().encode(state),
            forKey: PlayerSyncDomain.continueViewingState.key
        )
    }

    private func encodedProgress(_ progress: [String: PlayerViewingProgress]) throws -> Data {
        try JSONEncoder().encode(progress)
    }

    private func encodedBookmarks(_ bookmarks: [String: [String: PlayerBookmark]]) throws -> Data {
        try JSONEncoder().encode(bookmarks)
    }

}

private actor PlayerSyncTestGate {
    private var isOpen = false
    private var continuations = [CheckedContinuation<Void, Never>]()

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let waitingContinuations = continuations
        continuations.removeAll()
        waitingContinuations.forEach { $0.resume() }
    }
}

@MainActor
private final class BookmarkToggleCompletionRecorder {
    var value: Bool?
}
