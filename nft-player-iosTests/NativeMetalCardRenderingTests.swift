import MetalKit
import os
import UIKit
import XCTest
@testable import nft_player_ios

nonisolated final class NativeMetalCardRenderingTests: XCTestCase {
    func testMotionAccumulatesAgainstLastDrawnState() {
        let drawn = NativeMetalCardInteractionState(effectOpacity: 0.99)
        XCTAssertTrue(drawn.needsRedraw(since: nil))
        XCTAssertFalse(drawn.needsRedraw(since: drawn))

        var sample = drawn
        sample.pointer.x += 0.0006
        sample.background.y -= 0.0002
        sample.pointerFromCenter += 0.002
        XCTAssertFalse(sample.needsRedraw(since: drawn))

        sample.pointer.x += 0.0006
        XCTAssertTrue(sample.needsRedraw(since: drawn))
        sample = drawn
        sample.background.y += 0.001
        XCTAssertTrue(sample.needsRedraw(since: drawn))
        sample = drawn
        sample.pointerFromCenter += 0.01
        XCTAssertTrue(sample.needsRedraw(since: drawn))
        sample = drawn
        sample.effectOpacity = 0
        XCTAssertTrue(sample.needsRedraw(since: drawn))
    }

    func testFailedStationaryFrameRetriesOnceThenWaitsForAnotherSample() {
        let still = NativeMetalCardInteractionState(effectOpacity: 0.99)
        for rendersEffect in [false, true] {
            var frames = NativeMetalCardFrameState()
            let first = frames.submit(still)
            XCTAssertFalse(frames.needsRedraw(still, rendersEffect: rendersEffect))
            XCTAssertTrue(frames.shouldRetryAfterFailure(first))
            XCTAssertTrue(frames.needsRedraw(still, rendersEffect: rendersEffect))

            let retry = frames.submit(still)
            XCTAssertFalse(frames.shouldRetryAfterFailure(retry))
            XCTAssertTrue(frames.needsRedraw(still, rendersEffect: rendersEffect))
            let next = frames.submit(still)
            XCTAssertFalse(frames.needsRedraw(still, rendersEffect: rendersEffect))
            XCTAssertTrue(frames.shouldRetryAfterFailure(next))
        }
    }

    func testSupersededFailuresCannotInvalidateNewerFramesOrContent() {
        var frames = NativeMetalCardFrameState()
        let still = NativeMetalCardInteractionState(effectOpacity: 0.99)
        let preview = frames.submit(still)
        frames.invalidate()
        XCTAssertFalse(frames.shouldRetryAfterFailure(preview))
        let effects = frames.submit(still)
        let resized = frames.submit(still)
        XCTAssertFalse(frames.shouldRetryAfterFailure(effects))
        XCTAssertFalse(frames.needsRedraw(still, rendersEffect: true))
        XCTAssertTrue(frames.shouldRetryAfterFailure(resized))
        frames.invalidate()
        let replacement = frames.submit(still)
        XCTAssertFalse(frames.shouldRetryAfterFailure(resized))
        XCTAssertFalse(frames.needsRedraw(still, rendersEffect: true))
        XCTAssertTrue(frames.shouldRetryAfterFailure(replacement))
    }

    @MainActor
    func testFailedClearRetriesWithoutReportingContentWhileFaceIsUnavailable() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal is unavailable")
        }
        let loader = NativeMetalCardRendererAssetLoader(
            loadFace: { _, _ in nil },
            loadEffectAssets: { _, _ in nil },
            prefetch: { _, _, _ in },
            cancelPrefetchDownloads: { _ in },
            invalidateAsset: { _, _ in }
        )
        let logger = Logger(subsystem: "org.lil.nft-player.tests", category: "NativeMetalCard")
        let renderer = try XCTUnwrap(NativeMetalCardRendererCore(device: device, logger: logger, assetLoader: loader))
        let view = MTKView(frame: .zero, device: device)
        let still = NativeMetalCardInteractionState()
        let retry = expectation(description: "Retried the failed clear")
        let draw: @MainActor () -> Void = { [weak renderer] in
            renderer?.draw(in: view, cardRect: .zero, cardScale: .zero, interactionState: still) {
                XCTFail("Clearing a card cannot report a content frame")
            }
        }
        renderer.requestDraw = {
            retry.fulfill()
            draw()
        }
        renderer.display(tokenID: 1, renderKind: .cardNft2)
        XCTAssertTrue(renderer.needsInteractionRedraw(still))
        draw()
        await fulfillment(of: [retry], timeout: 2)
        for _ in 0..<100 where !renderer.needsInteractionRedraw(still) { await Task.yield() }
        XCTAssertNil(renderer.textures)
        XCTAssertTrue(renderer.needsInteractionRedraw(still))
    }

    @MainActor
    func testPagesReuseTexturesAndRespectGenerationsAndMipmaps() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal is unavailable")
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: url) }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
            UIColor.purple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        try png.write(to: url)
        let face = NativeMetalCardAssetURL(
            asset: .init(role: .face, relativePath: url.lastPathComponent),
            url: url,
            generationID: UUID()
        )
        let replacement = NativeMetalCardAssetURL(asset: face.asset, url: url, generationID: UUID())
        let effects = NativeMetalCardAssetURLs(
            renderKind: .cardNft2,
            tokenID: 1,
            foil: face,
            textureMask: face,
            grain: face,
            glitter: face
        )
        let loader = NativeMetalCardRendererAssetLoader(
            loadFace: { _, tokenID in tokenID == 1 ? face : replacement },
            loadEffectAssets: { _, _ in effects },
            prefetch: { _, _, _ in },
            cancelPrefetchDownloads: { _ in },
            invalidateAsset: { _, _ in XCTFail("Unexpected texture load failure") }
        )
        let logger = Logger(subsystem: "org.lil.nft-player.tests", category: "NativeMetalCard")
        let first = try XCTUnwrap(NativeMetalCardRendererCore(device: device, logger: logger, assetLoader: loader))
        let second = try XCTUnwrap(NativeMetalCardRendererCore(device: device, logger: logger, assetLoader: loader))
        let facesReady = expectation(description: "Each page reports its own face")
        facesReady.expectedFulfillmentCount = 2
        let effectsReady = expectation(description: "Both pages receive effects")
        effectsReady.expectedFulfillmentCount = 2

        first.display(tokenID: 4, renderKind: .cardNft2) {
            XCTFail("Superseded content should not become ready")
        }
        for page in [first, second] {
            page.requestDraw = { [weak page] in
                if page?.textures?.rendersEffect == true {
                    effectsReady.fulfill()
                }
            }
            page.display(tokenID: 1, renderKind: .cardNft2) {
                facesReady.fulfill()
            }
        }
        await fulfillment(of: [facesReady, effectsReady], timeout: 5)
        let a = try XCTUnwrap(first.textures)
        let b = try XCTUnwrap(second.textures)
        XCTAssertTrue(a.face === b.face)
        XCTAssertTrue(a.foil === b.foil)
        XCTAssertTrue(a.textureMask === b.textureMask)
        XCTAssertTrue(a.grain === b.grain)
        XCTAssertTrue(a.glitter === b.glitter)
        XCTAssertEqual(a.maskUsesAlpha, b.maskUsesAlpha)
        XCTAssertFalse(a.face === a.foil)
        XCTAssertEqual(a.face.mipmapLevelCount, 1)
        XCTAssertGreaterThan(a.foil.mipmapLevelCount, 1)

        first.requestDraw = nil
        let replacementReady = expectation(description: "Replacement face is ready")
        first.display(tokenID: 4, renderKind: .cardNft2) {
            replacementReady.fulfill()
        }
        await fulfillment(of: [replacementReady], timeout: 5)
        let updated = try XCTUnwrap(first.textures)
        XCTAssertFalse(updated.face === a.face)
        XCTAssertTrue(second.textures?.face === b.face)
    }
}
