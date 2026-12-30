import AppKit
import PlayerMedia
@_spi(Testing) import PlayerMediaCache
import WebKit
import XCTest
@testable import NFT_Player

nonisolated final class MacHTMLDownloadRetryTests: XCTestCase {}

@MainActor
extension MacHTMLDownloadRetryTests {
    func testRetryPreservesZoomAfterMissingHTML() async throws {
        try await verifyRetry(failures: [nil])
    }

    func testRetryPreservesZoomAfterWhitespaceOnlyHTML() async throws {
        try await verifyRetry(failures: [Data(" \t\r\n".utf8)])
    }

    func testRetryReplacesEmptyHTMLAfterWebKitParsesIt() async throws {
        try await verifyRetry(failures: [
            Data("<!doctype html><html><head><meta charset='utf-8'></head><body></body></html>".utf8),
            Data(#"<html><head><meta http-equiv="Content-Type" content="text/html; charset=utf-8"></head><body></body></html>"#.utf8),
            Data("<body><!--placeholder--></body>".utf8),
            Data("<head><title lang='en'>Loading</title></head><body><div id='root'></div></body>".utf8),
            Data("<body>&nbsp;</body>".utf8)
        ], withThumbnail: false)
    }

    func testRetryDownloadsMissingUnreadableAndBlankHTMLBeforeRevealingArtwork() async throws {
        var failures: [Data?] = [nil, Data([0xff, 0xfe, 0xff]), Data(" \t\r\n".utf8)]
#if DEBUG
        failures.append(Data("<html><body></body></html>".utf8))
#endif
        try await verifyRetry(failures: failures)
    }

#if DEBUG
    func testTimeoutDuringGIFValidationRetriesTheCachedImageOffline() async throws {
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let downloader = ArtworkFixtureDownloader(failures: [gif, nil], artwork: gif)
        let (gate, release) = AsyncStream<Void>.makeStream()
        var reads = 0
        let (media, cache, cleanup) = makeFixture(downloader: downloader) { file, descriptor in
            let version = await PlayerMediaFileVersion.load(fileURL: file, descriptor: descriptor)
            reads += 1
            if reads == 2 {
                for await _ in gate {}
            }
            return version
        }
        defer {
            release.finish()
            cleanup()
        }
        let descriptor = PlayerMediaDescriptor(
            collectionId: "slow-gif", tokenId: "1", tokenIndex: 0,
            media: .animatedImage(url: URL(string: "https://example.invalid/1.gif")!, fileExtension: "gif")
        )
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(descriptor), displayName: "1", displayTokenId: "1", url: nil
        )
        let cached = await cache.file(for: descriptor)
        let file = try XCTUnwrap(cached)
        let generation = try XCTUnwrap(cache.fileGeneration(for: file))
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil { reads == 2 }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        let decoded = try await web.evaluateJavaScript("tokenImage.complete && tokenImage.naturalWidth === 1")
        XCTAssertEqual(decoded as? Bool, true)
        func retryButton() -> NSButton? {
            descendants(media).compactMap { $0 as? NSButton }.first { $0.title == Strings.retry }
        }
        web.presentationTimeoutForTesting = .zero
        try await waitUntil { retryButton() != nil }
        web.presentationTimeoutForTesting = nil
        try XCTUnwrap(retryButton()).performClick(nil)
        release.finish()
        try await waitUntil { web.presentedMediaSize == CGSize(width: 1, height: 1) }
        XCTAssertNil(retryButton())
        XCTAssertEqual(cache.fileGeneration(for: file), generation)
        XCTAssertEqual(try Data(contentsOf: file), gif)
        let requests = await downloader.requests
        XCTAssertEqual(requests, 1)
    }

    func testRetrySurvivesEvictionDuringPreparationAndFailedReacquisition() async throws {
        let html = Data("<svg width='50' height='50'><rect width='50' height='50'/></svg>".utf8)
        let downloader = ArtworkFixtureDownloader(failures: [nil, html, nil], artwork: html)
        let (gate, release) = AsyncStream<Void>.makeStream()
        var preparing: PlayerMediaFileVersion?
        let (media, cache, cleanup) = makeFixture(downloader: downloader) { file, descriptor in
            let version = await PlayerMediaFileVersion.load(fileURL: file, descriptor: descriptor)
            if preparing == nil {
                preparing = version
                for await _ in gate {}
            }
            return version
        }
        defer {
            release.finish()
            cleanup()
        }
        let descriptor = PlayerMediaDescriptor(
            collectionId: "retry-html", tokenId: "1", tokenIndex: 0,
            media: .html(url: URL(string: "https://example.invalid/1.html")!, fileExtension: "html")
        )
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(descriptor), displayName: "1", displayTokenId: "1", url: nil
        )
        func retryButton() -> NSButton? {
            descendants(media).compactMap { $0 as? NSButton }.first { $0.title == Strings.retry }
        }
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil { retryButton() != nil }
        let button = try XCTUnwrap(retryButton())
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        try await waitUntil { preparing != nil }
        let metadata = try XCTUnwrap(preparing)
        let generation = try XCTUnwrap(cache.fileGeneration(for: metadata.fileURL))
        await cache.discardFailedWebMedia(metadata.withGeneration(generation))
        XCTAssertNil(cache.knownLocalFileURL(for: descriptor))
        release.finish()
        try await waitUntil { await downloader.requests == 3 && !media.isResolvingMediaForTesting }
        XCTAssertTrue(retryButton() === button)
        XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
        button.performClick(nil)
        try await waitUntil {
            guard let web = self.descendants(media).compactMap({ $0 as? PlayerWebView }).first else { return false }
            return (try? await web.evaluateJavaScript("!!window.frames[0]?.document.querySelector('svg rect')")) as? Bool == true
        }
        XCTAssertNil(retryButton())
        let requests = await downloader.requests
        XCTAssertEqual(requests, 4)
    }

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

    func testFailedGIFFallbackOffersRetryAndPreservesZoom() async throws {
        let broken = try XCTUnwrap(URL(string: "data:image/gif;base64,AAAA"))
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        try await verifyRetry(
            kind: .animatedImage(url: broken, fileExtension: "gif"), failures: [nil], artwork: gif
        )
    }

    func testPendingRemoteGIFSurvivesLocalEvictionAndFailedRetry() async throws {
        let encoded = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
        let gif = try XCTUnwrap(Data(base64Encoded: encoded))
        let url = try XCTUnwrap(URL(string: "data:image/gif;base64,\(encoded)"))
        let downloader = ArtworkFixtureDownloader(failures: [nil, gif, nil], artwork: gif)
        let (gate, release) = AsyncStream<Void>.makeStream()
        var preparing: PlayerLocalMedia.Version?
        let (media, cache, cleanup) = makeFixture(downloader: downloader) { file, descriptor in
            let version = await PlayerLocalMedia.Version.load(fileURL: file, descriptor: descriptor)
            preparing = version
            for await _ in gate {}
            return version
        }
        defer {
            release.finish()
            cleanup()
        }
        let descriptor = PlayerMediaDescriptor(
            collectionId: "pending-remote", tokenId: "1", tokenIndex: 0,
            media: .animatedImage(url: url, fileExtension: "gif")
        )
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(descriptor), displayName: "1", displayTokenId: "1", url: nil
        )
        let originalBounds = media.bounds
        media.bounds.size = CGSize(width: 1, height: 1)
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        try await waitUntil { self.descendants(media).contains { $0 is PlayerWebView } }
        media.layoutSubtreeIfNeeded()
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        let preview = try XCTUnwrap(descendants(media).compactMap { $0 as? MacPlayerCardTransitionCanvas }.first)
        XCTAssertLessThanOrEqual(web.bounds.width, 5)

        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        try await waitUntil { preparing != nil }
        let metadata = try XCTUnwrap(preparing)
        let version = metadata.withGeneration(try XCTUnwrap(cache.fileGeneration(for: metadata.fileURL)))
        XCTAssertEqual(cache.knownLocalFileURL(for: descriptor), version.fileURL)
        XCTAssertEqual(try Data(contentsOf: version.fileURL), gif)
        await cache.discardFailedWebMedia(version)
        XCTAssertNil(cache.knownLocalFileURL(for: descriptor))
        XCTAssertFalse(FileManager.default.fileExists(atPath: version.fileURL.path))
        let requestsBeforeRelease = await downloader.requests
        XCTAssertEqual(requestsBeforeRelease, 2)
        release.finish()
        try await waitUntil { await downloader.requests == 3 }
        XCTAssertNil(web.presentedMediaSize)
        media.bounds = originalBounds
        media.layoutSubtreeIfNeeded()
        try await waitUntil { preview.superview == nil }
        let source = try await web.evaluateJavaScript("tokenImage.naturalWidth === 1 && tokenImage.getAttribute('src')")
        XCTAssertEqual(source as? String, url.absoluteString)
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(cache.knownLocalFileURL(for: descriptor))
    }

    func testLocalFailureValidationRechecksSamePathNotifications() async throws {
        let file = URL(fileURLWithPath: "/tmp/current.gif")
        let descriptor = PlayerMediaDescriptor(
            collectionId: "local-validation", tokenId: "1", tokenIndex: 0,
            media: .animatedImage(url: file, fileExtension: "gif")
        )
        for replaced in [false, true] {
            var size = 1
            var afterRead: (() -> Void)?
            let media = PlayerLocalMedia(sources: .init(
                cache: .shared,
                knownFile: { _ in file },
                existingFile: { _ in file },
                fileVersion: { url, descriptor in
                    let version = PlayerLocalMedia.Version(
                        fileURL: url, descriptor: descriptor, fileSize: size, contentModificationDate: nil
                    )
                    afterRead?()
                    afterRead = nil
                    return version
                },
                videoSize: { _ in nil },
                document: { _, _ in nil }
            ))
            media.prepare(descriptor, at: .init(url: file, generation: nil))
            try await waitUntil { media.current != nil }
            let original = try XCTUnwrap(media.current)

            afterRead = { [weak media] in
                if replaced { size += 1 }
                media?.cancelPreparation()
                media?.prepare(descriptor, at: .init(url: file, generation: nil))
            }
            let accepted = await media.validate(original)
            XCTAssertEqual(accepted, !replaced)
            XCTAssertNil(afterRead)
            XCTAssertEqual(media.current, replaced ? nil : original)
        }
    }

    func testSuspendingPendingGIFUnloadsPreviousVideo() async throws {
        let video = try await PlayerVideoFixture.make()
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let (media, cache, cleanup) = makeFixture(
            downloader: ArtworkFixtureDownloader(failures: [video], artwork: gif)
        )
        defer { cleanup() }

        func present(_ index: Int, _ kind: PlayerMediaDescriptor.Media) async throws {
            let descriptor = PlayerMediaDescriptor(
                collectionId: "pending-gif", tokenId: String(index), tokenIndex: index, media: kind
            )
            let file = await cache.file(for: descriptor)
            XCTAssertNotNil(file)
            let token = GeneratedToken(
                fullCollectionId: "", collectionName: "", address: "", id: descriptor.tokenId,
                content: .downloadable(descriptor), displayName: descriptor.tokenId, displayTokenId: descriptor.tokenId, url: nil
            )
            let window = PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor, descriptors: [descriptor], decodedDescriptors: [], adjacentDescriptor: nil
            )
            media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: nil)
            media.layoutSubtreeIfNeeded()
        }

        try await present(0, .video(url: URL(string: "https://example.invalid/0.mp4")!, fileExtension: "mp4"))
        try await waitUntil {
            guard let web = self.descendants(media).compactMap({ $0 as? PlayerWebView }).first else { return false }
            return (try? await web.evaluateJavaScript("tokenVideo.readyState >= 2 && !tokenVideo.paused")) as? Bool == true
        }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        let originalBounds = media.bounds
        media.bounds.size = CGSize(width: 1, height: 1)
        web.isHidden = true
        try await present(1, .animatedImage(url: URL(string: "https://example.invalid/1.gif")!, fileExtension: "gif"))
        try await waitUntil { !web.isHidden }
        XCTAssertLessThanOrEqual(web.bounds.width, 5)
        let previous = try await web.evaluateJavaScript("!!document.querySelector('video')")
        XCTAssertEqual(previous as? Bool, true)

        media.suspendContent()
        media.bounds = originalBounds
        XCTAssertTrue(web.isHidden)
        try await present(2, .animatedImage(url: URL(string: "https://example.invalid/2.gif")!, fileExtension: "gif"))
        try await waitUntil {
            (try? await web.evaluateJavaScript("!document.querySelector('video,img')")) as? Bool == true
        }
        try await waitUntil {
            guard let next = self.descendants(media).compactMap({ $0 as? PlayerWebView }).first,
                  !next.isHidden, !next.isLoading else { return false }
            return (try? await next.evaluateJavaScript("tokenImage.complete && tokenImage.naturalWidth === 1")) as? Bool == true
        }
    }

    func testStaticFallbackSurvivesActivationAndDirectionChanges() async throws {
        try await verifyFallbackPreloads(animated: false)
    }

    func testRemoteGIFFallbackSurvivesActivationAndDirectionChanges() async throws {
        try await verifyFallbackPreloads(animated: true)
    }

    private func verifyFallbackPreloads(animated: Bool) async throws {
        let downloader = ArtworkFixtureDownloader(failures: Array(repeating: nil, count: 8), artwork: Data())
        let (media, _, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }

        func item(_ index: Int, _ color: NSColor) throws -> PlayerMediaDescriptor {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 3,
                hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            bitmap.setColor(color, atX: 0, y: 0)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let url = try XCTUnwrap(URL(string: "data:image/png;base64," + data.base64EncodedString()))
            return .init(
                collectionId: "static-fallback", tokenId: String(index), tokenIndex: index,
                media: .staticImage(url: url, fileExtension: "png")
            )
        }
        let current: PlayerMediaDescriptor
        if animated {
            let encoded = "R0lGODlhAQABAIAAAAAAAP///yH/C05FVFNDQVBFMi4wAwEAAAAh+QQACgAAACwAAAAAAQABAAACAkwBACH5BAAKAAAALAAAAAABAAEAAAICRAEAOw=="
            let url = try XCTUnwrap(URL(string: "data:image/gif;base64,\(encoded)"))
            current = .init(
                collectionId: "static-fallback", tokenId: "1", tokenIndex: 1,
                media: .animatedImage(url: url, fileExtension: "gif")
            )
        } else {
            current = try item(1, .blue)
        }
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(current), displayName: "1", displayTokenId: "1", url: nil
        )
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        try await waitUntil {
            guard let web = self.descendants(media).compactMap({ $0 as? PlayerWebView }).first else { return false }
            return (try? await web.evaluateJavaScript("tokenImage.complete && tokenImage.naturalWidth === 1")) as? Bool == true
        }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        _ = try await web.evaluateJavaScript("window.originalImage = tokenImage; true")
        for adjacent in [try item(2, .green), try item(0, .red)] {
            let window = PlayerDownloadableMediaWindow(
                currentDescriptor: current, descriptors: [current], decodedDescriptors: [], adjacentDescriptor: adjacent
            )
            media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: adjacent)
            try await waitUntil {
                let url = try? await web.evaluateJavaScript("""
                    window.__downloadableTokenImagePreloads?.at(-1)?.didLoad &&
                    window.__downloadableTokenImagePreloads.at(-1).image.getAttribute('src')
                    """)
                return url as? String == adjacent.url.absoluteString
            }
            let retained = try await web.evaluateJavaScript("window.originalImage === tokenImage && tokenImage.naturalWidth === 1")
            XCTAssertEqual(retained as? Bool, true)
        }
    }

    func testLocalGIFWaitsForPresentationBeforePreloadingItsNeighbor() async throws {
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let (media, cache, cleanup) = makeFixture(downloader: ArtworkFixtureDownloader(failures: [], artwork: gif))
        defer { cleanup() }
        media.render(.empty, mode: .preview, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        web.configuration.userContentController.addUserScript(WKUserScript(source: """
            const decode = HTMLImageElement.prototype.decode;
            HTMLImageElement.prototype.decode = async function() {
                await decode.call(this);
                if (this.id === "tokenImage") await new Promise(resolve => window.resumeDecode = resolve);
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        func item(_ index: Int) -> PlayerMediaDescriptor {
            .init(
                collectionId: "decode", tokenId: String(index), tokenIndex: index,
                media: .animatedImage(url: URL(string: "https://example.invalid/\(index).gif")!, fileExtension: "gif")
            )
        }
        let current = item(0)
        let adjacent = item(1)
        for descriptor in [current, adjacent] {
            let file = await cache.file(for: descriptor)
            XCTAssertNotNil(file)
        }
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "0",
            content: .downloadable(current), displayName: "0", displayTokenId: "0", url: nil
        )
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: adjacent)
        media.layoutSubtreeIfNeeded()
        let preview = try XCTUnwrap(descendants(media).compactMap { $0 as? MacPlayerCardTransitionCanvas }.first)
        try await waitUntil {
            (try? await web.evaluateJavaScript("typeof window.resumeDecode === 'function'")) as? Bool == true
        }
        let preloaded = try await web.callAsyncJavaScript("""
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return !!window.__downloadableTokenImagePreloads?.length;
            """, contentWorld: .page)
        XCTAssertEqual(preloaded as? Bool, false)
        XCTAssertNotNil(preview.superview)
        XCTAssertNil(web.presentedMediaSize)

        _ = try await web.evaluateJavaScript("window.resumeDecode(); true")
        try await waitUntil {
            guard preview.superview == nil else { return false }
            return (try? await web.evaluateJavaScript("window.__downloadableTokenImagePreloads?.[0]?.didLoad")) as? Bool == true
        }
        XCTAssertEqual(web.presentedMediaSize, CGSize(width: 1, height: 1))
    }

    func testLateNeighborPreloadsWithoutRestartingCurrentGIF() async throws {
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let downloader = ArtworkFixtureDownloader(failures: [], artwork: gif)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }

        func item(_ index: Int) -> PlayerMediaDescriptor {
            .init(
                collectionId: "neighbor-test", tokenId: String(index), tokenIndex: index,
                media: .animatedImage(url: URL(string: "https://example.invalid/\(index).gif")!, fileExtension: "gif")
            )
        }
        func render(
            _ descriptor: PlayerMediaDescriptor,
            adjacent: PlayerMediaDescriptor? = nil
        ) {
            let token = GeneratedToken(
                fullCollectionId: "", collectionName: "", address: "", id: descriptor.tokenId,
                content: .downloadable(descriptor), displayName: descriptor.tokenId, displayTokenId: descriptor.tokenId, url: nil
            )
            let window = PlayerDownloadableMediaWindow(
                currentDescriptor: descriptor, descriptors: [descriptor], decodedDescriptors: [], adjacentDescriptor: adjacent
            )
            media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: adjacent)
            media.layoutSubtreeIfNeeded()
        }

        let current = item(1)
        let previous = item(0)
        let currentFile = await cache.file(for: current)
        XCTAssertNotNil(currentFile)
        render(current, adjacent: previous)
        try await waitUntil {
            guard let web = self.descendants(media).compactMap({ $0 as? PlayerWebView }).first else { return false }
            return (try? await web.evaluateJavaScript("tokenImage.complete && tokenImage.naturalWidth === 1")) as? Bool == true
        }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        _ = try await web.evaluateJavaScript("window.originalImage = tokenImage; true")
        let downloaded = await cache.file(for: previous)
        let previousURL = try XCTUnwrap(downloaded)
        let generation = try XCTUnwrap(cache.fileGeneration(for: previousURL))
        let version = await PlayerMediaMetadata.FileVersion.load(fileURL: previousURL, descriptor: previous)
            .withGeneration(generation)
        try await waitUntil {
            let neighbor = try? await web.evaluateJavaScript("""
                window.originalImage === tokenImage &&
                    window.__downloadableTokenImagePreloads?.find(entry => entry.didLoad)?.image.getAttribute('src')
                """)
            return neighbor as? String == version.imageURL.absoluteString
        }
        _ = try await web.evaluateJavaScript("""
            window.originalNeighbor = window.__downloadableTokenImagePreloads.find(entry => entry.didLoad); true
            """)
        let reused = expectation(description: "Unchanged neighbor reused")
        media.preloadLocalImage(version) { success in
            XCTAssertTrue(success)
            reused.fulfill()
        }
        await fulfillment(of: [reused], timeout: 2)
        let same = try await web.evaluateJavaScript("window.__downloadableTokenImagePreloads.includes(window.originalNeighbor)")
        XCTAssertEqual(same as? Bool, true)

        let replacement = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        replacement.setColor(.red, atX: 0, y: 0)
        replacement.setColor(.blue, atX: 1, y: 0)
        try XCTUnwrap(replacement.representation(using: .gif, properties: [:])).write(to: previousURL, options: .atomic)
        let revised = await PlayerMediaMetadata.FileVersion.load(fileURL: previousURL, descriptor: previous)
            .withGeneration(generation)
        XCTAssertNotEqual(revised.imageURL, version.imageURL)
        DownloadableMediaAvailabilityPublisher(layout: .live, notificationCenter: cache.notificationCenter)
            .post(.becameAvailable, scope: .file(previousURL))
        try await waitUntil {
            let updated = try? await web.evaluateJavaScript("""
                window.originalImage === tokenImage && !window.__downloadableTokenImagePreloads.includes(window.originalNeighbor) &&
                window.__downloadableTokenImagePreloads.find(entry => entry.didLoad && entry.image.naturalWidth === 2)
                    ?.image.getAttribute('src')
                """)
            return updated as? String == revised.imageURL.absoluteString
        }

        render(previous)
        try await waitUntil {
            guard !web.isLoading, !web.isHiddenOrHasHiddenAncestor else { return false }
            let src = try? await web.evaluateJavaScript("tokenImage.complete && tokenImage.getAttribute('src')")
            return src as? String == revised.imageURL.absoluteString
        }
        let displayedWidth = try await web.evaluateJavaScript("tokenImage.naturalWidth")
        XCTAssertEqual(displayedWidth as? Int, 2)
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
        let descriptor = PlayerMediaDescriptor(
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

        let scrollView = try XCTUnwrap(media.subviews.compactMap { $0 as? NSScrollView }.first)
        if remoteFails { scrollView.magnification = 2 }
        release.finish()
        try await waitUntil { cache.knownLocalFileURL(for: descriptor) != nil }
        let file = try XCTUnwrap(cache.knownLocalFileURL(for: descriptor))
        let generation = try XCTUnwrap(cache.fileGeneration(for: file))
        let version = await PlayerMediaMetadata.FileVersion.load(fileURL: file, descriptor: descriptor)
            .withGeneration(generation)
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
            guard cache.knownLocalFileURL(for: descriptor) == file, !web.isLoading,
                  preview.superview == nil else { return false }
            let local = try? await web.evaluateJavaScript(
                "tokenImage.complete && tokenImage.naturalWidth === 1 && tokenImage.getAttribute('src')"
            )
            return local as? String == version.imageURL.absoluteString && !web.isHiddenOrHasHiddenAncestor
        }
        XCTAssertEqual(scrollView.magnification, remoteFails ? 2 : 1)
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

    func makeFixture(
        downloader: ArtworkFixtureDownloader,
        fileVersion: @escaping MacPlayerMediaContainerView.FileVersionLoader = PlayerLocalMedia.Version.load
    ) -> (MacPlayerMediaContainerView, DownloadableMediaCache, @MainActor () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: root.appendingPathComponent("cache"),
            stagingRoot: root.appendingPathComponent("staging")
        )
        let cache = DownloadableMediaCache(
            layout: layout, downloader: downloader, notificationCenter: NotificationCenter()
        )
        let media = MacPlayerMediaContainerView(playerMenuDelegate: nil, mediaCache: cache, fileVersion: fileVersion)
        let window = makeArtworkTestWindow(content: media)
        return (media, cache, {
            media.cleanup()
            window.close()
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: root)
        })
    }

    private func verifyRetry(
        kind: PlayerMediaDescriptor.Media = .html(url: URL(string: "https://example.invalid/1.html")!, fileExtension: "html"),
        failures: [Data?],
        artwork: Data = Data("<svg width='50' height='50'><rect width='50' height='50'/></svg>".utf8),
        withThumbnail: Bool = true,
        cached: Bool = false
    ) async throws {
        let downloader = ArtworkFixtureDownloader(failures: failures, artwork: artwork)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer { cleanup() }

        let descriptor = PlayerMediaDescriptor(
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
        let scrollView = try XCTUnwrap(media.subviews.compactMap { $0 as? NSScrollView }.first)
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
            if cached {
                for mode in [MacPlayerMediaRenderMode.preview, .active] {
                    media.render(token, mode: mode, downloadableMediaWindow: nil, adjacentDescriptor: nil)
                    await media.waitForMediaPreparationForTesting()
                    XCTAssertTrue(retryButton() === button)
                    XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
                }
            }
#endif
            if attempt == failures.count { scrollView.magnification = 2 }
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
        XCTAssertEqual(scrollView.magnification, 2)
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
