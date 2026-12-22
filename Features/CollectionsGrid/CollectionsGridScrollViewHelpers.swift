// ∅ 2026 lil org

import SwiftUI
import PlayerMedia

#if os(macOS)
import AppKit
#elseif os(iOS) || os(tvOS) || os(visionOS)
import UIKit
#endif

@MainActor
enum CollectionsGridScrollViewRestorer {
    private static let maximumRestoreAttempts = 6

    static func restoreIfNeeded(
        using scrollProxy: ScrollViewProxy,
        tracker: CollectionsGridScrollMemoryTracker,
        hasRestored: Binding<Bool>,
        onRestored: (@MainActor @Sendable (Int) -> Void)? = nil
    ) {
        guard !hasRestored.wrappedValue,
              let initialDisplayedIndex = tracker.initialDisplayedIndex else {
            return
        }

        tracker.restoreWillBegin()
        restore(
            displayedIndex: initialDisplayedIndex,
            using: scrollProxy,
            isTargetReady: {
                tracker.isDisplayedItemRealized(initialDisplayedIndex)
            },
            setRestored: {
                tracker.restoreDidComplete()
                hasRestored.wrappedValue = true
            },
            onRestored: onRestored
        )
    }

    private static func restore(
        displayedIndex: Int,
        using scrollProxy: ScrollViewProxy,
        isTargetReady: @MainActor @Sendable @escaping () -> Bool,
        setRestored: @MainActor @Sendable @escaping () -> Void,
        onRestored: (@MainActor @Sendable (Int) -> Void)? = nil
    ) {
        restore(
            displayedIndex: displayedIndex,
            using: scrollProxy,
            isTargetReady: isTargetReady,
            setRestored: setRestored,
            onRestored: onRestored,
            attempt: 1
        )
    }

    private static func restore(
        displayedIndex: Int,
        using scrollProxy: ScrollViewProxy,
        isTargetReady: @MainActor @Sendable @escaping () -> Bool,
        setRestored: @MainActor @Sendable @escaping () -> Void,
        onRestored: (@MainActor @Sendable (Int) -> Void)?,
        attempt: Int
    ) {
        Task { @MainActor in
            await nextMainRunLoopTurn()
            withoutAnimation {
                scrollProxy.scrollTo(displayedIndex, anchor: .top)
            }
            await nextMainRunLoopTurn()
            guard isTargetReady() || attempt >= maximumRestoreAttempts else {
                restore(
                    displayedIndex: displayedIndex,
                    using: scrollProxy,
                    isTargetReady: isTargetReady,
                    setRestored: setRestored,
                    onRestored: onRestored,
                    attempt: attempt + 1
                )
                return
            }
            withoutAnimation {
                setRestored()
            }
            onRestored?(displayedIndex)
        }
    }

    private static func nextMainRunLoopTurn() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform {
                continuation.resume()
            }
        }
    }

    private static func withoutAnimation(_ action: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, action)
    }
}

extension View {
    func collectionsGridTracking(
        items: [CollectionCatalogItem],
        tracker: CollectionsGridScrollMemoryTracker,
        gridWidth: CGFloat? = nil,
        minimumItemWidth: CGFloat,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        visibleItemCount: Int
    ) -> some View {
        modifier(CollectionsGridTrackingModifier(items: items, tracker: tracker) { geometry in
            CollectionsGridVisibleRow(
                gridWidth: gridWidth ?? geometry.contentSize.width,
                contentOffsetY: geometry.contentOffset.y,
                minimumItemWidth: minimumItemWidth,
                columnSpacing: columnSpacing,
                rowSpacing: rowSpacing,
                visibleItemCount: visibleItemCount,
                viewportHeight: geometry.containerSize.height
            )
        })
    }

    func collectionsGridMemoryItem(
        displayedIndex: Int,
        tracker: CollectionsGridScrollMemoryTracker
    ) -> some View {
        onAppear {
            tracker.itemDidAppear(displayedIndex: displayedIndex)
        }
        .onDisappear {
            tracker.itemDidDisappear(displayedIndex: displayedIndex)
        }
    }

    func collectionsGridScrollMemoryRestoration(
        using scrollProxy: ScrollViewProxy,
        tracker: CollectionsGridScrollMemoryTracker,
        hasRestored: Binding<Bool>,
        onRestored: (@MainActor @Sendable (Int) -> Void)? = nil
    ) -> some View {
        onAppear {
            CollectionsGridScrollViewRestorer.restoreIfNeeded(
                using: scrollProxy,
                tracker: tracker,
                hasRestored: hasRestored,
                onRestored: onRestored
            )
        }
    }

    func collectionsGridScrollMemoryLifecycleFlush(
        tracker: CollectionsGridScrollMemoryTracker
    ) -> some View {
        modifier(CollectionsGridScrollMemoryLifecycleFlushModifier(tracker: tracker))
    }
}

private struct CollectionsGridTrackingModifier: ViewModifier {
    let items: [CollectionCatalogItem]
    let tracker: CollectionsGridScrollMemoryTracker
    let visibleRow: @Sendable (ScrollGeometry) -> CollectionsGridVisibleRow?
    @State private var row: CollectionsGridVisibleRow?
    @State private var windowID = UUID()

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CollectionsGridVisibleRow?.self, of: visibleRow) { _, row in
                self.row = row
                if let row {
                    tracker.visibleDisplayedIndexDidChange(row.firstDisplayedIndex)
                }
            }
            .onAppear { CollectionCoverRecovery.shared.start() }
            .task(id: row) { [row, windowID] in
                let names = row?.nearbyIndices.compactMap { index -> String? in
                    guard !items.isEmpty else { return nil }
                    let item = items[CollectionsGridLoop.sourceIndex(forDisplayedIndex: index, itemCount: items.count)]
                    return item.hasCover ? item.coverAssetName : nil
                } ?? []
                await PersistentCollectionCoverCache.shared.setPreloadWindow(names, owner: windowID)
            }
            .onReceive(
                NotificationCenter.default.publisher(for: collectionCoverActivationNotification)
                    .merge(with: NotificationCenter.default.publisher(for: .collectionCoverConnectionRecovered))
                    .receive(on: RunLoop.main)
            ) { _ in
                Task { [windowID] in await PersistentCollectionCoverCache.shared.retryPreloads(owner: windowID) }
            }
            .onDisappear {
                let previousID = windowID
                windowID = UUID()
                Task { await PersistentCollectionCoverCache.shared.setPreloadWindow([], owner: previousID) }
            }
    }
}

private struct CollectionsGridScrollMemoryLifecycleFlushModifier: ViewModifier {
    let tracker: CollectionsGridScrollMemoryTracker

    func body(content: Content) -> some View {
#if os(macOS)
        content
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSApplication.willResignActiveNotification
                )
            ) { _ in
                tracker.flush()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSApplication.willTerminateNotification
                )
            ) { _ in
                tracker.flush()
            }
            .onDisappear {
                tracker.flush()
            }
#elseif os(iOS) || os(tvOS) || os(visionOS)
        content
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication.willResignActiveNotification
                )
            ) { _ in
                tracker.flush()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: UIApplication.didEnterBackgroundNotification
                )
            ) { _ in
                tracker.flush()
            }
            .onDisappear {
                tracker.flush()
            }
#else
        content
            .onDisappear {
                tracker.flush()
            }
#endif
    }
}

nonisolated struct CollectionsGridVisibleRow: Equatable {
    let gridWidth: CGFloat
    let firstDisplayedIndex: Int
    private let before: Range<Int>
    private let after: Range<Int>

    var nearbyIndices: [Int] {
        Array(after) + before.reversed()
    }

    init?(
        gridWidth: CGFloat,
        contentOffsetY: CGFloat,
        minimumItemWidth: CGFloat,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        visibleItemCount: Int,
        viewportHeight: CGFloat
    ) {
        guard visibleItemCount > 0,
              contentOffsetY.isFinite,
              viewportHeight.isFinite,
              viewportHeight > 0,
              gridWidth.isFinite,
              gridWidth > 0,
              minimumItemWidth.isFinite,
              minimumItemWidth > 0,
              columnSpacing.isFinite,
              rowSpacing.isFinite else {
            return nil
        }

        let resolvedColumnSpacing = max(columnSpacing, 0)
        let columnCount = max(
            Int((gridWidth + resolvedColumnSpacing) / (minimumItemWidth + resolvedColumnSpacing)),
            1
        )
        let itemWidth = (
            gridWidth - CGFloat(columnCount - 1) * resolvedColumnSpacing
        ) / CGFloat(columnCount)
        let rowHeight = max(itemWidth + max(rowSpacing, 0), 1)
        let topRow = Int(max(contentOffsetY, 0) / rowHeight)
        self.gridWidth = gridWidth
        firstDisplayedIndex = min(topRow * columnCount, visibleItemCount - 1)
        let endRow = Int(ceil(max(contentOffsetY + viewportHeight, 0) / rowHeight))
        let end = min(endRow * columnCount, visibleItemCount)
        let distance = 2 * columnCount
        before = max(firstDisplayedIndex - distance, 0)..<firstDisplayedIndex
        after = end..<min(end + distance, visibleItemCount)
    }
}
