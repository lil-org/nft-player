import Foundation
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class ViewingStorageBudgetTests: XCTestCase {
    private let suite = UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    private func open() -> PlayerViewingProgressStore {
        PlayerViewingProgressStore(userDefaults: UserDefaults(suiteName: suite)!, budgetDomain: suite)
    }

    private func position(_ id: String, index: Int = 6) -> PlayerViewingProgress {
        .init(
            collectionId: id, collectionName: "Example Collection", tokenId: String(index),
            tokenIndex: index, tokenCount: 200, updatedAt: Date(timeIntervalSinceReferenceDate: Double(index))
        )
    }

    private var records: ViewingStorage.Records {
        Dictionary(uniqueKeysWithValues: (0..<500).map { index in
            let id = "0x0000000000000000000000000000000000000000-\(index)"
            return (id, position(id))
        })
    }

    func testBulkSyncLeavesRoomForANewPageAndBothSurviveRestart() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let occupied = Data(count: 875_000)
        defaults.set(occupied, forKey: "occupied")
        var expected = records
        let writer = open()
        _ = try await writer.mergeCloudProgressData(JSONEncoder().encode(expected))
        let next = position("next", index: 1)
        await writer.markViewed(next, expectedCollectionId: next.collectionId)
        expected[next.collectionId] = next
        let restored = open()
        let payload = try await restored.cloudProgressData(ifDifferentFrom: nil)
        XCTAssertEqual(try JSONDecoder().decode(ViewingStorage.Records.self, from: XCTUnwrap(payload)), expected)
        let snapshot = await restored.progressSnapshot()
        XCTAssertEqual(snapshot.recentContinueViewingProgresses, [next])
        XCTAssertEqual(defaults.data(forKey: "occupied"), occupied)
        let domain = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        let bytes = try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0)
        XCTAssertLessThan(bytes.count, 1_000_000)
    }

    func testDeferredMigrationKeepsLegacyDataReadableAndRetriesWhenSpaceReturns() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = PlayerSyncDomain.viewingProgress.key
        let original = try JSONEncoder().encode(records)
        defaults.set(original, forKey: key)
        defaults.set(Data(count: 999_000 - original.count), forKey: "occupied")
        let store = open()
        let prior = await store.progressSnapshot()
        XCTAssertEqual(prior.percentagesByCollectionId.count, 500)
        XCTAssertNil(defaults.object(forKey: ViewingStorage.commitKey))
        XCTAssertEqual(defaults.data(forKey: key), original)
        defaults.removeObject(forKey: "occupied")
        let migrated = await store.progressSnapshot()
        XCTAssertEqual(migrated, prior)
        XCTAssertNil(defaults.object(forKey: key))
        let restarted = await open().progressSnapshot()
        XCTAssertEqual(restarted, prior)
    }
}
