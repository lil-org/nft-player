// ∅ 2026 lil org

import QuartzCore
import PlayerMediaCache
import UIKit
import os
import PlayerCatalog
import PlayerPlayback

enum MobilePlayerCollectionBrowserDisplayPreparationResult: Equatable {
    case prepared
    case superseded
    case unavailable
}

final class VerticalCollectionBrowserViewController: UIViewController,
    CollectionBrowserGridHost,
    UICollectionViewDataSource,
    UICollectionViewDelegate {

    private struct PreparedTransition {
        let preparation: PlayerCollectionBrowsePreparation
        let viewport: CollectionBrowserViewport.Snapshot
        let imagePipelineSnapshot: MobilePlayerCollectionBrowserImagePipeline.Snapshot
    }

    private struct PendingDisplayPreparation {
        let generation: UInt
        let startedActive: Bool
        let completion: @MainActor (
            MobilePlayerCollectionBrowserDisplayPreparationResult
        ) -> Void
    }

    private static let cellReuseIdentifier = "MobilePlayerCollectionBrowserCell"
    private static let signposter = OSSignposter(
        subsystem: Bundle.main.bundleIdentifier ?? "org.lil.nft-player",
        category: "CollectionBrowserScroll"
    )

    private let playbackSession: MobilePlaybackSession

    var onFocusedPagePosition: ((PlayerPagePosition) -> Void)?
    var onInitialPagePosition: ((PlayerPagePosition) -> Void)?
    var onSettledPagePosition: ((PlayerPagePosition, Bool) -> Bool)?
    private(set) var isFlushingSettledPosition = false
    var onSelection: ((MobilePlayerBrowserTransitionSelection) -> Bool)?
    var onImmediateSelection: ((PlayerPagePosition, @escaping () -> Void) -> Bool)?
#if DEBUG
    typealias ThumbnailWindowMetrics =
        MobilePlayerCollectionBrowserImagePipeline.ThumbnailWindowMetrics

    var thumbnailWindowMetrics: ThumbnailWindowMetrics {
        imagePipeline.thumbnailWindowMetrics
    }
#endif

    private let viewport: CollectionBrowserViewport
    private let imagePipeline = MobilePlayerCollectionBrowserImagePipeline()
    private let gridModeCoordinator: MobilePlayerCollectionBrowserGridModeCoordinator
    private var scrollCoordinator: MobilePlayerCollectionBrowserScrollCoordinator { viewport.scroll }
    private var collectionView: MobilePlayerCollectionBrowserCollectionView { viewport.collectionView }
    var browserPanGesture: UIPanGestureRecognizer { collectionView.panGestureRecognizer }

    private func configureCollectionView() {
        let collectionView = viewport.collectionView
        collectionView.backgroundColor = .clear
        collectionView.isOpaque = false
        collectionView.alwaysBounceVertical = true
        collectionView.alwaysBounceHorizontal = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.keyboardDismissMode = .none
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.hideAutomaticScrollEdgeEffects()
        collectionView.scrollsToTop = false
        collectionView.accessibilityIdentifier = "MobilePlayerCollectionBrowser"
        collectionView.register(
            MobilePlayerCollectionBrowserCell.self,
            forCellWithReuseIdentifier: Self.cellReuseIdentifier
        )
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.onWillAccessibilityScroll = { [weak self] in
            guard let self else {
                return .init(
                    interruptedGridModeSettle: false,
                    wasScrollMotionActive: false
                )
            }
            let wasScrollMotionActive = self.scrollCoordinator.isScrollMotionActive
            let interrupted = self.gridModeCoordinator
                .finalizeInterruptibleSettle()
            self.beginScrollMotion()
            return .init(
                interruptedGridModeSettle: interrupted,
                wasScrollMotionActive: wasScrollMotionActive
            )
        }
        collectionView.onAccessibilityScrollResult = {
            [weak self] succeeded, attempt in
            guard let self else { return }
            if succeeded {
                self.gridModeCoordinator.discardTransitionCover()
                self.scrollCoordinator.scheduleScrollMotionAnimationTimeout()
                return
            }
            if !attempt.wasScrollMotionActive {
                self.endScrollMotion()
                self.prepareCurrentImageWindowIfPossible()
                self.imagePipeline.resumeVisibleImageLoadsIfNeeded()
                self.gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
            }
            if attempt.interruptedGridModeSettle {
                self.gridModeCoordinator
                    .settleAfterImmediateOffsetIfPossible()
            }
        }
        collectionView.contentOffsetTarget = { [weak self] requestedContentOffset, animated in
            self?.gridModeCoordinator.contentOffsetTarget(
                for: requestedContentOffset,
                animated: animated
            ) ?? (requestedContentOffset, false)
        }
        collectionView.onDidApplyImmediateContentOffset = { [weak self] in
            self?.gridModeCoordinator.settleAfterImmediateOffsetIfPossible()
        }
    }

    private var pendingDisplayPreparation: PendingDisplayPreparation?
    private var browseSnapshot: PlayerCollectionBrowseSnapshot? { viewport.browseSnapshot }
    var hasPreparedTransition: Bool { preparedTransition != nil }
    var lastPrefetchDirection: PlayerMediaPrefetchDirection {
        scrollCoordinator.lastPrefetchDirection
    }
    private var preparedTransition: PreparedTransition?
    private var scrollSessionSignpost: OSSignpostIntervalState?

    init(
        playbackSession: MobilePlaybackSession,
        gridModeCommitSnapshotFactory: @escaping (UIView) -> UIView? = { view in
            view.resizableSnapshotView(
                from: view.bounds,
                afterScreenUpdates: false,
                withCapInsets: .zero
            )
        },
        gridTransitionFrameDriver:
            (any GridTransitionFrameDriving)? = nil
    ) {
        self.playbackSession = playbackSession
        viewport = CollectionBrowserViewport(imageSourcesCache: playbackSession.thumbnailPlanner.imageSourcesCache)
        self.gridModeCoordinator =
            MobilePlayerCollectionBrowserGridModeCoordinator(
                commitSnapshotFactory: gridModeCommitSnapshotFactory,
                frameDriver: gridTransitionFrameDriver
            )
        super.init(nibName: nil, bundle: nil)
        scrollCoordinator.configure(contentAccess: .init(
            pagePosition: { [weak self] tokenIndex in
                self?.browseSnapshot?.pagePosition(forTokenIndex: tokenIndex)
            },
            publishFocusedPagePosition: { [weak self] pagePosition in
                self?.onFocusedPagePosition?(pagePosition)
            },
            publishSettledPosition: { [weak self] publication in
                self?.publishSettledPagePosition(publication) == true
            },
            performScheduledScrollObservation: { [weak self] in
                self?.observeCurrentAnchor(
                    focusCadence: .continuous,
                    preparesThumbnailWindow: true,
                    forcesThumbnailWindow: false
                )
            },
            scrollMotionAnimationDidExpire: { [weak self] in
                self?.handleScrollMotionAnimationTimeout()
            }
        ))
    }

    private func configureGridModeCoordinator() {
        imagePipeline.configure(contentAccess: .init(
            viewport: viewport,
            viewportRenderCells: { [weak gridModeCoordinator] in
                gridModeCoordinator?.viewportRenderCells(at: $0) ?? []
            },
            isRendererActive: { [weak gridModeCoordinator] in gridModeCoordinator?.isRendererActive == true },
            isPreparedTransitionActive: { [weak self] in self?.hasPreparedTransition == true },
            prepareThumbnailWindow: {
                [weak self] request, shouldApply, completion in
                guard let self else {
                    completion(.superseded)
                    return
                }
                self.playbackSession.prepareCollectionBrowseThumbnailWindow(
                    request,
                    snapshot: self.browseSnapshot,
                    shouldApply: shouldApply,
                    completion: completion
                )
            },
            cancelThumbnailWindowPreparation: { [weak self] in
                self?.playbackSession
                    .cancelPendingCollectionBrowseThumbnailWindowPreparation()
            },
            thumbnailWindowPreparationDidFinish: { [weak self] in
                self?.handlePreparedImageSources()
            }
        ))

        gridModeCoordinator.configure(
            viewport: viewport, viewportView: view, imagePipeline: imagePipeline, host: self,
            rendererContentAccess: .init(
                configureCell: { [weak self] cell, indexPath, configuration in
                    self?.configureBrowserCell(
                        cell,
                        at: indexPath,
                        requiredImageQuality:
                            configuration.requiredImageQuality,
                        imageLoadPolicy: configuration.imageLoadPolicy,
                        allowsLocalLargeImageUpgrade:
                            configuration.allowsLocalLargeImageUpgrade,
                        imageDecodeVariant: configuration.imageDecodeVariant
                    )
                },
                contentIdentity: { [weak self] in
                    self?.browserContentIdentity(forTokenIndex: $0)
                },
                imageSources: { [weak self] in
                    self?.viewport.imageSources(at: $0)
                }
            )
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        let completion = pendingDisplayPreparation?.completion
        pendingDisplayPreparation = nil
        endScrollSessionSignpost()
        NotificationCenter.default.removeObserver(self)
        gridModeCoordinator.invalidate()
        scrollCoordinator.invalidate()
        imagePipeline.invalidate()
        completion?(.superseded)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.clipsToBounds = true

        registerForTraitChanges([UITraitDisplayScale.self]) {
            (controller: VerticalCollectionBrowserViewController, _) in
            controller.view.setNeedsLayout()
        }

        configureCollectionView()
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        configureGridModeCoordinator()

        reloadBrowseSnapshot(resetPublicationState: true)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sceneWillDeactivate(_:)),
            name: UIScene.willDeactivateNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sceneDidActivate(_:)),
            name: UIScene.didActivateNotification,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(downloadableMediaCacheFileAvailabilityDidChange(_:)),
            name: .downloadableMediaCacheFileAvailabilityDidChange,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(downloadableMediaCacheDecodedImageDidBecomeAvailable(_:)),
            name: .downloadableMediaCacheDecodedImageDidBecomeAvailable,
            object: nil,
        )
    }

    @objc private func sceneWillDeactivate(_ notification: Notification) {
        guard let windowScene = notification.object as? UIWindowScene,
              let currentWindowScene = collectionView.window?.windowScene,
              windowScene === currentWindowScene else {
            return
        }
        gridModeCoordinator.interruptInteractionIfNeeded()
        endScrollMotionAndResetDragState()
        let completion = detachPendingDisplayPreparation()
        imagePipeline.suspendRenderedImageLoads()
        flushSettledPosition()
        gridModeCoordinator.cancelGeometryPrewarming()
        completion?(.superseded)
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        guard let windowScene = notification.object as? UIWindowScene,
              let currentWindowScene = collectionView.window?.windowScene,
              windowScene === currentWindowScene else {
            return
        }
        applyPendingLayoutAspectRefreshIfPossible(preparesImageWindow: false)
        imagePipeline.resumeVisibleImageLoadsIfNeeded()
        prepareCurrentImageWindowIfPossible()
        gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
    }

    @objc private func downloadableMediaCacheFileAvailabilityDidChange(
        _ notification: Notification
    ) {
        imagePipeline.handleCacheNotification(notification)
    }

    @objc private func downloadableMediaCacheDecodedImageDidBecomeAvailable(
        _ notification: Notification
    ) {
        imagePipeline.handleDecodedImageNotification(notification)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let update = viewport.layoutUpdate()
        let anchor: Int?
        switch gridModeCoordinator.prepareForGeometryChange(update.geometryChanged) {
        case let .ready(index):
            anchor = index
        case .retryAfterInteractionFinishes:
            view.setNeedsLayout()
            return
        }
        let geometryChanged = viewport.applyLayout(
            update, interactionAnchor: anchor, install: gridModeCoordinator.installCollectionLayout
        )
        guard scrollCoordinator.isActive else { return }
        if update.previousDecodeVariant != viewport.decodeVariant {
            imagePipeline.resetThumbnailWindow()
            reloadVisibleCells()
        }
        let wasPositioned = scrollCoordinator.hasFinishedInitialPositioning
        performInitialPositioningIfNeeded()
        if wasPositioned, geometryChanged, !scrollCoordinator.isApplyingPosition {
            settleCurrentPosition()
        } else if update.capturedInsets != nil {
            gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        gridModeCoordinator.cancelGeometryPrewarming()
        viewport.needsSafeAreaRefresh = true
        view.setNeedsLayout()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        imagePipeline.setVisible(true)
        applyPendingLayoutAspectRefreshIfPossible(preparesImageWindow: false)
        imagePipeline.resumeVisibleImageLoadsIfNeeded()
        prepareCurrentImageWindowIfPossible()
        gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        imagePipeline.setVisible(false)
        let completion = detachPendingDisplayPreparation()
        gridModeCoordinator.interruptInteractionIfNeeded()
        endScrollMotionAndResetDragState()
        flushSettledPosition()
        gridModeCoordinator.cancelGeometryPrewarming()
        completion?(.superseded)
    }

    var currentPagePosition: PlayerPagePosition? {
        guard let browseSnapshot,
              let tokenIndex = scrollCoordinator.forcedFocusedTokenIndex ?? scrollCoordinator.focusedTokenIndex else {
            return nil
        }
        return browseSnapshot.pagePosition(forTokenIndex: tokenIndex)
    }

    func pageLabel(for pagePosition: PlayerPagePosition) -> String? {
        guard let browseSnapshot,
              browseSnapshot.itemCount > 0,
              (0..<browseSnapshot.itemCount).contains(
                  browseSnapshot.initialTokenIndex
              ) else {
            return nil
        }
        let (tokenIndex, overflow) = browseSnapshot.initialTokenIndex
            .addingReportingOverflow(pagePosition.position)
        guard !overflow,
              (0..<browseSnapshot.itemCount).contains(tokenIndex) else {
            return nil
        }
        return Strings.pagePosition(
            current: tokenIndex + 1,
            total: browseSnapshot.itemCount
        )
    }

    var gridMode: MobileCollectionBrowserGridMode {
        gridModeCoordinator.gridMode
    }

    func makeGridModeMenu() -> UIMenu {
        gridModeCoordinator.makeMenu()
    }

    @discardableResult
    func setGridMode(_ gridMode: MobileCollectionBrowserGridMode) -> Bool {
        gridModeCoordinator.setGridMode(gridMode)
    }
    func setActive(_ active: Bool) {
        if active {
            loadViewIfNeeded()
        }
        guard scrollCoordinator.isActive != active else {
            if active {
                performInitialPositioningIfNeeded()
            }
            return
        }
        gridModeCoordinator.interruptInteractionIfNeeded()

        if active,
           let preparation = preparedTransition?.preparation,
           !finalizePreparedDisplay(preparation) {
            return
        }

        let cancelledPreparation = active ? nil : detachPendingDisplayPreparation()
        if !active {
            gridModeCoordinator.cancelGeometryPrewarming()
            flushSettledPosition()
            endScrollMotionAndResetDragState()
            scrollCoordinator.cancelScheduledScrollUpdate()
            scrollCoordinator.cancelPendingFocusPublication(resetLastPublicationTime: true)
            imagePipeline.resetThumbnailWindow()
            imagePipeline.cancelVisibleCellImageLoads()
        }

        scrollCoordinator.setActive(active)
        imagePipeline.setActive(active)
        collectionView.isScrollEnabled = active
        collectionView.isUserInteractionEnabled = active
        collectionView.scrollsToTop = active
        if active {
            reloadBrowseSnapshot(
                resetPublicationState: browseSnapshot == nil
            )
            reloadVisibleCells()
            performInitialPositioningIfNeeded()
            applyPendingLayoutAspectRefreshIfPossible(preparesImageWindow: false)
            if scrollCoordinator.hasFinishedInitialPositioning {
                observeCurrentAnchor(
                    focusCadence: .immediate,
                    preparesThumbnailWindow: true,
                    forcesThumbnailWindow: true
                )
                scrollCoordinator.settle(hasViewedToEnd: viewport.hasViewedToEnd)
            }
            gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
        }
        cancelledPreparation?(.superseded)
    }

    func prepareForDisplay(
        using preparation: PlayerCollectionBrowsePreparation,
        forcePosition: Bool = false,
        publishWhenStable: Bool,
        completion: @escaping @MainActor (
            MobilePlayerCollectionBrowserDisplayPreparationResult
        ) -> Void
    ) {
        loadViewIfNeeded()
        gridModeCoordinator.interruptInteractionIfNeeded()
        let supersededCompletion = detachPendingDisplayPreparation()
        let generation = scrollCoordinator.beginPositioning()
        guard isValid(preparation) else {
            scrollCoordinator.setApplyingPosition(false)
            cancelPreparedTransition()
            supersededCompletion?(.superseded)
            completion(.unavailable)
            return
        }
        stageTransition(for: preparation)
        viewport.sampleTokenIndex = preparation.focusedTokenIndex
        pendingDisplayPreparation = PendingDisplayPreparation(
            generation: generation,
            startedActive: scrollCoordinator.isActive,
            completion: completion
        )

        scrollCoordinator.setApplyingPosition(true)
        let snapshotChanged = applyBrowseSnapshotIfNeeded(
            preparation.snapshot,
            sampledAround: preparation.focusedTokenIndex
        )

        scrollCoordinator.beginPublicationPositioning(
            at: preparation.focusedTokenIndex,
            snapshotChanged: snapshotChanged
        )

        viewport.position(at: preparation.focusedTokenIndex, forceCenter: forcePosition || snapshotChanged)

        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                  self.pendingDisplayPreparation?.generation == generation
            else { return }
            self.collectionView.layoutIfNeeded()
            guard self.pendingDisplayPreparation?.generation == generation
            else { return }
            guard self.scrollCoordinator
                .isCurrentPositioningGeneration(generation),
                  self.browseSnapshot == preparation.snapshot,
                  !self.scrollCoordinator.isScrollMotionActive,
                  !self.gridModeCoordinator.hasInteractionState else {
                self.cancelPendingDisplayPreparation()
                return
            }
            self.pendingDisplayPreparation = nil
            self.scrollCoordinator.finishPositioning()
            if self.scrollCoordinator.isActive {
                self.preparedTransition = nil
            }
            self.applyPendingLayoutAspectRefreshIfPossible(
                preparesImageWindow: false
            )
            self.imagePipeline.resumeVisibleImageLoadsIfNeeded()
            self.imagePipeline.prepareThumbnailWindow(
                around: preparation.focusedTokenIndex,
                direction: self.lastPrefetchDirection,
                force: true
            )
            self.scrollCoordinator.observe(
                tokenIndex: preparation.focusedTokenIndex,
                focusCadence: .immediate
            )
            guard self.scrollCoordinator
                .isCurrentPositioningGeneration(generation) else {
                completion(.superseded)
                return
            }
            if publishWhenStable, self.scrollCoordinator.isActive {
                self.scrollCoordinator.settle(hasViewedToEnd: self.viewport.hasViewedToEnd)
            }
            self.gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
            completion(.prepared)
        }
        supersededCompletion?(.superseded)
    }

    private func detachPendingDisplayPreparation() -> (@MainActor (
        MobilePlayerCollectionBrowserDisplayPreparationResult
    ) -> Void)? {
        let pending = pendingDisplayPreparation
        let ownsPosition = pending.map {
            scrollCoordinator.isCurrentPositioningGeneration($0.generation)
        } ?? false
        pendingDisplayPreparation = nil
        scrollCoordinator.cancelPositioning()
        guard let pending else { return nil }
        if ownsPosition {
            scrollCoordinator.finishPositioning()
        }
        imagePipeline.cancelPendingThumbnailWindowPreparation()
        if pending.startedActive {
            preparedTransition = nil
        } else if let preparedTransition {
            restorePreparedTransition(preparedTransition)
        }
        return pending.completion
    }

    func canCommitPreparedDisplay(
        _ preparation: PlayerCollectionBrowsePreparation
    ) -> Bool {
        !scrollCoordinator.isActive
            && !scrollCoordinator.isApplyingPosition
            && browseSnapshot == preparation.snapshot
            && preparedTransition?.preparation == preparation
    }

    func commitPreparedDisplay(
        _ preparation: PlayerCollectionBrowsePreparation
    ) {
        assert(canCommitPreparedDisplay(preparation))
        preparedTransition = nil
    }

    @discardableResult
    func finalizePreparedDisplay(
        _ preparation: PlayerCollectionBrowsePreparation
    ) -> Bool {
        guard browseSnapshot == preparation.snapshot,
              playbackSession.collectionBrowseSnapshot()
                == preparation.snapshot else {
            return false
        }
        if let preparedTransition {
            guard preparedTransition.preparation == preparation else {
                return false
            }
            self.preparedTransition = nil
        }
        return true
    }

    func cancelPendingDisplayPreparation() {
        let completion = detachPendingDisplayPreparation()
        if let preparedTransition {
            if scrollCoordinator.isActive {
                self.preparedTransition = nil
            } else {
                restorePreparedTransition(preparedTransition)
            }
        }
        completion?(.superseded)
    }

    func canSelectItem(at location: CGPoint, in coordinateView: UIView) -> Bool {
        guard scrollCoordinator.isActive, !gridModeCoordinator.hasInteractionState else {
            return false
        }
        let point = collectionView.convert(location, from: coordinateView)
        guard let indexPath = collectionView.indexPathForItem(at: point) else {
            return false
        }
        return canSelectBrowserCell(at: indexPath.item)
    }

    private func canSelectBrowserCell(at tokenIndex: Int) -> Bool {
        guard !gridModeCoordinator.blocksSelection,
              let pagePosition = browseSnapshot?.pagePosition(forTokenIndex: tokenIndex),
              playbackSession.canRender(pagePosition: pagePosition),
              let identity = browserContentIdentity(forTokenIndex: tokenIndex),
              let cell = collectionView.cellForItem(
                  at: IndexPath(item: tokenIndex, section: 0)
              ) as? MobilePlayerCollectionBrowserCell else {
            return false
        }
        return cell.canSelect(representing: identity)
    }

    func preparedTransitionSelection(
        for pagePosition: PlayerPagePosition
    ) -> MobilePlayerBrowserTransitionSelection? {
        guard let preparation = playbackSession.prepareCollectionBrowse(
            containing: pagePosition
        ) else {
            return nil
        }
        return preparedTransitionSelection(using: preparation)
    }

    func preparedTransitionSelection(
        using preparation: PlayerCollectionBrowsePreparation
    ) -> MobilePlayerBrowserTransitionSelection? {
        loadViewIfNeeded()
        gridModeCoordinator.interruptInteractionIfNeeded()
        guard isValid(preparation) else { return nil }
        stageTransition(for: preparation)

        scrollCoordinator.cancelScheduledScrollUpdate()
        scrollCoordinator.cancelPendingFocusPublication(resetLastPublicationTime: false)
        scrollCoordinator.setApplyingPosition(true)
        let snapshotChanged = applyBrowseSnapshotIfNeeded(
            preparation.snapshot,
            sampledAround: preparation.focusedTokenIndex
        )
        scrollCoordinator.resetInitialPositioning(at: preparation.focusedTokenIndex, resetsLastEmittedFocus: true)
        imagePipeline.resetThumbnailWindow()
        viewport.position(at: preparation.focusedTokenIndex, forceCenter: snapshotChanged)
        scrollCoordinator.setApplyingPosition(false)
        guard let selection = transitionSelection(
            tokenIndex: preparation.focusedTokenIndex
        ) else {
            cancelPreparedTransition()
            return nil
        }
        return selection
    }

    func cancelPreparedTransition() {
        let completion = detachPendingDisplayPreparation()
        if let preparedTransition {
            restorePreparedTransition(preparedTransition)
        }
        completion?(.superseded)
    }

    private func isValid(_ preparation: PlayerCollectionBrowsePreparation) -> Bool {
        preparation.snapshot.pagePosition(
            forTokenIndex: preparation.focusedTokenIndex
        ) != nil
    }

    private func stageTransition(for preparation: PlayerCollectionBrowsePreparation) {
        endScrollMotionAndResetDragState()
        if let preparedTransition, preparedTransition.preparation != preparation {
            restorePreparedTransition(preparedTransition)
        }
        guard preparedTransition == nil else { return }
        preparedTransition = PreparedTransition(
            preparation: preparation,
            viewport: viewport.snapshot(),
            imagePipelineSnapshot: imagePipeline.snapshot()
        )
    }

    private func restorePreparedTransition(_ preparedTransition: PreparedTransition) {
        self.preparedTransition = nil
        gridModeCoordinator.resetGeometryState()
        scrollCoordinator.cancelScheduledScrollUpdate()
        scrollCoordinator.cancelPendingFocusPublication(resetLastPublicationTime: false)
        viewport.restore(preparedTransition.viewport, reload: {
            imagePipeline.cancelVisibleCellImageLoads()
            imagePipeline.resetVisibleCellTracking()
            collectionView.reloadData()
            gridModeCoordinator.configureCollectionLayout()
        }, reconcile: imagePipeline.reconcileVisibleCells)
        imagePipeline.restore(preparedTransition.imagePipelineSnapshot)
        scrollCoordinator.setApplyingPosition(false)
        gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
    }

    func scrollToFirstItemAndPublish() {
        guard let preparation = playbackSession.prepareCollectionBrowse(
            containing: playbackSession.startPagePosition()
        ) else {
            return
        }

        endScrollMotionAndResetDragState()
        prepareForDisplay(
            using: preparation,
            forcePosition: true,
            publishWhenStable: true
        ) { _ in }
    }

    func flushSettledPosition() {
        guard scrollCoordinator.isActive, !isFlushingSettledPosition else { return }
        isFlushingSettledPosition = true
        defer { isFlushingSettledPosition = false }
        gridModeCoordinator.interruptInteractionIfNeeded()
        scrollCoordinator.cancelScheduledScrollUpdate()
        observeCurrentAnchor(
            focusCadence: .immediate,
            preparesThumbnailWindow: false,
            forcesThumbnailWindow: false
        )
        scrollCoordinator.finalFlush(hasViewedToEnd: viewport.hasViewedToEnd)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        browseSnapshot?.itemCount ?? 0
    }

    func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: Self.cellReuseIdentifier,
            for: indexPath
        )
        guard let browserCell = cell as? MobilePlayerCollectionBrowserCell else { return cell }
        configureBrowserCell(browserCell, at: indexPath)
        gridModeCoordinator.didConfigureCell(browserCell, at: indexPath)
        return browserCell
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        gridModeCoordinator.willDisplayCell(cell, at: indexPath)
        guard let browserCell = cell as? MobilePlayerCollectionBrowserCell else {
            return
        }
        imagePipeline.willDisplay(
            cell: browserCell,
            tokenIndex: indexPath.item,
            intersectsViewport: {
                MobilePlayerCollectionBrowserTransitionSupport
                    .itemIntersectsViewport(
                    at: indexPath,
                    cell: browserCell,
                    collectionView: collectionView,
                    viewportView: view
                )
            }
        )
    }

    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        imagePipeline.willEndDisplaying(cell: cell, tokenIndex: indexPath.item)
        gridModeCoordinator.didEndDisplayingCell(cell, at: indexPath)
        guard let browserCell = cell as? MobilePlayerCollectionBrowserCell else {
            return
        }
        imagePipeline.didEndDisplaying(
            cell: browserCell,
            tokenIndex: indexPath.item
        )
    }

    func collectionView(
        _ collectionView: UICollectionView,
        shouldSelectItemAt indexPath: IndexPath
    ) -> Bool {
        scrollCoordinator.isActive
            && !gridModeCoordinator.hasInteractionState
            && canSelectBrowserCell(at: indexPath.item)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        performSelection(at: indexPath.item)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard scrollCoordinator.isActive,
              !gridModeCoordinator.hasInteractionState,
              canSelectBrowserCell(at: indexPath.item),
              let descriptor = viewport.imageSources(at: indexPath.item)?.thumbnailDescriptor,
              !descriptor.collectionId.isEmpty,
              !descriptor.tokenId.isEmpty else {
            return nil
        }

        let configuration = UIContextMenuConfiguration(
            identifier: indexPath as NSIndexPath,
            previewProvider: nil
        ) { [weak self] _ in
            guard let self, canSelectBrowserCell(at: indexPath.item),
                  let browseSnapshot, browseSnapshot.collectionId == descriptor.collectionId else {
                return nil
            }
            let token = browseSnapshot.generateToken(at: descriptor.tokenIndex)

            var children: [UIMenuElement] = [
                MobilePlayerBookmarkMenuAction(
                    target: .init(
                        collectionId: descriptor.collectionId,
                        tokenId: descriptor.tokenId
                    )
                ).makeDeferredElement()
            ]
            if let url = token?.url {
                children.append(
                    UIAction(title: Strings.viewOnBlockExplorer, image: UIImage(systemName: "globe")) { _ in
                        UIApplication.shared.open(url)
                    }
                )
            }

            return UIMenu(title: token?.displayName ?? "", children: children)
        }
        configuration.preferredMenuElementOrder = .fixed
        return configuration
    }

    func collectionView(
        _ collectionView: UICollectionView,
        willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
        animator: UIContextMenuInteractionCommitAnimating
    ) {
        guard let indexPath = configuration.identifier as? IndexPath else { return }
        let tokenIndex = indexPath.item
        guard canSelectBrowserCell(at: tokenIndex) else {
            animator.preferredCommitStyle = .dismiss
            return
        }
        guard let pagePosition = browseSnapshot?.pagePosition(forTokenIndex: tokenIndex) else {
            animator.preferredCommitStyle = .dismiss
            animator.addCompletion { [weak self] in
                self?.performSelection(at: tokenIndex)
            }
            return
        }

        var didFinishCommitAnimation = false
        var didFailSwitch = false
        var didRunFallback = false
        let runFallbackIfReady = { [weak self] in
            guard didFinishCommitAnimation,
                  didFailSwitch,
                  !didRunFallback else {
                return
            }
            didRunFallback = true
            self?.performSelection(at: tokenIndex)
        }
        guard onImmediateSelection?(pagePosition, {
            didFailSwitch = true
            runFallbackIfReady()
        }) == true else {
            animator.preferredCommitStyle = .dismiss
            animator.addCompletion { [weak self] in
                self?.performSelection(at: tokenIndex)
            }
            return
        }

        animator.preferredCommitStyle = .pop
        animator.addCompletion {
            didFinishCommitAnimation = true
            runFallbackIfReady()
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        let completion = detachPendingDisplayPreparation()
        gridModeCoordinator.prepareForDragging()
        scrollCoordinator.cancelScrollMotionAnimationTimeout()
        if scrollCoordinator.beginDrag(
            contentOffsetY: scrollView.contentOffset.y,
            clampedContentOffsetY:
                collectionView.clampedVerticalContentOffsetY(scrollView.contentOffset.y)
        ) {
            beginScrollSessionSignpost()
            imagePipeline.setScrollMotionActive(true)
            gridModeCoordinator.dragDidBeginScrollMotion()
            imagePipeline.demoteVisibleImageLoadsIfNeeded()
            prepareCurrentImageWindowIfPossible()
        }
        let verticalRange = collectionView.verticalContentOffsetRange
        if verticalRange.upperBound - verticalRange.lowerBound <= CollectionBrowserViewport.boundaryEpsilon,
           scrollCoordinator.markCurrentDragAcknowledged() {
            playbackSession.acknowledgeIntentionalViewingPosition()
        }
        completion?(.superseded)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let gridModeObservation = gridModeCoordinator
            .observeScrollDuringGridMode(scrollView)
        guard gridModeObservation.shouldContinue else { return }
        let previousOffsetY = scrollCoordinator.observeContentOffset(
            scrollView.contentOffset.y
        )
        guard scrollCoordinator.isActive,
              scrollCoordinator.hasFinishedInitialPositioning,
              !scrollCoordinator.isApplyingPosition else {
            return
        }
        viewport.releaseRetainedFocusForOutwardPullIfNeeded(scrollView)
        acknowledgeIntentionalScrollIfNeeded(scrollView)
        if let previousOffsetY {
            let offsetDelta = PlayerCollectionScrollPolicy.boundedContentOffsetDelta(
                previousOffsetY: previousOffsetY,
                currentOffsetY: scrollView.contentOffset.y,
                validRange: collectionView.verticalContentOffsetRange
            )
            _ = scrollCoordinator.updatePrefetchDirection(
                offsetDelta: offsetDelta,
                epsilon: CollectionBrowserViewport.boundaryEpsilon
            )
        }
        scrollCoordinator.scheduleScrollUpdate()
        if gridModeObservation.settlesAfterImmediateOffset {
            gridModeCoordinator.settleAfterImmediateOffsetIfPossible()
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard !decelerate else { return }
        endScrollMotionAndResetDragState()
        settleAfterApplyingPendingWindowSafeAreaRefresh()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        endScrollMotionAndResetDragState()
        settleAfterApplyingPendingWindowSafeAreaRefresh()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        settleScrollMotionIfIdle(scrollView)
    }

    private func settleScrollMotionIfIdle(_ scrollView: UIScrollView) {
        guard !scrollView.isTracking,
              !scrollView.isDragging,
              !scrollView.isDecelerating,
              scrollCoordinator.dragStartContentOffsetY == nil else {
            return
        }
        endScrollMotion()
        settleAfterApplyingPendingWindowSafeAreaRefresh()
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard scrollCoordinator.isActive else { return false }
        let interruptedGridModeSettle = gridModeCoordinator
            .finalizeInterruptibleSettle()
        guard !gridModeCoordinator.hasInteractionState else { return false }
        endScrollMotionAndResetDragState()
        let hasScrollMotion =
            scrollView.contentOffset.y
                > collectionView.verticalContentOffsetRange.lowerBound + CollectionBrowserViewport.boundaryEpsilon
        if hasScrollMotion {
            beginScrollMotion()
            gridModeCoordinator.discardTransitionCover()
            scrollCoordinator.scheduleScrollMotionAnimationTimeout()
        }
        viewport.retainFocus(nil)
        scrollCoordinator.cancelScheduledScrollUpdate()
        scrollCoordinator.lastScrollOffsetY = scrollView.contentOffset.y
        if interruptedGridModeSettle, !hasScrollMotion {
            gridModeCoordinator.settleAfterImmediateOffsetIfPossible()
        }
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        settleScrollMotionIfIdle(scrollView)
    }

    private func applyBrowseSnapshotIfNeeded(
        _ snapshot: PlayerCollectionBrowseSnapshot?,
        sampledAround focusedTokenIndex: Int?
    ) -> Bool {
        let snapshotChanged = browseSnapshot != snapshot
        if snapshotChanged {
            gridModeCoordinator.applyBrowseSnapshot(
                snapshot,
                sampledAround: focusedTokenIndex,
                gridMode: gridMode
            )
        }
        return snapshotChanged
    }

    private func reloadBrowseSnapshot(resetPublicationState: Bool) {
        let newSnapshot = playbackSession.collectionBrowseSnapshot()
        let snapshotChanged = newSnapshot != browseSnapshot
        guard snapshotChanged || resetPublicationState else { return }

        if !resetPublicationState,
           snapshotChanged,
           let newSnapshot,
           let currentSnapshot = browseSnapshot,
           CollectionBrowseSnapshotUpdatePolicy.isSettledPositionEcho(
               currentCollectionId: currentSnapshot.collectionId,
               currentItemCount: currentSnapshot.itemCount,
               updatedCollectionId: newSnapshot.collectionId,
               updatedItemCount: newSnapshot.itemCount,
               updatedInitialTokenIndex: newSnapshot.initialTokenIndex,
               lastPublishedTokenIndex:
                   scrollCoordinator.publicationState?.lastPublishedTokenIndex
           ) {
            viewport.browseSnapshot = newSnapshot
            return
        }

        let restorationIndex = PlayerCollectionScrollPolicy.restorationIndex(
            savedIndex: newSnapshot?.initialTokenIndex,
            itemCount: newSnapshot?.itemCount ?? 0
        )
        gridModeCoordinator.applyBrowseSnapshot(
            newSnapshot,
            sampledAround: restorationIndex,
            gridMode: gridMode
        )

        scrollCoordinator.resetInitialPositioning(at: restorationIndex, resetsLastEmittedFocus: true)
        viewport.retainFocus(restorationIndex)
        imagePipeline.resetThumbnailWindow()
        scrollCoordinator.cancelPendingFocusPublication(resetLastPublicationTime: true)
    }

    private func performInitialPositioningIfNeeded() {
        guard pendingDisplayPreparation == nil,
              !scrollCoordinator.hasFinishedInitialPositioning,
              viewport.lastLayoutSize != .zero,
              let browseSnapshot,
              let targetTokenIndex = PlayerCollectionScrollPolicy.restorationIndex(
                savedIndex: browseSnapshot.initialTokenIndex,
                itemCount: browseSnapshot.itemCount
              ),
              collectionView.bounds.width > 0,
              collectionView.bounds.height > 0 else {
            return
        }

        scrollCoordinator.setApplyingPosition(true)
        viewport.position(at: targetTokenIndex, forceCenter: true)
        scrollCoordinator.finishPositioning()
        scrollCoordinator.observe(tokenIndex: targetTokenIndex, focusCadence: .immediate)
        scrollCoordinator.settle(hasViewedToEnd: viewport.hasViewedToEnd)
        if let position = browseSnapshot.pagePosition(forTokenIndex: targetTokenIndex) {
            onInitialPagePosition?(position)
        }
        imagePipeline.prepareThumbnailWindow(around: targetTokenIndex, direction: .forward, force: true)
        gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
    }

    private func acknowledgeIntentionalScrollIfNeeded(_ scrollView: UIScrollView) {
        let currentContentOffsetY = collectionView.clampedVerticalContentOffsetY(scrollView.contentOffset.y)
        guard scrollCoordinator.acknowledgeIntentionalScrollIfNeeded(
            clampedContentOffsetY: currentContentOffsetY,
            epsilon: CollectionBrowserViewport.boundaryEpsilon
        ) else { return }
        playbackSession.acknowledgeIntentionalViewingPosition()
    }

    func endScrollMotionAndResetDragState() {
        endScrollMotion()
        scrollCoordinator.resetDragState()
    }

    private func beginScrollMotion() {
        let completion = detachPendingDisplayPreparation()
        defer { completion?(.superseded) }
        guard scrollCoordinator.beginScrollMotion() else { return }
        beginScrollSessionSignpost()
        imagePipeline.setScrollMotionActive(true)
        gridModeCoordinator.cancelGeometryPrewarming()
        imagePipeline.demoteVisibleImageLoadsIfNeeded()
        prepareCurrentImageWindowIfPossible()
    }

    private func endScrollMotion() {
        scrollCoordinator.endScrollMotion()
        endScrollSessionSignpost()
        imagePipeline.setScrollMotionActive(false)
        imagePipeline.cancelDenseGridImageRefreshes()
        if viewport.needsSafeAreaRefresh {
            view.setNeedsLayout()
        }
    }

    private func beginScrollSessionSignpost() {
        guard scrollSessionSignpost == nil else { return }
        scrollSessionSignpost = Self.signposter.beginInterval("ScrollSession")
    }

    private func endScrollSessionSignpost() {
        if let scrollSessionSignpost {
            Self.signposter.endInterval("ScrollSession", scrollSessionSignpost)
            self.scrollSessionSignpost = nil
        }
    }

    private func handleScrollMotionAnimationTimeout() {
        endScrollMotion()
        settleAfterApplyingPendingWindowSafeAreaRefresh()
    }

    func settleAfterApplyingPendingWindowSafeAreaRefresh() {
        guard !scrollCoordinator.isApplyingPosition else { return }
        if viewport.needsSafeAreaRefresh,
           let anchor = viewport.currentAnchorTokenIndex() {
            scrollCoordinator.focusedTokenIndex = anchor
        }
        let previousSettlementGeneration = scrollCoordinator.settlementGeneration
        if viewport.needsSafeAreaRefresh {
            view.setNeedsLayout()
        }
        view.layoutIfNeeded()
        if scrollCoordinator.settlementGeneration == previousSettlementGeneration {
            settleCurrentPosition()
        }
    }

    private func observeCurrentAnchor(
        focusCadence:
            MobilePlayerCollectionBrowserScrollCoordinator
                .FocusPublicationCadence,
        preparesThumbnailWindow: Bool,
        forcesThumbnailWindow: Bool
    ) {
        guard let tokenIndex = viewport.currentAnchorTokenIndex() else { return }
        scrollCoordinator.observe(
            tokenIndex: tokenIndex,
            focusCadence: focusCadence
        )
        if preparesThumbnailWindow {
            imagePipeline.prepareThumbnailWindow(
                around: tokenIndex,
                direction: lastPrefetchDirection,
                force: forcesThumbnailWindow
            )
        }
    }

    func settleCurrentPosition() {
        guard scrollCoordinator.isActive else { return }
        scrollCoordinator.beginSettlement()
        applyPendingLayoutAspectRefreshIfPossible(
            preparesImageWindow: false
        )
        imagePipeline.resumeVisibleImageLoadsIfNeeded()
        observeCurrentAnchor(
            focusCadence: .immediate,
            preparesThumbnailWindow: true,
            forcesThumbnailWindow: true
        )
        scrollCoordinator.settle(hasViewedToEnd: viewport.hasViewedToEnd)
        gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
    }

    private func performSelection(at tokenIndex: Int) {
        guard !gridModeCoordinator.hasInteractionState,
              canSelectBrowserCell(at: tokenIndex) else {
            return
        }
        endScrollMotionAndResetDragState()
        guard let selection = transitionSelection(tokenIndex: tokenIndex) else {
            settleCurrentPosition()
            return
        }
        guard onSelection?(selection) == true else {
            settleCurrentPosition()
            return
        }
        settleSelection(at: tokenIndex)
    }

    private func settleSelection(at tokenIndex: Int) {
        guard scrollCoordinator.isActive,
              browseSnapshot?.pagePosition(forTokenIndex: tokenIndex) != nil else {
            return
        }

        scrollCoordinator.cancelScheduledScrollUpdate()
        viewport.retainFocus(tokenIndex)
        playbackSession.acknowledgeIntentionalViewingPosition()
        scrollCoordinator.observe(
            tokenIndex: tokenIndex,
            focusCadence: .immediate
        )
        scrollCoordinator.settle(hasViewedToEnd: viewport.hasViewedToEnd)
    }

    private func publishSettledPagePosition(
        _ publication: PlayerCollectionScrollPublication
    ) -> Bool {
        guard let pagePosition = browseSnapshot?.pagePosition(
            forTokenIndex: publication.tokenIndex
        ) else {
            return false
        }
        return onSettledPagePosition?(
            pagePosition,
            publication.hasViewedToEnd
        ) == true
    }

    func prepareCurrentImageWindowIfPossible() {
        guard scrollCoordinator.isActive,
              imagePipeline.isVisible,
              collectionView.window?.windowScene?.activationState
                == .foregroundActive,
              let tokenIndex = viewport.currentAnchorTokenIndex() else {
            return
        }
        imagePipeline.prepareThumbnailWindow(
            around: tokenIndex,
            direction: lastPrefetchDirection,
            force: true
        )
    }

    private func transitionSelection(tokenIndex: Int) -> MobilePlayerBrowserTransitionSelection? {
        guard let selectedSnapshot = itemSnapshot(tokenIndex: tokenIndex) else { return nil }
        let neighbors = collectionView.indexPathsForVisibleItems
            .map(\.item)
            .filter { $0 != tokenIndex }
            .sorted()
            .compactMap(itemSnapshot(tokenIndex:))
        return MobilePlayerBrowserTransitionSelection(
            selectedSnapshot: selectedSnapshot,
            visibleNeighborSnapshots: neighbors
        )
    }

    private func itemSnapshot(tokenIndex: Int) -> MobilePlayerBrowserItemSnapshot? {
        let indexPath = IndexPath(item: tokenIndex, section: 0)
        guard let cell = collectionView.cellForItem(at: indexPath) as? MobilePlayerCollectionBrowserCell,
              let identity = browserContentIdentity(
                  forTokenIndex: tokenIndex
              ),
              cell.canSelect(representing: identity),
              let pagePosition = browseSnapshot?.pagePosition(forTokenIndex: tokenIndex) else {
            return nil
        }
        let hasLoadedImage = cell.prepareForTransitionSnapshot(tokenIndex: tokenIndex)
        guard let snapshot = cell.transitionSnapshot(
            afterScreenUpdates: hasLoadedImage
        ) else {
            return nil
        }

        return MobilePlayerBrowserItemSnapshot(
            tokenIndex: tokenIndex,
            pagePosition: pagePosition,
            descriptor: cell.descriptor,
            fallbackImageSize: cell.displayedImageSize,
            hasLoadedImage: hasLoadedImage,
            frameInWindow: snapshot.frameInWindow,
            snapshotView: snapshot.view,
            imageDecodeVariant: viewport.decodeVariant
        )
    }

    private func handlePreparedImageSources() {
        if !gridModeCoordinator.reconcilePublishedImageSources() {
            reconcileVisiblePublishedImageSources()
        }
        viewport.requestAspectRefresh()
        applyPendingLayoutAspectRefreshIfPossible()
    }

    private func applyPendingLayoutAspectRefreshIfPossible(
        preparesImageWindow: Bool = true
    ) {
        guard viewport.needsAspectRefresh,
              scrollCoordinator.isActive,
              imagePipeline.isVisible,
              collectionView.window?.windowScene?.activationState
                == .foregroundActive,
              pendingDisplayPreparation == nil,
              preparedTransition == nil,
              !scrollCoordinator.isScrollMotionActive,
              !scrollCoordinator.isApplyingPosition,
              !gridModeCoordinator.hasInteractionState else { return }

        switch viewport.refreshAspectIfNeeded(configureLayout: gridModeCoordinator.configureCollectionLayout) {
        case .unchanged:
            return
        case .placeholders:
            reloadVisibleCells()
        case .geometry:
            reloadVisibleCells()
            if preparesImageWindow { prepareCurrentImageWindowIfPossible() }
            gridModeCoordinator.scheduleGeometryPrewarmIfPossible()
        }
    }

    private func browserContentIdentity(
        forTokenIndex tokenIndex: Int
    ) -> MobilePlayerBrowserContentIdentity? {
        guard let browseSnapshot,
              browseSnapshot.pagePosition(forTokenIndex: tokenIndex) != nil else {
            return nil
        }
        return MobilePlayerBrowserContentIdentity(
            collectionId: browseSnapshot.collectionId,
            tokenIndex: tokenIndex
        )
    }

    private func configureBrowserCell(
        _ cell: MobilePlayerCollectionBrowserCell,
        at indexPath: IndexPath,
        requiredImageQuality: CollectionBrowseImageQuality? = nil,
        imageLoadPolicy: MobilePlayerCollectionBrowserCell.ImageLoadPolicy? = nil,
        allowsLocalLargeImageUpgrade: Bool? = nil,
        imageDecodeVariant: DownloadableMediaImageDecodeVariant? = nil
    ) {
        guard let contentIdentity = browserContentIdentity(
            forTokenIndex: indexPath.item
        ) else {
            cell.prepareForGridModePhantomReuse()
            return
        }
        let imageSources = viewport.imageSources(at: indexPath.item)
        imagePipeline.configure(
            cell: cell,
            tokenIndex: indexPath.item,
            requiredImageQuality: requiredImageQuality,
            imageLoadPolicy: imageLoadPolicy,
            apply: {
                resolvedRequiredImageQuality,
                resolvedImageLoadPolicy,
                resolvedImageDecodeVariant in
                cell.configure(
                    contentIdentity: contentIdentity,
                    itemCount: browseSnapshot?.itemCount ?? 0,
                    imageSources: imageSources,
                    requiredImageQuality: resolvedRequiredImageQuality,
                    missingDescriptorFallbackSpec: viewport.aspectState.placeholderSpec(at: indexPath.item),
                    imageLoadPolicy: resolvedImageLoadPolicy,
                    fadesFirstImage: gridModeCoordinator.fadesFirstImage,
                    allowsLocalLargeImageUpgrade: allowsLocalLargeImageUpgrade
                        ?? gridMode.allowsLocalLargeImageUpgrade,
                    imageDecodeVariant: imageDecodeVariant
                        ?? resolvedImageDecodeVariant
                )
            }
        )
    }

    func reloadVisibleCells() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath) as? MobilePlayerCollectionBrowserCell else {
                continue
            }
            configureBrowserCell(cell, at: indexPath)
        }
    }

    private func reconcileVisiblePublishedImageSources() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath)
                as? MobilePlayerCollectionBrowserCell,
                  !cell.hasImageSources(tokenIndex: indexPath.item),
                  viewport.imageSources(at: indexPath.item) != nil else {
                continue
            }
            configureBrowserCell(cell, at: indexPath)
        }
    }

#if DEBUG
    var trackedVisibleTokenIndicesForTesting: Set<Int> {
        imagePipeline.trackedVisibleTokenIndicesForTesting
    }

    var pendingDenseGridImageRefreshCount: Int {
        imagePipeline.pendingDenseGridImageRefreshCount
    }

    var isDenseGridImageDisplayLinkActive: Bool {
        imagePipeline.isDenseGridImageDisplayLinkActive
    }

    var isScrollMotionAnimationTimeoutScheduled: Bool {
        scrollCoordinator.isScrollMotionAnimationTimeoutScheduled
    }

    var isScrollMotionActiveForTesting: Bool {
        scrollCoordinator.isScrollMotionActive
    }

    var hasPendingGridModeGeometryPrewarmForTesting: Bool {
        gridModeCoordinator.lifecycleStateForTesting
            .hasPendingGeometryPrewarm
    }

    func drainDenseGridImageDisplayLinkFrameForTesting(
        currentTime: () -> CFTimeInterval = CACurrentMediaTime
    ) -> Int {
        imagePipeline.drainDenseGridImageDisplayLinkFrameForTesting(
            currentTime: currentTime
        )
    }

    func replacePendingDenseGridImageRefreshesForTesting(
        tokenIndices: [Int]
    ) {
        imagePipeline.replacePendingDenseGridImageRefreshesForTesting(
            tokenIndices: tokenIndices
        )
    }

    func expireScrollMotionAnimationForTesting() {
        guard scrollCoordinator.isScrollMotionActive else { return }
        endScrollMotion()
        settleAfterApplyingPendingWindowSafeAreaRefresh()
    }

    func resetGridModeGeometryPrewarmingForTesting() {
        gridModeCoordinator.resetGeometryState()
    }

    func browseImageSourcesForTesting(
        tokenIndex: Int
    ) -> CollectionBrowseImageSources? {
        viewport.imageSources(at: tokenIndex)
    }

    var cachedImageSourceCountForTesting: Int {
        viewport.imageSourcesCache.cachedImageSourceCount
    }
#endif

#if DEBUG || targetEnvironment(simulator)
    func handleGridModePinchForTesting(
        _ recognizer: UIPinchGestureRecognizer
    ) {
        gridModeCoordinator.handleGridModePinchForTesting(recognizer)
    }
#endif

}
