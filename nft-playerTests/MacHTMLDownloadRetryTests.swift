import AppKit
import WebKit
import XCTest
@testable import NFT_Player

nonisolated final class MacHTMLDownloadRetryTests: XCTestCase {}

@MainActor
extension MacHTMLDownloadRetryTests {
    func testRetryDownloadsMissingUnreadableAndBlankHTMLBeforeRevealingArtwork() async throws {
        var failures: [Data?] = [nil, Data([0xff, 0xfe, 0xff]), Data(" \t\r\n".utf8)]
#if DEBUG
        failures.append(Data("<html><body></body></html>".utf8))
#endif
        try await verifyRetry(failures: failures)
    }

#if DEBUG
    func testBlankHTMLWithoutThumbnailOffersRetryAndRevealsReplacement() async throws {
        try await verifyRetry(failures: [Data("<html><body></body></html>".utf8)], withThumbnail: false)
    }

    func testRetryReplacesCorruptCachedGIF() async throws {
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        try await verifyRetry(
            kind: .animatedImage(url: URL(string: "https://example.invalid/1.gif")!, fileExtension: "gif"),
            failures: [Data("not a GIF".utf8)], artwork: gif, cached: true
        )
    }

    func testRetryReplacesCorruptCachedSVG() async throws {
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='50' height='50'><rect width='50' height='50'/></svg>"
        try await verifyRetry(
            kind: .animatedImage(url: URL(string: "https://example.invalid/1.svg")!, fileExtension: "svg"),
            failures: [Data("<svg".utf8)], artwork: Data(svg.utf8), cached: true
        )
    }
#endif

    func testGIFKeepsPlayingAfterDownloadAndReopensFromCache() async throws {
        try await verifyGIFRecovery(remoteFails: false)
    }

    func testFailedGIFFallbackUsesRecoveredFileImmediately() async throws {
        try await verifyGIFRecovery(remoteFails: true)
    }

    private func verifyGIFRecovery(remoteFails: Bool) async throws {
        let encoded = "R0lGODlhAQABAIAAAAAAAP///yH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAQABAAACAkwBACH5BAAKAAAALAAAAAABAAEAAAICRAEAOw=="
        let gif = try XCTUnwrap(Data(base64Encoded: encoded))
        let url = try XCTUnwrap(URL(string: "data:image/gif;base64,\(remoteFails ? "AAAA" : encoded)"))
        let (gate, release) = AsyncStream<Void>.makeStream()
        let downloader = ArtworkFixtureDownloader(failures: [nil], artwork: gif, successGate: gate)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer {
            release.finish()
            cleanup()
        }
        let descriptor = CollectionCatalogDownloadableMediaDescriptor(
            collectionId: "local-artwork", tokenId: "1", tokenIndex: 0,
            media: .animatedImage(url: url, fileExtension: "gif")
        )
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(descriptor), displayName: "1", displayTokenId: "1", url: nil
        )
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        let preview = try XCTUnwrap(descendants(media).compactMap { $0 as? MacPlayerCardTransitionCanvas }.first)
        try await waitUntil { remoteFails ? preview.isHidden : preview.superview == nil }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        let source = try await web.evaluateJavaScript("window.playingGIF = tokenImage; tokenImage.getAttribute('src')")
        XCTAssertEqual(source as? String, url.absoluteString)

        let window = PlayerDownloadableMediaWindow(
            currentDescriptor: descriptor, descriptors: [descriptor], decodedDescriptors: [], adjacentDescriptor: nil
        )
        media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: nil)
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)
        try await waitUntil { await downloader.requests >= 2 }
        XCTAssertNil(cache.knownLocalFileURL(for: descriptor))
        XCTAssertTrue(web.isDescendant(of: media))
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)
        let playing = "window.playingGIF === tokenImage && tokenImage.complete && tokenImage.naturalWidth === 1"
        let before = try await web.evaluateJavaScript(playing)
        XCTAssertEqual(before as? Bool, !remoteFails)

        release.finish()
        try await waitUntil { cache.knownLocalFileURL(for: descriptor) != nil }
        if !remoteFails {
            try await waitUntil { media.displayedMediaFrameInWindow == CGRect(x: 50, y: 0, width: 300, height: 300) }
            let after = try await web.callAsyncJavaScript("""
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                return \(playing);
                """, contentWorld: .page) as? Bool
            XCTAssertEqual(after, true)
            XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)
            media.suspendContent()
            media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: nil)
            media.layoutSubtreeIfNeeded()
        }
        try await waitUntil {
            guard let file = cache.knownLocalFileURL(for: descriptor), !web.isLoading,
                  preview.superview == nil else { return false }
            let local = try? await web.evaluateJavaScript(
                "tokenImage.complete && tokenImage.naturalWidth === 1 && tokenImage.getAttribute('src')"
            )
            return local as? String == file.absoluteString && !web.isHiddenOrHasHiddenAncestor
        }
        XCTAssertNil(preview.superview)
        XCTAssertFalse(descendants(media).contains { ($0 as? NSButton)?.title == Strings.retry })
    }

    func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ ready: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for media playback", file: file, line: line)
    }

    func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    func makeFixture(downloader: ArtworkFixtureDownloader)
        -> (MacPlayerMediaContainerView, DownloadableMediaCache, @MainActor () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: root.appendingPathComponent("cache"),
            stagingRoot: root.appendingPathComponent("staging")
        )
        let cache = DownloadableMediaCache(
            layout: layout, downloader: downloader, notificationCenter: NotificationCenter()
        )
        let media = MacPlayerMediaContainerView(playerMenuDelegate: nil, mediaCache: cache)
        let window = makeArtworkTestWindow(content: media)
        return (media, cache, {
            media.cleanup()
            window.close()
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: root)
        })
    }

    private func verifyRetry(
        kind: GeneratedTokenMedia = .html(url: URL(string: "https://example.invalid/1.html")!, fileExtension: "html"),
        failures: [Data?],
        artwork: Data = Data("<svg width='50' height='50'><rect width='50' height='50'/></svg>".utf8),
        withThumbnail: Bool = true,
        cached: Bool = false
    ) async throws {
        let downloader = ArtworkFixtureDownloader(failures: failures, artwork: artwork)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }

        let descriptor = CollectionCatalogDownloadableMediaDescriptor(
            collectionId: "local-artwork", tokenId: "1", tokenIndex: 0, media: kind
        )
        if cached {
            let url = await cache.file(for: descriptor)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(url)), failures[0])
        }
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(descriptor), displayName: "1", displayTokenId: "1", url: nil
        )
        let image = NSImage(size: CGSize(width: 60, height: 60), flipped: false) { rect in
            NSColor.orange.setFill()
            rect.fill()
            return true
        }
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        if withThumbnail { media.showOpeningThumbnail(image, for: token) }
        media.layoutSubtreeIfNeeded()

        func retryButton() -> NSButton? {
            descendants(media).compactMap { $0 as? NSButton }.first { $0.title == Strings.retry }
        }
        func webView() -> PlayerWebView? {
            descendants(media).compactMap { $0 as? PlayerWebView }.first
        }
        let preview = descendants(media).compactMap { $0 as? MacPlayerCardTransitionCanvas }.first
        XCTAssertEqual(preview != nil, withThumbnail)
        let webDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while webView() == nil, ContinuousClock.now < webDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let web = try XCTUnwrap(webView())
#if DEBUG
        web.presentationTimeoutForTesting = .seconds(1)
#endif
        for attempt in 1...failures.count {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while retryButton() == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let requests = await downloader.requests
            let button = try XCTUnwrap(retryButton(), "Expected Retry after response \(attempt), received \(requests) responses")
            XCTAssertEqual(requests, attempt)
            if let preview { XCTAssertTrue(preview.isHidden) }
#if DEBUG
            if attempt == failures.count { web.presentationTimeoutForTesting = nil }
#endif
            button.performClick(nil)
            if let preview { XCTAssertFalse(preview.isHidden) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        if let preview {
            while preview.superview != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNil(preview.superview)
        } else {
            let probe = "!!window.frames[0]?.document.querySelector('svg rect')"
            while (try? await web.evaluateJavaScript(probe)) as? Bool != true, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let visible = try await web.evaluateJavaScript(probe)
            XCTAssertEqual(visible as? Bool, true)
        }
        let requests = await downloader.requests
        XCTAssertEqual(requests, failures.count + 1)
        XCTAssertNil(retryButton())
        let url = try XCTUnwrap(cache.knownLocalFileURL(for: descriptor))
        XCTAssertEqual(try Data(contentsOf: url), artwork)
    }
}

actor ArtworkFixtureDownloader: DownloadableMediaDownloading {
    private let failures: [Data?]
    private let artwork: Data
    private let successGate: AsyncStream<Void>?
    private(set) var requests = 0

    init(failures: [Data?], artwork: Data, successGate: AsyncStream<Void>? = nil) {
        self.failures = failures
        self.artwork = artwork
        self.successGate = successGate
    }

    func download(_ request: DownloadableMediaDownloadRequest) async -> DownloadableMediaDownloadResult {
        requests += 1
        guard let data = requests <= failures.count ? failures[requests - 1] : artwork else {
            return .failure(.transport)
        }
        if let successGate {
            for await _ in successGate {}
        }
        let url = request.stagingRoot.appendingPathComponent(request.id.uuidString)
        do {
            try FileManager.default.createDirectory(at: request.stagingRoot, withIntermediateDirectories: true)
            try data.write(to: url)
            return .success(stagedURL: url, sourceURL: request.sourceURL)
        } catch {
            return .failure(.staging)
        }
    }

    func setPriority(_ priority: Float, for requestID: UUID, revision: UInt64) {}
    func cancel(requestID: UUID) {}
    func cancelAll() {}
}
