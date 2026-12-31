// ∅ 2026 lil org

import UIKit
import PlayerMediaCache
import PlayerCatalog
import PlayerPlayback

@MainActor
final class GridMaterializer: GridMaterializationWork {
    enum CarryoverRetention {
        case none
        case pendingBase
        case all
    }

    enum CellConfiguration: Equatable {
        case collectionSource(
            allowsLocalLargeImageUpgrade: Bool,
            imageDecodeVariant: DownloadableMediaImageDecodeVariant
        )
        case sourceOverscan(
            imageDecodeVariant: DownloadableMediaImageDecodeVariant
        )
        case destinationPhantom(
            requiredImageQuality: CollectionBrowseImageQuality,
            imageDecodeVariant: DownloadableMediaImageDecodeVariant
        )

        var requiredImageQuality: CollectionBrowseImageQuality? {
            switch self {
            case .collectionSource, .sourceOverscan:
                nil
            case let .destinationPhantom(requiredImageQuality, _):
                requiredImageQuality
            }
        }

        var imageDecodeVariant: DownloadableMediaImageDecodeVariant {
            switch self {
            case let .collectionSource(_, imageDecodeVariant):
                imageDecodeVariant
            case let .sourceOverscan(imageDecodeVariant):
                imageDecodeVariant
            case let .destinationPhantom(_, imageDecodeVariant):
                imageDecodeVariant
            }
        }

        var imageLoadPolicy: MobilePlayerCollectionBrowserCell.ImageLoadPolicy {
            .cachedOnly
        }

        var allowsLocalLargeImageUpgrade: Bool {
            switch self {
            case let .collectionSource(allowsLocalLargeImageUpgrade, _):
                allowsLocalLargeImageUpgrade
            case .sourceOverscan, .destinationPhantom:
                false
            }
        }
    }

    struct ContentAccess {
        let configureCell: (
            MobilePlayerCollectionBrowserCell,
            IndexPath,
            CellConfiguration
        ) -> Void
        let contentIdentity: (Int) -> MobilePlayerBrowserContentIdentity?
        let imageSources: (Int) -> CollectionBrowseImageSources?
    }

    typealias ImageAccess = GridTransitionImages.ImageAccess
    private typealias MaterializationPriority = GridMaterializationQueue.Priority

    private typealias Source = GridSourceRepresentationStore.Record

    private enum DetailedSourceMaterializationCandidates {
        case unpreparedSourceCells([Source])
        case eligibleRepresentationIDs(Set<ObjectIdentifier>)
    }

    typealias Session = GridRenderSession
    private var collectionView: MobilePlayerCollectionBrowserCollectionView? { planeRenderer.collectionView }
    private var viewportView: UIView? { planeRenderer.viewportView }
    let cells: GridTransitionCells
    let planeRenderer: GridPlaneRenderer
    private let images: GridTransitionImages
    private var contentAccess: ContentAccess { images.contentAccess }
    let scheduler: GridMaterializationScheduler
    private var session: Session?
    private(set) var isClearingTransitionContent = false
    var activeSession: Session? { isClearingTransitionContent ? nil : session }
    private(set) var hasTransitionPlaceholderTones = false
    private(set) var destinationPlanBuildCount = 0
    private(set) var sourceCoverageBuildCount = 0
    private(set) var foregroundEligibilityReconciliationCount = 0

    init(
        collectionView: MobilePlayerCollectionBrowserCollectionView,
        viewportView: UIView,
        contentAccess: ContentAccess,
        imageAccess: ImageAccess,
        clock: @escaping () -> CFTimeInterval
    ) {
        self.planeRenderer = GridPlaneRenderer(
            collectionView: collectionView,
            viewportView: viewportView
        )
        images = GridTransitionImages(contentAccess: contentAccess, imageAccess: imageAccess)
        self.scheduler = GridMaterializationScheduler(clock: clock)
        cells = GridTransitionCells(planeRenderer: planeRenderer, scheduler: scheduler, contentAccess: contentAccess)
        scheduler.work = self
    }

    isolated deinit {
        session?.sourceRepresentations.transitionImageLoads.values.forEach {
            $0.cancellation()
        }
        session?.sourceOverscanCells.values.forEach {
            $0.cancelImageLoad()
        }
        session?.phantomCells.values.forEach {
            $0.cancelImageLoad()
        }
    }

    func activate(session: Session) {
        self.session = session
        cells.registerVisibleCells(in: session)
        session.defersPhantomShapeMaskCommits = scheduler.isExternallyFrameDriven
        if scheduler.isExternallyFrameDriven {
            session.phantomShapeMaskIsDirty = true
        }
    }

    func deactivate(session: Session) {
        guard self.session === session else { return }
        self.session = nil
    }

    func isCurrent(_ session: Session, generation: UInt) -> Bool {
        activeSession === session && session.generations.content == generation
    }

    func clearTransitionPlaceholderTones() {
        hasTransitionPlaceholderTones = false
    }

    func releaseReusablePhantomCells(session: Session) {
        session.reusablePhantomCells.removeAll(keepingCapacity: false)
    }

    func reconcilePublishedImageSources(session: Session) {
        guard activeSession?.id == session.id else { return }

        let sourceColumnCount = session.sourceLayout.columnCount
        let sourceMode = MobileCollectionBrowserGridMode(
            rawValue: sourceColumnCount
        ) ?? (sourceColumnCount.isMultiple(of: 2)
            ? MobileCollectionBrowserGridMode(
                rawValue: sourceColumnCount / 2
            )
            : nil)
        for (_, representation) in session.sourceRepresentations.records {
            let itemIndex = representation.itemIndex
            guard representation.cell.superview != nil,
                  representation.cell.represents(tokenIndex: itemIndex),
                  !representation.cell.hasImageSources(tokenIndex: itemIndex),
                  contentAccess.imageSources(itemIndex) != nil else {
                continue
            }
            let configuration: CellConfiguration
            if session.sourceOverscanCells[itemIndex]
                === representation.cell {
                configuration = .sourceOverscan(
                    imageDecodeVariant: session.sourceImageDecodeVariant
                )
            } else {
                configuration = .collectionSource(
                    allowsLocalLargeImageUpgrade:
                        sourceMode?.allowsLocalLargeImageUpgrade ?? false,
                    imageDecodeVariant: session.sourceImageDecodeVariant
                )
            }
            contentAccess.configureCell(
                representation.cell,
                IndexPath(item: itemIndex, section: 0),
                configuration
            )
            guard representation.cell.hasImageSources(
                tokenIndex: itemIndex
            ) else { continue }
            enqueueSourcePromotion(
                session: session, cell: representation.cell, tokenIndex: itemIndex, includingBuffer: true
            )
        }

        var reconfiguredPhantomCells = [
            Int: MobilePlayerCollectionBrowserCell
        ]()
        if let plane = session.plane {
            for (itemIndex, cell) in session.phantomCells {
                guard cell.superview != nil,
                      cell.represents(tokenIndex: itemIndex),
                      !cell.hasImageSources(tokenIndex: itemIndex),
                      contentAccess.imageSources(itemIndex) != nil else {
                    continue
                }
                contentAccess.configureCell(
                    cell,
                    IndexPath(item: itemIndex, section: 0),
                    .destinationPhantom(
                        requiredImageQuality: plane.toMode.requiredImageQuality,
                        imageDecodeVariant: plane.imageDecodeVariant
                    )
                )
                guard cell.hasImageSources(tokenIndex: itemIndex) else {
                    continue
                }
                reconfiguredPhantomCells[itemIndex] = cell
            }
        }

        guard let plane = session.plane else { return }
        var resolvedDetailRepresentationIDs = Set<ObjectIdentifier>()
        let waiters = session.sourceRepresentations.transitionImageSourcesWaiters
        for (representationID, waiter) in waiters {
            guard let representation = session.sourceRepresentations.records[
                representationID
            ], representation.itemIndex == waiter.sourceItem,
                  representation.detailedSourceItem == waiter.sourceItem,
                  !representation.isPrepared, representation.imageWork.load == nil,
                  !representation.isFallbackLocked, representation.foregroundEligibility != .none,
                  representation.cell.superview != nil,
                  representation.cell.represents(
                    tokenIndex: waiter.sourceItem
                  ), session.destinationBySource[waiter.sourceItem] == waiter.destinationItem else {
                session.sourceRepresentations.clearImageSourcesWaiter(for: representationID)
                continue
            }
            guard contentAccess.imageSources(waiter.destinationItem) != nil
            else {
                continue
            }
            session.sourceRepresentations.clearImageSourcesWaiter(for: representationID)
            resolvedDetailRepresentationIDs.insert(representationID)
        }
        enqueueDetailedSourceMaterialization(
            session: session,
            plane: plane,
            candidates: .eligibleRepresentationIDs(
                resolvedDetailRepresentationIDs
            )
        )
        if !reconfiguredPhantomCells.isEmpty {
            reconcilePhantomImageLoadEligibility(
                session: session,
                context: foregroundContext(
                    session: session,
                    plane: plane
                ),
                cells: reconfiguredPhantomCells
            )
        }
    }

    func transitionThumbnailWindow(session: Session)
        -> MobilePlayerCollectionBrowserImagePipeline.TransitionWindow? {
        guard let collectionView, let viewportView else { return nil }
        let viewport = collectionView.convert(
            viewportView.bounds,
            from: viewportView
        )
        let source = session.plane?.transitionLayout.fromLayout ?? session.sourceLayout
        let visible = planeRenderer.visualGeometry(for: source).visibleItems(in: viewport)
        var first = visible?.bounds.lowerBound ?? Int.max
        var last = visible?.bounds.upperBound ?? -1
        func include(_ range: Range<Int>) {
            guard !range.isEmpty else { return }
            first = min(first, range.lowerBound)
            last = max(last, range.upperBound - 1)
        }
        let layout = session.plane?.transitionLayout.toLayout
            ?? session.sourceLayout
        if let plane = session.plane, let destinationViewport = destinationViewport(session: session, plane: plane) {
            include(layout.candidateItemIndices(intersecting: destinationViewport))
            if let plan = session.itemPlan { include(plan.selectedDestinationRange) }
        }
        guard first <= last else { return nil }
        let sourceMode = MobileCollectionBrowserGridMode(
            rawValue: layout.columnCount
        ) ?? MobileCollectionBrowserGridMode(rawValue: layout.columnCount / 2)
        return .init(
            tokenIndex: min(
                max(session.gestureAnchor?.tokenIndex ?? first, first),
                last
            ),
            tokenRange: first...last,
            layout: layout,
            quality: (session.plane?.toMode ?? sourceMode ?? .threeColumns)
                .requiredImageQuality,
            decodeVariant: session.plane?.imageDecodeVariant
                ?? session.sourceImageDecodeVariant
        )
    }

    func refreshPhantomShapeExclusionMask(session: Session) {
        planeRenderer.refreshPhantomShapeExclusionMask(session: session)
    }

    func commitPhantomShapeExclusionMask(session: Session) {
        planeRenderer.commitPhantomShapeExclusionMask(session: session)
    }

    private var revealMarginY: CGFloat {
        (viewportView?.bounds.height ?? 0) / 2
    }

    func classifyDetailedSourceRepresentations(
        session: Session,
        plane: GridModePlaneContext
    ) {
        let sourceCells = cells.viewportSourceCells(session: session)
        let selection = PlayerBrowserGridDetailSelection(
            visible: sourceCells.map { $0.itemIndex }, anchor: plane.anchorTokenIndex
        )
        session.itemPlan = PlayerBrowserGridDestinationPlan(
            source: planeRenderer.visualGeometry(for: plane.transitionLayout.fromLayout),
            destination: planeRenderer.visualGeometry(for: plane.transitionLayout.toLayout),
            latticeMap: plane.latticeMap,
            selection: selection
        )
        guard !session.sourceRepresentations.preparedRepresentationIDs.isEmpty else { return }
        let selectedIDs = Set(sourceCells.lazy.filter {
            selection.selected.contains($0.itemIndex)
        }.map { ObjectIdentifier($0.cell) })
        session.sourceRepresentations.retainPreparedRepresentations(where: selectedIDs.contains)
    }

    @discardableResult
    private func reconcileDetailedSourceRepresentationsIfNeeded(
        session: Session,
        plane: GridModePlaneContext
    ) -> Bool {
        guard let collectionView, let viewportView, let previous = session.itemPlan else { return false }
        let viewportRect = collectionView.convert(
            viewportView.bounds,
            from: viewportView
        )
        let replacementRect = session.viewportDetailCoverage.replacementRect(
            requiredRect: viewportRect,
            buffer: PlayerBrowserGridPlaneCoverage.priorityBuffer(for: viewportRect)
        )
        let detailCells = replacementRect.map { cells.sourceCells(session: session, intersecting: $0) }
        let viewportCells = cells.registeredSourceCells(session: session, intersecting: viewportRect)
        let store = session.sourceRepresentations
        let corrected: [Int] = previous.usesLatticeShift ? store.cellFrameCorrections.keys.compactMap { id in
            store.detailedSourceCellItems[id] ?? store.records[id]?.itemIndex
        } : []
        let selection = PlayerBrowserGridDetailSelection(
            corrected: corrected,
            visible: viewportCells.map { $0.itemIndex },
            margin: detailCells?.map { $0.itemIndex },
            previous: previous.selection.selected,
            anchor: plane.anchorTokenIndex
        )
        guard let update = previous.update(for: selection) else { return false }
        session.itemPlan = update.plan
        clearDetailedSourceItems(session: session, itemIndices: update.invalidatedSourceItems)
        return true
    }

    func refreshDetailedSourceRepresentations(
        session: Session,
        plane: GridModePlaneContext
    ) {
        let generation = session.generations.content
        session.refresh.sourceCoverage = false
        reconcileDetailedSourceRepresentationsIfNeeded(session: session, plane: plane)
        guard isCurrent(session, generation: generation) else { return }
        refreshSourceCoverageAndMaterialization(
            session: session,
            plane: plane
        )
    }

    func refreshSourceCoverageAndMaterialization(
        session: Session,
        plane: GridModePlaneContext
    ) {
        let generation = session.generations.content
        sourceCoverageBuildCount += 1
        session.resetForegroundEligibilityCoverage()
        let sourceRect = sourceRepresentationRect()
        var sourceCellEntries = cells.sourceCells(
            session: session,
            intersecting: sourceRect
        )
        for entry in sourceCellEntries where session.selectedSourceItems.contains(entry.itemIndex) && !entry.isPrepared {
            _ = classifyUnpreparedSourceRepresentation(
                session: session,
                cell: entry.cell,
                sourceItem: entry.itemIndex,
                plane: plane
            )
        }
        let tracked = session.sourceRepresentations.frameTrackedRepresentationIDs
        if !tracked.isEmpty {
            let existing = Set(sourceCellEntries.lazy.map { ObjectIdentifier($0.cell) })
            for id in tracked where !existing.contains(id) {
                guard let representation = session.sourceRepresentations.records[id],
                      representation.cell.superview != nil,
                      representation.cell.represents(tokenIndex: representation.itemIndex) else { continue }
                sourceCellEntries.append(representation)
            }
        }
        let plan = PlayerBrowserGridSourceCoveragePlan(
            representations: sourceCellEntries.lazy.map {
                PlayerBrowserGridSourceRepresentation(id: ObjectIdentifier($0.cell), sourceItem: $0.itemIndex)
            },
            destinationBySource: session.destinationBySource,
            preparedRepresentationIDs: session.sourceRepresentations.preparedRepresentationIDs,
            lockedFallbackIDs: session.sourceRepresentations.lockedFallbackRepresentationIDs
        )
        let update = plan.update(
            replacing: session.sourceCoverage,
            locked: session.sourceRepresentations.lockedFallbackRepresentationIDs,
            installedPhantoms: session.phantomCells.keys,
            fading: session.fade.alpha > 0,
            draining: scheduler.isDraining,
            hasDestinationPlan: session.currentPhantomPlan != nil
        )
        if !update.lock.isEmpty {
            session.sourceRepresentations.lockFallbacks(update.lock)
            scheduler.invalidate(.representations(update.lock), in: session)
            guard isCurrent(session, generation: generation) else { return }
            installDeferredBaseImages(session: session, for: update.lock)
        }
        session.sourceCoverage = plan
        cells.recyclePhantomCells(session: session, removing: update.recycle)
        if update.replan == .beforePaint {
            refreshDestinationPlan(session: session, plane: plane)
        }
        for entry in sourceCellEntries {
            planeRenderer.applySourceContentFade(
                session: session,
                representationID: ObjectIdentifier(entry.cell),
                cell: entry.cell,
                alpha: session.fade.alpha
            )
        }
        refreshPhantomShapeExclusionMask(session: session)
        switch update.replan {
        case .beforePaint: break
        case .afterPaint: refreshDestinationPlan(session: session, plane: plane)
        case .deferred:
            session.refresh.destinationPlan = true
            scheduler.startIfNeeded()
        }
        enqueueDetailedSourceMaterialization(
            session: session, plane: plane, candidates: .unpreparedSourceCells(sourceCellEntries)
        )
        reconcileForegroundDestinationEligibility(session: session, plane: plane)
    }

    private func sourceRepresentationRect() -> CGRect {
        guard let collectionView, let viewportView else { return .null }
        return collectionView.convert(viewportView.bounds, from: viewportView)
            .insetBy(dx: 0, dy: -revealMarginY)
    }

    private func enqueueDetailedSourceMaterialization(
        session: Session, plane: GridModePlaneContext, candidates: DetailedSourceMaterializationCandidates
    ) {
        guard let collectionView, let viewportView else { return }
        let store = session.sourceRepresentations
        let selected = session.selectedSourceItems
        var entries: [Source]
        let viewport: CGRect?
        switch candidates {
        case let .unpreparedSourceCells(cells):
            viewport = collectionView.convert(viewportView.bounds, from: viewportView)
            entries = cells.filter {
                selected.contains($0.itemIndex) && !$0.isPrepared && !$0.isFallbackLocked && $0.detailedSourceItem != $0.itemIndex
            }
        case let .eligibleRepresentationIDs(ids):
            guard !ids.isEmpty else { return }
            viewport = nil
            entries = ids.compactMap { id in
                guard let record = store.records[id], !record.isFallbackLocked,
                      selected.contains(record.itemIndex) else { return nil }
                return record
            }
        }
        let anchor = plane.anchorTokenIndex
        entries.sort {
            let lhs = $0.itemIndex
            let rhs = $1.itemIndex
            return (abs(lhs - anchor), lhs, $0.order.registration) < (abs(rhs - anchor), rhs, $1.order.registration)
        }
        for entry in entries {
            let id = ObjectIdentifier(entry.cell)
            let visible = viewport.map { cells.isVisible(entry.cell, in: $0) }
                ?? store.currentViewportRepresentationIDs.contains(id)
            enqueueMaterialization(
                session: session, priority: visible ? .visibleRepresentation : .deferred,
                kind: .detail(
                    planeID: plane.id, contentGeneration: session.generations.content,
                    representationID: id, sourceItem: entry.itemIndex
                )
            )
        }
    }

    private func clearDetailedSourceItems(
        session: Session,
        itemIndices: Set<Int>
    ) {
        guard !itemIndices.isEmpty else { return }
        let cells = itemIndices.flatMap {
            self.cells.sourceCells(session: session, at: $0)
        }
        let cellIDs = Set(cells.map(ObjectIdentifier.init))
        session.sourceRepresentations.clearDetailPreparation(
            for: cellIDs,
            sourceItems: itemIndices,
            lockingFallback: session.fade.alpha > 0
        )
        let generation = session.generations.content
        scheduler.invalidate(.sourceItems(itemIndices), in: session)
        guard isCurrent(session, generation: generation) else { return }
        planeRenderer.removeCellFrameCorrections(session: session, for: cells)
        for cell in cells {
            cell.finishTransitionContent(
                preservingCarryover: cell.hasCarryoverContent
            )
            planeRenderer.applySourceContentFade(
                session: session,
                representationID: ObjectIdentifier(cell),
                cell: cell,
                alpha: session.fade.alpha
            )
        }
    }

    private func destinationViewport(session: Session, plane: GridModePlaneContext) -> CGRect? {
        guard let viewportView else { return nil }
        let terminal = plane.terminalOutgoingPlane(panDeltaY: session.lastPanDeltaY)
        return CGRect(origin: CGPoint(x: 0, y: terminal.incomingContentOffsetY), size: viewportView.bounds.size)
    }

    private func foregroundContext(
        session: Session, plane: GridModePlaneContext, refreshing: Bool = false
    ) -> PlayerBrowserGridForeground? {
        guard let collectionView, let viewportView,
              let terminal = destinationViewport(session: session, plane: plane) else { return nil }
        return PlayerBrowserGridForeground(
            viewport: collectionView.convert(viewportView.bounds, from: viewportView),
            terminalViewport: terminal,
            destination: planeRenderer.visualGeometry(for: plane.transitionLayout.toLayout),
            current: &session.foregroundCurrentViewportCoverage,
            terminal: &session.foregroundTerminalViewportCoverage,
            refreshing: refreshing
        )
    }

    private func foregroundDestinationEligibility(
        destinationItem: Int,
        cell: MobilePlayerCollectionBrowserCell,
        context: PlayerBrowserGridForeground?
    ) -> PlayerBrowserGridForeground.Eligibility? {
        guard let context else { return nil }
        let frame = cell.superview == nil ? nil : collectionView.map { cell.convert(cell.bounds, to: $0) }
        return context.eligibility(for: destinationItem, cellFrame: frame)
    }

    func reconcileForegroundDestinationEligibility(
        session: Session,
        plane: GridModePlaneContext
    ) {
        guard let context = foregroundContext(session: session, plane: plane, refreshing: true) else { return }
        let generation = session.generations.content
        foregroundEligibilityReconciliationCount += 1
        reconcileTransitionImageLoadEligibility(
            session: session,
            plane: plane,
            context: context
        )
        guard isCurrent(session, generation: generation) else { return }
        reconcilePhantomImageLoadEligibility(
            session: session,
            context: context
        )
    }

    private func reconcileTransitionImageLoadEligibility(
        session: Session,
        plane: GridModePlaneContext,
        context: PlayerBrowserGridForeground?
    ) {
        var eligibleRepresentationIDs = Set<ObjectIdentifier>()
        var currentRepresentationIDs = Set<ObjectIdentifier>()
        for (representationID, representation) in
            session.sourceRepresentations.records {
            guard !representation.isFallbackLocked,
                  representation.cell.represents(tokenIndex: representation.itemIndex),
                  let destinationItem = session.destinationBySource[representation.itemIndex] else {
                continue
            }
            guard let eligibility = foregroundDestinationEligibility(
                destinationItem: destinationItem,
                cell: representation.cell,
                context: context
            ) else {
                continue
            }
            eligibleRepresentationIDs.insert(representationID)
            if eligibility == .current {
                currentRepresentationIDs.insert(representationID)
            }
        }
        let change = session.sourceRepresentations.replaceForegroundEligibility(
            eligible: eligibleRepresentationIDs, currentViewport: currentRepresentationIDs
        )
        for representationID in change.reprioritize {
            let priority: MaterializationPriority =
                currentRepresentationIDs.contains(representationID)
                ? .visibleRepresentation
                : .deferred
            scheduler.queue.reprioritizeDetails(
                sessionID: session.id,
                planeID: plane.id,
                contentGeneration: session.generations.content,
                representationID: representationID,
                priority: priority
            )
            if eligibleRepresentationIDs.contains(representationID),
               let load = session.sourceRepresentations.transitionImageLoads[representationID] {
                scheduler.queue.reprioritizeTransitionImageCompletion(
                    sessionID: session.id, loadID: load.id, representationID: representationID, priority: priority
                )
            }
        }
        let generation = session.generations.content
        scheduler.invalidate(.representations(change.removed), in: session, removePendingDetails: false)
        guard isCurrent(session, generation: generation) else { return }
        enqueueDetailedSourceMaterialization(
            session: session,
            plane: plane,
            candidates: .eligibleRepresentationIDs(change.added)
        )
    }

    private func reconcilePhantomImageLoadEligibility(
        session: Session,
        context: PlayerBrowserGridForeground?,
        cells: [Int: MobilePlayerCollectionBrowserCell]? = nil
    ) {
        for (destinationItem, cell) in cells ?? session.phantomCells {
            let representationID = ObjectIdentifier(cell)
            let eligibility = foregroundDestinationEligibility(
                destinationItem: destinationItem, cell: cell, context: context
            )
            guard let eligibility, !cell.usesForegroundImageLoading else {
                scheduler.removePromotion(for: representationID, item: destinationItem, in: session)
                if eligibility == nil { cell.demoteImageLoadToCachedOnlyIfNeeded(tokenIndex: destinationItem) }
                continue
            }
            let priority: MaterializationPriority = eligibility == .current ? .visibleRepresentation : .deferred
            scheduler.queue.reprioritizePromotion(
                sessionID: session.id,
                contentGeneration: session.generations.content,
                representationID: representationID,
                tokenIndex: destinationItem,
                priority: priority
            )
            enqueuePromotion(for: representationID, item: destinationItem, priority: priority, in: session)
        }
    }

    func extendDestinationCoverageIfNeeded(
        session: Session,
        plane: GridModePlaneContext
    ) {
        refreshDestinationPlan(session: session, plane: plane, extendingCoverage: true)
    }

    private func refreshDestinationPlan(
        session: Session, plane: GridModePlaneContext, extendingCoverage: Bool = false
    ) {
        guard let viewport = destinationViewport(session: session, plane: plane) else { return }
        let window: PlayerBrowserGridPlaneCoverage.Window
        if extendingCoverage {
            guard let replacement = session.phantomCoverage.extend(viewport: viewport) else { return }
            window = replacement
        } else {
            window = session.phantomCoverage.window(for: viewport)
        }
        let plan = window.plan(
            geometry: planeRenderer.visualGeometry(for: plane.transitionLayout.toLayout),
            latticeMap: plane.latticeMap,
            coveredItems: session.sourceCoverage.coveredDestinationItems
        )
        let generation = scheduler.advancePlan(.destination, in: session)
        session.refresh.installedPlan(.destination, hasPlane: true)
        session.currentPhantomPlan = plan
        destinationPlanBuildCount += 1
        let retainedItems = Set(plan.cellCandidates.map(\.destinationItemIndex))
        cells.recyclePhantomCells(session: session, retaining: retainedItems)
        planeRenderer.replacePhantomShapeCoverage(
            session: session,
            plan: plan,
            installedItemIndices: Set(session.phantomCells.keys)
        )
        for candidate in plan.cellCandidates where
            session.phantomCells[candidate.destinationItemIndex] == nil {
            let priority: MaterializationPriority = candidate.destinationFrame
                .intersects(window.viewport)
                ? .destinationViewport
                : .deferred
            enqueueMaterialization(
                session: session,
                priority: priority,
                kind: .destination(
                    planeID: plane.id,
                    contentGeneration: session.generations.content,
                    planGeneration: generation,
                    candidate: candidate,
                    requiredImageQuality: plane.toMode.requiredImageQuality
                )
            )
        }
    }

    func extendSourceCoverageIfNeeded(
        session: Session,
        layout: MobilePlayerBrowserLayout,
        targetPlaneID: UUID? = nil,
        installsStructuralCoverage: Bool = true
    ) {
        guard session.plane?.id == targetPlaneID,
              let collectionView,
              let viewportView else {
            return
        }
        let requiredRect = collectionView.convert(
            viewportView.bounds,
            from: viewportView
        )
        guard let window = session.sourceOverscanCoverage.extend(viewport: requiredRect) else { return }
        let geometry = planeRenderer.visualGeometry(for: layout)
        let managedItems = cells.existingManagedSourceItemIndices(
            intersecting: window.visualCellRect,
            layout: layout
        )
        let retainedItems = Set(session.sourceOverscanCells.keys.filter {
            !managedItems.contains($0)
                && geometry.itemFrame(at: $0)?.intersects(window.visualCellRect)
                    == true
        })
        let contentGeneration = session.generations.content
        if cells.recycleSourceOverscanCells(session: session, retaining: retainedItems) {
            guard isCurrent(session, generation: contentGeneration) else { return }
            if session.currentPhantomPlan != nil, let plane = session.plane {
                refreshDetailedSourceRepresentations(session: session, plane: plane)
                guard isCurrent(session, generation: contentGeneration) else { return }
            }
        }
        let coveredItems = cells.existingManagedSourceItemIndices(
            intersecting: window.coverageRect,
            layout: layout
        ).union(session.sourceOverscanCells.keys)
        let plan = window.plan(
            geometry: geometry,
            latticeMap: .identity,
            coveredItems: coveredItems,
            retainedCellCount: session.sourceOverscanCells.count
        )
        let generation = scheduler.advancePlan(.source, in: session)
        if installsStructuralCoverage {
            session.refresh.installedPlan(.source, hasPlane: session.plane != nil)
            session.currentPhantomPlan = plan
            planeRenderer.replacePhantomShapeCoverage(
                session: session,
                plan: plan,
                installedItemIndices: Set(session.sourceOverscanCells.keys)
            )
        }
        for candidate in plan.cellCandidates where
            session.sourceOverscanCells[candidate.destinationItemIndex] == nil {
            let priority: MaterializationPriority = candidate.sourceFrame
                .intersects(requiredRect)
                ? .sourceViewport
                : .deferred
            enqueueMaterialization(
                session: session,
                priority: priority,
                kind: .source(
                    planeID: targetPlaneID,
                    contentGeneration: contentGeneration,
                    planGeneration: generation,
                    candidate: candidate
                )
            )
        }
    }

    private func installSourceOverscanCell(session: Session, candidate: PlayerBrowserGridPhantomCandidate) {
        guard let cell = cells.installSourceOverscanCell(session: session, candidate: candidate) else { return }
        if session.plane == nil {
            session.refresh.phantomShape = true
            enqueueSourcePromotion(
                session: session, cell: cell, tokenIndex: candidate.destinationItemIndex, includingBuffer: false
            )
        } else {
            scheduler.invalidateSourceCoverage(in: session)
        }
    }

    private func installPhantomCell(
        session: Session, candidate: PlayerBrowserGridPhantomCandidate,
        requiredImageQuality: CollectionBrowseImageQuality
    ) {
        guard let plane = session.plane,
              let phantom = cells.installPhantomCell(
                  session: session, plane: plane, candidate: candidate, requiredImageQuality: requiredImageQuality
              ) else { return }
        reconcileForegroundDestinationEligibility(session: session, plane: plane)
        reconcilePhantomImageLoadEligibility(
            session: session, context: foregroundContext(session: session, plane: plane),
            cells: [candidate.destinationItemIndex: phantom]
        )
    }

    func enqueueViewportPromotions(
        session: Session,
        reconcilesDetails: Bool = true
    ) {
        guard let collectionView, let viewportView else { return }
        let viewportRect = collectionView.convert(
            viewportView.bounds,
            from: viewportView
        )
        let promotionRect = session.viewportPromotionCoverage.replacementRect(
            requiredRect: viewportRect,
            buffer: PlayerBrowserGridPlaneCoverage.priorityBuffer(for: viewportRect)
        )
        if reconcilesDetails, let plane = session.plane {
            let generation = session.generations.content
            let changed = reconcileDetailedSourceRepresentationsIfNeeded(session: session, plane: plane)
            guard isCurrent(session, generation: generation) else { return }
            if changed { scheduler.invalidateSourceCoverage(in: session) }
        }
        guard let promotionRect else { return }
        let sourceRepresentations = cells.sourceCells(
            session: session,
            intersecting: promotionRect
        )
        let viewportRepresentationIDs = Set(cells.registeredSourceCells(
            session: session,
            intersecting: viewportRect
        ).map { ObjectIdentifier($0.cell) })
        for representation in sourceRepresentations {
            let id = ObjectIdentifier(representation.cell)
            enqueuePromotion(
                for: id,
                item: representation.itemIndex,
                priority: viewportRepresentationIDs.contains(id) ? .visibleRepresentation : .deferred,
                in: session
            )
        }
    }

    private func enqueueSourcePromotion(
        session: Session, cell: MobilePlayerCollectionBrowserCell, tokenIndex: Int, includingBuffer: Bool
    ) {
        guard let collectionView, let viewportView else { return }
        let viewport = collectionView.convert(viewportView.bounds, from: viewportView)
        let visible = cells.isVisible(cell, in: viewport)
        if !visible {
            guard includingBuffer else { return }
            let buffer = PlayerBrowserGridPlaneCoverage.priorityBuffer(for: viewport)
            guard cells.isVisible(cell, in: viewport.insetBy(dx: -buffer.width, dy: -buffer.height)) else { return }
        }
        enqueuePromotion(
            for: ObjectIdentifier(cell), item: tokenIndex,
            priority: visible ? .visibleRepresentation : .deferred, in: session
        )
    }

    private func enqueuePromotion(
        for id: ObjectIdentifier, item: Int, priority: MaterializationPriority, in session: Session
    ) {
        enqueueMaterialization(
            session: session,
            priority: priority,
            kind: .promotion(
                contentGeneration: session.generations.content,
                representationID: id,
                tokenIndex: item
            )
        )
    }

    func didConfigureCell(
        _ cell: MobilePlayerCollectionBrowserCell,
        at indexPath: IndexPath
    ) {
        guard let session = activeSession,
              let record = cells.registerCollectionCell(cell, item: indexPath.item, in: session) else { return }
        let cellID = ObjectIdentifier(cell)
        scheduler.invalidateManagedCellPlans(in: session)
        guard let plane = session.plane else {
            planeRenderer.applyNoPlaneSourceSeamCompensation(session: session, to: cell)
            refreshPhantomShapeExclusionMask(session: session)
            return
        }
        session.sourceRepresentations.setDetailedSourceItem(nil, for: cellID)
        session.sourceRepresentations.clearImageSourcesWaiter(for: cellID)
        if session.fade.alpha > 0 {
            session.sourceRepresentations.lockFallback(cellID)
        }
        refreshDetailedSourceRepresentations(session: session, plane: plane)
        guard session.sourceRepresentations.records[cellID] === record else { return }
        planeRenderer.applySourceContentFade(
            session: session,
            representationID: cellID,
            cell: cell,
            alpha: session.fade.alpha
        )
    }

    func willDisplayCell(
        _ cell: UICollectionViewCell,
        at indexPath: IndexPath
    ) {
        guard let session = activeSession else { return }
        scheduler.invalidateManagedCellPlans(in: session)
        guard let browserCell = cell as? MobilePlayerCollectionBrowserCell else {
            planeRenderer.removeCellFrameCorrection(session: session, for: cell)
            return
        }
        guard let record = cells.registerCollectionCell(browserCell, item: indexPath.item, in: session) else { return }
        let cellID = ObjectIdentifier(browserCell)
        if let plane = session.plane {
            if session.fade.alpha > 0 {
                session.sourceRepresentations.lockFallback(cellID)
            }
            refreshDetailedSourceRepresentations(session: session, plane: plane)
            guard session.sourceRepresentations.records[cellID] === record else { return }
        } else {
            planeRenderer.removeCellFrameCorrection(session: session, for: cell)
            planeRenderer.applyNoPlaneSourceSeamCompensation(
                session: session,
                to: browserCell
            )
            refreshPhantomShapeExclusionMask(session: session)
        }
        enqueuePromotion(for: cellID, item: indexPath.item, priority: .visibleRepresentation, in: session)
    }

    func didEndDisplayingCell(
        _ cell: UICollectionViewCell,
        at indexPath: IndexPath
    ) {
        guard let session = activeSession else { return }
        let representationID = ObjectIdentifier(cell)
        if let registeredItem = session.sourceRepresentations.records[
            representationID
        ]?.itemIndex, registeredItem != indexPath.item {
            scheduler.removePromotion(for: representationID, item: indexPath.item, in: session)
            scheduler.invalidate(
                .details([GridDetailKey(representationID: representationID, sourceItem: indexPath.item)]), in: session
            )
            return
        }
        scheduler.invalidateManagedCellPlans(in: session)
        guard let browserCell = cell as? MobilePlayerCollectionBrowserCell else {
            planeRenderer.removeCellFrameCorrection(session: session, for: cell)
            session.unregisterSourceRepresentation(ObjectIdentifier(cell))
            return
        }
        guard cells.unregister(browserCell, item: indexPath.item, in: session) else { return }
        browserCell.finishTransitionContent()
        planeRenderer.resetSourcePresentation(on: browserCell, removingOpacityAnimation: false)
        scheduler.invalidateSourceCoverage(in: session)
    }

    private func configureDetailedSourceRepresentation(
        session: Session,
        cell: MobilePlayerCollectionBrowserCell,
        sourceItem: Int,
        plane: GridModePlaneContext,
        resolvedContent: GridTransitionImages.Content? = nil
    ) {
        let id = ObjectIdentifier(cell)
        let store = session.sourceRepresentations
        guard session.selectedSourceItems.contains(sourceItem), cell.represents(tokenIndex: sourceItem),
              let record = store.records[id], record.itemIndex == sourceItem else { return }
        let generation = session.generations.content
        var changed = cell.hasCarryoverContent && store.lockFallback(id)

        func paintFallback(classify: Bool) {
            if classify, classifyUnpreparedSourceRepresentation(
                session: session, cell: cell, sourceItem: sourceItem, plane: plane
            ) {
                changed = true
            }
            planeRenderer.applySourceContentFade(
                session: session, representationID: id, cell: cell, alpha: session.fade.alpha
            )
        }
        defer {
            if changed && generation == session.generations.content {
                scheduler.invalidateSourceCoverage(in: session)
            }
        }
        if record.isFallbackLocked {
            store.clearImageSourcesWaiter(for: id)
            return paintFallback(classify: true)
        }
        if let previous = record.detailedSourceItem, previous != sourceItem {
            scheduler.invalidate(.details([GridDetailKey(representationID: id, sourceItem: previous)]), in: session)
            guard generation == session.generations.content, store.records[id] === record else { return }
            planeRenderer.removeCellFrameCorrection(session: session, for: cell)
            changed = store.markUnprepared(id) || changed
            cell.finishTransitionContent()
        }
        store.setDetailedSourceItem(sourceItem, for: id)
        guard let destinationItem = session.destinationBySource[sourceItem] else {
            store.clearImageSourcesWaiter(for: id)
            cell.installDeferredBaseImageIfNoIncomingOverlay()
            changed = store.markUnprepared(id) || changed
            if store.stopTrackingUnpreparedMargin(id) {
                planeRenderer.removeCellFrameCorrection(session: session, for: cell)
                changed = true
            }
            return paintFallback(classify: false)
        }
        let preparation = images.prepare(
            session: session,
            plane: plane,
            cell: cell,
            sourceItem: sourceItem,
            destinationItem: destinationItem,
            reusing: resolvedContent,
            isEligible: {
                activeSession === session && foregroundDestinationEligibility(
                    destinationItem: destinationItem,
                    cell: cell,
                    context: foregroundContext(session: session, plane: plane)
                ) != nil
            },
            cancel: { scheduler.cancelImage(for: id, in: session) },
            enqueue: { [weak self, sessionID = session.id] completion in
                self?.enqueueImageCompletion(completion, sessionID: sessionID)
            }
        )
        guard generation == session.generations.content, store.records[id] === record else { return }
        switch preparation {
        case .ready:
            changed = store.markPrepared(id) || changed
            planeRenderer.registerCellFrameCorrection(
                session: session, cell: cell, destinationItem: destinationItem, plane: plane
            )
        case .pending, .unavailable:
            if preparation == .unavailable { cell.installDeferredBaseImageIfNoIncomingOverlay() }
            changed = store.markUnprepared(id) || changed
            paintFallback(classify: true)
        }
    }

    private func classifyUnpreparedSourceRepresentation(
        session: Session, cell: MobilePlayerCollectionBrowserCell, sourceItem: Int, plane: GridModePlaneContext
    ) -> Bool {
        let id = ObjectIdentifier(cell)
        switch session.sourceRepresentations.classifyUnprepared(
            id, destination: session.destinationBySource[sourceItem],
            draining: scheduler.isDraining, settleProgress: session.lastSettleProgress
        ) {
        case .unchanged: return false
        case .drop:
            session.dropCellFrameCorrections(for: [id])
            return true
        case let .deferPaint(changed): return changed
        case let .paint(destination, changed):
            planeRenderer.registerCellFrameCorrection(
                session: session, cell: cell, destinationItem: destination, plane: plane
            )
            return changed
        }
    }

    private func enqueueImageCompletion(_ completion: GridTransitionImages.Completion, sessionID: UUID) {
        let id = completion.representationID
        let request = completion.request
        guard let session = activeSession, session.id == sessionID,
              session.sourceRepresentations.transitionImageLoads[id]?.id == completion.loadID else { return }
        let priority: MaterializationPriority
        if let plane = session.plane, plane.id == request.planeID,
           let cell = cells.sourceRepresentation(session: session, id: id, itemIndex: request.sourceItem),
           foregroundDestinationEligibility(
               destinationItem: request.destinationItem,
               cell: cell,
               context: foregroundContext(session: session, plane: plane)
           ) == .current {
            priority = .visibleRepresentation
        } else {
            priority = .deferred
        }
        enqueueMaterialization(session: session, priority: priority, kind: .transitionImageCompletion(completion))
    }

    private func installDeferredBaseImages(
        session: Session,
        for representationIDs: Set<ObjectIdentifier>
    ) {
        for representationID in representationIDs {
            guard let representation = session
                .sourceRepresentations.records[representationID],
                  representation.cell.superview != nil,
                  representation.cell.represents(
                      tokenIndex: representation.itemIndex
                  ) else {
                continue
            }
            representation.cell.installDeferredBaseImageIfNoIncomingOverlay()
        }
    }

    func rearmFallbacks(session: Session, policy: PlayerBrowserGridRenderFrame.Rearm) {
        let store = session.sourceRepresentations
        guard !store.lockedFallbackRepresentationIDs.isEmpty ||
                (policy == .dropUnpreparedGeometry && !store.frameClassifiedRepresentationIDs.isEmpty) else { return }
        func liveCell(_ id: ObjectIdentifier) -> MobilePlayerCollectionBrowserCell? {
            guard let record = store.records[id], record.cell.superview != nil,
                  record.cell.represents(tokenIndex: record.itemIndex) else { return nil }
            return record.cell
        }
        let reset = PlayerBrowserGridFallbackReset(
            locked: store.lockedFallbackRepresentationIDs,
            classified: store.frameClassifiedRepresentationIDs,
            prepared: store.preparedRepresentationIDs,
            trackingMargin: store.unpreparedMarginTrackingRepresentationIDs,
            policy: policy, hasCarryover: { liveCell($0)?.hasCarryoverContent == true }
        )
        guard !reset.rearm.isEmpty || !reset.dropGeometry.isEmpty else { return }
        if !reset.rearm.isEmpty {
            let generation = session.generations.content
            store.rearm(reset.rearm)
            scheduler.invalidate(.representations(reset.rearm), in: session)
            guard isCurrent(session, generation: generation) else { return }
            for id in reset.rearm { liveCell(id)?.finishTransitionContent() }
        }
        if !reset.dropGeometry.isEmpty {
            let cells = reset.dropGeometry.compactMap(liveCell)
            planeRenderer.removeCellFrameCorrections(session: session, for: cells)
            if cells.count < reset.dropGeometry.count {
                session.dropCellFrameCorrections(for: reset.dropGeometry.subtracting(cells.map(ObjectIdentifier.init)))
            }
        }
        scheduler.invalidateSourceCoverage(in: session)
    }

    private func prepareCacheReadyResolvedCarryoverFallbacks(
        session: Session,
        plane: GridModePlaneContext
    ) {
        guard !session.sourceRepresentations.lockedFallbackRepresentationIDs.isEmpty else { return }
        let store = session.sourceRepresentations
        let generation = session.generations.content
        let candidates = store.lockedFallbackRepresentationIDs.compactMap { id -> (Source, GridTransitionImages.Content)? in
            guard let record = store.records[id], record.cell.superview != nil,
                  record.cell.represents(tokenIndex: record.itemIndex), !record.cell.hasCarryoverContent,
                  let destination = session.destinationBySource[record.itemIndex],
                  case let .resolved(content) = images.resolve(
                    destinationItem: destination, imageDecodeVariant: plane.imageDecodeVariant
                  ), content.cachedImage != nil else { return nil }
            return (record, content)
        }
        for (record, content) in candidates {
            guard generation == session.generations.content else { return }
            let id = ObjectIdentifier(record.cell)
            guard store.records[id] === record else { continue }
            store.unlockFallback(id)
            configureDetailedSourceRepresentation(
                session: session, cell: record.cell, sourceItem: record.itemIndex, plane: plane, resolvedContent: content
            )
        }
    }

    func applyContentFade(
        session: Session,
        alpha: CGFloat,
        animated: Bool
    ) {
        guard let change = session.fade.change(to: alpha, animated: animated) else { return }
        let alpha = change.alpha
        if change.startsReveal {
            let generation = session.generations.content
            if let plane = session.plane {
                prepareCacheReadyResolvedCarryoverFallbacks(session: session, plane: plane)
                guard session.generations.content == generation else { return }
                if session.refresh.sourceCoverage {
                    refreshDetailedSourceRepresentations(session: session, plane: plane)
                }
                guard session.generations.content == generation else { return }
                if session.refresh.destinationPlan {
                    refreshDestinationPlan(session: session, plane: plane)
                }
            }
            let fallbackRepresentationIDs = session.sourceCoverage
                .fallbackRepresentationIDs
            session.sourceRepresentations.lockFallbacks(fallbackRepresentationIDs)
            scheduler.invalidate(
                .representations(session.sourceRepresentations.lockedFallbackRepresentationIDs), in: session
            )
            guard isCurrent(session, generation: generation) else { return }
            installDeferredBaseImages(session: session, for: fallbackRepresentationIDs)
        }
        let animation = session.fade.commit(change)
        let sessionID = session.id
        let apply = { [weak self, weak session] in
            guard let self,
                  let session,
                  self.activeSession?.id == sessionID else {
                return
            }
            for representation in session.sourceRepresentations.records.values
            where representation.cell.superview != nil
                && representation.cell.represents(
                    tokenIndex: representation.itemIndex
                ) {
                if !animated {
                    planeRenderer.interruptSourceOpacityAnimation(
                        on: representation.cell
                    )
                }
                planeRenderer.applySourceContentFade(
                    session: session,
                    representationID: ObjectIdentifier(representation.cell),
                    cell: representation.cell,
                    alpha: alpha,
                    interruptingAnimation: !animated
                )
            }
        }
        if let animation {
            planeRenderer.animateContentFade(apply) { [weak session] in
                session?.fade.finishAnimation(animation)
            }
        } else {
            apply()
        }
    }

    func clearTransitionContent(
        session: Session,
        carryoverRetention: CarryoverRetention = .none,
        installsDeferredBaseImages: Bool = false
    ) {
        isClearingTransitionContent = true
        defer {
            session.defersPhantomShapeMaskCommits = scheduler.isExternallyFrameDriven
            isClearingTransitionContent = false
        }
        session.generations.invalidateContent()
        scheduler.invalidate(.all, in: session, removePendingDetails: false)
        planeRenderer.removePhantomShape(session: session)
        session.resetTransitionState()
        let sourceCells = cells.visibleBrowserCells
            + Array(session.sourceOverscanCells.values)
        for cell in sourceCells {
            let preservesCarryover: Bool
            switch carryoverRetention {
            case .none:
                preservesCarryover = false
            case .pendingBase:
                preservesCarryover = cell.holdsCarryoverForPendingBaseImage
            case .all:
                preservesCarryover = true
            }
            if installsDeferredBaseImages {
                cell.finishTransitionContent(
                    preservingCarryover: preservesCarryover
                )
            } else {
                cell.clearTransitionContent(
                    preservingCarryover: preservesCarryover
                )
            }
            planeRenderer.resetSourcePresentation(
                on: cell,
                removingOpacityAnimation: true
            )
        }
        cells.recyclePhantomCells(session: session, retaining: [])
    }

    func tearDownPlaneRendering(
        session: Session,
        carryoverRetention: CarryoverRetention = .none
    ) {
        session.plane = nil
        session.visualAnchor = nil
        session.zoomRebase = nil
        clearTransitionContent(
            session: session,
            carryoverRetention: carryoverRetention,
            installsDeferredBaseImages: true
        )
        planeRenderer.resetCollectionTransform()
        session.lastRenderedScale = 1
        cells.recycleSourceOverscanCells(session: session, retaining: [])
        session.sourceOverscanCells.removeAll(keepingCapacity: false)
    }

    func captureVisibleCarryoverSources(
        session: Session,
        anchorTokenIndex: Int?,
        capturesFallbackSources: Bool
    ) -> [MobilePlayerBrowserGridCarryoverSource] {
        guard let collectionView, let viewportView else { return [] }
        let coverage = session.sourceCoverage
        let eligibleSourceCells = cells.viewportSourceCells(session: session).filter { source in
            let id = ObjectIdentifier(source.cell)
            if coverage.readyDestinationByRepresentation[id] != nil { return true }
            return capturesFallbackSources && session.destinationBySource[source.itemIndex] != nil
                && coverage.fallbackRepresentationIDs.contains(id) && source.cell.carryoverSourceContent != nil
        }
        let selectedItems = PlayerBrowserGridCarryoverSelection
            .selectedItemIndices(
                candidateItemIndices: eligibleSourceCells.map {
                    $0.itemIndex
                },
                anchorItemIndex: anchorTokenIndex
            )
        var destinations = [ObjectIdentifier: Int]()
        var carryoverCells = [MobilePlayerCollectionBrowserCell]()
        let limit = PlayerBrowserGridRenderBudget.maximumCarryoverSourceCount
        for source in eligibleSourceCells where selectedItems.contains(source.itemIndex) {
            guard carryoverCells.count < limit else { break }
            let id = ObjectIdentifier(source.cell)
            destinations[id] = coverage.readyDestinationByRepresentation[id] ?? session.destinationBySource[source.itemIndex]
            carryoverCells.append(source.cell)
        }
        let end = min(limit, carryoverCells.count + PlayerBrowserGridRenderBudget.maximumVisualCellCount)
        for (item, cell) in session.phantomCells.sorted(by: { $0.key < $1.key }) {
            guard carryoverCells.count < end else { break }
            guard MobilePlayerCollectionBrowserTransitionSupport.itemIntersectsViewport(
                at: IndexPath(item: item, section: 0), cell: cell, collectionView: collectionView, viewportView: viewportView
            ) else { continue }
            destinations[ObjectIdentifier(cell)] = item
            carryoverCells.append(cell)
        }
        return MobilePlayerCollectionBrowserTransitionSupport.captureSources(
            from: carryoverCells,
            in: viewportView,
            destinationItem: {
                destinations[ObjectIdentifier($0)]
            }
        )
    }

    func installCarryoverContent(
        session: Session,
        plane: GridModePlaneContext,
        sources: [MobilePlayerBrowserGridCarryoverSource],
        fallbackSourceItemByDestinationItem: [Int: Int]
    ) {
        guard let collectionView, let viewportView else { return }
        let holdsPlaceholderTone =
            MobilePlayerCollectionBrowserTransitionSupport.installCarryover(
                sources: sources,
                in: collectionView,
                viewportView: viewportView,
                anchorItemIndex: plane.anchorTokenIndex,
                hasImageSources: { itemIndex in
                    contentAccess.imageSources(itemIndex) != nil
                },
                fallbackContent: { itemIndex, cell in
                    images.fallbackCarryoverSource(
                        destinationItem: itemIndex,
                        isNeeded: cell.needsCarryoverContent,
                        destinationImageDecodeVariant:
                            plane.imageDecodeVariant,
                        sourceImageDecodeVariant:
                            session.sourceImageDecodeVariant,
                        sourceItemByDestinationItem:
                            fallbackSourceItemByDestinationItem
                    )
                }
            )
        hasTransitionPlaceholderTones = hasTransitionPlaceholderTones
            || holdsPlaceholderTone
        session.sourceCoverage = .empty
    }

    private func enqueueMaterialization(
        session: Session,
        priority: MaterializationPriority,
        kind: GridMaterializationQueue.Kind
    ) {
        guard let activeSession,
              activeSession.id == session.id else {
            return
        }
        scheduler.enqueue(
            sessionID: session.id,
            priority: priority,
            kind: kind
        )
    }

    func paintDeferredClassification(
        _ representationID: ObjectIdentifier,
        session: Session
    ) -> Bool {
        guard let plane = session.plane,
              let geometry = planeRenderer.cellFrameCorrectionGeometry(
                  session: session,
                  plane: plane
              ) else {
            return false
        }
        session.sourceRepresentations.finishClassificationPaint(for: representationID)
        guard let representation = session.sourceRepresentations.records[
            representationID
        ],
              session.sourceRepresentations.unpreparedMarginTrackingRepresentationIDs.contains(
                  representationID
              ),
              representation.cell.superview != nil,
              representation.cell.represents(
                  tokenIndex: representation.itemIndex
              ),
                    let destinationItem = session.destinationBySource[representation.itemIndex] else {
            return true
        }
        planeRenderer.registerCellFrameCorrection(
            session: session,
            cell: representation.cell,
            destinationItem: destinationItem,
            plane: plane,
            geometry: geometry
        )
        return true
    }

    func processMaterialization(_ job: GridMaterializationQueue.Job) {
        guard let session = activeSession,
              job.isCurrent(sessionID: session.id, planeID: session.plane?.id, generations: session.generations)
        else { return }
        switch job.kind {
        case let .detail(_, _, id, sourceItem):
            guard let plane = session.plane, session.selectedSourceItems.contains(sourceItem),
                  let cell = cells.sourceRepresentation(session: session, id: id, itemIndex: sourceItem) else { return }
            configureDetailedSourceRepresentation(session: session, cell: cell, sourceItem: sourceItem, plane: plane)
        case let .destination(_, _, _, candidate, quality):
            installPhantomCell(session: session, candidate: candidate, requiredImageQuality: quality)
        case let .source(_, _, _, candidate):
            installSourceOverscanCell(session: session, candidate: candidate)
        case let .promotion(_, id, tokenIndex):
            guard let cell = cells.managedCell(session: session, representationID: id, tokenIndex: tokenIndex) else { return }
            if session.phantomCells[tokenIndex] === cell {
                guard let plane = session.plane,
                      foregroundDestinationEligibility(
                          destinationItem: tokenIndex,
                          cell: cell,
                          context: foregroundContext(
                              session: session,
                              plane: plane
                          )
                      ) != nil else {
                    cell.demoteImageLoadToCachedOnlyIfNeeded(
                        tokenIndex: tokenIndex
                    )
                    return
                }
            }
            cell.resumeImageLoadIfNeeded(tokenIndex: tokenIndex)
            cell.promoteImageLoadToForegroundIfNeeded(tokenIndex: tokenIndex)
        case let .transitionImageCompletion(completion):
            processTransitionImageCompletion(
                completion,
                session: session
            )
        }
    }

    private func processTransitionImageCompletion(
        _ completion: GridTransitionImages.Completion,
        session: Session
    ) {
        let id = completion.representationID
        let request = completion.request
        let update = images.apply(
            completion,
            session: session,
            cell: cells.sourceRepresentation(session: session, id: id, itemIndex: request.sourceItem)
        )
        switch update {
        case .none:
            return
        case .lockFallback:
            if session.sourceRepresentations.lockFallback(id) {
                scheduler.invalidateSourceCoverage(in: session)
            }
        case let .prepared(cell, plane):
            let changed = session.sourceRepresentations.markPrepared(id)
            planeRenderer.registerCellFrameCorrection(
                session: session, cell: cell, destinationItem: request.destinationItem, plane: plane
            )
            if changed { scheduler.invalidateSourceCoverage(in: session) }
        }
    }

    func flushDeferredRenderRefresh(
        _ kind: PlayerBrowserGridScheduler.Refresh.Kind, session: Session
    ) -> Bool {
        switch kind {
        case .sourcePlan:
            guard collectionView != nil, viewportView != nil else {
                session.refresh.managedCells = false
                return true
            }
            extendSourceCoverageIfNeeded(session: session, layout: session.sourceLayout)
            return !session.refresh.managedCells
        case .sourceCoverage:
            guard let plane = session.plane else { return false }
            let generation = session.generations.content
            refreshDetailedSourceRepresentations(session: session, plane: plane)
            guard isCurrent(session, generation: generation) else { return false }
            enqueueViewportPromotions(session: session, reconcilesDetails: false)
        case .destinationPlan:
            guard let plane = session.plane else { return false }
            session.refresh.destinationPlan = false
            refreshDestinationPlan(session: session, plane: plane)
        case .phantomShape:
            session.refresh.phantomShape = false
            guard let plan = session.currentPhantomPlan else { return true }
            planeRenderer.replacePhantomShapeCoverage(
                session: session, plan: plan,
                installedItemIndices: session.plane == nil
                    ? Set(session.sourceOverscanCells.keys) : Set(session.phantomCells.keys)
            )
        }
        return true
    }
}
