import Darwin
import Foundation
import XCTest
import os
@testable import PlayerCatalog

private final class TokenCacheActivityProbe: Sendable {
    private let handler = OSAllocatedUnfairLock(initialState: Optional<@Sendable (Bool) -> Void>.none)
    let didFinish: @Sendable () -> Void

    init(didFinish: @escaping @Sendable () -> Void) {
        self.didFinish = didFinish
    }

    func begin(_ handler: @escaping @Sendable (Bool) -> Void) {
        self.handler.withLock { $0 = handler }
        DispatchQueue.global().async {
            handler(false)
            self.didFinish()
        }
    }

    func expire() async {
        let handler = handler.withLock { $0 }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                handler?(true)
                continuation.resume()
            }
        }
    }
}

private actor TokenManifestTransportProbe {
    enum Failure: Error { case offline }
    private(set) var calls = 0
    private(set) var urls: [URL] = []
    private var bytes: Data
    private var statusCode: Int
    private var offline: Bool
    private var held: Bool
    private var pending: [CheckedContinuation<Void, Never>] = []
    private var started: [CheckedContinuation<Void, Never>] = []

    init(bytes: Data, statusCode: Int = 200, offline: Bool = false, held: Bool = false) {
        self.bytes = bytes
        self.statusCode = statusCode
        self.offline = offline
        self.held = held
    }

    func fetch(_ url: URL) async throws -> (data: Data, statusCode: Int) {
        calls += 1
        urls.append(url)
        started.forEach { $0.resume() }
        started.removeAll()
        if held { await withCheckedContinuation { pending.append($0) } }
        if offline { throw Failure.offline }
        return (bytes, statusCode)
    }

    func waitUntilCalled() async {
        if calls == 0 { await withCheckedContinuation { started.append($0) } }
    }

    func release() {
        held = false
        pending.forEach { $0.resume() }
        pending.removeAll()
    }

    func replace(bytes: Data, statusCode: Int = 200, offline: Bool = false) {
        self.bytes = bytes
        self.statusCode = statusCode
        self.offline = offline
    }
}

@MainActor
final class PersistentCollectionTokenCacheTests: XCTestCase {
    private let fidenza = PersistentCollectionTokenCache.Resource(name: "fidenza", expectedCount: 2)
    private let manifest = Data(#"{"version":2,"count":2,"firstId":"100","name":["First",null],"hash":["0xabc",null],"aspectRatio":[[6,8],null],"contractParameters":[{"seed":"42"},null],"urlTemplate":{"value":"id","suffix":".png"},"excludedMediaIndices":[1]}"#.utf8)

    private func assertManifest(_ manifest: CompactTokenManifest?, file: StaticString = #filePath, line: UInt = #line) {
        guard let manifest else { return XCTFail("Missing manifest", file: file, line: line) }
        let media = manifest.media
        let ids = (0..<media.count).map { media.id(at: $0) }
        let suffixes = ids.enumerated().map { media.urlSuffix(at: $0.offset, id: $0.element) }
        XCTAssertEqual(ids, ["100", "101"], file: file, line: line)
        XCTAssertEqual(suffixes, ["100.png", "101.png"], file: file, line: line)
        XCTAssertEqual(manifest.names, ["First", nil], file: file, line: line)
        XCTAssertEqual(media.hashes, ["0xabc", nil], file: file, line: line)
        XCTAssertEqual(manifest.aspectRatios, [AspectRatio(width: 3, height: 4), nil], file: file, line: line)
        XCTAssertEqual(manifest.contractParameters, [["seed": "42"], nil], file: file, line: line)
        XCTAssertEqual(manifest.excludedMediaIndices, [1], file: file, line: line)
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CollectionTokensTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testPersistsOriginalBytesAndRecreatedCacheReadsForeverOffline() async throws {
        let root = try directory()
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let resource = PersistentCollectionTokenCache.Resource(name: "chromie_squiggle", expectedCount: 2)
        let loaded = try await cache.manifest(for: resource)
        assertManifest(loaded)
        let file = root.appendingPathComponent("chromie_squiggle.json")
        XCTAssertEqual(try Data(contentsOf: file), manifest)
        for url in [root, file] {
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }
        let urls = await probe.urls
        XCTAssertEqual(urls, [URL(string: "https://cdn.lil.org/player/collections/chromie_squiggle.json")!])
        let oldDate = Date(timeIntervalSince1970: 1)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)
        let offline = TokenManifestTransportProbe(bytes: Data(), offline: true)
        let recreated = PersistentCollectionTokenCache(rootURL: root, transport: { try await offline.fetch($0) })
        let reloaded = try await recreated.manifest(for: resource)
        let cached = try await recreated.cachedManifest(for: resource)
        assertManifest(reloaded)
        assertManifest(cached)
        let calls = await offline.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, oldDate)
    }

    func testConcurrentReadersCoalesceAndCanceledReaderDoesNotStopDownload() async throws {
        let root = try directory()
        let probe = TokenManifestTransportProbe(bytes: manifest, held: true)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let stopped = expectation(description: "Canceled reader stops before download finishes")
        let canceled = Task {
            do { _ = try await cache.manifest(for: fidenza); XCTFail("Canceled reader should stop") }
            catch is CancellationError { stopped.fulfill() }
            catch { XCTFail("Unexpected error: \(error)") }
        }
        await probe.waitUntilCalled()
        let readers = (0..<20).map { _ in Task { try await cache.manifest(for: fidenza) } }
        let whileDownloading = try await cache.cachedManifest(for: fidenza)
        XCTAssertNil(whileDownloading)
        canceled.cancel()
        await fulfillment(of: [stopped], timeout: 2)
        await probe.release()
        await canceled.value
        for reader in readers {
            let loaded = try await reader.value
            assertManifest(loaded)
        }
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["fidenza.json", "fidenza.lock"])
    }

    func testIndependentCachesShareFileLockAndOnlyDownloadOnce() async throws {
        let root = try directory()
        let probe = TokenManifestTransportProbe(bytes: manifest, held: true)
        let first = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let second = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let firstReader = Task { try await first.manifest(for: fidenza) }
        await probe.waitUntilCalled()
        let secondReader = Task { try await second.manifest(for: fidenza) }
        try await Task.sleep(for: .milliseconds(100))
        let beforeRelease = await probe.calls
        XCTAssertEqual(beforeRelease, 1)
        await probe.release()
        let firstManifest = try await firstReader.value
        let secondManifest = try await secondReader.value
        assertManifest(firstManifest)
        assertManifest(secondManifest)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testExpiredActivityReleasesSharedLockBeforeReturning() async throws {
        let root = try directory()
        let started = expectation(description: "Download started while protected")
        let finished = expectation(description: "Background activity finished")
        let activity = TokenCacheActivityProbe { finished.fulfill() }
        let cache = PersistentCollectionTokenCache(rootURL: root, activity: .init(perform: activity.begin)) { _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(60))
            return (Data(), 200)
        }
        let reader = Task { try await cache.manifest(for: fidenza) }
        await fulfillment(of: [started], timeout: 2)
        await activity.expire()
        await fulfillment(of: [finished], timeout: 2)
        do { _ = try await reader.value; XCTFail("Expired work should be cancelled") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("fidenza.json").path))

        let descriptor = open(root.appendingPathComponent("fidenza.lock").path, O_RDWR)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        let bytes = manifest
        let independent = PersistentCollectionTokenCache(rootURL: root) { _ in (bytes, 200) }
        let retried = try await independent.manifest(for: fidenza)
        assertManifest(retried)
    }

    func testDeniedActivityDoesNotAcquireLockOrDownload() async throws {
        let root = try directory()
        let denied = PersistentCollectionTokenCache.BackgroundActivity { handler in
            DispatchQueue.global().async { handler(true) }
        }
        let cache = PersistentCollectionTokenCache(rootURL: root, activity: denied) { _ in
            XCTFail("Denied background activity must not start a download")
            return (Data(), 200)
        }
        do { _ = try await cache.manifest(for: fidenza); XCTFail("Denied activity should fail") }
        catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testLastReaderCancellationEndsBackgroundActivity() async throws {
        let started = expectation(description: "Protected download started")
        let finished = expectation(description: "Cancelled background activity finished")
        let activity = TokenCacheActivityProbe { finished.fulfill() }
        let root = try directory()
        let cache = PersistentCollectionTokenCache(rootURL: root, activity: .init(perform: activity.begin)) { _ in
            started.fulfill()
            try await Task.sleep(for: .seconds(60))
            return (Data(), 200)
        }
        let reader = Task { try await cache.manifest(for: fidenza) }
        await fulfillment(of: [started], timeout: 2)
        reader.cancel()
        do { _ = try await reader.value; XCTFail("Cancelled reader should fail") }
        catch is CancellationError {}
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("fidenza.json").path))
    }

    func testSuccessfulActivityEndsAfterPublishingAndCacheHitsNeedNoActivity() async throws {
        let root = try directory()
        let finished = expectation(description: "Background activity finished")
        let activity = TokenCacheActivityProbe { finished.fulfill() }
        let bytes = manifest
        let cache = PersistentCollectionTokenCache(rootURL: root, activity: .init(perform: activity.begin)) { _ in (bytes, 200) }
        let loaded = try await cache.manifest(for: fidenza)
        await fulfillment(of: [finished], timeout: 2)
        assertManifest(loaded)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("fidenza.json")), manifest)
        let cached = try await cache.manifest(for: fidenza)
        assertManifest(cached)
    }

    func testCancelingFinalReaderReleasesLockWithoutPublishing() async throws {
        let root = try directory()
        let probe = TokenManifestTransportProbe(bytes: manifest, held: true)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let reader = Task { try await cache.manifest(for: fidenza) }
        await probe.waitUntilCalled()
        reader.cancel()
        do { _ = try await reader.value; XCTFail("Canceled reader should stop") }
        catch is CancellationError {}
        await probe.release()
        let offline = TokenManifestTransportProbe(bytes: manifest, offline: true)
        let independent = PersistentCollectionTokenCache(
            rootURL: root,
            transport: { try await offline.fetch($0) },
            lockTimeout: .seconds(2)
        )
        do { _ = try await independent.manifest(for: fidenza); XCTFail("Canceled download should not publish") }
        catch TokenManifestTransportProbe.Failure.offline {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("fidenza.json").path))
        let calls = await offline.calls
        XCTAssertEqual(calls, 1)
        await offline.replace(bytes: manifest)
        let retried = try await independent.manifest(for: fidenza)
        assertManifest(retried)
    }

    func testContendedLockTimesOutWithoutDownloadingAndCanRetry() async throws {
        let root = try directory()
        let lockURL = root.appendingPathComponent("fidenza.lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        let originalInode = try FileManager.default.attributesOfItem(atPath: lockURL.path)[.systemFileNumber] as? NSNumber
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(
            rootURL: root,
            transport: { try await probe.fetch($0) },
            lockTimeout: .milliseconds(25)
        )
        do { _ = try await cache.manifest(for: fidenza); XCTFail("Held lock should time out") }
        catch let failure as PersistentCollectionTokenCache.Failure { XCTAssertEqual(failure, .lockTimeout) }
        let blockedCalls = await probe.calls
        XCTAssertEqual(blockedCalls, 0)
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        let loaded = try await cache.manifest(for: fidenza)
        assertManifest(loaded)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        let finalInode = try FileManager.default.attributesOfItem(atPath: lockURL.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(originalInode, finalInode)
    }

    func testDiskOnlyMissDoesNotDownloadAndCorruptFileCanBeRepaired() async throws {
        let root = try directory()
        let probe = TokenManifestTransportProbe(bytes: manifest, offline: true)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let missing = try await cache.cachedManifest(for: fidenza)
        XCTAssertNil(missing)
        let initialCalls = await probe.calls
        XCTAssertEqual(initialCalls, 0)
        let file = root.appendingPathComponent("fidenza.json")
        try Data("broken".utf8).write(to: file)
        let corrupt = try await cache.cachedManifest(for: fidenza)
        XCTAssertNil(corrupt)
        do { _ = try await cache.manifest(for: fidenza); XCTFail("Offline miss should fail") }
        catch TokenManifestTransportProbe.Failure.offline {}
        await probe.replace(bytes: manifest)
        let repaired = try await cache.manifest(for: fidenza)
        assertManifest(repaired)
        XCTAssertEqual(try Data(contentsOf: file), manifest)
        let calls = await probe.calls
        XCTAssertEqual(calls, 2)
    }

    private func webWidget(hasMid: Bool = true) throws -> WidgetCollection {
        try JSONDecoder().decode(WidgetCollection.self, from: Data("""
        {"address":"collection","name":"Fidenza","internal_slug":"fidenza",
         "manifestTokenCount":2,"script":{"kind":"js"},"hasMid":\(hasMid)}
        """.utf8))
    }

    private func waitForReaders(_ count: Int, in cache: PersistentCollectionTokenCache) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await cache.pendingReaderCountForTesting == count { return }
            await Task.yield()
        }
        XCTFail("Expected \(count) pending manifest readers")
    }

    func testConcurrentWidgetRefreshesShareFailureAndCancelIndependently() async throws {
        for widget in [try webWidget(), try downloadableWidget()] {
            let root = try directory()
            let probe = TokenManifestTransportProbe(bytes: Data(), statusCode: 503, held: true)
            let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
            let first = Task { try await widget.randomStaticImageReference(cache: cache) }
            await probe.waitUntilCalled()
            let others = (0..<2).map { _ in Task { try await widget.randomStaticImageReference(cache: cache) } }
            await waitForReaders(3, in: cache)
            first.cancel()
            await waitForReaders(2, in: cache)
            await probe.release()
            do {
                _ = try await first.value
                XCTFail("The cancelled widget should stop waiting")
            } catch is CancellationError {}
            for reader in others {
                do {
                    _ = try await reader.value
                    XCTFail("Expected the shared HTTP failure")
                } catch PersistentCollectionTokenCache.Failure.httpStatus(503) {}
            }
            let calls = await probe.calls
            XCTAssertEqual(calls, 1)
        }
    }

    func testWidgetCannotJoinALessStrictManifestRead() async throws {
        let widget = try webWidget()
        let root = try directory()
        let missing = Data(#"{"version":2,"count":2,"firstId":"100"}"#.utf8)
        let probe = TokenManifestTransportProbe(bytes: missing, held: true)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let ordinary = Task { try await cache.manifest(for: fidenza) }
        await probe.waitUntilCalled()
        let preview = Task { try await widget.randomStaticImageReference(cache: cache) }
        await waitForReaders(2, in: cache)
        await probe.release()
        let genericManifest = try await ordinary.value
        XCTAssertNil(genericManifest.media.hashes)
        do {
            _ = try await preview.value
            XCTFail("Widget validation must still reject the hashless response")
        } catch PersistentCollectionTokenCache.Failure.invalidManifest {}
        let calls = await probe.calls
        XCTAssertEqual(calls, 2)
    }

    func testAppAndWidgetRejectInvalidNativeIDsAndReuseTheRepairedManifest() async throws {
        let data = Data("""
        {"address":"\(CatalogScript.NativeRenderer.ponchoDrifella.collectionId)","internal_slug":"poncho_drifella",
         "name":"Poncho","chain":"solana","chainId":0,"artists":[],"manifestTokenCount":2,"hasUniformAspectRatio":false,
         "script":{"kind":"native.poncho-drifella"},"urlPrefix":"https://cdn.lil.org/cards/","hasMid":false}
        """.utf8)
        let item = try JSONDecoder().decode(CatalogCollection.self, from: data)
        let resource = try XCTUnwrap(PersistentCollectionTokenCache.Resource(collection: item))
        let widget = try JSONDecoder().decode(WidgetCollection.self, from: data)
        let root = try directory()
        let file = root.appendingPathComponent("poncho_drifella.json")
        try Data(#"{"version":2,"count":2,"ids":["card-1","2"],"urlSuffix":["1.png","2.png"]}"#.utf8).write(to: file)
        let repaired = Data(#"{"version":2,"count":2,"firstId":"1","urlTemplate":{"value":"id","suffix":".png"}}"#.utf8)
        let probe = TokenManifestTransportProbe(bytes: repaired)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let invalid = try await cache.cachedManifest(for: resource)
        XCTAssertNil(invalid)
        let preview = try await widget.randomStaticImageReference(cache: cache)
        XCTAssertNotNil(preview)
        XCTAssertEqual(try Data(contentsOf: file), repaired)
        let valid = try await cache.cachedManifest(for: resource)
        XCTAssertEqual(valid?.media.id(at: 1), "2")
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testWidgetRepairsMissingWebHashesAndReusesTheManifestOffline() async throws {
        let widget = try webWidget()
        let root = try directory()
        let file = root.appendingPathComponent("fidenza.json")
        try Data(#"{"version":2,"count":2,"firstId":"100"}"#.utf8).write(to: file)
        let repaired = Data(#"{"version":2,"count":2,"firstId":"100","hash":[null,"0xabc"]}"#.utf8)
        let probe = TokenManifestTransportProbe(bytes: repaired)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let reference = try await widget.randomStaticImageReference(cache: cache)
        XCTAssertEqual(reference?.tokenId, "101")
        XCTAssertEqual(reference?.url.lastPathComponent, "1.webp")
        XCTAssertEqual(try Data(contentsOf: file), repaired)

        await probe.replace(bytes: Data(), offline: true)
        let reopened = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let reused = try await widget.randomStaticImageReference(cache: reopened)
        XCTAssertEqual(reused, reference)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testWidgetRejectsAnUnplayableReplacementWithoutOverwritingTheCache() async throws {
        let widget = try webWidget()
        let root = try directory()
        let file = root.appendingPathComponent("fidenza.json")
        let original = Data(#"{"version":2,"count":2,"firstId":"100","hash":["",null]}"#.utf8)
        try original.write(to: file)
        let replacement = Data(#"{"version":2,"count":2,"firstId":"200","hash":[null,"   "]}"#.utf8)
        let probe = TokenManifestTransportProbe(bytes: replacement)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        do {
            _ = try await widget.randomStaticImageReference(cache: cache)
            XCTFail("An all-blank hash column cannot repair the manifest")
        } catch PersistentCollectionTokenCache.Failure.invalidManifest {}
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testWidgetRetriesAFirstDownloadWithoutHashesOnNextRefresh() async throws {
        let widget = try webWidget()
        let root = try directory()
        let probe = TokenManifestTransportProbe(bytes: Data(#"{"version":2,"count":2,"firstId":"100"}"#.utf8))
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        do {
            _ = try await widget.randomStaticImageReference(cache: cache)
            XCTFail("A missing hash column cannot be cached for web playback")
        } catch PersistentCollectionTokenCache.Failure.invalidManifest {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("fidenza.json").path))
        await probe.replace(bytes: Data(#"{"version":2,"count":2,"firstId":"100","hash":["valid",null]}"#.utf8))
        let preview = try await widget.randomStaticImageReference(cache: cache)
        XCTAssertEqual(preview?.tokenId, "100")
        let calls = await probe.calls
        XCTAssertEqual(calls, 2)
    }

    func testWidgetDoesNotRedownloadPlayableArtworkWithoutAPreview() async throws {
        let widget = try webWidget(hasMid: false)
        let root = try directory()
        let file = root.appendingPathComponent("fidenza.json")
        let playable = Data(#"{"version":2,"count":2,"firstId":"100","hash":[null,"0xabc"]}"#.utf8)
        try playable.write(to: file)
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let reference = try await widget.randomStaticImageReference(cache: cache)
        XCTAssertNil(reference)
        let calls = await probe.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(try Data(contentsOf: file), playable)
    }

    private func downloadableWidget(hasMid: Bool = true, urlPrefix: String = "") throws -> WidgetCollection {
        try JSONDecoder().decode(WidgetCollection.self, from: Data("""
        {"address":"collection","name":"Quantizer","internal_slug":"quantizer",
         "manifestTokenCount":2,"urlPrefix":"\(urlPrefix)","standardThumbsPathsAvailable":true,"hasMid":\(hasMid)}
        """.utf8))
    }

    func testDownloadableWidgetRepairsInvalidOriginalsAndReusesTheResultOffline() async throws {
        let widget = try downloadableWidget(urlPrefix: "https://cdn.lil.org/player/quantizer/")
        let root = try directory()
        let file = root.appendingPathComponent("quantizer.json")
        let original = Data("""
        {"version":2,"count":2,"firstId":"0","excludedMediaIndices":[0],
         "urlSuffix":["0.png","1.txt"]}
        """.utf8)
        try original.write(to: file)
        let repaired = Data("""
        {"version":2,"count":2,"firstId":"0","excludedMediaIndices":[0],"urlTemplate":{"value":"index0","suffix":".gif"}}
        """.utf8)
        let probe = TokenManifestTransportProbe(bytes: repaired)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let preview = try await widget.randomStaticImageReference(cache: cache)
        XCTAssertEqual(preview?.tokenId, "1")
        XCTAssertEqual(preview?.url.lastPathComponent, "1.webp")
        XCTAssertEqual(try Data(contentsOf: file), repaired)

        await probe.replace(bytes: Data(), offline: true)
        let reopened = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let reused = try await widget.randomStaticImageReference(cache: reopened)
        XCTAssertEqual(reused, preview)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testDownloadableWidgetRejectsDisallowedOriginalsBeforeCaching() async throws {
        let widget = try downloadableWidget()
        let root = try directory()
        let invalid = Data("""
        {"version":2,"count":2,"firstId":"0","urlSuffix":["https://example.com/0.png",null]}
        """.utf8)
        let probe = TokenManifestTransportProbe(bytes: invalid)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        do {
            _ = try await widget.randomStaticImageReference(cache: cache)
            XCTFail("A disallowed original cannot make a manifest playable")
        } catch PersistentCollectionTokenCache.Failure.invalidManifest {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("quantizer.json").path))
    }

    func testDownloadableWidgetKeepsPlayableVideoWithoutAStaticPreview() async throws {
        let widget = try downloadableWidget(hasMid: false)
        let root = try directory()
        let file = root.appendingPathComponent("quantizer.json")
        let video = Data(#"{"version":2,"count":2,"firstId":"0","urlSuffix":[null,"https://cdn.lil.org/1.mp4"]}"#.utf8)
        try video.write(to: file)
        let probe = TokenManifestTransportProbe(bytes: Data(), offline: true)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let preview = try await widget.randomStaticImageReference(cache: cache)
        XCTAssertNil(preview)
        let calls = await probe.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(try Data(contentsOf: file), video)
    }

    func testConcurrentRepairsReplaceUnplayableManifestOnce() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("fidenza.json")
        try Data(#"{"version":2,"count":2,"firstId":"100"}"#.utf8).write(to: file)
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let transport: PersistentCollectionTokenCache.Transport = { url in
            try await Task.sleep(for: .milliseconds(100))
            return try await probe.fetch(url)
        }
        let first = PersistentCollectionTokenCache(rootURL: root, transport: transport)
        let second = PersistentCollectionTokenCache(rootURL: root, transport: transport)
        let resource = fidenza
        async let firstRepair = first.repairManifest(for: resource) {
            CollectionTokens(manifest: $0).downloadableItems.first?.urlSuffix != nil
        }
        async let secondRepair = second.repairManifest(for: resource) {
            CollectionTokens(manifest: $0).downloadableItems.first?.urlSuffix != nil
        }
        let repaired = try await [firstRepair, secondRepair]
        for result in repaired { assertManifest(result) }
        XCTAssertEqual(try Data(contentsOf: file), manifest)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testUnplayableReplacementLeavesExistingBytesIntact() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("fidenza.json")
        let original = Data(#"{"version":2,"count":2,"firstId":"100","urlSuffix":[null,"101.png"]}"#.utf8)
        try original.write(to: file)
        let probe = TokenManifestTransportProbe(bytes: Data(#"{"version":2,"count":2,"firstId":"100"}"#.utf8))
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        do {
            _ = try await cache.repairManifest(for: fidenza) {
                CollectionTokens(manifest: $0).downloadableItems.first?.urlSuffix != nil
            }
            XCTFail("Unplayable replacement should fail")
        } catch let failure as PersistentCollectionTokenCache.Failure {
            XCTAssertEqual(failure, .invalidManifest)
        }
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testWrongRowCountIsACacheMissAndGetsRepaired() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("fidenza.json")
        try Data(#"{"version":2,"count":1,"firstId":"100"}"#.utf8).write(to: file)
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })

        let cached = try await cache.cachedManifest(for: fidenza)
        XCTAssertNil(cached)
        let repaired = try await cache.manifest(for: fidenza)
        assertManifest(repaired)
        XCTAssertEqual(try Data(contentsOf: file), manifest)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testCorruptMetadataInvalidatesOtherwiseUsableMediaOnDisk() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("fidenza.json")
        let corrupt = Data(#"{"version":2,"count":2,"ids":["a","b"],"urlSuffix":["a.png","b.png"],"aspectRatio":[null,[3,0]]}"#.utf8)
        try corrupt.write(to: file)
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        let cached = try await cache.cachedManifest(for: fidenza)
        XCTAssertNil(cached)
        XCTAssertEqual(try Data(contentsOf: file), corrupt)

        let repaired = try await cache.manifest(for: fidenza)
        assertManifest(repaired)
        XCTAssertEqual(try Data(contentsOf: file), manifest)
    }

    func testHTTPAndSchemaFailuresAreNeverPublishedAndRemainRetryable() async throws {
        let invalid: [String] = [
            "not JSON",
            #"{"version":2,"count":3,"firstId":"0"}"#,
            #"{"version":1,"count":2,"firstId":"0"}"#,
            #"{"version":2,"count":2,"ids":["0"]}"#,
            #"{"version":2,"count":2,"firstId":"0","name":null}"#,
            #"{"version":2,"count":2,"firstId":"0","name":[null]}"#,
            #"{"version":2,"count":2,"firstId":"0","name":[4,null]}"#,
            #"{"version":2,"count":2,"firstId":"0","hash":[false,null]}"#,
            #"{"version":2,"count":2,"firstId":"0","urlSuffix":[4,null]}"#,
            #"{"version":2,"count":2,"firstId":"0","aspectRatio":[[3,0],null]}"#,
            #"{"version":2,"count":2,"firstId":"0","aspectRatio":[[3,4,5],null]}"#,
            #"{"version":2,"count":2,"firstId":"0","contractParameters":[{"seed":42},null]}"#,
            #"{"version":2,"count":2,"firstId":"0","excludedMediaIndices":[2]}"#
        ]
        let failures = invalid.map { (Data($0.utf8), 200, PersistentCollectionTokenCache.Failure.invalidManifest) }
            + [(manifest, 503, .httpStatus(503))]
        for (bytes, status, expected) in failures {
            let root = try directory()
            let probe = TokenManifestTransportProbe(bytes: bytes, statusCode: status)
            let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
            do { _ = try await cache.manifest(for: fidenza); XCTFail("Invalid payload should fail") }
            catch let failure as PersistentCollectionTokenCache.Failure { XCTAssertEqual(failure, expected) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("fidenza.json").path))
            await probe.replace(bytes: manifest)
            let repaired = try await cache.manifest(for: fidenza)
            assertManifest(repaired)
            let calls = await probe.calls
            XCTAssertEqual(calls, 2)
        }
    }

    func testUnsafeResourceNamesNeverAccessTransport() async throws {
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(rootURL: try directory(), transport: { try await probe.fetch($0) })
        for name in ["", ".", "..", "../fidenza", "a/b", "a\\b", "fidenza.json", "fidenza?x=1"] {
            let resource = PersistentCollectionTokenCache.Resource(name: name, expectedCount: 2)
            do { _ = try await cache.manifest(for: resource); XCTFail("Unsafe resource name should fail") }
            catch let failure as PersistentCollectionTokenCache.Failure { XCTAssertEqual(failure, .invalidResourceName) }
            do { _ = try await cache.cachedManifest(for: resource); XCTFail("Unsafe cached resource name should fail") }
            catch let failure as PersistentCollectionTokenCache.Failure { XCTAssertEqual(failure, .invalidResourceName) }
        }
        let calls = await probe.calls
        XCTAssertEqual(calls, 0)
    }

    func testUnsafeCacheEntryIsNotReadOrOverwritten() async throws {
        let root = try directory()
        let target = root.appendingPathComponent("original")
        try manifest.write(to: target)
        let file = root.appendingPathComponent("fidenza.json")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        do { _ = try await cache.manifest(for: fidenza); XCTFail("Symlink should fail") }
        catch let failure as PersistentCollectionTokenCache.Failure { XCTAssertEqual(failure, .unsafeCacheFile) }
        XCTAssertEqual(try Data(contentsOf: target), manifest)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink, true)
        let calls = await probe.calls
        XCTAssertEqual(calls, 0)
    }

    func testUnusableStorageFailsAndCanRetryAfterRepair() async throws {
        let root = try directory().appendingPathComponent("storage")
        try Data("not a directory".utf8).write(to: root)
        let probe = TokenManifestTransportProbe(bytes: manifest)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { try await probe.fetch($0) })
        do { _ = try await cache.manifest(for: fidenza); XCTFail("Unusable storage should fail") }
        catch {}
        let blockedCalls = await probe.calls
        XCTAssertEqual(blockedCalls, 0)
        try FileManager.default.removeItem(at: root)
        let repaired = try await cache.manifest(for: fidenza)
        assertManifest(repaired)
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testOnlyOwnedStagingFilesAreRemovedBeforeRetry() async throws {
        let root = try directory()
        let stale = root.appendingPathComponent(".fidenza.abandoned.partial")
        let unrelated = root.appendingPathComponent(".other.abandoned.partial")
        let overlappingName = root.appendingPathComponent(".fidenza-other.active.partial")
        try Data("partial".utf8).write(to: stale)
        try Data("keep".utf8).write(to: unrelated)
        try Data("active".utf8).write(to: overlappingName)
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { [manifest] _ in (manifest, 200) })
        _ = try await cache.manifest(for: fidenza)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: overlappingName), Data("active".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), [".fidenza-other.active.partial", ".other.abandoned.partial", "fidenza.json", "fidenza.lock"])
    }

    func testPersistenceFailureDoesNotReturnUncachedNetworkBytes() async throws {
        let root = try directory()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        let cache = PersistentCollectionTokenCache(rootURL: root, transport: { [manifest] _ in
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
            return (manifest, 200)
        })
        do { _ = try await cache.manifest(for: fidenza); XCTFail("Persistence failure should fail the request") }
        catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("fidenza.json").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let repaired = PersistentCollectionTokenCache(rootURL: root, transport: { [manifest] _ in (manifest, 200) })
        let loaded = try await repaired.manifest(for: fidenza)
        assertManifest(loaded)
    }
}
