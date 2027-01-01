#if os(macOS) && !DEBUG
import Darwin
import Foundation
import XCTest
@_spi(Testing) @testable import PlayerSync

@MainActor
final class BookmarkPerformanceTests: XCTestCase {
    private func heapBytes() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    private func milliseconds() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }

    private func seed(_ count: Int, suite: String) throws {
        let records = Dictionary(uniqueKeysWithValues: (0..<count).map { index in
            let timestamp = Date(timeIntervalSinceReferenceDate: 760_000_000 + Double(index))
            return ("token-\(index)-000000000000", PlayerBookmark(
                bookmarkedAt: timestamp, updatedAt: timestamp.addingTimeInterval(1), isDeleted: index.isMultiple(of: 5)
            ))
        })
        let encoded = try JSONEncoder().encode(["collection": records])
        UserDefaults(suiteName: suite)!.set(encoded, forKey: PlayerSyncDomain.bookmarks.key)
    }

    private func run(_ count: Int, television: Bool) async throws {
        let suite = "BookmarkBenchmark-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try autoreleasepool { try seed(count, suite: suite) }
        let baseline = heapBytes()
        func open() -> PlayerBookmarksStore {
            if television {
                return PlayerBookmarksStore(
                    userDefaults: UserDefaults(suiteName: suite)!, overflowDirectory: root, budgetDomain: suite
                )
            }
            return PlayerBookmarksStore(
                userDefaults: UserDefaults(suiteName: suite)!, databaseURL: root.appendingPathComponent(BookmarkStorage.filename)
            )
        }
        let start = milliseconds()
        do {
            let store = open()
            try await store.prepareForSync()
        }
        let migrate = milliseconds() - start
        let restart = milliseconds()
        let store = open()
        let id = "token-1-000000000000"
        let present = try await store.readBookmark(collectionId: "collection", tokenId: id)
        let cold = milliseconds() - restart
        XCTAssertTrue(present)
        let openHeap = heapBytes()
        var timings = [Double]()
        var expected = true
        for i in 0..<24 {
            let start = milliseconds()
            let state = await store.toggleBookmark(collectionId: "collection", tokenId: id)
            let elapsed = milliseconds() - start
            expected.toggle()
            XCTAssertEqual(state, expected)
            if i >= 3 { timings.append(elapsed) }
        }
        timings.sort()
        let readStart = milliseconds()
        for _ in 0..<200 {
            let saved = try await store.readBookmark(collectionId: "collection", tokenId: id)
            XCTAssertEqual(saved, expected)
        }
        let perRead = (milliseconds() - readStart) / 200
        let editedHeap = heapBytes()
        print(String(
            format: "BOOKMARK_BENCH %@ n=%d import_ms=%.3f reopen_ms=%.3f edit_p50_ms=%.4f edit_p95_ms=%.4f "
                + "read_ms=%.4f heap_after_open_KiB=%d heap_after_edits_KiB=%d",
            television ? "overflow" : "standard", count, migrate, cold, timings[10], timings[19],
            perRead, (openHeap - baseline) / 1024, (editedHeap - baseline) / 1024
        ))
        let restored = try await open().readBookmark(collectionId: "collection", tokenId: id)
        XCTAssertEqual(restored, expected)
    }

    func testTimings() async throws {
        for count in [100, 10_000, 50_000] { try await run(count, television: false) }
        try await run(10_000, television: true)
    }
}
#endif
