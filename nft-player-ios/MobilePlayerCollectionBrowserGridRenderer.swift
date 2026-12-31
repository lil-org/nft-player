// ∅ 2026 lil org

import QuartzCore
import PlayerMediaCache
import UIKit
import PlayerCatalog
import PlayerPlayback

struct GridModeGestureAnchor {
    let tokenIndex: Int
    let viewportPoint: CGPoint
    let relativeItemPoint: CGPoint
    let baseContentOffsetY: CGFloat
}

enum GridModeRebaseClock {
    case drift
    case destinationEndpoint
    case sourceEndpoint(installationScale: CGFloat)
}

struct GridModeRebase {
    let transform: PlayerBrowserGridCrossfadePlaneRebase
    let clock: GridModeRebaseClock
    var progress: CGFloat

    mutating func applying(
        to baseTransform: CGAffineTransform,
        scale: CGFloat,
        driftProgress: CGFloat,
        settleProgress: CGFloat
    ) -> CGAffineTransform {
        let appliedProgress: CGFloat
        switch clock {
        case .drift:
            appliedProgress = driftProgress
        case .destinationEndpoint:
            appliedProgress = PlayerBrowserGridCrossfadePlaneRebase
                .endpointClockProgress(
                    previousProgress: progress,
                    driftProgress: driftProgress,
                    settleProgress: settleProgress
                )
            progress = appliedProgress
        case let .sourceEndpoint(installationScale):
            appliedProgress = PlayerBrowserGridCrossfadePlaneRebase
                .sourceEndpointClockProgress(
                    previousProgress: progress,
                    scale: scale,
                    installationScale: installationScale
                )
            progress = appliedProgress
        }
        return transform.applying(to: baseTransform, progress: appliedProgress)
    }
}

struct GridModePlaneRequest {
    let id: UUID
    let toMode: MobileCollectionBrowserGridMode
    let layoutAspectState: MobilePlayerCollectionBrowserLayoutAspectState
    let anchorTokenIndex: Int
    let transitionLayout: MobilePlayerBrowserGridTransition
    let crossfade: PlayerBrowserGridCrossfade
    let latticeMap: MobilePlayerBrowserGridLatticeMap
    let imageDecodeVariant: DownloadableMediaImageDecodeVariant

    init(
        id: UUID,
        toMode: MobileCollectionBrowserGridMode,
        layoutAspectState: MobilePlayerCollectionBrowserLayoutAspectState,
        anchorTokenIndex: Int,
        transitionLayout: MobilePlayerBrowserGridTransition,
        crossfade: PlayerBrowserGridCrossfade,
        latticeMap: MobilePlayerBrowserGridLatticeMap,
        imageDecodeVariant: DownloadableMediaImageDecodeVariant = .full
    ) {
        self.id = id
        self.toMode = toMode
        self.layoutAspectState = layoutAspectState
        self.anchorTokenIndex = anchorTokenIndex
        self.transitionLayout = transitionLayout
        self.crossfade = crossfade
        self.latticeMap = latticeMap
        self.imageDecodeVariant = imageDecodeVariant.normalized
    }
}

struct GridModePlaneContext {
    let request: GridModePlaneRequest
    var rebase: GridModeRebase?

    var id: UUID { request.id }
    var toMode: MobileCollectionBrowserGridMode { request.toMode }
    var layoutAspectState: MobilePlayerCollectionBrowserLayoutAspectState {
        request.layoutAspectState
    }
    var anchorTokenIndex: Int { request.anchorTokenIndex }
    var transitionLayout: MobilePlayerBrowserGridTransition {
        request.transitionLayout
    }
    var crossfade: PlayerBrowserGridCrossfade { request.crossfade }
    var latticeMap: MobilePlayerBrowserGridLatticeMap { request.latticeMap }
    var imageDecodeVariant: DownloadableMediaImageDecodeVariant {
        request.imageDecodeVariant
    }

    func terminalOutgoingPlane(
        panDeltaY: CGFloat
    ) -> PlayerBrowserGridCrossfadePlane {
        crossfade.outgoingPlane(
            scale: transitionLayout.itemWidthRatio,
            panDeltaY: panDeltaY
        )
    }
}

@MainActor
final class MobilePlayerCollectionBrowserGridRenderer: NSObject {
    typealias CellConfiguration = GridMaterializer.CellConfiguration
    typealias ContentAccess = GridMaterializer.ContentAccess
    typealias ImageAccess = GridMaterializer.ImageAccess

    struct RenderSnapshot {
        let gestureAnchor: GridModeGestureAnchor?
        let visualAnchor: CGPoint?
    }

    struct CommitPreparation {
        let id: UUID
        let planeRequest: GridModePlaneRequest
        let terminalContentOffsetY: CGFloat
        let carryoverSourceCount: Int
    }

    struct DirectCommitPreparation {
        let id: UUID
    }

    struct FinishState {
        let wasCollectionViewPrefetchingEnabled: Bool
        let pannedContentOffsetY: CGFloat?
        let clearsTransitionPlaceholderTones: Bool
    }

    enum Lifecycle {
        case idle
        case active(Session)
        case committing(CommitState)
    }

    enum LifecycleName: Equatable {
        case idle
        case active
        case committing
    }

    typealias MaterializationDrainResult = GridMaterializationScheduler.DrainResult
    typealias Session = GridRenderSession

    final class CommitState {
        let id = UUID()
        let session: Session
        fileprivate let plane: GridModePlaneContext?
        let sources: [MobilePlayerBrowserGridCarryoverSource]
        let fallbackSourceItemByDestinationItem: [Int: Int]
        fileprivate(set) var isComplete = false

        fileprivate init(
            session: Session,
            plane: GridModePlaneContext?,
            sources: [MobilePlayerBrowserGridCarryoverSource],
            fallbackSourceItemByDestinationItem: [Int: Int]
        ) {
            self.session = session
            self.plane = plane
            self.sources = sources
            self.fallbackSourceItemByDestinationItem =
                fallbackSourceItemByDestinationItem
        }
    }

    private struct TransitionFrameState {
        let frame: GridTransitionFrame
        var snapshotDrainResult: MaterializationDrainResult?
    }

    typealias PromotionRepresentationKey = PlayerBrowserGridPromotionKey<ObjectIdentifier>
    typealias PendingDetailRepresentationKey = GridDetailKey

    typealias GridModeCellFrameCorrection =
        GridPlaneRenderer.GridModeCellFrameCorrection
    typealias GridModeCellFrameCorrectionGeometry =
        GridPlaneRenderer.GridModeCellFrameCorrectionGeometry
    typealias PhantomShapeOccupantKey =
        GridPlaneRenderer.PhantomShapeOccupantKey
    typealias PhantomShapeFrameCompensation =
        GridPlaneRenderer.PhantomShapeFrameCompensation
    typealias PhantomShapeView = GridPlaneRenderer.PhantomShapeView
    typealias PhantomShapePathRenderer =
        GridPlaneRenderer.PhantomShapePathRenderer

    private let materializer: GridMaterializer
    private var scheduler: GridMaterializationScheduler { materializer.scheduler }
    private var planeRenderer: GridPlaneRenderer { materializer.planeRenderer }
    private(set) var lifecycle: Lifecycle = .idle
    private var deferredTransitionFrameDrivingState: Bool?
    private var transitionFrameState: TransitionFrameState?

    private var collectionView: MobilePlayerCollectionBrowserCollectionView? {
        planeRenderer.collectionView
    }

    private var viewportView: UIView? {
        planeRenderer.viewportView
    }

    var destinationPlanBuildCount: Int {
        materializer.destinationPlanBuildCount
    }

    var sourceCoverageBuildCount: Int {
        materializer.sourceCoverageBuildCount
    }

    var phantomShapeStructureBuildCount: Int {
        planeRenderer.phantomShapeStructureBuildCount
    }

    var phantomShapeMaskBuildCount: Int {
        planeRenderer.phantomShapeMaskBuildCount
    }

#if DEBUG
    var phantomShapeMaskCommitAttemptCount: Int {
        planeRenderer.phantomShapeMaskCommitAttemptCount
    }

    var independentMaterializerDisplayLinkStartCount: Int {
        scheduler.independentDisplayLinkStartCount
    }

    var externalMaterializerFrameDrainCount: Int {
        scheduler.externalFrameDrainCount
    }
#endif

    var foregroundEligibilityReconciliationCount: Int {
        materializer.foregroundEligibilityReconciliationCount
    }

    init(
        collectionView: MobilePlayerCollectionBrowserCollectionView,
        viewportView: UIView,
        contentAccess: ContentAccess,
        imageAccess: ImageAccess = .live,
        clock: @escaping () -> CFTimeInterval = CACurrentMediaTime
    ) {
        self.materializer = GridMaterializer(
            collectionView: collectionView,
            viewportView: viewportView,
            contentAccess: contentAccess,
            imageAccess: imageAccess,
            clock: clock
        )
        super.init()
    }

    var isActive: Bool {
        if case .idle = lifecycle { return false }
        return true
    }

    var isTransitionFrameDriving: Bool {
        scheduler.isExternallyFrameDriven
    }

    var lifecycleName: LifecycleName {
        switch lifecycle {
        case .idle:
            return .idle
        case .active:
            return .active
        case .committing:
            return .committing
        }
    }

    var planeChangeNeedsVisualCover: Bool {
        guard let session = materializer.activeSession else { return false }
        return session.fade.needsCover
    }

    var pendingMaterializationWorkCount: Int { scheduler.queue.count }

    var pendingDetailMaterializationWorkCount: Int {
        scheduler.queue.count { $0.kind.workKind == .detail }
    }

    var pendingDetailMaterializationRepresentationIDs: Set<ObjectIdentifier> {
        detailRepresentationIDs(visibleOnly: false)
    }

    var pendingVisibleDetailMaterializationRepresentationIDs: Set<ObjectIdentifier> {
        detailRepresentationIDs(visibleOnly: true)
    }

    private func detailRepresentationIDs(visibleOnly: Bool) -> Set<ObjectIdentifier> {
        scheduler.queue.representationIDs { job in
            guard !visibleOnly || job.priority == .visibleRepresentation,
                  case let .detail(_, _, id, _) = job.kind else { return nil }
            return id
        }
    }

    var pendingDetailMaterializationRepresentationKeys: Set<PendingDetailRepresentationKey> {
        scheduler.queue.pendingDetailRepresentationKeys()
    }

    var pendingPromotionRepresentationKeys: Set<PromotionRepresentationKey> {
        scheduler.queue.promotionRepresentationKeys()
    }

    var pendingTransitionImageCompletionWorkCount: Int {
        scheduler.queue.count { $0.kind.workKind == .transitionImageCompletion }
    }

    var pendingVisibleTransitionImageCompletionWorkCount: Int {
        scheduler.queue.count { $0.priority == .visibleRepresentation && $0.kind.workKind == .transitionImageCompletion }
    }

    var transitionWorkQueueFilterPassCount: UInt { scheduler.queue.transitionWorkFilterPassCount }

    var anchorTokenIndex: Int? {
        currentSession?.gestureAnchor?.tokenIndex
            ?? currentSession?.plane?.anchorTokenIndex
    }

    var renderSnapshot: RenderSnapshot? {
        guard let session = currentSession else { return nil }
        return RenderSnapshot(
            gestureAnchor: session.gestureAnchor,
            visualAnchor: session.visualAnchor
        )
    }

    var managedCells: [MobilePlayerCollectionBrowserCell] {
        materializer.cells.managedCells(session: currentSession)
    }

    var phantomShapeMaskedFrames: [CGRect] {
        planeRenderer.phantomShapeMaskedFrames(session: currentSession)
    }

    var viewportRenderCells: [MobilePlayerCollectionBrowserCell] {
        materializer.cells.viewportRenderCells(session: currentSession)
    }

    var transitionThumbnailWindow:
        MobilePlayerCollectionBrowserImagePipeline.TransitionWindow? {
        guard let session = materializer.activeSession else { return nil }
        return materializer.transitionThumbnailWindow(session: session)
    }

    @discardableResult
    func reconcilePublishedImageSources() -> Bool {
        guard let session = materializer.activeSession else { return false }
        materializer.reconcilePublishedImageSources(session: session)
        return true
    }

    func viewportRenderCells(
        at tokenIndex: Int
    ) -> [MobilePlayerCollectionBrowserCell] {
        materializer.cells.viewportRenderCells(
            session: currentSession,
            at: tokenIndex
        )
    }

    private var currentCommit: CommitState? {
        guard !materializer.isClearingTransitionContent, case let .committing(commit) = lifecycle else { return nil }
        return commit
    }

    private var currentSession: Session? {
        materializer.activeSession ?? currentCommit?.session
    }

    @discardableResult
    func begin(
        gestureAnchor: GridModeGestureAnchor?,
        sourceLayout: MobilePlayerBrowserLayout,
        sourceImageDecodeVariant: DownloadableMediaImageDecodeVariant = .full,
        wasCollectionViewPrefetchingEnabled: Bool
    ) -> Bool {
        guard case .idle = lifecycle else { return false }
        let session = Session(
            gestureAnchor: gestureAnchor,
            sourceLayout: sourceLayout,
            sourceImageDecodeVariant: sourceImageDecodeVariant,
            wasCollectionViewPrefetchingEnabled:
                wasCollectionViewPrefetchingEnabled
        )
        lifecycle = .active(session)
        materializer.activate(session: session)
        return true
    }

    func updateGestureAnchor(_ gestureAnchor: GridModeGestureAnchor?) {
        currentSession?.gestureAnchor = gestureAnchor
    }

    func requestGestureMaterializationBurst() {
        scheduler.requestGestureMaterializationBurst()
    }

    func cancelGestureMaterializationBurst() {
        currentSession?.pendingGestureMaterializationBurst = false
    }

    func setTransitionFrameDriving(_ isActive: Bool) {
        guard transitionFrameState == nil else {
            deferredTransitionFrameDrivingState = isActive
            return
        }
        scheduler.setExternallyFrameDriven(isActive)
    }

    @discardableResult
    func beginTransitionFrame(_ frame: GridTransitionFrame) -> Bool {
        guard transitionFrameState == nil else { return false }
        transitionFrameState = TransitionFrameState(
            frame: frame,
            snapshotDrainResult: nil
        )
        return true
    }

    @discardableResult
    func prepareForSnapshot(
        using frame: GridTransitionFrame
    ) -> MaterializationDrainResult? {
        if var transitionFrameState {
            if let drainResult = transitionFrameState.snapshotDrainResult {
                return drainResult
            }
            let drainResult = flushSnapshotBarrier(
                transitionFrameState.frame
            )
            transitionFrameState.snapshotDrainResult = drainResult
            self.transitionFrameState = transitionFrameState
            return drainResult
        }
        return flushSnapshotBarrier(frame)
    }

    @discardableResult
    func finishTransitionFrame(
        _ frame: GridTransitionFrame
    ) -> MaterializationDrainResult? {
        defer {
            transitionFrameState = nil
            if let deferredTransitionFrameDrivingState {
                scheduler.setExternallyFrameDriven(
                    deferredTransitionFrameDrivingState,
                    commitsPendingPhantomMask: false
                )
                self.deferredTransitionFrameDrivingState = nil
            }
        }
        if let transitionFrameState {
            return transitionFrameState.snapshotDrainResult
                ?? flushTransitionFrame(transitionFrameState.frame)
        }
        return flushTransitionFrame(frame)
    }

    private func flushTransitionFrame(
        _ frame: GridTransitionFrame
    ) -> MaterializationDrainResult? {
        guard currentSession != nil else { return nil }
        return scheduler.drainTransitionFrame(frame)
    }

    private func flushSnapshotBarrier(
        _ frame: GridTransitionFrame
    ) -> MaterializationDrainResult? {
        guard let session = currentSession else { return nil }
        let result = scheduler.drainTransitionFrame(
            frame,
            commitsPendingPhantomMask: false
        )
        planeRenderer.commitPhantomShapeExclusionMask(session: session)
        return result
    }

    @discardableResult
    func installPlane(_ request: GridModePlaneRequest) -> Bool {
        guard let session = materializer.activeSession,
              let plane = planeRenderer.makePlaneContext(
                  request: request,
                  session: session
              ) else {
            return false
        }
        scheduler.cancel()
        materializer.clearTransitionContent(
            session: session,
            carryoverRetention: .pendingBase
        )
        session.plane = plane
        session.zoomRebase = nil
        let generation = session.generations.content
        materializer.extendSourceCoverageIfNeeded(
            session: session,
            layout: request.transitionLayout.fromLayout,
            targetPlaneID: request.id,
            installsStructuralCoverage: false
        )
        guard materializer.isCurrent(session, generation: generation) else { return false }
        materializer.classifyDetailedSourceRepresentations(
            session: session,
            plane: plane
        )
        materializer.refreshSourceCoverageAndMaterialization(
            session: session,
            plane: plane
        )
        return materializer.isCurrent(session, generation: generation)
    }

    @discardableResult
    func renderZoom(
        planeID: UUID?,
        scale: CGFloat,
        panDeltaY: CGFloat,
        sourceLayout: MobilePlayerBrowserLayout
    ) -> Bool {
        guard let session = materializer.activeSession,
              collectionView != nil, viewportView != nil else { return false }
        if let planeID {
            return renderSettle(
                id: planeID,
                scale: scale,
                settleProgress: 0,
                presentationProgress: 0,
                panDeltaY: panDeltaY
            )
        }
        guard PlayerBrowserGridRenderFrame.accepts(scale: scale, panDeltaY: panDeltaY) else { return false }
        let generation = session.generations.content
        session.lastPanDeltaY = panDeltaY
        guard planeRenderer.applyZoomTransform(
            session: session,
            scale: scale,
            panDeltaY: panDeltaY,
            sourceLayout: sourceLayout
        ) else { return false }
        materializer.extendSourceCoverageIfNeeded(
            session: session,
            layout: sourceLayout
        )
        guard materializer.isCurrent(session, generation: generation) else { return false }
        if let appliedScale = planeRenderer.appliedPlaneScale() {
            planeRenderer.applySourceSeamCompensations(
                session: session,
                naturalSpacing: sourceLayout.interItemSpacing,
                targetSpacing: sourceLayout.interItemSpacing,
                appliedScale: appliedScale
            )
            planeRenderer.refreshPhantomShapeStructure(session: session)
        }
        materializer.enqueueViewportPromotions(session: session)
        guard materializer.isCurrent(session, generation: generation) else { return false }
        materializer.applyContentFade(
            session: session,
            alpha: 0,
            animated: true
        )
        planeRenderer.refreshPhantomShapeExclusionMask(session: session)
        return true
    }

    @discardableResult
    func renderSettle(
        id: UUID,
        scale: CGFloat,
        settleProgress: CGFloat,
        presentationProgress: CGFloat? = nil,
        panDeltaY: CGFloat
    ) -> Bool {
        guard let session = materializer.activeSession,
              var plane = session.plane, plane.id == id,
              let collectionView, viewportView != nil,
              let frame = PlayerBrowserGridRenderFrame(
                planeID: id, scale: scale, panDeltaY: panDeltaY,
                settleProgress: settleProgress, presentationProgress: presentationProgress ?? settleProgress,
                displayScale: collectionView.traitCollection.displayScale,
                sourceGeometryRevision: session.sourceRepresentations.geometryRevision
              ) else { return false }
        session.lastPanDeltaY = panDeltaY
        session.lastRenderedScale = scale
        let generation = session.generations.content
        applyPlaneFrames(session: session, plane: &plane, frame: frame)
        guard materializer.isCurrent(session, generation: generation) else { return false }
        session.plane = plane
        return true
    }

    @discardableResult
    func renderInteractionFade(
        id: UUID,
        presentationProgress: CGFloat
    ) -> Bool {
        guard let session = materializer.activeSession,
              session.plane?.id == id,
              presentationProgress.isFinite else {
            return false
        }
        let generation = session.generations.content
        materializer.applyContentFade(
            session: session,
            alpha: PlayerBrowserGridCrossfade.incomingContentAlpha(settleProgress: presentationProgress),
            animated: false
        )
        return materializer.isCurrent(session, generation: generation)
    }

    func installZoomRebase(
        currentTransform: CGAffineTransform,
        scale: CGFloat,
        panDeltaY: CGFloat,
        anchor: CGPoint,
        sourceLayout: MobilePlayerBrowserLayout
    ) {
        guard let session = materializer.activeSession else {
            currentSession?.zoomRebase = nil
            return
        }
        planeRenderer.installZoomRebase(
            session: session,
            currentTransform: currentTransform,
            scale: scale,
            panDeltaY: panDeltaY,
            anchor: anchor,
            sourceLayout: sourceLayout
        )
    }

    func reanchorSettlingRendering(at screenPoint: CGPoint) {
        guard let session = materializer.activeSession else { return }
        planeRenderer.reanchorSettlingRendering(
            session: session,
            at: screenPoint
        )
    }

    func prepareCommit(
        id: UUID,
        mode: MobileCollectionBrowserGridMode,
        capturesFallbackSources: Bool = false
    ) -> CommitPreparation? {
        guard let session = materializer.activeSession,
              let plane = session.plane,
              plane.id == id,
              plane.toMode == mode else {
            return nil
        }
        if session.refresh.sourceCoverage {
            let generation = session.generations.content
            materializer.refreshDetailedSourceRepresentations(
                session: session,
                plane: plane
            )
            guard materializer.isCurrent(session, generation: generation) else { return nil }
        }
        guard let plan = session.itemPlan else { return nil }
        let sources = materializer.captureVisibleCarryoverSources(
            session: session,
            anchorTokenIndex: plane.anchorTokenIndex,
            capturesFallbackSources: capturesFallbackSources
        )
        let terminalContentOffsetY = plane.terminalOutgoingPlane(
            panDeltaY: session.lastPanDeltaY
        ).incomingContentOffsetY
        scheduler.cancel()
        let commit = CommitState(
            session: session,
            plane: plane,
            sources: sources,
            fallbackSourceItemByDestinationItem: plan.sourceByDestination
        )
        lifecycle = .committing(commit)
        materializer.deactivate(session: session)
        session.plane = nil
        session.gestureAnchor = nil
        materializer.tearDownPlaneRendering(session: session)
        return CommitPreparation(
            id: commit.id,
            planeRequest: plane.request,
            terminalContentOffsetY: terminalContentOffsetY,
            carryoverSourceCount: sources.count
        )
    }

    @discardableResult
    func completeCommit(_ preparation: CommitPreparation) -> Bool {
        guard let commit = currentCommit,
              commit.id == preparation.id,
              !commit.isComplete,
              commit.plane?.id == preparation.planeRequest.id else {
            return false
        }
        guard let plane = commit.plane else { return false }
        materializer.installCarryoverContent(
            session: commit.session,
            plane: plane,
            sources: commit.sources,
            fallbackSourceItemByDestinationItem:
                commit.fallbackSourceItemByDestinationItem
        )
        commit.isComplete = true
        return true
    }

    func prepareDirectCommit() -> DirectCommitPreparation? {
        guard let session = materializer.activeSession else { return nil }
        scheduler.cancel()
        let commit = CommitState(
            session: session,
            plane: nil,
            sources: [],
            fallbackSourceItemByDestinationItem: [:]
        )
        lifecycle = .committing(commit)
        materializer.deactivate(session: session)
        materializer.tearDownPlaneRendering(session: session)
        return DirectCommitPreparation(id: commit.id)
    }

    @discardableResult
    func completeDirectCommit(
        _ preparation: DirectCommitPreparation
    ) -> Bool {
        guard let commit = currentCommit,
              commit.id == preparation.id,
              !commit.isComplete,
              commit.plane == nil else {
            return false
        }
        commit.isComplete = true
        return true
    }

    func abortDirectCommit(_ preparation: DirectCommitPreparation? = nil) {
        guard let commit = currentCommit,
              commit.plane == nil,
              !commit.isComplete,
              preparation == nil || preparation?.id == commit.id else {
            return
        }
        lifecycle = .active(commit.session)
        materializer.activate(session: commit.session)
    }

    func abortCommit(_ preparation: CommitPreparation? = nil) {
        guard let commit = currentCommit,
              !commit.isComplete,
              preparation == nil || preparation?.id == commit.id else {
            return
        }
        scheduler.cancel()
        materializer.tearDownPlaneRendering(session: commit.session)
        lifecycle = .active(commit.session)
        materializer.activate(session: commit.session)
    }

    @discardableResult
    func discardPlane(id: UUID, sourceLayout: MobilePlayerBrowserLayout) -> Bool {
        guard let session = materializer.activeSession else { return false }
        guard let plane = session.plane else { return true }
        guard plane.id == id, let collectionView else { return false }
        if let anchor = session.visualAnchor
            ?? session.gestureAnchor?.viewportPoint {
            installZoomRebase(
                currentTransform: collectionView.transform,
                scale: session.lastRenderedScale,
                panDeltaY: session.lastPanDeltaY,
                anchor: anchor,
                sourceLayout: sourceLayout
            )
        }
        scheduler.cancel()
        session.sourceLayout = sourceLayout
        session.plane = nil
        materializer.clearTransitionContent(
            session: session,
            carryoverRetention: .pendingBase,
            installsDeferredBaseImages: true
        )
        return true
    }

    func reset() -> CGFloat? {
        guard let session = currentSession else { return nil }
        let anchoredContentOffsetY = session.gestureAnchor.map {
            $0.baseContentOffsetY - session.lastPanDeltaY
        }
        scheduler.cancel()
        materializer.tearDownPlaneRendering(
            session: session,
            carryoverRetention: .pendingBase
        )
        return anchoredContentOffsetY
    }

    func finish(preservingCarryover: Bool) -> FinishState? {
        guard let session = currentSession else { return nil }
        let clearsTransitionPlaceholderTones = session.gestureAnchor != nil
            || materializer.hasTransitionPlaceholderTones
        let pannedContentOffsetY = session.gestureAnchor.map {
            $0.baseContentOffsetY - session.lastPanDeltaY
        }
        session.gestureAnchor = nil
        session.lastPanDeltaY = 0
        scheduler.cancel()
        materializer.tearDownPlaneRendering(
            session: session,
            carryoverRetention: preservingCarryover ? .all : .none
        )
        materializer.releaseReusablePhantomCells(session: session)
        materializer.clearTransitionPlaceholderTones()
        lifecycle = .idle
        materializer.deactivate(session: session)
        return FinishState(
            wasCollectionViewPrefetchingEnabled:
                session.wasCollectionViewPrefetchingEnabled,
            pannedContentOffsetY: pannedContentOffsetY,
            clearsTransitionPlaceholderTones:
                clearsTransitionPlaceholderTones
        )
    }

    private func applyPlaneFrames(
        session: Session, plane: inout GridModePlaneContext, frame: PlayerBrowserGridRenderFrame
    ) {
        let generation = session.generations.content
        let requiresVisualUpdate = frame.requiresUpdate(after: session.lastPlaneFrameRevision, refresh: session.refresh)
        let contentFadeWillSweepWithoutAnimation = session.fade.stage(frame)
        session.lastSettleProgress = frame.settleProgress
        guard planeRenderer.applyPlaneTransform(
            session: session, plane: &plane, scale: session.lastRenderedScale, settleProgress: frame.settleProgress
        ), requiresVisualUpdate else { return }
        materializer.extendDestinationCoverageIfNeeded(
            session: session,
            plane: plane
        )
        materializer.extendSourceCoverageIfNeeded(
            session: session,
            layout: plane.transitionLayout.fromLayout,
            targetPlaneID: plane.id,
            installsStructuralCoverage: false
        )
        guard materializer.isCurrent(session, generation: generation) else { return }
        let appliedScale = planeRenderer.appliedPlaneScale()
        planeRenderer.reconcileCellFrameCorrectionClassifications(
            session: session,
            plane: plane,
            defersStableTransform: appliedScale != nil,
            defersPresentationUpdate: contentFadeWillSweepWithoutAnimation
        )
        if let appliedScale {
            planeRenderer.applyCellFrameCorrections(
                session: session,
                plane: plane,
                appliedScale: appliedScale
            )
            planeRenderer.applySeamCompensations(
                session: session,
                plane: plane,
                appliedScale: appliedScale
            )
        }
        session.sourceRepresentations.clearDeferredClassificationPaint()
        materializer.enqueueViewportPromotions(session: session)
        guard materializer.isCurrent(session, generation: generation) else { return }
        materializer.reconcileForegroundDestinationEligibility(
            session: session,
            plane: plane
        )
        guard materializer.isCurrent(session, generation: generation) else { return }
        materializer.applyContentFade(session: session, alpha: frame.targetAlpha, animated: frame.animated)
        guard materializer.isCurrent(session, generation: generation) else { return }
        if let policy = frame.rearm {
            materializer.rearmFallbacks(session: session, policy: policy)
            guard materializer.isCurrent(session, generation: generation) else { return }
        }
        planeRenderer.refreshPhantomShapeExclusionMask(session: session)
        session.lastPlaneFrameRevision = frame.revision
    }

    func didConfigureCell(
        _ cell: MobilePlayerCollectionBrowserCell,
        at indexPath: IndexPath
    ) {
        materializer.didConfigureCell(cell, at: indexPath)
    }

    func willDisplayCell(
        _ cell: UICollectionViewCell,
        at indexPath: IndexPath
    ) {
        materializer.willDisplayCell(cell, at: indexPath)
    }

    func didEndDisplayingCell(
        _ cell: UICollectionViewCell,
        at indexPath: IndexPath
    ) {
        materializer.didEndDisplayingCell(cell, at: indexPath)
    }

    @discardableResult
    func drainMaterializationWork(
        budgetOverride: (jobs: Int, time: CFTimeInterval)? = nil,
        frameDuration: CFTimeInterval? = nil
    ) -> MaterializationDrainResult {
        scheduler.drain(
            budgetOverride: budgetOverride,
            frameDuration: frameDuration
        )
    }

}
