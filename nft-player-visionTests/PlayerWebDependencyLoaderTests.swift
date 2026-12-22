import UIKit
import WebKit
import XCTest
import PlayerMedia
@testable import nft_player_vision

nonisolated final class PlayerWebDependencyLoaderTests: XCTestCase {}

@MainActor
extension PlayerWebDependencyLoaderTests {
    func testPlayerShowsOnlyFailureControlsDuringDependencyResolution() async throws {
        let webView = VisionPlayerWebView.make()
        defer { webView.unloadContent() }

        func descendants(_ view: UIView) -> [UIView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }

        func assertSilentLoading() {
            XCTAssertFalse(webView.isUserInteractionEnabled)
            XCTAssertFalse(descendants(webView).contains {
                $0 is UIActivityIndicatorView || ($0 as? UILabel)?.text == "Loading artwork…"
                    || ($0 as? UIButton)?.currentTitle == Strings.retry
            })
        }

        webView.load(.artwork(.generative(
            collectionId: "missing", tokenId: "0", tokenIndex: 0, sha256: ""
        )))
        assertSilentLoading()

        let deadline = ContinuousClock.now + .seconds(3)
        while !webView.isUserInteractionEnabled, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let retry = try XCTUnwrap(descendants(webView).compactMap { $0 as? UIButton }.first {
            $0.currentTitle == Strings.retry
        })
        retry.sendActions(for: .touchUpInside)
        assertSilentLoading()
    }

    private actor Dependency {
        private(set) var downloadPolicies: [Bool] = []

        func resolve(allowsDownloads: Bool) throws -> String {
            downloadPolicies.append(allowsDownloads)
            if downloadPolicies.count == 1 { throw URLError(.notConnectedToInternet) }
            return "prepared"
        }
    }

    private func makeLoader(
        _ dependency: Dependency,
        onLoad: @escaping (String, URL?) -> Void,
        onStatus: @escaping (PlayerWebDependencyLoader.Status?) -> Void
    ) -> PlayerWebDependencyLoader {
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true },
            stopLoading: {},
            loadHTMLString: { html, baseURL in
                if !html.isEmpty { onLoad(html, baseURL) }
                return nil
            },
            loadFileURL: { _, _ in
                XCTFail("Unexpected file load")
                return nil
            }
        )
        let gate = PersistentWebContentLoadGate<ArtworkSource, ArtworkDocument>(
            requiresPreparation: { $0 == .html("artwork") },
            resolve: { _, _, allowsDownloads in
                ArtworkDocument(html: try await dependency.resolve(allowsDownloads: allowsDownloads))
            }
        )
        return PlayerWebDependencyLoader(coordinator: coordinator, gate: gate, updateStatus: onStatus)
    }

    func testImageFallbackRestartsInterruptedNavigationAndPreservesMatchingPage() throws {
        let view = WKWebView()
        let html = "<html><body>fallback</body></html>"
        var navigations: [WKNavigation] = []
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true },
            stopLoading: {},
            loadHTMLString: { string, baseURL in
                XCTAssertEqual(string, html)
                XCTAssertNil(baseURL)
                guard let navigation = view.loadHTMLString(string, baseURL: baseURL) else { return nil }
                navigations.append(navigation)
                return navigation
            },
            loadFileURL: { _, _ in XCTFail("Unexpected file load"); return nil }
        )
        let loader = PlayerWebDependencyLoader(coordinator: coordinator, updateStatus: { _ in })
        let stopped = try XCTUnwrap(loader.loadHTMLString(html, baseURL: nil))
        coordinator.prepareForStopLoading()
        loader.ensureImageFallback(html) { XCTFail("Failed navigation triggered a retry") }
        XCTAssertEqual(navigations.count, 2)
        let failed = try XCTUnwrap(navigations.last)
        loader.webView(view, didFailProvisionalNavigation: failed, withError: URLError(.cancelled))

        var commits = 0
        loader.ensureImageFallback(html) { commits += 1 }
        loader.ensureImageFallback(html)
        XCTAssertEqual(navigations.count, 3)
        let replacement = try XCTUnwrap(navigations.last)
        loader.webView(view, didCommit: stopped)
        loader.webView(view, didFinish: failed)
        XCTAssertEqual(commits, 0)
        loader.webView(view, didCommit: replacement)
        XCTAssertEqual(commits, 1)
        loader.webView(view, didFinish: replacement)
        loader.ensureImageFallback(html) { commits += 1 }
        XCTAssertEqual(commits, 2)
        XCTAssertEqual(navigations.count, 3)
    }

    func testFailedLoadWaitsForExplicitRetryAndPreservesBaseURL() async {
        let dependency = Dependency()
        let baseURL = URL(fileURLWithPath: "/artwork/")
        let failed = expectation(description: "Retry offered")
        let ready = expectation(description: "Prepared HTML loaded")
        var statuses: [PlayerWebDependencyLoader.Status?] = []
        let loader = makeLoader(dependency, onLoad: { html, url in
            XCTAssertEqual(html, "prepared")
            XCTAssertEqual(url, baseURL)
            ready.fulfill()
        }, onStatus: { status in
            statuses.append(status)
            if status == .failed { failed.fulfill() }
        })

        loader.loadHTMLString("artwork", baseURL: baseURL)
        loader.loadHTMLString("artwork", baseURL: baseURL)
        await fulfillment(of: [failed], timeout: 2)
        loader.loadHTMLString("artwork", baseURL: baseURL)
        XCTAssertEqual(statuses, [.loading, .failed])
        loader.retry()
        await fulfillment(of: [ready], timeout: 2)
        loader.loadHTMLString("artwork", baseURL: baseURL)
        XCTAssertEqual(statuses, [.loading, .failed, .loading, nil])
        let policies = await dependency.downloadPolicies
        XCTAssertEqual(policies, [true, true])
    }

    func testMissingPreviewCanRetryFromCacheAndThenAllowDownloads() async {
        let dependency = Dependency()
        let missed = expectation(description: "Preview stays covered on a cache miss")
        let cached = expectation(description: "Preview becomes available")
        let selected = expectation(description: "Selection permits downloads")
        var statuses: [PlayerWebDependencyLoader.Status?] = []
        let loader = makeLoader(dependency, onLoad: { html, _ in
            XCTAssertEqual(html, "prepared")
            if statuses.contains(.loading) { selected.fulfill() } else { cached.fulfill() }
        }, onStatus: { status in
            statuses.append(status)
            if statuses == [.preview, .preview] { missed.fulfill() }
        })

        loader.allowsDownloads = false
        loader.loadHTMLString("artwork", baseURL: nil)
        await fulfillment(of: [missed], timeout: 2)
        loader.loadHTMLString("artwork", baseURL: nil)
        await fulfillment(of: [cached], timeout: 2)
        loader.allowsDownloads = true
        loader.loadHTMLString("artwork", baseURL: nil)
        await fulfillment(of: [selected], timeout: 2)
        let policies = await dependency.downloadPolicies
        XCTAssertEqual(policies, [false, false, true])
        XCTAssertFalse(statuses.contains(.failed))
    }

    func testPlainHTMLAndResetDiscardRetryState() {
        var statuses: [PlayerWebDependencyLoader.Status?] = []
        var loaded: [String] = []
        let loader = makeLoader(Dependency(), onLoad: { html, _ in loaded.append(html) }, onStatus: {
            statuses.append($0)
        })
        loader.loadHTMLString("artwork", baseURL: nil)
        loader.loadHTMLString("plain", baseURL: nil)
        loader.retry()
        loader.loadHTMLString("artwork", baseURL: nil)
        loader.reset()
        loader.retry()
        XCTAssertEqual(loaded, ["plain"])
        XCTAssertEqual(statuses, [.loading, nil, .loading, nil])
    }
}
