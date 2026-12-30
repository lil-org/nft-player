import Foundation
import PlayerMedia
import XCTest

@MainActor
final class PlayerMediaRecoverySessionTests: XCTestCase {
    private typealias Session = PlayerMediaRecoverySession
    private typealias Revision = PlayerMediaFileRevision

    @MainActor
    private final class Presenter: PlayerMediaRecoveryPresenter {
        enum Event: Equatable {
            case file(Revision, replacingFailed: Bool)
            case fallback(PlayerMediaPresentation.Fallback)
            case retry(Session.RetryPresentation)
            case waiting, retrying, previewUnavailable, interruption
        }

        let prepared = XCTestExpectation(description: "Media file prepared")
        var events = [Event]()
        var fallbackID: UUID?
        var retryID: UUID?

        init(_ session: Session, selecting selection: PlayerMediaSelection, cacheOnly: Bool = false) {
            session.presenter = self
            session.select(selection, cacheOnly: cacheOnly)
        }

        func prepareMediaFile(_ revision: Revision, replacingFailed: Bool) {
            events.append(.file(revision, replacingFailed: replacingFailed))
            prepared.fulfill()
        }

        func showMediaFallback(_ fallback: PlayerMediaPresentation.Fallback, id: UUID) {
            fallbackID = id
            events.append(.fallback(fallback))
        }

        func showMediaRetry(_ id: UUID, presentation: Session.RetryPresentation) {
            retryID = id
            events.append(.retry(presentation))
        }

        func waitForMediaFile() { events.append(.waiting) }
        func mediaWillRetry() { events.append(.retrying) }
        func mediaPreviewUnavailable() { events.append(.previewUnavailable) }
        func resolveMediaInterruption() { events.append(.interruption) }
    }

    private let animation = PlayerMediaSelection(.init(
        collectionId: "art", tokenId: "0", tokenIndex: 0,
        media: .animatedImage(url: URL(string: "https://example.invalid/0.gif")!, fileExtension: "gif")
    ))
    private let document = PlayerMediaSelection(.init(
        collectionId: "art", tokenId: "1", tokenIndex: 1,
        media: .html(url: URL(string: "https://example.invalid/1.html")!, fileExtension: "html")
    ))
    private let local = URL(fileURLWithPath: "/cache/artwork")

    func testOnlyThePagerWaitsForThePlaybackWindow() async {
        for mode in [Session.Mode.pager, .externalDisplay, .desktop, .continuous] {
            var lookups = 0
            var downloads = 0
            let files = PlayerMediaFileResolver(
                knownFile: { _ in nil },
                existingFile: { [local] _ in lookups += 1; return local },
                file: { [local] _ in downloads += 1; return local }
            )
            let session = Session(files: files, mode: mode)
            let presenter = Presenter(session, selecting: animation)
            session.resolve()
            await fulfillment(of: [presenter.prepared], timeout: 2)
            XCTAssertEqual(lookups, mode == .pager ? 1 : 0)
            XCTAssertEqual(downloads, mode == .pager ? 0 : 1)
            XCTAssertEqual(presenter.events, [.file(.init(url: local, generation: nil), replacingFailed: false)])
        }
    }

    func testCacheOnlyPagerMissAllowsPlaybackWindowLookupOnActivation() async {
        for startsCached in [false, true] {
            var cached: URL? = startsCached ? local : nil
            let miss = expectation(description: "Cache-only lookup missed")
            var lookups = 0
            let files = PlayerMediaFileResolver(
                knownFile: { _ in cached },
                existingFile: { [local] _ in
                    lookups += 1
                    if lookups == 1 {
                        miss.fulfill()
                        return nil
                    }
                    return local
                },
                file: { _ in XCTFail("Unexpected download"); return nil }
            )
            let session = Session(files: files, mode: .pager)
            let presenter = Presenter(session, selecting: animation, cacheOnly: true)
            presenter.prepared.expectedFulfillmentCount = startsCached ? 2 : 1
            if startsCached {
                session.resolve()
                XCTAssertTrue(session.filePending)
                cached = nil
                session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
            } else {
                session.resolve(recheckingDisk: true)
            }
            XCTAssertTrue(session.isResolving)
            XCTAssertFalse(session.filePending)
            await fulfillment(of: [miss], timeout: 2)
            XCTAssertFalse(session.isResolving)
            XCTAssertFalse(session.filePending)

            session.select(animation)
            session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
            await fulfillment(of: [presenter.prepared], timeout: 2)
            XCTAssertEqual(lookups, 2)
        }
    }

    func testPagerReactivatesCancelledRetryAndRejectsTheFailedCopy() async throws {
        let started = expectation(description: "Manual download started")
        let cancelled = expectation(description: "Cancelled download returned")
        let miss = expectation(description: "Cache-only lookup missed")
        var pending: CheckedContinuation<URL?, Never>?
        var lookups = 0
        let files = PlayerMediaFileResolver(
            knownFile: { _ in nil }, generation: { _ in 1 },
            existingFile: { [local] _ in
                lookups += 1
                if lookups == 1 { miss.fulfill(); return nil }
                return local
            },
            file: { _ in
                let url = await withCheckedContinuation { pending = $0; started.fulfill() }
                XCTAssertTrue(Task.isCancelled)
                cancelled.fulfill()
                return url
            }
        )
        let session = Session(files: files, mode: .pager)
        let presenter = Presenter(session, selecting: document)
        let failed = PlayerMediaFileVersion(descriptor: document.descriptor, revision: .init(url: local, generation: 1))
        session.localFailure(failed, failure: .media())
        session.retry(try XCTUnwrap(presenter.retryID))
        await fulfillment(of: [started], timeout: 2)
        session.select(document, cacheOnly: true)
        XCTAssertFalse(session.isResolving)
        try XCTUnwrap(pending).resume(returning: nil)
        session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
        await fulfillment(of: [cancelled, miss], timeout: 2)

        session.select(document)
        session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
        await fulfillment(of: [presenter.prepared], timeout: 2)
        XCTAssertEqual(lookups, 2)
        XCTAssertTrue(session.filePending)
        XCTAssertEqual(session.playback.failedVersion, failed)
        XCTAssertEqual(presenter.events, [.retry(.standard), .retrying, .file(failed.revision, replacingFailed: false)])
        var result: Session.Playback.Replacement?
        session.replace(with: failed, isCurrent: { true }) { result = $0 }
        XCTAssertEqual(result, .unavailable)
    }

    func testReactivatedPagerRetryAcceptsLateWindowFailure() async throws {
        let waiting = expectation(description: "Playback window still pending")
        let failed = expectation(description: "Playback window failed")
        var windowFailure: PlayerMediaFileResolver.Failure?
        let files = PlayerMediaFileResolver(
            knownFile: { _ in nil }, existingFile: { _ in nil },
            file: { _ in XCTFail("Unexpected download"); return nil },
            windowFailure: { _ in
                if windowFailure == nil { waiting.fulfill() } else { failed.fulfill() }
                return windowFailure
            }
        )
        let session = Session(files: files, mode: .pager)
        let presenter = Presenter(session, selecting: document)
        session.fileUnavailable()
        let attempt = try XCTUnwrap(presenter.retryID)
        session.retry(attempt)
        XCTAssertFalse(session.canStartFileLookup)
        session.select(document, cacheOnly: true)
        session.select(document)
        session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertTrue(session.canStartFileLookup)
        XCTAssertEqual(presenter.events, [.retry(.standard), .retrying])

        windowFailure = .transport
        session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertNotEqual(presenter.retryID, attempt)
        XCTAssertEqual(presenter.events.last, .retry(.standard))
    }

    func testDesktopPreviewUsesNewGenerationButNeverStreamsUntilActivated() {
        let files = PlayerMediaFileResolver(
            knownFile: { [local] _ in local }, generation: { _ in 2 },
            existingFile: { _ in XCTFail("Unexpected lookup"); return nil },
            file: { _ in XCTFail("Preview downloaded a file"); return nil }
        )
        let session = Session(files: files, mode: .desktop)
        let presenter = Presenter(session, selecting: animation, cacheOnly: true)
        let old = PlayerMediaFileVersion(descriptor: animation.descriptor, revision: .init(url: local, generation: 1))
        let new = old.withGeneration(2)
        session.localFailure(old, failure: .media())
        session.finishPresentation(.presented(nil))
        session.localFailure(new, failure: .media())
        XCTAssertEqual(presenter.events, [.file(new.revision, replacingFailed: true), .previewUnavailable])
        session.select(animation)
        session.replacementUnavailable()
        XCTAssertEqual(presenter.events.last, .fallback(.image(animation.descriptor.url, adjacent: nil)))
    }

    func testRetryDiscardsOnlyTheFailedMediaVersionAndConsumesTheAttemptOnce() async throws {
        for mode in [Session.Mode.pager, .desktop, .continuous] {
            for failure in [PlayerMediaFailure.navigation, .media()] {
                let original = PlayerMediaFileVersion(
                    fileURL: local, descriptor: document.descriptor, fileSize: 77,
                    contentModificationDate: .distantPast, generation: 1
                )
                var discarded = [PlayerMediaFileVersion]()
                var downloads = 0
                let files = PlayerMediaFileResolver(
                    knownFile: { [local] _ in local }, generation: { _ in discarded.isEmpty ? 1 : 2 },
                    existingFile: { _ in XCTFail("Retry used the playback window"); return nil },
                    file: { [local] _ in downloads += 1; return local },
                    discardFile: { discarded.append($0) }
                )
                let session = Session(files: files, mode: mode)
                let presenter = Presenter(session, selecting: document)
                session.localFailure(original, failure: failure)
                let attempt = try XCTUnwrap(presenter.retryID)
                session.retry(attempt)
                session.retry(attempt)
                await fulfillment(of: [presenter.prepared], timeout: 2)
                let discard = failure != .navigation
                XCTAssertEqual(discarded, discard ? [original] : [])
                XCTAssertEqual(downloads, mode == .desktop && !discard ? 0 : 1)
                XCTAssertEqual(presenter.events, [
                    .retry(.standard), .retrying,
                    .file(original.withGeneration(discard ? 2 : 1).revision, replacingFailed: false)
                ])
            }
        }
    }

    func testPendingDownloadWinsOverFallbackFailureWithoutOfferingRetry() async throws {
        for mode in [Session.Mode.desktop, .continuous] {
            let files = PlayerMediaFileResolver(
                knownFile: { _ in nil }, existingFile: { _ in nil }, file: { [local] _ in local }
            )
            let session = Session(files: files, mode: mode)
            let presenter = Presenter(session, selecting: animation)
            session.fileUnavailable()
            let id = try XCTUnwrap(presenter.fallbackID)
            session.resolve()
            session.fallbackFailed(id)
            await fulfillment(of: [presenter.prepared], timeout: 2)
            XCTAssertFalse(session.fallbackPresented(id))
            XCTAssertEqual(presenter.events, [
                .fallback(.image(animation.descriptor.url, adjacent: nil)), .waiting,
                .file(.init(url: local, generation: nil), replacingFailed: false)
            ])
        }
    }

    func testPagerReacquiresAnEvictedMetadataReplacementOnlyOnce() async throws {
        var cached: URL? = local
        var downloads = 0
        let files = PlayerMediaFileResolver(
            knownFile: { _ in cached }, generation: { _ in 1 },
            existingFile: { _ in XCTFail("Eviction must bypass the window"); return nil },
            file: { [local] _ in downloads += 1; return local }
        )
        let session = Session(files: files, mode: .pager)
        let presenter = Presenter(session, selecting: animation)
        presenter.prepared.expectedFulfillmentCount = 2
        func version(_ size: Int) -> PlayerMediaFileVersion {
            .init(fileURL: local, descriptor: animation.descriptor, fileSize: size,
                  contentModificationDate: nil, generation: 1)
        }
        session.localFailure(version(1), failure: .media())
        session.fallbackFailed(try XCTUnwrap(presenter.fallbackID))
        XCTAssertFalse(session.filePending)
        let replacement = version(2)
        session.replace(with: replacement, isCurrent: { true }) { result in
            XCTAssertEqual(result, .play(replacement))
        }
        cached = nil
        session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
        await fulfillment(of: [presenter.prepared], timeout: 2)
        session.refreshPlaybackFile(onMissing: { _ in }, beforeLookup: {})
        XCTAssertEqual(downloads, 1)
        XCTAssertFalse(session.filePending)
        XCTAssertEqual(presenter.events.last, .fallback(.image(animation.descriptor.url, adjacent: nil)))
    }

    func testStreamErrorUsesTheNewRevisionAndCancelsStallVerification() async throws {
        let movie = PlayerMediaSelection(.init(
            collectionId: "art", tokenId: "2", tokenIndex: 2,
            media: .video(url: URL(string: "https://example.invalid/2.mp4")!, fileExtension: "mp4")
        ))
        let checking = expectation(description: "Stall is checking the cached video")
        let cancelled = expectation(description: "The error superseded the stall check")
        var verification: CheckedContinuation<URL?, Never>?
        var generation: UInt64 = 1
        let files = PlayerMediaFileResolver(
            knownFile: { [local] _ in local }, generation: { _ in generation },
            existingFile: { _ in
                let url = await withCheckedContinuation { verification = $0; checking.fulfill() }
                XCTAssertTrue(Task.isCancelled)
                cancelled.fulfill()
                return url
            },
            file: { _ in XCTFail("Unexpected video download"); return nil }
        )
        let session = Session(files: files, mode: .continuous, canReadVideo: { [local] in $0 == local })
        let presenter = Presenter(session, selecting: movie)
        presenter.prepared.expectedFulfillmentCount = 2
        session.fileUnavailable()
        let id = try XCTUnwrap(presenter.fallbackID)
        XCTAssertTrue(session.fallbackPresented(id))
        session.fallbackStalled(id, position: 2) { $0(2.5) }
        let stale = Revision(url: local, generation: 1)
        XCTAssertEqual(presenter.events.last, .file(stale, replacingFailed: false))
        session.handleVideoFile(.resolved(.init(descriptor: movie.descriptor, revision: stale))) { _ in
            XCTFail("The obsolete stall check replaced the video")
        }
        await fulfillment(of: [checking], timeout: 2)

        generation = 2
        session.fallbackFailed(id, position: 7)
        let current = Revision(url: local, generation: generation)
        XCTAssertEqual(presenter.events.last, .file(current, replacingFailed: false))
        var played: Revision?
        session.handleVideoFile(.resolved(.init(descriptor: movie.descriptor, revision: current))) {
            played = $0.revision
        }
        try XCTUnwrap(verification).resume(returning: local)
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(played, current)
        XCTAssertEqual(session.playback.startTime, 7)
    }

    func testChangingSelectionCancelsLookupReleasesLeaseAndRejectsOldCallbacks() async throws {
        let started = expectation(description: "Download started")
        let finished = expectation(description: "Cancelled download returned")
        var pending: CheckedContinuation<URL?, Never>?
        weak var lease: PlayerMediaFileLease?
        let files = PlayerMediaFileResolver(
            knownFile: { [local, document] item in item == document.descriptor ? local : nil },
            existingFile: { _ in nil },
            file: { _ in
                let result = await withCheckedContinuation { pending = $0; started.fulfill() }
                XCTAssertTrue(Task.isCancelled)
                finished.fulfill()
                return result
            },
            retainFile: { _ in
                let handle = PlayerMediaFileLease {}
                lease = handle
                return handle
            }
        )
        let session = Session(files: files, mode: .desktop)
        let presenter = Presenter(session, selecting: animation)
        session.fileUnavailable()
        let id = try XCTUnwrap(presenter.fallbackID)
        session.resolve()
        await fulfillment(of: [started], timeout: 2)
        session.select(animation)
        XCTAssertTrue(session.isResolving)
        XCTAssertNotNil(lease)
        session.select(document)
        XCTAssertFalse(session.isResolving)
        XCTAssertNil(lease)
        session.resolve()
        session.fallbackFailed(id)
        XCTAssertFalse(session.fallbackPresented(id))
        try XCTUnwrap(pending).resume(returning: nil)
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(presenter.events, [
            .fallback(.image(animation.descriptor.url, adjacent: nil)),
            .file(.init(url: local, generation: nil), replacingFailed: false)
        ])
        session.reset()
        XCTAssertNil(lease)
    }
}
