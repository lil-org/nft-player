import UIKit
import XCTest
@_spi(Testing) import PlayerSync
@testable import nft_player_ios

nonisolated final class PlayerBackgroundSyncCoordinatorTests: XCTestCase {}

@MainActor
extension PlayerBackgroundSyncCoordinatorTests {
    func testReplacementIgnoresStaleCallbacksAndEndsEachTaskOnlyOnce() throws {
        let coordinator = PlayerBackgroundSyncCoordinator()
        let task = UIBackgroundTaskIdentifier(rawValue: 1)
        var ended = [UIBackgroundTaskIdentifier]()

        typealias Callback = PlayerBackgroundSyncCoordinator.Completion
        func flush() throws -> (expire: Callback, complete: Callback) {
            var expire: Callback?
            var complete: Callback?
            coordinator.flush(
                beginTask: {
                    expire = $0
                    return task
                },
                endTask: { ended.append($0) },
                sync: { complete = $0 }
            )
            return try (XCTUnwrap(expire), XCTUnwrap(complete))
        }

        let first = try flush()
        XCTAssertTrue(ended.isEmpty)
        let second = try flush()
        XCTAssertEqual(ended, [task])
        first.expire()
        first.complete()
        XCTAssertEqual(ended, [task])
        second.expire()
        second.complete()
        XCTAssertEqual(ended, [task, task])

        let third = try flush()
        third.complete()
        third.expire()
        XCTAssertEqual(ended, [task, task, task])
    }

    func testFlushStillRunsWhenBackgroundTimeIsUnavailable() {
        let coordinator = PlayerBackgroundSyncCoordinator()
        var flushed = false
        coordinator.flush(
            beginTask: { _ in .invalid },
            endTask: { _ in XCTFail("Cannot end an invalid background task") },
            sync: { finish in
                flushed = true
                finish()
            }
        )
        XCTAssertTrue(flushed)
    }
}
