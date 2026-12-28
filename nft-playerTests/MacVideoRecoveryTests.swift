import AppKit
@_spi(Testing) import PlayerMediaCache
import WebKit
import XCTest
@testable import NFT_Player

@MainActor
extension MacHTMLDownloadRetryTests {
    private enum VideoScenario {
        case reopen, failure, stall, resume
    }

    func testVideoKeepsPlayingAfterDownloadAndReopensFromCache() async throws {
        try await verifyVideoRecovery(.reopen)
    }

    func testVideoUsesRecoveredFileIfPlaybackFails() async throws {
        try await verifyVideoRecovery(.failure)
    }

    func testVideoUsesRecoveredFileAfterSustainedBufferingWithoutError() async throws {
        try await verifyVideoRecovery(.stall)
    }

    func testVideoKeepsRemotePlaybackWhenBufferingResolves() async throws {
        try await verifyVideoRecovery(.resume)
    }

    func testCachedVideoFailureAfterPlaybackStartsResumesInStream() async throws {
        try await verifyCachedVideoFallback(mode: .active)
    }

    func testFailedCachedVideoPreviewWaitsForActivationBeforeStreaming() async throws {
        try await verifyCachedVideoFallback(mode: .preview)
    }

    private func verifyCachedVideoFallback(mode: MacPlayerMediaRenderMode) async throws {
        let video = try await PlayerVideoFixture.make(frameCount: 90)
        let token = try videoToken(video)
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let downloader = ArtworkFixtureDownloader(failures: [], artwork: video)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }
        let cached = await cache.file(for: descriptor)
        let (web, position) = try await failCachedVideo(token, file: XCTUnwrap(cached), in: media, mode: mode)
        if mode == .preview {
            try await waitUntil { web.isHidden }
            XCTAssertNil(retryButton(in: media))
            media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
            media.layoutSubtreeIfNeeded()
        }
        try await waitForResumedVideo(web, url: descriptor.url, after: position)
        XCTAssertFalse(web.isHidden)
        XCTAssertNil(retryButton(in: media))
    }

    func testRetryReplacesFailedCachedVideoAtSavedPositionAfterStreamStartupFails() async throws {
        try await verifyCachedVideoRetry(leased: false)
    }

    func testFailedCachedVideoKeepsRetryAvailableUntilLeaseIsReleased() async throws {
        try await verifyCachedVideoRetry(leased: true)
    }

    private func verifyCachedVideoRetry(leased: Bool) async throws {
        let video = try await PlayerVideoFixture.make(frameCount: 90)
        let token = try videoToken(Data([0, 0, 0]))
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let downloader = ArtworkFixtureDownloader(failures: [], artwork: video)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }
        let cached = await cache.file(for: descriptor)
        let file = try XCTUnwrap(cached)
        let generation = try XCTUnwrap(cache.fileGeneration(for: file))
        let (web, position) = try await failCachedVideo(token, file: file, in: media)
        try await waitUntil { self.retryButton(in: media) != nil }
        let failedStream = try await web.evaluateJavaScript("tokenVideo.error && tokenVideo.getAttribute('src')")
        XCTAssertEqual(failedStream as? String, descriptor.url.absoluteString)
        if leased {
            let lease = cache.fileLease(for: descriptor)
            try XCTUnwrap(retryButton(in: media)).performClick(nil)
            try await waitUntil { self.retryButton(in: media)?.isEnabled == true }
            lease.release()
        }
        XCTAssertEqual(cache.fileGeneration(for: file), generation)
        let beforeRetry = await downloader.requests
        XCTAssertEqual(beforeRetry, 1)

        try XCTUnwrap(retryButton(in: media)).performClick(nil)
        try await waitForResumedVideo(web, url: file, after: position)
        XCTAssertNotEqual(try XCTUnwrap(cache.fileGeneration(for: file)), generation)
        let requests = await downloader.requests
        XCTAssertEqual(requests, 2)
        XCTAssertNil(retryButton(in: media))
    }

    private func failCachedVideo(
        _ token: GeneratedToken, file: URL, in media: MacPlayerMediaContainerView, mode: MacPlayerMediaRenderMode = .active
    ) async throws -> (PlayerWebView, TimeInterval) {
        media.render(token, mode: mode, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil { self.descendants(media).contains { $0 is PlayerWebView } }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        try await waitUntil {
            let source = try? await web.evaluateJavaScript("""
                typeof tokenVideo.cancelFailureObservation === "function" && !tokenVideo.paused &&
                tokenVideo.currentTime > 0 && tokenVideo.getAttribute("src")
                """)
            return source as? String == file.absoluteString
        }

        _ = try await web.evaluateJavaScript("tokenVideo.pause(); tokenVideo.currentTime = 8.5")
        try await waitUntil {
            (try? await web.evaluateJavaScript("!tokenVideo.seeking && tokenVideo.currentTime > 8")) as? Bool == true
        }
        let position = try await web.evaluateJavaScript("tokenVideo.dispatchEvent(new Event('error')); tokenVideo.currentTime")
        return (web, try XCTUnwrap(position as? Double))
    }

    private func waitForResumedVideo(_ web: PlayerWebView, url: URL, after saved: TimeInterval) async throws {
        try await waitUntil {
            let source = try? await web.evaluateJavaScript("""
                !tokenVideo.paused && !tokenVideo.seeking && tokenVideo.currentTime > \(saved) && tokenVideo.getAttribute("src")
                """)
            return source as? String == url.absoluteString
        }
    }

#if DEBUG
    func testStreamErrorAfterReplacementEvictionDuringStallOffersRetry() async throws {
        let video = try await PlayerVideoFixture.make(frameCount: 90)
        let token = try videoToken(video)
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let downloader = ArtworkFixtureDownloader(failures: [nil, video, nil], artwork: video)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil { self.descendants(media).contains { $0 is PlayerWebView } }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        try await waitForRemoteVideo(web, url: descriptor.url)

        var confirm: (@MainActor (TimeInterval?) -> Void)?
        web.videoStallCheckForTesting = { _, completion in confirm = completion }
        try await simulateBuffering(in: web)
        try await waitUntil { confirm != nil }
        let file = try XCTUnwrap(cache.knownLocalFileURL(for: descriptor))
        try FileManager.default.removeItem(at: file)
        let available = await cache.existingFileURL(for: descriptor)
        XCTAssertNil(available)

        _ = try await web.evaluateJavaScript("""
            Object.defineProperty(tokenVideo, "currentTime", { configurable: true, value: 8.5 });
            tokenVideo.dispatchEvent(new Event("error"));
            """)
        try await waitUntil { await downloader.requests >= 3 }
        try XCTUnwrap(confirm)(0.75)
        try await waitUntil { self.retryButton(in: media) != nil }
        try XCTUnwrap(retryButton(in: media)).performClick(nil)
        try await waitForResumedVideo(web, url: file, after: 8.5)
        XCTAssertNil(retryButton(in: media))
    }
#endif

    func testVideoResumingDuringStallRecoverySwitchesToLocalOnLaterFailure() async throws {
        let video = try await PlayerVideoFixture.make()
        let token = try videoToken(video)
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let downloader = ArtworkFixtureDownloader(failures: [nil], artwork: video)
        let (gate, release) = AsyncStream<Void>.makeStream()
        var preparing = false
        let (media, cache, cleanup) = makeFixture(downloader: downloader) { file, descriptor in
            let version = await PlayerLocalMedia.Version.load(fileURL: file, descriptor: descriptor)
            preparing = true
            for await _ in gate {}
            return version
        }
        defer {
            release.finish()
            cleanup()
        }
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil { self.descendants(media).contains { $0 is PlayerWebView } }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        try await waitForRemoteVideo(web, url: descriptor.url)
        _ = try await web.evaluateJavaScript("window.playingVideo = tokenVideo; true")
        try await simulateBuffering(in: web)
        try await waitUntil { preparing }
        let file = try XCTUnwrap(cache.knownLocalFileURL(for: descriptor))

        try await resumeVideo(in: web)
        _ = try await web.evaluateJavaScript("window.resumedAt = tokenVideo.currentTime")
        try await waitUntil {
            let advanced = try? await web.evaluateJavaScript("!tokenVideo.paused && tokenVideo.currentTime !== window.resumedAt")
            return advanced as? Bool == true
        }
        release.finish()
        try await waitForRemoteVideo(web, url: descriptor.url)
        let sameVideo = try await web.evaluateJavaScript("window.playingVideo === tokenVideo")
        XCTAssertEqual(sameVideo as? Bool, true)
        _ = try await web.evaluateJavaScript("tokenVideo.dispatchEvent(new Event('error'))")
        try await waitUntil {
            let local = try? await web.evaluateJavaScript("tokenVideo.currentTime > 0 && tokenVideo.getAttribute('src')")
            return local as? String == file.absoluteString
        }
        let requests = await downloader.requests
        XCTAssertEqual(requests, 2)
    }

    private func retryButton(in media: MacPlayerMediaContainerView) -> NSButton? {
        descendants(media).compactMap { $0 as? NSButton }.first { $0.title == Strings.retry }
    }

    func testFailedStreamAndDownloadWaitForRetryAndCanRecoverFromDisk() async throws {
        let video = try await PlayerVideoFixture.make()
        let token = try videoToken(video)
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let downloader = ArtworkFixtureDownloader(failures: [nil, nil, nil], artwork: video)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil { self.descendants(media).contains { $0 is PlayerWebView } }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        try await waitForRemoteVideo(web, url: descriptor.url)
        _ = try await web.evaluateJavaScript("tokenVideo.src = 'data:video/mp4;base64,AAAA'; true")
        try await waitUntil { self.retryButton(in: media) != nil }
        let automatic = await downloader.requests
        XCTAssertEqual(automatic, 2)

        try XCTUnwrap(retryButton(in: media)).performClick(nil)
        try await waitForRemoteVideo(web, url: descriptor.url)
        _ = try await web.evaluateJavaScript("tokenVideo.dispatchEvent(new Event('error'))")
        try await waitUntil {
            guard let file = cache.knownLocalFileURL(for: descriptor) else { return false }
            let source = try? await web.evaluateJavaScript("tokenVideo.currentTime > 0 && tokenVideo.getAttribute('src')")
            return source as? String == file.absoluteString
        }
        XCTAssertNil(retryButton(in: media))
        let requests = await downloader.requests
        XCTAssertEqual(requests, 4)
    }

    func testVideoRetryAfterWrapperAndStreamFailureReusesCachedMovie() async throws {
        let video = try await PlayerVideoFixture.make()
        let token = try videoToken(Data([0, 0, 0]))
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let downloader = ArtworkFixtureDownloader(failures: [], artwork: video)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }
        let cached = await cache.file(for: descriptor)
        let file = try XCTUnwrap(cached)
        let generation = try XCTUnwrap(cache.fileGeneration(for: file))
        let blockedDirectory = URL(fileURLWithPath: cache.webViewHTMLDirectoryURL.path, isDirectory: false)
        try Data([1]).write(to: blockedDirectory)
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil { self.retryButton(in: media) != nil }
        try FileManager.default.removeItem(at: blockedDirectory)
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        let button = try XCTUnwrap(self.retryButton(in: media))
        button.performClick(nil)
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        try await waitUntil {
            let source = try? await web.evaluateJavaScript("tokenVideo.currentTime > 0 && tokenVideo.getAttribute('src')")
            return source as? String == file.absoluteString
        }
        XCTAssertNil(self.retryButton(in: media))
        XCTAssertEqual(cache.fileGeneration(for: file), generation)
        let requests = await downloader.requests
        XCTAssertEqual(requests, 1)
    }

    func testVideoPresentedDuringLocalPreparationKeepsPlayingUntilFailure() async throws {
        let video = try await PlayerVideoFixture.make()
        let token = try videoToken(video)
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let downloader = ArtworkFixtureDownloader(failures: [nil], artwork: video)
        let (gate, release) = AsyncStream<Void>.makeStream()
        var preparing = false
        let (media, cache, cleanup) = makeFixture(downloader: downloader) { file, descriptor in
            let version = await PlayerLocalMedia.Version.load(fileURL: file, descriptor: descriptor)
            preparing = true
            for await _ in gate {}
            return version
        }
        defer {
            release.finish()
            cleanup()
        }
        let bounds = media.bounds
        media.bounds.size = CGSize(width: 1, height: 1)
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        try await waitUntil { self.descendants(media).contains { $0 is PlayerWebView } }
        media.layoutSubtreeIfNeeded()
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        try await waitUntil { preparing }
        let file = try XCTUnwrap(cache.knownLocalFileURL(for: descriptor))
        XCTAssertNil(web.presentedMediaSize)

        media.bounds = bounds
        media.layoutSubtreeIfNeeded()
        try await waitUntil { web.presentedMediaSize != nil }
        release.finish()
        try await waitForRemoteVideo(web, url: descriptor.url)
        _ = try await web.evaluateJavaScript("tokenVideo.dispatchEvent(new Event('error'))")
        try await waitUntil {
            let local = try? await web.evaluateJavaScript("tokenVideo.currentTime > 0 && tokenVideo.getAttribute('src')")
            return local as? String == file.absoluteString
        }
    }

    private func waitForRemoteVideo(_ web: PlayerWebView, url: URL) async throws {
        try await waitUntil {
            let remote = try? await web.evaluateJavaScript("""
                typeof tokenVideo.cancelFailureObservation === "function" && tokenVideo.getAttribute("src")
                """)
            return remote as? String == url.absoluteString
        }
    }

    private func simulateBuffering(in web: PlayerWebView) async throws {
        let buffering = try await web.callAsyncJavaScript("""
            if (!tokenVideo.paused) {
                await new Promise(resolve => {
                    tokenVideo.addEventListener('pause', resolve, { once: true });
                    tokenVideo.pause();
                });
            }
            Object.defineProperties(tokenVideo, {
                paused: { configurable: true, value: false },
                currentTime: { configurable: true, value: 0.75 },
                readyState: { configurable: true, value: HTMLMediaElement.HAVE_CURRENT_DATA }
            });
            tokenVideo.dispatchEvent(new Event('waiting'));
            return !tokenVideo.error && !tokenVideo.paused && tokenVideo.readyState === 2;
            """, contentWorld: .page)
        XCTAssertEqual(buffering as? Bool, true)
    }

    private func resumeVideo(in web: PlayerWebView) async throws {
        _ = try await web.callAsyncJavaScript("""
            delete tokenVideo.paused;
            delete tokenVideo.currentTime;
            delete tokenVideo.readyState;
            await tokenVideo.play();
            return true;
            """, contentWorld: .page)
    }

    private func videoToken(_ video: Data) throws -> GeneratedToken {
        let url = try XCTUnwrap(URL(string: "data:video/mp4;base64,\(video.base64EncodedString())"))
        let descriptor = CollectionCatalogDownloadableMediaDescriptor(
            collectionId: "local-video", tokenId: "1", tokenIndex: 0,
            media: .video(url: url, fileExtension: "mp4")
        )
        return GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(descriptor), displayName: "1", displayTokenId: "1", url: nil
        )
    }

    private func verifyVideoRecovery(_ scenario: VideoScenario) async throws {
        let video = try await PlayerVideoFixture.make()
        let token = try videoToken(video)
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let url = descriptor.url
        let (gate, release) = AsyncStream<Void>.makeStream()
        let downloader = ArtworkFixtureDownloader(failures: [nil], artwork: video, successGate: gate)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer {
            release.finish()
            cleanup()
        }
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        let cover = try XCTUnwrap(descendants(media).compactMap { $0 as? MacPlayerCardTransitionCanvas }.first)
        try await waitUntil { cover.superview == nil }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        let playing = "tokenVideo.loop && !tokenVideo.paused && tokenVideo.readyState >= 2 && tokenVideo.currentTime > 0"
        try await waitUntil { (try? await web.evaluateJavaScript(playing)) as? Bool == true }
        let source = try await web.evaluateJavaScript("window.playingVideo = tokenVideo; tokenVideo.getAttribute('src')")
        XCTAssertEqual(source as? String, url.absoluteString)

        let window = PlayerDownloadableMediaWindow(
            currentDescriptor: descriptor, descriptors: [descriptor], decodedDescriptors: [], adjacentDescriptor: nil
        )
        media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: nil)
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)
        try await waitUntil { await downloader.requests >= 2 }
        XCTAssertNil(cache.knownLocalFileURL(for: descriptor))
        release.finish()
        try await waitUntil {
            guard cache.knownLocalFileURL(for: descriptor) != nil,
                  let frame = media.displayedMediaFrameInWindow else { return false }
            return frame.width > 0 && abs(frame.width - frame.height) < 1
        }
        let frame = try XCTUnwrap(media.displayedMediaFrameInWindow)
        XCTAssertEqual(frame.width, min(media.bounds.width, media.bounds.height), accuracy: 1)
        let file = try XCTUnwrap(cache.knownLocalFileURL(for: descriptor))
        _ = try await web.evaluateJavaScript("window.timeAtRecovery = tokenVideo.currentTime")
        try await waitUntil {
            let current = try? await web.evaluateJavaScript("""
                window.playingVideo === tokenVideo && tokenVideo.currentTime !== window.timeAtRecovery && \(playing)
                  && tokenVideo.getAttribute('src')
                """)
            return current as? String == url.absoluteString
        }
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)

        switch scenario {
        case .failure:
            _ = try await web.evaluateJavaScript("tokenVideo.src = 'data:video/mp4;base64,AAAA'; true")
        case .stall, .resume:
            try await simulateBuffering(in: web)
            if scenario == .resume {
                try await resumeVideo(in: web)
                try await Task.sleep(for: .milliseconds(2300))
                try await waitUntil {
                    let resumed = try? await web.evaluateJavaScript("window.playingVideo === tokenVideo && \(playing)")
                    return resumed as? Bool == true
                }
                return
            }
        case .reopen:
            media.suspendContent()
            media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: nil)
            media.layoutSubtreeIfNeeded()
        }
        try await waitUntil {
            guard !web.isLoading, !web.isHiddenOrHasHiddenAncestor else { return false }
            let local = try? await web.evaluateJavaScript("\(playing) && tokenVideo.getAttribute('src')")
            return local as? String == file.absoluteString
        }
        if scenario == .stall {
            let time = try await web.evaluateJavaScript("tokenVideo.currentTime")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(time as? Double), 0.75)
        }
        let requests = await downloader.requests
        XCTAssertEqual(requests, 2)
    }
}
