import Foundation
import PlayerMedia
import XCTest

final class PlayerMediaHTMLTests: XCTestCase {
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
