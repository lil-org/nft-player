import PlayerCatalog
import PlayerMediaCache
import PlayerPlayback
import UIKit

@MainActor
final class CollectionBrowserViewport {
    static let boundaryEpsilon: CGFloat = 0.75

    let collectionLayout = MobilePlayerCollectionBrowserLayout()
    let scroll = MobilePlayerCollectionBrowserScrollCoordinator()
    let imageSourcesCache: CollectionBrowseImageSourcesCache
    private(set) lazy var collectionView = MobilePlayerCollectionBrowserCollectionView(
        frame: .zero, collectionViewLayout: collectionLayout
    )

    init(imageSourcesCache: CollectionBrowseImageSourcesCache) {
        self.imageSourcesCache = imageSourcesCache
    }

    private var container: UIView { collectionView.superview ?? collectionView }
    private(set) var lastLayoutSize = CGSize.zero
    private var lastLayoutDisplayScale: CGFloat = 0
    var needsSafeAreaRefresh = false

    var browseSnapshot: PlayerCollectionBrowseSnapshot? {
        didSet {
            if oldValue?.collectionId != browseSnapshot?.collectionId
                || oldValue?.itemCount != browseSnapshot?.itemCount {
                needsAspectRefresh = false
            }
        }
    }
    private(set) var needsAspectRefresh = false
    var sampleTokenIndex: Int?
    var aspectState = MobilePlayerCollectionBrowserLayoutAspectState(
        aspectProfile: MobilePlayerBrowserAspectProfile(
            itemCount: 0,
            uniformImageSize: CGSize(width: 1, height: 1)
        ),
        placeholders: .sampled(PlayerMediaPlaceholderSpec(aspectRatio: nil))
    )
    private(set) var safeAreaInsets = UIEdgeInsets.zero
    private var hasCapturedInsets = false

    struct LayoutUpdate {
        let size: CGSize
        let displayScale: CGFloat
        let sizeChanged: Bool
        let scaleChanged: Bool
        let previousDecodeVariant: DownloadableMediaImageDecodeVariant
        let capturedInsets: UIEdgeInsets?
        let insetsChanged: Bool

        var geometryChanged: Bool { sizeChanged || scaleChanged || insetsChanged }
    }

    var gridMode: MobileCollectionBrowserGridMode {
        MobileCollectionBrowserGridMode(rawValue: aspectState.aspectProfile.columnCount) ?? .defaultMode
    }

    func imageSources(at tokenIndex: Int) -> CollectionBrowseImageSources? {
        imageSourcesCache.cachedImageSources(snapshot: browseSnapshot, tokenIndex: tokenIndex)
    }

    func apply(
        _ snapshot: PlayerCollectionBrowseSnapshot?, focus: Int?, mode: MobileCollectionBrowserGridMode,
        cached: MobilePlayerCollectionBrowserLayoutAspectState?
    ) {
        if browseSnapshot?.collectionId != snapshot?.collectionId || browseSnapshot?.itemCount != snapshot?.itemCount {
            sampleTokenIndex = focus ?? snapshot?.initialTokenIndex
        }
        browseSnapshot = snapshot
        if let cached {
            aspectState = cached
        } else {
            updateLayoutAspectProfile(snapshot: snapshot, focusedTokenIndex: focus, columnCount: mode.columnCount)
        }
    }

    func requestAspectRefresh() {
        if case .sampled = aspectState.placeholders { needsAspectRefresh = true }
    }

    enum AspectUpdate {
        case unchanged, placeholders, geometry
    }

    func refreshAspectIfNeeded(configureLayout: () -> Void) -> AspectUpdate {
        guard needsAspectRefresh, let browseSnapshot else { return .unchanged }
        needsAspectRefresh = false
        let next = makeLayoutAspectState(
            snapshot: browseSnapshot,
            columnCount: gridMode.columnCount,
            focusedTokenIndex: sampleTokenIndex,
            aspectRatioProfile: MobileCollectionBrowseMediaResolver.collectionBrowseAspectRatioProfile(snapshot: browseSnapshot)
        )
        guard next != aspectState else { return .unchanged }
        guard next.aspectProfile != aspectState.aspectProfile else {
            aspectState = next
            return .placeholders
        }
        let anchor = layoutAnchor()
        aspectState = next
        scroll.setApplyingPosition(true)
        configureLayout()
        collectionView.layoutIfNeeded()
        if let anchor, let frame = collectionLayout.browserLayout?.itemFrame(at: anchor.index) {
            let y = MobilePlayerBrowserGridTransition.targetContentOffsetY(
                anchorFrame: frame, anchorRelativeY: anchor.relativeY, anchorViewportY: anchor.viewportY
            )
            collectionView.setContentOffset(collectionView.clampedContentOffset(CGPoint(x: 0, y: y)), animated: false)
            if scroll.forcedFocusedTokenIndex != nil {
                commitFocus(anchor.index)
            } else {
                scroll.focusedTokenIndex = anchor.index
            }
        }
        collectionView.layoutIfNeeded()
        scroll.lastScrollOffsetY = collectionView.contentOffset.y
        scroll.setApplyingPosition(false)
        return .geometry
    }

    private func layoutAnchor() -> (index: Int, relativeY: CGFloat, viewportY: CGFloat)? {
        guard let index = currentAnchorTokenIndex(),
              let frame = collectionLayout.browserLayout?.itemFrame(at: index) else { return nil }
        let relativeY = MobilePlayerBrowserGridTransition.anchorRelativeY(
            contentY: currentFocalPoint().y, itemFrame: frame
        )
        let y = MobilePlayerBrowserGridTransition.anchorY(itemFrame: frame, relativeY: relativeY)
        return (index, relativeY, y - collectionView.contentOffset.y)
    }

    var configuredColumnCount: Int {
        collectionLayout.browserLayout?.columnCount ?? 0
    }

    var configuredPrefetchStride: Int {
        collectionLayout.browserLayout?.prefetchStride
            ?? MobilePlayerBrowserLayout.defaultColumnCount
    }

    var decodeVariant: DownloadableMediaImageDecodeVariant {
        guard let browserLayout = collectionLayout.browserLayout else {
            return .full
        }
        return MobilePlayerCollectionBrowserGridImageDecodeVariant.resolve(
            for: browserLayout,
            displayScale: displayScale
        )
    }

    func makeBrowserLayout(
        aspectProfile: MobilePlayerBrowserAspectProfile
    ) -> MobilePlayerBrowserLayout? {
        let viewportSize = container.bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return nil }

        return MobilePlayerBrowserLayout(
            viewportSize: viewportSize,
            displayScale: displayScale,
            topContentInset: safeAreaInsets.top,
            bottomContentInset: safeAreaInsets.bottom,
            aspectProfile: aspectProfile
        )
    }

    func layoutUpdate() -> LayoutUpdate {
        let size = container.bounds.size
        let scale = displayScale
        let sizeChanged = lastLayoutSize != .zero && lastLayoutSize != size
        let previousVariant = collectionLayout.browserLayout.map {
            MobilePlayerCollectionBrowserGridImageDecodeVariant.resolve(
                for: $0, displayScale: lastLayoutDisplayScale > 0 ? lastLayoutDisplayScale : scale
            )
        } ?? .full
        let insets = captureInsetsIfNeeded(sizeChanged: sizeChanged)
        let refreshInsets = insets.map { !hasCapturedInsets || (!sizeChanged && $0 != safeAreaInsets) }
        return LayoutUpdate(
            size: size,
            displayScale: scale,
            sizeChanged: sizeChanged,
            scaleChanged: lastLayoutDisplayScale > 0 && lastLayoutDisplayScale != scale,
            previousDecodeVariant: previousVariant,
            capturedInsets: insets,
            insetsChanged: refreshInsets ?? false
        )
    }

    private func captureInsetsIfNeeded(sizeChanged: Bool) -> UIEdgeInsets? {
        let captureTop = sizeChanged || !hasCapturedInsets
        guard captureTop || (needsSafeAreaRefresh && !scroll.isScrollMotionActive),
              let window = collectionView.window else { return nil }
        let scale = window.screen.scale
        func aligned(_ value: CGFloat) -> CGFloat {
            let inset = value.isFinite ? max(value, 0) : 0
            guard scale.isFinite, scale > 0 else { return inset }
            return (inset * scale).rounded() / scale
        }
        let insets = collectionView.safeAreaInsets
        return UIEdgeInsets(
            top: captureTop ? aligned(insets.top) : safeAreaInsets.top,
            left: 0, bottom: aligned(insets.bottom), right: 0
        )
    }

    func applyLayout(
        _ update: LayoutUpdate, interactionAnchor: Int?, install: (MobilePlayerBrowserLayout) -> Void
    ) -> Bool {
        let previousTop = safeAreaInsets.top
        let previousOffset = collectionView.contentOffset
        let previousRange = collectionView.verticalContentOffsetRange
        if let insets = update.capturedInsets {
            safeAreaInsets = insets
            hasCapturedInsets = true
            needsSafeAreaRefresh = false
        }
        let transition = MobilePlayerBrowserLayout.viewportTransition(
            previousViewportSize: lastLayoutSize,
            viewportSize: update.size,
            needsGeometryRefresh: update.scaleChanged || update.insetsChanged,
            displayScale: update.displayScale,
            topContentInset: safeAreaInsets.top,
            bottomContentInset: safeAreaInsets.bottom,
            aspectProfile: aspectState.aspectProfile,
            forcedTokenIndex: scroll.forcedFocusedTokenIndex,
            interactionAnchorTokenIndex: interactionAnchor,
            focusedTokenIndex: scroll.focusedTokenIndex
        )
        let wasApplyingPosition = scroll.isApplyingPosition
        if transition.needsLayout {
            scroll.setApplyingPosition(true)
            if let layout = transition.layout { install(layout) }
            collectionView.layoutIfNeeded()
        }
        if transition.geometryChanged, !transition.needsInitialLayout {
            if update.sizeChanged || update.scaleChanged, let retained = transition.retainedFocusTokenIndex {
                centerContent(on: retained)
                commitFocus(retained)
            } else if update.insetsChanged {
                restoreContentPositionAfterSafeAreaChange(
                    previousContentOffset: previousOffset,
                    previousTopContentInset: previousTop,
                    previousVerticalContentOffsetRange: previousRange,
                    retainedFocusTokenIndex: transition.retainedFocusTokenIndex
                )
            }
        }
        if transition.needsLayout { scroll.lastScrollOffsetY = collectionView.contentOffset.y }
        scroll.setApplyingPosition(wasApplyingPosition)
        lastLayoutSize = update.size
        lastLayoutDisplayScale = update.displayScale
        return transition.geometryChanged
    }

    var displayScale: CGFloat {
        let traitScale = container.traitCollection.displayScale
        if traitScale.isFinite, traitScale > 0 {
            return traitScale
        }
        let windowScale = container.window?.screen.scale ?? 0
        return windowScale.isFinite && windowScale > 0 ? windowScale : 3
    }

    private func restoreContentPositionAfterSafeAreaChange(
        previousContentOffset: CGPoint,
        previousTopContentInset: CGFloat,
        previousVerticalContentOffsetRange: ClosedRange<CGFloat>,
        retainedFocusTokenIndex: Int?
    ) {
        let restoredContentOffset = contentOffsetAfterSafeAreaChange(
            previousContentOffset: previousContentOffset,
            previousTopContentInset: previousTopContentInset,
            previousVerticalContentOffsetRange:
                previousVerticalContentOffsetRange
        )
        let appliedOffsetDeltaY =
            restoredContentOffset.y - previousContentOffset.y
        collectionView.setContentOffset(restoredContentOffset, animated: false)
        scroll.adjustDragStartContentOffset(
            by: appliedOffsetDeltaY
        )

        if let retainedFocusTokenIndex {
            commitFocus(retainedFocusTokenIndex)
        } else {
            retainFocus(nil)
        }
    }

    private func contentOffsetAfterSafeAreaChange(
        previousContentOffset: CGPoint,
        previousTopContentInset: CGFloat,
        previousVerticalContentOffsetRange: ClosedRange<CGFloat>
    ) -> CGPoint {
        let restoredContentOffsetY =
            MobilePlayerBrowserLayout.contentOffsetYAfterSafeAreaChange(
                previousContentOffsetY: previousContentOffset.y,
                previousRange: previousVerticalContentOffsetRange,
                updatedRange: collectionView.verticalContentOffsetRange,
                topContentInsetDelta:
                    safeAreaInsets.top
                        - previousTopContentInset,
                boundaryEpsilon: Self.boundaryEpsilon
            )
        return collectionView.clampedContentOffset(
            CGPoint(
                x: previousContentOffset.x,
                y: restoredContentOffsetY
            )
        )
    }

    struct Snapshot {
        let contentOffset: CGPoint
        let size: CGSize
        let displayScale: CGFloat
        let insets: UIEdgeInsets
        let verticalRange: ClosedRange<CGFloat>
        let collection: PlayerCollectionBrowseSnapshot?
        let aspectState: MobilePlayerCollectionBrowserLayoutAspectState
        let sampleTokenIndex: Int?
        let scroll: MobilePlayerCollectionBrowserScrollCoordinator.Snapshot
    }

    func snapshot() -> Snapshot {
        Snapshot(
            contentOffset: collectionView.contentOffset,
            size: collectionView.bounds.size,
            displayScale: lastLayoutDisplayScale > 0 ? lastLayoutDisplayScale : displayScale,
            insets: safeAreaInsets,
            verticalRange: collectionView.verticalContentOffsetRange,
            collection: browseSnapshot,
            aspectState: aspectState,
            sampleTokenIndex: sampleTokenIndex,
            scroll: scroll.snapshot()
        )
    }

    func restore(_ saved: Snapshot, reload: () -> Void, reconcile: () -> Void) {
        scroll.setApplyingPosition(true)
        browseSnapshot = saved.collection
        aspectState = saved.aspectState
        sampleTokenIndex = saved.sampleTokenIndex
        reload()
        collectionView.layoutIfNeeded()

        let sameSize = saved.size == collectionView.bounds.size && saved.displayScale == displayScale
        let exactGeometry = sameSize && saved.insets == safeAreaInsets
            && saved.verticalRange == collectionView.verticalContentOffsetRange
        if sameSize {
            let offset = exactGeometry ? saved.contentOffset : contentOffsetAfterSafeAreaChange(
                previousContentOffset: saved.contentOffset,
                previousTopContentInset: saved.insets.top,
                previousVerticalContentOffsetRange: saved.verticalRange
            )
            collectionView.setContentOffset(offset, animated: false)
        } else if let focus = saved.scroll.forcedFocusedTokenIndex ?? saved.scroll.focusedTokenIndex {
            centerContent(on: focus)
        } else {
            collectionView.setContentOffset(collectionView.clampedContentOffset(saved.contentOffset), animated: false)
        }
        collectionView.layoutIfNeeded()
        reconcile()
        scroll.restore(
            saved.scroll,
            exactGeometry: exactGeometry,
            currentOffsetY: collectionView.contentOffset.y,
            makeBias: makeFocalBias(for:)
        )
    }

    func position(at index: Int, forceCenter: Bool) {
        if forceCenter || !isTokenFullyVisible(index) { centerContent(on: index) }
        commitFocus(index)
        collectionView.layoutIfNeeded()
    }

    func centerContent(on tokenIndex: Int) {
        guard let browseSnapshot,
              (0..<browseSnapshot.itemCount).contains(tokenIndex) else {
            return
        }

        collectionView.layoutIfNeeded()
        let indexPath = IndexPath(item: tokenIndex, section: 0)
        guard let attributes = collectionView.collectionViewLayout.layoutAttributesForItem(at: indexPath) else {
            collectionView.scrollToItem(
                at: indexPath,
                at: .centeredVertically,
                animated: false
            )
            return
        }

        let proposedOffsetY: CGFloat
        if let focalGeometry {
            proposedOffsetY = focalGeometry.contentOffsetY(
                anchoringFocalY: attributes.frame.midY
            )
        } else {
            proposedOffsetY = attributes.frame.midY - collectionView.bounds.height / 2
        }
        collectionView.setContentOffset(
            collectionView.clampedContentOffset(CGPoint(x: 0, y: proposedOffsetY)),
            animated: false
        )
    }

    var hasViewedToEnd: Bool {
        guard let browseSnapshot,
              browseSnapshot.itemCount > 0,
              let attributes = collectionView.collectionViewLayout.layoutAttributesForItem(
                at: IndexPath(item: browseSnapshot.itemCount - 1, section: 0)
              ) else {
            return false
        }
        return PlayerCollectionScrollPolicy.hasViewedToEnd(
            finalItemFrame: attributes.frame,
            viewport: collectionView.bounds,
            maximumContentOffsetY: collectionView.verticalContentOffsetRange.upperBound,
            epsilon: Self.boundaryEpsilon
        ) && browseSnapshot.isFinalArtworkPlayable
    }

    private func isTokenFullyVisible(_ tokenIndex: Int) -> Bool {
        let indexPath = IndexPath(item: tokenIndex, section: 0)
        guard let attributes = collectionView.collectionViewLayout.layoutAttributesForItem(at: indexPath) else {
            return false
        }
        return PlayerCollectionScrollPolicy.isItemFullyVisible(
            frame: attributes.frame,
            viewport: collectionView.bounds,
            epsilon: Self.boundaryEpsilon
        )
    }

    func releaseRetainedFocusForOutwardPullIfNeeded(_ scrollView: UIScrollView) {
        guard scroll.forcedFocusedTokenIndex != nil else { return }
        let verticalRange = collectionView.verticalContentOffsetRange
        guard verticalRange.upperBound - verticalRange.lowerBound > Self.boundaryEpsilon else {
            return
        }
        let contentOffsetY = scrollView.contentOffset.y
        let isOutwardPull = contentOffsetY < verticalRange.lowerBound - Self.boundaryEpsilon
            || contentOffsetY > verticalRange.upperBound + Self.boundaryEpsilon
        guard isOutwardPull else { return }
        retainFocus(nil)
    }

    func currentAnchorTokenIndex() -> Int? {
        guard let browseSnapshot,
              let browserLayout = collectionLayout.browserLayout else {
            return nil
        }

        let candidateIndex = browserLayout.anchorItemIndex(
            near: currentFocalPoint(),
            in: collectionView.bounds
        )
        return scroll.resolvedAnchor(
            candidate: candidateIndex, itemCount: browseSnapshot.itemCount, columnCount: configuredColumnCount
        )
    }

    func retainFocus(_ index: Int?) {
        scroll.retainFocus(index, bias: index.flatMap { makeFocalBias(for: $0) })
    }

    func commitFocus(_ index: Int) {
        scroll.commitFocus(index, bias: makeFocalBias(for: index))
    }

    func currentFocalPoint() -> CGPoint {
        let viewport = collectionView.bounds
        guard let focalGeometry else { return CGPoint(x: viewport.midX, y: viewport.midY) }
        let point = focalGeometry.focalPoint(at: collectionView.contentOffset.y)
        return scroll.adjustedFocalPoint(point, geometry: focalGeometry)
    }

    private var focalGeometry: PlayerCollectionScrollFocalGeometry? {
        guard let browseSnapshot,
              browseSnapshot.itemCount > 0,
              configuredColumnCount > 0,
              collectionView.bounds.width > 0,
              collectionView.bounds.height > 0,
              let browserLayout = collectionLayout.browserLayout,
              let firstItemFrame = browserLayout.itemFrame(at: 0),
              let lastItemFrame = browserLayout.itemFrame(
                at: browseSnapshot.itemCount - 1
              ) else {
            return nil
        }

        let lastRowFirstIndex = ((browseSnapshot.itemCount - 1) / configuredColumnCount)
            * configuredColumnCount
        let lastRowFocalEntryY: CGFloat
        if lastRowFirstIndex > 0,
           let previousRowFrame = browserLayout.itemFrame(
                at: lastRowFirstIndex - configuredColumnCount
           ) {
            lastRowFocalEntryY = (
                previousRowFrame.midY + lastItemFrame.midY
            ) / 2
        } else {
            lastRowFocalEntryY = firstItemFrame.midY
        }

        let verticalRange = collectionView.verticalContentOffsetRange
        return PlayerCollectionScrollFocalGeometry(
            minimumOffsetY: verticalRange.lowerBound,
            maximumOffsetY: verticalRange.upperBound,
            viewportHeight: collectionView.bounds.height,
            viewportCenterX: collectionView.bounds.midX,
            firstItemCenter: CGPoint(
                x: firstItemFrame.midX,
                y: firstItemFrame.midY
            ),
            lastItemCenter: CGPoint(
                x: lastItemFrame.midX,
                y: lastItemFrame.midY
            ),
            lastRowFocalEntryY: lastRowFocalEntryY
        )
    }

    private func makeFocalBias(for tokenIndex: Int) -> PlayerCollectionScrollFocalBias? {
        guard let focalGeometry,
              let attributes = collectionView.collectionViewLayout.layoutAttributesForItem(
                at: IndexPath(item: tokenIndex, section: 0)
              ) else {
            return nil
        }

        let contentOffsetY = collectionView.clampedVerticalContentOffsetY(collectionView.contentOffset.y)
        let standardFocalPoint = focalGeometry.focalPoint(at: contentOffsetY)
        let targetCenterY = attributes.frame.midY
        let rowTravel = max(
            collectionLayout.browserLayout?
                .minimumAdjacentRowCenterDistance(
                    containingItemAt: tokenIndex
                ) ?? attributes.frame.height + (
                    collectionLayout.browserLayout?.interItemSpacing
                        ?? MobilePlayerBrowserLayout.itemSpacing
                ),
            1
        )
        return PlayerCollectionScrollFocalBias(
            referenceFocalY: standardFocalPoint.y,
            deltaY: targetCenterY - standardFocalPoint.y,
            decayDistance: max(
                abs(targetCenterY - standardFocalPoint.y),
                rowTravel
            )
        )
    }

    func projectedBrowserTokenRange(
        around tokenIndex: Int,
        direction: DownloadableMediaCache.PrefetchDirection,
        refreshDistance: Int
    ) -> ClosedRange<Int>? {
        guard let browseSnapshot,
              browseSnapshot.itemCount > 0,
              let browserLayout = collectionLayout.browserLayout else {
            return nil
        }
        let lastTokenIndex = browseSnapshot.itemCount - 1
        let targetTokenIndex: Int
        switch direction {
        case .forward:
            let target = tokenIndex.addingReportingOverflow(refreshDistance)
            targetTokenIndex = target.overflow
                ? lastTokenIndex
                : min(target.partialValue, lastTokenIndex)
        case .backward:
            let target = tokenIndex.subtractingReportingOverflow(refreshDistance)
            targetTokenIndex = target.overflow
                ? 0
                : max(target.partialValue, 0)
        }
        guard let targetFrame = browserLayout.itemFrame(at: targetTokenIndex) else {
            return nil
        }
        let projectedContentOffsetY = collectionView.clampedVerticalContentOffsetY(
            focalGeometry?.contentOffsetY(anchoringFocalY: targetFrame.midY)
                ?? targetFrame.midY - collectionView.bounds.height / 2
        )
        let projectedViewport = CGRect(
            x: collectionView.bounds.minX,
            y: projectedContentOffsetY,
            width: collectionView.bounds.width,
            height: collectionView.bounds.height
        )
        let candidates = browserLayout.candidateItemIndices(
            intersecting: projectedViewport
        )
        guard let first = candidates.first,
              let last = candidates.last else {
            return nil
        }
        return first...last
    }
}

extension CollectionBrowserViewport: CollectionBrowserImageViewport {
    var collectionID: String? { browseSnapshot?.collectionId }
    var requiredImageQuality: CollectionBrowseImageQuality { gridMode.requiredImageQuality }
    var baseColumnCount: Int { gridMode.columnCount }
    var isApplyingPosition: Bool { scroll.isApplyingPosition }
    var isForegroundActive: Bool { collectionView.window?.windowScene?.activationState == .foregroundActive }
    var visibleIndexPaths: [IndexPath] { collectionView.indexPathsForVisibleItems }
    var visibleCells: [MobilePlayerCollectionBrowserCell] {
        collectionView.visibleCells.compactMap { $0 as? MobilePlayerCollectionBrowserCell }
    }

    func cell(at indexPath: IndexPath) -> MobilePlayerCollectionBrowserCell? {
        collectionView.cellForItem(at: indexPath) as? MobilePlayerCollectionBrowserCell
    }
}
