import Foundation
import PlayerMedia
import XCTest

@MainActor
final class PlayerMediaPlaybackTests: XCTestCase {
    private typealias Playback = PlayerMediaPlayback<Int>

    private final class VideoRenderer: PlayerVideoObserving {
        var observations = [Bool]()
        var failure: (@MainActor (PlayerVideoInterruption) -> Void)?
        var check: (@MainActor (TimeInterval?) -> Void)?
        var checkedPosition: TimeInterval?

        func observeVideoFailure(
            includingStalls: Bool, _ onFailure: @escaping @MainActor (PlayerVideoInterruption) -> Void
        ) {
            observations.append(includingStalls)
            failure = onFailure
        }

        func checkVideoStall(at position: TimeInterval, completion: @escaping @MainActor (TimeInterval?) -> Void) {
            checkedPosition = position
            check = completion
        }
    }

    private let url = URL(string: "https://cdn.lil.org/player/movie.mp4")!
    private var video: PlayerMediaSelection {
        .init(.init(collectionId: "video", tokenId: "0", tokenIndex: 0, media: .video(url: url, fileExtension: "mp4")))
    }

    private var animation: PlayerMediaSelection {
        let image = URL(string: "https://cdn.lil.org/player/image.gif")!
        return .init(.init(
            collectionId: "images", tokenId: "0", tokenIndex: 0, media: .animatedImage(url: image, fileExtension: "gif")
        ))
    }

    func testFailedFallbackOffersOneRetryUnlessAnotherFileIsPending() {
        for observation in [Playback.Observation.oneShot, .continuous] {
            for pending in [true, false] {
                let state = Playback(observation: observation)
                let action = state.recover(.local(1, failure: .media(), replacement: nil), for: animation)
                guard case let .fallback(id, fallback) = action else { return XCTFail("Expected a remote animation") }
                XCTAssertEqual(fallback, .image(animation.descriptor.url, adjacent: nil))
                XCTAssertEqual(state.recover(.fileUnavailable, for: animation), .ignore)
                var result = state.recover(.fallbackFailed(id, filePending: pending), for: animation)
                XCTAssertFalse(state.fallbackPresented(id))
                if pending {
                    XCTAssertEqual(result, .waitForFile)
                    XCTAssertEqual(state.recover(.fallbackFailed(id), for: animation), .ignore)
                    result = state.recover(.fileUnavailable, for: animation)
                }
                guard case let .retry(attempt) = result else { return XCTFail("Missing Retry") }
                XCTAssertEqual(state.recover(.fileUnavailable, for: animation), .ignore)
                XCTAssertEqual(state.recover(.fallbackFailed(id), for: animation), .ignore)
                XCTAssertTrue(state.retry(attempt) { XCTAssertEqual($0, 1) })
                XCTAssertFalse(state.retry(attempt))
            }
        }
    }

    func testArrivingFileWinsOverFailedFallbackAndInvalidatesRetry() {
        for pending in [true, false] {
            let state = Playback()
            guard case let .fallback(id, _) = state.recover(.fileUnavailable, for: animation) else {
                return XCTFail("Expected a remote animation")
            }
            let result = state.recover(.fallbackFailed(id, filePending: pending), for: animation)
            XCTAssertEqual(replacement(state, with: 2), .play(2))
            if case let .retry(attempt) = result { XCTAssertFalse(state.retry(attempt)) }
            XCTAssertEqual(state.recover(.fallbackFailed(id), for: animation), .ignore)
            XCTAssertEqual(state.source, .local)
        }
    }

    func testRecoveryPrefersANewerFileEvenForPreviewsAndProtectedDocuments() {
        let document = PlayerMediaSelection(.init(
            collectionId: "doc", tokenId: "0", tokenIndex: 0, media: .html(url: url, fileExtension: "html")
        ))
        let revision = PlayerMediaFileRevision(url: url, generation: 2)
        for policy in [Playback.LocalFailurePolicy.cacheOnly, .preferRetry, .allowFallback] {
            let state = Playback()
            let action = state.recover(.local(1, failure: .media(), replacement: revision, policy: policy), for: document)
            XCTAssertEqual(action, .replacement(revision))
            XCTAssertEqual(replacement(state, with: 2), .play(2))
            let failed = state.recover(.local(2, failure: .navigation, replacement: nil, policy: policy), for: document)
            XCTAssertNil(state.remoteID)
            if policy == .cacheOnly {
                XCTAssertEqual(failed, .ignore)
                XCTAssertEqual(state.source, .local)
            } else {
                guard case let .retry(attempt) = failed else { return XCTFail("Expected document retry") }
                XCTAssertTrue(state.retry(attempt) { XCTAssertNil($0) })
            }
        }
    }

    func testExplicitRetryCanRestartStreamButCannotReuseFailedFile() {
        for cached in [true, false] {
            let state = Playback()
            let result = state.recover(
                .local(1, failure: .media(position: 4), replacement: nil, policy: .preferRetry), for: video
            )
            guard case let .retry(id) = result else { return XCTFail("Expected retry with preview") }
            XCTAssertTrue(state.retry(id, waitingForFile: true) { XCTAssertEqual($0, 1) })
            if cached {
                XCTAssertEqual(replacement(state, with: 1), .unavailable)
                let next = state.recover(.replacementUnavailable(keepStream: false), for: video)
                guard case let .retry(attempt) = next else { return XCTFail("Replayed the failed copy") }
                XCTAssertNotEqual(attempt, id)
            } else {
                let next = state.recover(.fileUnavailable, for: video)
                guard case let .fallback(_, fallback) = next else { return XCTFail("Expected fallback on retry") }
                XCTAssertEqual(fallback, .video(url, startTime: 4))
            }
        }
    }

    func testFailedPreviewDefersStreamingUntilActivationRejectsTheCachedCopy() {
        let state = Playback()
        let preview = state.recover(
            .local(1, failure: .media(position: 3), replacement: nil, policy: .cacheOnly), for: video
        )
        XCTAssertEqual(preview, .ignore)
        XCTAssertNil(state.remoteID)
        XCTAssertEqual(replacement(state, with: 1), .ignore)
        let active = state.recover(.replacementUnavailable(keepStream: false), for: video)
        guard case let .fallback(_, fallback) = active else { return XCTFail("Expected stream after activation") }
        XCTAssertEqual(fallback, .video(url, startTime: 3))
    }

    func testStallRecoveryRespectsRendererLifetimeAndStreamErrorPosition() throws {
        for keepStream in [true, false] {
            let state = Playback()
            let id = try presentStream(state)
            state.interrupt(.init(position: 2, isStall: true), for: id) { $0(2.5) }
            XCTAssertEqual(state.recover(.fileUnavailable, for: video), .resolveInterruption)
            XCTAssertEqual(replacement(state, with: nil), .unavailable)
            let result = state.recover(.replacementUnavailable(keepStream: keepStream), for: video)
            guard case let .retry(attempt) = result else { return XCTFail("Missing stream retry") }
            XCTAssertEqual(state.interrupt(.init(position: 4, isStall: false), for: id), keepStream)
            XCTAssertEqual(state.retry(attempt), !keepStream)
            XCTAssertEqual(state.startTime, keepStream ? 4 : 2.5)
        }
    }

    func testStartupStallCanOfferRetryWhileTheSameStreamStarts() {
        let state = Playback()
        guard case let .fallback(id, _) = state.recover(.fileUnavailable, for: video) else {
            return XCTFail("Expected a stream")
        }
        guard case let .retry(attempt) = state.recover(.fallbackStalled(id), for: video) else {
            return XCTFail("Expected a startup retry")
        }
        XCTAssertEqual(state.recover(.fallbackStalled(id), for: video), .ignore)
        XCTAssertTrue(state.fallbackPresented(id))
        XCTAssertFalse(state.retry(attempt))
        XCTAssertEqual(state.recover(.fallbackStalled(id), for: video), .ignore)
        XCTAssertEqual(state.recover(.fallbackFailed(id), for: video), .ignore)
    }

    func testPresentedAnimationRechecksTheCacheOnceAndRejectsTheFailedCopy() {
        let state = Playback(observation: .continuous)
        let result = state.recover(.local(1, failure: .media(), replacement: nil), for: animation)
        guard case let .fallback(id, _) = result else { return XCTFail("Expected remote animation") }
        XCTAssertTrue(state.fallbackPresented(id))
        XCTAssertEqual(state.recover(.fallbackFailed(id), for: animation), .resolveInterruption)
        XCTAssertEqual(state.recover(.fallbackFailed(id), for: animation), .ignore)
        XCTAssertFalse(state.fallbackPresented(id))
        XCTAssertFalse(state.beginLocal(1))
        let unavailable = state.recover(.replacementUnavailable(keepStream: false), for: animation)
        guard case let .retry(attempt) = unavailable else { return XCTFail("Expected Retry") }
        XCTAssertTrue(state.retry(attempt, waitingForFile: true) { XCTAssertEqual($0, 1) })
        XCTAssertFalse(state.beginLocal(1))
        XCTAssertTrue(state.beginLocal(2))
        XCTAssertNil(state.failedVersion)
    }

    func testContinuousVideoWaitsForTheNextAvailabilityEventAfterAStreamError() throws {
        let state = Playback(observation: .continuous)
        let id = try presentStream(state)
        let stall = Playback.RecoveryEvent.fallbackStalled(id, position: 2, check: { $0(2) })
        XCTAssertEqual(state.recover(stall, for: video), .resolveInterruption)
        XCTAssertEqual(state.recover(.fallbackFailed(id, position: 4), for: video), .resolveInterruption)
        XCTAssertFalse(state.isStalled)
        XCTAssertEqual(state.recover(.fileUnavailable, for: video), .ignore)
        XCTAssertEqual(state.recover(.fallbackFailed(id), for: video), .ignore)
        XCTAssertEqual(replacement(state, with: 3), .play(3))
        XCTAssertEqual(state.startTime, 4)
    }

    private func presentStream(_ state: Playback) throws -> UUID {
        _ = state.beginFallback(video)
        let id = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.fallbackPresented(id))
        return id
    }

    private func replacement(_ state: Playback, with version: Int?) -> Playback.Replacement? {
        var result: Playback.Replacement?
        state.replace(with: version) { outcome in
            XCTAssertNil(result)
            result = outcome
        }
        return result
    }

    func testLocalVideoObservesOnlyErrorsAndRejectsCallbacksFromPreviousPlayback() throws {
        let state = Playback()
        let renderer = VideoRenderer()
        var events = [PlayerVideoInterruption]()
        state.observeVideo(on: renderer) { events.append($0) }
        let old = try XCTUnwrap(renderer.failure)
        _ = state.beginFallback(video)
        XCTAssertEqual(replacement(state, with: 2), .play(2))
        old(.init(position: 1, isStall: false))

        state.observeVideo(on: renderer) { events.append($0) }
        XCTAssertEqual(renderer.observations, [false, false])
        let current = try XCTUnwrap(renderer.failure)
        current(.init(position: 2, isStall: true))
        let error = PlayerVideoInterruption(position: 3, isStall: false)
        current(error)
        current(error)
        XCTAssertEqual(events, [error])
    }

    func testStreamStallRearmsErrorObservationAndRejectsLateConfirmation() throws {
        let state = Playback()
        let id = try presentStream(state)
        let renderer = VideoRenderer()
        var events = [PlayerVideoInterruption]()
        state.observeVideo(on: renderer) { events.append($0) }
        let stall = PlayerVideoInterruption(position: 2, isStall: true)
        try XCTUnwrap(renderer.failure)(stall)
        XCTAssertEqual(renderer.observations, [true, false])
        XCTAssertFalse(state.needsLocalPlayback)
        state.replace(with: 1) { _ in XCTFail("Accepted a superseded stall check") }
        XCTAssertEqual(renderer.checkedPosition, stall.position)
        let confirm = try XCTUnwrap(renderer.check)

        let error = PlayerVideoInterruption(position: 4.5, isStall: false)
        try XCTUnwrap(renderer.failure)(error)
        confirm(nil)
        XCTAssertEqual(events, [stall, error])
        XCTAssertEqual(state.source, .interrupted(id, error))
        XCTAssertTrue(state.needsLocalPlayback)
        XCTAssertEqual(replacement(state, with: 1), .play(1))
        XCTAssertEqual(state.startTime, error.position)
    }

    func testLocalRecoveryPrefersReplacementAndRetryDiscardsOnlyFailedMedia() {
        let state = Playback()
        let revision = PlayerMediaFileRevision(url: url, generation: 2)
        XCTAssertEqual(state.recover(
            .local(1, failure: .media(position: 3), replacement: revision, policy: .preferRetry), for: video
        ), .replacement(revision))
        XCTAssertEqual(replacement(state, with: 2), .play(2))
        let navigation = state.recover(.local(2, failure: .navigation, replacement: nil, policy: .preferRetry), for: video)
        guard case let .retry(reopen) = navigation else { return XCTFail("Expected wrapper retry") }
        var discards = [Int?]()
        state.retry(reopen) { discards.append($0) }
        XCTAssertEqual(discards, [nil])
        XCTAssertEqual(state.startTime, 3)

        let media = state.recover(.local(2, failure: .media(position: 5), replacement: nil), for: video)
        guard case let .fallback(id, fallback) = media else { return XCTFail("Expected stream") }
        XCTAssertEqual(fallback, .video(url, startTime: 5))
        guard case let .retry(retry) = state.recover(.fallbackFailed(id), for: video) else {
            return XCTFail("Expected Retry after both sources failed")
        }
        state.retry(retry) { discards.append($0) }
        state.retry(retry) { _ in XCTFail("Reused the discard request") }
        XCTAssertEqual(discards, [nil, 2])
        XCTAssertNil(state.failedVersion)
        XCTAssertEqual(state.startTime, 5)
        state.localPresented()
        XCTAssertEqual(state.startTime, 0)
    }

    func testRetryIsSingleUseAndCannotInterruptANewerPresentation() throws {
        let state = Playback()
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
        XCTAssertEqual(replacement(state, with: 2), .play(2))
        XCTAssertFalse(state.retry(current))
        state.localPresented()
        XCTAssertEqual(state.startTime, 0)
    }

    func testCacheWinsDuringStartupButNeverReplacesPresentedMedia() throws {
        let state = Playback()
        _ = state.beginFallback(video)
        let pending = try XCTUnwrap(state.remoteID)
        XCTAssertEqual(replacement(state, with: 1), .play(1))
        XCTAssertFalse(state.fallbackPresented(pending))

        let playing = try presentStream(state)
        XCTAssertEqual(replacement(state, with: 2), .ignore)
        XCTAssertFalse(state.interrupt(.init(position: 1, isStall: false), for: pending))
        XCTAssertEqual(state.source, .remote(playing))
    }

    func testFailureSkipsBadCopyAndRetainsPositionUntilReplacementPlays() throws {
        let state = Playback()
        state.localFailed(1, at: 4)
        XCTAssertEqual(state.beginFallback(video), .video(url, startTime: 4))
        let id = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.fallbackPresented(id))
        XCTAssertTrue(state.interrupt(.init(position: 5.5, isStall: false), for: id))
        XCTAssertEqual(replacement(state, with: 1), .unavailable)
        XCTAssertEqual(replacement(state, with: 2), .play(2))
        XCTAssertFalse(state.interrupt(.init(position: 12, isStall: false), for: id))
        XCTAssertEqual(replacement(state, with: 3), .play(3))
        XCTAssertEqual(state.startTime, 5.5)
        state.localPresented()
        XCTAssertEqual(state.startTime, 0)
    }

    func testNavigationRetriesOnceAfterRemotePlaybackAndRefreshOnlyResetsNavigation() throws {
        let state = Playback()
        state.navigationFailed(1)
        XCTAssertNil(state.versionToDiscard)
        _ = state.beginFallback(video)
        XCTAssertEqual(replacement(state, with: 1), .ignore)
        let first = try XCTUnwrap(state.remoteID)
        state.fallbackPresented(first)
        state.interrupt(.init(position: 2, isStall: true), for: first) { $0(2) }
        XCTAssertTrue(state.isStalled)
        XCTAssertEqual(replacement(state, with: 1), .play(1))

        state.navigationFailed(1)
        XCTAssertNil(state.versionToDiscard)
        let second = try presentStream(state)
        state.interrupt(.init(position: 3, isStall: false), for: second)
        XCTAssertEqual(replacement(state, with: 1), .unavailable)
        state.resetNavigationRetry()
        XCTAssertEqual(replacement(state, with: 1), .play(1))
        state.localFailed(1, at: .nan)
        state.resetNavigationRetry()
        XCTAssertEqual(replacement(state, with: 1), .ignore)
        XCTAssertEqual(state.startTime, 3)
        XCTAssertEqual(replacement(state, with: 2), .play(2))
    }

    func testFailedFallbackCannotConfirmOrEraseEarlierResumePosition() throws {
        let state = Playback()
        state.localFailed(1, at: 4)
        _ = state.beginFallback(video)
        let id = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.interrupt(.init(position: 0, isStall: false), for: id))
        XCTAssertFalse(state.fallbackPresented(id))
        XCTAssertEqual(replacement(state, with: 2), .play(2))
        XCTAssertEqual(state.startTime, 4)
    }

    func testVideoFailureBeforeConfirmationKeepsPositivePosition() throws {
        let state = Playback()
        _ = state.beginFallback(video)
        let id = try XCTUnwrap(state.remoteID)
        XCTAssertTrue(state.interrupt(.init(position: 2.5, isStall: false), for: id))
        XCTAssertFalse(state.fallbackPresented(id))
        XCTAssertEqual(replacement(state, with: 2), .play(2))
        XCTAssertEqual(state.startTime, 2.5)
    }

    func testRecoveredStallRetiresObserverAndLaterErrorOverridesStallCheck() throws {
        let state = Playback()
        let first = try presentStream(state)
        let stall = PlayerVideoInterruption(position: 2, isStall: true)
        XCTAssertTrue(state.interrupt(stall, for: first) { $0(nil) })
        XCTAssertEqual(replacement(state, with: 1), .resumed)
        XCTAssertFalse(state.interrupt(stall, for: first) { $0(2) })
        let second = try XCTUnwrap(state.remoteID)
        XCTAssertNotEqual(first, second)
        var confirm: (@MainActor (TimeInterval?) -> Void)?
        XCTAssertTrue(state.interrupt(stall, for: second) { confirm = $0 })
        state.replace(with: 1) { _ in XCTFail("A stale stall check selected a file") }
        XCTAssertTrue(state.interrupt(.init(position: 3, isStall: false), for: second))
        try XCTUnwrap(confirm)(nil)
        XCTAssertEqual(replacement(state, with: 1), .play(1))
        XCTAssertEqual(state.startTime, 3)
    }

    func testStaleMissingFileCannotCancelTheCurrentStallCheck() throws {
        for position: TimeInterval? in [nil, 2.5] {
            let state = Playback()
            let id = try presentStream(state)
            var checks = [@MainActor (TimeInterval?) -> Void]()
            state.interrupt(.init(position: 2, isStall: true), for: id) { checks.append($0) }
            let current: Int? = 1
            var results = [Playback.Replacement]()
            state.replace(with: 1, isCurrent: { current == 1 }) { results.append($0) }
            state.replace(with: nil, isCurrent: { current == nil }) { _ in XCTFail("Accepted a stale lookup") }
            XCTAssertEqual(checks.count, 1)
            try XCTUnwrap(checks.first)(position)
            XCTAssertEqual(results, [position == nil ? .resumed : .play(1)])
            XCTAssertEqual(state.startTime, position ?? 0)
        }
    }

    func testLateAvailabilityMissCannotConfirmOrSpendRetryForNewStallAtSamePosition() async throws {
        let state = Playback(observation: .continuous)
        state.localFailed(1)
        let id = try presentStream(state)
        let stall = PlayerVideoInterruption(position: 2, isStall: true)
        let checking = expectation(description: "Checking file availability for the first stall")
        let returned = expectation(description: "The old lookup returned a miss")
        var lookup: CheckedContinuation<Int?, Never>?
        var requests = 0
        let files = Playback.FileAccess(
            current: { nil },
            verify: {
                defer { returned.fulfill() }
                return await withCheckedContinuation {
                    lookup = $0
                    checking.fulfill()
                }
            },
            isReadable: { _ in false },
            request: { requests += 1; return true }
        )
        XCTAssertTrue(state.interrupt(stall, for: id) { _ in XCTFail("Confirmed the expired stall") })
        state.handleVideoFile(.available, using: files) { _ in XCTFail("Played a missing file") }
        await fulfillment(of: [checking], timeout: 2)
        XCTAssertTrue(state.interrupt(stall, for: id) { _ in XCTFail("An old miss confirmed the new stall") })
        try XCTUnwrap(lookup).resume(returning: nil)
        await fulfillment(of: [returned], timeout: 2)

        XCTAssertEqual(requests, 0)
        XCTAssertEqual(state.source, .interrupted(id, stall))
        state.handleVideoFile(.evicted, using: files) { _ in XCTFail("Played an evicted file") }
        XCTAssertEqual(requests, 1)
    }

    func testCurrentAvailabilityMissConfirmsStallAndRequestsMissingVideoOnce() async throws {
        let state = Playback(observation: .continuous)
        let id = try presentStream(state)
        let requested = expectation(description: "Reacquired the missing video")
        var checks = 0
        state.interrupt(.init(position: 2, isStall: true), for: id) { confirm in
            checks += 1
            confirm(2)
        }
        let files = Playback.FileAccess(
            current: { nil },
            verify: { nil },
            isReadable: { _ in false },
            request: { requested.fulfill(); return true }
        )
        state.handleVideoFile(.available, using: files) { _ in XCTFail("Played a missing file") }
        await fulfillment(of: [requested], timeout: 2)
        XCTAssertEqual(checks, 1)
        state.retryEvictedFile { XCTFail("Retried the same stall twice"); return true }
    }

    func testStartupStallsEachAllowOneEvictionRetryWithoutReplacingTheFallback() async throws {
        let state = Playback(observation: .continuous)
        state.localFailed(1, at: 4.25)
        _ = state.beginFallback(video)
        let id = try XCTUnwrap(state.remoteID)
        state.retryEvictedFile { XCTFail("Retried before the stream stalled"); return true }
        for _ in 0..<2 {
            let requested = expectation(description: "Reacquire the missing video")
            let files = Playback.FileAccess(
                current: { 1 },
                verify: { nil },
                isReadable: { _ in XCTFail("Tried the failed copy"); return false },
                request: { requested.fulfill(); return true }
            )
            XCTAssertTrue(state.interrupt(.init(position: 0, isStall: true), for: id) { _ in
                XCTFail("Checked a stream that has not started playing")
            })
            state.replace(with: 1, validating: files) { _ in XCTFail("Selected the failed copy") }
            await fulfillment(of: [requested], timeout: 2)
            state.retryEvictedFile { XCTFail("Retried twice for one stall"); return true }
            XCTAssertEqual(state.source, .fallback(id))
            XCTAssertEqual(state.startTime, 4.25)
        }
        XCTAssertTrue(state.fallbackPresented(id))
        XCTAssertEqual(replacement(state, with: 2), .ignore)
    }

    func testStreamingRetryExpiresWhenProgressResumesOrAnErrorArrives() throws {
        let state = Playback(observation: .continuous)
        let id = try presentStream(state)
        let stall = PlayerVideoInterruption(position: 2, isStall: true)
        state.interrupt(stall, for: id) { $0(2.5) }
        XCTAssertEqual(replacement(state, with: nil), .unavailable)
        let first = state.offerRetry(whileStreaming: true)
        XCTAssertTrue(state.resumeStream(insteadOfRetrying: first))
        XCTAssertFalse(state.retry(first))
        XCTAssertEqual(state.source, .remote(id))
        XCTAssertEqual(state.startTime, 0)

        state.interrupt(stall, for: id) { $0(3) }
        XCTAssertEqual(replacement(state, with: nil), .unavailable)
        let second = state.offerRetry(whileStreaming: true)
        XCTAssertTrue(state.interrupt(.init(position: 4, isStall: false), for: id))
        XCTAssertFalse(state.resumeStream(insteadOfRetrying: second))
        XCTAssertFalse(state.retry(second))
        XCTAssertEqual(state.startTime, 4)
    }

    func testFileChangeDuringConfirmationRechecksTheReplacementAndIgnoresDuplicateCallbacks() async throws {
        let state = Playback(observation: .continuous)
        let id = try presentStream(state)
        var current = 1
        var verified = [Int]()
        let files = Playback.FileAccess(
            current: { current },
            verify: { verified.append(current); return current },
            isReadable: { $0 == current },
            request: { XCTFail("Requested a file already on disk"); return false }
        )
        var checks = 0
        state.interrupt(.init(position: 1, isStall: true), for: id) { confirm in
            checks += 1
            if checks == 2 { current = 2 }
            confirm(TimeInterval(checks))
            confirm(nil)
        }
        let selected = expectation(description: "Selected the verified replacement")
        state.replace(with: 1, validating: files) { result in
            XCTAssertEqual(result, .play(2))
            selected.fulfill()
        }
        await fulfillment(of: [selected], timeout: 2)
        XCTAssertEqual(verified, [1, 2])
        XCTAssertEqual(checks, 4)
        XCTAssertEqual(state.startTime, 4)
    }

    func testResumptionDuringVerificationPreservesTheContinuousObserver() async throws {
        let state = Playback(observation: .continuous)
        let id = try presentStream(state)
        var verified = false
        let files = Playback.FileAccess(
            current: { 1 },
            verify: { verified = true; return 1 },
            isReadable: { _ in XCTFail("Replaced a playing stream"); return true },
            request: { XCTFail("Downloaded after playback resumed"); return false }
        )
        state.interrupt(.init(position: 2, isStall: true), for: id) { $0(verified ? nil : 2) }
        let resumed = expectation(description: "The stream resumed during the disk check")
        state.replace(with: 1, validating: files) { result in
            XCTAssertEqual(result, .resumed)
            resumed.fulfill()
        }
        await fulfillment(of: [resumed], timeout: 2)
        XCTAssertTrue(verified)
        XCTAssertEqual(state.source, .remote(id))
        XCTAssertTrue(state.interrupt(.init(position: 5, isStall: false), for: id))
        XCTAssertEqual(replacement(state, with: 1), .play(1))
        XCTAssertEqual(state.startTime, 5)
    }

    func testJoiningAPendingRequestPreservesOneEvictionRetry() throws {
        let state = Playback(observation: .continuous)
        let id = try presentStream(state)
        state.interrupt(.init(position: 2, isStall: false), for: id)
        var attempts = 0
        let files = Playback.FileAccess(
            current: { 1 },
            verify: { 1 },
            isReadable: { _ in false },
            request: { attempts += 1; return attempts > 1 }
        )
        state.replace(with: 1, validating: files) { _ in XCTFail("Selected an unreadable file") }
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(state.shouldRecheckDisk)
        state.replace(with: nil, validating: files) { _ in XCTFail("Selected a missing file") }
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(state.shouldRecheckDisk)
        state.retryEvictedFile { XCTFail("Started a second retry"); return true }
        XCTAssertEqual(replacement(state, with: 2), .play(2))
        XCTAssertEqual(state.startTime, 2)
    }

    func testMissingAndUnreadableCandidatesPreserveVerificationAfterEvictionRetry() async throws {
        let state = Playback(observation: .continuous)
        state.localFailed(1)
        let id = try presentStream(state)
        state.interrupt(.init(position: 4, isStall: false), for: id)
        state.retryEvictedFile { true }
        let checking = expectation(description: "Checking the failed copy")
        let selected = expectation(description: "Played the verified replacement")
        var lookup: CheckedContinuation<Int?, Never>?
        let files = Playback.FileAccess(
            current: { 3 },
            verify: {
                await withCheckedContinuation {
                    lookup = $0
                    checking.fulfill()
                }
            },
            isReadable: { $0 == 3 },
            request: { XCTFail("Spent the eviction retry twice"); return true }
        )
        state.replace(with: 1, validating: files) { result in
            XCTAssertEqual(result, .play(3))
            selected.fulfill()
        }
        await fulfillment(of: [checking], timeout: 2)
        for candidate: Int? in [nil, 2] {
            state.replace(with: candidate, validating: files) { _ in XCTFail("Selected an unusable file") }
        }
        try XCTUnwrap(lookup).resume(returning: 3)
        await fulfillment(of: [selected], timeout: 2)
        XCTAssertEqual(state.source, .local)
        XCTAssertEqual(state.startTime, 4)
    }

    func testRequestExpiringDuringVerificationCannotPlayOrRetry() async throws {
        for verified: Int? in [nil, 2] {
            let state = Playback(observation: .continuous)
            state.localFailed(1)
            let id = try presentStream(state)
            let error = PlayerVideoInterruption(position: 4, isStall: false)
            state.interrupt(error, for: id)
            var current = true
            let discarded = expectation(description: "Rechecked the request after disk verification")
            let files = Playback.FileAccess(
                current: { verified },
                verify: { current = false; return verified },
                isReadable: { _ in true },
                request: { XCTFail("Retried an expired request"); return true }
            )
            state.replace(with: 1, validating: files, isCurrent: {
                if !current { discarded.fulfill() }
                return current
            }) { _ in XCTFail("Accepted an expired verification") }
            await fulfillment(of: [discarded], timeout: 2)
            XCTAssertEqual(state.source, .interrupted(id, error))
            XCTAssertEqual(state.failedVersion, 1)
        }
    }

    func testRequestExpiringDuringFinalStallCheckCannotResolvePlayback() async throws {
        let state = Playback(observation: .continuous)
        let id = try presentStream(state)
        let stall = PlayerVideoInterruption(position: 2, isStall: true)
        var current = true
        var verified = false
        let files = Playback.FileAccess(
            current: { 1 },
            verify: { verified = true; return 1 },
            isReadable: { _ in true },
            request: { XCTFail("Retried an expired request"); return true }
        )
        let checking = expectation(description: "Confirming the stall after disk verification")
        var confirm: (@MainActor (TimeInterval?) -> Void)?
        state.interrupt(stall, for: id) { finish in
            guard verified else { return finish(2) }
            confirm = finish
            checking.fulfill()
        }
        state.replace(with: 1, validating: files, isCurrent: { current }) { _ in
            XCTFail("Accepted an expired stall check")
        }
        await fulfillment(of: [checking], timeout: 2)
        current = false
        try XCTUnwrap(confirm)(3)
        XCTAssertEqual(state.source, .interrupted(id, stall))
        XCTAssertEqual(state.startTime, 2)
    }

    func testFreshFileWinsWhileAnOlderFailedCopyIsBeingChecked() async throws {
        let state = Playback(observation: .continuous)
        state.localFailed(1)
        let id = try presentStream(state)
        state.interrupt(.init(position: 4, isStall: false), for: id)
        let checking = expectation(description: "Checking the failed copy")
        let returned = expectation(description: "The old check completed")
        var lookup: CheckedContinuation<Int?, Never>?
        let files = Playback.FileAccess(
            current: { 2 },
            verify: {
                defer { returned.fulfill() }
                return await withCheckedContinuation {
                    lookup = $0
                    checking.fulfill()
                }
            },
            isReadable: { $0 == 2 },
            request: { XCTFail("Retried after the replacement arrived"); return false }
        )
        state.replace(with: 1, validating: files) { _ in XCTFail("Selected the failed copy") }
        await fulfillment(of: [checking], timeout: 2)
        var selected: Playback.Replacement?
        state.replace(with: 2, validating: files) { selected = $0 }
        XCTAssertEqual(selected, .play(2))
        try XCTUnwrap(lookup).resume(returning: nil)
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(state.source, .local)
        XCTAssertEqual(state.startTime, 4)
    }

    func testNewStreamCancelsVerificationAndDiscardsTheLateResult() async throws {
        let state = Playback(observation: .continuous)
        let old = try presentStream(state)
        state.interrupt(.init(position: 1, isStall: true), for: old) { $0(1) }
        let checking = expectation(description: "Verifying the old file")
        let returned = expectation(description: "Cancelled verification returned")
        var lookup: CheckedContinuation<Int?, Never>?
        let files = Playback.FileAccess(
            current: { 1 },
            verify: {
                let file = await withCheckedContinuation {
                    lookup = $0
                    checking.fulfill()
                }
                XCTAssertTrue(Task.isCancelled)
                returned.fulfill()
                return file
            },
            isReadable: { _ in true },
            request: { XCTFail("Retried the old download"); return false }
        )
        state.replace(with: 1, validating: files) { _ in XCTFail("Accepted the old file") }
        await fulfillment(of: [checking], timeout: 2)
        let current = try presentStream(state)
        try XCTUnwrap(lookup).resume(returning: 1)
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(state.source, .remote(current))
        XCTAssertEqual(state.startTime, 0)
    }

    func testHTMLNeverCreatesRemotePlayback() {
        let state = Playback()
        let document = PlayerMediaDescriptor(
            collectionId: "doc", tokenId: "0", tokenIndex: 0, media: .html(url: url, fileExtension: "html")
        )
        XCTAssertEqual(state.beginFallback(.init(document)), .unavailable)
        XCTAssertEqual(state.source, .waitingForFile)
        XCTAssertNil(state.remoteID)
    }
}
