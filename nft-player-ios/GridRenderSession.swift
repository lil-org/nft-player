// ∅ 2026 lil org

import UIKit
import PlayerMedia
import PlayerMediaCache
import PlayerCatalog
import PlayerPlayback

struct GridRenderTransitionImageRequest: Equatable {
    let sourceItem: Int
    let destinationItem: Int
    let planeID: UUID
    let contentGeneration: UInt
    let contentIdentity: MobilePlayerBrowserContentIdentity
    let requiredImageQuality: CollectionBrowseImageQuality
    let requiredImageDecodeVariant: DownloadableMediaImageDecodeVariant
    let descriptor: PlayerMediaDescriptor
}

struct GridRenderTransitionImageLoad {
    let id: UUID
    let request: GridRenderTransitionImageRequest
    let cancellation: () -> Void
}

typealias GridRenderTransitionImageSourcesWaiter = PlayerBrowserGridImageSourcesWaiter
typealias GridRenderCellFrameCorrection = PlayerBrowserGridCellFrameCorrection

typealias GridRenderFrameRevision = PlayerBrowserGridRenderFrame.Revision

typealias GridSourceRepresentationStore = PlayerBrowserGridRepresentationStore<
    MobilePlayerCollectionBrowserCell, GridRenderTransitionImageLoad
>

@MainActor
extension GridSourceRepresentationStore {
    func register(_ cell: MobilePlayerCollectionBrowserCell, itemIndex: Int) {
        if insert(cell, itemIndex: itemIndex) { cell.trackGridGeometry(in: self) }
    }

    @discardableResult
    func remove(_ id: ObjectIdentifier) -> Record? {
        guard let record = removeRecord(for: id) else { return nil }
        record.cell.stopTrackingGridGeometry(in: self)
        return record
    }

    func installImageLoad(_ load: GridRenderTransitionImageLoad, for id: ObjectIdentifier) {
        installImageLoad(load, sourceItem: load.request.sourceItem, for: id)
    }

    func reset() {
        for record in records.values { record.cell.stopTrackingGridGeometry(in: self) }
        removeAll()
    }
}

@MainActor
final class GridRenderSession {
    let id = UUID()
    let wasCollectionViewPrefetchingEnabled: Bool
    var sourceLayout: MobilePlayerBrowserLayout
    let sourceImageDecodeVariant: DownloadableMediaImageDecodeVariant
    var gestureAnchor: GridModeGestureAnchor?
    var visualAnchor: CGPoint?
    var plane: GridModePlaneContext?
    var zoomRebase: GridModeRebase?
    var lastPanDeltaY: CGFloat = 0
    var lastRenderedScale: CGFloat = 1
    var lastSettleProgress: CGFloat = 0
    var lastPlaneFrameRevision: GridRenderFrameRevision?
    var pendingGestureMaterializationBurst = false
    var fade = PlayerBrowserGridContentFade()
    var itemPlan: PlayerBrowserGridDestinationPlan?
    var selectedSourceItems: Set<Int> { itemPlan?.selection.selected ?? [] }
    var viewportSelectedSourceItems: Set<Int> { itemPlan?.selection.viewport ?? [] }
    var destinationBySource: [Int: Int] { itemPlan?.destinationBySource ?? [:] }

    let sourceRepresentations = GridSourceRepresentationStore()
    var sourceCoverage =
        PlayerBrowserGridSourceCoveragePlan<ObjectIdentifier>.empty
    var sourceOverscanCells = [Int: MobilePlayerCollectionBrowserCell]()
    var phantomCells = [Int: MobilePlayerCollectionBrowserCell]()
    var reusablePhantomCells = [MobilePlayerCollectionBrowserCell]()
    var viewportPromotionCoverage = PlayerBrowserGridPhantomCoverage()
    var viewportDetailCoverage = PlayerBrowserGridPhantomCoverage()
    var foregroundCurrentViewportCoverage = PlayerBrowserGridPhantomCoverage()
    var foregroundTerminalViewportCoverage = PlayerBrowserGridPhantomCoverage()
    var phantomShapeView: UIView?
    var defersPhantomShapeMaskCommits = false
    var phantomShapeMaskIsDirty = false
    var phantomCoverage = PlayerBrowserGridPlaneCoverage(.destination)
    var sourceOverscanCoverage = PlayerBrowserGridPlaneCoverage(.source)
    var generations = PlayerBrowserGridPlanGenerations()

    var hasCellFrameCorrectionTransforms = false
    var hasSourceSeamCompensationTransforms = false
    var hasPhantomSeamCompensationTransforms = false
    var currentPhantomPlan: PlayerBrowserGridPhantomPlan?
    var refresh = PlayerBrowserGridScheduler.Refresh()

    func transitionContentAlpha(for id: ObjectIdentifier, alpha: CGFloat) -> CGFloat {
        sourceRepresentations.marginCoverageRepresentationIDs.contains(id) ? 0 : alpha
    }

    func resetViewportCoverage() {
        viewportPromotionCoverage.reset()
        viewportDetailCoverage.reset()
    }

    func unregisterSourceRepresentation(
        _ representationID: ObjectIdentifier
    ) {
        precondition(sourceRepresentations.transitionImageLoads[
            representationID
        ] == nil)
        sourceRepresentations.remove(representationID)
        if sourceRepresentations.cellFrameCorrections.isEmpty {
            hasCellFrameCorrectionTransforms = false
        }
    }

    func registerSourceRepresentation(
        _ cell: MobilePlayerCollectionBrowserCell,
        itemIndex: Int
    ) {
        sourceRepresentations.register(cell, itemIndex: itemIndex)
    }

    func addCellFrameCorrection(
        _ correction: GridRenderCellFrameCorrection,
        for cell: UICollectionViewCell
    ) {
        let representationID = ObjectIdentifier(cell)
        sourceRepresentations.setGeometry(.corrected(correction), for: representationID)
    }

    func holdSourceRepresentationForMargin(
        _ representationID: ObjectIdentifier
    ) {
        sourceRepresentations.setGeometry(.marginHeld, for: representationID)
        if sourceRepresentations.cellFrameCorrections.isEmpty {
            hasCellFrameCorrectionTransforms = false
        }
    }

    func dropCellFrameCorrections(
        for representationIDs: Set<ObjectIdentifier>
    ) {
        sourceRepresentations.dropGeometry(for: representationIDs)
        if sourceRepresentations.cellFrameCorrections.isEmpty {
            hasCellFrameCorrectionTransforms = false
        }
    }

    func releaseUnpreparedMarginCoverage(
        for representationID: ObjectIdentifier
    ) {
        sourceRepresentations.setGeometry(.none, for: representationID)
        if sourceRepresentations.cellFrameCorrections.isEmpty {
            hasCellFrameCorrectionTransforms = false
        }
    }

    func clearForegroundEligibility() {
        sourceRepresentations.clearForegroundEligibility()
    }

    func resetForegroundEligibilityCoverage() {
        foregroundCurrentViewportCoverage.reset()
        foregroundTerminalViewportCoverage.reset()
    }

    func resetTransitionState() {
        itemPlan = nil
        sourceCoverage = .empty
        sourceRepresentations.reset()
        fade.reset()
        lastPlaneFrameRevision = nil
        lastSettleProgress = 0
        hasCellFrameCorrectionTransforms = false
        hasSourceSeamCompensationTransforms = false
        hasPhantomSeamCompensationTransforms = false
        phantomShapeView = nil
        currentPhantomPlan = nil
        refresh = .init()
        phantomCoverage.reset()
        sourceOverscanCoverage.reset()
        resetViewportCoverage()
        resetForegroundEligibilityCoverage()
    }

    init(
        gestureAnchor: GridModeGestureAnchor?,
        sourceLayout: MobilePlayerBrowserLayout,
        sourceImageDecodeVariant: DownloadableMediaImageDecodeVariant,
        wasCollectionViewPrefetchingEnabled: Bool
    ) {
        self.gestureAnchor = gestureAnchor
        self.sourceLayout = sourceLayout
        self.sourceImageDecodeVariant = sourceImageDecodeVariant.normalized
        self.wasCollectionViewPrefetchingEnabled =
            wasCollectionViewPrefetchingEnabled
    }
}
