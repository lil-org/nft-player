import AppKit
import WebKit
import XCTest
import PlayerCatalog
@testable import NFT_Player

nonisolated final class MacArtBlocksRenderingTests: XCTestCase {}

@MainActor
extension MacArtBlocksRenderingTests {
    private var projects: [SuggestedItem] {
        SuggestedItemsService.allItems.filter { $0.script?.renderingProfile == .artBlocks }
    }

    func testEveryArtBlocksProjectCanOpenAndGenerateItsFirstToken() throws {
        let catalog = Set(CollectionCatalog.allItems.map(\.id))
        XCTAssertEqual(projects.count, 292)
        for item in projects {
            XCTAssertTrue(catalog.contains(item.id), item.resourceName)
            XCTAssertTrue(CollectionCatalog.canOpenCollection(specificCollectionId: item.id), item.resourceName)
            XCTAssertTrue(TokenGenerator.usesArtBlocksRenderer(collectionId: item.id), item.resourceName)
            _ = try artBlocksArtwork(in: item, index: 0)
        }
    }

    func testRenderedArtworkKeepsTheSelectedRowAfterItsManifestIsReleased() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "pool_party"))
        let (catalogSource, _) = try artBlocksArtwork(in: item, index: 0)
        guard case let .generative(catalog) = catalogSource else { return XCTFail("Expected a web token") }

        func source(hash: String, parameter: String) throws -> ArtworkSource {
            let data = Data("""
            {"version":2,"count":1,"ids":["\(catalog.tokenId)"],"hash":["\(hash)"],
             "contractParameters":[{"version":"\(parameter)"}]}
            """.utf8)
            let prepared = PreparedCollection(item: item, tokens: try CollectionTokens(data: data))
            let source = CollectionCatalog.Source(id: item.id, preparedCollection: prepared)
            let session = PlayerPlaybackSession(config: .init(initialItemId: item.id, source: source))
            guard case let .web(artwork) = session.getToken(pagePosition: .initial).content else {
                throw ArtworkContentResolver.Failure.unavailableToken
            }
            return artwork
        }

        let hash = "0x" + String(repeating: "a", count: 64)
        let first = try source(hash: hash, parameter: "first-row")
        let second = try source(hash: hash, parameter: "second-row")
        XCTAssertNotEqual(first, second)
        let cache = JavaScriptLibraryFixtures.cache
        let secondHTML = try await ArtworkContentResolver.resolve(second, cache: cache)
        XCTAssertTrue(secondHTML.contains(hash))
        XCTAssertTrue(secondHTML.contains("second-row"))
        let firstHTML = try await ArtworkContentResolver.resolve(first, cache: cache, allowsDownloads: false)
        XCTAssertTrue(firstHTML.contains(hash))
        XCTAssertTrue(firstHTML.contains("first-row"))
        XCTAssertFalse(firstHTML.contains("second-row"))
    }

    func testArtBlocksPlaybackInPlayerWebView() async throws {
        let environment = ProcessInfo.processInfo.environment
        let selection: [SuggestedItem]
        let exhaustive = environment["MAC_ART_BLOCKS_ALL"] == "1"
        if exhaustive {
            selection = projects
        } else {
            let slugs = environment["MAC_ART_BLOCKS_SLUGS"] ?? "afterimage,aragnation,genesis,hypertype,breathe_you,striation"
            selection = try slugs.split(separator: ",").map { slug in
                try XCTUnwrap(projects.first { $0.resourceName == slug }, "Unknown Art Blocks project \(slug)")
            }
        }
        var indicesToCheck = selection.indices
        if exhaustive, let batch = environment["MAC_ART_BLOCKS_BATCH"] {
            let parts = batch.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let number = Int(parts[0]), let count = Int(parts[1]),
                  number > 0, number <= count, count <= selection.count else {
                return XCTFail("Invalid Art Blocks batch \(batch)")
            }
            indicesToCheck = (selection.count * (number - 1) / count)..<(selection.count * number / count)
        }
        XCTAssertFalse(indicesToCheck.isEmpty)
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let web = PlayerWebView.make(playerMenuDelegate: nil)
        web.artworkDependencyCache = JavaScriptLibraryFixtures.makeCache(rootURL: cacheDirectory)
        let probe = ArtBlocksDocumentProbe()
        web.configuration.userContentController.add(probe, name: "artBlocksPreviewReady")
        web.configuration.userContentController.addUserScript(WKUserScript(source: """
            window.addEventListener("error", event => {
                window.__renderTestError = event.message || event.target?.src || "Resource failed";
            }, true);
            window.addEventListener("unhandledrejection", event => {
                window.__renderTestError = String(event.reason);
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let window = makeArtworkTestWindow(content: web)
        defer {
            web.stopLoading()
            window.close()
            try? FileManager.default.removeItem(at: cacheDirectory)
        }
        for index in indicesToCheck {
            let item = selection[index]
            print("Mac Art Blocks \(index + 1)/\(selection.count) \(item.resourceName)")
            let count = try XCTUnwrap(item.manifestTokenCount)
            let script = try JavaScriptLibraryFixtures.script(collectionId: item.id)
            let profile = script.renderPlan.profile
            let indices = exhaustive ? [0, 1, count / 2, count - 1, 0] : [0]
            defer {
                web.onArtworkPresentation = nil
                web.unloadContent()
            }
            for tokenIndex in indices {
                let (source, ratio) = try artBlocksArtwork(in: item, index: tokenIndex)
                let label = "\(item.resourceName) at index \(tokenIndex)"
                window.setContentSize(CGSize(width: 300, height: 300 / ratio.value))
                var state = PlayerWebView.ArtworkPresentation.pending
                web.onArtworkPresentation = { state = $0 }
                probe.document = nil
                web.loadArtwork(source)
                let deadline = ContinuousClock.now.advanced(by: .seconds(65))
                while state == .pending, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard state == .ready else {
                    let details = try await presentationDetails(in: web)
                    XCTFail("\(label) did not present (\(state)). \(details)")
                    break
                }
                if case let .generative(artwork) = source {
                    XCTAssertEqual(probe.document?["collectionId"] as? String, artwork.collectionId, label)
                    XCTAssertEqual(probe.document?["tokenId"] as? String, artwork.tokenId, label)
                    XCTAssertNotNil(probe.document?["generation"] as? String, label)
                }
                if profile?.fixedResolution == false {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                    var issue = try await resolutionIssue(in: web)
                    while !issue.isEmpty, state != .failed, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(50))
                        issue = try await resolutionIssue(in: web)
                    }
                    XCTAssertTrue(issue.isEmpty, "\(label): \(issue)")
                    XCTAssertEqual(state, .ready, label)
                }
                let result = try await web.evaluateJavaScript("({width: innerWidth, height: innerHeight})")
                let size = try XCTUnwrap(result as? [String: Double], label)
                XCTAssertEqual(try XCTUnwrap(size["width"]) * web.pageZoom, web.bounds.width, accuracy: 2, label)
                XCTAssertEqual(try XCTUnwrap(size["height"]) * web.pageZoom, web.bounds.height, accuracy: 2, label)
                if !exhaustive {
                    try await Task.sleep(for: .milliseconds(1200))
                    XCTAssertEqual(state, .ready, label)
                    let image = try await web.takeSnapshot(configuration: nil)
                    let attachment = XCTAttachment(image: image)
                    attachment.name = item.resourceName
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }

    private func resolutionIssue(in web: WKWebView, report: String = "window.__artBlocksPreviewResolution") async throws -> String {
        let result = try await web.evaluateJavaScript(#"""
            (() => {
                const visible = [...document.querySelectorAll("canvas")].flatMap(canvas => {
                    if (!window.__artBlocksPreviewHasDrawing(canvas)) return [];
                    const r = canvas.getBoundingClientRect();
                    if (!r.width || !r.height || r.right <= 0 || r.bottom <= 0 || r.left >= innerWidth || r.top >= innerHeight) return [];
                    let preservesSampling = false;
                    for (let node = canvas; node; node = node.parentElement) {
                        const s = getComputedStyle(node);
                        if (s.display === "none" || s.visibility === "hidden" || Number(s.opacity) === 0) return [];
                        const blur = s.filter.match(/blur\(\s*([\d.]+)px\s*\)/);
                        if (s.imageRendering === "pixelated" || s.imageRendering === "crisp-edges"
                            || (blur && Number(blur[1]) > 0)) preservesSampling = true;
                    }
                    return [preservesSampling];
                });
                if (!visible.length) return "No visible canvas";
                const quality = \#(report);
                if (quality == null) return visible.every(Boolean) ? "" : "Missing resolution report";
                const factor = quality.factor;
                return Number.isFinite(factor) && factor > 0 && factor <= 1.02 ? "" : "Invalid resolution factor: " + factor;
            })()
            """#)
        return try XCTUnwrap(result as? String)
    }

    private func loadCanvasFixture(in web: PlayerWebView) async {
        let ready = expectation(description: "Visible canvas drawing")
        web.onArtworkPresentation = { if $0 == .ready { ready.fulfill() } }
        let html = """
            <html><head></head><body>
            <canvas id="art" width="16" height="16" style="width:120px;height:120px"></canvas>
            <canvas id="detail" width="16" height="16" style="width:120px;height:120px"></canvas>
            <script>document.getElementById('art').getContext('2d').fillRect(0, 0, 16, 16)</script>
            </body></html>
            """
        let script = Script(id: "resolution-test", address: "0xresolution", name: "Canvas fixture",
                            value: html, metadata: .init(kind: .html, renderingProfile: .artBlocks))
        let token = CollectionTokens.Item(id: "17", name: nil, hash: "0x" + String(repeating: "a", count: 64))
        web.loadArtwork(.html(RawHtmlGenerator.createHtml(script: script, token: token)))
        await fulfillment(of: [ready], timeout: 10)
    }

    func testCalibratedCanvasRequiresResolutionUnlessSamplingIsPreserved() async throws {
        let web = PlayerWebView.make(playerMenuDelegate: nil)
        let window = makeArtworkTestWindow(content: web)
        defer {
            web.stopLoading()
            window.close()
        }
        await loadCanvasFixture(in: web)
        for (change, accepted) in [
            ("document.getElementById('art').style.imageRendering = 'auto'", false),
            ("document.getElementById('art').style.imageRendering = 'pixelated'", true),
            ("document.getElementById('detail').getContext('2d').fillRect(0, 0, 16, 16)", false),
            ("document.getElementById('detail').style.filter = 'blur(2px)'", true),
            ("document.getElementById('art').style.imageRendering = 'auto'", false),
            ("document.body.style.filter = 'blur(2px)'", true),
            ("document.body.style.opacity = 0", false)
        ] {
            _ = try await web.evaluateJavaScript("\(change); true")
            let issue = try await resolutionIssue(in: web, report: "null")
            XCTAssertEqual(issue.isEmpty, accepted, "\(change): \(issue)")
        }
        _ = try await web.evaluateJavaScript("document.body.style.opacity = 1; document.body.style.filter = 'none'; true")
        for (factor, accepted) in [("0", false), ("NaN", false), ("1.03", false), ("1.02", true)] {
            let issue = try await resolutionIssue(in: web, report: "{factor: \(factor)}")
            XCTAssertEqual(issue.isEmpty, accepted, "factor \(factor): \(issue)")
        }
    }

    func testInstancedWebGLLayerRequiresResolutionAlongsidePixelatedCanvas() async throws {
        let web = PlayerWebView.make(playerMenuDelegate: nil)
        let window = makeArtworkTestWindow(content: web)
        defer {
            web.stopLoading()
            window.close()
        }
        await loadCanvasFixture(in: web)
        for indexed in [false, true] {
            let result = try await web.callAsyncJavaScript("""
                document.getElementById('art').style.imageRendering = 'pixelated';
                const previous = document.querySelector('canvas:last-of-type');
                const canvas = previous.cloneNode();
                canvas.id = indexed ? 'indices' : 'vertices';
                previous.replaceWith(canvas);
                const gl = canvas.getContext('webgl');
                const angle = gl?.getExtension('ANGLE_instanced_arrays');
                if (!angle) return null;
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
                gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, gl.createBuffer());
                gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint8Array([0]), gl.STATIC_DRAW);
                function draw(count) {
                    if (indexed) angle.drawElementsInstancedANGLE(gl.POINTS, 1, gl.UNSIGNED_BYTE, 0, count);
                    else angle.drawArraysInstancedANGLE(gl.POINTS, 0, 1, count);
                }
                draw(0);
                const empty = window.__artBlocksPreviewHasDrawing(canvas);
                gl.bindFramebuffer(gl.FRAMEBUFFER, gl.createFramebuffer());
                gl.bindRenderbuffer(gl.RENDERBUFFER, gl.createRenderbuffer());
                gl.renderbufferStorage(gl.RENDERBUFFER, gl.RGBA4, 16, 16);
                gl.framebufferRenderbuffer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.RENDERBUFFER,
                    gl.getParameter(gl.RENDERBUFFER_BINDING));
                draw(1);
                const offscreen = window.__artBlocksPreviewHasDrawing(canvas);
                gl.bindFramebuffer(gl.FRAMEBUFFER, null);
                draw(1);
                const pixel = new Uint8Array(4);
                gl.readPixels(8, 8, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pixel);
                window.dispatchEvent(new Event('artBlocksPreviewInspectResolution'));
                window.dispatchEvent(new Event('artBlocksPreviewInspectResolution'));
                const report = window.__artBlocksPreviewResolution;
                return { error: gl.getError(), alpha: pixel[3], empty, offscreen,
                         measured: report?.measuredSurfaceKey, factor: report?.factor };
                """, arguments: ["indexed": indexed], contentWorld: .page)
            if result == nil || result is NSNull { throw XCTSkip("ANGLE_instanced_arrays is unavailable") }
            let state = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(state["error"] as? Int, 0)
            XCTAssertEqual(state["alpha"] as? Int, 255)
            XCTAssertEqual(state["empty"] as? Bool, false)
            XCTAssertEqual(state["offscreen"] as? Bool, false)
            XCTAssertEqual(state["measured"] as? String, indexed ? "id:indices" : "id:vertices")
            XCTAssertGreaterThan(try XCTUnwrap(state["factor"] as? Double), 1.02)
            let issue = try await resolutionIssue(in: web, report: "null")
            XCTAssertEqual(issue, "Missing resolution report")
        }
    }

    private func presentationDetails(in web: PlayerWebView) async throws -> String {
        var details: String?
        let script = """
            JSON.stringify({
                state: document.readyState,
                error: window.__renderTestError,
                viewport: [innerWidth, innerHeight],
                canvases: Array.from(document.querySelectorAll('canvas'), c => [c.width, c.height]),
                elements: document.querySelectorAll('*').length,
                text: document.body?.innerText.slice(0, 160)
            })
            """
        let probe = Task {
            do {
                details = try await web.evaluateJavaScript(script) as? String
            } catch {
                details = error.localizedDescription
            }
        }
        defer { probe.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while details == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        return details ?? "WebKit did not respond."
    }
}

@MainActor
private final class ArtBlocksDocumentProbe: NSObject, WKScriptMessageHandler {
    var document: [String: Any]?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.frameInfo.isMainFrame { document = message.body as? [String: Any] }
    }
}

@MainActor
func artBlocksArtwork(in item: SuggestedItem, index: Int) throws -> (ArtworkSource, AspectRatio) {
    if SuggestedItemsService.cachedTokens(collectionId: item.id) == nil {
        let manifest = try XCTUnwrap(Bundle(for: MacArtBlocksRenderingTests.self).url(
            forResource: item.resourceName, withExtension: "json", subdirectory: "CollectionManifests"
        ), "Missing manifest for \(item.resourceName)")
        try CollectionCatalog.installPreparedTokens(Data(contentsOf: manifest), collectionId: item.id)
    }
    let artwork = try XCTUnwrap(TokenGenerator.webGenerativeToken(specificCollectionId: item.id, tokenIndex: index), item.resourceName)
    let token = try XCTUnwrap(CollectionCatalog.generateToken(specificCollectionId: item.id, tokenIndex: index), item.resourceName)
    guard case let .web(source) = token.content else {
        XCTFail("Expected a web token for \(item.resourceName)")
        throw ArtworkContentResolver.Failure.invalidReference
    }
    let dependency = try XCTUnwrap(item.scriptDependency, item.resourceName)
    guard case let .generative(reference) = source else { throw ArtworkContentResolver.Failure.invalidReference }
    XCTAssertEqual(reference.collectionId, item.id)
    XCTAssertEqual(reference.tokenId, artwork.id)
    XCTAssertEqual(reference.tokenIndex, index)
    XCTAssertEqual(reference.sha256, dependency.sha256)
    XCTAssertEqual(reference.token, artwork)
    return (source, try XCTUnwrap(artwork.aspectRatio, item.resourceName))
}
