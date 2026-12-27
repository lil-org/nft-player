import Foundation
import os
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class ViewingQuarantineBudgetTests: XCTestCase {
    private nonisolated final class MeasuredDefaults: UserDefaults {
        let domain: String
        let peak: OSAllocatedUnfairLock<Int>

        init(domain: String, peak: OSAllocatedUnfairLock<Int>) {
            self.domain = domain
            self.peak = peak
            super.init(suiteName: domain)!
        }

        override func set(_ value: Any?, forKey key: String) {
            super.set(value, forKey: key)
            let snapshot = persistentDomain(forName: domain) ?? [:]
            let size = try? PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0).count
            peak.withLock { $0 = max($0, size ?? .max) }
        }
    }

    private let suite = UUID().uuidString
    private let peak = OSAllocatedUnfairLock(initialState: 0)

    private func open() -> PlayerViewingProgressStore {
        PlayerViewingProgressStore(userDefaults: MeasuredDefaults(domain: suite, peak: peak), budgetDomain: suite)
    }

    private func id(_ index: Int) -> String {
        "0x0000000000000000000000000000000000000000-\(index)"
    }

    private func positions(_ count: Int, future: Bool) -> ViewingStorage.Records {
        Dictionary(uniqueKeysWithValues: (0..<count).map { index in
            let record = PlayerViewingProgress(
                collectionId: id(index), collectionName: "Example Collection", tokenId: "6",
                tokenIndex: 6, tokenCount: 200,
                updatedAt: future ? Date.distantFuture.addingTimeInterval(-Double(index))
                    : Date(timeIntervalSinceReferenceDate: Double(index))
            )
            return (record.collectionId, record)
        })
    }

    private func rejectedList(_ count: Int) -> PlayerContinueViewingState {
        PlayerContinueViewingState(entries: (0..<count).map {
            .init(collectionId: id($0), updatedAt: Date.distantFuture.addingTimeInterval(-Double($0)),
                  isRemoved: $0.isMultiple(of: 2))
        }).normalized()
    }

    private func seed(_ store: PlayerViewingProgressStore, count: Int) async throws -> PlayerViewingProgress {
        let local = positions(count, future: false)
        let first = try XCTUnwrap(local[id(0)])
        let list = PlayerContinueViewingState(entries: [.init(collectionId: first.collectionId, updatedAt: first.updatedAt)])
        _ = try await store.mergeCloudProgressData(JSONEncoder().encode(local))
        _ = try await store.mergeCloudContinueViewingStateData(JSONEncoder().encode(list))
        return first
    }

    private func mergeRejections(_ store: PlayerViewingProgressStore, count: Int) async throws {
        let progress = try await store.mergeCloudProgressData(JSONEncoder().encode(positions(count, future: true)))
        let list = try await store.mergeCloudContinueViewingStateData(JSONEncoder().encode(rejectedList(count * 2)))
        XCTAssertEqual(progress, .remoteWasPartiallyUntrusted(localChanged: false))
        XCTAssertEqual(list, .remoteWasPartiallyUntrusted(localChanged: false))
    }

    private func assertRejections(
        _ store: PlayerViewingProgressStore, count: Int, local: PlayerViewingProgress, line: UInt = #line
    ) async throws {
        let snapshot = await store.progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [local], line: line)
        let progress = try await store.cloudProgressData(ifDifferentFrom: nil)
        let list = try await store.cloudContinueViewingStateData(ifDifferentFrom: nil)
        let decoded = try JSONDecoder().decode(ViewingStorage.Records.self, from: XCTUnwrap(progress))
        XCTAssertEqual(decoded, positions(count, future: true), line: line)
        let state = try JSONDecoder().decode(PlayerContinueViewingState.self, from: XCTUnwrap(list))
        XCTAssertEqual(state, rejectedList(count * 2), line: line)
    }

    func testLargeQuarantinesFitAlongsideSavedPositionsAtEveryWriteAndSurviveRestart() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let occupied = Data(count: 770_000)
        defaults.set(occupied, forKey: "occupied")
        let store = open()
        let local = try await seed(store, count: 500)
        try await mergeRejections(store, count: 500)

        let restarted = open()
        try await assertRejections(restarted, count: 500, local: local)
        let snapshot = await restarted.progressSnapshot()
        XCTAssertEqual(snapshot.percentagesByCollectionId.count, 500)
        XCTAssertEqual(defaults.data(forKey: "occupied"), occupied)
        XCTAssertGreaterThan(peak.withLock { $0 }, occupied.count)
        XCTAssertLessThan(peak.withLock { $0 }, 1_000_000)
    }

    func testLegacyQuarantineSurvivesRefusedClearAndMigratesOnRetry() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = try await seed(open(), count: 1)
        let positionKey = PlayerSyncDomain.viewingProgress.key + ".quarantinedRemote"
        let listKey = PlayerSyncDomain.continueViewingState.key + ".quarantinedRemoteEntries"
        let rawList = try JSONEncoder().encode(rejectedList(2).allEntries)
        defaults.set(try JSONEncoder().encode(positions(1, future: true)), forKey: positionKey)
        defaults.set(rawList, forKey: listKey)
        let store = open()
        try await assertRejections(store, count: 1, local: local)

        let snapshot = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        let size = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0).count
        defaults.set(Data(count: 999_930 - size), forKey: "occupied")
        let clear = try JSONEncoder().encode(PlayerContinueViewingState(entries: [], updatedAt: .distantFuture))
        do {
            _ = try await store.mergeCloudContinueViewingStateData(clear)
            XCTFail("The clear should have exceeded the defaults budget")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        XCTAssertEqual(defaults.data(forKey: listKey), rawList)
        try await assertRejections(store, count: 1, local: local)
        defaults.removeObject(forKey: "occupied")
        let result = try await store.mergeCloudContinueViewingStateData(clear)
        XCTAssertEqual(result, .remoteWasUntrusted(localChanged: false))
        XCTAssertNil(defaults.object(forKey: listKey))
        let restored = await open().progressSnapshot()
        XCTAssertEqual(restored.recentContinueViewingProgresses, [local])
    }

    func testFailedQuarantineWriteStillProtectsLocalEditsWhenTheSameVersionAgesIntoRange() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            PlayerSyncLogicalClock.resetForTesting()
        }
        let now = Date(timeIntervalSinceReferenceDate: 100)
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now)
        let store = open()
        let local = try await seed(store, count: 1)
        let future = now.addingTimeInterval(PlayerSyncTimestampPolicy.maximumFutureSkew + 1)
        let position = try JSONEncoder().encode([id(0): local.position.recorded(at: future)])
        let removal = try JSONEncoder().encode(PlayerContinueViewingState(entries: [
            .init(collectionId: id(0), updatedAt: future, isRemoved: true)
        ]))
        let domain = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        let size = try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0).count
        defaults.set(Data(count: 999_900 - size), forKey: "occupied")
        let firstPosition = try? await store.mergeCloudProgressData(position)
        let firstRemoval = try? await store.mergeCloudContinueViewingStateData(removal)
        XCTAssertNil(firstPosition)
        XCTAssertNil(firstRemoval)
        defaults.removeObject(forKey: "occupied")
        PlayerSyncTimestampPolicy.setCurrentDateForTesting(now.addingTimeInterval(2))
        _ = try await store.mergeCloudProgressData(position)
        _ = try await store.mergeCloudContinueViewingStateData(removal)
        let snapshot = await open().progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [local])
        XCTAssertEqual(snapshot.progress(collectionId: local.collectionId), local)
    }

    func testRejectedGrowthPreservesBothQuarantinesUntilRetryHasSpace() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let writer = open()
        let local = try await seed(writer, count: 1)
        try await mergeRejections(writer, count: 1)
        let snapshot = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        let size = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0).count
        defaults.set(Data(count: 999_500 - size), forKey: "occupied")

        let store = open()
        do {
            _ = try await store.mergeCloudProgressData(JSONEncoder().encode(positions(500, future: true)))
            XCTFail("Expected the progress quarantine to exceed the defaults budget")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        do {
            _ = try await store.mergeCloudContinueViewingStateData(JSONEncoder().encode(rejectedList(1_000)))
            XCTFail("Expected the Continue Viewing quarantine to exceed the defaults budget")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
        }
        try await assertRejections(store, count: 1, local: local)
        try await assertRejections(open(), count: 1, local: local)
        defaults.removeObject(forKey: "occupied")
        try await mergeRejections(store, count: 500)
        try await assertRejections(open(), count: 500, local: local)
        XCTAssertLessThan(peak.withLock { $0 }, 1_000_000)
    }
}
