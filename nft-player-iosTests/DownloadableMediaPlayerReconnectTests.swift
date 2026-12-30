#if DEBUG
import Foundation
import UIKit
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest
@testable import nft_player_ios

@MainActor
extension DownloadableMediaCacheTests {
    func testReconnectedHTMLLoadReacquiresFileEvictedBeforePresentation() async throws {
        try await checkReconnectedFileEviction(.beforePresentation, in: playerHTMLWindow())
    }

    func testReconnectedHTMLLoadReacquiresFileEvictedDuringFirstMetadataRead() async throws {
        try await checkReconnectedFileEviction(.firstRead, in: playerHTMLWindow())
    }

    func testReconnectedHTMLLoadOffersRetryIfReplacementAlsoDisappears() async throws {
        try await checkReconnectedFileEviction(.bothReads, in: playerHTMLWindow())
    }

    private func gifData() throws -> Data {
        try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
    }

    func testReconnectedGIFReacquiresEvictedFileOnlyOnceAfterFallbackFails() async throws {
        let gif = try gifData()
        try await checkReconnectedFileEviction(.firstRead, in: playerGIFWindow(), mediaData: gif)
        try await checkReconnectedFileEviction(.bothReads, in: playerGIFWindow(), mediaData: gif)
    }

    func testReconnectedVideoReacquiresEvictedFileOnlyOnceAfterFallbackFails() async throws {
        let video = try await PlayerVideoFixture.make()
        try await checkReconnectedFileEviction(.firstRead, in: playerVideoWindow(), mediaData: video)
        try await checkReconnectedFileEviction(.bothReads, in: playerVideoWindow(), mediaData: video)
    }

    func testGIFReconnectWhileRemoteFallbackIsPending() async throws {
        try await checkPendingFallback(in: playerGIFWindow(), data: gifData())
    }

    func testVideoReconnectWhileRemoteFallbackIsPending() async throws {
        let video = try await PlayerVideoFixture.make()
        try await checkPendingFallback(in: playerVideoWindow(), data: video)
    }

    private enum PendingFallbackOutcome: CaseIterable {
        case localRecovery, remotePlayback, bothFail, remoteAfterReplacementFailure
    }

    private func checkPendingFallback(in window: PlayerDownloadableMediaWindow, data: Data) async throws {
        for outcome in PendingFallbackOutcome.allCases {
            let network = PlayerMediaNetwork()
            let fixture = try makeControlledCacheFixture(network: network)
            let item = window.currentDescriptor
            let renderer = PageMediaRendererSpy()
            let gate = ControlledDownloadableMediaAsyncGate()
            addTeardownBlock { await gate.resume() }
            let read = expectation(description: "First metadata read completed")
            var firstRead = true
            let player = mediaPlayer(cache: fixture.cache, renderer: renderer) { url, descriptor in
                if firstRead {
                    firstRead = false
                    await gate.pause()
                    XCTAssertEqual(Task.isCancelled, outcome == .remotePlayback)
                    do { try FileManager.default.removeItem(at: url) }
                    catch { XCTFail(error.localizedDescription) }
                    read.fulfill()
                }
                return await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
            }
            defer { player.clear() }
            func transfer(_ index: Int) async throws -> UUID {
                try await waitForControlledEvent("Transfer \(index) for \(outcome)") {
                    await fixture.downloader.waitForStartedRequestCount(index + 1)
                }
                return await fixture.downloader.startedRequest(at: index).id
            }

            let fallback = expectation(description: "Remote fallback requested")
            renderer.onInlineContent = { fallback.fulfill() }
            fixture.cache.prepareWindow(window, ownerId: UUID())
            player.render(.downloadable(.init(item)))
            let initial = try await transfer(0)
            await fixture.downloader.fail(requestID: initial)
            await fulfillment(of: [fallback], timeout: 3)
            let remote = try XCTUnwrap(renderer.inlineContents.first)
            network.updatePath(status: .satisfied, restricted: true)
            let reconnected = try await transfer(1)
            let saved = await fixture.downloader.succeed(requestID: reconnected, data: data)
            XCTAssertTrue(saved)
            try await waitForControlledEvent("Reconnected metadata read") { await gate.waitUntilPaused() }

            switch outcome {
            case .localRecovery, .bothFail:
                await remote.fail()
            case .remotePlayback:
                let accepted = await remote.succeed()
                XCTAssertTrue(accepted)
            case .remoteAfterReplacementFailure:
                break
            }
            XCTAssertNil(renderer.retry)
            await gate.resume()
            await fulfillment(of: [read], timeout: 3)
            if outcome != .remotePlayback {
                let replacement = try await transfer(2)
                XCTAssertNil(renderer.retry)
                if outcome == .localRecovery {
                    let rendered = expectation(description: "Replacement rendered")
                    renderer.onLocalContent = { rendered.fulfill() }
                    let restored = await fixture.downloader.succeed(requestID: replacement, data: data)
                    XCTAssertTrue(restored)
                    await fulfillment(of: [rendered], timeout: 3)
                    let accepted = await renderer.localContents.last?.succeed()
                    XCTAssertEqual(accepted, true)
                } else {
                    await fixture.downloader.fail(requestID: replacement)
                    if outcome == .bothFail {
                        try await waitForControlledEvent("Retry after both failures") { @MainActor in
                            while renderer.retry == nil {
                                try Task.checkCancellation()
                                await Task.yield()
                            }
                        }
                    } else {
                        try await waitForDownloadToFinish(item, in: fixture.cache)
                        let accepted = await remote.succeed()
                        XCTAssertTrue(accepted)
                    }
                }
            }
            let snapshot = await fixture.downloader.snapshot()
            XCTAssertEqual(snapshot.startedRequestIDs.count, outcome == .remotePlayback ? 2 : 3)
            XCTAssertEqual(renderer.inlineContents.count, 1)
            XCTAssertEqual(renderer.localContents.count, outcome == .localRecovery ? 1 : 0)
            XCTAssertEqual(renderer.retry != nil, outcome == .bothFail)
        }
    }

    private enum ReconnectedFileEviction {
        case beforePresentation, firstRead, bothReads
    }

    private func checkReconnectedFileEviction(
        _ eviction: ReconnectedFileEviction, in window: PlayerDownloadableMediaWindow, mediaData: Data? = nil
    ) async throws {
        let network = PlayerMediaNetwork()
        let fixture = try makeControlledCacheFixture(network: network)
        let item = window.currentDescriptor
        let renderer = PageMediaRendererSpy()
        var evictOnRead = eviction != .beforePresentation
        let player = mediaPlayer(cache: fixture.cache, renderer: renderer) { url, descriptor in
            if evictOnRead {
                evictOnRead = false
                XCTAssertNil(renderer.retry)
                do { try FileManager.default.removeItem(at: url) }
                catch { XCTFail(error.localizedDescription) }
            }
            return await PlayerMediaFileVersion.load(fileURL: url, descriptor: descriptor)
        }
        defer { player.clear() }

        func transfer(_ index: Int) async throws -> UUID {
            try await waitForControlledEvent("Media transfer \(index)") {
                await fixture.downloader.waitForStartedRequestCount(index + 1)
            }
            let request = await fixture.downloader.startedRequest(at: index)
            XCTAssertEqual(request.sourceURL, item.url)
            return request.id
        }
        @MainActor func waitForRetry(afterAttempt attempt: Int) async throws {
            if item.webMediaKind != .htmlDocument {
                try await waitForControlledEvent("Remote fallback") { @MainActor in
                    while renderer.inlineContents.count < attempt {
                        try Task.checkCancellation()
                        await Task.yield()
                    }
                }
                await renderer.inlineContents[attempt - 1].fail()
            }
            try await waitForControlledEvent("Media retry prompt") { @MainActor in
                while renderer.retry == nil {
                    try Task.checkCancellation()
                    await Task.yield()
                }
            }
        }
        @MainActor func deliver(_ text: String, for id: UUID) async {
            let data = mediaData ?? Data("<body>\(text)</body>".utf8)
            let saved = await fixture.downloader.succeed(requestID: id, data: data)
            XCTAssertTrue(saved)
        }
        @MainActor func render(_ text: String, for id: UUID) async throws -> PageMediaRendererSpy.MediaContent {
            let rendered = expectation(description: text)
            renderer.onLocalContent = { rendered.fulfill() }
            defer { renderer.onLocalContent = nil }
            await deliver(text, for: id)
            await fulfillment(of: [rendered], timeout: 3)
            let content = try XCTUnwrap(renderer.localContents.last)
            if let mediaData {
                let url = try XCTUnwrap(fixture.cache.knownLocalFileURL(for: item))
                XCTAssertEqual(try Data(contentsOf: url), mediaData)
            } else {
                XCTAssertTrue(content.html.contains(text))
            }
            return content
        }

        fixture.cache.prepareWindow(window, ownerId: UUID())
        player.render(.downloadable(.init(item)))
        let first = try await transfer(0)
        await fixture.downloader.fail(requestID: first)
        try await waitForRetry(afterAttempt: 1)
        let previousRetry = try XCTUnwrap(renderer.retry)
        network.updatePath(status: .satisfied, restricted: true)
        let second = try await transfer(1)
        if eviction == .beforePresentation {
            _ = try await render("Reconnected", for: second)
            let url = try XCTUnwrap(fixture.cache.knownLocalFileURL(for: item))
            let generation = try XCTUnwrap(fixture.cache.fileGeneration(for: url))
            let version = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item)
            await fixture.cache.discardFailedWebMedia(version.withGeneration(generation))
        } else {
            await deliver("Reconnected", for: second)
        }
        let replacement = try await transfer(2)
        XCTAssertFalse(evictOnRead)
        XCTAssertNil(renderer.retry)
        let clears = renderer.clearCount
        previousRetry()
        XCTAssertEqual(renderer.clearCount, clears)
        if let recovered = renderer.localContents.first {
            let stale = await recovered.succeed()
            XCTAssertFalse(stale)
        }
        if eviction == .bothReads {
            evictOnRead = true
            await deliver("Replacement", for: replacement)
            try await waitForRetry(afterAttempt: 2)
            XCTAssertFalse(evictOnRead)
            XCTAssertTrue(renderer.localContents.isEmpty)
        } else {
            let current = try await render("Reacquired", for: replacement)
            let accepted = await current.succeed()
            XCTAssertTrue(accepted)
            XCTAssertNil(renderer.retry)
        }
        let snapshot = await fixture.downloader.snapshot()
        XCTAssertEqual(snapshot.startedRequestIDs, [first, second, replacement])
    }
}
#endif
