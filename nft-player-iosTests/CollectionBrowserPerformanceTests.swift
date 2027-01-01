#if DEBUG
import PlayerCatalog
import PlayerMedia
@_spi(Testing) import PlayerMediaCache
import QuartzCore
import UIKit
import XCTest
@testable import nft_player_ios

private enum BenchmarkError: Error {
    case incompleteGrid(visible: Int, missingImages: [Int])
}

private final class GridCoverProbe: UIView {
    let finished = XCTestExpectation(description: "Grid transition cover removed")
    private(set) var installedAt: TimeInterval?
    private(set) var removedAt: TimeInterval?

    func snapshot(of view: UIView) -> UIView? {
        guard let snapshot = view.resizableSnapshotView(
            from: view.bounds, afterScreenUpdates: false, withCapInsets: .zero
        ) else {
            finished.fulfill()
            return nil
        }
        snapshot.addSubview(self)
        return snapshot
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            installedAt = CACurrentMediaTime()
        } else if installedAt != nil {
            removedAt = CACurrentMediaTime()
            finished.fulfill()
        }
    }
}

@MainActor
extension MobileCollectionBrowserGridModePresentationTests {
    func testCachedGridScrollingAndTransitionPerformance() async throws {
        try skipIfReduceMotionEnabled()
        let id = try collectionId(internalSlug: "fidenza")
        let cache = DownloadableMediaCache.shared
        let size = CGSize(width: 140, height: 168)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        var thumbnails = [PlayerMediaDescriptor]()
        defer { thumbnails.forEach { cache.removeDecodedImageForTesting(for: $0) } }
        for index in 0..<CollectionCatalog.tokenCount(specificCollectionId: id) {
            let sources = try XCTUnwrap(CollectionCatalog.collectionBrowseImageSources(
                specificCollectionId: id, tokenIndex: index
            ))
            thumbnails.append(sources.thumbnailDescriptor)
            cache.installDecodedImageForTesting(image, for: sources.thumbnailDescriptor)
        }

        var probe: GridCoverProbe?
        let fixture = try await makeFixture(collectionId: id, gridModeCommitSnapshotFactory: { view in
            probe?.snapshot(of: view)
        })
        defer { tearDownFixture(fixture) }
        let controller = fixture.controller
        let grid = try XCTUnwrap(controller.view.subviews.compactMap {
            $0 as? MobilePlayerCollectionBrowserCollectionView
        }.first)
        let cycle: [MobileCollectionBrowserGridMode] = [.fiveColumns, .nineColumns]
        let warmup = [.nineColumns] + cycle
        let measured = Array(repeating: cycle, count: 3).flatMap { $0 }
        var transitions = [Double]()
        for (index, mode) in (warmup + measured).enumerated() {
            try await requireVisibleImages(in: grid)
            let cover = GridCoverProbe()
            probe = cover
            let start = CACurrentMediaTime()
            guard controller.setGridMode(mode), controller.gridMode != mode else {
                return XCTFail("Expected an animated change to \(mode)")
            }
            await fulfillment(of: [cover.finished], timeout: 10)
            let installed = try XCTUnwrap(cover.installedAt, "UIKit snapshot unavailable for \(mode)")
            let end = try XCTUnwrap(cover.removedAt)
            let fade = MobilePlayerCollectionBrowserTransitionPresentation.contentFadeDuration
            guard end - installed >= fade else {
                return XCTFail("Cover removed before the fade finished")
            }
            guard controller.gridMode == mode else { return XCTFail("Failed to reach \(mode)") }
            if index >= warmup.count { transitions.append(end - start) }
        }
        try await requireVisibleImages(in: grid)
        let distance = grid.bounds.height * 2
        let origin = grid.contentOffset.y
        XCTAssertGreaterThan(grid.contentSize.height, origin + distance + grid.bounds.height)
        let initialCells = Set(grid.indexPathsForVisibleItems)

        let driver = GridTransitionDisplayLinkFrameDriver(mode: .materialization)
        defer { driver.invalidate() }
        let finished = expectation(description: "Completed warmup and three scrolling round trips")
        let steps = 30
        let measuredSteps = 3 * 2 * steps
        var tick = 0
        var previous: TimeInterval?
        var intervals = [Double]()
        var layoutTimes = [Double]()
        intervals.reserveCapacity(measuredSteps)
        layoutTimes.reserveCapacity(measuredSteps)
        controller.scrollViewWillBeginDragging(grid)
        driver.start { [weak driver] _ in
            tick += 1
            let step = steps - abs(tick % (2 * steps) - steps)
            let start = CACurrentMediaTime()
            grid.contentOffset.y = origin + distance * CGFloat(step) / CGFloat(steps)
            grid.layoutIfNeeded()
            let elapsed = CACurrentMediaTime() - start
            if tick > steps, let previous {
                intervals.append(start - previous)
                layoutTimes.append(elapsed)
            }
            previous = start
            if tick == steps + measuredSteps {
                driver?.stop()
                finished.fulfill()
            }
        }
        await fulfillment(of: [finished], timeout: 60)
        driver.stop()
        let newCells = Set(grid.indexPathsForVisibleItems).subtracting(initialCells)
        let showedImagesDuringDrag = newCells.contains { hasImage(in: grid, at: $0) }
        controller.scrollViewDidEndDragging(grid, willDecelerate: false)
        guard showedImagesDuringDrag else { return XCTFail("No images in newly visible cells during drag") }
        try await requireVisibleImages(in: grid)
        XCTAssertEqual(grid.contentOffset.y, origin + distance, accuracy: 1)
        guard intervals.count == measuredSteps else { return XCTFail("Incomplete scrolling run") }
        reportTimings("grid change through cover removal", transitions)
        reportTimings("scroll and layout", layoutTimes)
        reportTimings("display link interval", intervals)
    }

    private func hasImage(in grid: UICollectionView, at path: IndexPath) -> Bool {
        guard let cell = grid.cellForItem(at: path) as? MobilePlayerCollectionBrowserCell else {
            return false
        }
        return cell.displayedThumbnailWindowEntry?.tokenIndex == path.item
            || cell.displayedLargeImageWindowEntry?.tokenIndex == path.item
    }

    private func requireVisibleImages(in grid: UICollectionView) async throws {
        grid.layoutIfNeeded()
        let deadline = CACurrentMediaTime() + 5
        while true {
            let paths = grid.indexPathsForVisibleItems
            if !paths.isEmpty, paths.allSatisfy({ hasImage(in: grid, at: $0) }) { return }
            if CACurrentMediaTime() >= deadline {
                let missing = paths.filter { !hasImage(in: grid, at: $0) }
                throw BenchmarkError.incompleteGrid(
                    visible: paths.count, missingImages: missing.map(\.item).sorted()
                )
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func reportTimings(_ name: String, _ times: [TimeInterval]) {
        let sorted = times.sorted()
        let count = sorted.count
        guard let maximum = sorted.last else { return XCTFail("No samples for \(name)") }
        func milliseconds(_ value: TimeInterval) -> String {
            String(format: "%.2f", value * 1_000)
        }
        let median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
        let tail = count < 20
            ? "max=\(milliseconds(maximum))ms"
            : "p95=\(milliseconds(sorted[Int(ceil(0.95 * Double(count))) - 1]))ms"
        print("Browser timing \(name) n=\(count) median=\(milliseconds(median))ms \(tail)")
    }
}
#endif
