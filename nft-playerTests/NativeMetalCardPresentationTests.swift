import AppKit
import MetalKit
import XCTest
@testable import NFT_Player

nonisolated final class NativeMetalCardPresentationTests: XCTestCase {
    @MainActor
    func testFirstFrameSurvivesDetachingAndReattachingTheSameCard() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: url) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.setColor(.orange, atX: 4, y: 4)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        let face = NativeMetalCardAssetURL(
            asset: .init(role: .face, relativePath: url.lastPathComponent), url: url, generationID: UUID()
        )
        let loader = NativeMetalCardRendererAssetLoader(
            loadFace: { _, _ in face },
            loadEffectAssets: { _, _ in nil },
            prefetch: { _, _, _ in },
            cancelPrefetchDownloads: { _ in },
            invalidateAsset: { _, _ in XCTFail("Failed to load the test texture") }
        )
        let bounds = NSRect(x: 0, y: 0, width: 240, height: 320)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = try XCTUnwrap(window.contentView)
        let card = NativeMetalCardView(frame: host.bounds, assetLoader: loader)
        host.addSubview(card)
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let presented = expectation(description: "The reattached card presents its first frame")
        presented.assertForOverFulfill = true
        card.display(tokenId: "1", renderKind: .cardNft2)
        card.whenContentPresented { presented.fulfill() }
        card.removeFromSuperview()
        host.addSubview(card)
        await fulfillment(of: [presented], timeout: 5)
        card.stop()
    }
}
