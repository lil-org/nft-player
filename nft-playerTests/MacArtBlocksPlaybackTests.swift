import AppKit
import WebKit
import XCTest
@testable import NFT_Player

nonisolated final class MacArtBlocksPlaybackTests: XCTestCase {}

@MainActor
extension MacArtBlocksPlaybackTests {
    func testPreparedArtworkStartsWhenSetFrameSizeMakesTheViewVisible() async throws {
        let host = NSView()
        let window = makeArtworkTestWindow(content: host)
        let web = PlayerWebView.make(playerMenuDelegate: nil)
        defer {
            web.stopLoading()
            window.close()
        }
        host.addSubview(web)
        web.setFrameSize(CGSize(width: 3, height: 3))
        web.artworkDependencyCache = JavaScriptLibraryFixtures.cache
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "afterimage"))
        let (source, _) = try artBlocksArtwork(in: item, index: 0)
        let prepared = expectation(description: "Artwork prepared while the view is too small")
        let loader = try XCTUnwrap(web.navigationDelegate as? PlayerWebDependencyLoader)
        let onDocumentChange = loader.onDocumentChange
        loader.onDocumentChange = { document in
            onDocumentChange?(document)
            if document != nil { prepared.fulfill() }
        }
        var state = PlayerWebView.ArtworkPresentation.pending
        let presented = expectation(description: "Prepared artwork presented after resize")
        web.onArtworkPresentation = {
            state = $0
            if $0 == .ready { presented.fulfill() }
        }
        web.loadArtwork(source)
        await fulfillment(of: [prepared], timeout: 5)
        XCTAssertEqual(state, .pending)
        web.setFrameSize(CGSize(width: 300, height: 300))
        await fulfillment(of: [presented], timeout: 5)
        XCTAssertEqual(state, .ready)
    }

    func testCityZenChecksResolutionBeforeRevealingLargeRetinaArtwork() async throws {
        let playback = try ArtBlocksPlaybackFixture(slug: "cityzen", size: CGSize(width: 800, height: 800))
        defer { playback.close() }
        guard playback.web.artworkScreenScale > 1 else { throw XCTSkip("Requires a Retina display") }
        try await playback.waitForPresentation(.ready)
        let generations = playback.generations
        XCTAssertEqual(generations.count, 1)
        let result = try await playback.web.evaluateJavaScript("window.__artBlocksPreviewResolution?.factor ?? null")
        XCTAssertGreaterThan(try XCTUnwrap(result as? Double), 1.02)
        XCTAssertEqual(playback.web.pageZoom, 1)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(playback.generations, generations)
        XCTAssertTrue(playback.presentations.isEmpty)

        playback.window.setContentSize(CGSize(width: 900, height: 900))
        try await playback.waitForPresentation(.ready)
        XCTAssertEqual(playback.generations.count, 2)
        XCTAssertEqual(playback.web.pageZoom, 1)
        let width = try await playback.web.evaluateJavaScript("window.__artBlocksPreviewResolution?.cssWidth ?? null")
        XCTAssertEqual(try XCTUnwrap(width as? Double), 900)
    }

    func testIncirclesCanIncreaseBitmapResolutionAfterResize() async throws {
        let playback = try ArtBlocksPlaybackFixture(slug: "incircles", host: NSView())
        defer { playback.close() }
        let web = playback.web
        guard web.artworkScreenScale == 2 else { throw XCTSkip("Requires a 2× Retina display") }
        let measurement = "[window.__artBlocksPreviewResolution.canvasHeight, window.__artBlocksPreviewResolution.factor]"

        web.setFrameSize(CGSize(width: 1556, height: 1100))
        try await playback.waitForPresentation(.ready)
        let original = try await web.evaluateJavaScript(measurement)
        let initial = try XCTUnwrap(original as? [Double])
        XCTAssertEqual(initial[0], 2000)
        XCTAssertGreaterThan(initial[1], 1.02)

        for (size, expectedHeight) in [
            (CGSize(width: 2050, height: 1450), 3000.0),
            (CGSize(width: 2475, height: 1750), 4000.0)
        ] {
            web.setFrameSize(size)
            try await playback.waitForPresentation(.ready)
            let resized = try await web.evaluateJavaScript(measurement)
            let enlarged = try XCTUnwrap(resized as? [Double])
            XCTAssertEqual(enlarged[0], expectedHeight)
            XCTAssertLessThanOrEqual(enlarged[1], 1.02)
        }
    }

    func testLeWittOverrideRequiresThePinnedSource() throws {
        let item = try XCTUnwrap(SuggestedItemsService.scriptItem(collectionId: "lewitt_generator_generator"))
        let original = try JavaScriptLibraryFixtures.script(collectionId: item.id)
        XCTAssertTrue(original.renderPlan.afterArtist.contains("this.finish()"))
        let edited = original.replacing(value: original.value + "\n")
        XCTAssertEqual(edited.metadata.sha256, original.metadata.sha256)
        XCTAssertFalse(edited.renderPlan.afterArtist.contains("this.finish()"))
    }

    func testLeWittKeepsWebGLContextAcrossTokens() async throws {
        let playback = try ArtBlocksPlaybackFixture(slug: "lewitt_generator_generator", size: CGSize(width: 300, height: 300))
        defer { playback.close() }
        for index in [0, 1] {
            if index != 0 {
                let (source, _) = try artBlocksArtwork(in: playback.item, index: index)
                playback.web.loadArtwork(source)
            }
            try await playback.waitForPresentation(.ready)
            let valid = try await playback.web.evaluateJavaScript("""
                (() => {
                    const gl = document.querySelector("canvas").getContext("webgl");
                    gl.finish();
                    return !gl.isContextLost() && gl.drawingBufferWidth > 0 && gl.drawingBufferHeight > 0;
                })()
                """)
            XCTAssertEqual(valid as? Bool, true, "Lost the WebGL context at index \(index)")
        }
    }

    func testQuickResizeBackRestoresGeometryRunnersCanvas() async throws {
        let size = CGSize(width: 640, height: 360)
        let playback = try ArtBlocksPlaybackFixture(slug: "geometry_runners", size: size)
        defer { playback.close() }
        try await playback.waitForPresentation(.ready)
        let initialDocuments = playback.generations.count
        playback.window.setContentSize(CGSize(width: 480, height: 270))
        try await Task.sleep(for: .milliseconds(60))
        playback.window.setContentSize(size)
        try await playback.waitForPresentation(.ready)
        XCTAssertEqual(playback.generations.count, initialDocuments + 1)
        try await assertCanvasFillsViewport(playback.web)
    }

    func testOneBackingPixelResizeBackRestoresGeometryRunnersCanvas() async throws {
        try await verifyGeometryRunnersResize { 1 / $0.artworkScreenScale }
    }

    func testFractionalResizeBackRestoresGeometryRunnersCanvas() async throws {
        try await verifyGeometryRunnersResize { _ in 0.1 }
    }

    private func verifyGeometryRunnersResize(delta: (PlayerWebView) -> CGFloat) async throws {
        let size = CGSize(width: 640, height: 360)
        let playback = try ArtBlocksPlaybackFixture(slug: "geometry_runners", size: size, host: NSView())
        defer { playback.close() }
        try await playback.waitForPresentation(.ready)
        let web = playback.web
        let width = size.width - delta(web)
        web.setFrameSize(CGSize(width: width, height: size.height))
        XCTAssertEqual(web.bounds.width, width)
        _ = try await web.callAsyncJavaScript("""
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return true;
            """, contentWorld: .page)
        web.setFrameSize(size)
        try await playback.waitForPresentation(.ready)
        try await assertCanvasFillsViewport(web)
    }

    private func assertCanvasFillsViewport(_ web: PlayerWebView) async throws {
        let geometry = try await web.evaluateJavaScript("""
            (() => {
                const rect = document.querySelector("canvas").getBoundingClientRect();
                return [rect.left, rect.top, rect.width / innerWidth, rect.height / innerHeight];
            })()
            """)
        XCTAssertEqual(geometry as? [Double], [0, 0, 1, 1])
    }

    func testResizeImmediatelyFitsTheLastPresentedFrameUntilReload() async throws {
        let playback = try ArtBlocksPlaybackFixture(size: CGSize(width: 600, height: 600))
        defer { playback.close() }
        let size = CGSize(width: 300, height: 300)
        let resized = expectation(description: "Resized on the first ready callback")
        let onPresentation = playback.web.onArtworkPresentation
        playback.web.onArtworkPresentation = { [weak playback] state in
            guard let playback, state == .ready else { return }
            playback.web.onArtworkPresentation = onPresentation
            playback.window.setContentSize(size)
            resized.fulfill()
        }
        await fulfillment(of: [resized], timeout: 5)
        let cover = try await playback.waitForResizeCover()
        let image = try XCTUnwrap(cover.image)
        XCTAssertEqual(image.size, CGSize(width: 600, height: 600))
        XCTAssertEqual(cover.frame.size, size)
        XCTAssertEqual(cover.imageScaling, .scaleProportionallyUpOrDown)
        _ = try await playback.verifyArtwork()
        XCTAssertNil(cover.superview)
    }

    func testGenesisResizeCoverShowsDevelopedArtwork() async throws {
        let playback = try ArtBlocksPlaybackFixture(slug: "genesis")
        defer { playback.close() }
        try await playback.waitForPresentation(.ready)
        try await Task.sleep(for: .seconds(2))
        let live = try await playback.web.takeSnapshot(configuration: nil)
        XCTAssertTrue(try hasArtworkColors(live))
        playback.window.setContentSize(CGSize(width: 320, height: 240))
        if let cover = playback.web.subviews.compactMap({ $0 as? NSImageView }).first, !cover.isHidden {
            XCTAssertTrue(try hasArtworkColors(XCTUnwrap(cover.image)))
        }
        let cover = try await playback.waitForResizeCover(matching: hasArtworkColors)
        try await playback.waitForPresentation(.ready)
        XCTAssertNil(cover.superview)
    }

    private func hasArtworkColors(_ image: NSImage) throws -> Bool {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        var colors = Set<NSColor>()
        for x in 1..<16 {
            for y in 1..<16 {
                let sample = bitmap.colorAt(x: x * bitmap.pixelsWide / 16, y: y * bitmap.pixelsHigh / 16)
                if let sample { colors.insert(sample) }
                if colors.count > 4 { return true }
            }
        }
        return false
    }

    func testResizeReloadsOnceAtSettledSizeWithSameTokenAndNativeResolution() async throws {
        let playback = try ArtBlocksPlaybackFixture()
        defer { playback.close() }
        let original = try await playback.verifyArtwork()
        let size = CGSize(width: 540, height: 340)
        playback.window.setContentSize(CGSize(width: 480, height: 320))
        try await Task.sleep(for: .milliseconds(40))
        playback.window.setContentSize(size)
        let resized = try await playback.verifyArtwork()
        XCTAssertNotEqual(resized, original)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(playback.generations, [original, resized])
        let viewport = try await playback.web.evaluateJavaScript("[innerWidth, innerHeight]")
        let dimensions = try XCTUnwrap(viewport as? [Double])
        XCTAssertEqual(dimensions[0] * Double(playback.web.pageZoom), Double(size.width), accuracy: 1)
        XCTAssertEqual(dimensions[1] * Double(playback.web.pageZoom), Double(size.height), accuracy: 1)
    }

    func testOutgoingResizeErrorDoesNotCancelReplacement() async throws {
        let playback = try ArtBlocksPlaybackFixture()
        defer { playback.close() }
        let original = try await playback.verifyArtwork()
        _ = try await playback.web.evaluateJavaScript("""
            window.addEventListener("resize", () => { throw new Error("Outgoing resize failed"); }, { once: true });
            true
            """)
        playback.window.setContentSize(CGSize(width: 540, height: 340))
        let resized = try await playback.verifyArtwork()
        XCTAssertNotEqual(resized, original)
        XCTAssertEqual(playback.generations, [original, resized])
        XCTAssertNil(playback.retryButton)
    }

    func testRetryRestoresSameTokenAndIgnoresErrorsFromPreviousDocument() async throws {
        let playback = try ArtBlocksPlaybackFixture()
        defer { playback.close() }
        let original = try await playback.verifyArtwork()
        let web = playback.web
        _ = try await web.evaluateJavaScript("window.showPreviewError('private diagnostic'); true")
        try await playback.waitForPresentation(.failed)
        let retry = try XCTUnwrap(playback.retryButton)
        retry.performClick(nil)
        let recovered = try await playback.verifyArtwork()
        XCTAssertNotEqual(recovered, original)
        XCTAssertNil(retry.window)
        _ = try await web.callAsyncJavaScript("""
            window.webkit.messageHandlers.artBlocksPreviewError.postMessage({
                generation, collectionId, tokenId: tokenData.tokenId, message: "stale error"
            });
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return true;
            """, arguments: ["generation": original, "collectionId": playback.item.id], contentWorld: .page)
        XCTAssertTrue(playback.presentations.isEmpty)
        XCTAssertNil(playback.retryButton)
        XCTAssertEqual(playback.generations, [original, recovered])
    }

    func testReusingWebViewCancelsPendingResizeAndResetsZoom() async throws {
        let playback = try ArtBlocksPlaybackFixture()
        defer { playback.close() }
        let original = try await playback.verifyArtwork()
        XCTAssertTrue(playback.web.navigationDelegate === playback.web)
        playback.window.setContentSize(CGSize(width: 530, height: 350))
        playback.web.loadArtwork(.html("<title>replacement</title><body>Replacement artwork</body>"))
        try await playback.waitForPresentation(.ready)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(playback.web.title, "replacement")
        XCTAssertTrue(playback.web.navigationDelegate is PlayerWebDependencyLoader)
        XCTAssertEqual(playback.web.pageZoom, 1)
        XCTAssertEqual(playback.generations, [original])
        XCTAssertTrue(playback.presentations.isEmpty)
        XCTAssertNil(playback.retryButton)
    }
}

@MainActor
private final class ArtBlocksPlaybackFixture: NSObject, WKScriptMessageHandler {
    let item: SuggestedItem
    let web = PlayerWebView.make(playerMenuDelegate: nil)
    let window: NSWindow
    private(set) var generations: [String] = []
    private(set) var presentations: [PlayerWebView.ArtworkPresentation] = []

    init(slug: String = "afterimage", size: CGSize? = nil, host: NSView? = nil) throws {
        item = try XCTUnwrap(SuggestedItemsService.item(resourceName: slug))
        let (source, _) = try artBlocksArtwork(in: item, index: 0)
        window = makeArtworkTestWindow(content: host ?? web)
        super.init()
        if let size { window.setContentSize(size) }
        if let host {
            host.addSubview(web)
            web.frame = host.bounds
        }
        web.artworkDependencyCache = JavaScriptLibraryFixtures.cache
        web.onArtworkPresentation = { [weak self] in self?.presentations.append($0) }
        let controller = web.configuration.userContentController
        controller.add(self, name: "artworkDocument")
        controller.addUserScript(WKUserScript(source: """
            document.addEventListener('DOMContentLoaded', () => {
                if (window.__artBlocksPreviewGeneration)
                    window.webkit.messageHandlers.artworkDocument.postMessage(window.__artBlocksPreviewGeneration);
            }, {once: true});
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web.loadArtwork(source)
    }

    func close() {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "artworkDocument")
        web.stopLoading()
        window.close()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let generation = message.body as? String { generations.append(generation) }
    }

    var retryButton: NSButton? {
        func find(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == Strings.retry { return button }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        return find(in: web)
    }

    func waitForResizeCover(matching condition: (NSImage) throws -> Bool = { _ in true }) async throws -> NSImageView {
        let cover = try XCTUnwrap(web.subviews.compactMap { $0 as? NSImageView }.first)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        var checked: NSImage?
        while cover.superview != nil, ContinuousClock.now < deadline {
            if !cover.isHidden, let image = cover.image, image !== checked {
                if try condition(image) { return cover }
                checked = image
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The resize cover did not display the expected frame before the artwork reloaded")
        throw URLError(.timedOut)
    }

    func waitForPresentation(_ expected: PlayerWebView.ArtworkPresentation) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while presentations.last == nil || presentations.last == .pending {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(expected) after \(presentations)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(presentations.filter { $0 != .pending }, [expected])
        presentations.removeAll()
    }

    func verifyArtwork() async throws -> String {
        try await waitForPresentation(.ready)
        let token = try XCTUnwrap(TokenGenerator.webGenerativeToken(specificCollectionId: item.id, tokenIndex: 0))
        let result = try await web.evaluateJavaScript("""
            ({ generation: window.__artBlocksPreviewGeneration, tokenId: tokenData.tokenId,
               hash: tokenData.hash, factor: window.__artBlocksPreviewResolution?.factor })
            """)
        let document = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(document["tokenId"] as? String, token.id)
        XCTAssertEqual(document["hash"] as? String, token.hash)
        XCTAssertLessThanOrEqual(try XCTUnwrap(document["factor"] as? Double), 1.02)
        return try XCTUnwrap(document["generation"] as? String)
    }
}
