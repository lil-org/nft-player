import AVFoundation
import UIKit
import WebKit
import XCTest
import PlayerCatalog
@testable import nft_player_ios

nonisolated final class ArtBlocksExternalDisplayTests: CollectionTokenFixtureTestCase {}

private actor ExternalDisplayHTMLDownloader: DownloadableMediaDownloading {
    private(set) var requests: [DownloadableMediaDownloadRequest] = []
    private var pending: [UUID: CheckedContinuation<DownloadableMediaDownloadResult, Never>] = [:]

    func download(_ request: DownloadableMediaDownloadRequest) async -> DownloadableMediaDownloadResult {
        requests.append(request)
        return await withCheckedContinuation { pending[request.id] = $0 }
    }

    func setPriority(_ priority: Float, for requestID: UUID, revision: UInt64) {}
    func cancel(requestID: UUID) {}

    func cancelAll() {
        for continuation in pending.values {
            continuation.resume(returning: .failure(.cancelled))
        }
        pending.removeAll()
    }

    func fail(_ index: Int) {
        pending.removeValue(forKey: requests[index].id)?.resume(returning: .failure(.invalidResponse))
    }

    func complete(_ index: Int, data: Data? = nil) throws {
        let request = requests[index]
        let source = """
        <html><head></head><body>
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10" fill="red"/></svg>
        <script>document.body.dataset.token = '\(request.sourceURL.lastPathComponent)'; window.fixtureRuns = 1;</script>
        </body></html>
        """
        try FileManager.default.createDirectory(at: request.stagingRoot, withIntermediateDirectories: true)
        let file = request.stagingRoot.appendingPathComponent(UUID().uuidString)
        try (data ?? Data(source.utf8)).write(to: file, options: .atomic)
        pending.removeValue(forKey: request.id)?.resume(returning: .success(
            stagedURL: file, sourceURL: request.sourceURL
        ))
    }
}

@MainActor
private final class ExternalDisplayDocumentProbe: NSObject, WKScriptMessageHandler {
    var documents: [[String: Any]] = []
    var errors: [String] = []

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
        if let error = body["error"] as? String {
            errors.append(error)
        } else if let generation = body["generation"] as? String,
                  !documents.contains(where: { $0["generation"] as? String == generation }) {
            documents.append(body)
        }
    }
}

@MainActor
private final class ExternalDisplayEvaluation {
    private var completion: ((Result<String, Error>) -> Void)?
    var timeout: Task<Void, Never>?

    init(_ completion: @escaping (Result<String, Error>) -> Void) {
        self.completion = completion
    }

    func finish(_ result: Result<String, Error>) {
        guard let completion else { return }
        self.completion = nil
        timeout?.cancel()
        timeout = nil
        completion(result)
    }
}

@MainActor
private final class ExternalDisplayIntegrationFixture {
    let controller: ExternalDisplayViewController
    let probe = ExternalDisplayDocumentProbe()
    let window: UIWindow
    let webView: AutoReloadingWebView
    private let previousKeyWindow: UIWindow?

    init(
        token: GeneratedToken, size: CGSize, mediaCache: DownloadableMediaCache = .shared,
        media: PlayerMediaRequest? = nil
    ) throws {
        controller = ExternalDisplayViewController(
            artworkDependencyCache: JavaScriptLibraryFixtures.cache, mediaCache: mediaCache
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        previousKeyWindow = scene.windows.first { $0.isKeyWindow }
        window = UIWindow(windowScene: scene)
        let host = UIViewController()
        host.view.backgroundColor = .black
        host.addChild(controller)
        host.view.addSubview(controller.view)
        controller.view.frame = .zero
        updateExternalDisplayToken(token, media: media)
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        webView = try XCTUnwrap(Self.webViews(in: controller.view).first)
        XCTAssertEqual(webView.bounds.size, .zero)
        webView.configuration.userContentController.add(probe, name: "externalDisplayProbe")
        webView.configuration.userContentController.addUserScript(WKUserScript(source: """
        window.__externalDisplayHasDrawn = false;
        const externalGetContext = HTMLCanvasElement.prototype.getContext;
        HTMLCanvasElement.prototype.getContext = function () {
          const context = externalGetContext.apply(this, arguments);
          if (context && !context.__externalDisplayInstrumented) {
            context.__externalDisplayInstrumented = true;
            ['fill', 'stroke', 'fillRect', 'drawImage', 'putImageData', 'fillText'].forEach(name => {
              const original = context[name];
              if (typeof original !== 'function') return;
              context[name] = function () {
                const result = original.apply(this, arguments);
                window.__externalDisplayHasDrawn = true;
                this[name] = original;
                return result;
              };
            });
          }
          return context;
        };
        document.addEventListener('DOMContentLoaded', () => {
          if (typeof tokenData === 'undefined') return;
          window.webkit.messageHandlers.externalDisplayProbe.postMessage({
            generation: window.__artBlocksPreviewGeneration,
            tokenId: tokenData.tokenId, hash: tokenData.hash || tokenData.hashes?.[0]
          });
        }, { once: true });
        window.addEventListener('error', event => {
          window.webkit.messageHandlers.externalDisplayProbe.postMessage({
            error: String(event.message || event.target?.src || 'Artwork resource error')
          });
        }, true);
        window.addEventListener('unhandledrejection', event => {
          window.webkit.messageHandlers.externalDisplayProbe.postMessage({error: String(event.reason)});
        });
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.didMove(toParent: host)
        window.rootViewController = host
        controller.view.frame = CGRect(origin: .zero, size: size)
        window.isHidden = false
        window.layoutIfNeeded()
        controller.view.layoutIfNeeded()
    }

    func close() {
        updateExternalDisplayToken(.empty)
        webView.stopLoading()
        webView.clearArtBlocksRendering()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "externalDisplayProbe")
        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKey()
    }

    func resize(to size: CGSize) {
        controller.view.frame.size = size
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }

    func pauseVideoOnStartup() {
        webView.configuration.userContentController.addUserScript(WKUserScript(source: """
        let startup;
        HTMLVideoElement.prototype.play = function() {
            return startup ??= HTMLMediaElement.prototype.play.call(this).then(() => {
                this.pause();
                window.pausedVideo = this;
                window.pausedAt = this.currentTime;
            });
        };
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    func blockRemoteRequests() async throws {
        let rules = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "ExternalDisplayOfflineMedia",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        )
        webView.configuration.userContentController.add(try XCTUnwrap(rules))
    }

    func snapshot() async throws -> [String: Any] {
        let json = try await evaluate("""
        JSON.stringify((() => {
          const svg = document.querySelector('svg');
          const rect = svg?.getBoundingClientRect();
          const metadata = document.querySelector('meta[name="artblocks-review-startup"]');
          return {
            startupProfile: metadata ? JSON.parse(atob(metadata.content)) : null,
            tokenId: typeof tokenData === 'object' ? tokenData.tokenId : null,
            hash: typeof tokenData === 'object' ? tokenData.hash || tokenData.hashes?.[0] : null,
            generation: window.__artBlocksPreviewGeneration,
            ready: document.readyState === 'complete',
            drawn: window.__externalDisplayHasDrawn === true,
            width: innerWidth, height: innerHeight,
            quality: window.__artBlocksPreviewResolution || null,
            canvases: [...document.querySelectorAll('canvas')].filter(c => {
              const r = c.getBoundingClientRect();
              return r.width > 0 && r.height > 0 && c.width > 0 && c.height > 0;
            }).length,
            svgPaint: !!svg && svg.querySelectorAll('path, rect, text, polygon, g').length > 1,
            svg: rect ? { x: rect.x, y: rect.y, right: rect.right, bottom: rect.bottom } : null
          };
        })())
        """)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func loadingIndicator() throws -> UIActivityIndicatorView {
        try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
    }

    func isShowingHTML(_ tokenID: String) async throws -> Bool {
        guard try loadingIndicator().isHidden else { return false }
        return try await htmlSnapshot()["tokenId"] as? String == tokenID
    }

    func htmlSnapshot() async throws -> [String: Any] {
        let json = try await evaluate("""
        JSON.stringify((() => {
          const frame = document.querySelector('#tokenDocument');
          const inner = frame?.contentDocument;
          const rect = frame?.getBoundingClientRect();
          return {
            tokenId: inner?.body?.dataset.token,
            runs: frame?.contentWindow.fixtureRuns,
            policy: inner?.querySelector('meta[http-equiv="Content-Security-Policy"]')?.content,
            source: frame?.getAttribute('src') || '',
            inline: !!frame?.srcdoc,
            width: rect?.width, height: rect?.height
          };
        })())
        """)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func evaluate(_ source: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let operation = ExternalDisplayEvaluation { continuation.resume(with: $0) }
            webView.evaluateJavaScript(source) { value, error in
                if let error { operation.finish(.failure(error)) }
                else if let value = value as? String { operation.finish(.success(value)) }
                else { operation.finish(.failure(NSError(domain: "ExternalDisplayEvaluation", code: 1))) }
            }
            operation.timeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                operation.finish(.failure(NSError(domain: "ExternalDisplayEvaluationTimeout", code: 1)))
            }
        }
    }

    static func webViews(in view: UIView) -> [AutoReloadingWebView] {
        (view as? AutoReloadingWebView).map { [$0] } ?? view.subviews.flatMap { webViews(in: $0) }
    }

    func assertNoFallback(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(webView.isHidden, file: file, line: line)
        XCTAssertTrue(probe.errors.isEmpty, probe.errors.joined(separator: "\n"), file: file, line: line)
        for view in viewsOutsideWebContent(controller.view) where isVisible(view) {
            XCTAssertFalse(view is UIImageView, "Unexpected external-display image fallback", file: file, line: line)
            XCTAssertNotEqual(view.accessibilityIdentifier, "artwork.retry", file: file, line: line)
        }
    }

    private func viewsOutsideWebContent(_ view: UIView) -> [UIView] {
        guard !(view is WKWebView) else { return [] }
        return [view] + view.subviews.flatMap { viewsOutsideWebContent($0) }
    }

    private func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current {
            if candidate.isHidden || candidate.alpha == 0 { return false }
            current = candidate.superview
        }
        return view.window != nil
    }
}

@MainActor
extension ArtBlocksExternalDisplayTests {
    func testExternalStaticImageShowsUnavailableUntilCacheRecovery() async throws {
        let (cache, downloader) = try htmlCache()
        let item = DownloadableMediaDescriptor(
            collectionId: "offline", tokenId: "0", tokenIndex: 0,
            media: .staticImage(url: URL(string: "https://example.invalid/art.png")!, fileExtension: "png")
        )
        let fixture = try ExternalDisplayIntegrationFixture(
            token: .empty, size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await fixture.blockRemoteRequests()
        updateExternalDisplayToken(downloadableToken(item))
        try await waitUntil { await downloader.requests.count == 1 }
        await downloader.fail(0)
        let stack = try await waitForUnavailable(fixture)

        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { _ in }
        _ = try await cacheFile(XCTUnwrap(image.pngData()), for: item, cache: cache, downloader: downloader)
        let view = try XCTUnwrap(fixture.controller.view.subviews.compactMap { $0 as? UIImageView }.first)
        try await waitUntil { stack.isHidden && !view.isHidden && view.image != nil }
    }

#if DEBUG
    private enum DisplayPreview {
        case cached, late, sharperThumbnail, originalFailed
    }

    func testExternalDisplayShowsCachedPreviewWhileFullImageLoads() async throws {
        try await assertExternalDisplayPreview(.cached)
    }

    func testExternalDisplayShowsLatePreviewAndHidesPlaceholder() async throws {
        try await assertExternalDisplayPreview(.late)
    }

    func testExternalDisplayPrefersSharperCachedThumbnailAndStillUpgradesToOriginal() async throws {
        try await assertExternalDisplayPreview(.sharperThumbnail)
    }

    func testExternalDisplayShowsDelayedThumbnailAfterOriginalFails() async throws {
        try await assertExternalDisplayPreview(.originalFailed)
    }

    private func assertExternalDisplayPreview(_ scenario: DisplayPreview) async throws {
        let (cache, downloader) = try htmlCache()
        let collection = try XCTUnwrap(SuggestedItemsService.item(resourceName: "letters_to_my_future_self"))
        let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: collection.id, tokenIndex: 0))
        let descriptor = try XCTUnwrap(CollectionCatalog.downloadableMediaDescriptor(
            for: CollectionCatalog.tokenContext(for: token)
        ))
        func image(points: CGFloat, scale: CGFloat) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            return UIGraphicsImageRenderer(size: CGSize(width: points, height: points), format: format).image { _ in }
        }
        let preview = image(points: 20, scale: 2)
        let full = image(points: 64, scale: 1)
        switch scenario {
        case .cached:
            cache.installDecodedImageForTesting(preview, for: descriptor, variant: .playbackPreview)
        case .late, .originalFailed:
            break
        case .sharperThumbnail:
            let thumbnail = CollectionCatalog.collectionBrowseThumbnailDescriptor(for: descriptor)
            XCTAssertNotEqual(thumbnail, descriptor)
            cache.installDecodedImageForTesting(
                image(points: 32, scale: 1), for: descriptor, variant: .downsampled(maxPixelWidth: 32)
            )
            cache.installDecodedImageForTesting(preview, for: thumbnail, variant: .full)
        }
        updateExternalDisplayToken(.empty)
        let controller = ExternalDisplayViewController(mediaCache: cache)
        controller.loadViewIfNeeded()
        updateExternalDisplayToken(token)
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        defer {
            controller.beginAppearanceTransition(false, animated: false)
            controller.endAppearanceTransition()
            updateExternalDisplayToken(.empty)
        }
        let imageView = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIImageView }.first)
        let placeholder = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIStackView }.first)
        if scenario == .originalFailed {
            let thumbnail = CollectionCatalog.collectionBrowseThumbnailDescriptor(for: descriptor)
            try await waitUntil { await downloader.requests.count == 2 }
            let requests = await downloader.requests
            let originalIndex = try XCTUnwrap(requests.firstIndex { $0.sourceURL == descriptor.url })
            let thumbnailIndex = try XCTUnwrap(requests.firstIndex { $0.sourceURL == thumbnail.url })
            await downloader.fail(originalIndex)
            try await waitUntil { cache.imageDemandCountForTesting(for: descriptor) == 0 }
            try await downloader.complete(thumbnailIndex, data: XCTUnwrap(preview.pngData()))
            try await waitUntil { imageView.image?.cgImage?.width == 40 }
            XCTAssertFalse(imageView.isHidden)
            XCTAssertTrue(placeholder.isHidden)
            return
        }
        if scenario == .late {
            XCTAssertFalse(placeholder.isHidden)
            XCTAssertTrue(imageView.isHidden)
            cache.installDecodedImageForTesting(preview, for: descriptor, variant: .playbackPreview)
            cache.notificationCenter.post(
                name: .downloadableMediaCacheDecodedImageDidBecomeAvailable,
                object: DownloadableMediaCacheDecodedImageAvailability(
                    collectionId: descriptor.collectionId, tokenIndex: descriptor.tokenIndex
                )
            )
            let thumbnail = CollectionCatalog.collectionBrowseThumbnailDescriptor(for: descriptor)
            cache.installDecodedImageForTesting(image(points: 10, scale: 1), for: thumbnail)
        }
        XCTAssertTrue(imageView.image === preview)
        XCTAssertFalse(imageView.isHidden)
        XCTAssertTrue(placeholder.isHidden)
        cache.installDecodedImageForTesting(full, for: descriptor)
        try await waitUntil { imageView.image === full }
        let requests = await downloader.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testExternalVideoShowsCachedPreviewUntilPlaybackStarts() async throws {
        try await withVideoPreview { video in
            try await video.downloader.complete(0, data: video.data)
            try await waitForPlayback(video)
        }
    }

    func testExternalVideoResumesSameLocalVideoAfterStartupPause() async throws {
        try await withVideoPreview { video in
            video.display.pauseVideoOnStartup()
            try await video.downloader.complete(0, data: video.data)
            try await resumeAfterStartupPause(video.web) { video.assertPreview() }
            try await waitForPlayback(video)
            let resumed = try await video.web.evaluateJavaScript("""
                window.pausedVideo === tokenVideo && tokenVideo.src.startsWith("file:") &&
                tokenVideo.currentTime > window.pausedAt
                """)
            XCTAssertEqual(resumed as? Bool, true)
        }
    }

    func testExternalVideoKeepsPreviewWhenDownloadAndFallbackFail() async throws {
        try await withVideoPreview { video in
            await video.downloader.fail(0)
            try await waitUntil {
                try await video.web.evaluateJavaScript("!!document.querySelector('video')?.error") as? Bool == true
            }
            video.assertPreview()
        }
    }

    func testExternalVideoShowsLateThumbnailThroughFallbackFailure() async throws {
        let (cache, downloader) = try htmlCache()
        let item = try videoWithThumbnail()
        let thumbnail = CollectionCatalog.collectionBrowseThumbnailDescriptor(for: item)
        let fixture = try ExternalDisplayIntegrationFixture(
            token: downloadableToken(item), size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await fixture.blockRemoteRequests()
        try await waitUntil { await downloader.requests.count == 1 }
        try await waitUntil { cache.imageDemandCountForTesting(for: thumbnail) == 0 }
        let indicator = try fixture.loadingIndicator()
        XCTAssertTrue(indicator.isAnimating)

        let phone = Task { await cache.image(for: thumbnail, policy: .preservingPrefetch) }
        defer { phone.cancel() }
        try await waitUntil { await downloader.requests.count == 2 }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { _ in }
        try await downloader.complete(1, data: XCTUnwrap(image.pngData()))
        let decoded = await phone.value
        let preview = try XCTUnwrap(decoded)
        try await waitUntil { indicator.isHidden }
        let view = try XCTUnwrap(fixture.controller.view.subviews.compactMap { $0 as? UIImageView }.first)
        XCTAssertTrue(view.image === preview && !view.isHidden)
        await downloader.fail(0)
        try await waitUntil {
            try await fixture.webView.evaluateJavaScript("!!document.querySelector('video')?.error") as? Bool == true
        }
        XCTAssertTrue(view.image === preview && !view.isHidden)
    }

    func testExternalVideoRestoresPreviewOnlyAfterStreamFails() async throws {
        try await withVideoPreview { video in
            try await startFallback(video)
            video.cache.notificationCenter.post(
                name: .downloadableMediaCacheDecodedImageDidBecomeAvailable,
                object: DownloadableMediaCacheDecodedImageAvailability(
                    collectionId: video.item.collectionId, tokenIndex: video.item.tokenIndex
                )
            )
            try await assertUninterruptedStream(video.web)
            XCTAssertTrue(video.image.isHidden)
            _ = try await video.web.evaluateJavaScript("tokenVideo.src = 'data:video/mp4;base64,AAAA'; true")
            try await waitUntil { !video.image.isHidden }
            video.assertPreview()
        }
    }

    func testExternalVideoRevealsPlayingFallbackAfterDownloadFails() async throws {
        try await withVideoPreview { video in
            try await startFallback(video)
        }
    }

    func testExternalVideoKeepsPreviewThroughBufferingDuringFirstPaint() async throws {
        try await withVideoPreview { video in
            video.installRemoteVideo()
            video.installScript("""
            const frame = window.requestAnimationFrame.bind(window);
            window.requestAnimationFrame = callback => frame(time => {
                window.requestAnimationFrame = frame;
                window.bufferingVideo = tokenVideo;
                window.bufferingAt = tokenVideo.currentTime;
                Object.defineProperties(tokenVideo, {
                    currentTime: { configurable: true, value: window.bufferingAt },
                    readyState: { configurable: true, value: HTMLMediaElement.HAVE_METADATA }
                });
                tokenVideo.dispatchEvent(new Event("waiting"));
                callback(time);
                frame(() => setTimeout(() => window.canResume = true, 300));
            });
            """)
            await video.downloader.fail(0)
            try await waitUntil {
                try await video.web.evaluateJavaScript("""
                    window.canResume && !tokenVideo.error && tokenVideo.readyState < HTMLMediaElement.HAVE_CURRENT_DATA
                    """) as? Bool == true
            }
            video.assertPreview()
            _ = try await video.web.evaluateJavaScript("""
                delete tokenVideo.readyState;
                delete tokenVideo.currentTime;
                for (const event of ["canplay", "playing", "timeupdate"]) tokenVideo.dispatchEvent(new Event(event));
                true
                """)
            try await waitForPlayback(video)
            let resumed = try await video.web.evaluateJavaScript("""
                window.bufferingVideo === tokenVideo && tokenVideo.currentTime > window.bufferingAt
                """)
            XCTAssertEqual(resumed as? Bool, true)
        }
    }

    func testExternalVideoRevealsResumedStreamAfterInterruptedPlayRejects() async throws {
        try await withVideoPreview { video in
            video.installRemoteVideo()
            video.installScript("""
            let startup;
            HTMLVideoElement.prototype.play = function() {
                return startup ??= HTMLMediaElement.prototype.play.call(this).then(async () => {
                    this.pause();
                    await HTMLMediaElement.prototype.play.call(this);
                    throw new DOMException("Interrupted by pause", "AbortError");
                });
            };
            """)
            await video.downloader.fail(0)
            try await waitForPlayback(video)
        }
    }

    func testExternalVideoRetainsPreviewAndUsesCacheWhenPlayIsRejected() async throws {
        try await withVideoPreview { video in
            video.installRemoteVideo(rejectPlay: true)
            await video.downloader.fail(0)
            try await waitUntil {
                try await video.web.evaluateJavaScript(
                    "window.playRejected && tokenVideo.paused && tokenVideo.readyState >= 2"
                ) as? Bool == true
            }
            try await Task.sleep(for: .milliseconds(500))
            video.assertPreview()
            let file = try await cacheVideo(video)
            try await waitForPlayback(video, downloads: 2)
            let url = try await video.web.evaluateJavaScript("tokenVideo.getAttribute('src')")
            XCTAssertEqual(url as? String, file.absoluteString)
        }
    }

    func testExternalVideoResumesRemotelyAfterLocalPlaybackFails() async throws {
        try await withVideoPreview { video in
            video.installRemoteVideo()
            try await video.downloader.complete(0, data: video.data)
            try await waitForPlayback(video)
            try await waitUntil {
                try await video.web.evaluateJavaScript(
                    "tokenVideo.src.startsWith('file:') && tokenVideo.currentTime > 1"
                ) as? Bool == true
            }
            let position = try await interruptVideo(video.web)
            try await checkPlayback(in: video.web, source: video.remoteSource, startingAt: position)
            try await waitUntil { video.image.isHidden && !video.web.isHidden }
            let downloads = await video.downloader.requests.count
            XCTAssertEqual(downloads, 1)
        }
    }

    func testExternalVideoKeepsPlayingAfterDownloadAndResumesFromCacheOnError() async throws {
        try await withVideoPreview { video in
            try await startFallback(video)
            let file = try await cacheVideo(video)
            try await assertUninterruptedStream(video.web)
            let position = try await interruptVideo(video.web)
            try await checkPlayback(in: video.web, source: file.absoluteString, startingAt: position)
            let downloads = await video.downloader.requests.count
            XCTAssertEqual(downloads, 2)
        }
    }

    func testExternalVideoKeepsRecoveredStreamWhenCacheArrivesAfterStall() async throws {
        try await withVideoPreview { video in
            try await startFallback(video)
            _ = try await simulateStall(in: video.web, recovers: true)
            _ = try await cacheVideo(video)
            try await assertUninterruptedStream(video.web)
            XCTAssertTrue(video.image.isHidden)
        }
    }

    func testExternalVideoResumesFromCacheWhenStreamIsStillStalled() async throws {
        try await withVideoPreview { video in
            try await startFallback(video)
            let stalledAt = try await simulateStall(in: video.web, recovers: false)
            video.display.pauseVideoOnStartup()
            let file = try await cacheVideo(video)
            try await resumeAfterStartupPause(video.web) { video.assertPreview() }
            try await checkPlayback(in: video.web, source: file.absoluteString, startingAt: stalledAt)
            try await waitForPlayback(video, downloads: 2)
        }
    }

    func testExternalVideoKeepsPreviewWhenStalledStreamAndReplacementFail() async throws {
        try await withVideoPreview { video in
            try await startFallback(video)
            _ = try await simulateStall(in: video.web, recovers: false)
            video.web.configuration.userContentController.removeAllUserScripts()
            _ = try await cacheFile(
                Data("unreadable mp4".utf8), for: video.item, cache: video.cache, downloader: video.downloader
            )
            try await waitUntil {
                try await video.web.evaluateJavaScript("""
                    !!tokenVideo.error && tokenVideo.src === "\(video.item.url.absoluteString)"
                    """) as? Bool == true
            }
            video.assertPreview()
        }
    }

    @MainActor
    private struct VideoPreview {
        let display: ExternalDisplayIntegrationFixture
        let item: DownloadableMediaDescriptor
        let cache: DownloadableMediaCache
        let downloader: ExternalDisplayHTMLDownloader
        let image: UIImageView
        let preview: UIImage
        let data: Data
        var web: WKWebView { display.webView }
        var remoteSource: String { "data:video/mp4;base64,\(data.base64EncodedString())" }

        func assertPreview(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(image.image === preview, file: file, line: line)
            XCTAssertFalse(image.isHidden, file: file, line: line)
        }

        func installScript(_ source: String) {
            web.configuration.userContentController.addUserScript(
                WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            )
        }

        func installRemoteVideo(rejectPlay: Bool = false) {
            installScript("""
            document.addEventListener("playing", event => {
              window.firstPlaybackTime = event.target.currentTime;
            }, { capture: true, once: true });
            const mediaSource = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, "src");
            Object.defineProperty(HTMLVideoElement.prototype, "src", {
              get: mediaSource.get,
              set(url) {
                const remote = url === "\(item.url.absoluteString)";
                if (remote && \(rejectPlay)) {
                  this.addEventListener("loadeddata", () => {
                    this.autoplay = false;
                    this.pause();
                    this.play = () => {
                      window.playRejected = true;
                      return Promise.reject(new DOMException("Not allowed", "NotAllowedError"));
                    };
                  }, { once: true });
                }
                const fixture = "\(remoteSource)";
                mediaSource.set.call(this, remote ? fixture : url);
              }
            });
            """)
        }
    }

    private func videoWithThumbnail() throws -> DownloadableMediaDescriptor {
        let collection = try XCTUnwrap(SuggestedItemsService.item(resourceName: "super_metal_mons_2"))
        return DownloadableMediaDescriptor(
            collectionId: collection.id, tokenId: "2", tokenIndex: 1,
            media: .video(url: URL(string: "https://cdn.lil.org/nft/smm2/002.mp4")!, fileExtension: "mp4")
        )
    }

    private func withVideoPreview(_ run: @MainActor (VideoPreview) async throws -> Void) async throws {
        let (cache, downloader) = try htmlCache()
        let item = try videoWithThumbnail()
        let thumbnail = CollectionCatalog.collectionBrowseThumbnailDescriptor(for: item)
        XCTAssertNotEqual(thumbnail, item)
        let preview = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { _ in }
        cache.installDecodedImageForTesting(preview, for: thumbnail, variant: .downsampled(maxPixelWidth: 256))
        let fixture = try ExternalDisplayIntegrationFixture(
            token: downloadableToken(item), size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 1 }
        try await fixture.blockRemoteRequests()
        let image = try XCTUnwrap(fixture.controller.view.subviews.compactMap { $0 as? UIImageView }.first)
        let video = VideoPreview(
            display: fixture, item: item, cache: cache, downloader: downloader, image: image,
            preview: preview, data: try await Self.makeVideo(frameCount: 90)
        )
        video.assertPreview()
        try await run(video)
    }

    private func cacheVideo(_ video: VideoPreview) async throws -> URL {
        try await cacheFile(video.data, for: video.item, cache: video.cache, downloader: video.downloader).fileURL
    }

    private func waitForPlayback(_ video: VideoPreview, downloads: Int = 1) async throws {
        try await waitUntil {
            guard video.image.isHidden else { return false }
            return try await video.web.evaluateJavaScript(
                "tokenVideo.readyState >= 2 && !tokenVideo.paused && tokenVideo.currentTime > 0"
            ) as? Bool == true
        }
        video.display.assertNoFallback()
        let requests = await video.downloader.requests
        XCTAssertEqual(requests.map(\.sourceURL), Array(repeating: video.item.url, count: downloads))
    }

    private func startFallback(_ video: VideoPreview) async throws {
        video.installRemoteVideo()
        await video.downloader.fail(0)
        try await waitForPlayback(video)
        _ = try await video.web.evaluateJavaScript("window.originalVideo = tokenVideo; true")
    }

    private func assertUninterruptedStream(_ web: WKWebView) async throws {
        let arrival = try await web.evaluateJavaScript("tokenVideo.currentTime")
        let position = try XCTUnwrap(arrival as? Double)
        try await waitUntil {
            try await web.evaluateJavaScript("""
                !tokenVideo.paused && tokenVideo.currentTime > \(max(1, position + 0.5))
                """) as? Bool == true
        }
        let retained = try await web.evaluateJavaScript("window.originalVideo === tokenVideo")
        XCTAssertEqual(retained as? Bool, true)
    }

    private func interruptVideo(_ web: WKWebView) async throws -> Double {
        let position = try await web.evaluateJavaScript("""
            const interruptedAt = tokenVideo.currentTime;
            tokenVideo.dispatchEvent(new Event("error"));
            interruptedAt
            """)
        return try XCTUnwrap(position as? Double)
    }

    private func checkPlayback(in web: WKWebView, source: String, startingAt position: Double) async throws {
        try await waitUntil {
            let url = try await web.evaluateJavaScript("""
                window.firstPlaybackTime !== undefined && !tokenVideo.paused &&
                tokenVideo.currentTime > window.firstPlaybackTime && tokenVideo.getAttribute("src")
                """)
            return url as? String == source
        }
        let resumed = try await web.evaluateJavaScript("window.firstPlaybackTime")
        XCTAssertEqual(try XCTUnwrap(resumed as? Double), position, accuracy: 0.25)
    }

    private func simulateStall(in web: WKWebView, recovers: Bool) async throws -> Double {
        try await waitUntil { try await web.evaluateJavaScript("tokenVideo.currentTime > 1") as? Bool == true }
        let stalled = try await web.callAsyncJavaScript("""
            tokenVideo.pause();
            Object.defineProperties(tokenVideo, {
                paused: { configurable: true, value: false },
                readyState: { configurable: true, value: HTMLMediaElement.HAVE_CURRENT_DATA }
            });
            tokenVideo.dispatchEvent(new Event("waiting"));
            return tokenVideo.currentTime;
            """, contentWorld: .page)
        let position = try XCTUnwrap(stalled as? Double)
        try await Task.sleep(for: .milliseconds(2500))
        guard recovers else { return position }
        _ = try await web.callAsyncJavaScript("""
            delete tokenVideo.paused;
            delete tokenVideo.readyState;
            await tokenVideo.play();
            return true;
            """, contentWorld: .page)
        try await waitUntil {
            try await web.evaluateJavaScript("""
                window.originalVideo === tokenVideo && !tokenVideo.paused && tokenVideo.currentTime > \(position + 1)
                """) as? Bool == true
        }
        return position
    }
#endif

    private func resumeAfterStartupPause(_ web: WKWebView, check: () -> Void) async throws {
        try await waitUntil {
            try await web.evaluateJavaScript("""
                !document.hidden && document.readyState === "complete" &&
                window.pausedVideo === tokenVideo && tokenVideo.paused
                """) as? Bool == true
        }
        check()
        _ = try await web.evaluateJavaScript("""
            delete HTMLVideoElement.prototype.play;
            document.dispatchEvent(new Event('visibilitychange'))
            """)
    }

    func testExternalVideoWithoutThumbnailShowsLoadingIndicatorUntilPlayback() async throws {
        let (cache, downloader) = try htmlCache()
        let item = DownloadableMediaDescriptor(
            collectionId: "offline", tokenId: "0", tokenIndex: 0,
            media: .video(url: URL(string: "https://example.invalid/0.mp4")!, fileExtension: "mp4")
        )
        let fixture = try ExternalDisplayIntegrationFixture(
            token: downloadableToken(item), size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 1 }
        let indicator = try fixture.loadingIndicator()
        XCTAssertTrue(indicator.isAnimating)
        XCTAssertFalse(indicator.isHidden)
        let video = try await Self.makeVideo()
        try await downloader.complete(0, data: video)
        try await waitUntil {
            guard !indicator.isAnimating else { return false }
            return try await fixture.webView.evaluateJavaScript("tokenVideo.currentTime > 0") as? Bool == true
        }
        XCTAssertTrue(indicator.isHidden)
        fixture.assertNoFallback()
    }

    func testExternalVideoWithoutThumbnailShowsUnavailableUntilCacheRecovery() async throws {
        let (cache, downloader) = try htmlCache()
        let item = DownloadableMediaDescriptor(
            collectionId: "offline", tokenId: "0", tokenIndex: 0,
            media: .video(url: URL(string: "https://example.invalid/0.mp4")!, fileExtension: "mp4")
        )
        let fixture = try ExternalDisplayIntegrationFixture(
            token: downloadableToken(item), size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 1 }
        try await fixture.blockRemoteRequests()
        await downloader.fail(0)
        let stack = try await waitForUnavailable(fixture)

        let video = try await Self.makeVideo()
        _ = try await cacheFile(video, for: item, cache: cache, downloader: downloader)
        try await waitUntil {
            guard stack.isHidden else { return false }
            return try await fixture.webView.evaluateJavaScript("tokenVideo.currentTime > 0") as? Bool == true
        }
    }

    private func waitForUnavailable(_ fixture: ExternalDisplayIntegrationFixture) async throws -> UIStackView {
        let indicator = try fixture.loadingIndicator()
        let stack = try XCTUnwrap(fixture.controller.view.subviews.compactMap { $0 as? UIStackView }.first)
        let message = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        try await waitUntil { !stack.isHidden && message.text == Strings.artworkUnavailable }
        XCTAssertFalse(message.isHidden)
        XCTAssertFalse(indicator.isAnimating)
        XCTAssertTrue(indicator.isHidden)
        return stack
    }

    private static let animatedGIF =
        "R0lGODlhAQABAIAAAAAAAP///yH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAQABAAACAkwBACH5BAAKAAAALAAAAAABAAEAAAICRAEAOw=="

    func testExternalGIFKeepsPlayingWhenLocalFileArrives() async throws {
        let (cache, downloader) = try htmlCache()
        let item = DownloadableMediaDescriptor(
            collectionId: "offline", tokenId: "0", tokenIndex: 0,
            media: .animatedImage(url: URL(string: "https://cdn.lil.org/nft/demo/0.gif")!, fileExtension: "gif")
        )
        let fixture = try ExternalDisplayIntegrationFixture(
            token: downloadableToken(item), size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 1 }
        try await fixture.blockRemoteRequests()
        let web = fixture.webView
        web.configuration.userContentController.addUserScript(WKUserScript(source: """
            const source = Object.getOwnPropertyDescriptor(HTMLImageElement.prototype, "src");
            Object.defineProperty(HTMLImageElement.prototype, "src", {
                get: source.get,
                set(url) {
                    const fixture = "data:image/gif;base64,\(Self.animatedGIF)";
                    source.set.call(this, url === "\(item.url.absoluteString)" ? fixture : url);
                }
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        await downloader.fail(0)
        let indicator = try fixture.loadingIndicator()
        try await waitUntil {
            guard !indicator.isAnimating else { return false }
            return try await web.evaluateJavaScript("""
                tokenImage.complete && tokenImage.naturalWidth === 1 && tokenImage.src.startsWith("data:")
                """) as? Bool == true
        }
        _ = try await web.evaluateJavaScript("window.originalImage = tokenImage; true")
        let gif = try XCTUnwrap(Data(base64Encoded: Self.animatedGIF))
        let file = try await cacheFile(gif, for: item, cache: cache, downloader: downloader)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(cache.knownLocalFileURL(for: item), file.fileURL)
        let retained = try await web.evaluateJavaScript("window.originalImage === tokenImage")
        XCTAssertEqual(retained as? Bool, true)
        fixture.assertNoFallback()
    }

    func testCachedGIFPreloadsLocalNeighborWithoutRestarting() async throws {
        let (cache, downloader) = try htmlCache()
        let gif = try XCTUnwrap(Data(base64Encoded: Self.animatedGIF))
        let items = (0...1).map { index in
            DownloadableMediaDescriptor(
                collectionId: "offline", tokenId: String(index), tokenIndex: index,
                media: .animatedImage(url: URL(string: "https://example.invalid/\(index).gif")!, fileExtension: "gif")
            )
        }
        let current = try await cacheFile(gif, for: items[0], cache: cache, downloader: downloader)
        let next = try await cacheFile(gif, for: items[1], cache: cache, downloader: downloader)
        let token = downloadableToken(items[0])
        let fixture = try ExternalDisplayIntegrationFixture(
            token: token, size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil {
            let source = try await fixture.webView.evaluateJavaScript("""
                tokenImage.complete && tokenImage.naturalWidth === 1 && tokenImage.getAttribute('src')
                """)
            return source as? String == current.imageURL.absoluteString
        }
        _ = try await fixture.webView.evaluateJavaScript("window.original = tokenImage; true")
        updateExternalDisplayToken(token, media: PlayerMediaRequest(items[0], adjacent: items[1]))
        try await waitUntil {
            let preload = try await fixture.webView.evaluateJavaScript("""
                window.__downloadableTokenImagePreloads?.at(-1)?.didLoad &&
                window.__downloadableTokenImagePreloads.at(-1).url
                """)
            return preload as? String == next.imageURL.absoluteString
        }
        let same = try await fixture.webView.evaluateJavaScript("window.original === tokenImage")
        XCTAssertEqual(same as? Bool, true)
        fixture.assertNoFallback()
        let requests = await downloader.requests
        XCTAssertEqual(requests.map(\.sourceURL), items.map(\.url))
    }

    func testCachedVideoPlaysFromDiskWithoutAnotherDownload() async throws {
        let (cache, downloader) = try htmlCache()
        let item = DownloadableMediaDescriptor(
            collectionId: "offline", tokenId: "0", tokenIndex: 0,
            media: .video(url: URL(string: "https://example.invalid/0.mp4")!, fileExtension: "mp4")
        )
        let video = try await Self.makeVideo()
        let file = try await cacheFile(video, for: item, cache: cache, downloader: downloader)
        let fixture = try ExternalDisplayIntegrationFixture(
            token: downloadableToken(item), size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        fixture.pauseVideoOnStartup()
        let indicator = try fixture.loadingIndicator()
        XCTAssertTrue(indicator.isAnimating)
        try await resumeAfterStartupPause(fixture.webView) { XCTAssertFalse(indicator.isHidden) }
        try await waitUntil {
            guard indicator.isHidden else { return false }
            let source = try await fixture.webView.evaluateJavaScript("""
                tokenVideo.readyState >= 2 && !tokenVideo.paused && tokenVideo.currentTime > 0 &&
                tokenVideo.getAttribute('src')
                """)
            return source as? String == file.fileURL.absoluteString
        }
        fixture.assertNoFallback()
        let requests = await downloader.requests
        XCTAssertEqual(requests.map(\.sourceURL), [item.url])
    }

    private func downloadableToken(_ descriptor: DownloadableMediaDescriptor) -> GeneratedToken {
        GeneratedToken(
            fullCollectionId: descriptor.collectionId, collectionName: "Fixture", address: "",
            id: descriptor.tokenId, tokenIndex: descriptor.tokenIndex, content: .downloadable(descriptor),
            displayName: "", displayTokenId: "", url: nil
        )
    }

    private func cacheFile(
        _ data: Data, for item: DownloadableMediaDescriptor,
        cache: DownloadableMediaCache, downloader: ExternalDisplayHTMLDownloader
    ) async throws -> PlayerMediaMetadata.FileVersion {
        let index = await downloader.requests.count
        let load = Task { await cache.file(for: item) }
        defer { load.cancel() }
        try await waitUntil { await downloader.requests.count > index }
        try await downloader.complete(index, data: data)
        let file = await load.value
        return try await .load(fileURL: XCTUnwrap(file), descriptor: item)
    }

    @concurrent
    nonisolated private static func makeVideo(frameCount: Int = 12) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA), size: .init(width: 64, height: 64)
        )
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frameCount {
            var frame = try CVMutablePixelBuffer(attributes)
            frame.accessUnsafeMutableRawPlaneBytes { planes in
                let color: UInt32 = index < 6 ? 0xff357fbd : 0xffe56525
                _ = planes[0].bytes.initializeMemory(as: UInt32.self, repeating: color)
            }
            try await receiver.append(CVReadOnlyPixelBuffer(frame), with: CMTime(value: Int64(index), timescale: 6))
        }
        receiver.finish()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        return try Data(contentsOf: url)
    }

    func testImagePreloadFollowsBackwardAndWidgetOrderWithoutReloading() async throws {
        let gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
        let items = (0..<6).map { index in
            let url = URL(string: "data:image/gif;name=\(index);base64,\(gif)")!
            return DownloadableMediaDescriptor(
                collectionId: "fixture", tokenId: String(index), tokenIndex: index,
                media: .animatedImage(url: url, fileExtension: "gif")
            )
        }
        let current = items[3]
        let token = GeneratedToken(
            fullCollectionId: current.collectionId, collectionName: "Fixture", address: "",
            id: current.tokenId, tokenIndex: current.tokenIndex, content: .downloadable(current),
            displayName: "", displayTokenId: "", url: nil
        )
        let context = PlayerTokenContext(collectionId: current.collectionId, tokenIndex: 3, tokenCount: items.count)
        let builder = PlayerMediaWindowBuilder { _, index in items[index] }
        let backward = try XCTUnwrap(builder.makeWindow(context: context, direction: .backward))
        let fixture = try ExternalDisplayIntegrationFixture(
            token: token, size: CGSize(width: 360, height: 480),
            media: PlayerMediaRequest(current, adjacent: backward.adjacentDescriptor)
        )
        defer { fixture.close() }
        func waitForPreload(_ item: DownloadableMediaDescriptor) async throws {
            try await waitUntil {
                let url = try await fixture.webView.evaluateJavaScript("""
                    window.__downloadableTokenImagePreloads?.at(-1)?.didLoad &&
                    window.__downloadableTokenImagePreloads.at(-1).url
                    """)
                return url as? String == item.url.absoluteString
            }
        }
        try await waitForPreload(items[2])
        _ = try await fixture.webView.evaluateJavaScript("window.original = tokenImage; true")

        let insertion = PlayerWidgetTokenInsertion(
            insertedToken: token, insertedTokenIndex: 3,
            anchorProgress: .init(
                collectionId: current.collectionId, collectionName: token.collectionName,
                tokenId: items[5].tokenId, tokenIndex: 5, tokenCount: items.count, hasViewedToEnd: false
            ),
            isAnchorProgressResolved: true
        )
        let widget = try XCTUnwrap(builder.makeWindow(context: context, direction: .forward, insertion: insertion))
        updateExternalDisplayToken(token, media: PlayerMediaRequest(current, adjacent: widget.adjacentDescriptor))
        try await waitForPreload(items[5])
        let same = try await fixture.webView.evaluateJavaScript("window.original === tokenImage")
        XCTAssertEqual(same as? Bool, true)
    }

    func testDuplicateTokenIDsDisplayEachRowsArtwork() async throws {
        func token(at index: Int) -> GeneratedToken {
            GeneratedToken(
                fullCollectionId: "fixture", collectionName: "Fixture", address: "",
                id: "duplicate", tokenIndex: index,
                content: .web(.html("<script>window.tokenData = {tokenId: 'duplicate', hash: 'row-\(index)'}</script>")),
                displayName: "", displayTokenId: "", url: nil
            )
        }

        let fixture = try ExternalDisplayIntegrationFixture(token: token(at: 1), size: CGSize(width: 360, height: 480))
        defer { fixture.close() }
        try await waitUntil { try await fixture.snapshot()["hash"] as? String == "row-1" }
        updateExternalDisplayToken(token(at: 3))
        try await waitUntil { try await fixture.snapshot()["hash"] as? String == "row-3" }
    }

    func testTerraformsLoadsProtectedInlineHTMLAndSurvivesResize() async throws {
        updateExternalDisplayToken(.empty)
        let (cache, downloader) = try htmlCache()
        let token = try terraformsToken(index: 0)
        let fixture = try ExternalDisplayIntegrationFixture(
            token: token, size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 1 }
        let urls = await downloader.requests.map(\.sourceURL.absoluteString)
        XCTAssertEqual(urls, ["https://tokens.mathcastles.xyz/terraforms/token-html/\(token.id)?ext=html"])
        try await downloader.complete(0)
        try await waitUntil { try await fixture.isShowingHTML(token.id) }
        let initial = try await fixture.htmlSnapshot()
        assertProtectedHTML(initial)
        fixture.resize(to: CGSize(width: 640, height: 400))
        try await waitUntil {
            let resized = try await fixture.htmlSnapshot()
            return resized["tokenId"] as? String == token.id && resized["width"] as? Double != initial["width"] as? Double
        }
        let resized = try await fixture.htmlSnapshot()
        assertProtectedHTML(resized)
        XCTAssertGreaterThan(try XCTUnwrap(resized["width"] as? Double), 0)
        XCTAssertGreaterThan(try XCTUnwrap(resized["height"] as? Double), 0)
        fixture.assertNoFallback()
        let requestCount = await downloader.requests.count
        XCTAssertEqual(requestCount, 1)
    }

    func testTerraformsShowsUnavailableUntilCachedHTMLArrives() async throws {
        let (cache, downloader) = try htmlCache()
        let token = try terraformsToken(index: 0)
        let item = try XCTUnwrap(token.downloadableMediaDescriptor)
        let fixture = try ExternalDisplayIntegrationFixture(
            token: token, size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 1 }
        await downloader.fail(0)
        let stack = try await waitForUnavailable(fixture)
        let html = "<html><body data-token='recovered'></body></html>"
        _ = try await cacheFile(Data(html.utf8), for: item, cache: cache, downloader: downloader)
        try await waitUntil {
            guard stack.isHidden else { return false }
            return try await fixture.isShowingHTML("recovered")
        }
    }

    func testTerraformsKeepsProtectedCachedHTMLWhenTemporaryFileCannotBeWritten() async throws {
        updateExternalDisplayToken(.empty)
        let (cache, downloader) = try htmlCache()
        let token = try terraformsToken(index: 0)
        let item = try XCTUnwrap(token.downloadableMediaDescriptor)
        let html = "<html><body data-token='stored'><script>window.fixtureRuns = 1</script></body></html>"
        let file = try await cacheFile(Data(html.utf8), for: item, cache: cache, downloader: downloader)
        let directory = cache.webViewHTMLDirectoryURL
        let blocker = directory.deletingLastPathComponent()
            .appendingPathComponent(directory.lastPathComponent, isDirectory: false)
        try Data([0]).write(to: blocker)

        let fixture = try ExternalDisplayIntegrationFixture(
            token: token, size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { try await fixture.isShowingHTML("stored") }
        let snapshot = try await fixture.htmlSnapshot()
        assertProtectedHTML(snapshot)
        fixture.assertNoFallback()
        XCTAssertEqual(try String(contentsOf: file.fileURL, encoding: .utf8), html)
        let requests = await downloader.requests
        XCTAssertEqual(requests.map(\.sourceURL), [item.url])
    }

    func testTerraformsRedownloadsMissingHTMLWithStaleCacheIndex() async throws {
        updateExternalDisplayToken(.empty)
        let (cache, downloader) = try htmlCache()
        let token = try terraformsToken(index: 0)
        let descriptor = try XCTUnwrap(token.downloadableMediaDescriptor)
        let file = try await cacheFile(
            Data("<html><body>original</body></html>".utf8), for: descriptor, cache: cache, downloader: downloader
        )
        try FileManager.default.removeItem(at: file.fileURL)
        XCTAssertEqual(cache.knownLocalFileURL(for: descriptor), file.fileURL)

        let fixture = try ExternalDisplayIntegrationFixture(
            token: token, size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 2 }
        try await downloader.complete(1)
        try await waitUntil { try await fixture.isShowingHTML(token.id) }
        let snapshot = try await fixture.htmlSnapshot()
        assertProtectedHTML(snapshot)
        fixture.assertNoFallback()
        let requests = await downloader.requests
        XCTAssertEqual(requests.map(\.sourceURL), [descriptor.url, descriptor.url])
    }

    func testLateHTMLDownloadCannotReplaceNewExternalDisplayToken() async throws {
        updateExternalDisplayToken(.empty)
        let (cache, downloader) = try htmlCache()
        let first = try terraformsToken(index: 0)
        let second = try terraformsToken(index: 1)
        let fixture = try ExternalDisplayIntegrationFixture(
            token: first, size: CGSize(width: 360, height: 480), mediaCache: cache
        )
        defer { fixture.close() }
        try await waitUntil { await downloader.requests.count == 1 }
        updateExternalDisplayToken(second)
        try await waitUntil { await downloader.requests.count == 2 }
        try await downloader.complete(1)
        try await waitUntil { try await fixture.isShowingHTML(second.id) }
        try await downloader.complete(0)
        try await Task.sleep(for: .milliseconds(250))
        let current = try await fixture.htmlSnapshot()
        XCTAssertEqual(current["tokenId"] as? String, second.id)
        assertProtectedHTML(current)
        fixture.assertNoFallback()
    }

    private func htmlCache() throws -> (DownloadableMediaCache, ExternalDisplayHTMLDownloader) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let downloader = ExternalDisplayHTMLDownloader()
        let cache = DownloadableMediaCache(
            layout: .init(cacheRoot: root.appendingPathComponent("cache"), stagingRoot: root.appendingPathComponent("staging")),
            downloader: downloader, imageDecoder: DownloadableMediaImageDecoder(), observesMemoryWarnings: false
        )
        addTeardownBlock {
            await MainActor.run { cache.cancelAllDownloads() }
            await downloader.cancelAll()
            try? FileManager.default.removeItem(at: root)
        }
        return (cache, downloader)
    }

    private func terraformsToken(index: Int) throws -> GeneratedToken {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "terraforms"))
        return try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: index))
    }

    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(10)
        var lastError: Error?
        while Date() < deadline {
            do {
                if try await condition() { return }
                lastError = nil
            } catch {
                lastError = error
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let detail = lastError.map { " (\($0))" } ?? ""
        XCTFail("External display did not reach the expected state\(detail)", file: file, line: line)
        throw URLError(.timedOut)
    }

    private func assertProtectedHTML(_ state: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(state["policy"] as? String, ArtworkAssetPolicy.contentSecurityPolicy, file: file, line: line)
        XCTAssertEqual(state["source"] as? String, "", file: file, line: line)
        XCTAssertEqual(state["inline"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(state["runs"] as? Int, 1, file: file, line: line)
    }

    func testControllerPreservesDirectAndCalibratedRenderingAcrossTokensAndResize() async throws {
        updateExternalDisplayToken(.empty)
        defer { updateExternalDisplayToken(.empty) }
        let hypertype = "0xbb5471c292065d3b01b2e81e299267221ae9a2500"
        let autopoiesis = "0x47a91457a3a1f700097199fd63c039c4784384ab80"
        let first = try token(collectionId: hypertype, index: 0)
        let fixture = try ExternalDisplayIntegrationFixture(token: first.generated, size: CGSize(width: 360, height: 480))
        defer { fixture.close() }
        XCTAssertFalse(fixture.webView.configuration.suppressesIncrementalRendering)

        _ = try await ready(fixture, token: first.bundled, calibrated: false, expectedDocuments: 1)
        let second = try token(collectionId: hypertype, index: 1)
        updateExternalDisplayToken(second.generated)
        _ = try await ready(fixture, token: second.bundled, calibrated: false, expectedDocuments: 2)
        XCTAssertTrue(try XCTUnwrap(ExternalDisplayIntegrationFixture.webViews(in: fixture.controller.view).first) === fixture.webView)

        let calibrated = try token(collectionId: autopoiesis, index: 0)
        updateExternalDisplayToken(calibrated.generated)
        let initial = try await ready(fixture, token: calibrated.bundled, calibrated: true, expectedDocuments: 3)
        let initialGeneration = try XCTUnwrap(initial["generation"] as? String)
        XCTAssertEqual(fixture.webView.artworkRenderedSize, CGSize(width: 360, height: 480))

        fixture.resize(to: CGSize(width: 520, height: 380))
        fixture.resize(to: CGSize(width: 640, height: 360))
        let resized = try await ready(fixture, token: calibrated.bundled, calibrated: true, expectedDocuments: 4)
        let resizedGeneration = try XCTUnwrap(resized["generation"] as? String)
        XCTAssertNotEqual(resizedGeneration, initialGeneration)
        XCTAssertEqual(fixture.webView.artworkRenderedSize, CGSize(width: 640, height: 360))
        XCTAssertEqual(try XCTUnwrap(resized["width"] as? Double) * Double(fixture.webView.pageZoom), 640, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(resized["height"] as? Double) * Double(fixture.webView.pageZoom), 360, accuracy: 2)

        fixture.resize(to: CGSize(width: 640, height: 360))
        updateExternalDisplayToken(calibrated.generated)
        let unchanged = try await ready(fixture, token: calibrated.bundled, calibrated: true, expectedDocuments: 4)
        XCTAssertEqual(unchanged["generation"] as? String, resizedGeneration)
        fixture.assertNoFallback()
        let attachment = XCTAttachment(string: String(decoding: try JSONSerialization.data(withJSONObject: ["documents": fixture.probe.documents, "final": unchanged], options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
        attachment.name = "External display controller integration"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func token(collectionId: String, index: Int) throws -> (generated: GeneratedToken, bundled: CollectionTokens.Item) {
        let generated = try XCTUnwrap(TokenGenerator.generateToken(specificCollectionId: collectionId, tokenIndex: index))
        let bundled = try XCTUnwrap(TokenGenerator.webGenerativeToken(specificCollectionId: collectionId, tokenIndex: index))
        XCTAssertEqual(generated.id, bundled.id)
        XCTAssertEqual(generated.fullCollectionId, collectionId)
        XCTAssertNil(generated.media)
        XCTAssertTrue(generated.isWebGenerative)
        return (generated, bundled)
    }

    private func ready(
        _ fixture: ExternalDisplayIntegrationFixture,
        token: CollectionTokens.Item,
        calibrated: Bool,
        expectedDocuments: Int
    ) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            if !fixture.probe.errors.isEmpty {
                XCTFail(fixture.probe.errors.joined(separator: "\n"))
                throw NSError(domain: "ExternalDisplayArtworkError", code: 1)
            }
            if let snapshot = try? await fixture.snapshot(), snapshot["tokenId"] as? String == token.id,
               snapshot["ready"] as? Bool == true, fixture.probe.documents.count >= expectedDocuments {
                let quality = snapshot["quality"] as? [String: Any]
                let painted = calibrated
                    ? snapshot["drawn"] as? Bool == true && (snapshot["canvases"] as? Int ?? 0) > 0
                        && (quality?["factor"] as? Double ?? .infinity) <= 1.02 && fixture.webView.artworkIsPresented
                    : snapshot["svgPaint"] as? Bool == true
                if painted {
                    XCTAssertEqual(snapshot["hash"] as? String, token.hash)
                    XCTAssertEqual(fixture.webView.usesStableArtworkPresentation, calibrated)
                    if calibrated {
                        let profile = try XCTUnwrap(snapshot["startupProfile"] as? [String: Any])
                        XCTAssertEqual(profile["authoredPixelDensity"] as? Double, 1)
                    } else {
                        XCTAssertNil(snapshot["startupProfile"] as? [String: Any])
                        let rect = try XCTUnwrap(snapshot["svg"] as? [String: Double])
                        XCTAssertGreaterThanOrEqual(try XCTUnwrap(rect["x"]), -1)
                        XCTAssertGreaterThanOrEqual(try XCTUnwrap(rect["y"]), -1)
                        XCTAssertLessThanOrEqual(try XCTUnwrap(rect["right"]), try XCTUnwrap(snapshot["width"] as? Double) + 1)
                        XCTAssertLessThanOrEqual(try XCTUnwrap(rect["bottom"]), try XCTUnwrap(snapshot["height"] as? Double) + 1)
                    }
                    XCTAssertEqual(fixture.probe.documents.count, expectedDocuments)
                    XCTAssertEqual(fixture.probe.documents.last?["tokenId"] as? String, token.id)
                    XCTAssertEqual(fixture.probe.documents.last?["hash"] as? String, token.hash)
                    fixture.assertNoFallback()
                    return snapshot
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("External-display artwork did not settle for token \(token.id); documents=\(fixture.probe.documents.count), errors=\(fixture.probe.errors)")
        throw NSError(domain: "ExternalDisplayReadiness", code: 1)
    }
}
