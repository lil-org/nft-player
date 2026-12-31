import AppKit
import WebKit
import XCTest
import PlayerMedia
@testable import NFT_Player

nonisolated final class MacArtworkPresentationTests: XCTestCase {}

@MainActor
extension MacArtworkPresentationTests {
    func testRetryRestartsFailedNavigationWithoutReplacingANewerItem() throws {
        let web = WKWebView()
        var loads = [String]()
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true },
            stopLoading: { web.stopLoading() },
            loadHTMLString: { html, baseURL in
                loads.append(html)
                return web.loadHTMLString(html, baseURL: baseURL)
            },
            loadFileURL: { _, _ in nil }
        )
        let first = try XCTUnwrap(coordinator.loadHTMLString("first", baseURL: nil))
        let retry = try XCTUnwrap(coordinator.retryActionForCurrentContent())
        XCTAssertTrue(coordinator.didFail(first, error: URLError(.networkConnectionLost)))
        retry()
        XCTAssertEqual(loads, ["first", "first"])
        coordinator.loadHTMLString("second", baseURL: nil)
        retry()
        XCTAssertEqual(loads, ["first", "first", "second"])
    }

    func testBlankCanvasKeepsThumbnailUntilFirstDraw() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("blank")
        fixture.assertWaiting()
        try await fixture.draw(in: web)
    }

    func testArtBlocksThumbnailHandsOffToFittedArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try fixture.render("empty", html: "")
        web.artworkDependencyCache = JavaScriptLibraryFixtures.cache
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "afterimage"))
        _ = try artBlocksArtwork(in: item, index: 0)
        let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: 0))
        fixture.media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        fixture.media.layoutSubtreeIfNeeded()
        fixture.assertWaiting()
        try await waitFor { fixture.preview == nil }
        XCTAssertNil(fixture.retry)
        XCTAssertEqual(web.bounds.size, CGSize(width: 300, height: 300))
        XCTAssertEqual(fixture.media.displayedMediaFrameInWindow, CGRect(x: 50, y: 0, width: 300, height: 300))
        let identifier = try await web.evaluateJavaScript("tokenData.tokenId")
        XCTAssertEqual(identifier as? String, token.id)
    }

    func testEmptyCanvasDrawsWaitForVisiblePixels() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("empty-draw", script: """
            const context = canvas.getContext('2d');
            context.fillRect(0, 0, 0, 100);
            context.fill();
            context.fillRect(canvas.width, 0, 100, 100);
            """)
        fixture.assertWaiting()
        try await fixture.draw(in: web)
    }

    func testZeroCountWebGLDrawWaitsForGeometry() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.openWebGL(script: "gl.drawArrays(gl.POINTS, 0, 0);")
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("gl.drawArrays(gl.POINTS, 0, 1); true")
        try await waitFor { fixture.preview == nil }
    }

    func testAutomaticImageFallbackRetryClearsErrorInSameDocument() async throws {
        try await verifyImageFallbackRetry(afterFailure: true)
    }

    func testPendingImageRetriesOnFailureAfterActivation() async throws {
        try await verifyImageFallbackRetry(afterFailure: false)
    }

    func testActivationRetriesRejectedDecodeWithValidDimensionsOnceInPlace() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try fixture.render("empty", html: "")
        let url = try XCTUnwrap(URL(string: "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let request = PlayerMediaSelection(.init(
            collectionId: "fallback", tokenId: "0", tokenIndex: 0,
            media: .staticImage(url: url, fileExtension: "gif")
        ))
        web.configuration.userContentController.addUserScript(WKUserScript(source: """
            (() => {
                const image = document.getElementById("tokenImage");
                if (!image) return;
                window.originalImage = image;
                window.reloads = 0;
                new MutationObserver(records => {
                    window.reloads += records.filter(record => record.oldValue === null).length;
                }).observe(image, { attributeFilter: ["src"], attributeOldValue: true });
                const decode = image.decode.bind(image);
                image.decode = async () => {
                    await decode();
                    if (!window.reloads) throw new Error("Decode failed until source reload");
                };
            })();
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        web.showImageFallback(request)
        try await waitFor { fixture.retry != nil }
        let failed = try await web.evaluateJavaScript("""
            tokenImage.complete && tokenImage.naturalWidth === 1 && tokenImage.naturalHeight === 1 && !window.reloads
            """)
        XCTAssertEqual(failed as? Bool, true)

        web.showImageFallback(request, retryIfFailed: true)
        try await waitFor { fixture.retry == nil && fixture.preview == nil }
        web.showImageFallback(request, retryIfFailed: true)
        let recovered = try await web.evaluateJavaScript("""
            window.originalImage === tokenImage && window.reloads === 1 && tokenImage.naturalWidth === 1
            """)
        XCTAssertEqual(recovered as? Bool, true)
        XCTAssertEqual(web.presentedMediaSize, CGSize(width: 1, height: 1))
    }

    private func verifyImageFallbackRetry(afterFailure: Bool) async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let url = "data:image/gif;base64,AAAA"
        let html = PlayerMediaHTML.createImageHTML(imageURL: url).replacingOccurrences(
            of: "</body>",
            with: """
            <script>
            const observer = new MutationObserver(records => {
                if (!records.some(record => record.oldValue === null)) return;
                observer.disconnect();
                tokenImage.srcset = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw== 1x';
            });
            observer.observe(tokenImage, { attributeFilter: ['src'], attributeOldValue: true });
            </script>
            </body>
            """
        )
        let web = try fixture.render("fallback", html: html)
        if afterFailure {
            try await waitFor { fixture.retry != nil }
            let broken = try await web.evaluateJavaScript("""
                window.originalFallbackImage = tokenImage;
                tokenImage.complete && !tokenImage.naturalWidth
                """)
            XCTAssertEqual(broken as? Bool, true)
        }
        web.ensureImageFallback(html) {
            web.retryFailedImageFallback(expectedURL: url)
        }
        try await waitFor { fixture.retry == nil && fixture.preview == nil }
        let width = try await web.evaluateJavaScript("tokenImage.naturalWidth")
        XCTAssertEqual(width as? Int, 1)
        if afterFailure {
            let sameImage = try await web.evaluateJavaScript("window.originalFallbackImage === tokenImage")
            XCTAssertEqual(sameImage as? Bool, true)
        }
    }

    func testInstancedWebGLDrawRevealsArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.openWebGL()
        fixture.assertWaiting()
        let result = try await web.evaluateJavaScript("""
            (() => {
                const angle = gl.getExtension('ANGLE_instanced_arrays');
                if (!angle) return -1;
                angle.drawArraysInstancedANGLE(gl.POINTS, 0, 1, 1);
                return gl.getError();
            })()
            """)
        let error = try XCTUnwrap(result as? Int)
        if error == -1 { throw XCTSkip("ANGLE_instanced_arrays is unavailable") }
        XCTAssertEqual(error, 0)
        try await waitFor { fixture.preview == nil }
    }

    func testOffscreenWebGLDrawWaitsForDefaultFramebuffer() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.openWebGL(script: """
            const texture = gl.createTexture();
            gl.bindTexture(gl.TEXTURE_2D, texture);
            gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 16, 16, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
            gl.bindFramebuffer(gl.FRAMEBUFFER, gl.createFramebuffer());
            gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, texture, 0);
            gl.viewport(0, 0, 16, 16);
            gl.drawArrays(gl.POINTS, 0, 1);
            gl.bindFramebuffer(gl.FRAMEBUFFER, null);
            gl.viewport(0, 0, canvas.width, canvas.height);
            """)
        fixture.assertWaiting()
        let result = try await web.evaluateJavaScript("gl.drawArrays(gl.POINTS, 0, 1); gl.getError()")
        XCTAssertEqual(result as? Int, 0)
        try await waitFor { fixture.preview == nil }
    }

    func testWebGL2ColorBlitRevealsOnlyTheDefaultDestination() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("blit", script: """
            const gl = canvas.getContext("webgl2", { antialias: false });
            function target() {
                const framebuffer = gl.createFramebuffer();
                gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer);
                gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
                gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA8, 16, 16);
                gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D,
                    gl.getParameter(gl.TEXTURE_BINDING_2D), 0);
                return framebuffer;
            }
            function copy() {
                gl.blitFramebuffer(0, 0, 16, 16, 0, 0, 16, 16, gl.COLOR_BUFFER_BIT, gl.NEAREST);
            }
            if (gl) {
                const source = target();
                gl.clearColor(1, 0, 0, 1);
                gl.clear(gl.COLOR_BUFFER_BIT);
                target();
                gl.bindFramebuffer(gl.READ_FRAMEBUFFER, source);
                copy();
                gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, null);
            }
            """)
        let result = try await web.evaluateJavaScript("gl ? gl.getError() : -1")
        if result as? Int == -1 { throw XCTSkip("WebGL2 is unavailable") }
        XCTAssertEqual(result as? Int, 0)
        fixture.assertWaiting()
        let error = try await web.evaluateJavaScript("copy(); gl.getError()")
        XCTAssertEqual(error as? Int, 0)
        try await waitFor { fixture.preview == nil }
    }

    func testVisibleCanvasOverridesHiddenBody() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open(
            "visibility", head: "<style>body { visibility: hidden } canvas { visibility: visible }</style>"
        )
        fixture.assertWaiting()
        try await fixture.draw(in: web)
    }

    func testResettingCanvasWidthRequiresAnotherDraw() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("reset", script: """
            draw();
            requestAnimationFrame(() => canvas.width = canvas.width);
            """)
        fixture.assertWaiting()
        try await fixture.draw(in: web)
    }

    func testClearedCanvasWaitsForRedraw() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("cleared", script: """
            draw();
            const context = canvas.getContext('2d');
            context.save();
            context.rect(40, 40, 8, 8);
            context.clip();
            context.restore();
            context.clearRect(0, 0, canvas.width, canvas.height);
            """)
        fixture.assertWaiting()
        try await fixture.draw(in: web)
    }

    func testClippedClearPreservesVisibleArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        _ = try await fixture.open("clipped", script: """
            canvas.width = canvas.height = 100;
            draw();
            const context = canvas.getContext('2d');
            context.save();
            context.rect(40, 40, 8, 8);
            context.clip();
            context.clearRect(0, 0, 100, 100);
            context.restore();
            """)
        try await waitFor { fixture.preview == nil }
    }

    func testClearWithFullCanvasClipWaitsForRedraw() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("full-clip", script: """
            canvas.width = canvas.height = 100;
            draw();
            const context = canvas.getContext('2d');
            context.save();
            context.rect(0, 0, 100, 100);
            context.clip();
            context.clearRect(0, 0, 100, 100);
            context.restore();
            """)
        fixture.assertWaiting()
        try await fixture.draw(in: web)
    }

    func testReplacementCancelsLocalConfirmationBeforeRevealingArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try fixture.render("empty", html: "")
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var confirming = false
        var cancelled = false
        web.loadWebMedia(
            PlayerMediaHTML.createImageHTML(
                imageURL: "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
            ),
            location: .inline,
            onPresentationRetry: { XCTFail("Unexpected retry") },
            confirmPresentation: { _ in
                confirming = true
                for await _ in gate {}
                cancelled = Task.isCancelled
                return true
            },
            onNavigationFailure: { XCTFail("Unexpected navigation failure") }
        )
        try await waitFor { confirming }
        fixture.assertWaiting()
        let replacement = try await fixture.open("replacement")
        try await waitFor { cancelled }
        fixture.assertWaiting()
        try await fixture.draw(in: replacement)
    }

    func testInlineDocumentWaitsForDrawingInsideFrame() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("inline", embedded: true)
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("window.frames[0].draw(); true")
        try await waitFor { fixture.preview == nil }
    }

    func testInlineDrawingRevealsArtworkBeforeFrameLoadFinishes() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("loading-frame", script: """
            Object.defineProperty(document, "readyState", { value: "interactive" });
            window.frameElement.addEventListener("load", event => event.stopImmediatePropagation(), true);
            """, embedded: true)
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("window.frames[0].draw(); true")
        try await waitFor { fixture.preview == nil }
        XCTAssertNil(fixture.retry)
    }

    func testInlineDocumentWaitsForScriptedArtworkWithAnInitiallyEmptyBody() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("delayed", body: "", script: "document.currentScript.remove()", embedded: true)
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("window.frames[0].document.body.textContent = 'Artwork'; true")
        try await waitFor { fixture.preview == nil }
        XCTAssertNil(fixture.retry)
    }

    func testInlineLoadingTextWaitsForTextArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("text", body: "<div>Loading artwork…</div>", embedded: true)
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("""
            window.frames[0].document.querySelector('div').firstChild.data = '🌕 🌗 🌑'; true
            """)
        try await waitFor { fixture.preview == nil }
    }

    func testEmptySVGGroupWaitsForArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("svg", body: """
            <svg width="100" height="100">
                <defs><rect width="80" height="80"/></defs>
                <g></g>
            </svg>
            """, embedded: true)
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("""
            window.frames[0].document.querySelector('g').innerHTML = '<text y="30">Artwork</text>'; true
            """)
        try await waitFor { fixture.preview == nil }
    }

    func testHiddenSVGGroupWaitsForVisibleGeometry() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("hidden-svg", body: """
            <svg width="100" height="100">
                <g opacity="0"><rect width="80" height="80"/></g>
            </svg>
            """)
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("document.querySelector('g').removeAttribute('opacity'); true")
        try await waitFor { fixture.preview == nil }
    }

    func testTransparentSVGFillAndStrokeWaitForVisiblePaint() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("transparent-svg", body: """
            <svg width="100" height="100">
                <rect width="80" height="80" fill="transparent"/>
                <line x1="5" y1="5" x2="95" y2="95" stroke="rgba(0, 0, 255, 0)" stroke-width="4"/>
            </svg>
            """)
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("document.querySelector('line').setAttribute('stroke', 'blue'); true")
        try await waitFor { fixture.preview == nil }
    }

    func testProfiledDrawingHiddenOnNextFrameDoesNotRevealArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open(
            "transient", head: "<meta name='artblocks-review-startup' content='e30='>", script: """
                draw();
                requestAnimationFrame(() => canvas.style.display = 'none');
                """
        )
        fixture.assertWaiting()
        try await fixture.draw(in: web, before: "canvas.style.display = 'block';")
    }

    func testAnonymousLoadingOverlayWaitsForRemovalWithoutRepaint() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("anonymous", body: """
            <canvas></canvas>
            <div style="position:fixed; inset:0; background:white; color:black">Loading artwork…</div>
            """, script: "draw();")
        fixture.assertWaiting()
        _ = try await web.evaluateJavaScript("document.querySelector('div').remove(); true")
        try await waitFor { fixture.preview == nil }
    }

    func testLoadingOverlayCoversDrawingUntilReplaced() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("loader", script: """
            const loader = document.body.appendChild(document.createElement('div'));
            loader.id = 'p5_loading';
            loader.textContent = 'Loading';
            draw();
            """)
        fixture.assertWaiting()
        try await fixture.draw(in: web, before: "loader.remove();")
    }

#if DEBUG
    func testOrderedOutWindowDoesNotTimeOutPendingArtwork() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("hidden", timeout: .seconds(1))
        let window = try XCTUnwrap(web.window)
        window.orderOut(nil)
        try await Task.sleep(for: .milliseconds(1250))
        fixture.assertWaiting()
        window.orderFrontRegardless()
        try await fixture.draw(in: web)
    }

    func testLateFirstFrameDismissesTimeoutForTheSameItem() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("late", timeout: .seconds(1))
        try await waitFor { fixture.retry != nil }
        try await fixture.draw(in: web)
    }

    func testTimeoutRetryRestoresSameThumbnailUntilNewDrawing() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("retry", timeout: .seconds(1))
        let preview = try XCTUnwrap(fixture.preview)
        let originalTitle = try XCTUnwrap(web.title)
        try await waitFor { fixture.retry != nil }
        XCTAssertTrue(preview.isHidden)
        web.presentationTimeoutForTesting = nil
        try XCTUnwrap(fixture.retry).performClick(nil)
        try await waitFor { web.title?.hasPrefix("retry-") == true && web.title != originalTitle }
        XCTAssertTrue(fixture.preview === preview)
        fixture.assertWaiting()
        try await fixture.draw(in: web)
    }

    func testReplacementIgnoresPreviousCompletionAndTimeout() async throws {
        let fixture = ArtworkFixture()
        defer { fixture.close() }
        let web = try await fixture.open("first", timeout: .seconds(2))
        let firstPreview = try XCTUnwrap(fixture.preview)
        fixture.assertWaiting()
        let previous = try XCTUnwrap(web.onArtworkPresentation)
        let replacement = try await fixture.open("second")
        let preview = try XCTUnwrap(fixture.preview)
        previous(.ready)
        previous(.failed)
        XCTAssertNil(firstPreview.superview)
        try await Task.sleep(for: .milliseconds(2100))
        XCTAssertTrue(fixture.preview === preview)
        fixture.assertWaiting()
        try await fixture.draw(in: replacement)
    }
#endif
}

@MainActor
func makeArtworkTestWindow(content: NSView) -> NSWindow {
    NSApp.setActivationPolicy(.accessory)
    NSApp.activate(ignoringOtherApps: true)
    let window = NSWindow(
        contentRect: CGRect(x: 100, y: 100, width: 400, height: 300),
        styleMask: [.titled], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = content
    window.level = .floating
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.ignoresMouseEvents = true
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
    return window
}

@MainActor
private final class ArtworkFixture {
    let media = MacPlayerMediaContainerView(playerMenuDelegate: nil)
    private let window: NSWindow

    init() {
        window = makeArtworkTestWindow(content: media)
    }

    func close() {
        media.cleanup()
        window.close()
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    var preview: MacPlayerCardTransitionCanvas? {
        descendants(media).compactMap { $0 as? MacPlayerCardTransitionCanvas }.first
    }

    var retry: NSButton? {
        descendants(media).compactMap { $0 as? NSButton }.first { $0.title == Strings.retry }
    }

    func openWebGL(script: String = "") async throws -> PlayerWebView {
        let web = try await open("webgl", script: """
            const gl = canvas.getContext('webgl');
            if (gl) {
                const program = gl.createProgram();
                function attach(type, source) {
                    const shader = gl.createShader(type);
                    gl.shaderSource(shader, source);
                    gl.compileShader(shader);
                    gl.attachShader(program, shader);
                }
                attach(gl.VERTEX_SHADER, 'attribute vec2 p; void main(){ gl_Position=vec4(p,0.,1.); gl_PointSize=8.; }');
                attach(gl.FRAGMENT_SHADER, 'precision mediump float; void main(){ gl_FragColor=vec4(1.); }');
                gl.linkProgram(program);
                gl.useProgram(program);
                const position = gl.getAttribLocation(program, 'p');
                gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
                gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, 0]), gl.STATIC_DRAW);
                gl.enableVertexAttribArray(position);
                gl.vertexAttribPointer(position, 2, gl.FLOAT, false, 0, 0);
                \(script)
            }
            """)
        let result = try await web.evaluateJavaScript("gl ? gl.getError() : -1")
        let error = try XCTUnwrap(result as? Int)
        if error == -1 { throw XCTSkip("WebGL is unavailable") }
        XCTAssertEqual(error, 0)
        return web
    }

    func open(
        _ id: String, head: String = "", body: String = "<canvas></canvas>",
        script: String = "", timeout: Duration? = nil, embedded: Bool = false
    ) async throws -> PlayerWebView {
        let document = """
        <!doctype html><head>\(head)</head><body>\(body)<script>
        const canvas = document.querySelector('canvas');
        function draw() { canvas.getContext('2d').fillRect(0, 0, 100, 100); }
        \(script)
        let frames = 0;
        requestAnimationFrame(function tick() {
            if (++frames < 5) requestAnimationFrame(tick);
            else parent.document.title = '\(id)-' + performance.timeOrigin;
        });
        </script></body>
        """
        let html = embedded
            ? PlayerMediaHTML.createInlineHTMLDocumentHTML(documentHTML: document, baseURL: nil)
            : document
        let web = try render(id, html: html, timeout: timeout)
        try await waitFor { web.title?.hasPrefix("\(id)-") == true && !web.isLoading }
        return web
    }

    func render(_ id: String, html: String, timeout: Duration? = nil) throws -> PlayerWebView {
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: id,
            content: .web(.html(html)), displayName: id, displayTokenId: id, url: nil
        )
        let image = NSImage(size: CGSize(width: 300, height: 200), flipped: false) { rect in
            NSColor.orange.setFill()
            rect.fill()
            return true
        }
        media.render(token, mode: .active, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
#if DEBUG
        web.presentationTimeoutForTesting = timeout
#endif
        media.showOpeningThumbnail(image, for: token)
        media.layoutSubtreeIfNeeded()
        return web
    }

    func assertWaiting(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(preview?.isHidden, false, file: file, line: line)
        XCTAssertNil(retry, file: file, line: line)
        XCTAssertFalse(descendants(media).contains {
            $0 is NSProgressIndicator || ($0 as? NSTextField)?.stringValue == "Loading artwork…"
        }, file: file, line: line)
    }

    func draw(in web: PlayerWebView, before: String = "") async throws {
        _ = try await web.evaluateJavaScript("\(before) draw(); true")
        try await waitFor { self.preview == nil }
        XCTAssertNil(retry)
    }
}

@MainActor
private func waitFor(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(6))
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition(), file: file, line: line)
}
