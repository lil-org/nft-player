import Foundation
import WebKit
import XCTest
import PlayerCatalog
import PlayerMedia
@testable import nft_player_ios

nonisolated final class ArtworkAssetHTMLTests: XCTestCase {}

@MainActor
private final class FallbackImageHandler: NSObject, WKURLSchemeHandler {
    private(set) var requests = 0
    private(set) var pending: WKURLSchemeTask?

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        requests += 1
        pending = urlSchemeTask
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        if pending === urlSchemeTask { pending = nil }
    }

    func fail() throws {
        let task = try XCTUnwrap(pending)
        pending = nil
        task.didFailWithError(URLError(.networkConnectionLost))
    }
}

@MainActor
extension ArtworkAssetHTMLTests {
    private func token() -> CollectionTokens.Item {
        CollectionTokens.Item(id: "0", name: nil, hash: "0x" + String(repeating: "a", count: 64))
    }

    private func webView(setup: String = "") -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if !setup.isEmpty {
            configuration.userContentController.addUserScript(WKUserScript(
                source: setup, injectionTime: .atDocumentStart, forMainFrameOnly: true
            ))
        }
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
    }

    private func waitUntil(_ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if (try? await condition()) == true { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Artwork HTML did not reach the expected state")
        throw URLError(.timedOut)
    }

    private enum FallbackActivation {
        case beforeParsing, whilePending, afterFailure
    }

    func testIncompleteDocumentWrapperIsANavigationFailure() async throws {
        let view = webView()
        defer { view.stopLoading() }
        view.loadHTMLString(PlayerMediaHTML.createHTMLDocumentPlaceholder(), baseURL: nil)
        try await waitUntil {
            try await view.evaluateJavaScript("!!document.getElementById('tokenDocument')") as? Bool == true
        }
        let emptyFrame = await PlayerMediaPresentation.probe(view, kind: .htmlDocument)
        XCTAssertEqual(emptyFrame, .navigationFailed)
        _ = try await view.evaluateJavaScript("document.getElementById('tokenDocument').remove()")
        let missingFrame = await PlayerMediaPresentation.probe(view, kind: .htmlDocument)
        XCTAssertEqual(missingFrame, .navigationFailed)
    }

    func testPollingDistinguishesBlankFramesFromArtworkThatCanStillDraw() async throws {
        let view = webView()
        defer { view.stopLoading() }
        let cases: [(String, PlayerMediaPresentation.Outcome)] = [
            ("<head><title>Loading</title></head><body><!-- <canvas> --><div>&nbsp;</div></body>", .failed),
            ("<body style='background:orange'></body>", .presented(nil)),
            ("<head><style>body { background:red }</style></head>", .presented(nil)),
            ("<body><script>document.currentScript.remove()</script></body>", .presented(nil)),
            ("<body onload='void 0'></body>", .presented(nil)),
            ("<svg></svg>", .presented(nil))
        ]
        for (source, expected) in cases {
            let html = PlayerMediaHTML.createInlineHTMLDocumentHTML(documentHTML: source, baseURL: nil)
            view.loadHTMLString(html, baseURL: nil)
            try await waitUntil { !view.isLoading }
            let outcome = await PlayerMediaPresentation.poll(kind: .htmlDocument, expectedURL: nil) { script in
                try? await view.evaluateJavaScript(script) as? String
            }
            XCTAssertEqual(outcome, expected, source)
        }
    }

    func testImageWithDimensionsStillRequiresSuccessfulDecode() async throws {
        let view = webView()
        defer { view.stopLoading() }
        let source = try XCTUnwrap(URL(string: "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        view.loadHTMLString(PlayerMediaHTML.createImageHTML(imageURL: source.absoluteString), baseURL: nil)
        try await waitUntil {
            try await view.evaluateJavaScript("tokenImage.complete && tokenImage.naturalWidth === 1") as? Bool == true
        }
        _ = try await view.evaluateJavaScript("tokenImage.decode = async () => { throw new Error('decode failed') }; true")
        let direct = await PlayerMediaPresentation.probe(view, kind: .image)
        let polled = await PlayerMediaPresentation.poll(kind: .image, expectedURL: source) { script in
            try? await view.evaluateJavaScript(script) as? String
        }
        XCTAssertEqual(direct, .failed)
        XCTAssertEqual(polled, .failed)
        XCTAssertEqual(polled.failure, .media())

        _ = try await view.evaluateJavaScript("""
            delete tokenImage.playerDecodeStatus;
            Object.defineProperty(tokenImage, 'complete', {value: false});
            true
            """)
        let rejected = await PlayerMediaPresentation.poll(kind: .image, expectedURL: source) { script in
            try? await view.evaluateJavaScript(script) as? String
        }
        XCTAssertEqual(rejected.failure, .media())
    }

    func testPollingDistinguishesFrameReadinessVideoFailureAndStaleImages() async throws {
        let view = webView()
        defer { view.stopLoading() }
        let document = PlayerMediaHTML.createInlineHTMLDocumentHTML(
            documentHTML: "<body>Artwork</body>", baseURL: nil
        )
        view.loadHTMLString(document, baseURL: nil)
        try await waitUntil {
            try await view.evaluateJavaScript("document.querySelector('iframe')?.contentDocument?.body?.textContent") as? String == "Artwork"
        }
        func poll(_ kind: PlayerMediaDescriptor.WebMediaKind, _ url: URL? = nil) async -> PlayerMediaPresentation.Outcome {
            await PlayerMediaPresentation.poll(kind: kind, expectedURL: url) { script in
                try? await view.evaluateJavaScript(script) as? String
            }
        }
        let ready = await poll(.htmlDocument)
        XCTAssertTrue(ready.isPresented)
        _ = try await view.evaluateJavaScript("""
            const video = document.createElement('video');
            video.id = "\(PlayerMediaHTML.videoElementId)";
            Object.defineProperty(video, 'error', { value: { code: 3 } });
            const image = document.createElement('img');
            image.id = "\(PlayerMediaHTML.imageElementId)";
            image.src = "data:image/gif;base64,broken";
            document.body.append(video, image);
            true
            """)
        let failed = await poll(.video)
        XCTAssertEqual(failed, .failed)
        let stale = await poll(.image, URL(fileURLWithPath: "/previous.gif"))
        XCTAssertEqual(stale, .stale)
    }

    func testStaticFallbackRetriesOnlyTheMatchingFailedImage() async throws {
        try await checkFallbackRetry(.beforeParsing)
        try await checkFallbackRetry(.whilePending)
        try await checkFallbackRetry(.afterFailure)
    }

    private func checkFallbackRetry(_ activation: FallbackActivation) async throws {
        let handler = FallbackImageHandler()
        let source = "fixture://artwork/1.gif"
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(handler, forURLScheme: "fixture")
        if activation == .beforeParsing {
            let script = """
            (function(expectedURL) {
                \(PlayerMediaHTML.retryFailedImageJavaScript)
            })("\(source)");
            """
            configuration.userContentController.addUserScript(WKUserScript(
                source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true
            ))
        }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        defer { view.stopLoading() }
        let html = PlayerMediaHTML.createImageHTML(imageURL: source)
            .replacingOccurrences(of: "default-src ", with: "default-src fixture: ")
        view.loadHTMLString(html, baseURL: nil)
        try await waitUntil { handler.pending != nil }
        func retry(_ url: String) async throws {
            _ = try await view.callAsyncJavaScript(
                PlayerMediaHTML.retryFailedImageJavaScript,
                arguments: ["expectedURL": url], contentWorld: .page
            )
        }
        switch activation {
        case .beforeParsing:
            try handler.fail()
        case .whilePending:
            let firstRequest = handler.pending
            try await retry(source)
            XCTAssertTrue(handler.pending === firstRequest)
            try handler.fail()
        case .afterFailure:
            try handler.fail()
            try await waitUntil {
                try await view.evaluateJavaScript("tokenImage.complete && !tokenImage.naturalWidth") as? Bool == true
            }
            try await retry("fixture://artwork/other.gif")
            XCTAssertEqual(handler.requests, 1)
            try await retry(source)
        }
        try await waitUntil { handler.requests == 2 }
        let task = try XCTUnwrap(handler.pending)
        let data = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        task.didReceive(URLResponse(url: try XCTUnwrap(task.request.url), mimeType: "image/gif",
                                    expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
        try await waitUntil {
            try await view.evaluateJavaScript("tokenImage.naturalWidth === 1") as? Bool == true
        }
        try await retry(source)
        let width = try await view.evaluateJavaScript("tokenImage.naturalWidth")
        XCTAssertEqual(width as? Int, 1)
        XCTAssertEqual(handler.requests, 2)
    }

    func testEveryHTMLTemplateStartsItsPolicyBeforeExecutableContent() throws {
        for profile: Script.RenderingProfile? in [nil, .artBlocks] {
            for kind in [
                Script.Kind.js, .svg, .html, .p5js100, .p5js140, .p5js160, .p5js190, .p5js11111,
                .paper, .twemoji, .processingjs146, .three, .three155, .three160, .three167,
                .babylon500, .regl, .tone, .tone1504
            ] {
                let script = Script(
                    id: "policy-fixture", address: "0xpolicy", name: "Policy fixture", abId: "0",
                    value: kind == .html ? "<html><head><script>window.artist = true;</script></head></html>" : "window.artist = true;",
                    metadata: .init(kind: kind, renderingProfile: profile)
                )
                let html = RawHtmlGenerator.createHtml(script: script, token: token(), forceLibScript: "window.library = true;")
                let policy = try XCTUnwrap(html.range(of: "http-equiv=\"Content-Security-Policy\""), kind.rawValue)
                let firstScript = try XCTUnwrap(html.range(of: "<script"), kind.rawValue)
                XCTAssertLessThan(policy.lowerBound, firstScript.lowerBound, kind.rawValue)
                XCTAssertFalse(html.contains("https://gateway.pinata.cloud/"))
                XCTAssertFalse(html.contains("https://arweave.net/"))
            }
        }
    }

    func testRendererTemplatesPreserveScriptAndCanvasOrder() throws {
        let data = "<script>let tokenData = "
        let library = "<script>library()</script>"
        let artist = "<script>artist()</script>"
        let tuning = "<script>tune()</script>"
        let canvas = "<canvas></canvas>"
        let templates: [(Script.Kind, [String])] = [
            (.svg, ["</head>", "<body></body>", data, artist, tuning]),
            (.js, [data, "</head>", "<body>", canvas, artist, tuning, "</body>"]),
            (.processingjs146, [library, data, "<body>", #"<script type="application/processing">artist()</script>"#, canvas, tuning, "</body>"]),
            (.p5js100, [library, data, artist, tuning, "<style", "</head>"]),
            (.paper, [library, data, artist, tuning, "<style", "</head>"]),
            (.twemoji, ["<script>window.twemoji = undefined;</script>", data, artist, tuning, "</head>"]),
            (.three, [library, "<body></body>", data, artist, tuning]),
            (.three167, [data, #"<script type="importmap">"#, "<body>", #"<script type="module">artist()</script>"#, tuning, "</body>"]),
            (.babylon500, [library, data, "<body>", #"<canvas id="babylon-canvas"></canvas>"#, artist, tuning, "</body>"]),
            (.regl, [library, data, "<body>", artist, tuning, "</body>"]),
            (.tone, [library, "<body>", canvas, "</body>", data, artist, tuning])
        ]
        for (kind, expected) in templates {
            let script = Script(
                id: "order", address: "0xorder", name: "Order", value: "artist()",
                metadata: .init(kind: kind, renderingProfile: .artBlocks, nftPlayerDisplayTuning: "tune()",
                                additionalLibraries: [.seedrandom305, .p5svg], isModule: true)
            )
            let html = RawHtmlGenerator.createHtml(script: script, token: token(), forceLibScript: "library()") {
                $0.rawValue + "()"
            }
            var remaining = html[...]
            let prelude = ["window.showPreviewError =", "<script>seedrandom305()</script>", "<script>p5svg()</script>"]
            for fragment in prelude + expected {
                let range = try XCTUnwrap(remaining.range(of: fragment), "\(kind.rawValue) missing or misplaced \(fragment)")
                remaining = remaining[range.upperBound...]
            }
        }
    }

    func testEmbeddedHTMLKeepsLibraryPositionAndEscapesInlineScriptEndTags() throws {
        let script = Script(
            id: "embedded", address: "0x", name: "Embedded",
            value: """
            <!doctype html><html><head><title>Original</title>
            <script src="https://cdnjs.cloudflare.com/ajax/libs/p5.js/1.4.0/p5.min.js"></script>
            </head><body><script>artist()</script></body></html>
            """,
            metadata: .init(kind: .html, nftPlayerDisplayTuning: "tune()", additionalLibraries: [.seedrandom305])
        )
        let html = RawHtmlGenerator.createHtml(script: script, token: token()) {
            $0 == .p5js140 ? #"p5("</script>")"# : "seed()"
        }
        XCTAssertFalse(html.contains("cdnjs.cloudflare.com"))
        var remaining = html[...]
        for fragment in [
            "Content-Security-Policy", "<script>seed()</script>", "<script>let tokenData = ",
            "<script>tune()</script>", "<title>Original</title>", #"<script>p5("<\/script>")</script>"#,
            "</head>", "<script>artist()</script>"
        ] {
            let range = try XCTUnwrap(remaining.range(of: fragment), "Missing or misplaced \(fragment)")
            remaining = remaining[range.upperBound...]
        }
    }

    func testArtistHooksOnlyWrapTheArtistWhenOtherScriptsHaveTheSameSource() throws {
        let source = "render()"
        let script = Script(
            id: "0xa7d8d9ef8d8ce8992df33d8b8cf4aebabd5bd270340", address: "0x", name: "Vahria", value: source,
            metadata: .init(kind: .three, renderingProfile: .artBlocks, nftPlayerDisplayTuning: source)
        )
        let hook = script.renderPlan.afterArtist
        XCTAssertFalse(hook.isEmpty)
        let html = RawHtmlGenerator.createHtml(script: script, token: token(), forceLibScript: source)
        XCTAssertEqual(html.components(separatedBy: hook).count, 2)
        XCTAssertTrue(html.contains("<script>\(source)</script><script>\(hook)</script>\n<script>\(source)</script>"))
    }

    func testExternalRequestsAreBlockedInDocumentAndNestedHTMLWhileInlineContentRuns() async throws {
        let exercise = """
        const state = top.__policyProbe;
        const label = window === top ? 'main' : 'child';
        document.addEventListener('securitypolicyviolation', event => {
          state.violations.push(label + ':' + event.effectiveDirective);
        });
        eval("state.inline.push(label)");
        const image = new Image();
        image.src = 'https://external-assets.invalid/image.png';
        document.body.appendChild(image);
        const script = document.createElement('script');
        script.src = 'https://external-assets.invalid/script.js';
        document.body.appendChild(script);
        fetch('https://external-assets.invalid/data.json').catch(() => state.rejections.push(label));
        const localImage = new Image();
        localImage.onload = () => state.images.push(label);
        localImage.src = 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"><rect width="1" height="1" fill="red"/></svg>');
        document.body.appendChild(localImage);
        """
        let child = "<html><body><script>" + exercise + "</script></body></html>"
        let childJSON = String(decoding: try JSONSerialization.data(withJSONObject: child, options: [.fragmentsAllowed]), as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
        let html = ArtworkAssetPolicy.protectHTML("""
        <html><body><script>
        window.__policyProbe = {violations: [], inline: [], rejections: [], images: []};
        \(exercise)
        const frame = document.createElement('iframe');
        frame.srcdoc = \(childJSON);
        document.body.appendChild(frame);
        </script></body></html>
        """)
        let view = webView()
        defer { view.stopLoading() }
        view.loadHTMLString(html, baseURL: nil)
        try await waitUntil {
            (try await view.evaluateJavaScript("window.__policyProbe?.violations.length === 6 && window.__policyProbe?.images.length === 2 && window.__policyProbe?.rejections.length === 2")) as? Bool == true
        }
        let snapshot = try await view.evaluateJavaScript("window.__policyProbe")
        let state = try XCTUnwrap(snapshot as? [String: Any])
        XCTAssertEqual(Set(try XCTUnwrap(state["inline"] as? [String])), ["main", "child"])
        let violations = Set(try XCTUnwrap(state["violations"] as? [String]))
        for context in ["main", "child"] {
            XCTAssertTrue(violations.contains(context + ":img-src"))
            XCTAssertTrue(violations.contains(context + ":script-src-elem") || violations.contains(context + ":script-src"))
            XCTAssertTrue(violations.contains(context + ":connect-src"))
        }
    }

    func testDopamineUsesNativeEmojiWithSavedPreferenceAndHeadlessBrowser() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "dopamine_machines"))
        let script = try JavaScriptLibraryFixtures.script(collectionId: item.id)
        let token = try XCTUnwrap(CollectionTokenFixtures.tokens(collectionId: item.id).items.first)
        XCTAssertEqual(script.kind, .twemoji)
        XCTAssertTrue(script.renderPlan.dependencies.isEmpty)
        let html = RawHtmlGenerator.createHtml(script: script, token: token, forceLibScript: "throw new Error('Twemoji must not load');")
        XCTAssertTrue(PersistentJavaScriptLibrary.requiredDependencies(in: html).isEmpty)
        for (saved, headless) in [(false, false), (true, false), (true, true)] {
            let view = webView(setup: """
            window.twemoji = {parse: () => { throw new Error('Twemoji must not run'); }};
            Object.defineProperty(window, 'localStorage', { value: {
              getItem: key => key === '__DOPAMINE_EMOJI_TOGGLE__' ? '\(saved)' : null,
              setItem: () => {}
            }});
            """)
            if headless { view.customUserAgent = "Headless artwork test" }
            defer { view.stopLoading() }
            view.loadHTMLString(html, baseURL: nil)
            try await waitUntil {
                (try await view.evaluateJavaScript("document.querySelector('#main')?.childElementCount > 0")) as? Bool == true
            }
            let snapshot = try await view.evaluateJavaScript("""
            ({twemoji: !!window.twemoji, polyfill: USE_EMOJI_POLYFILL,
              headless: IS_HEADLESS, images: document.querySelectorAll('img.emojiPolyfill').length})
            """)
            let state = try XCTUnwrap(snapshot as? [String: Any])
            XCTAssertEqual(state["twemoji"] as? Bool, false)
            XCTAssertEqual(state["polyfill"] as? Bool, false)
            XCTAssertEqual(state["headless"] as? Bool, headless)
            XCTAssertEqual(state["images"] as? Int, 0)
            _ = try await view.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown', {key: 'e'}));")
            let images = try await view.evaluateJavaScript("document.querySelectorAll('img.emojiPolyfill').length")
            XCTAssertEqual(images as? Int, 0)
        }
    }

    func testHypertypeLoadsPinnedCachedDependencyWithEmptyGatewayDefaults() async throws {
        let item = try XCTUnwrap(SuggestedItemsService.item(resourceName: "hypertype"))
        let script = try JavaScriptLibraryFixtures.script(collectionId: item.id)
        let token = try XCTUnwrap(CollectionTokenFixtures.tokens(collectionId: item.id).items.first)
        let html = try await RawHtmlGenerator.resolveDependencies(
            in: RawHtmlGenerator.createHtml(script: script, token: token),
            collectionId: item.id, cache: JavaScriptLibraryFixtures.cache
        )
        XCTAssertTrue(html.contains("data:text/javascript;base64,"))
        let view = webView()
        defer { view.stopLoading() }
        view.loadHTMLString(html, baseURL: nil)
        try await waitUntil {
            (try await view.evaluateJavaScript("document.querySelector('svg')?.childElementCount > 1")) as? Bool == true
        }
        let gateways = try await view.evaluateJavaScript("[tokenData.preferredIPFSGateway, tokenData.preferredArweaveGateway]")
        XCTAssertEqual(gateways as? [String], ["", ""])
    }
}
