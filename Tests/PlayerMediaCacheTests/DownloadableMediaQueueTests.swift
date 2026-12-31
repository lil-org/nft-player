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

    private func key(_ name: String) -> DownloadableMediaKey {
        DownloadableMediaKey(makeDescriptor(name: name))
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
        let names = ["tail-a", "demand-b", "near", "demand-a", "tail-b"]
        var queue = DownloadableMediaPendingQueue()
        for name in names {
            let descriptor = makeDescriptor(name: name)
            queue.enqueue(descriptor, forKey: DownloadableMediaKey(descriptor), at: .back)
        }

        queue.reorder(
            priorityKeys: [key("demand-a"), key("demand-b"), key("unknown-priority")],
            preferredKeys: ["near", "near", "demand-a", "unknown-preference"].map(key)
        )

        XCTAssertEqual(
            queue.entries.map(\.key),
            ["demand-b", "demand-a", "near", "tail-a", "tail-b"].map(key)
        )
        XCTAssertTrue(names.allSatisfy { queue.contains(key($0)) })
        XCTAssertFalse(queue.contains(key("unknown-priority")))
        XCTAssertFalse(queue.contains(key("unknown-preference")))
    }

    func testPendingDownloadRemovalPreservesSurvivorsAndAllowsReenqueue() {
        var queue = DownloadableMediaPendingQueue()
        for name in ["first", "second", "third", "fourth"] {
            let descriptor = makeDescriptor(name: name)
            queue.enqueue(descriptor, forKey: DownloadableMediaKey(descriptor), at: .back)
        }

        let first = key("first"), second = key("second"), third = key("third"), fourth = key("fourth")
        let removed = queue.removeAll { [first, third].contains($0.key) }
        XCTAssertEqual(removed.map(\.key), [first, third])
        XCTAssertEqual(queue.entries.map(\.key), [second, fourth])
        XCTAssertFalse(queue.contains(first))
        XCTAssertFalse(queue.contains(third))
        XCTAssertEqual(queue.remove(forKey: second)?.key, second)
        XCTAssertNil(queue.remove(forKey: second))
        XCTAssertFalse(queue.contains(second))
        XCTAssertEqual(queue.entries.map(\.key), [fourth])

        XCTAssertTrue(queue.enqueue(makeDescriptor(name: "first"), forKey: first, at: .back))
        XCTAssertEqual(queue.entries.map(\.key), [fourth, first])
        XCTAssertTrue(queue.contains(first))
    }

    private func drain(_ queue: DownloadableMediaDecodeQueue) -> [DownloadableMediaKey] {
        var queue = queue
        var result = [DownloadableMediaKey]()
        while let next = queue.popNext(
            foregroundKey: nil, runningPrefetchKey: nil, hasForegroundDemand: { _ in false }
        ) {
            result.append(next.key)
        }
        return result
    }

    func testPendingDecodePriorityBucketsPreserveOrderAndDeduplicate() {
        var queue = DownloadableMediaDecodeQueue()
        for name in ["tail", "foreground", "demand-b", "near", "demand-a", "demand-b"] {
            queue.enqueue(key(name), hasDemand: name.hasPrefix("demand"))
        }
        queue.prioritize(["near", "foreground", "tail", "near"].map(key))
        queue.promote(key("foreground"))
        XCTAssertEqual(drain(queue), ["demand-b", "demand-a", "foreground", "near", "tail"].map(key))
    }

    func testAddingAndRemovingImageDemandReordersPendingDecode() {
        var queue = DownloadableMediaDecodeQueue()
        let demanded = key("demanded"), foreground = key("foreground"), near = key("near"), tail = key("tail")
        for item in [demanded, foreground, near, tail] {
            queue.enqueue(item, hasDemand: false)
        }
        queue.prioritize([near, demanded])
        queue.promote(foreground)
        XCTAssertEqual(drain(queue), [foreground, near, demanded, tail])
        queue.enqueue(demanded, hasDemand: true)
        XCTAssertEqual(drain(queue), [demanded, foreground, near, tail])
        queue.enqueue(demanded, hasDemand: false)
        queue.promote(foreground)
        XCTAssertEqual(drain(queue), [foreground, demanded, near, tail])
    }

    func testDecodeQueueRechecksForegroundDemandAndSkipsRunningFile() {
        var queue = DownloadableMediaDecodeQueue()
        let first = key("first"), second = key("second"), third = key("third"), fourth = key("fourth")
        for item in [first, second, third, fourth] {
            queue.enqueue(item, hasDemand: true)
        }
        let next = queue.popNext(foregroundKey: fourth, runningPrefetchKey: second) {
            $0 == second || $0 == third
        }
        XCTAssertEqual(next?.key, third)
        XCTAssertEqual(next?.isForeground, true)
        XCTAssertNil(queue.popNext(foregroundKey: nil, runningPrefetchKey: second) { $0 == second })
        queue.foregroundDemandAdded(forKey: first)
        XCTAssertEqual(queue.popNext(foregroundKey: second, runningPrefetchKey: nil) {
            $0 == first
        }?.key, first)
        XCTAssertEqual(queue.popNext(foregroundKey: second, runningPrefetchKey: nil) {
            $0 == fourth
        }?.key, second)
        XCTAssertEqual(drain(queue), [fourth])
    }

    func testDecodeQueueChecksEachWaitingKeyOnceWhileDrainingStableDemand() {
        var queue = DownloadableMediaDecodeQueue()
        let keys = (0..<512).map { key(String($0)) }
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
        let keys = (0..<512).map { key(String($0)) }
        let busy = key("busy")
        for key in keys { queue.enqueue(key, hasDemand: false) }
        var checks = 0
        for _ in 0..<2 {
            for key in keys {
                queue.enqueue(key, hasDemand: true)
                let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: busy) { _ in
                    checks += 1
                    return false
                }
                XCTAssertNil(next)
            }
            XCTAssertEqual(checks, keys.count)
        }
        XCTAssertEqual(drain(queue), keys)
        queue.foregroundDemandAdded(forKey: keys[0])
        let promoted = queue.popNext(foregroundKey: nil, runningPrefetchKey: busy) { $0 == keys[0] }
        XCTAssertEqual(promoted?.key, keys[0])
        XCTAssertEqual(promoted?.isForeground, true)
    }

    func testBlockedReplacementDoesNotRescanWaitingDemand() {
        var queue = DownloadableMediaDecodeQueue()
        let replacement = key("replacement")
        queue.enqueue(replacement, hasDemand: true)
        var checks = 0
        for index in 0..<128 {
            queue.enqueue(key(String(index)), hasDemand: true)
            let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: replacement) { key in
                checks += 1
                return key == replacement
            }
            XCTAssertNil(next)
        }
        XCTAssertEqual(checks, 128)
        let next = queue.popNext(foregroundKey: nil, runningPrefetchKey: nil) { $0 == replacement }
        XCTAssertEqual(next?.key, replacement)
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
