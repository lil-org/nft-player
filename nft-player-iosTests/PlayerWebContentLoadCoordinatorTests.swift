import WebKit
import XCTest
@_spi(Testing) import PlayerMedia
@testable import nft_player_ios

nonisolated final class PlayerWebContentLoadCoordinatorTests: XCTestCase {}

@MainActor
extension PlayerWebContentLoadCoordinatorTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func waitForRemoval(_ url: URL) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while FileManager.default.fileExists(atPath: url.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testHTMLCommitActionFollowsOnlyTheCurrentNavigation() throws {
        let view = WKWebView()
        var visible = false
        var navigations = [WKNavigation]()
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { visible }, stopLoading: {},
            loadHTMLString: { html, baseURL in
                guard let navigation = view.loadHTMLString(html, baseURL: baseURL) else { return nil }
                navigations.append(navigation)
                return navigation
            },
            loadFileURL: { _, _ in nil }
        )

        coordinator.loadHTMLString("first", baseURL: nil)
        coordinator.whenCurrentHTMLCommits { XCTFail("Replaced document triggered a retry") }
        XCTAssertTrue(navigations.isEmpty)
        visible = true
        coordinator.loadPendingContentIfNeeded(wasVisible: false, isVisible: true)
        let first = try XCTUnwrap(navigations.first)
        let second = try XCTUnwrap(coordinator.loadHTMLString("second", baseURL: nil))
        var retries = 0
        coordinator.whenCurrentHTMLCommits { retries += 1 }
        coordinator.didCommit(first)
        coordinator.didFinish(first)
        XCTAssertEqual(retries, 0)
        coordinator.didCommit(second)
        XCTAssertEqual(retries, 1)
        coordinator.whenCurrentHTMLCommits { retries += 1 }
        XCTAssertEqual(retries, 2)
        coordinator.didFinish(second)
        XCTAssertEqual(retries, 2)
        coordinator.whenCurrentHTMLCommits { retries += 1 }
        XCTAssertEqual(retries, 3)

        let third = try XCTUnwrap(coordinator.loadHTMLString("third", baseURL: nil))
        coordinator.whenCurrentHTMLCommits { XCTFail("Unloaded document triggered a retry") }
        coordinator.unloadContent()
        coordinator.didCommit(third)
        coordinator.didFinish(third)
    }

    func testOnlyLatestPreloadRunsAfterCurrentDocumentFinishes() throws {
        let view = WKWebView()
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true }, stopLoading: {},
            loadHTMLString: { view.loadHTMLString($0, baseURL: $1) },
            loadFileURL: { _, _ in nil }
        )
        let first = try XCTUnwrap(coordinator.loadHTMLString("first", baseURL: nil))
        coordinator.whenCurrentContentLoads { XCTFail("Replaced page preloaded an image") }
        let second = try XCTUnwrap(coordinator.loadHTMLString("second", baseURL: nil))
        coordinator.whenCurrentContentLoads { XCTFail("Obsolete neighbor preloaded") }
        var preloads = [String]()
        coordinator.whenCurrentContentLoads { preloads.append("next") }
        coordinator.didFinish(first)
        coordinator.didCommit(second)
        XCTAssertTrue(preloads.isEmpty)
        coordinator.didFinish(second)
        XCTAssertEqual(preloads, ["next"])
        coordinator.whenCurrentContentLoads { preloads.append("previous") }
        XCTAssertEqual(preloads, ["next", "previous"])
    }

    func testRetryUsesLatestPreloadUntilCleared() throws {
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true }, stopLoading: {},
            loadHTMLString: { _, _ in nil }, loadFileURL: { _, _ in nil }
        )
        coordinator.loadHTMLString("page", baseURL: nil)
        let retry = try XCTUnwrap(coordinator.retryActionForCurrentContent())
        var preloads = 0
        coordinator.whenCurrentContentLoads { preloads += 1 }
        XCTAssertEqual(preloads, 1)
        retry()
        XCTAssertEqual(preloads, 2)
        coordinator.whenCurrentContentLoads(nil)
        retry()
        XCTAssertEqual(preloads, 2)
    }

    func testPreloadDeduplicationEndsWhenTheRequestStops() {
        var visible = false
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { visible }, stopLoading: {},
            loadHTMLString: { _, _ in nil }, loadFileURL: { _, _ in nil }
        )
        let neighbor = URL(fileURLWithPath: "/next.gif")
        var preloads = 0
        func load() {
            coordinator.loadHTMLString("page", baseURL: nil)
            coordinator.whenCurrentContentLoads(key: neighbor) { preloads += 1 }
        }

        load()
        coordinator.prepareForStopLoading()
        load()
        XCTAssertEqual(preloads, 0)
        visible = true
        coordinator.loadPendingContentIfNeeded(wasVisible: false, isVisible: true)
        XCTAssertEqual(preloads, 1)
        load()
        XCTAssertEqual(preloads, 1)
        coordinator.whenCurrentContentLoads(nil)
        load()
        XCTAssertEqual(preloads, 2)
    }

    func testLocalPageWaitsForSizeAndLoadsInWebKit() async throws {
        let root = try directory()
        let view = AutoReloadingWebView.new
        defer { view.unloadContent() }
        let ready = expectation(description: "WebKit finished loading the file")
        view.loadLocalHTMLString(
            #"<html><head><meta charset="utf-8"></head><body>sample ✓</body></html>"#,
            htmlDirectoryURL: root,
            allowingReadAccessTo: root,
            onSuccess: { ready.fulfill() },
            onFailure: { XCTFail("Local navigation failed") }
        )
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        await fulfillment(of: [ready], timeout: 10)
        let text = try await view.evaluateJavaScript("document.body.textContent")
        XCTAssertEqual(text as? String, "sample ✓")
    }

    func testIdenticalRequestsSharePreparationAndNavigation() async throws {
        let root = try directory()
        let directory = root.appendingPathComponent("pages")
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let navigation = try XCTUnwrap(WKWebView().loadHTMLString("page", baseURL: nil))
        let started = expectation(description: "Only one navigation")
        let succeeded = expectation(description: "All listeners notified")
        succeeded.expectedFulfillmentCount = 4
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { !view.bounds.isEmpty }, stopLoading: {}, loadHTMLString: { _, _ in nil },
            loadFileURL: { url, readAccess in
                XCTAssertEqual(readAccess, root)
                XCTAssertEqual(url.deletingLastPathComponent().path, directory.path)
                XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "page")
                started.fulfill()
                return navigation
            }
        )
        func load() {
            coordinator.loadLocalHTMLString("page", htmlDirectoryURL: directory, allowingReadAccessTo: root,
                                            onSuccess: { succeeded.fulfill() }, onFailure: { XCTFail() })
        }
        load()
        load()
        await fulfillment(of: [started], timeout: 2)
        load()
        view.frame = .zero
        load()
        coordinator.didFinish(navigation)
        await fulfillment(of: [succeeded], timeout: 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        coordinator.unloadContent()
        try await waitForRemoval(file)
    }

    func testFailedPreparationNotifiesEveryListenerAndCanRetry() async throws {
        let root = try directory()
        let directory = root.appendingPathComponent("pages")
        try Data().write(to: directory)
        let failed = expectation(description: "Write rejected")
        failed.expectedFulfillmentCount = 2
        let started = expectation(description: "Retry started")
        let navigation = try XCTUnwrap(WKWebView().loadHTMLString("retry", baseURL: nil))
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true }, stopLoading: {}, loadHTMLString: { _, _ in nil },
            loadFileURL: { _, _ in
                started.fulfill()
                return navigation
            }
        )
        for _ in 0..<2 {
            coordinator.loadLocalHTMLString("page", htmlDirectoryURL: directory, allowingReadAccessTo: root,
                                            onFailure: { failed.fulfill() })
        }
        await fulfillment(of: [failed], timeout: 2)
        try FileManager.default.removeItem(at: directory)
        coordinator.loadLocalHTMLString("page", htmlDirectoryURL: directory, allowingReadAccessTo: root)
        await fulfillment(of: [started], timeout: 2)
        coordinator.invalidateRequestedContent()
    }

    func testSizeLostDuringWriteDefersNavigationUntilVisible() async throws {
        let root = try directory()
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let hidden = expectation(description: "Write finished while hidden")
        let loaded = expectation(description: "Navigation started after layout")
        let navigation = try XCTUnwrap(WKWebView().loadHTMLString("page", baseURL: nil))
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: {
                if view.bounds.isEmpty { hidden.fulfill() }
                return !view.bounds.isEmpty
            },
            stopLoading: {},
            loadHTMLString: { _, _ in nil },
            loadFileURL: { _, _ in
                XCTAssertFalse(view.bounds.isEmpty)
                loaded.fulfill()
                return navigation
            }
        )
        coordinator.loadLocalHTMLString("page", htmlDirectoryURL: root, allowingReadAccessTo: root)
        view.frame = .zero
        await fulfillment(of: [hidden], timeout: 2)
        let prepared = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(prepared.count, 1)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        coordinator.loadPendingContentIfNeeded(wasVisible: false, isVisible: true)
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), prepared)
        coordinator.didFinish(navigation)
    }

    func testStopRemovesPreparedFileWaitingForSize() async throws {
        let root = try directory()
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let hidden = expectation(description: "Write finished while hidden")
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: {
                if view.bounds.isEmpty { hidden.fulfill() }
                return !view.bounds.isEmpty
            },
            stopLoading: {},
            loadHTMLString: { _, _ in nil },
            loadFileURL: { _, _ in
                XCTFail("Stopped page navigated")
                return nil
            }
        )
        coordinator.loadLocalHTMLString("page", htmlDirectoryURL: root, allowingReadAccessTo: root)
        view.frame = .zero
        await fulfillment(of: [hidden], timeout: 2)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        coordinator.prepareForStopLoading()
        try await waitForRemoval(file)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        coordinator.loadPendingContentIfNeeded(wasVisible: false, isVisible: true)
    }

    private actor DelayedWrite {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var url: URL?
        private(set) var count = 0

        func write(_ html: String, to url: URL, started: XCTestExpectation, finished: XCTestExpectation) async throws {
            count += 1
            if self.url == nil {
                self.url = url
                await withCheckedContinuation {
                    continuation = $0
                    started.fulfill()
                }
                try Data(html.utf8).write(to: url)
                finished.fulfill()
            } else {
                try Data(html.utf8).write(to: url)
            }
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    func testHiddenDuplicateJoinsInFlightWriteAndKeepsBothCallbacks() async throws {
        let root = try directory()
        let gate = DelayedWrite()
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let started = expectation(description: "Write started")
        let finished = expectation(description: "Write finished")
        let first = expectation(description: "First listener notified")
        let second = expectation(description: "Second listener notified")
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { !view.bounds.isEmpty },
            stopLoading: { XCTFail("Duplicate interrupted the write") },
            loadHTMLString: { _, _ in nil },
            loadFileURL: { _, _ in nil },
            localFile: PlayerLocalHTMLFile { try await gate.write($0, to: $1, started: started, finished: finished) }
        )
        coordinator.loadLocalHTMLString("page", htmlDirectoryURL: root, allowingReadAccessTo: root,
                                        onFailure: { first.fulfill() })
        await fulfillment(of: [started], timeout: 2)
        view.frame = .zero
        coordinator.loadLocalHTMLString("page", htmlDirectoryURL: root, allowingReadAccessTo: root,
                                        onFailure: { second.fulfill() })
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        coordinator.loadPendingContentIfNeeded(wasVisible: false, isVisible: true)
        await gate.resume()
        await fulfillment(of: [finished, first, second], timeout: 2)
        let writes = await gate.count
        XCTAssertEqual(writes, 1)
    }

    func testLateWriteCannotReplaceNewerContentAndIsRemoved() async throws {
        let root = try directory()
        let gate = DelayedWrite()
        let started = expectation(description: "Old write pending")
        let finished = expectation(description: "Old write finished")
        let replacement = expectation(description: "Replacement loaded")
        let navigation = try XCTUnwrap(WKWebView().loadHTMLString("page", baseURL: nil))
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true }, stopLoading: {}, loadHTMLString: { _, _ in nil },
            loadFileURL: { url, _ in
                XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "new")
                replacement.fulfill()
                return navigation
            },
            localFile: PlayerLocalHTMLFile { try await gate.write($0, to: $1, started: started, finished: finished) }
        )
        coordinator.loadLocalHTMLString("old", htmlDirectoryURL: root, allowingReadAccessTo: root,
                                        onSuccess: { XCTFail() }, onFailure: { XCTFail() })
        await fulfillment(of: [started], timeout: 2)
        coordinator.loadLocalHTMLString("new", htmlDirectoryURL: root, allowingReadAccessTo: root)
        await fulfillment(of: [replacement], timeout: 2)
        await gate.resume()
        await fulfillment(of: [finished], timeout: 2)
        let oldFile = await gate.url
        try await waitForRemoval(XCTUnwrap(oldFile))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 1)
        coordinator.didFinish(navigation)
    }

    func testStopCancelsPendingWriteAndDiscardsOldNavigationCallbacks() async throws {
        let root = try directory()
        let gate = DelayedWrite()
        let started = expectation(description: "Local file pending")
        let finished = expectation(description: "Cancelled write returned")
        let stopped = expectation(description: "Previous navigation stopped")
        let previous = try XCTUnwrap(WKWebView().loadHTMLString("previous", baseURL: nil))
        let coordinator = PlayerWebContentLoadCoordinator(
            hasVisibleSize: { true },
            stopLoading: { stopped.fulfill() },
            loadHTMLString: { _, _ in previous },
            loadFileURL: { _, _ in
                XCTFail("Cancelled navigation started")
                return nil
            },
            localFile: PlayerLocalHTMLFile { try await gate.write($0, to: $1, started: started, finished: finished) }
        )
        coordinator.loadHTMLString("previous", baseURL: nil)
        coordinator.loadLocalHTMLString("page", htmlDirectoryURL: root, allowingReadAccessTo: root,
                                        onSuccess: { XCTFail() }, onFailure: { XCTFail() })
        await fulfillment(of: [stopped, started], timeout: 2, enforceOrder: true)
        XCTAssertFalse(coordinator.didFail(previous, error: URLError(.badURL)))
        coordinator.prepareForStopLoading()
        await gate.resume()
        await fulfillment(of: [finished], timeout: 2)
        let file = await gate.url
        try await waitForRemoval(XCTUnwrap(file))
    }
}
