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

    private func verifyRetry(
        kind: GeneratedTokenMedia = .html(url: URL(string: "https://example.invalid/1.html")!, fileExtension: "html"),
        failures: [Data?],
        artwork: Data = Data("<svg width='50' height='50'><rect width='50' height='50'/></svg>".utf8),
        withThumbnail: Bool = true,
        cached: Bool = false
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: root.appendingPathComponent("cache"),
            stagingRoot: root.appendingPathComponent("staging")
        )
        let downloader = FixtureDownloader(failures: failures, artwork: artwork)
        let cache = DownloadableMediaCache(
            layout: layout, downloader: downloader, notificationCenter: NotificationCenter()
        )
        let media = MacPlayerMediaContainerView(playerMenuDelegate: nil, mediaCache: cache)
        let window = makeArtworkTestWindow(content: media)
        defer {
            media.cleanup()
            window.close()
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: root)
        }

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

        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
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

private actor FixtureDownloader: DownloadableMediaDownloading {
    private let failures: [Data?]
    private let artwork: Data
    private(set) var requests = 0

    init(failures: [Data?], artwork: Data) {
        self.failures = failures
        self.artwork = artwork
    }

    func download(_ request: DownloadableMediaDownloadRequest) async -> DownloadableMediaDownloadResult {
        requests += 1
        guard let data = requests <= failures.count ? failures[requests - 1] : artwork else {
            return .failure(.transport)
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
