import UIKit
import os
import PlayerCatalog
import PlayerPlayback

private let gridModeCoordinatorSignposter = OSSignposter(
    subsystem: Bundle.main.bundleIdentifier ?? "org.lil.nft-player",
    category: "GridModeCoordinator"
)

private struct CachedGridModeDestination {
    let anchorTokenIndex: Int
    let layoutAspectState: MobilePlayerCollectionBrowserLayoutAspectState
    let layout: MobilePlayerBrowserLayout
}

/// Excludes the initial token because settled-position echoes do not change geometry.
private struct GridModeGeometryCacheIdentity: Equatable {
    let collectionId: String
    let itemCount: Int
    let viewportSize: CGSize
    let displayScale: CGFloat
    let topContentInset: CGFloat
    let bottomContentInset: CGFloat
}

private struct CachedGridModeGeometry {
    let layoutAspectState: MobilePlayerCollectionBrowserLayoutAspectState
    let layout: MobilePlayerBrowserLayout
}

private struct GridModeGeometryCache {
    let identity: GridModeGeometryCacheIdentity
    var geometries: [MobileCollectionBrowserGridMode: CachedGridModeGeometry]
}

private struct GridModeGeometryPrewarmPlan {
    let identity: GridModeGeometryCacheIdentity
    var modes: [MobileCollectionBrowserGridMode]
}

@MainActor
protocol CollectionBrowserGridHost: AnyObject {
    var hasPreparedTransition: Bool { get }
    func endScrollMotionAndResetDragState()
    func settleCurrentPosition()
    func prepareCurrentImageWindowIfPossible()
    func settleAfterApplyingPendingWindowSafeAreaRefresh()
    func reloadVisibleCells()
}

@MainActor
final class MobilePlayerCollectionBrowserGridModeCoordinator: NSObject,
    UIGestureRecognizerDelegate {
    private let frameDriver: any GridTransitionFrameDriving
    private let coverRenderer: MobilePlayerGridTransitionCoverRenderer
    private weak var viewportView: UIView?
    private weak var host: (any CollectionBrowserGridHost)?
    private weak var viewport: CollectionBrowserViewport?
    private var collectionView: MobilePlayerCollectionBrowserCollectionView? { viewport?.collectionView }
    private var browserCollectionLayout: MobilePlayerCollectionBrowserLayout? { viewport?.collectionLayout }
    private var scrollCoordinator: MobilePlayerCollectionBrowserScrollCoordinator? { viewport?.scroll }
    private var imagePipeline: MobilePlayerCollectionBrowserImagePipeline?
    private var isInvalidated = false

    private var renderer: MobilePlayerCollectionBrowserGridRenderer?
    private var pinchRecognizer: UIPinchGestureRecognizer?
    private var geometryPrewarmUpdate: PendingMainQueueUpdate?
    private var transitionRuntime: PlayerBrowserGridTransitionRuntime
    private var effectDrainDepth = 0
    private var contentOffsetRestorationDepth = 0
    private var settleContentOffsetY: CGFloat?
    private var settlePanMaximumNumberOfTouches: Int?
    private var geometryCache: GridModeGeometryCache?
    private var geometryPrewarmPlan: GridModeGeometryPrewarmPlan?
    private var destinationCache = [
        MobileCollectionBrowserGridMode: CachedGridModeDestination
    ]()
    private var lastPinchViewLocation: CGPoint?
    private var settlingReanchorCount = 0

    init(
        commitSnapshotFactory: @escaping (UIView) -> UIView?,
        frameDriver: (any GridTransitionFrameDriving)? = nil
    ) {
        self.frameDriver = frameDriver
            ?? GridTransitionDisplayLinkFrameDriver()
        self.coverRenderer = MobilePlayerGridTransitionCoverRenderer(
            snapshotFactory: commitSnapshotFactory
        )
        self.transitionRuntime = PlayerBrowserGridTransitionRuntime(
            configuration: .init(
                coverFadeDuration:
                    MobilePlayerCollectionBrowserTransitionPresentation
                        .contentFadeDuration,
                coverRemovalGrace: 0.05,
                rendererFadeDuration:
                    GridPlaneRenderer.contentFadeOutDuration,
                firstImageFadeWindow: 1.5
            )
        )
        super.init()
    }

    func configure(
        viewport: CollectionBrowserViewport,
        viewportView: UIView,
        imagePipeline: MobilePlayerCollectionBrowserImagePipeline,
        host: any CollectionBrowserGridHost,
        rendererContentAccess: MobilePlayerCollectionBrowserGridRenderer.ContentAccess
    ) {
        guard !isInvalidated, renderer == nil else { return }
        self.viewport = viewport
        self.viewportView = viewportView
        self.imagePipeline = imagePipeline
        self.host = host
        let collectionView = viewport.collectionView
        (frameDriver as? GridTransitionDisplayLinkFrameDriver)?.viewportView = viewportView
        renderer = MobilePlayerCollectionBrowserGridRenderer(
            collectionView: collectionView,
            viewportView: viewportView,
            contentAccess: rendererContentAccess
        )
        let recognizer = UIPinchGestureRecognizer(
            target: self,
            action: #selector(handlePinch(_:))
        )
        recognizer.delegate = self
        pinchRecognizer = recognizer
        viewportView.addGestureRecognizer(recognizer)
        geometryPrewarmUpdate = PendingMainQueueUpdate(
            action: { [weak self] in
                self?.prewarmNextGeometry()
            }
        )
    }

    var hasInteractionState: Bool {
        transitionRuntime.phase != .idle
    }

    var gridMode: MobileCollectionBrowserGridMode {
        viewport?.gridMode ?? .defaultMode
    }

    func viewportRenderCells(
        at tokenIndex: Int?
    ) -> [MobilePlayerCollectionBrowserCell] {
        guard let renderer else { return [] }
        guard let tokenIndex else { return renderer.viewportRenderCells }
        return renderer.viewportRenderCells(at: tokenIndex)
    }

    var isRendererActive: Bool {
        renderer?.isActive == true
    }

    @discardableResult
    func reconcilePublishedImageSources() -> Bool {
        guard !isInvalidated else { return false }
        return renderer?.reconcilePublishedImageSources() == true
    }

    var blocksSelection: Bool {
        transitionRuntime.blocksSelection
    }

    var fadesFirstImage: Bool {
        transitionRuntime.fadesFirstImage(at: frameDriver.now)
    }

    func makeMenu() -> UIMenu {
        let currentMode = gridMode
        let actions = MobileCollectionBrowserGridMode.allCases.reversed().map {
            mode in
            UIAction(
                title: menuTitle(for: mode),
                image: UIImage(systemName: menuSystemImageName(for: mode)),
                state: mode == currentMode ? .on : .off
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard self?.setGridMode(mode) == true else { return }
                    Haptic.selectionChanged()
                }
            }
        }
        return UIMenu(
            options: [.displayInline, .singleSelection, .displayAsPalette],
            children: actions
        )
    }

    @discardableResult
    func setGridMode(_ mode: MobileCollectionBrowserGridMode) -> Bool {
        guard !isInvalidated,
              let viewport,
              let browseSnapshot = viewport.browseSnapshot else {
            return false
        }
        let initialMode = gridMode
        guard mode != initialMode,
              viewport.scroll.isActive,
              !viewport.scroll.isApplyingPosition,
              !hasInteractionState,
              host?.hasPreparedTransition == false else {
            return false
        }

        let retainedTokenIndex = gridModeAnchorTokenIndex()
            ?? browseSnapshot.initialTokenIndex
        let ratios = viewport.scroll.hasFinishedInitialPositioning
            ? makeGridModeRatios(fromMode: initialMode)
            : []
        let output = transitionRuntime.handle(
            .menuSelected(
                fromMode: initialMode,
                toMode: mode,
                reduceMotion: UIAccessibility.isReduceMotionEnabled
            ),
            at: frameDriver.now,
            ratioProvider: { fromMode in
                fromMode == initialMode ? ratios : []
            }
        )
        return applyRuntimeOutput(
            output,
            transitionAnchor: { [weak self] in
                guard let self else { return nil }
                return self.makeGestureAnchor(
                    tokenIndex: retainedTokenIndex,
                    preferredContentPoint: self.gridModeVisualFocalPoint()
                )
            }
        )
    }

    func didConfigureCell(
        _ cell: MobilePlayerCollectionBrowserCell,
        at indexPath: IndexPath
    ) {
        renderer?.didConfigureCell(cell, at: indexPath)
    }

    func willDisplayCell(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
        renderer?.willDisplayCell(cell, at: indexPath)
    }

    func didEndDisplayingCell(
        _ cell: UICollectionViewCell,
        at indexPath: IndexPath
    ) {
        renderer?.didEndDisplayingCell(cell, at: indexPath)
    }

    enum GeometryChangePreparation {
        case ready(anchorTokenIndex: Int?)
        case retryAfterInteractionFinishes
    }

    func prepareForGeometryChange(
        _ geometryChanged: Bool
    ) -> GeometryChangePreparation {
        guard !isInvalidated, geometryChanged else {
            return .ready(anchorTokenIndex: nil)
        }
        var anchorTokenIndex: Int?
        if hasInteractionState {
            anchorTokenIndex = renderer?.anchorTokenIndex
            interruptInteractionIfNeeded()
            guard !hasInteractionState else {
                return .retryAfterInteractionFinishes
            }
        }
        removeTransitionCover()
        return .ready(anchorTokenIndex: anchorTokenIndex)
    }

    func interruptInteractionIfNeeded() {
        guard !isInvalidated else { return }
        let coverAtEntry = transitionRuntime.activeCover?.id
        defer {
            if transitionRuntime.activeCover?.id == coverAtEntry {
                removeTransitionCover()
            }
        }
        guard hasInteractionState else { return }
        lastPinchViewLocation = nil
        let output = transitionRuntime.handle(
            .interrupt,
            at: frameDriver.now
        )
        applyRuntimeOutput(output, transitionAnchor: nil)
        if transitionRuntime.phase == .idle {
            scheduleGeometryPrewarmIfPossible()
        }
    }

    @discardableResult
    func finalizeInterruptibleSettle() -> Bool {
        guard hasInterruptibleSettle,
              contentOffsetRestorationDepth == 0 else {
            return false
        }
        interruptInteractionIfNeeded()
        return transitionRuntime.phase == .idle
    }

    func prepareForDragging() {
        guard !isInvalidated else { return }
        interruptSettleForDragIfNeeded()
        removeTransitionCover()
    }

    func dragDidBeginScrollMotion() {
        cancelGeometryPrewarming()
    }

    struct ScrollObservation {
        let shouldContinue: Bool
        let settlesAfterImmediateOffset: Bool
    }

    func observeScrollDuringGridMode(
        _ scrollView: UIScrollView
    ) -> ScrollObservation {
        guard !isInvalidated else {
            return ScrollObservation(
                shouldContinue: true,
                settlesAfterImmediateOffset: false
            )
        }
        if contentOffsetRestorationDepth > 0 {
            _ = scrollCoordinator?.observeContentOffset(
                scrollView.contentOffset.y
            )
            return ScrollObservation(
                shouldContinue: false,
                settlesAfterImmediateOffset: false
            )
        }
        if let snapshotContentOffset = transitionRuntime.activeCover?
            .contentOffset,
           effectDrainDepth == 0,
           scrollView.contentOffset != snapshotContentOffset {
            removeTransitionCover()
        }
        return ScrollObservation(
            shouldContinue: true,
            settlesAfterImmediateOffset:
                resolveScrollObservedDuringSettle(scrollView)
        )
    }

    func contentOffsetTarget(
        for requestedContentOffset: CGPoint,
        animated: Bool
    ) -> (target: CGPoint, settlesAfterApplying: Bool) {
        guard !isInvalidated, let collectionView else {
            return (requestedContentOffset, false)
        }
        let requestedDeltaY = requestedContentOffset.y
            - collectionView.contentOffset.y
        guard requestedDeltaY.isFinite else {
            return (collectionView.contentOffset, false)
        }
        guard requestedDeltaY != 0 else {
            guard transitionRuntime.phase == .settling else {
                return (requestedContentOffset, false)
            }
            return (
                CGPoint(
                    x: collectionView.canonicalContentOffsetX,
                    y: requestedContentOffset.y
                ),
                false
            )
        }
        guard finalizeInterruptibleSettle() else {
            if transitionRuntime.phase == .idle,
               effectDrainDepth == 0 {
                removeTransitionCover()
            }
            return (requestedContentOffset, false)
        }
        let target = collectionView.clampedContentOffset(CGPoint(
            x: collectionView.contentOffset.x,
            y: collectionView.contentOffset.y + requestedDeltaY
        ))
        return (
            target,
            !animated || target == collectionView.contentOffset
        )
    }

    func settleAfterImmediateOffsetIfPossible() {
        guard !isInvalidated,
              let viewport,
              let collectionView,
              transitionRuntime.phase == .idle,
              !viewport.scroll.isApplyingPosition,
              !collectionView.isTracking,
              !collectionView.isDragging,
              !collectionView.isDecelerating,
              !viewport.scroll.isScrollMotionActive else {
            return
        }
        host?
            .settleAfterApplyingPendingWindowSafeAreaRefresh()
    }

    func discardTransitionCover() {
        guard !isInvalidated else { return }
        removeTransitionCover()
    }

    func scheduleGeometryPrewarmIfPossible() {
        guard !isInvalidated,
              let context = geometryPrewarmContext(),
              let browserLayout = browserCollectionLayout?.browserLayout,
              let viewport,
              let currentMode = MobileCollectionBrowserGridMode(
                  rawValue: viewport.aspectState.aspectProfile.columnCount
              ) else {
            cancelGeometryPrewarming()
            return
        }

        let identity = ensureGeometryCache(snapshot: context.snapshot)
        geometryCache?.geometries[currentMode] = CachedGridModeGeometry(
            layoutAspectState: viewport.aspectState,
            layout: browserLayout
        )

        let missingModes = MobileCollectionBrowserGridMode.allCases
            .filter { geometryCache?.geometries[$0] == nil }
            .sorted { lhs, rhs in
                let lhsDistance = abs(
                    lhs.columnCount - currentMode.columnCount
                )
                let rhsDistance = abs(
                    rhs.columnCount - currentMode.columnCount
                )
                if lhsDistance == rhsDistance {
                    return lhs.columnCount < rhs.columnCount
                }
                return lhsDistance < rhsDistance
            }
        guard !missingModes.isEmpty else {
            cancelGeometryPrewarming()
            return
        }

        geometryPrewarmUpdate?.invalidate()
        geometryPrewarmPlan = GridModeGeometryPrewarmPlan(
            identity: identity,
            modes: missingModes
        )
        geometryPrewarmUpdate?.schedule()
    }

    func cancelGeometryPrewarming() {
        geometryPrewarmUpdate?.invalidate()
        geometryPrewarmPlan = nil
    }

    func resetGeometryState() {
        cancelGeometryPrewarming()
        geometryCache = nil
    }

    func configureCollectionLayout() {
        guard let viewport, let layout = viewport.makeBrowserLayout(aspectProfile: viewport.aspectState.aspectProfile) else {
            return
        }
        installCollectionLayout(layout)
    }

    func installCollectionLayout(
        _ browserLayout: MobilePlayerBrowserLayout
    ) {
        guard let viewport, let imagePipeline else { return }
        let thumbnailWindowCadenceChanged =
            viewport.configuredPrefetchStride != browserLayout.prefetchStride
                || viewport.configuredColumnCount != browserLayout.columnCount
        viewport.collectionLayout.browserLayout = browserLayout
        if thumbnailWindowCadenceChanged {
            imagePipeline.resetThumbnailWindow()
        }
        viewport.collectionView.scrollIndicatorInsets = viewport.safeAreaInsets
        scheduleGeometryPrewarmIfPossible()
    }

    func applyBrowseSnapshot(
        _ snapshot: PlayerCollectionBrowseSnapshot?,
        sampledAround focusedTokenIndex: Int?,
        gridMode: MobileCollectionBrowserGridMode
    ) {
        guard !isInvalidated,
              let viewport,
              let collectionView,
              let viewportView,
              let imagePipeline else {
            return
        }
        cancelGeometryPrewarming()
        let cachedGeometry: CachedGridModeGeometry?
        if let snapshot {
            ensureGeometryCache(snapshot: snapshot)
            cachedGeometry = geometryCache?.geometries[gridMode]
        } else {
            geometryCache = nil
            cachedGeometry = nil
        }
        let wasActive = viewport.scroll.isActive
        viewport.apply(snapshot, focus: focusedTokenIndex, mode: gridMode, cached: cachedGeometry?.layoutAspectState)
        imagePipeline.cancelVisibleCellImageLoads()
        let isOnScreen = wasActive && viewportView.window != nil
        let carryoverSources = isOnScreen
            ? captureVisibleCarryoverSources(
                anchorTokenIndex: focusedTokenIndex
            )
            : []
        if isOnScreen {
            transitionRuntime.beginFirstImageFade(at: frameDriver.now)
            reconcileFrameDriving()
        }
        imagePipeline.resetVisibleCellTracking()
        collectionView.reloadData()
        if let cachedGeometry {
            installCollectionLayout(cachedGeometry.layout)
        } else {
            configureCollectionLayout()
        }
        collectionView.layoutIfNeeded()
        imagePipeline.reconcileVisibleCells()
        if !carryoverSources.isEmpty {
            installCarryoverContent(
                sources: carryoverSources,
                anchorTokenIndex: focusedTokenIndex
            )
        }
    }

#if DEBUG
    struct LifecycleStateForTesting: Equatable {
        let isInvalidated: Bool
        let hasPendingPinchFrame: Bool
        let hasPendingGeometryPrewarm: Bool
        let isSettleDisplayLinkActive: Bool
        let isInteractionFadeDisplayLinkActive: Bool
        let isFrameDriverActive: Bool
        let hasCommitSnapshot: Bool
        let isRendererActive: Bool
        let isPinchRecognizerAttached: Bool
        let isDrainingEffects: Bool
        let isRestoringContentOffset: Bool
        let settlingReanchorCount: Int
    }

    var lifecycleStateForTesting: LifecycleStateForTesting {
        LifecycleStateForTesting(
            isInvalidated: isInvalidated,
            hasPendingPinchFrame: transitionRuntime.hasPendingPinchFrame,
            hasPendingGeometryPrewarm: geometryPrewarmPlan != nil,
            isSettleDisplayLinkActive:
                transitionRuntime.needsSettleFrames,
            isInteractionFadeDisplayLinkActive:
                transitionRuntime.needsInteractionFadeFrames,
            isFrameDriverActive: frameDriver.isRunning,
            hasCommitSnapshot:
                transitionRuntime.hasCover && coverRenderer.hasCover,
            isRendererActive: renderer?.isActive == true,
            isPinchRecognizerAttached: pinchRecognizer?.view != nil,
            isDrainingEffects: effectDrainDepth > 0,
            isRestoringContentOffset: contentOffsetRestorationDepth > 0,
            settlingReanchorCount: settlingReanchorCount
        )
    }
#endif

#if DEBUG || targetEnvironment(simulator)
    func handleGridModePinchForTesting(
        _ recognizer: UIPinchGestureRecognizer
    ) {
        handlePinch(recognizer)
    }
#endif

    private func prewarmNextGeometry() {
        guard !isInvalidated,
              var plan = geometryPrewarmPlan,
              !plan.modes.isEmpty,
              let context = geometryPrewarmContext() else {
            cancelGeometryPrewarming()
            return
        }

        let identity = geometryCacheIdentity(snapshot: context.snapshot)
        guard plan.identity == identity,
              geometryCache?.identity == identity else {
            cancelGeometryPrewarming()
            scheduleGeometryPrewarmIfPossible()
            return
        }

        let mode = plan.modes.removeFirst()
        geometryPrewarmPlan = plan.modes.isEmpty ? nil : plan
        if geometryCache?.geometries[mode] == nil {
            _ = makeGeometry(
                snapshot: context.snapshot,
                mode: mode,
                aspectRatioProfile: context.aspectRatioProfile
            )
        }
        if geometryPrewarmPlan != nil {
            geometryPrewarmUpdate?.schedule()
        }
    }

    private func geometryPrewarmContext() -> (
        snapshot: PlayerCollectionBrowseSnapshot,
        aspectRatioProfile: AspectRatioProfile
    )? {
        guard let viewport,
              let collectionView,
              viewport.scroll.isActive,
              imagePipeline?.isVisible == true,
              let windowScene = collectionView.window?.windowScene,
              windowScene.activationState == .foregroundActive,
              !hasInteractionState,
              !viewport.scroll.isApplyingPosition,
              !viewport.needsSafeAreaRefresh,
              host?.hasPreparedTransition == false,
              viewport.scroll.hasFinishedInitialPositioning,
              !collectionView.isTracking,
              !collectionView.isDragging,
              !collectionView.isDecelerating,
              !viewport.scroll.isScrollMotionActive,
              let browseSnapshot = viewport.browseSnapshot,
              let aspectRatioProfile = MobileCollectionBrowseMediaResolver
                .collectionBrowseAspectRatioProfile(
                    snapshot: browseSnapshot
                ),
              case .variable = aspectRatioProfile else {
            return nil
        }
        return (browseSnapshot, aspectRatioProfile)
    }

    @discardableResult
    private func ensureGeometryCache(
        snapshot: PlayerCollectionBrowseSnapshot
    ) -> GridModeGeometryCacheIdentity {
        let identity = geometryCacheIdentity(snapshot: snapshot)
        if geometryCache?.identity != identity {
            geometryCache = GridModeGeometryCache(
                identity: identity,
                geometries: [:]
            )
        }
        return identity
    }

    private func geometryCacheIdentity(
        snapshot: PlayerCollectionBrowseSnapshot
    ) -> GridModeGeometryCacheIdentity {
        return GridModeGeometryCacheIdentity(
            collectionId: snapshot.collectionId,
            itemCount: snapshot.itemCount,
            viewportSize: viewportView?.bounds.size ?? .zero,
            displayScale: viewport?.displayScale ?? 0,
            topContentInset:
                viewport?.safeAreaInsets.top ?? 0,
            bottomContentInset:
                viewport?.safeAreaInsets.bottom ?? 0
        )
    }

    private func makeGeometry(
        snapshot: PlayerCollectionBrowseSnapshot,
        mode: MobileCollectionBrowserGridMode,
        aspectRatioProfile: AspectRatioProfile
    ) -> CachedGridModeGeometry? {
        guard let viewport else { return nil }
        ensureGeometryCache(snapshot: snapshot)
        if let geometry = geometryCache?.geometries[mode] {
            return geometry
        }

        let aspectState = viewport.makeLayoutAspectState(
            snapshot: snapshot, columnCount: mode.columnCount, focusedTokenIndex: nil,
            aspectRatioProfile: aspectRatioProfile
        )
        guard let layout = viewport.makeBrowserLayout(aspectProfile: aspectState.aspectProfile) else {
            return nil
        }
        let geometry = CachedGridModeGeometry(
            layoutAspectState: aspectState,
            layout: layout
        )
        geometryCache?.geometries[mode] = geometry
        return geometry
    }

    private func makeDestination(
        mode: MobileCollectionBrowserGridMode,
        anchorTokenIndex: Int
    ) -> CachedGridModeDestination? {
        guard renderer?.isActive == true,
              let viewport, let browseSnapshot = viewport.browseSnapshot else {
            return nil
        }
        if let cachedDestination = destinationCache[mode],
           cachedDestination.anchorTokenIndex == anchorTokenIndex {
            return cachedDestination
        }

        let aspectState: MobilePlayerCollectionBrowserLayoutAspectState
        let layout: MobilePlayerBrowserLayout
        let aspectRatioProfile = MobileCollectionBrowseMediaResolver
            .collectionBrowseAspectRatioProfile(
                snapshot: browseSnapshot
            )
        if let aspectRatioProfile {
            guard let geometry = makeGeometry(
                snapshot: browseSnapshot,
                mode: mode,
                aspectRatioProfile: aspectRatioProfile
            ) else {
                return nil
            }
            aspectState = geometry.layoutAspectState
            layout = geometry.layout
        } else {
            aspectState = viewport.makeLayoutAspectState(
                snapshot: browseSnapshot, columnCount: mode.columnCount, focusedTokenIndex: anchorTokenIndex,
                aspectRatioProfile: nil
            )
            guard let sampledLayout = viewport.makeBrowserLayout(aspectProfile: aspectState.aspectProfile) else {
                return nil
            }
            layout = sampledLayout
        }

        let destination = CachedGridModeDestination(
            anchorTokenIndex: anchorTokenIndex,
            layoutAspectState: aspectState,
            layout: layout
        )
        destinationCache[mode] = destination
        return destination
    }

    private func visualGeometry(
        for layout: MobilePlayerBrowserLayout
    ) -> MobilePlayerBrowserVisualLayoutGeometry? {
        collectionView?.visualGeometry(for: layout)
    }

    private func makeGestureAnchor(
        tokenIndex: Int,
        preferredContentPoint: CGPoint
    ) -> GridModeGestureAnchor? {
        guard let collectionView,
              let layout = browserCollectionLayout?.browserLayout,
              let itemFrame = visualGeometry(for: layout)?
                .itemFrame(at: tokenIndex) else {
            return nil
        }
        let relativeItemPoint = CGPoint(
            x: MobilePlayerBrowserGridTransition.anchorRelativeX(
                contentX: preferredContentPoint.x,
                itemFrame: itemFrame
            ),
            y: MobilePlayerBrowserGridTransition.anchorRelativeY(
                contentY: preferredContentPoint.y,
                itemFrame: itemFrame
            )
        )
        let anchorContentPoint = CGPoint(
            x: MobilePlayerBrowserGridTransition.anchorX(
                itemFrame: itemFrame,
                relativeX: relativeItemPoint.x
            ),
            y: MobilePlayerBrowserGridTransition.anchorY(
                itemFrame: itemFrame,
                relativeY: relativeItemPoint.y
            )
        )
        return GridModeGestureAnchor(
            tokenIndex: tokenIndex,
            viewportPoint: CGPoint(
                x: anchorContentPoint.x - collectionView.contentOffset.x,
                y: anchorContentPoint.y - collectionView.contentOffset.y
            ),
            relativeItemPoint: relativeItemPoint,
            baseContentOffsetY: collectionView.contentOffset.y
        )
    }

    private func makePlaneRequest(
        plane: PlayerBrowserGridInteractionCoordinator.Plane
    ) -> GridModePlaneRequest? {
        guard let renderer,
              let renderSnapshot = renderer.renderSnapshot,
              let viewport,
              let collectionView,
              let viewportView,
              plane.fromMode == gridMode,
              viewport.browseSnapshot?.itemCount ?? 0 > 0,
              let anchor = renderSnapshot.gestureAnchor,
              let fromLayout = browserCollectionLayout?.browserLayout,
              let destination = makeDestination(
                  mode: plane.toMode,
                  anchorTokenIndex: anchor.tokenIndex
              ) else {
            return nil
        }

        guard let transitionLayout = MobilePlayerBrowserGridTransition(
            fromLayout: fromLayout,
            toLayout: destination.layout
        ),
              transitionLayout.itemWidthRatio == plane.itemWidthRatio,
              visualGeometry(for: fromLayout)?
                .itemFrame(at: anchor.tokenIndex) != nil,
              let toFrame = visualGeometry(for: destination.layout)?
                .itemFrame(at: anchor.tokenIndex) else {
            return nil
        }

        let viewportSize = viewportView.bounds.size
        let toContentOffsetY = MobilePlayerBrowserGridTransition
            .clampedContentOffsetY(
                MobilePlayerBrowserGridTransition.targetContentOffsetY(
                    anchorFrame: toFrame,
                    anchorRelativeY: anchor.relativeItemPoint.y,
                    anchorViewportY: anchor.viewportPoint.y
                ),
                contentHeight: destination.layout.contentSize.height,
                viewportHeight: viewportSize.height
            )
        guard anchor.baseContentOffsetY.isFinite, toContentOffsetY.isFinite else {
            return nil
        }

        let horizontalPivotX = MobilePlayerBrowserGridTransition
            .boundaryPreservingPivotX(
                anchorX: anchor.viewportPoint.x,
                columnPitchRatio: transitionLayout.columnPitchRatio,
                destinationColumnPitch: destination.layout.itemWidth
                    + destination.layout.interItemSpacing,
                viewportWidth: viewportSize.width
            )
        let fromAnchorContentPoint = CGPoint(
            x: horizontalPivotX + collectionView.contentOffset.x,
            y: anchor.viewportPoint.y + anchor.baseContentOffsetY
        )
        let toAnchorContentPoint = CGPoint(
            x: fromAnchorContentPoint.x,
            y: MobilePlayerBrowserGridTransition.anchorY(
                itemFrame: toFrame,
                relativeY: anchor.relativeItemPoint.y
            )
        )
        let incomingAnchor = CGPoint(
            x: toAnchorContentPoint.x - collectionView.contentOffset.x,
            y: toAnchorContentPoint.y - toContentOffsetY
        )
        guard let canonicalCrossfade = PlayerBrowserGridCrossfade(
            itemWidthRatio: transitionLayout.itemWidthRatio,
            terminalScaleX: transitionLayout.columnPitchRatio,
            terminalScaleY: transitionLayout.rowPitchRatio,
            outgoingAnchor: CGPoint(
                x: horizontalPivotX,
                y: anchor.viewportPoint.y
            ),
            incomingAnchor: incomingAnchor,
            outgoingContentOffsetY: anchor.baseContentOffsetY,
            incomingContentOffsetY: toContentOffsetY,
            outgoingContentHeight: fromLayout.contentSize.height,
            incomingContentHeight: destination.layout.contentSize.height,
            viewportSize: viewportSize
        ) else {
            return nil
        }
        let crossfade: PlayerBrowserGridCrossfade
        if let visualAnchor = renderSnapshot.visualAnchor {
            guard let reanchoredCrossfade = canonicalCrossfade.reanchored(
                outgoingAnchor: visualAnchor
            ) else {
                return nil
            }
            crossfade = reanchoredCrossfade
        } else {
            crossfade = canonicalCrossfade
        }
        return GridModePlaneRequest(
            id: plane.id,
            toMode: plane.toMode,
            layoutAspectState: destination.layoutAspectState,
            anchorTokenIndex: anchor.tokenIndex,
            transitionLayout: transitionLayout,
            crossfade: crossfade,
            latticeMap: transitionLayout.latticeMap(
                fromAnchorContentPoint: fromAnchorContentPoint,
                toAnchorContentPoint: toAnchorContentPoint
            ),
            imageDecodeVariant:
                MobilePlayerCollectionBrowserGridImageDecodeVariant.resolve(
                    for: destination.layout,
                    displayScale: viewport.displayScale
                )
        )
    }

    private func makeGridModeRatios(
        fromMode: MobileCollectionBrowserGridMode
    ) -> [PlayerBrowserGridInteractionCoordinator.ModeRatio] {
        guard fromMode == gridMode,
              let fromWidth = browserCollectionLayout?.browserLayout?.itemWidth,
              fromWidth > 0,
              let viewport,
              let viewportView else {
            return []
        }
        return MobileCollectionBrowserGridMode.allCases.compactMap { mode in
            guard mode != fromMode else {
                return .init(mode: mode, itemWidthRatio: 1)
            }
            guard let width = MobilePlayerBrowserLayout.itemWidth(
                viewportSize: viewportView.bounds.size,
                columnCount: mode.columnCount,
                displayScale: viewport.displayScale
            ) else {
                return nil
            }
            return .init(mode: mode, itemWidthRatio: width / fromWidth)
        }
    }

    private func pinchFrame(
        _ recognizer: UIPinchGestureRecognizer
    ) -> PlayerBrowserGridTransitionRuntime.PinchFrame {
        let viewLocation = recognizer.location(in: viewportView)
        return PlayerBrowserGridTransitionRuntime.PinchFrame(
            sample: .init(
                scale: recognizer.scale,
                centroidY: viewLocation.y,
                timestamp: frameDriver.now
            ),
            viewLocation: viewLocation
        )
    }

    private func pinchAnchorProvider(
        viewLocation: CGPoint
    ) -> () -> GridModeGestureAnchor? {
        { [weak self] in
            self?.pinchGestureAnchor(viewLocation: viewLocation)
        }
    }

    private func pinchGestureAnchor(
        viewLocation: CGPoint
    ) -> GridModeGestureAnchor? {
        guard let collectionView, let viewportView else { return nil }
        let contentPoint = collectionView.convert(
            viewLocation,
            from: viewportView
        )
        if let indexPath = collectionView.indexPathForItem(at: contentPoint) {
            return makeGestureAnchor(
                tokenIndex: indexPath.item,
                preferredContentPoint: contentPoint
            )
        }
        return makeGestureAnchor(
            tokenIndex: gridModeAnchorTokenIndex() ?? 0,
            preferredContentPoint: gridModeVisualFocalPoint()
        )
    }

    private func gridModeVisualFocalPoint() -> CGPoint {
        let focalPoint = viewport?.currentFocalPoint() ?? .zero
        guard let layout = browserCollectionLayout?.browserLayout else {
            return focalPoint
        }
        return visualGeometry(for: layout)?.mirroredPoint(focalPoint)
            ?? focalPoint
    }

    private func gridModeAnchorTokenIndex() -> Int? {
        guard let viewport else { return nil }
        return viewport.currentAnchorTokenIndex()
            ?? viewport.scroll.forcedFocusedTokenIndex
            ?? viewport.scroll.focusedTokenIndex
            ?? viewport.browseSnapshot?.initialTokenIndex
    }

    func gestureRecognizerShouldBegin(
        _ gestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === pinchRecognizer else { return true }
        guard !isInvalidated,
              let viewport,
              let collectionView,
              viewport.scroll.isActive,
              viewport.scroll.hasFinishedInitialPositioning,
              viewport.browseSnapshot?.itemCount ?? 0 > 0,
              collectionView.bounds.width > 0,
              collectionView.bounds.height > 0,
              host?.hasPreparedTransition == false,
              transitionRuntime.canBeginPinch else {
            return false
        }
        return transitionRuntime.phase == .settling
            || !viewport.scroll.isApplyingPosition
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer:
            UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === pinchRecognizer
            && otherGestureRecognizer === collectionView?.panGestureRecognizer
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        guard !isInvalidated else { return }
        switch recognizer.state {
        case .began:
            cancelGeometryPrewarming()
            let wasSettling = transitionRuntime.phase == .settling
            let frame = pinchFrame(recognizer)
            lastPinchViewLocation = frame.viewLocation
            let initialMode = gridMode
            let ratios = makeGridModeRatios(fromMode: initialMode)
            let output = transitionRuntime.beginPinch(
                frame,
                currentMode: initialMode,
                at: frameDriver.now,
                ratioProvider: { fromMode in
                    fromMode == initialMode ? ratios : []
                }
            )
            let stopsSettle = output.effects.contains {
                $0 == .stopDisplayLink
            }
            if wasSettling, stopsSettle {
                settlingReanchorCount += 1
                renderer?.reanchorSettlingRendering(
                    at: frame.viewLocation
                )
            }
            applyRuntimeOutput(
                output,
                transitionAnchor: pinchAnchorProvider(
                    viewLocation: frame.viewLocation
                )
            )
            if transitionRuntime.phase == .idle {
                scheduleGeometryPrewarmIfPossible()
            }

        case .changed:
            let frame = pinchFrame(recognizer)
            lastPinchViewLocation = frame.viewLocation
            transitionRuntime.stagePinch(frame)
            reconcileFrameDriving()

        case .ended:
            let timestamp = frameDriver.now
            finishPinch(transitionRuntime.endPinch(
                scale: recognizer.scale,
                reduceMotion: UIAccessibility.isReduceMotionEnabled,
                timestamp: timestamp
            ))

        case .cancelled, .failed:
            finishPinch(transitionRuntime.cancelPinch(
                reduceMotion: UIAccessibility.isReduceMotionEnabled,
                at: frameDriver.now
            ))

        default:
            break
        }
    }

    private func finishPinch(
        _ output: PlayerBrowserGridTransitionRuntime.Output
    ) {
        let transitionAnchor = lastPinchViewLocation.map {
            pinchAnchorProvider(viewLocation: $0)
        }
        defer { lastPinchViewLocation = nil }
        applyRuntimeOutput(
            output,
            transitionAnchor: transitionAnchor
        )
        if transitionRuntime.phase == .idle {
            scheduleGeometryPrewarmIfPossible()
        }
    }

    private func advanceFrame(to frame: GridTransitionFrame) {
        guard !isInvalidated else { return }
        renderer?.beginTransitionFrame(frame)
        let signpostState = gridModeCoordinatorSignposter.beginInterval(
            "TransitionFrameWork"
        )
        let output = transitionRuntime.advanceFrame(to: frame.timestamp)
        applyRuntimeOutput(
            output,
            transitionAnchor: nil,
            transitionFrame: frame
        )
        let drainResult = renderer?.finishTransitionFrame(frame)
        gridModeCoordinatorSignposter.endInterval(
            "TransitionFrameWork",
            signpostState
        )
        if drainResult != nil, frameDriver.now > frame.targetTimestamp {
            gridModeCoordinatorSignposter.emitEvent("TransitionDeadlineMiss")
        }
    }

    private var hasInterruptibleSettle: Bool {
        transitionRuntime.phase == .settling
            && transitionRuntime.canBeginPinch
            && effectDrainDepth == 0
    }

    private func interruptSettleForDragIfNeeded() {
        guard !finalizeInterruptibleSettle(),
              transitionRuntime.phase == .settling,
              !transitionRuntime.canBeginPinch else {
            return
        }
        let output = transitionRuntime.handle(
            .interrupt,
            at: frameDriver.now
        )
        applyRuntimeOutput(output, transitionAnchor: nil)
    }

    private func resolveScrollObservedDuringSettle(
        _ scrollView: UIScrollView
    ) -> Bool {
        guard hasInterruptibleSettle, let collectionView else { return false }
        let observedContentOffsetY = scrollView.contentOffset.y
        let settleContentOffsetY = settleContentOffsetY
            ?? scrollCoordinator?.lastScrollOffsetY
            ?? observedContentOffsetY
        let observedDeltaY = observedContentOffsetY - settleContentOffsetY
        guard observedDeltaY.isFinite else { return false }
        guard observedDeltaY != 0 else {
            let canonicalContentOffset = CGPoint(
                x: collectionView.canonicalContentOffsetX,
                y: observedContentOffsetY
            )
            if canonicalContentOffset != scrollView.contentOffset {
                scrollView.setContentOffset(
                    canonicalContentOffset,
                    animated: false
                )
            }
            return false
        }
        return resumeObservedSettleOffset(
            settleContentOffsetY: settleContentOffsetY,
            observedDeltaY: observedDeltaY
        )
    }

    private func resumeObservedSettleOffset(
        settleContentOffsetY: CGFloat,
        observedDeltaY: CGFloat
    ) -> Bool {
        guard let collectionView, let scrollCoordinator else { return false }
        contentOffsetRestorationDepth += 1
        defer { contentOffsetRestorationDepth -= 1 }
        collectionView.setContentOffsetWithoutResolution(CGPoint(
            x: collectionView.canonicalContentOffsetX,
            y: settleContentOffsetY
        ))
        collectionView.layoutIfNeeded()
        interruptInteractionIfNeeded()
        guard transitionRuntime.phase == .idle else {
            scrollCoordinator.lastScrollOffsetY = collectionView.contentOffset.y
            return false
        }
        removeTransitionCover()
        let committedContentOffsetY = collectionView.contentOffset.y
        scrollCoordinator.lastScrollOffsetY = committedContentOffsetY
        let resumedContentOffset = CGPoint(
            x: collectionView.canonicalContentOffsetX,
            y: collectionView.clampedVerticalContentOffsetY(
                committedContentOffsetY + observedDeltaY
            )
        )
        let resumedDeltaY = resumedContentOffset.y - committedContentOffsetY
        if abs(resumedDeltaY) > CollectionBrowserViewport.boundaryEpsilon {
            scrollCoordinator.setPrefetchDirection(
                resumedDeltaY > 0 ? .forward : .backward
            )
        }
        if resumedContentOffset != collectionView.contentOffset {
            collectionView.setContentOffsetWithoutResolution(
                resumedContentOffset
            )
        }
        return true
    }

    @discardableResult
    private func applyRuntimeOutput(
        _ output: PlayerBrowserGridTransitionRuntime.Output,
        transitionAnchor: (() -> GridModeGestureAnchor?)?,
        transitionFrame: GridTransitionFrame? = nil
    ) -> Bool {
        if transitionRuntime.needsFrames || coverRenderer.hasCover || output.needsRendererFrame {
            renderer?.setTransitionFrameDriving(true)
        }
        let synchronousTransitionFrame: GridTransitionFrame?
        if transitionFrame == nil, output.commitsPlane {
            let timestamp = frameDriver.now
            synchronousTransitionFrame = GridTransitionFrame(
                timestamp: timestamp,
                targetTimestamp: timestamp
                    + GridTransitionFrame.maximumDuration
            )
        } else {
            synchronousTransitionFrame = nil
        }
        let beganSynchronousTransitionFrame = synchronousTransitionFrame.map {
            renderer?.beginTransitionFrame($0) == true
        } ?? false
        defer {
            if beganSynchronousTransitionFrame,
               let synchronousTransitionFrame {
                _ = renderer?.finishTransitionFrame(
                    synchronousTransitionFrame
                )
            }
        }
        let effectTransitionFrame = transitionFrame
            ?? synchronousTransitionFrame
        if let expiredCoverID = output.expiredCoverID {
            coverRenderer.remove(generation: expiredCoverID)
        }
        let resolvedTransitionAnchor = output.appliedPinchFrame.map { frame in
            pinchAnchorProvider(viewLocation: frame.viewLocation)
        } ?? transitionAnchor
        let result = drainInteractionEffects(
            output,
            transitionAnchor: resolvedTransitionAnchor,
            transitionFrame: effectTransitionFrame
        )
        if transitionRuntime.phase != .interacting {
            renderer?.cancelGestureMaterializationBurst()
        } else if output.rendersGeometry {
            renderer?.requestGestureMaterializationBurst()
        }
        if result.needsVisibleCellReload {
            host?.reloadVisibleCells()
        }
        if let window = renderer?.transitionThumbnailWindow {
            imagePipeline?.prepareThumbnailWindow(
                around: window.tokenIndex,
                direction: scrollCoordinator?.lastPrefetchDirection ?? .forward,
                force: false,
                transitionWindow: window
            )
        }
        reconcileFrameDriving()
        return result.succeeded
    }

    private func drainInteractionEffects(
        _ output: PlayerBrowserGridTransitionRuntime.Output,
        transitionAnchor: (() -> GridModeGestureAnchor?)?,
        transitionFrame: GridTransitionFrame?
    ) -> PlayerBrowserGridTransitionRuntime.EffectQueue {
        effectDrainDepth += 1
        defer { effectDrainDepth -= 1 }
        var queue = output.effectQueue
        while let effect = queue.current {
            var succeeded = true
            switch effect {
            case .beginInteraction:
                removeTransitionCover()
                applyInteractionBegan(transitionAnchor: transitionAnchor)

            case .coverPlaneChange:
                let timestamp = frameDriver.now
                if transitionRuntime.planeChangeNeedsVisualCover(
                    at: timestamp
                ), let cover = installTransitionCover(at: timestamp) {
                    startTransitionCoverFade(cover, at: frameDriver.now)
                }

            case let .installPlane(plane):
                succeeded = makePlaneRequest(plane: plane).map {
                    renderer?.installPlane($0) == true
                } ?? false

            case let .renderZoom(planeId, scale, panDeltaY):
                succeeded = renderZoom(planeId: planeId, scale: scale, panDeltaY: panDeltaY)

            case let .renderSettle(id, scale, settleProgress, presentationProgress, panDeltaY):
                succeeded = renderer?.renderSettle(
                    id: id,
                    scale: scale,
                    settleProgress: settleProgress,
                    presentationProgress: presentationProgress,
                    panDeltaY: panDeltaY
                ) == true

            case let .renderInteractionFade(id, presentationProgress):
                succeeded = renderer?.renderInteractionFade(
                    id: id,
                    presentationProgress: presentationProgress
                ) == true

            case let .commitPlane(id, mode):
                succeeded = commitPlaneGeometry(id: id, mode: mode, transitionFrame: transitionFrame)

            case let .discardPlane(id):
                succeeded = discardPlane(id: id)

            case let .applyMode(mode):
                succeeded = applyModeWithoutAnimation(
                    mode,
                    retainedTokenIndex: renderer?.renderSnapshot?.gestureAnchor?.tokenIndex
                )

            case .resetRenderer:
                resetRenderer()

            case .selectionHaptic:
                Haptic.selectionChanged()

            case .startDisplayLink, .stopDisplayLink,
                 .startInteractionFadeTicks, .stopInteractionFadeTicks:
                queue.acknowledge(in: &transitionRuntime, at: frameDriver.now)
                reconcileFrameDriving()
                continue

            case .reconcileMedia:
                imagePipeline?.resetThumbnailWindow()
                host?.reloadVisibleCells()

            case let .finishInteraction(settlesPosition):
                if queue.needsVisibleCellReload { host?.reloadVisibleCells() }
                applyInteractionFinished(settlesPosition: settlesPosition)
            }
            queue.acknowledge(in: &transitionRuntime, succeeded: succeeded, at: frameDriver.now)
        }
        reconcileSettleFrameDemand()
        return queue
    }

    private func setScrollingSuspended(_ suspended: Bool) {
        guard let collectionView else { return }
        collectionView.isScrollEnabled = suspended
            ? false
            : scrollCoordinator?.isActive == true
    }

    private func applyInteractionBegan(
        transitionAnchor: (() -> GridModeGestureAnchor?)?
    ) {
        guard let renderer,
              let sourceLayout = browserCollectionLayout?.browserLayout,
              let collectionView,
              let scrollCoordinator,
              let host else {
            return
        }
        guard !renderer.isActive else {
            setScrollingSuspended(true)
            return
        }
        let wasCollectionViewPrefetchingEnabled =
            collectionView.isPrefetchingEnabled
        cancelGeometryPrewarming()
        scrollCoordinator.cancelPositioning()
        scrollCoordinator.setApplyingPosition(true)
        collectionView.isPrefetchingEnabled = false
        collectionView.layoutIfNeeded()
        collectionView.setContentOffset(
            collectionView.clampedContentOffset(collectionView.contentOffset),
            animated: false
        )
        host.endScrollMotionAndResetDragState()
        scrollCoordinator.cancelScheduledScrollUpdate()
        scrollCoordinator.cancelPendingFocusPublication(
            resetLastPublicationTime: false
        )
        setScrollingSuspended(true)
        collectionView.clipsToBounds = false
        destinationCache.removeAll(keepingCapacity: true)
        _ = renderer.begin(
            gestureAnchor: transitionAnchor?(),
            sourceLayout: sourceLayout,
            sourceImageDecodeVariant:
                MobilePlayerCollectionBrowserGridImageDecodeVariant.resolve(
                    for: sourceLayout,
                    displayScale: viewport?.displayScale ?? 3
            ),
            wasCollectionViewPrefetchingEnabled:
                wasCollectionViewPrefetchingEnabled
        )
    }

    private func applyInteractionFinished(settlesPosition: Bool) {
        transitionRuntime.discardPendingPinch()
        guard let collectionView,
              let scrollCoordinator,
              let imagePipeline else {
            return
        }
        guard let finishState = renderer?.finish(
            preservingCarryover: true
        ) else {
            removeTransitionCover()
            collectionView.clipsToBounds = true
            destinationCache.removeAll(keepingCapacity: false)
            scrollCoordinator.setApplyingPosition(false)
            collectionView.isPrefetchingEnabled = true
            setScrollingSuspended(false)
            imagePipeline.demoteVisibleImageLoadsIfNeeded()
            imagePipeline.resumeVisibleImageLoadsIfNeeded()
            if !settlesPosition {
                host?.prepareCurrentImageWindowIfPossible()
            }
            scheduleGeometryPrewarmIfPossible()
            return
        }
        let pannedContentOffsetY = finishState.pannedContentOffsetY.map {
            MobilePlayerBrowserGridTransition.clampedContentOffsetY(
                $0,
                contentHeight: browserCollectionLayout?.browserLayout?
                    .contentSize.height ?? 0,
                viewportHeight: viewportView?.bounds.height ?? 0
            )
        }
        collectionView.clipsToBounds = true
        destinationCache.removeAll(keepingCapacity: false)
        if let pannedContentOffsetY {
            collectionView.contentOffset.y = pannedContentOffsetY
        }
        collectionView.layoutIfNeeded()
        if finishState.clearsTransitionPlaceholderTones {
            visibleBrowserCells.forEach {
                guard !$0.keepsTransitionPlaceholderToneForPendingLoad else {
                    return
                }
                $0.setTransitionPlaceholderTone(false)
            }
        }
        scrollCoordinator.lastScrollOffsetY = collectionView.contentOffset.y
        scrollCoordinator.setApplyingPosition(false)
        collectionView.isPrefetchingEnabled =
            finishState.wasCollectionViewPrefetchingEnabled
        setScrollingSuspended(false)
        if settlesPosition {
            host?.settleCurrentPosition()
        } else {
            host?.prepareCurrentImageWindowIfPossible()
        }
        imagePipeline.demoteVisibleImageLoadsIfNeeded()
        imagePipeline.resumeVisibleImageLoadsIfNeeded()
        scheduleGeometryPrewarmIfPossible()
    }

    private func renderZoom(
        planeId: UUID?,
        scale: CGFloat,
        panDeltaY: CGFloat
    ) -> Bool {
        guard let sourceLayout = browserCollectionLayout?.browserLayout else {
            return false
        }
        return renderer?.renderZoom(
            planeID: planeId,
            scale: scale,
            panDeltaY: panDeltaY,
            sourceLayout: sourceLayout
        ) == true
    }

    private func commitPlaneGeometry(
        id: UUID,
        mode: MobileCollectionBrowserGridMode,
        transitionFrame: GridTransitionFrame?
    ) -> Bool {
        guard let renderer,
              let collectionView,
              let viewport else {
            return false
        }
        let barrierFrame = transitionFrame ?? GridTransitionFrame(
            timestamp: frameDriver.now,
            targetTimestamp: frameDriver.now
                + GridTransitionFrame.maximumDuration
        )
        guard renderer.prepareForSnapshot(using: barrierFrame) != nil,
              let cover = installTransitionCover(at: frameDriver.now) else {
            return false
        }
        guard let preparation = renderer.prepareCommit(
            id: id,
            mode: mode,
            capturesFallbackSources: true
        ) else {
            removeTransitionCover(generation: cover.generation)
            return false
        }
        startTransitionCoverFade(cover, at: frameDriver.now)
        var completed = false
        defer {
            if !completed {
                renderer.abortCommit(preparation)
                removeTransitionCover(generation: cover.generation)
            }
        }
        let plane = preparation.planeRequest
        viewport.aspectState = plane.layoutAspectState
        transitionRuntime.beginFirstImageFade(at: frameDriver.now)
        let toLayout = plane.transitionLayout.toLayout
        installCollectionLayout(toLayout)
        applyTransitionEndpoint(
            layout: toLayout,
            contentOffsetY: preparation.terminalContentOffsetY
        )
        guard renderer.completeCommit(preparation) else { return false }
        completed = true
        transitionRuntime.updateCoverContentOffset(
            generation: cover.generation,
            contentOffset: collectionView.contentOffset
        )
        coverRenderer.updateCapturedContentOffset(
            collectionView.contentOffset,
            generation: cover.generation
        )
        viewport.commitFocus(plane.anchorTokenIndex)
        return true
    }

    private func discardPlane(id: UUID) -> Bool {
        guard let sourceLayout = browserCollectionLayout?.browserLayout else {
            return false
        }
        return renderer?.discardPlane(
            id: id,
            sourceLayout: sourceLayout
        ) == true
    }

    private func resetRenderer() {
        removeTransitionCover()
        let anchoredContentOffsetY = renderer?.reset()
        guard let layout = browserCollectionLayout?.browserLayout,
              let collectionView else {
            return
        }
        applyTransitionEndpoint(
            layout: layout,
            contentOffsetY: anchoredContentOffsetY
                ?? collectionView.contentOffset.y
        )
    }

    private func applyModeWithoutAnimation(
        _ mode: MobileCollectionBrowserGridMode,
        retainedTokenIndex: Int?
    ) -> Bool {
        guard let renderer,
              renderer.isActive,
              let viewport,
              let browseSnapshot = viewport.browseSnapshot,
              let collectionView,
              let scrollCoordinator else {
            return false
        }
        let tokenIndex = retainedTokenIndex
            ?? gridModeAnchorTokenIndex()
            ?? browseSnapshot.initialTokenIndex
        guard let destination = makeDestination(
            mode: mode,
            anchorTokenIndex: tokenIndex
        ), destination.layout.itemFrame(at: tokenIndex) != nil else {
            return false
        }
        guard let preparation = renderer.prepareDirectCommit() else {
            return false
        }
        var completed = false
        defer {
            if !completed {
                renderer.abortDirectCommit(preparation)
            }
        }
        viewport.aspectState = destination.layoutAspectState
        installCollectionLayout(destination.layout)
        viewport.centerContent(on: tokenIndex)
        guard renderer.completeDirectCommit(preparation) else {
            return false
        }
        completed = true
        renderer.updateGestureAnchor(nil)
        viewport.commitFocus(tokenIndex)
        scrollCoordinator.lastScrollOffsetY = collectionView.contentOffset.y
        collectionView.layoutIfNeeded()
        visibleBrowserCells.forEach {
            $0.setTransitionPlaceholderTone(false)
        }
        return true
    }

    private func applyTransitionEndpoint(
        layout: MobilePlayerBrowserLayout,
        contentOffsetY: CGFloat
    ) {
        guard let collectionView, let scrollCoordinator else { return }
        let contentOffsetY = MobilePlayerBrowserGridTransition
            .clampedContentOffsetY(
                contentOffsetY,
                contentHeight: layout.contentSize.height,
                viewportHeight: collectionView.bounds.height
            )
        collectionView.setContentOffset(
            CGPoint(
                x: collectionView.canonicalContentOffsetX,
                y: contentOffsetY
            ),
            animated: false
        )
        collectionView.layoutIfNeeded()
        scrollCoordinator.lastScrollOffsetY = collectionView.contentOffset.y
    }

    private var visibleBrowserCells: [MobilePlayerCollectionBrowserCell] {
        collectionView?.visibleCells.compactMap {
            $0 as? MobilePlayerCollectionBrowserCell
        } ?? []
    }

    private func captureVisibleCarryoverSources(
        anchorTokenIndex: Int?
    ) -> [MobilePlayerBrowserGridCarryoverSource] {
        guard let collectionView, let viewportView else { return [] }
        let eligibleSourceCells = collectionView.indexPathsForVisibleItems
            .sorted { $0.item < $1.item }
            .compactMap { indexPath -> (
                indexPath: IndexPath,
                cell: MobilePlayerCollectionBrowserCell
            )? in
                guard let cell = collectionView.cellForItem(
                    at: indexPath
                ) as? MobilePlayerCollectionBrowserCell else {
                    return nil
                }
                return (indexPath, cell)
            }
        let selectedItems = PlayerBrowserGridCarryoverSelection
            .selectedItemIndices(
                candidateItemIndices: eligibleSourceCells.map {
                    $0.indexPath.item
                },
                anchorItemIndex: anchorTokenIndex
            )
        let sourceCells = eligibleSourceCells.compactMap {
            selectedItems.contains($0.indexPath.item) ? $0.cell : nil
        }
        return MobilePlayerCollectionBrowserTransitionSupport.captureSources(
            from: sourceCells,
            in: viewportView
        )
    }

    private func installCarryoverContent(
        sources: [MobilePlayerBrowserGridCarryoverSource],
        anchorTokenIndex: Int? = nil
    ) {
        guard let collectionView,
              let viewportView,
              let viewport else {
            return
        }
        _ = MobilePlayerCollectionBrowserTransitionSupport.installCarryover(
            sources: sources,
            in: collectionView,
            viewportView: viewportView,
            anchorItemIndex: anchorTokenIndex
                ?? viewport.scroll.focusedTokenIndex,
            hasImageSources: { tokenIndex in
                viewport.imageSources(at: tokenIndex) != nil
            }
        )
    }

    private func installTransitionCover(
        at timestamp: TimeInterval
    ) -> PlayerBrowserGridTransitionRuntime.Cover? {
        guard !isInvalidated,
              let viewportView,
              let collectionView else {
            return nil
        }
        let cover = transitionRuntime.installCover(
            contentOffset: collectionView.contentOffset,
            at: timestamp
        )
        guard coverRenderer.install(
            generation: cover.generation,
            viewportView: viewportView,
            collectionView: collectionView
        ) else {
            transitionRuntime.removeCover(generation: cover.generation)
            coverRenderer.removeAll()
            reconcileFrameDriving()
            return nil
        }
        reconcileFrameDriving()
        return cover
    }

    private func startTransitionCoverFade(
        _ cover: PlayerBrowserGridTransitionRuntime.Cover,
        at timestamp: TimeInterval
    ) {
        guard !isInvalidated,
              coverRenderer.startFade(generation: cover.generation) else {
            removeTransitionCover(generation: cover.generation)
            return
        }
        transitionRuntime.beginCoverFade(
            generation: cover.generation,
            at: timestamp
        )
        reconcileFrameDriving()
    }

    private func removeTransitionCover(
        generation: PlayerBrowserGridTransitionRuntime.Cover.Generation? = nil
    ) {
        let removedGeneration = transitionRuntime.removeCover(
            generation: generation
        )
        if let removedGeneration {
            coverRenderer.remove(generation: removedGeneration)
        } else if generation == nil {
            coverRenderer.removeAll()
        }
        reconcileFrameDriving()
    }

    private func startSettleFrameDemand() {
        guard !isInvalidated, let collectionView else { return }
        if settleContentOffsetY == nil {
            settleContentOffsetY = collectionView.contentOffset.y
        }
        if settlePanMaximumNumberOfTouches == nil {
            let panGestureRecognizer = collectionView.panGestureRecognizer
            settlePanMaximumNumberOfTouches = panGestureRecognizer
                .maximumNumberOfTouches
            panGestureRecognizer.maximumNumberOfTouches = 1
        }
        setScrollingSuspended(false)
    }

    private func stopSettleFrameDemand() {
        settleContentOffsetY = nil
        if let collectionView,
           let maximumNumberOfTouches = settlePanMaximumNumberOfTouches {
            collectionView.panGestureRecognizer.maximumNumberOfTouches =
                maximumNumberOfTouches
        }
        settlePanMaximumNumberOfTouches = nil
    }

    private func reconcileFrameDriving() {
        guard !isInvalidated else {
            frameDriver.stop()
            stopSettleFrameDemand()
            return
        }
        reconcileSettleFrameDemand()
        let shouldExternallyDriveRenderer = transitionRuntime.needsFrames
            || coverRenderer.hasCover
        renderer?.setTransitionFrameDriving(shouldExternallyDriveRenderer)
        if shouldExternallyDriveRenderer {
            guard !frameDriver.isRunning else { return }
            frameDriver.start { [weak self] frame in
                self?.advanceFrame(to: frame)
            }
        } else {
            frameDriver.stop()
        }
    }

    private func reconcileSettleFrameDemand() {
        if transitionRuntime.needsSettleFrames {
            startSettleFrameDemand()
        } else {
            stopSettleFrameDemand()
        }
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        geometryPrewarmUpdate?.invalidate()
        geometryPrewarmPlan = nil
        frameDriver.invalidate()
        stopSettleFrameDemand()
        transitionRuntime.invalidate()
        coverRenderer.removeAll()
        let finishState = renderer?.finish(preservingCarryover: false)
        if let collectionView {
            collectionView.clipsToBounds = true
            if let pannedContentOffsetY = finishState?.pannedContentOffsetY {
                collectionView.contentOffset.y =
                    collectionView.clampedVerticalContentOffsetY(pannedContentOffsetY)
            }
            collectionView.layoutIfNeeded()
            if finishState?.clearsTransitionPlaceholderTones == true {
                visibleBrowserCells.forEach {
                    guard !$0.keepsTransitionPlaceholderToneForPendingLoad else {
                        return
                    }
                    $0.setTransitionPlaceholderTone(false)
                }
            }
            if let wasPrefetchingEnabled =
                finishState?.wasCollectionViewPrefetchingEnabled {
                collectionView.isPrefetchingEnabled = wasPrefetchingEnabled
            }
        }
        scrollCoordinator?.lastScrollOffsetY = collectionView?.contentOffset.y
        scrollCoordinator?.setApplyingPosition(false)
        setScrollingSuspended(false)
        imagePipeline?.demoteVisibleImageLoadsIfNeeded()
        imagePipeline?.resumeVisibleImageLoadsIfNeeded()
        effectDrainDepth = 0
        contentOffsetRestorationDepth = 0
        destinationCache.removeAll(keepingCapacity: false)
        lastPinchViewLocation = nil
        pinchRecognizer?.delegate = nil
        if let pinchRecognizer {
            pinchRecognizer.view?.removeGestureRecognizer(pinchRecognizer)
        }
        pinchRecognizer = nil
        host = nil
        viewport = nil
        imagePipeline = nil
        viewportView = nil
    }

    private func menuTitle(
        for mode: MobileCollectionBrowserGridMode
    ) -> String {
        switch mode {
        case .large:
            Strings.largeGrid
        case .threeColumns:
            Strings.threeColumns
        case .fiveColumns:
            Strings.fiveColumns
        case .nineColumns:
            Strings.nineColumns
        }
    }

    private func menuSystemImageName(
        for mode: MobileCollectionBrowserGridMode
    ) -> String {
        switch mode {
        case .large:
            "rectangle.grid.1x2"
        case .threeColumns:
            "square.grid.3x2"
        case .fiveColumns:
            "square.grid.4x3.fill"
        case .nineColumns:
            "square.grid.3x3.fill"
        }
    }
}
