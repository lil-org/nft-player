import Observation
@_spi(Testing) import PlayerMediaCache
import PlayerMedia
import UIKit
import WebKit
import XCTest
@testable import nft_player_vision

private extension PlayerMediaPage {
    init(html: String, version: PlayerMediaFileVersion, viewportSize: CGSize?, nextImageURL: URL? = nil) {
        self.init(version: version, document: .init(html: html, viewportSize: viewportSize))
        self.nextImageURL = nextImageURL
    }
}

nonisolated final class PlayerMediaLoaderTests: XCTestCase {}

@MainActor
extension PlayerMediaLoaderTests {
    private typealias Descriptor = PlayerMediaLoader.Descriptor
    private typealias ImageEntry = DownloadableMediaImageEntry

    private actor ImageDownloader: DownloadableMediaDownloading {
        let data: Data
        private(set) var requests = 0

        init(_ data: Data) { self.data = data }

        func download(_ request: DownloadableMediaDownloadRequest) async -> DownloadableMediaDownloadResult {
            requests += 1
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

    private func descriptor(_ media: PlayerMediaDescriptor.Media) -> Descriptor {
        Descriptor(collectionId: "sample", tokenId: media.url.lastPathComponent, tokenIndex: 0, media: media)
    }

    private func fileVersion(_ media: PlayerMediaDescriptor.Media) -> PlayerMediaFileVersion {
        .init(descriptor: descriptor(media), revision: .init(url: media.url, generation: nil))
    }

    @MainActor
    private final class Source {
        var cachedImage: ImageEntry?
        var latePreview: ImageEntry?
        var files = [Descriptor: URL]()
        var generation: UInt64 = 0
        var onKnownFile: (() -> Void)?
        var existingFile: ((Descriptor) async -> URL?)?
        weak var leasedFile: PlayerMediaFileLease?
        var leasedDescriptors = [Descriptor]()
        var image: (Descriptor, DownloadableMediaImageDecodeVariant) async -> ImageEntry? = { _, _ in nil }
        var file: (Descriptor) async -> URL? = { _ in nil }
        var render: (Descriptor, URL) async -> PlayerMediaHTML.Document? = { _, _ in nil }

        var discarded = [PlayerMediaFileVersion]()

        func imageURL(for item: Descriptor) -> URL {
            PlayerMediaFileVersion(
                fileURL: item.url, descriptor: item, fileSize: nil, contentModificationDate: nil, generation: generation
            ).imageURL
        }

        func makeLoader(fileGeneration: (@MainActor (URL) -> UInt64?)? = nil) -> PlayerMediaLoader {
            var media = PlayerMediaSources(cache: .shared)
            media.knownFile = {
                self.onKnownFile?()
                return self.files[$0]
            }
            media.fileGeneration = fileGeneration ?? { _ in self.generation }
            media.canReadVideo = { _ in true }
            media.existingFile = { item in
                if let check = self.existingFile { return await check(item) }
                return self.files[item]
            }
            media.fileLease = { descriptor in
                let lease = PlayerMediaFileLease {}
                self.leasedFile = lease
                self.leasedDescriptors.append(descriptor)
                return lease
            }
            media.file = { await self.file($0) }
            media.document = { file, _ in await self.render(file.descriptor, file.fileURL) }
            media.discardFile = { self.discarded.append($0) }
            return PlayerMediaLoader(dependencies: .init(
                cachedImage: { _ in self.cachedImage },
                image: { descriptor, variant, onPreview in
                    if let preview = self.latePreview { onPreview?(preview) }
                    return await self.image(descriptor, variant)
                },
                media: media
            ))
        }
    }

    private func nextChange(_ loader: PlayerMediaLoader, for descriptor: Descriptor) -> XCTestExpectation {
        let changed = expectation(description: "Media content changes")
        withObservationTracking {
            _ = loader.content(for: descriptor)
        } onChange: {
            changed.fulfill()
        }
        return changed
    }

    private func publish(
        _ change: DownloadableMediaCacheFileAvailabilityChange,
        for descriptor: Descriptor,
        to loader: PlayerMediaLoader
    ) async {
        let center = NotificationCenter()
        let layout = DownloadableMediaCacheLayout.live
        let publisher = DownloadableMediaAvailabilityPublisher(layout: layout, notificationCenter: center)
        let notifications = center.notifications(named: .downloadableMediaCacheFileAvailabilityDidChange)
        let received = expectation(description: "File availability processed")
        let observer = Task {
            for await notification in notifications {
                loader.handleFileAvailabilityChange(notification, cache: .shared)
                received.fulfill()
                return
            }
        }
        defer { observer.cancel() }
        publisher.post(change, scope: .file(layout.location(for: descriptor).mediaURL))
        await fulfillment(of: [received], timeout: 2)
    }

    func testCorruptStaticImageRemovalDoesNotRestartDownload() async throws {
        try await verifyCorruptImageRecovery(ownsWindow: true)
    }

    func testCorruptPreviewRemovalDoesNotRestartDownload() async throws {
        try await verifyCorruptImageRecovery(ownsWindow: false)
    }

    private func verifyCorruptImageRecovery(ownsWindow: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: root.appendingPathComponent("cache"), stagingRoot: root.appendingPathComponent("staging")
        )
        let item = descriptor(.staticImage(url: URL(string: "https://example.invalid/art.png")!, fileExtension: "png"))
        let downloader = ImageDownloader(Data("undecodable".utf8))
        let center = NotificationCenter()
        let cache = DownloadableMediaCache(layout: layout, downloader: downloader, notificationCenter: center)
        let loader = PlayerMediaLoader(dependencies: .live(cache: cache))
        let observer = Task.immediate { await loader.observeFileAvailability(in: cache) }
        defer {
            observer.cancel()
            loader.reset()
            cache.cancelAllDownloads()
            try? FileManager.default.removeItem(at: root)
        }
        let removed = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: center
        )
        removed.handler = { $0.object as? DownloadableMediaCacheFileAvailabilityChange == .becameUnavailable }
        if ownsWindow {
            cache.prepareWindow(.init(
                currentDescriptor: item, descriptors: [item], decodedDescriptors: [item], adjacentDescriptor: nil
            ), ownerId: UUID())
        }
        loader.load(.init(item), ownsWindow: ownsWindow)
        await fulfillment(of: [removed], timeout: 5)
        let repeated = XCTNSNotificationExpectation(
            name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: center
        )
        repeated.isInverted = true
        await fulfillment(of: [repeated], timeout: 0.25)
        let requests = await downloader.requests
        XCTAssertEqual(requests, 1)
    }

    func testSelectedPageShowsCachedPreviewDuringOneUpgradeAndNeverDowngrades() async {
        let item = descriptor(.staticImage(url: URL(fileURLWithPath: "/art.png"), fileExtension: "png"))
        let preview = ImageEntry(image: UIImage(), variant: .playbackPreview)
        let full = ImageEntry(image: UIImage(), variant: .full)
        let source = Source()
        source.cachedImage = preview
        var requests = [DownloadableMediaImageDecodeVariant]()
        source.image = { _, variant in
            requests.append(variant)
            return full
        }
        let loader = source.makeLoader()
        loader.load(.init(item), ownsWindow: false)
        source.cachedImage = nil
        loader.load(.init(item))
        loader.load(.init(item))
        guard case let .image(first) = loader.content(for: item) else { return XCTFail("Expected preview") }
        XCTAssertTrue(first.image === preview.image)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        source.cachedImage = preview
        loader.load(.init(item), ownsWindow: false)
        loader.load(.init(item))
        guard case let .image(last) = loader.content(for: item) else { return XCTFail("Expected full image") }
        XCTAssertTrue(last.image === full.image)
        XCTAssertEqual(requests, [.full])
    }

    func testFailedUpgradeKeepsLatePreviewAndAcceptsLaterFullImage() async {
        let item = descriptor(.staticImage(url: URL(fileURLWithPath: "/art.png"), fileExtension: "png"))
        let preview = ImageEntry(image: UIImage(), variant: .playbackPreview)
        let source = Source()
        source.latePreview = preview
        let attempted = expectation(description: "Upgrade failed")
        source.image = { _, variant in
            XCTAssertEqual(variant, .full)
            attempted.fulfill()
            return nil
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [attempted], timeout: 2)
        guard case let .image(retained) = loader.content(for: item) else { return XCTFail("Lost preview") }
        XCTAssertTrue(retained.image === preview.image)

        let full = ImageEntry(image: UIImage(), variant: .full)
        source.cachedImage = full
        loader.load(.init(item))
        guard case let .image(recovered) = loader.content(for: item) else { return XCTFail("Expected full image") }
        XCTAssertTrue(recovered.image === full.image)
    }

    func testPromotionCancelsAdjacentPreviewAndRejectsLateResult() async throws {
        let item = descriptor(.staticImage(url: URL(fileURLWithPath: "/art.png"), fileExtension: "png"))
        let started = expectation(description: "Preview started")
        let completed = expectation(description: "Cancelled preview returned")
        var pending: CheckedContinuation<ImageEntry?, Never>?
        let source = Source()
        let full = ImageEntry(image: UIImage(), variant: .full)
        var requests = [DownloadableMediaImageDecodeVariant]()
        source.image = { _, variant in
            requests.append(variant)
            guard variant == .playbackPreview else { return full }
            let result: ImageEntry? = await withCheckedContinuation {
                pending = $0
                started.fulfill()
            }
            XCTAssertTrue(Task.isCancelled)
            completed.fulfill()
            return result
        }
        let loader = source.makeLoader()
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [started], timeout: 2)
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        try XCTUnwrap(pending).resume(returning: ImageEntry(image: UIImage(), variant: .playbackPreview))
        await fulfillment(of: [completed], timeout: 2)
        guard case let .image(entry) = loader.content(for: item) else { return XCTFail("Expected full image") }
        XCTAssertTrue(entry.image === full.image)
        XCTAssertEqual(requests, [.playbackPreview, .full])
    }

    func testLeavingSelectedPageCancelsUpgradeAndKeepsPreview() async throws {
        let item = descriptor(.staticImage(url: URL(fileURLWithPath: "/art.png"), fileExtension: "png"))
        let source = Source()
        let preview = ImageEntry(image: UIImage(), variant: .playbackPreview)
        source.cachedImage = preview
        let started = expectation(description: "Upgrade started")
        let completed = expectation(description: "Cancelled upgrade returned")
        var pending: CheckedContinuation<ImageEntry?, Never>?
        source.image = { _, variant in
            XCTAssertEqual(variant, .full)
            defer {
                XCTAssertTrue(Task.isCancelled)
                completed.fulfill()
            }
            return await withCheckedContinuation {
                pending = $0
                started.fulfill()
            }
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [started], timeout: 2)
        source.cachedImage = nil
        loader.load(.init(item), ownsWindow: false)
        try XCTUnwrap(pending).resume(returning: ImageEntry(image: UIImage(), variant: .full))
        await fulfillment(of: [completed], timeout: 2)
        guard case let .image(entry) = loader.content(for: item) else { return XCTFail("Lost preview") }
        XCTAssertTrue(entry.image === preview.image)
    }

    func testResetRejectsLateImageEvenWhenSameDescriptorIsReused() async throws {
        let item = descriptor(.staticImage(url: URL(fileURLWithPath: "/art.png"), fileExtension: "png"))
        let started = expectation(description: "Image request started")
        let completed = expectation(description: "Cancelled request returned")
        var pending: CheckedContinuation<ImageEntry?, Never>?
        let source = Source()
        source.image = { _, _ in
            defer { completed.fulfill() }
            return await withCheckedContinuation {
                pending = $0
                started.fulfill()
            }
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [started], timeout: 2)
        loader.reset()
        let replacement = UIImage()
        source.cachedImage = ImageEntry(image: replacement, variant: .full)
        loader.load(.init(item))
        try XCTUnwrap(pending).resume(returning: ImageEntry(image: UIImage(), variant: .full))
        await fulfillment(of: [completed], timeout: 2)
        guard case let .image(image) = loader.content(for: item) else { return XCTFail("Expected image") }
        XCTAssertTrue(image.image === replacement)
    }

    func testCacheArrivalSupersedesFileRequestAndLateFailure() async throws {
        let item = descriptor(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let started = expectation(description: "File request started")
        let completed = expectation(description: "Cancelled request returned")
        var pending: CheckedContinuation<URL?, Never>?
        let source = Source()
        source.file = { _ in
            defer { completed.fulfill() }
            return await withCheckedContinuation {
                pending = $0
                started.fulfill()
            }
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [started], timeout: 2)
        source.files[item] = item.url
        await publish(.becameAvailable, for: item, to: loader)
        try XCTUnwrap(pending).resume(returning: nil)
        await fulfillment(of: [completed], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: item.url.absoluteString))
    }

    func testAvailabilityOnInactivePageKeepsPreviewQuality() async {
        let item = descriptor(.staticImage(url: URL(fileURLWithPath: "/art.png"), fileExtension: "png"))
        let source = Source()
        source.cachedImage = ImageEntry(image: UIImage(), variant: .playbackPreview)
        let loader = source.makeLoader()
        loader.load(.init(item), ownsWindow: false)
        source.cachedImage = ImageEntry(image: UIImage(), variant: .full)
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .image(entry) = loader.content(for: item) else { return XCTFail("Lost preview") }
        XCTAssertEqual(entry.variant, .playbackPreview)
    }

    func testLateNeighborDoesNotReplaceTheCurrentPage() async throws {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/a.svg"), fileExtension: "svg"))
        let next = descriptor(.staticImage(url: URL(fileURLWithPath: "/b.png"), fileExtension: "png"))
        let other = descriptor(.staticImage(url: URL(fileURLWithPath: "/c.png"), fileExtension: "png"))
        let source = Source()
        source.files[item] = item.url
        let loader = source.makeLoader()
        loader.load(.init(item, adjacent: next))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected SVG") }
        XCTAssertNil(first.preload)

        source.files[next] = next.url
        await publish(.becameAvailable, for: other, to: loader)
        guard case let .web(unchanged) = loader.content(for: item) else { return XCTFail("Lost SVG") }
        XCTAssertNil(unchanged.preload)
        let arrived = nextChange(loader, for: item)
        await publish(.becameAvailable, for: next, to: loader)
        await fulfillment(of: [arrived], timeout: 2)
        guard case let .web(updated) = loader.content(for: item) else { return XCTFail("Expected preload") }
        XCTAssertEqual(updated.preload, .init(current: source.imageURL(for: item), next: source.imageURL(for: next)))
        XCTAssertEqual(updated.id, first.id)
        XCTAssertEqual(updated.html, first.html)

        await publish(.becameAvailable, for: next, to: loader)
        source.files[next] = nil
        await publish(.becameUnavailable, for: next, to: loader)
        guard case let .web(removed) = loader.content(for: item) else { return XCTFail("Lost SVG") }
        XCTAssertNil(removed.preload)
        XCTAssertEqual(removed.id, first.id)
        XCTAssertEqual(removed.html, first.html)
        XCTAssertEqual(loader.fileAvailabilityGeneration, 0)

        source.files[other] = other.url
        loader.load(.init(item, adjacent: other))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(reversed) = loader.content(for: item) else { return XCTFail("Lost SVG") }
        XCTAssertEqual(reversed.preload?.next, source.imageURL(for: other))
        XCTAssertEqual(reversed.id, first.id)
        XCTAssertEqual(reversed.html, first.html)
        await loader.webPageDidFail(first.id)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Ignored current page failure") }
    }

    func testVisibleImageSurvivesAnotherWindowEvictingItsNeighborsUntilReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: root.appendingPathComponent("cache"), stagingRoot: root.appendingPathComponent("staging")
        )
        let center = NotificationCenter()
        let cache = DownloadableMediaCache(layout: layout, downloader: DownloadableMediaDownloader(), notificationCenter: center)
        defer { cache.cancelAllDownloads() }
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        func seed(_ index: Int) async throws -> Descriptor {
            let item = Descriptor(
                collectionId: "lease", tokenId: String(index), tokenIndex: index,
                media: .animatedImage(url: root.appendingPathComponent("\(index).gif"), fileExtension: "gif")
            )
            let location = layout.location(for: item)
            try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
            try gif.write(to: location.mediaURL)
            let existing = await cache.existingFileURL(for: item)
            XCTAssertEqual(existing, location.mediaURL)
            return item
        }
        func eviction(of item: Descriptor) -> XCTestExpectation {
            let removed = XCTNSNotificationExpectation(
                name: .downloadableMediaCacheFileAvailabilityDidChange, object: nil, notificationCenter: center
            )
            removed.handler = { notification in
                notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameUnavailable &&
                    cache.fileAvailabilityChange(notification, affects: item)
            }
            return removed
        }
        let current = try await seed(0)
        let neighbor = try await seed(1)
        let distant = try await seed(50)
        let loader = PlayerMediaLoader(dependencies: .live(cache: cache))
        loader.load(.init(current, adjacent: neighbor))
        let rendered = nextChange(loader, for: current)
        let evicted = eviction(of: neighbor)
        cache.prepareWindow(.init(
            currentDescriptor: distant, descriptors: [distant], decodedDescriptors: [], adjacentDescriptor: nil
        ), ownerId: UUID())
        await fulfillment(of: [rendered, evicted], timeout: 5)
        guard case .web = loader.content(for: current) else { return XCTFail("Lost the active image") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.location(for: current).mediaURL.path))

        let released = eviction(of: current)
        loader.reset()
        await fulfillment(of: [released], timeout: 5)
        XCTAssertNil(cache.knownLocalFileURL(for: current))
    }

    func testEvictionBeforeImageMetadataReturnsNeverPublishesTheMissingFile() async throws {
        let item = descriptor(.animatedImage(url: URL(string: "https://example.invalid/art.gif")!, fileExtension: "gif"))
        let source = Source()
        let staleFile = URL(fileURLWithPath: "/removed.gif")
        source.files[item] = staleFile
        var requests = 0
        source.file = { _ in
            requests += 1
            return requests == 1 ? staleFile : nil
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        XCTAssertNotNil(source.leasedFile)
        source.files[item] = nil
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)

        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected a remote fallback") }
        XCTAssertNil(source.leasedFile)
        await publish(.becameUnavailable, for: item, to: loader)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(source.leasedDescriptors, [item])
    }

    func testEvictionWhilePreparingFallbackReplacementReleasesLease() async {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/art.gif"), fileExtension: "gif"))
        let source = Source()
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected fallback") }
        XCTAssertNil(source.leasedFile)

        source.files[item] = item.url
        loader.handleFileAvailabilityChange(Notification(
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: DownloadableMediaCacheFileAvailabilityChange.becameAvailable
        ), cache: .shared)
        XCTAssertNotNil(source.leasedFile)
        source.files[item] = nil
        loader.handleFileAvailabilityChange(Notification(
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: DownloadableMediaCacheFileAvailabilityChange.becameUnavailable
        ), cache: .shared)
        XCTAssertNil(source.leasedFile)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Lost fallback") }
    }

    func testEvictionWhileDownloadingFallbackReplacementKeepsRequestAndLease() async throws {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/art.gif"), fileExtension: "gif"))
        let source = Source()
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected fallback") }

        let started = expectation(description: "Replacement download started")
        var pending: CheckedContinuation<URL?, Never>?
        source.file = { _ in
            await withCheckedContinuation {
                pending = $0
                started.fulfill()
            }
        }
        loader.load(.init(item))
        await fulfillment(of: [started], timeout: 2)
        weak var lease = source.leasedFile
        await publish(.becameUnavailable, for: item, to: loader)
        XCTAssertNotNil(lease)
        XCTAssertTrue(lease === source.leasedFile)
        let rendered = nextChange(loader, for: item)
        source.files[item] = item.url
        try XCTUnwrap(pending).resume(returning: item.url)
        await fulfillment(of: [rendered], timeout: 2)
        guard case .web = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertEqual(source.leasedDescriptors, [item, item])
    }

    func testEvictionNotificationReacquiresImageOnceAndRejectsLateFailure() async throws {
        try await verifyImageRecovery { loader, item, _ in
            await self.publish(.becameUnavailable, for: item, to: loader)
        }
    }

    func testImageFailureBeforeEvictionNotificationReacquiresOnce() async throws {
        try await verifyImageRecovery { loader, _, pageID in
            await loader.webPageDidFail(pageID)
        }
    }

    func testOverlappingImageFailuresCheckDiskAndReacquireOnce() async throws {
        let source = Source()
        let checking = expectation(description: "First failure is checking the file")
        let finished = expectation(description: "Both failure callbacks completed")
        finished.expectedFulfillmentCount = 2
        var pending: CheckedContinuation<URL?, Never>?
        var checks = 0
        source.existingFile = { _ in
            checks += 1
            guard checks == 1 else { return nil }
            return await withCheckedContinuation {
                pending = $0
                checking.fulfill()
            }
        }
        try await verifyImageRecovery(source: source) { loader, _, pageID in
            Task {
                await loader.webPageDidFail(pageID)
                finished.fulfill()
            }
            await self.fulfillment(of: [checking], timeout: 2)
            Task.immediate {
                await loader.webPageDidFail(pageID)
                finished.fulfill()
            }
            pending?.resume(returning: nil)
            await self.fulfillment(of: [finished], timeout: 2)
        }
        XCTAssertEqual(checks, 1)
    }

    func testRefreshBeforeEvictionNotificationReacquiresOnce() async throws {
        try await verifyImageRecovery { loader, item, _ in
            loader.load(.init(item))
        }
    }

    func testEvictionDuringImageRevalidationRejectsLatePresentation() async throws {
        let source = Source()
        try await verifyImageRecovery(source: source) { loader, item, _ in
            source.files[item] = item.url
            loader.handleFileAvailabilityChange(Notification(
                name: .downloadableMediaCacheFileAvailabilityDidChange,
                object: DownloadableMediaCacheFileAvailabilityChange.becameAvailable
            ), cache: .shared)
            source.files[item] = nil
        }
    }

    func testLateDiskCheckCannotReplaceAReopenedPage() async throws {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/art.gif"), fileExtension: "gif"))
        let source = Source()
        source.files[item] = item.url
        let checking = expectation(description: "Checking the failed page on disk")
        var pending: CheckedContinuation<URL?, Never>?
        source.existingFile = { _ in
            await withCheckedContinuation {
                pending = $0
                checking.fulfill()
            }
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected image") }
        let failure = Task { await loader.webPageDidFail(first.id) }
        await fulfillment(of: [checking], timeout: 2)

        loader.reset()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        try XCTUnwrap(pending).resume(returning: nil)
        await failure.value
        guard case let .web(reopened) = loader.content(for: item) else { return XCTFail("Lost reopened image") }
        XCTAssertNotEqual(reopened.id, first.id)
        XCTAssertNotNil(source.leasedFile)
    }

    private func verifyImageRecovery(
        source: Source = Source(),
        trigger: @MainActor (PlayerMediaLoader, Descriptor, UUID) async -> Void
    ) async throws {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/art.gif"), fileExtension: "gif"))
        source.files[item] = item.url
        let fetching = expectation(description: "Reacquiring the current file")
        var fetch: CheckedContinuation<URL?, Never>?
        var requests = 0
        source.file = { _ in
            requests += 1
            guard requests == 1 else { return nil }
            return await withCheckedContinuation {
                fetch = $0
                fetching.fulfill()
            }
        }
        let loader = source.makeLoader()
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected local image") }
        loader.load(.init(item))
        XCTAssertNotNil(source.leasedFile)
        source.files[item] = nil
        await trigger(loader, item, first.id)
        await fulfillment(of: [fetching], timeout: 2)
        if case .web = loader.content(for: item) { XCTFail("Evicted image still active during recovery") }
        loader.webPageDidPresent(first.id)
        await publish(.becameUnavailable, for: item, to: loader)
        guard case .loading = loader.content(for: item) else { return XCTFail("Stale image still published") }

        let rendered = nextChange(loader, for: item)
        source.files[item] = item.url
        try XCTUnwrap(fetch).resume(returning: item.url)
        await fulfillment(of: [rendered], timeout: 2)
        await loader.webPageDidFail(first.id)
        guard case let .web(current) = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertNotEqual(current.id, first.id)
        XCTAssertEqual(current.fileURL, item.url)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(source.leasedDescriptors, [item])
        XCTAssertNotNil(source.leasedFile)
        source.files[item] = nil
        loader.load(.init(item))
        guard case .fallback = loader.content(for: item) else { return XCTFail("Late presentation allowed another retry") }
        loader.reset()
        XCTAssertNil(source.leasedFile)
    }

    func testReplacedImageRejectsOldFailuresAndRetriesWithTheCurrentVersion() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([1]).write(to: url)
        let item = descriptor(.animatedImage(url: url, fileExtension: "gif"))
        let source = Source()
        source.files[item] = url
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected GIF") }

        try Data([2, 3]).write(to: url, options: .atomic)
        let changed = nextChange(loader, for: item)
        await publish(.becameAvailable, for: item, to: loader)
        await fulfillment(of: [changed], timeout: 2)
        await loader.webPageDidFail(first.id)
        guard case let .web(updated) = loader.content(for: item) else { return XCTFail("Expected replacement") }
        let revision = await PlayerMediaFileVersion.load(fileURL: url, descriptor: item)
            .withGeneration(source.generation)
        XCTAssertNotEqual(first.id, updated.id)
        XCTAssertNotEqual(first.html, updated.html)
        XCTAssertEqual(updated.fileURL, url)
        XCTAssertEqual(updated.html, PlayerMediaHTML.createImageHTML(imageURL: revision.imageURL.absoluteString))
        XCTAssertEqual(loader.fileAvailabilityGeneration, 1)
        await loader.webPageDidFail(updated.id)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected fallback") }
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(retry) = loader.content(for: item) else { return XCTFail("Expected retry") }
        XCTAssertEqual(retry.html, updated.html)
        XCTAssertNotEqual(retry.id, updated.id)
        await loader.webPageDidFail(updated.id)
        guard case let .web(active) = loader.content(for: item) else { return XCTFail("Lost retry") }
        XCTAssertEqual(active.id, retry.id)
    }

    func testImageReplacementAtSamePathChangesImageURLWithoutNewMetadata() async {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/art.gif"), fileExtension: "gif"))
        let source = Source()
        source.files[item] = item.url
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected image") }

        source.generation += 1
        let changed = nextChange(loader, for: item)
        loader.load(.init(item))
        await fulfillment(of: [changed], timeout: 2)
        await loader.webPageDidFail(first.id)
        guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertNotEqual(replacement.id, first.id)
        XCTAssertEqual(replacement.fileURL, first.fileURL)
        XCTAssertNotEqual(replacement.imageURL, first.imageURL)
        XCTAssertEqual(replacement.imageURL, source.imageURL(for: item))
        XCTAssertEqual(source.leasedDescriptors, [item])
    }

    func testFailureDuringVersionCheckOnlyAppliesToUnchangedFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([1]).write(to: url)
        let item = descriptor(.animatedImage(url: url, fileExtension: "gif"))
        let source = Source()
        source.files[item] = url
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected GIF") }

        let change = Notification(
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: DownloadableMediaCacheFileAvailabilityChange.becameAvailable
        )
        try Data([2, 3]).write(to: url, options: .atomic)
        loader.handleFileAvailabilityChange(change, cache: .shared)
        await loader.webPageDidFail(first.id)
        guard case let .web(second) = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertNotEqual(second.imageURL, first.imageURL)

        try Data([4, 5, 6]).write(to: url, options: .atomic)
        source.existingFile = { [weak loader] _ in
            source.existingFile = nil
            loader?.handleFileAvailabilityChange(change, cache: .shared)
            return url
        }
        await loader.webPageDidFail(second.id)
        guard case let .web(third) = loader.content(for: item) else { return XCTFail("Lost file during disk check") }
        XCTAssertNotEqual(third.id, second.id)

        loader.handleFileAvailabilityChange(change, cache: .shared)
        await loader.webPageDidFail(third.id)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Ignored current failure") }
    }

    private func openFallback(
        _ item: Descriptor, in loader: PlayerMediaLoader, ownsWindow: Bool = true
    ) async throws -> PlayerMediaLoader.Fallback {
        loader.load(.init(item), ownsWindow: ownsWindow)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        let fallback = try XCTUnwrap(loader.fallback(for: item))
        XCTAssertEqual(fallback.url, item.url)
        XCTAssertEqual(fallback.kind, item.webMediaKind)
        return fallback
    }

    func testFailedStreamRetainsPositionUntilCachedVideoArrives() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        stream.onPresented()
        stream.onFailure(2.5)

        source.files[item] = local
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
    }

    func testFailedVideoDownloadKeepsPendingAvailabilityLookupForRecovery() async throws {
        try await verifyAvailabilityRecovery(.failed, evicted: false)
    }

    func testFailedStreamReacquiresFileEvictedDuringAvailabilityLookup() async throws {
        try await verifyAvailabilityRecovery(.failed, evicted: true)
    }

    func testStalledStreamReacquiresFileEvictedDuringAvailabilityLookup() async throws {
        try await verifyAvailabilityRecovery(.stalled, evicted: true)
    }

    func testResumedStreamSkipsRetryAfterEvictionDuringAvailabilityLookup() async throws {
        try await verifyAvailabilityRecovery(.resumed, evicted: true)
    }

    private enum StreamState {
        case failed, stalled, resumed
    }

    private func verifyAvailabilityRecovery(_ state: StreamState, evicted: Bool) async throws {
        let item = Descriptor(
            collectionId: "video/alias", tokenId: "0", tokenIndex: 0,
            media: .video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4")
        )
        let local = DownloadableMediaCacheLayout.live.location(for: item).mediaURL
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader, ownsWindow: false)
        stream.onPresented()

        let downloading = expectation(description: "Stream interruption started a download")
        var download: CheckedContinuation<URL?, Never>?
        source.file = { _ in
            await withCheckedContinuation {
                download = $0
                downloading.fulfill()
            }
        }
        var resumed: XCTestExpectation?
        if state == .failed {
            stream.onFailure(3.5)
        } else {
            stream.onStall(3.5) { complete in
                complete(resumed == nil ? 3.5 : nil)
                resumed?.fulfill()
            }
        }
        await fulfillment(of: [downloading], timeout: 2)

        func failDownload() async throws {
            let rechecked = expectation(description: "Failed download rechecked the empty index")
            source.onKnownFile = { rechecked.fulfill() }
            try XCTUnwrap(download).resume(returning: nil)
            await fulfillment(of: [rechecked], timeout: 2)
            source.onKnownFile = nil
            XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        }
        if evicted { try await failDownload() }

        let other = Descriptor(collectionId: "video:alias", tokenId: "0", tokenIndex: 0, media: item.media)
        source.onKnownFile = { XCTFail("A different collection triggered a video lookup") }
        await publish(.becameAvailable, for: other, to: loader)
        source.onKnownFile = nil
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)

        let checking = expectation(description: "Availability notification started a disk lookup")
        var lookup: CheckedContinuation<URL?, Never>?
        source.existingFile = { descriptor in
            XCTAssertEqual(descriptor, item)
            let file = await withCheckedContinuation {
                lookup = $0
                checking.fulfill()
            }
            XCTAssertFalse(Task.isCancelled)
            return file
        }
        await publish(.becameAvailable, for: item, to: loader)
        await fulfillment(of: [checking], timeout: 2)
        source.existingFile = nil
        if state == .resumed { resumed = expectation(description: "Playback rechecked after resuming") }
        if !evicted { try await failDownload() }

        var retries = 0
        source.file = { [weak source] descriptor in
            retries += 1
            source?.files[descriptor] = local
            return local
        }
        let recovered = resumed ?? nextChange(loader, for: item)
        if evicted {
            await publish(.becameUnavailable, for: item, to: loader)
        } else {
            source.files[item] = local
        }
        try XCTUnwrap(lookup).resume(returning: evicted ? nil : local)
        await fulfillment(of: [recovered], timeout: 2)
        if state == .resumed {
            XCTAssertEqual(retries, 0)
            XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
            return
        }
        XCTAssertEqual(retries, evicted ? 1 : 0)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        XCTAssertEqual(page.fileURL, local)
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 3.5))
    }

    func testRefreshWhileStreamingCachesVideoWithoutReplacingPlayback() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader, ownsWindow: false)
        stream.onPresented()
        let downloaded = expectation(description: "Refresh downloaded the video")
        source.file = { [weak source] descriptor in
            source?.files[descriptor] = local
            downloaded.fulfill()
            return local
        }
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [downloaded], timeout: 2)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        source.file = { _ in local }
        await publish(.becameAvailable, for: item, to: loader)
        loader.load(.init(item), ownsWindow: false)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)

        stream.onFailure(2.5)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        XCTAssertEqual(page.fileURL, local)
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
        XCTAssertNil(loader.fallback(for: item))
    }

    func testStreamInterruptionDownloadsMissingVideoWithoutWindow() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        for stalled in [false, true] {
            let source = Source()
            let loader = source.makeLoader()
            let stream = try await openFallback(item, in: loader, ownsWindow: false)
            stream.onPresented()
            let started = expectation(description: "Interruption requested a video")
            var download: CheckedContinuation<URL?, Never>?
            source.file = { _ in
                let file = await withCheckedContinuation {
                    download = $0
                    started.fulfill()
                }
                XCTAssertFalse(Task.isCancelled)
                return file
            }
            if stalled { stream.onStall(2) { $0(2.5) } } else { stream.onFailure(2.5) }
            await fulfillment(of: [started], timeout: 2)
            loader.load(.init(item), ownsWindow: false)
            XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)

            let recovered = nextChange(loader, for: item)
            source.files[item] = local
            try XCTUnwrap(download).resume(returning: local)
            await fulfillment(of: [recovered], timeout: 2)
            guard case let .web(page) = loader.content(for: item) else { return XCTFail("Lost the download") }
            XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
        }
    }

    func testPresentingFallbackKeepsPendingVideoDownloadForRecovery() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        let downloading = expectation(description: "Replacement download started")
        var download: CheckedContinuation<URL?, Never>?
        source.file = { _ in
            let file = await withCheckedContinuation {
                download = $0
                downloading.fulfill()
            }
            XCTAssertFalse(Task.isCancelled)
            return file
        }
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [downloading], timeout: 2)
        stream.onPresented()
        stream.onFailure(2.5)
        let recovered = nextChange(loader, for: item)
        let local = URL(fileURLWithPath: "/movie.mp4")
        source.files[item] = local
        try XCTUnwrap(download).resume(returning: local)
        await fulfillment(of: [recovered], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Lost the download") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
    }

    func testStartupStallReacquiresSilentlyEvictedFailedVideoAtSavedPosition() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        source.files[item] = local
        let loader = source.makeLoader()
        loader.load(.init(item), ownsWindow: false)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        loader.webPageDidPresent(first.id)
        await loader.webPageDidFail(first.id, failure: .media(position: 4.25))
        let stream = try XCTUnwrap(loader.fallback(for: item))

        var diskChecks = 0
        source.existingFile = { descriptor in
            XCTAssertEqual(descriptor, item)
            diskChecks += 1
            return nil
        }
        let requested = expectation(description: "Startup buffering requested a replacement")
        var download: CheckedContinuation<URL?, Never>?
        source.file = { descriptor in
            XCTAssertEqual(descriptor, item)
            return await withCheckedContinuation {
                download = $0
                requested.fulfill()
            }
        }
        stream.onStall(0) { _ in XCTFail("Checked playback before the stream presented") }
        await fulfillment(of: [requested], timeout: 2)
        XCTAssertEqual(diskChecks, 1)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)

        let recovered = nextChange(loader, for: item)
        source.existingFile = nil
        source.generation += 1
        try XCTUnwrap(download).resume(returning: local)
        await fulfillment(of: [recovered], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected replacement video") }
        XCTAssertNotEqual(page.revision, first.revision)
        XCTAssertEqual(page.revision.generation, source.generation)
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 4.25))
    }

    func testUnpresentedFallbackNeedsRefreshToRetryVideoNavigation() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let source = Source()
        source.files[item] = URL(fileURLWithPath: "/movie.mp4")
        let loader = source.makeLoader()
        loader.load(.init(item))
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        await loader.webPageDidFail(first.id, failure: .navigation)
        let stream = try XCTUnwrap(loader.fallback(for: item))
        stream.onFailure(0)
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        loader.load(.init(item))
        guard case let .web(retry) = loader.content(for: item) else { return XCTFail("Wrapper was not retried") }
        XCTAssertNotEqual(first.id, retry.id)
        XCTAssertEqual(first.fileURL, retry.fileURL)
    }

    func testPlayingFallbackUnlocksOneNavigationRetryPerFile() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        source.files[item] = local
        let loader = source.makeLoader()
        loader.load(.init(item))
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected local video") }
        await loader.webPageDidFail(first.id, failure: .navigation)
        let stream = try XCTUnwrap(loader.fallback(for: item))
        stream.onPresented()
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        stream.onStall(1) { $0(nil) }
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        let retried = nextChange(loader, for: item)
        stream.onStall(2.5) { $0(2.5) }
        await fulfillment(of: [retried], timeout: 2)
        guard case let .web(retry) = loader.content(for: item) else { return XCTFail("Expected navigation retry") }
        XCTAssertEqual(retry.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))

        await loader.webPageDidFail(retry.id, failure: .navigation)
        let next = try XCTUnwrap(loader.fallback(for: item))
        next.onPresented()
        next.onStall(3) { _ in XCTFail("Retried the same failed wrapper twice") }
        next.onFailure(4)
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(loader.fallback(for: item)?.id, next.id)
        source.generation += 1
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Expected new file") }
        XCTAssertEqual(replacement.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 4))
    }

    func testNavigationRetrySurvivesMissingFileAndPreservesProgressOnLocalFailure() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        source.files[item] = local
        let loader = source.makeLoader()
        loader.load(.init(item))
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected local video") }
        await loader.webPageDidFail(first.id, failure: .navigation)
        let stream = try XCTUnwrap(loader.fallback(for: item))
        stream.onPresented()
        source.files[item] = nil
        stream.onFailure(2.5)
        source.files[item] = local
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(retry) = loader.content(for: item) else { return XCTFail("Expected navigation retry") }
        XCTAssertEqual(retry.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
        loader.webPageDidPresent(retry.id)
        source.files[item] = nil
        await loader.webPageDidFail(retry.id, failure: .media(position: 4.5))
        guard case let .fallback(html, _) = loader.content(for: item) else { return XCTFail("Expected remote video") }
        XCTAssertEqual(html, PlayerMediaHTML.createVideoHTML(videoURL: item.url.absoluteString, startTime: 4.5))
    }

    func testDelayedDownloadNoticeDoesNotReopenFailedVideo() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let source = Source()
        source.files[item] = URL(fileURLWithPath: "/movie.mp4")
        let loader = source.makeLoader()
        loader.load(.init(item))
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        await publish(.becameAvailable, for: item, to: loader)
        await loader.webPageDidFail(first.id)
        let stream = try XCTUnwrap(loader.fallback(for: item))
        stream.onFailure(2.5)
        await publish(.becameAvailable, for: item, to: loader)
        loader.load(.init(item))
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        source.generation += 1
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected a new revision") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(
            videoURL: first.fileURL.absoluteString, startTime: 2.5
        ))
    }

    func testTransientIndexMissCannotReopenFailedVideoGeneration() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        source.files[item] = local
        let loader = source.makeLoader()
        loader.load(.init(item))
        guard case let .web(original) = loader.content(for: item) else { return XCTFail("Expected local video") }

        source.files[item] = nil
        await loader.webPageDidFail(original.id)
        let stream = try XCTUnwrap(loader.fallback(for: item))
        stream.onPresented()
        source.files[item] = local
        stream.onFailure(2.5)
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)

        source.generation += 1
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Expected new generation") }
        XCTAssertNotEqual(replacement.revision, original.revision)
        XCTAssertEqual(replacement.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
    }

    func testCacheRechecksStallAndKeepsRecoveredStreamUntilNextStall() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        stream.onPresented()
        var checks = 0
        stream.onStall(2) { complete in
            checks += 1
            complete(nil)
        }
        XCTAssertEqual(checks, 0)
        let local = URL(fileURLWithPath: "/movie.mp4")
        source.files[item] = local
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        let recovered = nextChange(loader, for: item)
        stream.onStall(5) { $0(5) }
        await fulfillment(of: [recovered], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 5))
    }

    func testPlaybackResumingDuringDiskLookupKeepsTheStream() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        stream.onPresented()
        source.files[item] = local

        let checking = expectation(description: "Disk lookup started")
        let rechecked = expectation(description: "Playback checked after disk lookup")
        var lookup: CheckedContinuation<URL?, Never>?
        source.existingFile = { _ in
            await withCheckedContinuation {
                lookup = $0
                checking.fulfill()
            }
        }
        stream.onStall(2.5) { complete in
            guard lookup != nil else { return complete(2.5) }
            complete(nil)
            rechecked.fulfill()
        }
        await fulfillment(of: [checking], timeout: 2)
        try XCTUnwrap(lookup).resume(returning: local)
        await fulfillment(of: [rechecked], timeout: 2)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)

        stream.onFailure(5)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Lost the active stream") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 5))
    }

    func testErrorSupersedesAnOutstandingStallCheck() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        stream.onPresented()
        let local = URL(fileURLWithPath: "/movie.mp4")
        source.files[item] = local
        var finishCheck: (@MainActor (TimeInterval?) -> Void)?
        stream.onStall(1) { finishCheck = $0 }
        let complete = try XCTUnwrap(finishCheck)
        stream.onFailure(3)
        complete(nil)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 3))
    }

    func testOnlyTheMostRecentStallCanReplaceTheStream() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        stream.onPresented()
        stream.onStall(1) { _ in XCTFail("Checked a previous stall") }
        let recovered = nextChange(loader, for: item)
        stream.onStall(3) { $0(3) }
        let local = URL(fileURLWithPath: "/movie.mp4")
        source.files[item] = local
        await publish(.becameAvailable, for: item, to: loader)
        await fulfillment(of: [recovered], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 3))
    }

    func testLateConfirmationCannotResolveANewerStallAtTheSamePosition() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        stream.onPresented()
        source.files[item] = local

        func pendingConfirmation() async throws -> (@MainActor (TimeInterval?) -> Void) {
            let rechecked = expectation(description: "Rechecking the stall after disk verification")
            var first = true
            var confirmation: (@MainActor (TimeInterval?) -> Void)?
            stream.onStall(2.5) { complete in
                if first {
                    first = false
                    return complete(2.5)
                }
                confirmation = complete
                rechecked.fulfill()
            }
            await fulfillment(of: [rechecked], timeout: 2)
            return try XCTUnwrap(confirmation)
        }

        let earlier = try await pendingConfirmation()
        let current = try await pendingConfirmation()
        earlier(2.5)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        current(3.5)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 3.5))
    }

    func testLateVideoVerificationCannotReplaceAReopenedStream() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        let loader = source.makeLoader()

        func pendingVerification(
            _ stream: PlayerMediaLoader.Fallback, returning: XCTestExpectation? = nil
        ) async throws -> CheckedContinuation<URL?, Never> {
            let checking = expectation(description: "Verifying the cached video")
            var pending: CheckedContinuation<URL?, Never>?
            source.existingFile = { _ in
                defer { returning?.fulfill() }
                return await withCheckedContinuation {
                    pending = $0
                    checking.fulfill()
                }
            }
            stream.onPresented()
            source.files[item] = local
            stream.onStall(2.5) { $0(2.5) }
            await fulfillment(of: [checking], timeout: 2)
            return try XCTUnwrap(pending)
        }

        let old = try await openFallback(item, in: loader)
        let returned = expectation(description: "The earlier lookup returned")
        let earlier = try await pendingVerification(old, returning: returned)
        loader.reset()
        source.files[item] = nil
        let reopened = try await openFallback(item, in: loader)
        XCTAssertNotEqual(reopened.id, old.id)
        let current = try await pendingVerification(reopened)

        earlier.resume(returning: local)
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertEqual(loader.fallback(for: item)?.id, reopened.id)
        let recovered = nextChange(loader, for: item)
        current.resume(returning: local)
        await fulfillment(of: [recovered], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
    }

    func testLateVideoFailureCannotRejectAReplacementAtTheSamePath() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let source = Source()
        source.files[item] = URL(fileURLWithPath: "/movie.mp4")
        let loader = source.makeLoader()
        loader.load(.init(item))
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected first file") }
        loader.webPageDidPresent(first.id)
        source.generation += 1
        await publish(.becameAvailable, for: item, to: loader)
        loader.load(.init(item))
        guard case let .web(playing) = loader.content(for: item) else { return XCTFail("Interrupted playback") }
        XCTAssertEqual(playing.id, first.id)
        await loader.webPageDidFail(first.id, failure: .media(position: 1.5))
        guard case let .web(next) = loader.content(for: item) else { return XCTFail("Lost new copy") }
        XCTAssertNotEqual(next.id, first.id)
        XCTAssertEqual(next.fileURL, first.fileURL)
        XCTAssertEqual(next.revision.generation, source.generation)
        XCTAssertEqual(next.html, PlayerMediaHTML.createVideoHTML(videoURL: first.fileURL.absoluteString, startTime: 1.5))

        await loader.webPageDidFail(next.id)
        let stream = try XCTUnwrap(loader.fallback(for: item))
        stream.onPresented()
        stream.onFailure(2.5)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
        source.generation += 1
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(recovered) = loader.content(for: item) else { return XCTFail("Lost later replacement") }
        XCTAssertEqual(recovered.html, PlayerMediaHTML.createVideoHTML(
            videoURL: first.fileURL.absoluteString, startTime: 2.5
        ))
    }

    func testReopenedVideoIgnoresPreviousStreamCallbacks() async throws {
        let item = descriptor(.video(url: URL(string: "https://cdn.lil.org/movie.mp4")!, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        let loader = source.makeLoader()
        let old = try await openFallback(item, in: loader)
        loader.reset()
        let current = try await openFallback(item, in: loader)
        XCTAssertNotEqual(current.id, old.id)
        old.onStall(0) { _ in XCTFail("Checked a stale startup stall") }
        old.onFailure(2.5)
        old.onPresented()
        XCTAssertEqual(loader.fallback(for: item)?.id, current.id)

        source.files[item] = local
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString))
    }

    func testFailedAnimationFallbackOffersRetryAndRejectsStaleCallbacks() async throws {
        let item = descriptor(.animatedImage(url: URL(string: "https://cdn.lil.org/art.gif")!, fileExtension: "gif"))
        let source = Source()
        let loader = source.makeLoader()
        let first = try await openFallback(item, in: loader)
        first.onFailure(0)
        guard case let .unavailable(attempt) = loader.content(for: item) else { return XCTFail("Missing image Retry") }
        XCTAssertNil(loader.fallback(for: item))
        XCTAssertNil(source.leasedFile)

        loader.retry(attempt)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        let second = try XCTUnwrap(loader.fallback(for: item))
        XCTAssertNotEqual(first.id, second.id)
        first.onPresented()
        first.onFailure(0)
        loader.retry(attempt)
        XCTAssertEqual(loader.fallback(for: item)?.id, second.id)

        second.onPresented()
        second.onFailure(0)
        guard case let .unavailable(current) = loader.content(for: item) else { return XCTFail("Lost image Retry") }
        XCTAssertNotEqual(current, attempt)
        source.files[item] = URL(fileURLWithPath: "/art.gif")
        let recovered = nextChange(loader, for: item)
        await publish(.becameAvailable, for: item, to: loader)
        await fulfillment(of: [recovered], timeout: 2)
        second.onFailure(0)
        loader.retry(current)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertEqual(page.fileURL, source.files[item])
        XCTAssertNotNil(source.leasedFile)
    }

    func testUnchangedAnimationCannotReplaceRetryWhenFallbackFailsDuringPreparation() async throws {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/broken.gif"), fileExtension: "gif"))
        let source = Source()
        source.files[item] = item.url
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local animation") }
        await loader.webPageDidFail(page.id)
        let remote = try XCTUnwrap(loader.fallback(for: item))
        loader.load(.init(item))
        remote.onFailure(0)
        guard case .loading = loader.content(for: item) else { return XCTFail("Expected pending file check") }
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .unavailable(attempt) = loader.content(for: item) else { return XCTFail("Reused bad file") }
        XCTAssertNil(source.leasedFile)

        source.generation += 1
        let changed = nextChange(loader, for: item)
        await publish(.becameAvailable, for: item, to: loader)
        await fulfillment(of: [changed], timeout: 2)
        loader.retry(attempt)
        guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Lost new file") }
        XCTAssertEqual(replacement.version.generation, source.generation)
        XCTAssertTrue(source.discarded.isEmpty)
    }

    func testAnimationRetryDiscardsOnlyTheFailedMediaVersion() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: url) }
        let item = descriptor(.animatedImage(url: url, fileExtension: "gif"))
        for failure in [PlayerMediaFailure.media(), .navigation] {
            let source = Source()
            try Data([1]).write(to: url)
            source.files[item] = url
            source.file = { _ in url }
            let loader = source.makeLoader()
            loader.load(.init(item))
            await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
            guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local image") }
            await loader.webPageDidFail(page.id, failure: failure)
            let fallback = try XCTUnwrap(loader.fallback(for: item))
            fallback.onFailure(0)
            guard case let .unavailable(attempt) = loader.content(for: item) else { return XCTFail("Expected Retry") }
            XCTAssertTrue(source.discarded.isEmpty)

            try Data([2, 3]).write(to: url, options: .atomic)
            loader.retry(attempt)
            await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
            guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Expected replacement") }
            XCTAssertNotEqual(replacement.version, page.version)
            XCTAssertEqual(source.discarded, failure == .navigation ? [] : [page.version])
        }
    }

    func testAnimationRetryAfterAutomaticReacquisitionIsExhausted() async throws {
        let item = descriptor(.animatedImage(url: URL(string: "https://cdn.lil.org/art.gif")!, fileExtension: "gif"))
        let source = Source()
        let local = URL(fileURLWithPath: "/art.gif")
        source.files[item] = local
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local image") }

        source.files[item] = nil
        var requests = 0
        source.file = { [weak source] descriptor in
            requests += 1
            guard requests == 2 else { return nil }
            source?.files[descriptor] = local
            return local
        }
        await loader.webPageDidFail(page.id)
        if case .loading = loader.content(for: item) {
            await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        }
        let fallback = try XCTUnwrap(loader.fallback(for: item))
        fallback.onFailure(0)
        XCTAssertEqual(requests, 1)
        guard case let .unavailable(attempt) = loader.content(for: item) else { return XCTFail("Expected Retry") }
        loader.retry(attempt)
        loader.retry(attempt)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        XCTAssertEqual(requests, 2)
        guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Expected replacement") }
        XCTAssertNotEqual(replacement.id, page.id)
        XCTAssertEqual(replacement.fileURL, local)
        XCTAssertNotNil(source.leasedFile)
    }

    func testFailedAnimationFallbackWaitsForThePendingFileBeforeOfferingRetry() async throws {
        let item = descriptor(.animatedImage(url: URL(string: "https://cdn.lil.org/art.gif")!, fileExtension: "gif"))
        for available in [true, false] {
            let source = Source()
            let loader = source.makeLoader()
            let fallback = try await openFallback(item, in: loader)
            let started = expectation(description: "Replacement download started")
            var pending: CheckedContinuation<URL?, Never>?
            source.file = { _ in
                let file = await withCheckedContinuation {
                    pending = $0
                    started.fulfill()
                }
                XCTAssertFalse(Task.isCancelled)
                return file
            }
            loader.load(.init(item))
            await fulfillment(of: [started], timeout: 2)
            fallback.onFailure(0)
            fallback.onPresented()
            XCTAssertNil(loader.fallback(for: item))
            XCTAssertNotNil(source.leasedFile)
            if case .unavailable = loader.content(for: item) { XCTFail("Offered Retry with a pending file") }
            let finished = nextChange(loader, for: item)
            if available { source.files[item] = URL(fileURLWithPath: "/art.gif") }
            try XCTUnwrap(pending).resume(returning: source.files[item])
            await fulfillment(of: [finished], timeout: 2)
            switch loader.content(for: item) {
            case .web where available: XCTAssertNotNil(source.leasedFile)
            case .unavailable where !available: XCTAssertNil(source.leasedFile)
            default: XCTFail("Unexpected recovery result")
            }
        }
    }

    func testPresentedRemoteAnimationUsesCachedReplacementOnlyAfterFailure() async throws {
        let item = descriptor(.animatedImage(url: URL(string: "https://cdn.lil.org/art.gif")!, fileExtension: "gif"))
        let source = Source()
        let loader = source.makeLoader()
        let animation = try await openFallback(item, in: loader)
        animation.onPresented()
        source.files[item] = URL(fileURLWithPath: "/art.gif")
        await publish(.becameAvailable, for: item, to: loader)
        loader.load(.init(item))
        XCTAssertEqual(loader.fallback(for: item)?.id, animation.id)
        XCTAssertNil(source.leasedFile)

        source.file = { _ in XCTFail("Downloaded an available animation"); return nil }
        animation.onFailure(0)
        animation.onFailure(0)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached animation") }
        XCTAssertEqual(page.fileURL, source.files[item])
        XCTAssertNotNil(source.leasedFile)
        animation.onFailure(0)
        guard case let .web(current) = loader.content(for: item) else { return XCTFail("Lost cached animation") }
        XCTAssertEqual(current.id, page.id)
    }

    func testWebAnimationFallbackUsesCachedReplacementAfterDisplayedImageError() async throws {
        let gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
        let url = try XCTUnwrap(URL(string: "data:image/gif;base64,\(gif)"))
        let next = try XCTUnwrap(URL(string: "data:image/gif;name=next;base64,\(gif)"))
        let item = descriptor(.animatedImage(url: url, fileExtension: "gif"))
        let source = Source()
        let loader = source.makeLoader()
        let animation = try await openFallback(item, in: loader)
        loader.load(.init(item, adjacent: descriptor(.animatedImage(url: next, fileExtension: "gif"))))
        guard case let .fallback(html, preload) = loader.content(for: item) else { return XCTFail("Missing fallback") }
        let web = VisionPlayerWebView.make()
        let window = try attachToWindow(web)
        defer {
            web.unloadContent()
            window.isHidden = true
            window.rootViewController = nil
        }
        let previous = PlayerMediaLoader.Fallback(
            id: UUID(), kind: .image, url: url, onPresented: {},
            onFailure: { _ in XCTFail("Received an error from the previous document") }, onStall: animation.onStall
        )
        let first = loadFallback(previous, html: html, preload: nil, in: web)
        await fulfillment(of: [first], timeout: 30)
        func replaceWhileErrorIsInFlight() -> XCTestExpectation {
            web.evaluateJavaScript("tokenImage.dispatchEvent(new Event('error'))", completionHandler: nil)
            return loadFallback(animation, html: html, preload: preload, in: web)
        }
        let presented = replaceWhileErrorIsInFlight()
        await fulfillment(of: [presented], timeout: 30)
        try await waitForScript(in: web, "window.__downloadableTokenImagePreloads?.[0]?.didLoad")
        _ = try await web.evaluateJavaScript("window.__downloadableTokenImagePreloads[0].image.dispatchEvent(new Event('error'))")

        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gif")
        defer { try? FileManager.default.removeItem(at: local) }
        try XCTUnwrap(Data(base64Encoded: gif)).write(to: local)
        source.files[item] = local
        source.file = { _ in XCTFail("Downloaded the cached animation"); return nil }
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(loader.fallback(for: item)?.id, animation.id)
        XCTAssertNil(source.leasedFile)

        let recovered = nextChange(loader, for: item)
        _ = try await web.evaluateJavaScript("tokenImage.dispatchEvent(new Event('error'))")
        await fulfillment(of: [recovered], timeout: 5)
        if case .loading = loader.content(for: item) {
            await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
        }
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached animation") }
        XCTAssertEqual(page.fileURL, local)
        XCTAssertNotNil(source.leasedFile)
    }

    func testRemoteFallbackFollowsNeighborChangesWithoutReloadingCurrentImage() async throws {
        let root = try XCTUnwrap(URL(string: "https://cdn.lil.org/artwork/"))
        let next = descriptor(.staticImage(url: root.appendingPathComponent("next.png"), fileExtension: "png"))
        let previous = descriptor(.animatedImage(url: root.appendingPathComponent("previous.gif"), fileExtension: "gif"))
        for item in [
            descriptor(.staticImage(url: root.appendingPathComponent("current.png"), fileExtension: "png")),
            descriptor(.animatedImage(url: root.appendingPathComponent("current.gif"), fileExtension: "gif"))
        ] {
            let source = Source()
            var requests = [Descriptor]()
            source.image = { descriptor, _ in
                requests.append(descriptor)
                return nil
            }
            source.file = { descriptor in
                requests.append(descriptor)
                return nil
            }
            let loader = source.makeLoader()
            loader.load(.init(item, adjacent: next))
            await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
            let expectedHTML = PlayerMediaHTML.createImageHTML(imageURL: item.url.absoluteString)
            func assertFallback(_ neighbor: Descriptor?, line: UInt = #line) {
                guard case let .fallback(html, preload) = loader.content(for: item) else {
                    return XCTFail("Lost fallback for \(item.url)", line: line)
                }
                XCTAssertEqual(html, expectedHTML, line: line)
                XCTAssertEqual(preload, neighbor.map { .init(current: item.url, next: $0.url) }, line: line)
            }
            assertFallback(next)
            loader.load(.init(item, adjacent: previous))
            assertFallback(previous)
            await publish(.becameAvailable, for: next, to: loader)
            assertFallback(previous)
            loader.load(.init(item))
            assertFallback(nil)
            await publish(.becameUnavailable, for: previous, to: loader)
            XCTAssertEqual(requests, [item])

            source.cachedImage = ImageEntry(image: UIImage(), variant: .full)
            source.files[item] = URL(fileURLWithPath: "/current.gif")
            let recovered = nextChange(loader, for: item)
            await publish(.becameAvailable, for: item, to: loader)
            await fulfillment(of: [recovered], timeout: 2)
            switch loader.content(for: item) {
            case .image where item.isStaticImage, .web where !item.isStaticImage:
                break
            default:
                XCTFail("Did not recover \(item.url)")
            }
            XCTAssertEqual(requests, [item])
        }
    }

    private func seedCachedGIF(in root: URL) async throws -> (Descriptor, DownloadableMediaCache, ImageDownloader) {
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: root.appendingPathComponent("cache"), stagingRoot: root.appendingPathComponent("staging")
        )
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let downloader = ImageDownloader(gif)
        let cache = DownloadableMediaCache(layout: layout, downloader: downloader, notificationCenter: NotificationCenter())
        let item = descriptor(.animatedImage(url: URL(string: "https://example.invalid/art.gif")!, fileExtension: "gif"))
        let location = layout.location(for: item)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try gif.write(to: location.mediaURL)
        let existing = await cache.existingFileURL(for: item)
        XCTAssertEqual(existing, location.mediaURL)
        return (item, cache, downloader)
    }

    func testAnimationRetryRejectsLeasedFailedCopyUntilItCanBeReplaced() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (item, cache, downloader) = try await seedCachedGIF(in: root)
        defer { cache.cancelAllDownloads() }
        let otherViewer = cache.fileLease(for: item)
        defer { otherViewer.release() }
        let loader = PlayerMediaLoader(dependencies: .live(cache: cache))
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local animation") }
        await loader.webPageDidFail(page.id, failure: .media())
        let fallback = try XCTUnwrap(loader.fallback(for: item))
        fallback.onFailure(0)
        guard case let .unavailable(first) = loader.content(for: item) else { return XCTFail("Expected Retry") }

        loader.retry(first)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
        guard case let .unavailable(second) = loader.content(for: item) else { return XCTFail("Reopened leased file") }
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(cache.fileGeneration(for: page.fileURL), page.version.generation)
        let beforeRelease = await downloader.requests
        XCTAssertEqual(beforeRelease, 0)

        otherViewer.release()
        loader.retry(second)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
        guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Expected replacement") }
        XCTAssertNotEqual(replacement.version.generation, page.version.generation)
        let afterRelease = await downloader.requests
        XCTAssertEqual(afterRelease, 1)
    }

    func testSlowImageDecodeRetriesTheCachedFileWithoutDownloading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (item, cache, downloader) = try await seedCachedGIF(in: root)
        defer { cache.cancelAllDownloads() }
        let loader = PlayerMediaLoader(dependencies: .live(cache: cache))
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local animation") }
        let html = page.html.replacingOccurrences(of: "</body>", with: """
            <script>tokenImage.decode = () => new Promise(() => {});</script></body>
            """)
        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        let timedOut = expectation(description: "Readiness check expired during decode")
        web.load(.localHTML(
            page: .init(html: html, version: page.version, viewportSize: nil),
            location: .file(directory: cache.webViewHTMLDirectoryURL, readAccess: cache.webViewReadAccessURL)
        ), onLocalMediaPresented: {
            XCTFail("Presented an animation before decoding finished")
        }, onLocalFailure: { failure in
            XCTAssertEqual(failure, .navigation)
            Task { @MainActor in
                await loader.webPageDidFail(page.id, failure: failure)
                timedOut.fulfill()
            }
        })
        await fulfillment(of: [timedOut], timeout: 30)
        let status = try await web.evaluateJavaScript("tokenImage.playerDecodeStatus")
        XCTAssertEqual(status as? String, "decoding")
        let remote = try XCTUnwrap(loader.fallback(for: item))
        remote.onFailure(0)
        guard case let .unavailable(attempt) = loader.content(for: item) else { return XCTFail("Expected Retry") }
        loader.retry(attempt)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
        guard case let .web(retry) = loader.content(for: item) else { return XCTFail("Expected cached animation") }
        XCTAssertEqual(retry.version, page.version)
        let requests = await downloader.requests
        XCTAssertEqual(requests, 0)
    }

    func testMissingImageWithStaleIndexIsRestoredEvenWhenWebKitLoadsTheDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (item, cache, downloader) = try await seedCachedGIF(in: root)
        defer { cache.cancelAllDownloads() }
        let loader = PlayerMediaLoader(dependencies: .live(cache: cache))
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected local image") }
        try FileManager.default.removeItem(at: page.fileURL)
        XCTAssertEqual(cache.knownLocalFileURL(for: item), page.fileURL)

        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        let failed = expectation(description: "WebKit detected a broken image in a loaded document")
        web.load(.localHTML(
            page: page, location: .file(directory: cache.webViewHTMLDirectoryURL, readAccess: cache.webViewReadAccessURL)
        ), onLocalMediaPresented: {
            XCTFail("A broken image cannot confirm presentation")
        }, onLocalFailure: { failure in
            Task { @MainActor in
                await loader.webPageDidFail(page.id, failure: failure)
                failed.fulfill()
            }
        })
        await fulfillment(of: [failed], timeout: 30)
        if case .loading = loader.content(for: item) {
            await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
        }
        let brokenImage = try await web.evaluateJavaScript("tokenImage.complete && tokenImage.naturalWidth === 0")
        XCTAssertEqual(brokenImage as? Bool, true)
        guard case let .web(replacement) = loader.content(for: item) else { return XCTFail("Expected restored image") }
        XCTAssertNotEqual(replacement.id, page.id)
        XCTAssertEqual(replacement.fileURL, page.fileURL)
        XCTAssertEqual(try Data(contentsOf: replacement.fileURL), downloader.data)
        await loader.webPageDidFail(replacement.id)
        guard case .fallback = loader.content(for: item) else { return XCTFail("An existing file should not be retried") }
        let requests = await downloader.requests
        XCTAssertEqual(requests, 1)
    }

    func testStaleIndexRecoveryRequiresPresentationBeforeAnotherRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (item, cache, downloader) = try await seedCachedGIF(in: root)
        defer { cache.cancelAllDownloads() }
        let loader = PlayerMediaLoader(dependencies: .live(cache: cache))
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected local image") }

        func lose(_ page: PlayerMediaPage) async throws {
            try FileManager.default.removeItem(at: page.fileURL)
            XCTAssertEqual(cache.knownLocalFileURL(for: item), page.fileURL)
            await loader.webPageDidFail(page.id)
            if case .loading = loader.content(for: item) {
                await fulfillment(of: [nextChange(loader, for: item)], timeout: 5)
            }
        }

        try await lose(first)
        guard case let .web(presented) = loader.content(for: item) else { return XCTFail("Expected first retry") }
        XCTAssertNotEqual(presented.id, first.id)
        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        let ready = expectation(description: "WebKit displayed the replacement image")
        web.load(.localHTML(
            page: presented, location: .file(directory: cache.webViewHTMLDirectoryURL, readAccess: cache.webViewReadAccessURL)
        ), onLocalMediaPresented: {
            loader.webPageDidPresent(presented.id)
            ready.fulfill()
        }, onLocalFailure: { _ in
            XCTFail("Replacement failed to load")
            ready.fulfill()
        })
        await fulfillment(of: [ready], timeout: 30)

        let available = expectation(description: "Cache announced the replacement")
        let notifications = cache.notificationCenter.notifications(named: .downloadableMediaCacheFileAvailabilityDidChange)
        let observer = Task {
            for await notification in notifications {
                guard notification.object as? DownloadableMediaCacheFileAvailabilityChange == .becameAvailable else { continue }
                loader.handleFileAvailabilityChange(notification, cache: cache)
                loader.handleFileAvailabilityChange(notification, cache: cache)
                available.fulfill()
                return
            }
        }
        defer { observer.cancel() }
        try await lose(presented)
        await fulfillment(of: [available], timeout: 5)
        guard case let .web(retry) = loader.content(for: item) else { return XCTFail("Expected retry after presentation") }
        XCTAssertNotEqual(retry.id, presented.id)
        XCTAssertEqual(loader.fileAvailabilityGeneration, 2)
        loader.webPageDidPresent(presented.id)
        try await lose(retry)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Retried before presentation") }
        loader.load(.init(item))
        guard case .fallback = loader.content(for: item) else { return XCTFail("Refresh restarted recovery") }
        let requests = await downloader.requests
        XCTAssertEqual(requests, 2)
    }

    func testImageCanFinishDecodingAfterThreeInconclusiveStatusReads() async throws {
        let gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
        let source = try XCTUnwrap(URL(string: "data:image/gif;base64,\(gif)"))
        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        web.load(.artwork(.html(PlayerMediaHTML.createImageHTML(imageURL: source.absoluteString))))
        try await waitForScript(in: web, "tokenImage.complete && tokenImage.naturalWidth === 1")

        var reads = 0
        let outcome = await PlayerMediaPresentation.poll(kind: .image, expectedURL: source) { script in
            reads += 1
            guard reads > 3 else { return nil }
            return try? await web.evaluateJavaScript(script) as? String
        }
        XCTAssertTrue(outcome.isPresented)
        XCTAssertGreaterThan(reads, 4)
    }

    func testImageReadinessRecoversFromScriptErrorAndIncompleteImage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("current.gif")
        try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")).write(to: file)
        let neighbor = root.appendingPathComponent("neighbor.gif")
        try FileManager.default.copyItem(at: file, to: neighbor)
        let html = PlayerMediaHTML.createImageHTML(imageURL: file.absoluteString).replacingOccurrences(
            of: "</body>", with: """
            <script>
            window.checks = 0;
            window.earlyPreload = false;
            Object.defineProperty(tokenImage, "complete", { get() {
                if (window.__downloadableTokenImagePreloads?.length) window.earlyPreload = true;
                if (++window.checks === 1) throw new Error("Transient status error");
                return window.checks > 2;
            } });
            </script>
            </body>
            """
        )
        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        let presented = expectation(description: "Image confirmed on the third check")
        let page = PlayerMediaPage(
            html: html, version: fileVersion(.animatedImage(url: file, fileExtension: "gif")),
            viewportSize: nil, nextImageURL: neighbor
        )
        web.load(.localHTML(page: page, location: .file(directory: root, readAccess: root)),
                 onLocalMediaPresented: { presented.fulfill() },
                 onLocalFailure: { _ in XCTFail("Premature fallback") })
        await fulfillment(of: [presented], timeout: 30)
        try await waitForScript(in: web, "window.__downloadableTokenImagePreloads?.[0]?.didLoad")
        let early = try await web.evaluateJavaScript("window.earlyPreload")
        XCTAssertEqual(early as? Bool, false)
        let checks = try await web.evaluateJavaScript("window.checks")
        XCTAssertEqual(checks as? Int, 3)
    }

    private func attachToWindow(_ web: VisionPlayerWebView) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        host.view.addSubview(web)
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        window.layoutIfNeeded()
        return window
    }

    private final class SignalDelegate: NSObject, WKNavigationDelegate {
        var receive: ((URL) -> Void)?

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url, url.scheme == PlayerVideoSignals.urlScheme else { return .allow }
            receive?(url)
            return .cancel
        }
    }

    func testTVVideoSignalsReportProgressStallAndFailureInWebKit() async throws {
        let video = try await PlayerVideoFixture.make(frameCount: 60)
        let url = try XCTUnwrap(URL(string: "data:video/mp4;base64,\(video.base64EncodedString())"))
        let web = VisionPlayerWebView.make()
        let window = try attachToWindow(web)
        let delegate = SignalDelegate()
        defer {
            web.navigationDelegate = nil
            web.unloadContent()
            window.isHidden = true
            window.rootViewController = nil
        }
        web.load(.artwork(.html(PlayerMediaHTML.createVideoHTML(videoURL: url.absoluteString))))
        try await waitForScript(in: web, "tokenVideo.currentTime > 0 && !tokenVideo.paused")
        let id = UUID()
        let whilePaused = expectation(description: "Paused startup signalled a stall")
        whilePaused.isInverted = true
        let buffering = expectation(description: "Playback stalled before advancing")
        let presented = expectation(description: "Playback advanced")
        let stalled = expectation(description: "Playback stalled")
        let failed = expectation(description: "Playback failed")
        web.navigationDelegate = delegate
        delegate.receive = { _ in whilePaused.fulfill() }
        _ = try await web.evaluateJavaScript("""
            tokenVideo.pause();
            Object.defineProperties(tokenVideo, {
                paused: { configurable: true, value: true },
                currentTime: { configurable: true, value: 0 },
                readyState: { configurable: true, value: HTMLMediaElement.HAVE_CURRENT_DATA }
            });
            \(PlayerVideoSignals.fallbackScript(id: id, url: url))
            tokenVideo.dispatchEvent(new Event("waiting"))
            """)
        await fulfillment(of: [whilePaused], timeout: 2.5)
        delegate.receive = { url in
            switch PlayerVideoSignals.signal(from: url, id: id) {
            case .stall(0): buffering.fulfill()
            case .presented: presented.fulfill()
            case .stall(2.5): stalled.fulfill()
            case .error(2.5): failed.fulfill()
            default: XCTFail("Unexpected signal \(url)")
            }
        }
        _ = try await web.evaluateJavaScript("""
            Object.defineProperty(tokenVideo, "paused", { configurable: true, value: false });
            tokenVideo.dispatchEvent(new Event("waiting"))
            """)
        await fulfillment(of: [buffering], timeout: 5)
        _ = try await web.evaluateJavaScript("""
            Object.defineProperties(tokenVideo, {
                readyState: { configurable: true, value: HTMLMediaElement.HAVE_ENOUGH_DATA },
                currentTime: { configurable: true, value: 2.5 }
            });
            tokenVideo.dispatchEvent(new Event("timeupdate"))
            """)
        await fulfillment(of: [presented], timeout: 2)
        _ = try await web.evaluateJavaScript("""
            Object.defineProperty(tokenVideo, "readyState", { configurable: true, value: HTMLMediaElement.HAVE_CURRENT_DATA });
            tokenVideo.dispatchEvent(new Event("waiting"))
            """)
        await fulfillment(of: [stalled], timeout: 5)
        let position = try await web.evaluateJavaScript(PlayerVideoSignals.stallCheck(at: 2.5))
        XCTAssertEqual(position as? Double, 2.5)
        _ = try await web.evaluateJavaScript("tokenVideo.dispatchEvent(new Event('error'))")
        await fulfillment(of: [failed], timeout: 2)

        let localID = UUID()
        let localFailed = expectation(description: "The local video reports its own playback position")
        delegate.receive = { url in
            XCTAssertEqual(PlayerVideoSignals.signal(from: url, id: localID), .error(4.25))
            localFailed.fulfill()
        }
        _ = try await web.evaluateJavaScript("""
            \(PlayerVideoSignals.localScript(id: localID, url: url))
            Object.defineProperty(tokenVideo, "currentTime", { configurable: true, value: 4.25 });
            tokenVideo.dispatchEvent(new Event("error"))
            """)
        await fulfillment(of: [localFailed], timeout: 2)
    }

    private func loadFallback(
        _ stream: PlayerMediaLoader.Fallback, html: String, preload: PlayerMediaLoader.ImagePreload?,
        in web: VisionPlayerWebView, onStall: @escaping @MainActor () -> Void = {}
    ) -> XCTestExpectation {
        let presented = expectation(description: "Remote media presented")
        let media = PlayerMediaLoader.Fallback(
            id: stream.id, kind: stream.kind, url: stream.url,
            onPresented: {
                stream.onPresented()
                presented.fulfill()
            },
            onFailure: stream.onFailure,
            onStall: { position, check in
                onStall()
                stream.onStall(position, check)
            }
        )
        web.load(.fallback(html, media: media, preload: preload))
        return presented
    }

    func testLocalVideoFailureAfterPresentationResumesInTheStream() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent("movie.mp4")
        let video = try await PlayerVideoFixture.make(frameCount: 60)
        try video.write(to: local)
        let url = try XCTUnwrap(URL(string: "data:video/mp4;base64,\(video.base64EncodedString())"))
        let item = descriptor(.video(url: url, fileExtension: "mp4"))
        let source = Source()
        source.files[item] = local
        let loader = source.makeLoader()
        loader.load(.init(item))
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        let web = VisionPlayerWebView.make()
        let window = try attachToWindow(web)
        defer {
            web.unloadContent()
            window.isHidden = true
            window.rootViewController = nil
        }
        let presented = expectation(description: "Local video presented")
        web.load(
            .localHTML(page: page, location: .file(directory: root, readAccess: root)),
            onLocalMediaPresented: {
                loader.webPageDidPresent(page.id)
                presented.fulfill()
            },
            onLocalFailure: { failure in
                Task { await loader.webPageDidFail(page.id, failure: failure) }
            }
        )
        await fulfillment(of: [presented], timeout: 15)
        try await waitForScript(in: web, "tokenVideo.currentTime > 0 && typeof tokenVideo.cancelFailureObservation === 'function'")
        _ = try await web.evaluateJavaScript("tokenVideo.pause(); tokenVideo.currentTime = 2.5")
        try await waitForScript(in: web, "!tokenVideo.seeking && tokenVideo.currentTime > 2")
        let recovered = nextChange(loader, for: item)
        let position = try await web.evaluateJavaScript("tokenVideo.dispatchEvent(new Event('error')); tokenVideo.currentTime")
        await fulfillment(of: [recovered], timeout: 5)
        let time = try XCTUnwrap(position as? Double)
        guard case let .fallback(html, preload) = loader.content(for: item) else { return XCTFail("Expected stream") }
        let stream = try XCTUnwrap(loader.fallback(for: item))
        XCTAssertEqual(html, PlayerMediaHTML.createVideoHTML(videoURL: url.absoluteString, startTime: time))
        let playing = loadFallback(stream, html: html, preload: preload, in: web)
        await fulfillment(of: [playing], timeout: 30)
        try await waitForScript(in: web, """
            tokenVideo.getAttribute("src").startsWith("data:video/") && !tokenVideo.paused && tokenVideo.currentTime > \(time)
            """)
        await loader.webPageDidFail(page.id, failure: .media(position: 8))
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
    }

    func testWebVideoFallbackRequestsFileWhileBufferingBeforeFirstProgress() async throws {
        try await verifyStartupBuffering(at: 0)
    }

    func testWebVideoFallbackRequestsFileDuringStalledResumeSeek() async throws {
        try await verifyStartupBuffering(at: 4.25)
    }

    private func verifyStartupBuffering(at position: TimeInterval) async throws {
        let video = try await PlayerVideoFixture.make(frameCount: 60)
        let url = try XCTUnwrap(URL(string: "data:video/mp4;base64,\(video.base64EncodedString())"))
        let item = descriptor(.video(url: url, fileExtension: "mp4"))
        let local = URL(fileURLWithPath: "/movie.mp4")
        let source = Source()
        let loader = source.makeLoader()
        let stream: PlayerMediaLoader.Fallback
        if position > 0 {
            source.files[item] = local
            loader.load(.init(item), ownsWindow: false)
            guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected cached video") }
            await loader.webPageDidFail(page.id, failure: .media(position: position))
            source.files[item] = nil
            stream = try XCTUnwrap(loader.fallback(for: item))
        } else {
            stream = try await openFallback(item, in: loader, ownsWindow: false)
        }
        guard case let .fallback(html, preload) = loader.content(for: item) else { return XCTFail("Expected fallback") }
        let web = VisionPlayerWebView.make()
        let window = try attachToWindow(web)
        defer {
            web.unloadContent()
            window.isHidden = true
            window.rootViewController = nil
        }
        let requested = expectation(description: "Startup buffering requested a local copy")
        source.file = { _ in
            requested.fulfill()
            return nil
        }
        let buffering = html.replacingOccurrences(of: "</body>", with: """
            <script>
            tokenVideo.pause();
            const seeking = \(position > 0);
            const readyState = seeking ? HTMLMediaElement.HAVE_METADATA : HTMLMediaElement.HAVE_CURRENT_DATA;
            Object.defineProperties(tokenVideo, {
                paused: { value: false },
                seeking: { writable: true, value: seeking },
                currentTime: { writable: true, value: \(position) },
                readyState: { writable: true, value: readyState },
                videoWidth: { value: 64 },
                videoHeight: { value: 64 },
                play: { value: () => Promise.resolve() }
            });
            </script>
            </body>
            """)
        let playing = loadFallback(stream, html: buffering, preload: preload, in: web)
        await fulfillment(of: [requested], timeout: 30)
        let stalledAt = try await web.evaluateJavaScript(PlayerVideoSignals.stallCheck(at: position))
        XCTAssertEqual(stalledAt as? Double, position)
        _ = try await web.evaluateJavaScript("""
            tokenVideo.seeking = false;
            tokenVideo.readyState = HTMLMediaElement.HAVE_ENOUGH_DATA;
            tokenVideo.dispatchEvent(new Event("loadeddata"));
            tokenVideo.dispatchEvent(new Event("seeked"))
            """)
        _ = try await web.evaluateJavaScript("""
            tokenVideo.currentTime += 0.25;
            tokenVideo.dispatchEvent(new Event("playing"));
            tokenVideo.dispatchEvent(new Event("timeupdate"))
            """)
        await fulfillment(of: [playing], timeout: 5)
        source.generation += 1
        source.files[item] = local
        await publish(.becameAvailable, for: item, to: loader)
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)
    }

    func testWebVideoFallbackIgnoresCacheUntilPlaybackFails() async throws {
        try await verifyWebVideoRecovery(.error)
    }

    func testWebVideoFallbackResumesFromCacheOnSustainedStall() async throws {
        try await verifyWebVideoRecovery(.stall)
    }

    func testWebVideoFallbackRetriesFailedDownloadOnlyOnNextStall() async throws {
        try await verifyWebVideoRecovery(.stallAfterFailedDownload)
    }

    func testLaterStallAtSamePlaybackPositionMustWaitForItsOwnTimeout() async throws {
        try await verifyWebVideoRecovery(.stallOnNextLoop)
    }

    private enum VideoInterruption {
        case error, stall, stallAfterFailedDownload, stallOnNextLoop
    }

    private func verifyWebVideoRecovery(_ interruption: VideoInterruption) async throws {
        let video = try await PlayerVideoFixture.make(frameCount: 60)
        let url = try XCTUnwrap(URL(string: "data:video/mp4;base64,\(video.base64EncodedString())"))
        let item = descriptor(.video(url: url, fileExtension: "mp4"))
        let source = Source()
        let loader = source.makeLoader()
        let stream = try await openFallback(item, in: loader)
        guard case let .fallback(html, preload) = loader.content(for: item) else { return XCTFail("Expected fallback") }
        let web = VisionPlayerWebView.make()
        let window = try attachToWindow(web)
        defer {
            web.unloadContent()
            window.isHidden = true
            window.rootViewController = nil
        }
        var stalls = 0
        let playing = loadFallback(stream, html: html, preload: preload, in: web) { stalls += 1 }
        await fulfillment(of: [playing], timeout: 30)
        let local = URL(fileURLWithPath: "/movie.mp4")

        func stall(at time: TimeInterval) async throws {
            _ = try await web.evaluateJavaScript("""
                tokenVideo.pause();
                Object.defineProperties(tokenVideo, {
                    paused: { configurable: true, value: false },
                    currentTime: { configurable: true, value: \(time) },
                    readyState: { configurable: true, value: HTMLMediaElement.HAVE_CURRENT_DATA }
                });
                tokenVideo.dispatchEvent(new Event("waiting"))
                """)
        }

        var downloads = 0
        if interruption == .stallAfterFailedDownload {
            let requested = expectation(description: "First stall requested a download")
            let duplicate = expectation(description: "Repeated download during one stall")
            duplicate.isInverted = true
            source.file = { _ in
                downloads += 1
                if downloads == 1 { requested.fulfill() } else { duplicate.fulfill() }
                return nil
            }
            try await stall(at: 1)
            await fulfillment(of: [requested], timeout: 5)
            _ = try await web.evaluateJavaScript("tokenVideo.dispatchEvent(new Event('waiting'))")
            await fulfillment(of: [duplicate], timeout: 2.5)
            _ = try await web.evaluateJavaScript("""
                Object.defineProperties(tokenVideo, {
                    readyState: { configurable: true, value: HTMLMediaElement.HAVE_ENOUGH_DATA },
                    currentTime: { configurable: true, value: 2 }
                });
                tokenVideo.dispatchEvent(new Event("playing"));
                tokenVideo.dispatchEvent(new Event("timeupdate"))
                """)
            source.file = { [weak source] descriptor in
                downloads += 1
                source?.files[descriptor] = local
                return local
            }
        } else if interruption == .stallOnNextLoop {
            let downloading = expectation(description: "First stall requested the file")
            var download: CheckedContinuation<URL?, Never>?
            source.file = { _ in
                await withCheckedContinuation {
                    download = $0
                    downloading.fulfill()
                }
            }
            try await stall(at: 2.5)
            await fulfillment(of: [downloading], timeout: 5)
            try await waitForScript(in: web, "typeof tokenVideo.cancelFailureObservation === 'function'")
            let confirmed = try await web.evaluateJavaScript("""
                Object.defineProperties(tokenVideo, {
                    readyState: { writable: true, value: HTMLMediaElement.HAVE_ENOUGH_DATA },
                    currentTime: { writable: true, value: 3.5 }
                });
                tokenVideo.dispatchEvent(new Event("playing"));
                tokenVideo.currentTime = 0;
                tokenVideo.dispatchEvent(new Event("timeupdate"));
                tokenVideo.currentTime = 2.5;
                tokenVideo.readyState = HTMLMediaElement.HAVE_CURRENT_DATA;
                tokenVideo.dispatchEvent(new Event("waiting"));
                \(PlayerVideoSignals.stallCheck(at: 2.5)) !== null
                """)
            XCTAssertEqual(confirmed as? Bool, false)
            let recovered = nextChange(loader, for: item)
            source.files[item] = local
            try XCTUnwrap(download).resume(returning: local)
            await fulfillment(of: [recovered], timeout: 6)
            XCTAssertEqual(stalls, 2)
            guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected replacement") }
            XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: 2.5))
            return
        } else {
            source.files[item] = local
            await publish(.becameAvailable, for: item, to: loader)
        }
        XCTAssertEqual(loader.fallback(for: item)?.id, stream.id)

        let recovered = nextChange(loader, for: item)
        let time: TimeInterval
        if interruption == .error {
            let position = try await web.evaluateJavaScript("""
                tokenVideo.pause();
                tokenVideo.dispatchEvent(new Event("error"));
                tokenVideo.currentTime
                """)
            time = try XCTUnwrap(position as? Double)
            XCTAssertGreaterThan(time, 0)
        } else {
            time = 2.5
            try await stall(at: time)
        }
        await fulfillment(of: [recovered], timeout: 5)
        XCTAssertEqual(downloads, interruption == .stallAfterFailedDownload ? 2 : 0)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected replacement") }
        XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: local.absoluteString, startTime: time))
    }

    func testBrokenVideoFailsEvenWhenTheLocalDocumentLoads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("broken.mp4")
        try Data("unsupported media".utf8).write(to: file)
        let page = PlayerMediaPage(
            html: PlayerMediaHTML.createVideoHTML(videoURL: file.absoluteString),
            version: fileVersion(.video(url: file, fileExtension: "mp4")), viewportSize: nil
        )
        let web = VisionPlayerWebView.make()
        let window = try attachToWindow(web)
        defer {
            web.unloadContent()
            window.isHidden = true
            window.rootViewController = nil
        }
        let failed = expectation(description: "Local video failed to decode")
        web.load(.localHTML(page: page, location: .file(directory: root, readAccess: root)),
                 onLocalMediaPresented: { XCTFail("Broken video was presented") },
                 onLocalFailure: { failure in
                     if case .navigation = failure { XCTFail("Broken video reported a navigation failure") }
                     failed.fulfill()
                 })
        await fulfillment(of: [failed], timeout: 30)
        let documentLoaded = try await web.evaluateJavaScript("document.readyState === 'complete' && !!tokenVideo.error")
        XCTAssertEqual(documentLoaded as? Bool, true)
    }

    func testInlineArtworkPresentsAfterItsFrameLoads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let html = PlayerMediaHTML.createInlineHTMLDocumentHTML(
            documentHTML: "<html><body>Artwork</body></html>", baseURL: nil
        )
        let page = PlayerMediaPage(
            html: html, version: fileVersion(.html(url: root.appendingPathComponent("art.html"), fileExtension: "html")),
            viewportSize: nil
        )
        let web = VisionPlayerWebView.make()
        let window = try attachToWindow(web)
        defer {
            web.unloadContent()
            window.isHidden = true
            window.rootViewController = nil
        }
        let presented = expectation(description: "Inline artwork loaded")
        web.load(.localHTML(page: page, location: .file(directory: root, readAccess: root)),
                 onLocalMediaPresented: { presented.fulfill() },
                 onLocalFailure: { _ in XCTFail("Inline artwork failed") })
        await fulfillment(of: [presented], timeout: 30)
        let text = try await web.evaluateJavaScript("document.querySelector('iframe').contentDocument.body.textContent")
        XCTAssertEqual(text as? String, "Artwork")
    }

    func testLateImagePreloadPreservesLiveWebKitDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
        let current = root.appendingPathComponent("a.gif")
        let next = root.appendingPathComponent("b.gif")
        try gif.write(to: current)
        try gif.write(to: next)
        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        let html = PlayerMediaHTML.createImageHTML(imageURL: current.absoluteString)
        var page = PlayerMediaPage(
            html: html, version: fileVersion(.animatedImage(url: current, fileExtension: "gif")), viewportSize: nil
        )
        let ready = expectation(description: "WebKit finished loading the local image document")
        func load(_ nextImage: URL?) {
            page.nextImageURL = nextImage
            web.load(.localHTML(page: page, location: .file(directory: root, readAccess: root)),
                     onLocalMediaPresented: { ready.fulfill() },
                     onLocalFailure: { _ in XCTFail("Local image navigation failed") })
        }
        load(nil)
        await fulfillment(of: [ready], timeout: 60)
        let original = try await web.evaluateJavaScript("window.original = tokenImage; tokenImage.naturalWidth")
        XCTAssertEqual(original as? Int, 1)
        load(next)
        try await waitForScript(in: web, "window.original === tokenImage && window.__downloadableTokenImagePreloads?.[0]?.didLoad")
        load(nil)
        let same = try await web.evaluateJavaScript("window.original === tokenImage")
        XCTAssertEqual(same as? Bool, true)
    }

    private func waitForScript(in web: VisionPlayerWebView, _ script: String) async throws {
        let limit = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < limit {
            if !web.isLoading, (try? await web.evaluateJavaScript(script)) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(script)")
    }

    func testWebFallbackReversesPreloadInPlace() async throws {
        let gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
        let current = try XCTUnwrap(URL(string: "data:image/gif;base64,\(gif)"))
        let next = try XCTUnwrap(URL(string: "data:image/gif;name=next;base64,\(gif)"))
        let previous = try XCTUnwrap(URL(string: "data:image/gif;name=previous;base64,\(gif)"))
        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        web.frame = CGRect(x: 0, y: 0, width: 300, height: 300)
        let html = PlayerMediaHTML.createImageHTML(imageURL: current.absoluteString)
        func show(_ neighbor: URL) {
            web.load(.artwork(.html(html), preload: .init(current: current, next: neighbor)))
        }
        show(next)
        try await waitForScript(in: web, "window.__downloadableTokenImagePreloads?.[0]?.didLoad")
        let first = try await web.evaluateJavaScript("window.original = tokenImage; tokenImage.naturalWidth")
        XCTAssertEqual(first as? Int, 1)
        show(previous)
        try await waitForScript(in: web, "window.__downloadableTokenImagePreloads?.[1]?.didLoad")
        let preloaded = try await web.evaluateJavaScript("""
            window.original === tokenImage && window.__downloadableTokenImagePreloads.map(entry => entry.url)
            """)
        XCTAssertEqual(preloaded as? [String], [next.absoluteString, previous.absoluteString])
    }

    func testIdenticalPreloadRunsInReplacementDocumentAfterResize() async throws {
        let gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
        let current = try XCTUnwrap(URL(string: "data:image/gif;base64,\(gif)"))
        let next = try XCTUnwrap(URL(string: "data:image/gif;name=next;base64,\(gif)"))
        let page = VisionWebContent.artwork(
            .html(PlayerMediaHTML.createImageHTML(imageURL: current.absoluteString)),
            preload: .init(current: current, next: next)
        )
        let web = VisionPlayerWebView.make()
        defer { web.unloadContent() }
        let visible = CGRect(x: 0, y: 0, width: 300, height: 300)
        web.frame = visible
        web.load(page)
        try await waitForScript(in: web, "window.__downloadableTokenImagePreloads?.[0]?.didLoad")
        _ = try await web.evaluateJavaScript("window.original = tokenImage; true")

        web.frame = .zero
        web.load(page)
        web.frame = visible
        try await waitForScript(in: web, """
            window.original === undefined && window.__downloadableTokenImagePreloads?.[0]?.didLoad
            """)
        let neighbor = try await web.evaluateJavaScript("window.__downloadableTokenImagePreloads[0].url")
        XCTAssertEqual(neighbor as? String, next.absoluteString)
    }

    func testHTMLRenderIsSharedAndPreservesViewport() async throws {
        let item = descriptor(.html(url: URL(fileURLWithPath: "/art.html"), fileExtension: "html"))
        let size = CGSize(width: 320, height: 160)
        let started = expectation(description: "Document render started")
        var pending: CheckedContinuation<Void, Never>?
        var renders = 0
        let source = Source()
        source.files[item] = item.url
        source.render = { descriptor, url in
            XCTAssertEqual(descriptor, item)
            XCTAssertEqual(url, item.url)
            renders += 1
            if renders == 1 {
                await withCheckedContinuation {
                    pending = $0
                    started.fulfill()
                }
            }
            return PlayerMediaHTML.Document(html: "<svg/>", viewportSize: size)
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [started], timeout: 2)
        loader.load(.init(item))
        let ready = nextChange(loader, for: item)
        try XCTUnwrap(pending).resume()
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(renders, 1)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected HTML") }
        XCTAssertEqual(page.viewportSize, size)
        XCTAssertEqual(page.html, "<svg/>")
    }

    func testHTMLRenderRejectsAReplacedFileBeforeAvailabilityNotification() async {
        let item = descriptor(.html(url: URL(fileURLWithPath: "/art.html"), fileExtension: "html"))
        let source = Source()
        source.files[item] = item.url
        let replacement = expectation(description: "Rendering the replacement document")
        var renders = 0
        source.render = { [weak source] _, _ in
            renders += 1
            if renders == 1 {
                source?.generation += 1
                return PlayerMediaHTML.Document(html: "stale", viewportSize: nil)
            }
            replacement.fulfill()
            return PlayerMediaHTML.Document(html: "replacement", viewportSize: nil)
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [replacement], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected HTML") }
        XCTAssertEqual(page.html, "replacement")
        XCTAssertEqual(page.revision.generation, source.generation)
        await publish(.becameAvailable, for: item, to: loader)
        guard case let .web(current) = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertEqual(current.id, page.id)
        XCTAssertEqual(renders, 2)
    }

    func testHTMLReplacementAtSamePathSupersedesPendingAndDisplayedDocuments() async throws {
        let item = descriptor(.html(url: URL(fileURLWithPath: "/art.html"), fileExtension: "html"))
        let source = Source()
        source.files[item] = item.url
        let rendering = expectation(description: "Rendering the original document")
        var original: CheckedContinuation<Void, Never>?
        let cancelled = expectation(description: "Original render cancelled")
        source.render = { _, _ in
            await withCheckedContinuation {
                original = $0
                rendering.fulfill()
            }
            XCTAssertTrue(Task.isCancelled)
            cancelled.fulfill()
            return PlayerMediaHTML.Document(html: "stale", viewportSize: nil)
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [rendering], timeout: 2)

        source.generation += 1
        source.render = { _, _ in PlayerMediaHTML.Document(html: "replacement", viewportSize: nil) }
        loader.load(.init(item))
        let ready = nextChange(loader, for: item)
        try XCTUnwrap(original).resume()
        await fulfillment(of: [ready, cancelled], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected HTML") }
        XCTAssertEqual(page.html, "replacement")
        XCTAssertEqual(page.revision.generation, source.generation)

        source.generation += 1
        source.render = { _, _ in PlayerMediaHTML.Document(html: "latest", viewportSize: nil) }
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        await loader.webPageDidFail(page.id)
        guard case let .web(latest) = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertEqual(latest.html, "latest")
        XCTAssertEqual(latest.revision.generation, source.generation)
        XCTAssertNotEqual(latest.id, page.id)
    }

    func testEvictionDuringHTMLRenderReacquiresFileOnceAndIgnoresLateFailure() async throws {
        let item = descriptor(.html(url: URL(fileURLWithPath: "/art.html"), fileExtension: "html"))
        let rendering = expectation(description: "Original render started")
        let fetching = expectation(description: "Replacement file requested")
        let rendered = expectation(description: "Replacement rendered")
        let cancelled = expectation(description: "Original render returned")
        var originalRender: CheckedContinuation<Void, Never>?
        var fileRequest: CheckedContinuation<URL?, Never>?
        var requests = 0
        let source = Source()
        source.files[item] = item.url
        source.render = { _, _ in
            await withCheckedContinuation {
                originalRender = $0
                rendering.fulfill()
            }
            XCTAssertTrue(Task.isCancelled)
            cancelled.fulfill()
            return nil
        }
        source.file = { _ in
            requests += 1
            guard requests == 1 else { return nil }
            return await withCheckedContinuation {
                fileRequest = $0
                fetching.fulfill()
            }
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [rendering], timeout: 2)

        source.files[item] = nil
        source.render = { _, _ in
            rendered.fulfill()
            return PlayerMediaHTML.Document(html: "replacement", viewportSize: nil)
        }
        loader.load(.init(item))
        await fulfillment(of: [fetching], timeout: 2)
        loader.load(.init(item))
        try XCTUnwrap(fileRequest).resume(returning: item.url)
        await fulfillment(of: [rendered], timeout: 2)
        try XCTUnwrap(originalRender).resume()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(requests, 1)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected HTML") }
        XCTAssertEqual(page.html, "replacement")
    }

    func testHTMLRefreshRetriesAfterEvictionAndFailedReacquisition() async throws {
        let item = descriptor(.html(url: URL(fileURLWithPath: "/art.html"), fileExtension: "html"))
        let source = Source()
        source.files[item] = item.url
        let rendering = expectation(description: "Initial HTML render started")
        var original: CheckedContinuation<Void, Never>?
        source.render = { _, _ in
            await withCheckedContinuation {
                original = $0
                rendering.fulfill()
            }
            return nil
        }
        let loader = source.makeLoader()
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [rendering], timeout: 2)
        source.files[item] = nil
        var requests = 0
        source.file = { descriptor in
            requests += 1
            return requests == 1 ? nil : descriptor.url
        }
        loader.load(.init(item), ownsWindow: false)
        try XCTUnwrap(original).resume()
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        XCTAssertEqual(requests, 1)
        guard case .unavailable = loader.content(for: item) else { return XCTFail("Expected protected HTML retry") }

        let rendered = expectation(description: "HTML rendered after reconnecting")
        source.render = { _, _ in
            rendered.fulfill()
            return PlayerMediaHTML.Document(html: "replacement", viewportSize: nil)
        }
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [rendered], timeout: 2)
        XCTAssertEqual(requests, 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected recovered HTML") }
        XCTAssertEqual(page.html, "replacement")
    }

    func testVideoRefreshRetriesAfterEvictionAndFailedReacquisition() async {
        let item = descriptor(.video(url: URL(fileURLWithPath: "/movie.mp4"), fileExtension: "mp4"))
        let source = Source()
        source.files[item] = item.url
        let loader = source.makeLoader()
        loader.load(.init(item), ownsWindow: false)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected cached video") }
        source.files[item] = nil
        await loader.webPageDidFail(first.id)
        let offline = expectation(description: "First video download failed")
        var requests = 0
        source.file = { descriptor in
            requests += 1
            if requests == 1 {
                offline.fulfill()
                return nil
            }
            return descriptor.url
        }
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [offline], timeout: 2)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected offline fallback") }

        source.generation += 1
        loader.load(.init(item), ownsWindow: false)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        XCTAssertEqual(requests, 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected recovered video") }
        XCTAssertNotEqual(page.id, first.id)
        XCTAssertNotEqual(page.revision, first.revision)
        XCTAssertEqual(page.fileURL, item.url)
    }

    func testReactivatingAnOfflineStaticImageRestoresItsFallback() async {
        let item = descriptor(.staticImage(url: URL(string: "https://cdn.lil.org/art.png")!, fileExtension: "png"))
        let loader = Source().makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected fallback") }
        loader.load(.init(item), ownsWindow: false)
        guard case .loading = loader.content(for: item) else { return XCTFail("Expected preview request") }
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Lost fallback on reactivation") }
    }

    func testAsyncImageRetryAndSwitchToDownloadedVideo() async {
        let image = descriptor(.staticImage(url: URL(fileURLWithPath: "/a.png"), fileExtension: "png"))
        let video = descriptor(.video(url: URL(fileURLWithPath: "/b.mp4"), fileExtension: "mp4"))
        let source = Source()
        let loader = source.makeLoader()
        loader.load(.init(image))
        await fulfillment(of: [nextChange(loader, for: image)], timeout: 2)
        guard case .fallback = loader.content(for: image) else { return XCTFail("Expected image fallback") }
        let recovered = UIImage()
        source.image = { _, _ in ImageEntry(image: recovered, variant: .full) }
        loader.load(.init(image))
        await fulfillment(of: [nextChange(loader, for: image)], timeout: 2)
        guard case let .image(loaded) = loader.content(for: image) else { return XCTFail("Expected image") }
        XCTAssertTrue(loaded.image === recovered)

        source.file = { $0.url }
        loader.load(.init(video))
        await fulfillment(of: [nextChange(loader, for: video)], timeout: 2)
        guard case let .web(page) = loader.content(for: video) else { return XCTFail("Expected video") }
        XCTAssertEqual(page.fileURL, video.url)
        guard case .loading = loader.content(for: image) else { return XCTFail("Previous image was retained") }
    }

    func testHTMLReplacementDuringRenderAndOnRefreshKeepsSameGeneration() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("original".utf8).write(to: url)
        let item = descriptor(.html(url: url, fileExtension: "html"))
        let source = Source()
        source.files[item] = url
        source.render = { _, file in
            let html = try? String(contentsOf: file, encoding: .utf8)
            if html == "original" {
                do { try Data("replacement".utf8).write(to: file, options: .atomic) }
                catch { XCTFail("Could not replace HTML: \(error)") }
            }
            return html.map { PlayerMediaHTML.Document(html: $0, viewportSize: nil) }
        }
        let loader = source.makeLoader()
        func expectPage(_ expected: String) async throws {
            loader.load(.init(item))
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if case let .web(page) = loader.content(for: item), page.html == expected { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Expected the current HTML document")
        }
        try await expectPage("replacement")
        try Data("new".utf8).write(to: url, options: .atomic)
        try await expectPage("new")
        XCTAssertTrue(source.discarded.isEmpty)
    }

    func testHTMLRenderKeepsPreparedDocumentAfterSilentEviction() async throws {
        try await checkEvictionAfterHTMLRead(.silent)
    }

    func testHTMLRenderKeepsPreparedDocumentWhenCacheForgetsFile() async throws {
        try await checkEvictionAfterHTMLRead(.unindexed)
    }

    func testHTMLRenderKeepsPreparedDocumentWhenEvictionIsReportedDuringValidation() async throws {
        try await checkEvictionAfterHTMLRead(.notified)
    }

    private enum HTMLEviction {
        case silent, unindexed, notified
    }

    private func checkEvictionAfterHTMLRead(_ eviction: HTMLEviction) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("<html><body>Already read</body></html>".utf8).write(to: url)
        let item = descriptor(.html(url: URL(string: "https://cdn.lil.org/player/sample/0.html")!, fileExtension: "html"))
        let source = Source()
        source.files[item] = url
        source.file = { _ in XCTFail("Unexpected download"); return nil }
        let loader = source.makeLoader { file in
            source.files[item] == file ? source.generation : nil
        }
        var reads = 0
        source.render = { [weak source, weak loader] descriptor, file in
            reads += 1
            let document = await PlayerMediaHTML.renderDocument(at: file, baseURL: descriptor.url.absoluteString)
            if reads == 1 {
                XCTAssertNotNil(document)
                do { try FileManager.default.removeItem(at: file) }
                catch { XCTFail(error.localizedDescription) }
                if eviction != .silent { source?.files[descriptor] = nil }
                if eviction == .notified {
                    source?.onKnownFile = {
                        source?.onKnownFile = nil
                        let notification = Notification(
                            name: .downloadableMediaCacheFileAvailabilityDidChange,
                            object: DownloadableMediaCacheFileAvailabilityChange.becameUnavailable
                        )
                        loader?.handleFileAvailabilityChange(notification, cache: .shared)
                    }
                }
            }
            return document
        }
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        XCTAssertEqual(loader.fileAvailabilityGeneration, eviction == .notified ? 1 : 0)
        XCTAssertEqual(reads, 1)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Lost the prepared document") }
        XCTAssertTrue(page.html.contains("Already read"))
        XCTAssertTrue(source.discarded.isEmpty)
    }

    func testHTMLRefreshKeepsPresentedPageAfterSilentEvictionUntilReplacement() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("original".utf8).write(to: url)
        let item = descriptor(.html(url: url, fileExtension: "html"))
        let source = Source()
        source.files[item] = url
        source.file = { _ in XCTFail("Unexpected download"); return nil }
        source.render = { _, file in
            let html = try? String(contentsOf: file, encoding: .utf8)
            return html.map { PlayerMediaHTML.Document(html: $0, viewportSize: nil) }
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(original) = loader.content(for: item) else { return XCTFail("Missing original") }
        loader.webPageDidPresent(original.id)

        try FileManager.default.removeItem(at: url)
        let checked = expectation(description: "Validated metadata against the stale index")
        loader.load(.init(item))
        source.onKnownFile = { [weak source] in
            source?.onKnownFile = nil
            checked.fulfill()
        }
        await fulfillment(of: [checked], timeout: 2)
        guard case let .web(active) = loader.content(for: item) else { return XCTFail("Eviction hid the artwork") }
        XCTAssertEqual(active.id, original.id)

        try Data("replacement".utf8).write(to: url, options: .atomic)
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        try await waitForHTMLRetry(loader, for: item)
        guard case let .web(current) = loader.content(for: item) else { return XCTFail("Missing replacement") }
        XCTAssertNotEqual(current.id, original.id)
        XCTAssertEqual(current.html, "replacement")
        XCTAssertTrue(source.discarded.isEmpty)
    }

    func testUnreadableHTMLRetryPreservesAtomicReplacement() async throws {
        try await checkHTMLRetry(cacheChange: .replace)
    }

    func testStaleHTMLFailureCannotCancelPendingReplacementCheck() async throws {
        try await checkStaleHTMLFailure(.media(), refreshing: true)
    }

    func testHTMLNavigationFailureRecognizesReplacementBeforeRefresh() async throws {
        try await checkStaleHTMLFailure(.navigation, refreshing: false)
    }

    private func checkStaleHTMLFailure(_ failure: PlayerMediaLoader.Failure, refreshing: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("original".utf8).write(to: url)
        let item = descriptor(.html(url: url, fileExtension: "html"))
        let source = Source()
        source.files[item] = url
        source.file = { _ in XCTFail("Unexpected download"); return nil }
        source.render = { _, file in
            let html = try? String(contentsOf: file, encoding: .utf8)
            return html.map { PlayerMediaHTML.Document(html: $0, viewportSize: nil) }
        }
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(original) = loader.content(for: item) else { return XCTFail("Missing original") }

        try Data("replacement".utf8).write(to: url, options: .atomic)
        if refreshing { loader.load(.init(item)) }
        await loader.webPageDidFail(original.id, failure: failure)
        if case .loading = loader.content(for: item) {
            await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        }
        guard case let .web(current) = loader.content(for: item) else { return XCTFail("Lost replacement") }
        XCTAssertEqual(current.revision, original.revision)
        XCTAssertNotEqual(current.id, original.id)
        XCTAssertEqual(current.html, "replacement")
        XCTAssertTrue(source.discarded.isEmpty)

        loader.load(.init(item))
        await loader.webPageDidFail(current.id, failure: failure)
        guard case .unavailable = loader.content(for: item) else { return XCTFail("Ignored current failure") }
    }

    func testHTMLPresentationRetryPreservesAtomicReplacement() async throws {
        try await checkHTMLRetry(failure: .media(), cacheChange: .replace)
    }

    func testHTMLNavigationRetryReusesCachedDocument() async throws {
        try await checkHTMLRetry(failure: .navigation)
    }

    func testHTMLNavigationRetryReacquiresEvictedDocumentOnFirstTap() async throws {
        try await checkHTMLRetry(failure: .navigation, cacheChange: .evict)
    }

    func testHTMLNavigationRetrySurvivesImmediateRefreshAfterEviction() async throws {
        try await checkHTMLRetry(failure: .navigation, cacheChange: .evict, refreshAfterRetry: true)
    }

    func testBlankHTMLRetryDownloadsReplacement() async throws {
        try await checkHTMLRetry()
    }

    private enum HTMLCacheChange {
        case none, replace, evict
    }

    private func checkHTMLRetry(
        failure: PlayerMediaLoader.Failure? = nil, cacheChange: HTMLCacheChange = .none,
        refreshAfterRetry: Bool = false
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = DownloadableMediaCacheLayout(
            cacheRoot: root.appendingPathComponent("cache"), stagingRoot: root.appendingPathComponent("staging")
        )
        let remote = Data("<html><body>download</body></html>".utf8)
        let downloader = ImageDownloader(remote)
        let cache = DownloadableMediaCache(layout: layout, downloader: downloader, notificationCenter: NotificationCenter())
        defer { cache.cancelAllDownloads() }
        let item = descriptor(.html(url: URL(string: "https://cdn.lil.org/player/sample/0.html")!, fileExtension: "html"))
        let location = layout.location(for: item)
        let url = location.mediaURL
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        let original = Data((failure == nil ? " \n\t " : "<html><body>original</body></html>").utf8)
        try original.write(to: url)
        let known = await cache.existingFileURL(for: item)
        XCTAssertEqual(known, url)
        let generation = try XCTUnwrap(cache.fileGeneration(for: url))
        let loader = PlayerMediaLoader(dependencies: .live(cache: cache))
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        if let failure {
            guard case let .web(page) = loader.content(for: item) else { return XCTFail("Missing original document") }
            await loader.webPageDidFail(page.id, failure: failure)
        }
        guard case let .unavailable(attempt) = loader.content(for: item) else { return XCTFail("Expected HTML retry") }
        let expected: Data
        switch cacheChange {
        case .none:
            expected = failure == nil ? remote : original
        case .replace:
            let replacement = Data("<html><body>valid local replacement</body></html>".utf8)
            try replacement.write(to: url, options: .atomic)
            let refreshed = await cache.existingFileURL(for: item)
            XCTAssertEqual(refreshed, url)
            XCTAssertEqual(cache.fileGeneration(for: url), generation)
            expected = replacement
        case .evict:
            try FileManager.default.removeItem(at: url)
            XCTAssertEqual(cache.knownLocalFileURL(for: item), url)
            expected = remote
        }
        loader.retry(attempt)
        if refreshAfterRetry { loader.load(.init(item)) }
        try await waitForHTMLRetry(loader, for: item)
        guard case .web = loader.content(for: item) else { return XCTFail("Retry failed to render HTML") }
        let requests = await downloader.requests
        XCTAssertEqual(requests, expected == remote ? 1 : 0)
        XCTAssertEqual(try Data(contentsOf: url), expected)
    }

    private func waitForHTMLRetry(_ loader: PlayerMediaLoader, for item: Descriptor) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while case .loading = loader.content(for: item), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testProtectedHTMLRetryRejectsOldActionsAndDiscardsOnlyTheUnreadableRevision() async throws {
        let item = descriptor(.html(url: URL(fileURLWithPath: "/art.html"), fileExtension: "html"))
        let source = Source()
        let loader = source.makeLoader()
        loader.load(.init(item))
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .unavailable(first) = loader.content(for: item) else { return XCTFail("Expected download retry") }
        XCTAssertNil(loader.fallback(for: item))

        source.files[item] = item.url
        source.file = { $0.url }
        loader.retry(first)
        try await waitForHTMLRetry(loader, for: item)
        guard case let .unavailable(second) = loader.content(for: item) else { return XCTFail("Expected render retry") }
        loader.retry(first)
        guard case let .unavailable(current) = loader.content(for: item) else { return XCTFail("Lost the current retry") }
        XCTAssertEqual(current, second)
        XCTAssertTrue(source.discarded.isEmpty)

        let ready = expectation(description: "Replacement rendered")
        source.generation += 1
        source.render = { _, _ in
            ready.fulfill()
            return PlayerMediaHTML.Document(html: "ready", viewportSize: nil)
        }
        loader.retry(second)
        loader.retry(second)
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(source.discarded.map(\.revision), [.init(url: item.url, generation: 0)])
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected retry to succeed") }
        XCTAssertEqual(page.html, "ready")
    }
}
