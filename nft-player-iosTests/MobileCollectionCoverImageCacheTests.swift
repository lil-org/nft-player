import UIKit
import XCTest
@testable import nft_player_ios

private actor CoverResponses {
    private let statuses: [Int]
    private let image: Data
    private var onFirstRequest: (@MainActor @Sendable () -> Void)?
    private(set) var count = 0

    init(statuses: [Int], image: Data) {
        self.statuses = statuses
        self.image = image
    }

    func recoverOnFirstRequest(_ recovery: CollectionCoverRecovery) {
        onFirstRequest = { recovery.update(isAvailable: true) }
    }

    func next() async -> (data: Data, statusCode: Int) {
        let index = count
        count += 1
        if index == 0 {
            await onFirstRequest?()
            onFirstRequest = nil
        }
        return (image, statuses.indices.contains(index) ? statuses[index] : 500)
    }
}

@MainActor
private final class RecordingGridCoordinator: InfiniteCollectionsGridView.Coordinator {
    private(set) var visibleRefreshes = 0
    private(set) var nearbyPrefetches = 0

    override func updateVisibleProgressCells(in collectionView: UICollectionView) {
        visibleRefreshes += 1
    }

    override func prefetchImages(aroundVisibleItemsIn collectionView: UICollectionView) {
        nearbyPrefetches += 1
    }
}

nonisolated final class MobileCollectionCoverImageCacheTests: XCTestCase {
    @MainActor
    private func fixture(_ statuses: [Int]) -> (PersistentCollectionCoverCache, CoverResponses) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let responses = CoverResponses(statuses: statuses, image: image)
        let cache = PersistentCollectionCoverCache(rootURL: root) { _ in await responses.next() }
        return (cache, responses)
    }

    @MainActor
    func testDetachedGridRetriesOnceOnReturnOnlyAfterRecovery() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let grid = InfiniteCollectionsGridContainerView()
        let coordinator = RecordingGridCoordinator(
            items: [], progressByCollectionId: [:], viewedToEndCollectionIds: [],
            animatesInitialAppearance: false, onSelect: { _ in }
        )
        grid.update(items: [], progressByCollectionId: [:], viewedToEndCollectionIds: [], coordinator: coordinator)
        window.addSubview(grid)
        grid.removeFromSuperview()
        NotificationCenter.default.post(name: .collectionCoverConnectionRecovered, object: nil)
        NotificationCenter.default.post(name: .collectionCoverConnectionRecovered, object: nil)
        XCTAssertEqual(coordinator.visibleRefreshes, 0)
        XCTAssertEqual(coordinator.nearbyPrefetches, 0)

        window.addSubview(grid)
        XCTAssertEqual(coordinator.visibleRefreshes, 1)
        XCTAssertEqual(coordinator.nearbyPrefetches, 1)
        grid.removeFromSuperview()
        window.addSubview(grid)
        XCTAssertEqual(coordinator.visibleRefreshes, 1)
        XCTAssertEqual(coordinator.nearbyPrefetches, 1)

        NotificationCenter.default.post(name: .collectionCoverConnectionRecovered, object: nil)
        XCTAssertEqual(coordinator.visibleRefreshes, 2)
        XCTAssertEqual(coordinator.nearbyPrefetches, 2)
    }

    @MainActor
    func testOneReconnectNeverRetriesTheSameFailedAttemptTwice() async {
        for statuses in [[503, 503], [503, 404], [404], [503, 200], [200]] {
            let (cache, responses) = fixture(statuses)
            let recovery = CollectionCoverRecovery(cache: cache)
            recovery.update(isAvailable: false)
            await responses.recoverOnFirstRequest(recovery)
            let images = MobileCollectionCoverImageCache(cache: cache)
            let image = await images.image(
                assetName: "test-cover",
                targetSize: CGSize(width: 2, height: 2),
                displayScale: 1
            )
            let count = await responses.count
            XCTAssertEqual(count, statuses.count, "\(statuses)")
            XCTAssertEqual(image != nil, statuses.last == 200, "\(statuses)")
        }
    }

    @MainActor
    func testRecoveryAfterDownloadFailureOnlyRetriesTransientFailures() async {
        for priority in [PersistentCollectionCoverCache.Priority.visible, .prefetch] {
            for statuses in [[503, 200], [503, 503], [404]] {
                let (cache, responses) = fixture(statuses)
                let images = MobileCollectionCoverImageCache(cache: cache)
                let image = await images.loadImageWithRecovery {
                    do {
                        let data = try await cache.dataForDisplay(for: "test-cover", priority: priority)
                        return UIImage(data: data)
                    } catch {
                        if await responses.count == 1 { cache.requestRecovery() }
                        throw error
                    }
                }
                let count = await responses.count
                XCTAssertEqual(count, statuses.count, "\(priority) \(statuses)")
                XCTAssertEqual(image != nil, statuses.last == 200, "\(priority) \(statuses)")
            }
        }
    }

    @MainActor
    func testCancelledPrefetchDoesNotRetryAfterRecovery() async {
        let (cache, responses) = fixture([503, 200])
        let images = MobileCollectionCoverImageCache(cache: cache)
        let task = Task {
            await images.loadImageWithRecovery {
                do {
                    let data = try await cache.dataForDisplay(for: "test-cover", priority: .prefetch)
                    return UIImage(data: data)
                } catch {
                    cache.requestRecovery()
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw error
                }
            }
        }
        let image = await task.value
        let count = await responses.count
        XCTAssertNil(image)
        XCTAssertEqual(count, 1)
    }
}
