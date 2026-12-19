// ∅ 2026 lil org

import SwiftUI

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
    func collectionsGridScrollMemoryTracking(
        tracker: CollectionsGridScrollMemoryTracker,
        gridWidth: CGFloat? = nil,
        minimumItemWidth: CGFloat,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        visibleItemCount: Int
    ) -> some View {
        onScrollGeometryChange(for: CollectionsGridVisibleRow?.self) { geometry in
            CollectionsGridVisibleRow(
                gridWidth: gridWidth ?? geometry.contentSize.width,
                contentOffsetY: geometry.contentOffset.y,
                minimumItemWidth: minimumItemWidth,
                columnSpacing: columnSpacing,
                rowSpacing: rowSpacing,
                visibleItemCount: visibleItemCount
            )
        } action: { _, row in
            guard let row else { return }
            tracker.visibleDisplayedIndexDidChange(row.firstDisplayedIndex)
        }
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

    init?(
        gridWidth: CGFloat,
        contentOffsetY: CGFloat,
        minimumItemWidth: CGFloat,
        columnSpacing: CGFloat,
        rowSpacing: CGFloat,
        visibleItemCount: Int
    ) {
        guard visibleItemCount > 0,
              contentOffsetY.isFinite,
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
    }
}
