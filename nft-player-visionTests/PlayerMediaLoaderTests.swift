import Observation
import UIKit
import XCTest
@testable import nft_player_vision

nonisolated final class PlayerMediaLoaderTests: XCTestCase {}

@MainActor
extension PlayerMediaLoaderTests {
    private typealias Descriptor = PlayerMediaLoader.Descriptor
    private typealias ImageEntry = DownloadableMediaImageEntry

    private func descriptor(_ media: GeneratedTokenMedia) -> Descriptor {
        Descriptor(collectionId: "sample", tokenId: media.url.lastPathComponent, tokenIndex: 0, media: media)
    }

    @MainActor
    private final class Source {
        var cachedImage: ImageEntry?
        var latePreview: ImageEntry?
        var files = [Descriptor: URL]()
        var image: (Descriptor, DownloadableMediaImageDecodeVariant) async -> ImageEntry? = { _, _ in nil }
        var file: (Descriptor) async -> URL? = { _ in nil }
        var render: (Descriptor, URL) async -> DownloadableTokenHTMLDocument? = { _, _ in nil }

        func makeLoader() -> PlayerMediaLoader {
            PlayerMediaLoader(dependencies: .init(
                cachedImage: { _ in self.cachedImage },
                image: { descriptor, variant, onPreview in
                    if let preview = self.latePreview { onPreview?(preview) }
                    return await self.image(descriptor, variant)
                },
                knownFile: { self.files[$0] },
                file: { await self.file($0) },
                renderDocument: { await self.render($0, $1) }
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
        loader.load(item, ownsWindow: false)
        source.cachedImage = nil
        loader.load(item)
        loader.load(item)
        guard case let .image(first) = loader.content(for: item) else { return XCTFail("Expected preview") }
        XCTAssertTrue(first.image === preview.image)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        source.cachedImage = preview
        loader.load(item, ownsWindow: false)
        loader.load(item)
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
        loader.load(item)
        await fulfillment(of: [attempted], timeout: 2)
        guard case let .image(retained) = loader.content(for: item) else { return XCTFail("Lost preview") }
        XCTAssertTrue(retained.image === preview.image)

        let full = ImageEntry(image: UIImage(), variant: .full)
        source.cachedImage = full
        loader.load(item)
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
        loader.load(item, ownsWindow: false)
        await fulfillment(of: [started], timeout: 2)
        loader.load(item)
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
        loader.load(item)
        await fulfillment(of: [started], timeout: 2)
        source.cachedImage = nil
        loader.load(item, ownsWindow: false)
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
        loader.load(item)
        await fulfillment(of: [started], timeout: 2)
        loader.reset()
        let replacement = UIImage()
        source.cachedImage = ImageEntry(image: replacement, variant: .full)
        loader.load(item)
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
        loader.load(item)
        await fulfillment(of: [started], timeout: 2)
        source.files[item] = item.url
        loader.load(item)
        try XCTUnwrap(pending).resume(returning: nil)
        await fulfillment(of: [completed], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected video") }
        XCTAssertEqual(page.html, DownloadableTokenHTML.createVideoHTML(videoURL: item.url.absoluteString))
    }

    func testAdjacentImageRefreshRejectsOldWebFailuresAndAllowsRetry() {
        let item = descriptor(.animatedImage(url: URL(fileURLWithPath: "/a.svg"), fileExtension: "svg"))
        let next = descriptor(.staticImage(url: URL(fileURLWithPath: "/b.png"), fileExtension: "png"))
        let source = Source()
        source.files[item] = item.url
        let loader = source.makeLoader()
        loader.load(item, adjacentImage: next)
        guard case let .web(first) = loader.content(for: item) else { return XCTFail("Expected SVG") }
        XCTAssertNil(first.nextImageURL)
        source.files[next] = next.url
        loader.refreshAdjacentImage()
        loader.webPageDidFail(first.id)
        guard case let .web(updated) = loader.content(for: item) else { return XCTFail("Expected refreshed SVG") }
        XCTAssertEqual(updated.html, DownloadableTokenHTML.createImageHTML(
            imageURL: item.url.absoluteString, nextImageURL: next.url.absoluteString
        ))
        loader.webPageDidFail(updated.id)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected fallback") }
        loader.load(item)
        guard case let .web(retry) = loader.content(for: item) else { return XCTFail("Expected retry") }
        XCTAssertNil(retry.nextImageURL)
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
            return DownloadableTokenHTMLDocument(html: "<svg/>", viewportSize: size)
        }
        let loader = source.makeLoader()
        loader.load(item)
        await fulfillment(of: [started], timeout: 2)
        loader.load(item)
        let ready = nextChange(loader, for: item)
        try XCTUnwrap(pending).resume()
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(renders, 1)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected HTML") }
        XCTAssertEqual(page.viewportSize, size)
        XCTAssertEqual(page.html, "<svg/>")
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
        loader.load(item)
        await fulfillment(of: [rendering], timeout: 2)

        source.files[item] = nil
        source.render = { _, _ in
            rendered.fulfill()
            return DownloadableTokenHTMLDocument(html: "replacement", viewportSize: nil)
        }
        loader.load(item)
        await fulfillment(of: [fetching], timeout: 2)
        loader.load(item)
        try XCTUnwrap(fileRequest).resume(returning: item.url)
        await fulfillment(of: [rendered], timeout: 2)
        try XCTUnwrap(originalRender).resume()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(requests, 1)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected HTML") }
        XCTAssertEqual(page.html, "replacement")
    }

    func testAsyncImageRetryAndSwitchToDownloadedVideo() async {
        let image = descriptor(.staticImage(url: URL(fileURLWithPath: "/a.png"), fileExtension: "png"))
        let video = descriptor(.video(url: URL(fileURLWithPath: "/b.mp4"), fileExtension: "mp4"))
        let source = Source()
        let loader = source.makeLoader()
        loader.load(image)
        await fulfillment(of: [nextChange(loader, for: image)], timeout: 2)
        guard case .fallback = loader.content(for: image) else { return XCTFail("Expected image fallback") }
        let recovered = UIImage()
        source.image = { _, _ in ImageEntry(image: recovered, variant: .full) }
        loader.load(image)
        await fulfillment(of: [nextChange(loader, for: image)], timeout: 2)
        guard case let .image(loaded) = loader.content(for: image) else { return XCTFail("Expected image") }
        XCTAssertTrue(loaded.image === recovered)

        source.file = { $0.url }
        loader.load(video)
        await fulfillment(of: [nextChange(loader, for: video)], timeout: 2)
        guard case let .web(page) = loader.content(for: video) else { return XCTFail("Expected video") }
        XCTAssertEqual(page.fileURL, video.url)
        guard case .loading = loader.content(for: image) else { return XCTFail("Previous image was retained") }
    }

    func testFailedFileAndDocumentFallbackCanRecover() async {
        let item = descriptor(.html(url: URL(fileURLWithPath: "/art.html"), fileExtension: "html"))
        let source = Source()
        let loader = source.makeLoader()
        loader.load(item)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected download fallback") }

        source.files[item] = item.url
        loader.load(item)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case .fallback = loader.content(for: item) else { return XCTFail("Expected render fallback") }

        source.render = { _, _ in DownloadableTokenHTMLDocument(html: "ready", viewportSize: nil) }
        loader.load(item)
        await fulfillment(of: [nextChange(loader, for: item)], timeout: 2)
        guard case let .web(page) = loader.content(for: item) else { return XCTFail("Expected retry to succeed") }
        XCTAssertEqual(page.html, "ready")
    }
}
