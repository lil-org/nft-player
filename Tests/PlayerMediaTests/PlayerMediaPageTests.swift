import Foundation
import PlayerMedia
import XCTest

@MainActor
final class PlayerMediaPageTests: XCTestCase {
    private typealias Session = PlayerMediaRecoverySession
    private let directory = URL(fileURLWithPath: "/cache/pages")
    private let root = URL(fileURLWithPath: "/cache")
    private let source = URL(string: "https://example.invalid/work")!
    private let modes: [Session.Mode] = [.desktop, .pager, .externalDisplay, .continuous]
    private var generation: UInt64?

    private func media(_ media: PlayerMediaDescriptor.Media, mode: Session.Mode) -> (Session, PlayerMediaFileVersion) {
        let item = PlayerMediaDescriptor(collectionId: "test", tokenId: "0", tokenIndex: 0, media: media)
        let url = root.appendingPathComponent("local.\(item.fileExtension)")
        let version = PlayerMediaFileVersion(
            fileURL: url, descriptor: item, fileSize: 120, contentModificationDate: nil, generation: 7
        )
        generation = version.generation
        let files = PlayerMediaFileResolver(
            knownFile: { _ in self.generation == nil ? nil : url }, generation: { _ in self.generation },
            existingFile: { _ in XCTFail("Unexpected disk lookup"); return nil },
            file: { _ in XCTFail("Unexpected download"); return nil },
            readVersion: { _, _ in version }
        )
        let session = Session(files: files, mode: mode)
        session.select(.init(item))
        return (session, version)
    }

    func testDocumentEvictionAndReplacementDuringRendering() async {
        for mode in modes {
            for replacement: UInt64? in [nil, 8] {
                let (session, file) = media(.html(url: source, fileExtension: "html"), mode: mode)
                let finished = expectation(description: "Validated \(mode) after a file change")
                session.preparePage(file, renderDocument: { _, _ in
                    self.generation = replacement
                    return .init(html: "already read", viewportSize: nil)
                }) { result in
                    switch result {
                    case let .ready(page):
                        XCTAssertEqual(mode, .continuous)
                        XCTAssertNil(replacement)
                        XCTAssertEqual(page.html, "already read")
                    case .changed:
                        XCTAssertTrue(mode != .continuous || replacement != nil)
                    case .unreadable:
                        XCTFail("The document was readable")
                    }
                    finished.fulfill()
                }
                await fulfillment(of: [finished], timeout: 2)
            }
        }
    }

    func testImageAndVideoAreReadySynchronouslyWithTheRightSourceAndAccess() throws {
        let image = PlayerMediaDescriptor.Media.animatedImage(url: source, fileExtension: "gif")
        let video = PlayerMediaDescriptor.Media.video(url: source, fileExtension: "mp4")
        for mode in modes {
            for kind in [image, video] {
                let (session, file) = media(kind, mode: mode)
                if kind == video { session.playback.localFailed(file.withGeneration(6), at: 4.5) }
                var prepared: PlayerMediaPage?
                session.preparePage(file, renderDocument: { _, _ in
                    XCTFail("Only HTML documents require a read")
                    return nil
                }) { result in
                    guard case let .ready(page) = result else { return XCTFail("Expected a page") }
                    prepared = page
                }
                let page = try XCTUnwrap(prepared)
                XCTAssertEqual(page.version, file)
                XCTAssertEqual(page.kind, file.descriptor.webMediaKind)
                XCTAssertEqual(
                    page.location(for: mode, directory: directory, readAccess: root),
                    .file(directory: directory, readAccess: root)
                )
                XCTAssertEqual(mode.retainsFile(for: file.descriptor), mode == .externalDisplay || (mode == .continuous && kind == image))
                if kind == image {
                    XCTAssertEqual(page.expectedURL, file.imageURL)
                    XCTAssertNotEqual(page.expectedURL, file.fileURL)
#if os(tvOS)
                    XCTAssertTrue(page.html.contains(page.id.uuidString))
#else
                    XCTAssertEqual(page.html, PlayerMediaHTML.createImageHTML(imageURL: file.imageURL.absoluteString))
#endif
                } else {
                    XCTAssertEqual(page.expectedURL, file.fileURL)
#if os(tvOS)
                    XCTAssertTrue(page.html.contains(PlayerVideoSignals.localScript(id: page.id, url: file.fileURL)))
#else
                    XCTAssertEqual(page.html, PlayerMediaHTML.createVideoHTML(videoURL: file.fileURL.absoluteString, startTime: 4.5))
#endif
                }
            }
        }
    }

    func testDownloadedHTMLKeepsViewportAndNeverGrantsMediaDirectoryAccess() async {
        for mode in modes {
            let (session, file) = media(.html(url: source, fileExtension: "html"), mode: mode)
            XCTAssertEqual(mode.retainsFile(for: file.descriptor), mode == .externalDisplay)
            let ready = expectation(description: "Prepared \(mode) document")
            let size = CGSize(width: 640, height: 480)
            session.preparePage(file, renderDocument: { received, surface in
                XCTAssertEqual(received, file)
                XCTAssertEqual(surface, mode)
                return .init(html: "prepared", viewportSize: size)
            }) { result in
                defer { ready.fulfill() }
                guard case let .ready(page) = result else { return XCTFail("Expected a document") }
                XCTAssertEqual(page.html, "prepared")
                XCTAssertEqual(page.viewportSize, size)
                XCTAssertNil(page.expectedURL)
                let location = page.location(for: mode, directory: self.directory, readAccess: self.root)
                if mode == .desktop || mode == .externalDisplay {
                    XCTAssertEqual(location, .inline)
                } else {
                    XCTAssertEqual(location, .file(directory: self.directory, readAccess: self.directory))
                }
            }
            await fulfillment(of: [ready], timeout: 2)
        }
    }

    func testDesktopPreviewKeepsTheSelectedDocumentButAChangedSelectionCancelsIt() async {
        for changed in [false, true] {
            let (session, file) = media(.html(url: source, fileExtension: "html"), mode: .desktop)
            let (gate, resume) = AsyncStream<Void>.makeStream()
            let started = expectation(description: "Reading downloaded HTML")
            let finished = expectation(description: "Read completed")
            session.preparePage(file, renderDocument: { _, _ in
                started.fulfill()
                for await _ in gate {}
                if changed {
                    XCTAssertTrue(Task.isCancelled)
                    finished.fulfill()
                }
                return .init(html: "finished", viewportSize: nil)
            }) { result in
                XCTAssertFalse(changed)
                guard case .ready = result else { return XCTFail("Lost the current page") }
                finished.fulfill()
            }
            await fulfillment(of: [started], timeout: 2)
            let other = PlayerMediaDescriptor(
                collectionId: "test", tokenId: "1", tokenIndex: 1, media: file.descriptor.media
            )
            session.select(.init(changed ? other : file.descriptor), cacheOnly: true)
            resume.finish()
            await fulfillment(of: [finished], timeout: 2)
        }
    }
}
