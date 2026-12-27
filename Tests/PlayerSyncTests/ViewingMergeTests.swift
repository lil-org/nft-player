import Foundation
import XCTest
@_spi(Testing) @testable import PlayerSync

final class ViewingMergeTests: XCTestCase {
    private func entry(_ id: Int, at time: Int, removed: Bool = false) -> PlayerContinueViewingEntry {
        PlayerContinueViewingEntry(
            collectionId: String(id),
            updatedAt: Date(timeIntervalSinceReferenceDate: Double(time)),
            isRemoved: removed
        )
    }

    private var history: [PlayerContinueViewingEntry] {
        (0..<500).map { entry($0, at: $0, removed: !$0.isMultiple(of: 2)) }
    }

    func testApplyingEditsMatchesNormalizingTheFullHistory() {
        var records = history
        var state = PlayerContinueViewingState(entries: records).normalized()
        for edit in [
            entry(498, at: 501),
            entry(498, at: 501),
            entry(498, at: 500, removed: true),
            entry(498, at: 501, removed: true),
            entry(498, at: 501),
            entry(499, at: 502),
            entry(1, at: 503),
            entry(2, at: 504, removed: true),
            entry(500, at: 504),
            entry(501, at: 504, removed: true)
        ] {
            records.append(edit)
            state = state.applying(edit)
            let expected = PlayerContinueViewingState(entries: records).normalized()
            XCTAssertEqual(state, expected, "Applying \(edit)")
            XCTAssertEqual(state.entry(for: edit.collectionId), expected.entry(for: edit.collectionId))
        }
    }

    func testHiddenReopenAndRemovalReplaceThePreviousEditWithoutChangingVisibleEntries() {
        let initial = PlayerContinueViewingState(entries: history).normalized()
        let reopened = entry(1, at: 10)
        let removed = entry(2, at: 2, removed: true)
        let state = initial.applying(reopened).applying(removed)

        XCTAssertEqual(state.entries, initial.entries)
        XCTAssertEqual(state.entry(for: "1"), reopened)
        XCTAssertEqual(state.entry(for: "2"), removed)
        XCTAssertNil(state.entry(for: "missing"))
        XCTAssertEqual(state.earlierEntries["1"], reopened.updatedAt)
        XCTAssertNil(state.earlierRemovals["1"])
        XCTAssertEqual(state.earlierRemovals["2"], removed.updatedAt)
        XCTAssertNil(state.earlierEntries["2"])
        XCTAssertEqual(state.applying(entry(1, at: 9, removed: true)), state)
        XCTAssertEqual(state.applying(entry(2, at: 2)), state)
    }

    func testAllEntriesSortsBothHistoriesByTimeThenRemovalThenCollectionID() {
        let recent = Array(history.dropFirst(4)) + [entry(500, at: 500), entry(501, at: 501)]
        let tied = [
            entry(1, at: 3, removed: true), entry(3, at: 3, removed: true),
            entry(0, at: 3), entry(2, at: 3)
        ]
        let state = PlayerContinueViewingState(entries: Array(tied.reversed()) + recent).normalized()

        XCTAssertEqual(state.entries.count, 40)
        XCTAssertEqual(state.earlierEntries.count, 232)
        XCTAssertEqual(state.earlierRemovals.count, 230)
        XCTAssertEqual(state.allEntries, Array(recent.reversed()) + tied)
    }
}
