import WebKit
import XCTest
@testable import nft_player_vision

nonisolated final class PlayerWebDependencyLoaderTests: XCTestCase {}

@MainActor
extension PlayerWebDependencyLoaderTests {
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
        let gate = PersistentWebContentLoadGate(
            requiresPreparation: { $0 == "artwork" },
            resolve: { _, _, allowsDownloads in
                try await dependency.resolve(allowsDownloads: allowsDownloads)
            }
        )
        return PlayerWebDependencyLoader(coordinator: coordinator, gate: gate, updateStatus: onStatus)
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
