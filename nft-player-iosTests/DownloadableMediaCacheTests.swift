import Foundation
#if DEBUG
@_spi(Testing) @testable import PlayerMediaCache
#else
@_spi(Testing) import PlayerMediaCache
#endif
import PlayerMedia
import UIKit
import XCTest
@testable import nft_player_ios

nonisolated final class DownloadableMediaCacheTests: MediaCacheTestCase {}

@MainActor
extension DownloadableMediaCacheTests {
#if DEBUG
    private func playerWindow(for item: PlayerMediaDescriptor) throws -> PlayerDownloadableMediaWindow {
        try XCTUnwrap(PlayerMediaWindowBuilder { _, _ in item }.makeWindow(
            context: .init(collectionId: item.collectionId, tokenIndex: 0, tokenCount: 1),
            direction: .forward, capacity: .limited
        ))
    }

    func playerGIFWindow() throws -> PlayerDownloadableMediaWindow {
        try playerWindow(for: makeAnimatedDescriptor(name: "motion", collectionId: "web", tokenIndex: 0))
    }

    func gifData() throws -> Data {
        try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="))
    }

    func playerVideoWindow() throws -> PlayerDownloadableMediaWindow {
        try playerWindow(for: PlayerMediaDescriptor(
            collectionId: "web", tokenId: "0", tokenIndex: 0,
            media: .video(url: URL(string: "https://cdn.lil.org/player/test/0.mp4")!, fileExtension: "mp4")
        ))
    }

    func playerHTMLWindow() throws -> PlayerDownloadableMediaWindow {
        try playerWindow(for: PlayerMediaDescriptor(
            collectionId: "web", tokenId: "0", tokenIndex: 0,
            media: .html(url: URL(string: "https://cdn.lil.org/player/test/0.html")!, fileExtension: "html")
        ))
    }

    func indexMediaFile(
        for item: PlayerMediaDescriptor, in fixture: ControlledCacheFixture, data: Data = Data([0])
    ) async throws -> URL {
        let location = fixture.layout.location(for: item)
        try FileManager.default.createDirectory(at: location.collectionDirectoryURL, withIntermediateDirectories: true)
        try data.write(to: location.mediaURL)
        let indexed = await fixture.cache.existingFileURL(for: item)
        XCTAssertEqual(indexed, location.mediaURL)
        return location.mediaURL
    }

    func mediaPlayer(
        cache: DownloadableMediaCache, renderer: PageMediaRendererSpy,
        fileVersion: @escaping (URL, PlayerMediaDescriptor) async -> PlayerMediaFileVersion = PlayerMediaFileVersion.load
    ) -> PlayerPageMediaCoordinator {
        PlayerPageMediaCoordinator(
            renderer: renderer,
            dependencies: .init(
                thumbnailDescriptor: { _ in nil }, cachedImage: { _ in nil },
                image: { _, _ in nil }, imageSize: { _ in nil },
                media: .live(cache: cache, fitsHTMLToViewport: false, fileVersion: fileVersion)
            ),
            onContentMetrics: { _, _ in }, hasActiveZoomTransform: { false }
        )
    }

    func visibleViews(in parent: UIView) -> [UIView] {
        parent.subviews.filter { !$0.isHidden && $0.alpha > 0 }.flatMap { [$0] + visibleViews(in: $0) }
    }
#endif

    func testImageDecoderHonorsGenerationInvalidation() async throws {
        let rootURL = try makeMediaCacheTestDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("image.png")
        let image = makeImage(.purple)
        try XCTUnwrap(image.pngData()).write(to: fileURL)
        let decoder = DownloadableMediaImageDecoder()

        let decoded = await decoder.decode(
            at: fileURL,
            generation: DownloadableMediaImageDecodeGeneration()
        )
        let invalidatedGeneration = DownloadableMediaImageDecodeGeneration()
        invalidatedGeneration.invalidate()
        let invalidated = await decoder.decode(
            at: fileURL,
            generation: invalidatedGeneration
        )

        XCTAssertNotNil(decoded?.image)
        XCTAssertNil(invalidated)
    }
}
