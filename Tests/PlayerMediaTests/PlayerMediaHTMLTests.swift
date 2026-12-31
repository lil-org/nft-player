import Foundation
import PlayerMedia
import XCTest

final class PlayerMediaHTMLTests: XCTestCase {
    @MainActor
    func testBlankDocumentsAreRejectedBeforeInsertingBaseURL() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for source in ["", " \t\r\n", "\u{2003}\u{00a0}", "\u{FEFF}\n"] {
            try Data(source.utf8).write(to: file)
            let document = await PlayerMediaHTML.renderDocument(at: file, baseURL: "https://cdn.lil.org/art/")
            XCTAssertNil(document, source)
        }
        try Data("  <svg/>\n".utf8).write(to: file)
        let valid = await PlayerMediaHTML.renderDocument(at: file, baseURL: "https://cdn.lil.org/art/")
        XCTAssertNotNil(valid)
    }

    func testFallbackElementsMatchPresentationProbes() {
        let url = URL(string: "https://cdn.lil.org/artwork")!
        let media: [(PlayerMediaDescriptor.Media, String)] = [
            (.staticImage(url: url, fileExtension: "png"), "img"),
            (.animatedImage(url: url, fileExtension: "gif"), "img"),
            (.video(url: url, fileExtension: "mp4"), "video"),
            (.html(url: url, fileExtension: "html"), "iframe")
        ]
        for (source, tag) in media {
            let item = PlayerMediaDescriptor(collectionId: "art", tokenId: "1", tokenIndex: 0, media: source)
            let page = PlayerMediaSelection(item)
            let html = page.fallbackHTML
            let id = page.mediaKind.elementID
            XCTAssertTrue(html.contains("<\(tag) id=\"\(id)\""))
            if page.mediaKind == .htmlDocument {
                XCTAssertFalse(html.contains(".srcdoc ="))
            } else {
                XCTAssertTrue(html.contains("document.getElementById(\"\(id)\")"))
            }
        }
    }

    func testPlaybackPreloadsSeparatelyAndOnlyAddsSignalsWhenRequested() {
        let url = URL(string: "https://cdn.lil.org/work.gif")!
        let neighbor = URL(string: "https://cdn.lil.org/neighbor.gif")!
        let image = PlayerMediaPresentation.Fallback.image(url, adjacent: neighbor)
        let video = PlayerMediaPresentation.Fallback.video(url, startTime: 3)
        let id = UUID()
        XCTAssertTrue(image.html.contains("neighbor.gif"))
        XCTAssertFalse(image.playbackHTML().contains("neighbor.gif"))
        for fallback in [image, video] {
            XCTAssertFalse(fallback.playbackHTML().contains(PlayerVideoSignals.urlScheme))
            let html = fallback.playbackHTML(reportingTo: id)
            XCTAssertTrue(html.contains("\(PlayerVideoSignals.urlScheme)://"))
            XCTAssertTrue(html.contains(id.uuidString))
            XCTAssertEqual(html.components(separatedBy: "Content-Security-Policy").count - 1, 1)
        }
        XCTAssertTrue(video.playbackHTML(reportingTo: id).contains(PlayerVideoSignals.fallbackScript(id: id, url: url)))
    }

    @MainActor
    func testDocumentPreservesSourceAndLetsOnlyThePagerSizeItsOwnFrame() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"<svg viewBox="0 0 640 480"></svg>"#.utf8).write(to: file)
        for mode in [PlayerMediaRecoverySession.Mode.pager, .externalDisplay, .desktop, .continuous] {
            let page = await PlayerMediaHTML.renderDocument(
                at: file, baseURL: "https://cdn.lil.org/final/location.html", mode: mode
            )
            let document = try XCTUnwrap(page)
            XCTAssertEqual(document.viewportSize, CGSize(width: 640, height: 480))
            XCTAssertEqual(document.html.contains("const tokenDocumentAspectWidth"), mode != .pager)
            XCTAssertTrue(document.html.contains("location.html"))
        }
    }

    func testInlineArtworkTargetsTheDocumentFrameAndFitsTheRootSVG() {
        let svg = #"<svg viewBox="10 20 120 40"></svg>"#
        let size = PlayerMediaHTML.rootSVGViewBoxSize(in: svg)
        XCTAssertEqual(size, CGSize(width: 120, height: 40))
        let page = PlayerMediaHTML.createInlineHTMLDocumentHTML(documentHTML: svg, baseURL: nil, contentSize: size)
        let id = PlayerMediaDescriptor.WebMediaKind.htmlDocument.elementID
        XCTAssertTrue(page.contains("<iframe id=\"\(id)\""))
        XCTAssertTrue(page.contains("document.getElementById(\"\(id)\").srcdoc = documentHTML"))
        XCTAssertTrue(page.contains("const tokenDocumentAspectWidth = 120.0;"))
        XCTAssertTrue(page.contains("const tokenDocumentAspectHeight = 40.0;"))
        XCTAssertEqual(page.components(separatedBy: "Content-Security-Policy").count - 1, 2)
    }
}
