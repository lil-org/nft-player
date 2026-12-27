import Foundation
import PlayerMedia
@_spi(Testing) @testable import PlayerMediaCache
import XCTest

nonisolated final class DownloadableMediaQueueTests: XCTestCase {
    private func makeDescriptor(name: String) -> PlayerMediaDescriptor {
        PlayerMediaDescriptor(
            collectionId: name, tokenId: "0", tokenIndex: 0,
            media: .staticImage(url: URL(fileURLWithPath: "/\(name).webp"), fileExtension: "webp"),
            purpose: .collectionBrowserThumbnail
        )
    }

    func testPendingDownloadsDeduplicateAndPromoteForegroundRequests() {
        let layout = DownloadableMediaCacheLayout.live
        let first = makeDescriptor(name: "pending-first")
        let second = makeDescriptor(name: "pending-second")
        let promoted = PlayerMediaDescriptor(
            collectionId: second.collectionId,
            tokenId: second.tokenId,
            tokenIndex: second.tokenIndex,
            media: second.media,
            purpose: .primary
        )
        let firstKey = layout.cacheKey(for: first)
        let secondKey = layout.cacheKey(for: second)
        var queue = DownloadableMediaPendingQueue()

        XCTAssertEqual(layout.cacheKey(for: promoted), secondKey)
        XCTAssertTrue(queue.enqueue(first, forKey: firstKey, at: .back))
        XCTAssertTrue(queue.enqueue(second, forKey: secondKey, at: .back))
        XCTAssertFalse(queue.enqueue(promoted, forKey: secondKey, at: .back))
        XCTAssertEqual(queue.entries.map(\.descriptor), [first, second])

        XCTAssertFalse(queue.enqueue(promoted, forKey: secondKey, at: .front))
        XCTAssertEqual(queue.entries.map(\.descriptor), [promoted, first])
        XCTAssertTrue(queue.contains(firstKey))
        XCTAssertTrue(queue.contains(secondKey))
    }

    func testPendingDownloadsKeepDistinctSourcesForTheSameToken() {
        let layout = DownloadableMediaCacheLayout.live
        let original = makeDescriptor(name: "pending-original")
        let replacement = PlayerMediaDescriptor(
            collectionId: original.collectionId,
            tokenId: original.tokenId,
            tokenIndex: original.tokenIndex,
            media: .staticImage(
                url: URL(string: "https://example.com/replacement.webp")!,
                fileExtension: original.fileExtension
            ),
            purpose: original.purpose
        )
        let originalKey = layout.cacheKey(for: original)
        let replacementKey = layout.cacheKey(for: replacement)
        var queue = DownloadableMediaPendingQueue()

        XCTAssertNotEqual(originalKey, replacementKey)
        XCTAssertTrue(queue.enqueue(original, forKey: originalKey, at: .back))
        XCTAssertTrue(queue.enqueue(replacement, forKey: replacementKey, at: .front))
        XCTAssertEqual(queue.entries.map(\.descriptor), [replacement, original])
        XCTAssertTrue(queue.contains(originalKey))
        XCTAssertTrue(queue.contains(replacementKey))
    }

    func testPendingDownloadReorderingPreservesPriorityAndRemainingOrder() {
        let keys = ["tail-a", "demand-b", "near", "demand-a", "tail-b"]
        var queue = DownloadableMediaPendingQueue()
        for key in keys {
            queue.enqueue(makeDescriptor(name: key), forKey: key, at: .back)
        }

        queue.reorder(
            priorityKeys: ["demand-a", "demand-b", "unknown-priority"],
            preferredKeys: ["near", "near", "demand-a", "unknown-preference"]
        )

        XCTAssertEqual(
            queue.entries.map(\.key),
            ["demand-b", "demand-a", "near", "tail-a", "tail-b"]
        )
        XCTAssertTrue(keys.allSatisfy { queue.contains($0) })
        XCTAssertFalse(queue.contains("unknown-priority"))
        XCTAssertFalse(queue.contains("unknown-preference"))
    }

    func testPendingDownloadRemovalPreservesSurvivorsAndAllowsReenqueue() {
        let keys = ["first", "second", "third", "fourth"]
        var queue = DownloadableMediaPendingQueue()
        for key in keys {
            queue.enqueue(makeDescriptor(name: key), forKey: key, at: .back)
        }

        let removed = queue.removeAll { ["first", "third"].contains($0.key) }
        XCTAssertEqual(removed.map(\.key), ["first", "third"])
        XCTAssertEqual(queue.entries.map(\.key), ["second", "fourth"])
        XCTAssertFalse(queue.contains("first"))
        XCTAssertFalse(queue.contains("third"))
        XCTAssertEqual(queue.remove(forKey: "second")?.key, "second")
        XCTAssertNil(queue.remove(forKey: "second"))
        XCTAssertFalse(queue.contains("second"))
        XCTAssertEqual(queue.entries.map(\.key), ["fourth"])

        let first = makeDescriptor(name: "requeued-first")
        XCTAssertTrue(queue.enqueue(first, forKey: "first", at: .back))
        XCTAssertEqual(queue.entries.map(\.key), ["fourth", "first"])
        XCTAssertTrue(queue.contains("first"))
    }

    private func drain(_ queue: DownloadableMediaDecodeQueue) -> [String] {
        var queue = queue
        var result = [String]()
        while let next = queue.popNext(
            foregroundKey: nil, runningPrefetchKey: nil, hasForegroundDemand: { _ in false }
        ) {
            result.append(next.key)
        }
        return result
    }

    func testPendingDecodePriorityBucketsPreserveOrderAndDeduplicate() {
        var queue = DownloadableMediaDecodeQueue()
        for key in ["tail", "foreground", "demand-b", "near", "demand-a", "demand-b"] {
            queue.enqueue(key, hasDemand: key.hasPrefix("demand"))
        }
        queue.prioritize(["near", "foreground", "tail", "near"])
        queue.promote("foreground")
        XCTAssertEqual(drain(queue), ["demand-b", "demand-a", "foreground", "near", "tail"])
    }

    func testAddingAndRemovingImageDemandReordersPendingDecode() {
        var queue = DownloadableMediaDecodeQueue()
        for key in ["demanded", "foreground", "near", "tail"] {
            queue.enqueue(key, hasDemand: false)
        }
        queue.prioritize(["near", "demanded"])
        queue.promote("foreground")
        XCTAssertEqual(drain(queue), ["foreground", "near", "demanded", "tail"])
        queue.enqueue("demanded", hasDemand: true)
        XCTAssertEqual(drain(queue), ["demanded", "foreground", "near", "tail"])
        queue.enqueue("demanded", hasDemand: false)
        queue.promote("foreground")
        XCTAssertEqual(drain(queue), ["foreground", "demanded", "near", "tail"])
    }

    func testDecodeQueueRechecksForegroundDemandAndSkipsRunningFile() {
        var queue = DownloadableMediaDecodeQueue()
        for key in ["first", "second", "third", "fourth"] {
            queue.enqueue(key, hasDemand: true)
        }
        let next = queue.popNext(foregroundKey: "fourth", runningPrefetchKey: "second") {
            $0 == "second" || $0 == "third"
        }
        XCTAssertEqual(next?.key, "third")
        XCTAssertEqual(next?.isForeground, true)
        XCTAssertNil(queue.popNext(foregroundKey: nil, runningPrefetchKey: "second") { $0 == "second" })
        queue.foregroundDemandAdded(forKey: "first")
        XCTAssertEqual(queue.popNext(foregroundKey: "second", runningPrefetchKey: nil) {
            $0 == "first"
        }?.key, "first")
        XCTAssertEqual(queue.popNext(foregroundKey: "second", runningPrefetchKey: nil) {
            $0 == "fourth"
        }?.key, "second")
        XCTAssertEqual(drain(queue), ["fourth"])
    }

    func testDecodeQueueChecksEachWaitingKeyOnceWhileDrainingStableDemand() {
        var queue = DownloadableMediaDecodeQueue()
        let keys = (0..<512).map(String.init)
        for key in keys { queue.enqueue(key, hasDemand: true) }
        var checks = 0
        for key in keys {
            let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: nil) { _ in
                checks += 1
                return false
            }
            XCTAssertEqual(next?.key, key)
            XCTAssertEqual(next?.isForeground, false)
        }
        XCTAssertEqual(checks, keys.count)
        XCTAssertEqual(drain(queue), [])
    }

    func testRepeatedBackgroundDemandDoesNotRescanPendingDecodes() {
        var queue = DownloadableMediaDecodeQueue()
        let keys = (0..<512).map(String.init)
        for key in keys { queue.enqueue(key, hasDemand: false) }
        var checks = 0
        for _ in 0..<2 {
            for key in keys {
                queue.enqueue(key, hasDemand: true)
                let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: "busy") { _ in
                    checks += 1
                    return false
                }
                XCTAssertNil(next)
            }
            XCTAssertEqual(checks, keys.count)
        }
        XCTAssertEqual(drain(queue), keys)
        queue.foregroundDemandAdded(forKey: keys[0])
        let promoted = queue.popNext(foregroundKey: nil, runningPrefetchKey: "busy") { $0 == keys[0] }
        XCTAssertEqual(promoted?.key, keys[0])
        XCTAssertEqual(promoted?.isForeground, true)
    }

    func testBlockedReplacementDoesNotRescanWaitingDemand() {
        var queue = DownloadableMediaDecodeQueue()
        queue.enqueue("replacement", hasDemand: true)
        var checks = 0
        for index in 0..<128 {
            queue.enqueue(String(index), hasDemand: true)
            let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: "replacement") { key in
                checks += 1
                return key == "replacement"
            }
            XCTAssertNil(next)
        }
        XCTAssertEqual(checks, 128)
        let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: nil) { $0 == "replacement" }
        XCTAssertEqual(next?.key, "replacement")
        XCTAssertEqual(next?.isForeground, true)
    }

    func testDecodeGenerationStartsOnceAndInvalidationSkipsWork() {
        let currentGeneration = DownloadableMediaImageDecodeGeneration()
        XCTAssertTrue(currentGeneration.beginIfCurrent())
        XCTAssertFalse(currentGeneration.beginIfCurrent())
        XCTAssertFalse(currentGeneration.invalidateIfPending())

        let invalidatedGeneration = DownloadableMediaImageDecodeGeneration()
        XCTAssertTrue(invalidatedGeneration.invalidateIfPending())
        XCTAssertFalse(invalidatedGeneration.invalidateIfPending())
        XCTAssertFalse(invalidatedGeneration.beginIfCurrent())
    }
}
