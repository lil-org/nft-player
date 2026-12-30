import Foundation
import PlayerMedia
import XCTest

@MainActor
final class PlayerMediaPresentationTests: XCTestCase {
    func testFallbackResumesVideoAndKeepsProtectedHTMLLocal() {
        let url = URL(string: "https://cdn.lil.org/player/fixture")!
        func fallback(_ media: PlayerMediaDescriptor.Media) -> PlayerMediaPresentation.Fallback {
            let item = PlayerMediaDescriptor(collectionId: "fixture", tokenId: "0", tokenIndex: 0, media: media)
            return PlayerMediaPresentation.Fallback(.init(item), startTime: 3.5)
        }
        let video = fallback(.video(url: url, fileExtension: "mp4"))
        XCTAssertEqual(video, .video(url, startTime: 3.5))
        XCTAssertTrue(video.html.contains("currentTime = 3.5"))
        let document = fallback(.html(url: url, fileExtension: "html"))
        XCTAssertEqual(document, .unavailable)
        XCTAssertFalse(document.html.contains("fixture"))
    }

    func testFailedNavigationSkipsProbeAndRejectsLateSuccess() async {
        let presentation = PlayerMediaPresentation()
        let failed = expectation(description: "Navigation failed")
        presentation.check(loaded: false) {
            XCTFail("Probed an unloaded document")
            return .presented(nil)
        } completion: { outcome in
            XCTAssertEqual(outcome, .navigationFailed)
            failed.fulfill()
        }
        await fulfillment(of: [failed], timeout: 2)
        presentation.check { .presented(nil) } completion: { _ in XCTFail("Retried the failed document") }
        await Task.yield()
        XCTAssertFalse(presentation.isPresented)
    }

    func testNavigationDoesNotConfirmPresentationOrReplenishRecovery() async {
        let url = URL(fileURLWithPath: "/cache/0.gif")
        let item = PlayerMediaDescriptor(
            collectionId: "fixture", tokenId: "0", tokenIndex: 0,
            media: .animatedImage(url: url, fileExtension: "gif")
        )
        var downloads = 0
        let files = PlayerMediaFileResolver(
            knownFile: { _ in nil }, existingFile: { _ in nil },
            file: { _ in downloads += 1; return url }
        )
        func resolve(_ expected: PlayerMediaFileResolver.Outcome) async {
            let resolved = expectation(description: "Resolved file")
            files.resolve(item, policy: .download) { actual in
                XCTAssertEqual(actual, expected)
                resolved.fulfill()
            }
            await fulfillment(of: [resolved], timeout: 2)
        }
        await resolve(.ready(.init(url: url, generation: nil)))
        await resolve(.ready(.init(url: url, generation: nil)))
        let failed = expectation(description: "Image failed to decode")
        let presentation = PlayerMediaPresentation()
        presentation.check {
            await PlayerMediaPresentation.poll(kind: .image, expectedURL: url) { _ in "failed" }
        } completion: { outcome in
            XCTAssertEqual(outcome, .failed)
            XCTAssertEqual(outcome.failure, .media())
            files.finishPresentation(outcome, for: item)
            failed.fulfill()
        }
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertFalse(presentation.isPresented)
        let other = PlayerMediaDescriptor(collectionId: "other", tokenId: "0", tokenIndex: 0, media: item.media)
        files.finishPresentation(.presented(nil), for: other)
        files.finishPresentation(.stale, for: item)
        await resolve(.failed(.retryExhausted))
        XCTAssertEqual(downloads, 2)
    }

    func testInconclusiveChecksAreBoundedAndShared() async {
        let presentation = PlayerMediaPresentation()
        let failed = expectation(description: "Readiness exhausted")
        var checks = 0
        for _ in 0..<2 {
            presentation.check {
                let url = URL(fileURLWithPath: "/current.gif")
                return await PlayerMediaPresentation.poll(kind: .image, expectedURL: url) { _ in
                    checks += 1
                    return nil
                }
            } completion: { outcome in
                XCTAssertEqual(outcome.failure, .navigation)
                failed.fulfill()
            }
        }
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertEqual(checks, 4)
        XCTAssertFalse(presentation.isPresented)
    }

    func testLateDecodeGetsOneBoundedWait() async {
        var checks = 0
        let outcome = await PlayerMediaPresentation.poll(kind: .image, expectedURL: nil) { _ in
            checks += 1
            return checks <= 3 ? "pending" : "decoding"
        }
        XCTAssertEqual(outcome.failure, .navigation)
        XCTAssertEqual(checks, 7)
    }

    func testExplicitDecodeRejectionAfterPendingChecksIsAMediaFailure() async {
        var checks = 0
        let outcome = await PlayerMediaPresentation.poll(kind: .image, expectedURL: nil) { _ in
            checks += 1
            return checks == 1 ? "decoding" : "failed"
        }
        XCTAssertEqual(outcome.failure, .media())
        XCTAssertEqual(checks, 2)
    }

    func testStaleDocumentDoesNotConsumeTheCurrentPresentation() async {
        let presentation = PlayerMediaPresentation()
        let stale = expectation(description: "Wrong URL")
        let presented = expectation(description: "Current URL")
        let url = URL(fileURLWithPath: "/current.gif")
        presentation.check {
            defer { stale.fulfill() }
            return await PlayerMediaPresentation.poll(kind: .image, expectedURL: url) { _ in "stale" }
        } completion: { _ in XCTFail("Stale result delivered") }
        await fulfillment(of: [stale], timeout: 2)
        XCTAssertFalse(presentation.isPresented)
        presentation.check {
            await PlayerMediaPresentation.poll(kind: .image, expectedURL: url) { _ in "loaded" }
        } completion: { outcome in
            XCTAssertEqual(outcome, .presented(nil))
            presented.fulfill()
        }
        await fulfillment(of: [presented], timeout: 2)
        XCTAssertTrue(presentation.isPresented)
    }

    func testReleasingDocumentDiscardsSuspendedProbe() async throws {
        var presentation: PlayerMediaPresentation? = PlayerMediaPresentation()
        var result: CheckedContinuation<PlayerMediaPresentation.Outcome, Never>?
        let checking = expectation(description: "Checking old document")
        let returned = expectation(description: "Old evaluation returned")
        presentation?.check {
            defer { returned.fulfill() }
            let outcome = await withCheckedContinuation {
                result = $0
                checking.fulfill()
            }
            XCTAssertTrue(Task.isCancelled)
            return outcome
        } completion: { _ in XCTFail("Retired document reported readiness") }
        await fulfillment(of: [checking], timeout: 2)
        presentation = nil
        try XCTUnwrap(result).resume(returning: .presented(nil))
        await fulfillment(of: [returned], timeout: 2)
    }
}
