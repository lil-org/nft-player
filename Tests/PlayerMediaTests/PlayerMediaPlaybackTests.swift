import Foundation
import PlayerMedia
import XCTest

final class PlayerMediaPlaybackTests: XCTestCase {
    private let url = URL(string: "https://cdn.lil.org/player/movie.mp4")!
    private var video: PlayerMediaSelection {
        .init(.init(collectionId: "video", tokenId: "0", tokenIndex: 0, media: .video(url: url, fileExtension: "mp4")))
    }

    func testRetryIsSingleUseAndCannotInterruptANewerPresentation() throws {
        var state = PlayerMediaPlayback<Int>()
        state.localFailed(1, at: 3)
        XCTAssertEqual(state.versionToDiscard, 1)
        _ = state.beginFallback(video)
        let remote = try XCTUnwrap(state.remoteID)
        let attempt = state.offerRetry()
        XCTAssertFalse(state.fallbackPresented(remote))
        XCTAssertTrue(state.retry(attempt))
        XCTAssertNil(state.versionToDiscard)
        XCTAssertFalse(state.retry(attempt))
        XCTAssertNil(state.failedVersion)
        XCTAssertEqual(state.startTime, 3)

        let older = state.offerRetry()
        let current = state.offerRetry()
        XCTAssertFalse(state.retry(older))
        XCTAssertEqual(state.beginLocal(2), .play)
        XCTAssertFalse(state.retry(current))
        state.localPresented()
        XCTAssertEqual(state.startTime, 0)
    }

    func testCacheWinsDuringStartupButNeverReplacesPresentedMedia() throws {
        var state = PlayerMediaPlayback<Int>()
        _ = state.beginFallback(video)
        let pending = try XCTUnwrap(state.remoteID)
        XCTAssertEqual(state.beginLocal(1), .play)
        XCTAssertFalse(state.fallbackPresented(pending))

        _ = state.beginFallback(video)
        let playing = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.fallbackPresented(playing))
        XCTAssertEqual(state.beginLocal(2), .keepRemote)
        XCTAssertFalse(state.interrupt(.init(position: 1, isStall: false), for: pending))
        XCTAssertEqual(state.source, .remote(playing))
    }

    func testFailureSkipsBadCopyAndRetainsPositionUntilReplacementPlays() throws {
        var state = PlayerMediaPlayback<Int>()
        state.localFailed(1, at: 4)
        XCTAssertEqual(state.beginFallback(video), .video(url, startTime: 4))
        let id = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.fallbackPresented(id))
        XCTAssertTrue(state.interrupt(.init(position: 5.5, isStall: false), for: id))
        XCTAssertEqual(state.beginLocal(1), .skipFailedVersion)
        XCTAssertEqual(state.beginLocal(2), .play)
        XCTAssertFalse(state.interrupt(.init(position: 12, isStall: false), for: id))
        XCTAssertEqual(state.beginLocal(3), .play)
        XCTAssertEqual(state.startTime, 5.5)
        state.localPresented()
        XCTAssertEqual(state.startTime, 0)
    }

    func testNavigationRetriesOnceAfterRemotePlaybackAndRefreshOnlyResetsNavigation() throws {
        var state = PlayerMediaPlayback<Int>()
        state.navigationFailed(1)
        XCTAssertNil(state.versionToDiscard)
        _ = state.beginFallback(video)
        XCTAssertEqual(state.beginLocal(1), .skipFailedVersion)
        let first = try XCTUnwrap(state.remoteID)
        state.fallbackPresented(first)
        state.interrupt(.init(position: 2, isStall: true), for: first)
        XCTAssertEqual(state.beginLocal(1), .checkStall(at: 2))
        XCTAssertEqual(state.resolveStall(at: 2), .play)

        state.navigationFailed(1)
        XCTAssertNil(state.versionToDiscard)
        _ = state.beginFallback(video)
        let second = try XCTUnwrap(state.remoteID)
        state.fallbackPresented(second)
        state.interrupt(.init(position: 3, isStall: false), for: second)
        XCTAssertEqual(state.beginLocal(1), .skipFailedVersion)
        state.resetNavigationRetry()
        XCTAssertEqual(state.beginLocal(1), .play)
        state.localFailed(1, at: .nan)
        state.resetNavigationRetry()
        XCTAssertEqual(state.beginLocal(1), .skipFailedVersion)
        XCTAssertEqual(state.startTime, 3)
        XCTAssertEqual(state.beginLocal(2), .play)
    }

    func testFailedFallbackCannotConfirmOrEraseEarlierResumePosition() throws {
        var state = PlayerMediaPlayback<Int>()
        state.localFailed(1, at: 4)
        _ = state.beginFallback(video)
        let id = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.interrupt(.init(position: 0, isStall: false), for: id))
        XCTAssertFalse(state.fallbackPresented(id))
        XCTAssertEqual(state.beginLocal(2), .play)
        XCTAssertEqual(state.startTime, 4)
    }

    func testVideoFailureBeforeConfirmationKeepsPositivePosition() throws {
        var state = PlayerMediaPlayback<Int>()
        _ = state.beginFallback(video)
        let id = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.interrupt(.init(position: 2.5, isStall: false), for: id))
        XCTAssertFalse(state.fallbackPresented(id))
        XCTAssertEqual(state.beginLocal(2), .play)
        XCTAssertEqual(state.startTime, 2.5)
    }

    func testRecoveredStallRetiresObserverAndLaterErrorOverridesStallCheck() throws {
        var state = PlayerMediaPlayback<Int>()
        _ = state.beginFallback(video)
        let first = try XCTUnwrap(state.remoteID)
        state.fallbackPresented(first)
        let stall = PlayerVideoInterruption(position: 2, isStall: true)
        XCTAssertTrue(state.interrupt(stall, for: first))
        XCTAssertEqual(state.beginLocal(1), .checkStall(at: 2))
        XCTAssertEqual(state.resolveStall(at: nil), .keepRemote)
        XCTAssertFalse(state.interrupt(stall, for: first))
        let second = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.interrupt(stall, for: second))
        XCTAssertEqual(state.beginLocal(1), .checkStall(at: 2))
        XCTAssertTrue(state.interrupt(.init(position: 3, isStall: false), for: second))
        XCTAssertEqual(state.resolveStall(at: nil), .play)
        XCTAssertEqual(state.startTime, 3)
    }

    func testHTMLNeverCreatesRemotePlayback() {
        var state = PlayerMediaPlayback<Int>()
        let document = PlayerMediaDescriptor(
            collectionId: "doc", tokenId: "0", tokenIndex: 0, media: .html(url: url, fileExtension: "html")
        )
        XCTAssertEqual(state.beginFallback(.init(document)), .unavailable)
        XCTAssertEqual(state.source, .waitingForFile)
        XCTAssertNil(state.remoteID)
    }
}
