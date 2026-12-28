import Foundation
import PlayerMedia
import XCTest

@MainActor
final class PlayerMediaFileVersionsTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/cache/0.gif")
    private var generation: UInt64 = 1
    private let item = PlayerMediaDescriptor(
        collectionId: "fixture", tokenId: "0", tokenIndex: 0,
        media: .animatedImage(url: URL(string: "https://example.invalid/0.gif")!, fileExtension: "gif")
    )

    func testImageURLTracksBothCacheReplacementAndMetadataChanges() {
        func version(_ size: Int?, _ date: Date? = nil) -> PlayerMediaFileVersion {
            .init(fileURL: url, descriptor: item, fileSize: size, contentModificationDate: date)
        }

        let date = Date(timeIntervalSinceReferenceDate: 0)
        let metadata = version(20, date)
        XCTAssertEqual(metadata.imageURL.query, "v=20-0")
        XCTAssertEqual(version(nil).imageURL, url)
        for file in [metadata, version(nil)] {
            XCTAssertNotEqual(file.withGeneration(1), file.withGeneration(2))
            XCTAssertNotEqual(file.withGeneration(1).imageURL, file.withGeneration(2).imageURL)
        }
        let original = metadata.withGeneration(1)
        XCTAssertNotEqual(original.imageURL, version(21, date).withGeneration(1).imageURL)
        XCTAssertNotEqual(original.imageURL, version(20, date.addingTimeInterval(1)).withGeneration(1).imageURL)
    }

    func testSamePathReplacementSupersedesPendingPreparationAndInvalidatesFailedCopy() async throws {
        let versions = PlayerMediaFileVersions(
            knownFile: { [url] _ in url },
            generation: { _ in self.generation },
            read: { .init(fileURL: $0, descriptor: $1, fileSize: 20, contentModificationDate: nil) }
        )
        let initial = await versions.readVersion(at: url, for: item)
        let first = try XCTUnwrap(initial)
        XCTAssertEqual(first.generation, 1)
        versions.prepare(item, at: first.revision) { _, _ in XCTFail("Superseded revision presented") }
        generation = 2
        let revision = PlayerMediaFileRevision(url: url, generation: generation)
        var prepared: PlayerMediaFileVersion?
        versions.prepare(item, at: revision) { version, _ in prepared = version }
        versions.prepare(item, at: revision) { _, _ in XCTFail("Duplicate revision prepared") }
        await versions.waitForPreparation()

        let replacement = try XCTUnwrap(prepared)
        XCTAssertEqual(replacement.revision, revision)
        let stale = await versions.isCurrent(first)
        let current = await versions.isCurrent(replacement)
        XCTAssertFalse(stale)
        XCTAssertTrue(current)
        let playback = PlayerMediaPlayback<PlayerMediaFileVersion>()
        playback.localFailed(first)
        var results = [PlayerMediaPlayback<PlayerMediaFileVersion>.Replacement]()
        playback.replace(with: first) { results.append($0) }
        playback.replace(with: replacement) { results.append($0) }
        XCTAssertEqual(results, [.ignore, .play(replacement)])
        XCTAssertNil(playback.failedVersion)
    }

    func testReplacementDuringMetadataReadRejectsEachStaleResult() async {
        let versions = PlayerMediaFileVersions(
            knownFile: { [url] _ in url },
            generation: { _ in self.generation },
            read: { url, item in
                self.generation += 1
                return .init(fileURL: url, descriptor: item, fileSize: 20, contentModificationDate: nil)
            }
        )
        let version = PlayerMediaFileVersion(
            fileURL: url, descriptor: item, fileSize: 20, contentModificationDate: nil, generation: generation
        )
        let current = await versions.isCurrent(version)
        XCTAssertFalse(current)
        let rechecked = await versions.readVersion(at: url, for: item)
        XCTAssertNil(rechecked)

        let completed = expectation(description: "Both stale metadata reads rejected")
        completed.expectedFulfillmentCount = 2
        versions.prepare(item, at: versions.revision(at: url)) { result, _ in
            XCTAssertNil(result)
            completed.fulfill()
        }
        versions.refreshPreload(item) { result in
            XCTAssertNil(result)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
    }

    func testMissingMetadataRechecksCurrentFileButPreloadsFromIndex() async {
        var checks = 0
        let versions = PlayerMediaFileVersions(
            knownFile: { [url] _ in url },
            generation: { _ in self.generation },
            read: { .init(fileURL: $0, descriptor: $1, fileSize: nil, contentModificationDate: nil) },
            existingFile: { [url] _ in
                checks += 1
                self.generation += 1
                return url
            }
        )
        let prepared = expectation(description: "Replacement detected during disk lookup")
        versions.prepare(item, at: versions.revision(at: url)) { result, _ in
            XCTAssertNil(result)
            prepared.fulfill()
        }
        await fulfillment(of: [prepared], timeout: 2)
        let preloaded = expectation(description: "Preload tagged with new generation")
        versions.refreshPreload(item) { version in
            XCTAssertEqual(version?.generation, 2)
            preloaded.fulfill()
        }
        await fulfillment(of: [preloaded], timeout: 2)
        XCTAssertEqual(checks, 1)
    }
}
