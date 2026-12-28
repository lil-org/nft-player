import Foundation
import os
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class ViewingStorageTests: XCTestCase {
    private nonisolated final class InterruptedDefaults: UserDefaults {
        private var failNextWrite = true

        override func set(_ value: Any?, forKey key: String) {
            if failNextWrite, key == ViewingStorage.commitKey {
                failNextWrite = false
                return
            }
            super.set(value, forKey: key)
        }
    }

    private let suite = UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    private let positionsKey = PlayerSyncDomain.viewingProgress.key
    private let listKey = PlayerSyncDomain.continueViewingState.key

    private func open() -> PlayerViewingProgressStore {
        PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!)
    }

    private func position(_ id: String, _ index: Int) -> PlayerViewingProgress {
        .init(
            collectionId: id, collectionName: "Collection", tokenId: String(index), tokenIndex: index, tokenCount: 20,
            updatedAt: Date(timeIntervalSinceReferenceDate: 100 + Double(index))
        )
    }

    private func list(_ record: PlayerViewingProgress) -> PlayerContinueViewingState {
        .init(entries: [.init(collectionId: record.collectionId, updatedAt: record.updatedAt)])
    }

    func testMigrationAndCollectionSwitchPublishMatchingPositionsAndList() throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = RecordingDefaults(domain: suite)
        let a = position("A", 1), b = position("B", 2), next = position("A", 3)
        recorder.setPersistentDomain([
            positionsKey: try JSONEncoder().encode(["A": a]),
            listKey: try JSONEncoder().encode(list(a))
        ], forName: suite)
        var writer = ViewingStorage(defaults: recorder)
        try writer.refresh()
        for current in [b, next] {
            writer.setProgress(current, for: current.collectionId)
            writer.setContinueViewing(list(current))
            try writer.commit()
        }
        XCTAssertNil(defaults.object(forKey: positionsKey))
        XCTAssertNil(defaults.object(forKey: listKey))
        var seen = Set<PlayerViewingProgress>()
        for snapshot in recorder.snapshots {
            defaults.setPersistentDomain(snapshot, forName: suite)
            var reader = ViewingStorage(defaults: defaults)
            try reader.refresh()
            let id = try XCTUnwrap(reader.continueViewing?.entries.first?.collectionId)
            let current = try XCTUnwrap(reader.progress[id])
            seen.insert(current)
            XCTAssertEqual(reader.continueViewing, list(current))
            XCTAssertEqual(reader.progress, ["A": current == b ? a : next, "B": b])
        }
        XCTAssertEqual(seen, [b, next])
    }

    func testMigrationRetiresOnlyTheLegacyDataItRead() throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode(["A": position("A", 1)]), forKey: positionsKey)
        var writer = ViewingStorage(defaults: defaults)
        try writer.refresh()
        let replacement = try JSONEncoder().encode(["B": position("B", 2)])
        defaults.set(replacement, forKey: positionsKey)
        try writer.commit()
        XCTAssertEqual(defaults.data(forKey: positionsKey), replacement)
    }

    func testFailedPageSaveLeavesLastSnapshotVisibleAndRetryPublishesOnce() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = position("A", 1), b = position("B", 2)
        await open().markViewed(a, expectedCollectionId: "A")
        let writer = PlayerViewingProgressStore(userDefaults: InterruptedDefaults(suiteName: suite)!)
        let before = await writer.progressSnapshot()
        let events = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .playerViewingProgressDidChange, object: nil, queue: nil
        ) { _ in events.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }
        await writer.markViewed(b, expectedCollectionId: "A")
        for reader in [writer, open()] {
            let after = await reader.progressSnapshot()
            XCTAssertEqual(after, before)
        }
        XCTAssertEqual(events.withLock { $0 }, 0)
        await writer.markViewed(b, expectedCollectionId: "A")
        let saved = await open().progressSnapshot()
        XCTAssertEqual(events.withLock { $0 }, 1)
        XCTAssertEqual(saved.progress(collectionId: "A"), a)
        XCTAssertEqual(saved.progress(collectionId: "B"), b)
        XCTAssertTrue(saved.recentContinueViewingProgresses.isEmpty)
    }

    func testCachedSnapshotTracksListOnlyAndPositionOnlyEditsAndOtherWriters() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = open()
        let a = position("A", 1), b = position("B", 2)
        await store.save(a)
        let initial = await store.progressSnapshot()
        XCTAssertTrue(initial.recentContinueViewingProgresses.isEmpty)

        await store.setContinueViewingCollectionId("A")
        let listed = await store.progressSnapshot()
        XCTAssertEqual(listed.recentContinueViewingProgresses, [a])

        await store.save(position("A", 19))
        let finished = await store.progressSnapshot()
        XCTAssertEqual(finished.percentagesByCollectionId["A"], 100)
        XCTAssertEqual(finished.viewedToEndCollectionIds, ["A"])
        XCTAssertTrue(finished.recentContinueViewingProgresses.isEmpty)

        await open().markViewed(b, expectedCollectionId: "B")
        let refreshed = await store.progressSnapshot()
        XCTAssertEqual(refreshed.progress(collectionId: "B"), b)
        XCTAssertEqual(refreshed.recentContinueViewingProgresses, [b])
    }

    func testCachedSnapshotRechecksTimestampsAfterClockCorrection() async {
        defer {
            PlayerSyncLogicalClock.resetForTesting()
            defaults.removePersistentDomain(forName: suite)
        }
        let store = open()
        let a = position("A", 1)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(a.updatedAt)
        await store.markViewed(a, expectedCollectionId: "A")
        let before = await store.progressSnapshot()
        XCTAssertEqual(before.recentContinueViewingProgresses, [a])

        PlayerSyncTimestampPolicy.setCurrentDateForTesting(
            a.updatedAt.addingTimeInterval(-PlayerSyncTimestampPolicy.maximumFutureSkew - 1)
        )
        let corrected = await store.progressSnapshot()
        XCTAssertEqual(corrected.progress(collectionId: "A")?.updatedAt, .distantPast)
        XCTAssertEqual(corrected.recentContinueViewingProgresses.first?.updatedAt, .distantPast)
    }

    func testViewingBatchPublishesSuccessfulListOnceAfterFailedPositionWrite() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = position("A", 1), b = position("B", 2)
        await open().save(a)
        let store = PlayerViewingProgressStore(userDefaults: InterruptedDefaults(suiteName: suite)!)
        let events = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .playerViewingProgressDidChange, object: nil, queue: nil
        ) { _ in events.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        let results = await store.mergeViewingBatch([
            .progress(try JSONEncoder().encode(["B": b])),
            .continueViewing(try JSONEncoder().encode(list(a)))
        ])
        XCTAssertThrowsError(try results[.viewingProgress]?.get())
        XCTAssertEqual(try results[.continueViewingState]?.get(), .localChanged)
        XCTAssertEqual(events.withLock { $0 }, 1)
        let saved = await open().progressSnapshot()
        XCTAssertNil(saved.progress(collectionId: "B"))
        XCTAssertEqual(saved.recentContinueViewingProgresses, [a])
    }

    func testPageTurnsReuseHistoryAndSyncReconstructsAllPositionsAndEarlierEntries() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = RecordingDefaults(domain: suite)
        var storage = ViewingStorage(defaults: recorder)
        try storage.refresh()
        let entries = (0..<200).map {
            PlayerContinueViewingEntry(
                collectionId: String($0), updatedAt: Date(timeIntervalSinceReferenceDate: Double($0 - 200))
            )
        }
        for entry in entries { storage.setProgress(position(entry.collectionId, 1), for: entry.collectionId) }
        var state = PlayerContinueViewingState(entries: entries).normalized()
        storage.setContinueViewing(state)
        try storage.commit()
        var history: Data?
        for index in 2...4 {
            defaults.set(index, forKey: "artworkCalibration")
            recorder.snapshots.removeAll()
            try storage.refresh()
            let next = position("199", index)
            state = state.applying(.init(collectionId: "199", updatedAt: next.updatedAt))
            storage.setProgress(next, for: "199")
            storage.setContinueViewing(state)
            try storage.commit()
            XCTAssertEqual(recorder.snapshots.count, 1)
            let bytes = try XCTUnwrap(defaults.data(forKey: ViewingStorage.commitKey))
            let commit = try PropertyListDecoder().decode(ViewingStorage.Commit.self, from: bytes)
            XCTAssertEqual(commit.current, next)
            if let history { XCTAssertEqual(commit.history, history) }
            history = commit.history
        }
        let reader = open()
        let positions = try await reader.cloudProgressData(ifDifferentFrom: nil)
        let recent = try await reader.cloudContinueViewingStateData(ifDifferentFrom: nil)
        XCTAssertEqual(try JSONDecoder().decode(ViewingStorage.Records.self, from: XCTUnwrap(positions)), storage.progress)
        XCTAssertEqual(try JSONDecoder().decode(PlayerContinueViewingState.self, from: XCTUnwrap(recent)), state)
    }

    func testDamagedHistoryBlocksEditsAndUploadsUntilRestored() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = position("A", 1)
        let store = open()
        defaults.set(try JSONEncoder().encode(["A": a]), forKey: positionsKey)
        defaults.set(try JSONEncoder().encode(list(a)), forKey: listKey)
        for key in [positionsKey, ViewingStorage.commitKey] {
            let original = try XCTUnwrap(defaults.data(forKey: key))
            let damaged = Data(original.dropLast())
            defaults.set(damaged, forKey: key)
            for reader in [store, open()] {
                await reader.markViewed(position("C", 3), expectedCollectionId: "C")
                let progress = await reader.syncedProgressData()
                let recent = await reader.syncedContinueViewingStateData()
                XCTAssertNil(progress)
                XCTAssertNil(recent)
                XCTAssertEqual(defaults.data(forKey: key), damaged)
            }
            defaults.set(original, forKey: key)
            let restored = await store.progressSnapshot()
            XCTAssertEqual(restored.recentContinueViewingProgresses, [a])
            XCTAssertNil(restored.progress(collectionId: "C"))
        }
    }

    func testInvalidLegacyListDoesNotBlockMigrationOfPositionsOrNewEdits() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = position("A", 1), b = position("B", 2)
        defaults.set(try JSONEncoder().encode(["A": a]), forKey: positionsKey)
        defaults.set(Data("invalid".utf8), forKey: listKey)
        await open().markViewed(b, expectedCollectionId: "B")
        let snapshot = await open().progressSnapshot()
        XCTAssertEqual(snapshot.progress(collectionId: "A"), a)
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [b])
    }

    func testCachedRemovalRemainsClockFloorAfterDiscardedRemoteClearAndClockCorrection() async throws {
        PlayerSyncLogicalClock.resetForTesting()
        defer {
            PlayerSyncLogicalClock.resetForTesting()
            defaults.removePersistentDomain(forName: suite)
        }
        let now = Date(timeIntervalSinceReferenceDate: 500_000)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let removedAt = now.addingTimeInterval(3_600)
        let local = PlayerContinueViewingState(entries: [
            .init(collectionId: "A", updatedAt: removedAt, isRemoved: true),
            .init(collectionId: "B", updatedAt: now)
        ], earlierRemovals: ["old": .distantFuture])
        defaults.set(try JSONEncoder().encode(local), forKey: listKey)
        let store = open()
        let nearLimit = now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew - 60)
        let clear = PlayerContinueViewingState(entries: [], updatedAt: nearLimit)
        _ = await store.mergeSyncedContinueViewingStateData(try JSONEncoder().encode(clear))
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(-300))
        await store.setContinueViewingCollectionId("A")
        let payload = await open().syncedContinueViewingStateData()
        let state = try JSONDecoder().decode(PlayerContinueViewingState.self, from: XCTUnwrap(payload))
        let entry = try XCTUnwrap(state.entry(for: "A"))
        XCTAssertFalse(entry.isRemoved)
        XCTAssertGreaterThan(entry.updatedAt, removedAt)
        XCTAssertEqual(state.entry(for: "old")?.updatedAt, .distantPast)
    }
}
