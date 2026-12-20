import AppKit
import AVFoundation
import WebKit
import XCTest
@testable import NFT_Player

@MainActor
extension MacHTMLDownloadRetryTests {
    private enum VideoScenario {
        case reopen, failure, stall, resume
    }

    func testVideoKeepsPlayingAfterDownloadAndReopensFromCache() async throws {
        try await verifyVideoRecovery(.reopen)
    }

    func testVideoUsesRecoveredFileIfPlaybackFails() async throws {
        try await verifyVideoRecovery(.failure)
    }

    func testVideoUsesRecoveredFileAfterSustainedBufferingWithoutError() async throws {
        try await verifyVideoRecovery(.stall)
    }

    func testVideoKeepsRemotePlaybackWhenBufferingResolves() async throws {
        try await verifyVideoRecovery(.resume)
    }

    private func verifyVideoRecovery(_ scenario: VideoScenario) async throws {
        let video = try await Self.makeSquareVideo()
        let url = try XCTUnwrap(URL(string: "data:video/mp4;base64,\(video.base64EncodedString())"))
        let (gate, release) = AsyncStream<Void>.makeStream()
        let downloader = ArtworkFixtureDownloader(failures: [nil], artwork: video, successGate: gate)
        let (media, cache, cleanup) = makeFixture(downloader: downloader)
        defer {
            release.finish()
            cleanup()
        }
        let descriptor = CollectionCatalogDownloadableMediaDescriptor(
            collectionId: "local-video", tokenId: "1", tokenIndex: 0,
            media: .video(url: url, fileExtension: "mp4")
        )
        let token = GeneratedToken(
            fullCollectionId: "", collectionName: "", address: "", id: "1",
            content: .downloadable(descriptor), displayName: "1", displayTokenId: "1", url: nil
        )
        media.render(token, mode: .transitionDestination, downloadableMediaWindow: nil, adjacentDescriptor: nil)
        media.layoutSubtreeIfNeeded()
        let cover = try XCTUnwrap(descendants(media).compactMap { $0 as? MacPlayerCardTransitionCanvas }.first)
        try await waitUntil { cover.superview == nil }
        let web = try XCTUnwrap(descendants(media).compactMap { $0 as? PlayerWebView }.first)
        let playing = "tokenVideo.loop && !tokenVideo.paused && tokenVideo.readyState >= 2 && tokenVideo.currentTime > 0"
        try await waitUntil { (try? await web.evaluateJavaScript(playing)) as? Bool == true }
        let source = try await web.evaluateJavaScript("window.playingVideo = tokenVideo; tokenVideo.getAttribute('src')")
        XCTAssertEqual(source as? String, url.absoluteString)

        let window = PlayerDownloadableMediaWindow(
            currentDescriptor: descriptor, descriptors: [descriptor], decodedDescriptors: [], adjacentDescriptor: nil
        )
        media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: nil)
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)
        try await waitUntil { await downloader.requests >= 2 }
        XCTAssertNil(cache.knownLocalFileURL(for: descriptor))
        release.finish()
        try await waitUntil {
            guard cache.knownLocalFileURL(for: descriptor) != nil,
                  let frame = media.displayedMediaFrameInWindow else { return false }
            return frame.width > 0 && abs(frame.width - frame.height) < 1
        }
        let frame = try XCTUnwrap(media.displayedMediaFrameInWindow)
        XCTAssertEqual(frame.width, min(media.bounds.width, media.bounds.height), accuracy: 1)
        let file = try XCTUnwrap(cache.knownLocalFileURL(for: descriptor))
        _ = try await web.evaluateJavaScript("window.timeAtRecovery = tokenVideo.currentTime")
        try await waitUntil {
            let current = try? await web.evaluateJavaScript("""
                window.playingVideo === tokenVideo && tokenVideo.currentTime !== window.timeAtRecovery && \(playing)
                  && tokenVideo.getAttribute('src')
                """)
            return current as? String == url.absoluteString
        }
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)

        switch scenario {
        case .failure:
            _ = try await web.evaluateJavaScript("tokenVideo.src = 'data:video/mp4;base64,AAAA'; true")
        case .stall, .resume:
            let buffering = try await web.callAsyncJavaScript("""
                if (!tokenVideo.paused) {
                    await new Promise(resolve => {
                        tokenVideo.addEventListener('pause', resolve, { once: true });
                        tokenVideo.pause();
                    });
                }
                Object.defineProperties(tokenVideo, {
                    paused: { configurable: true, value: false },
                    currentTime: { configurable: true, value: 0.75 },
                    readyState: { configurable: true, value: HTMLMediaElement.HAVE_CURRENT_DATA }
                });
                tokenVideo.dispatchEvent(new Event('waiting'));
                return !tokenVideo.error && !tokenVideo.paused && tokenVideo.readyState === 2;
                """, contentWorld: .page)
            XCTAssertEqual(buffering as? Bool, true)
            if scenario == .resume {
                _ = try await web.callAsyncJavaScript("""
                    delete tokenVideo.paused;
                    delete tokenVideo.currentTime;
                    delete tokenVideo.readyState;
                    await tokenVideo.play();
                    return true;
                    """, contentWorld: .page)
                try await Task.sleep(for: .milliseconds(2300))
                try await waitUntil {
                    let resumed = try? await web.evaluateJavaScript("window.playingVideo === tokenVideo && \(playing)")
                    return resumed as? Bool == true
                }
                return
            }
        case .reopen:
            media.suspendContent()
            media.render(token, mode: .active, downloadableMediaWindow: window, adjacentDescriptor: nil)
            media.layoutSubtreeIfNeeded()
        }
        try await waitUntil {
            guard !web.isLoading, !web.isHiddenOrHasHiddenAncestor else { return false }
            let local = try? await web.evaluateJavaScript("\(playing) && tokenVideo.getAttribute('src')")
            return local as? String == file.absoluteString
        }
        if scenario == .stall {
            let time = try await web.evaluateJavaScript("tokenVideo.currentTime")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(time as? Double), 0.75)
        }
        let requests = await downloader.requests
        XCTAssertEqual(requests, 2)
    }

    @concurrent
    nonisolated static func makeSquareVideo() async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA), size: .init(width: 64, height: 64)
        )
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for index in 0..<12 {
            var frame = try CVMutablePixelBuffer(attributes)
            frame.accessUnsafeMutableRawPlaneBytes { planes in
                let color: UInt32 = index < 6 ? 0xff357fbd : 0xffe56525
                _ = planes[0].bytes.initializeMemory(as: UInt32.self, repeating: color)
            }
            try await receiver.append(CVReadOnlyPixelBuffer(frame), with: CMTime(value: Int64(index), timescale: 6))
        }
        receiver.finish()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        return try Data(contentsOf: url)
    }
}
