import PlayerCatalog
import PlayerPlayback
import UIKit

@MainActor
final class GridTransitionCells {
    typealias Session = GridRenderSession
    typealias Cell = MobilePlayerCollectionBrowserCell
    typealias Record = GridSourceRepresentationStore.Record

    private let planeRenderer: GridPlaneRenderer
    private let scheduler: GridMaterializationScheduler
    private let contentAccess: GridMaterializer.ContentAccess

    private var collectionView: MobilePlayerCollectionBrowserCollectionView? { planeRenderer.collectionView }
    private var viewportView: UIView? { planeRenderer.viewportView }

    init(
        planeRenderer: GridPlaneRenderer, scheduler: GridMaterializationScheduler,
        contentAccess: GridMaterializer.ContentAccess
    ) {
        self.planeRenderer = planeRenderer
        self.scheduler = scheduler
        self.contentAccess = contentAccess
    }

    func registerVisibleCells(in session: Session) {
        guard let collectionView else { return }
        for path in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: path) as? Cell else { continue }
            register(session: session, cell: cell, itemIndex: path.item)
        }
    }

    func registerCollectionCell(_ cell: Cell, item: Int, in session: Session) -> Record? {
        guard let record = register(session: session, cell: cell, itemIndex: item) else { return nil }
        guard let overscan = session.sourceOverscanCells[item], overscan !== cell else { return record }
        recycleSourceOverscanCells(session: session, retiring: [
            GridDetailKey(representationID: ObjectIdentifier(overscan), sourceItem: item)
        ])
        return session.sourceRepresentations.records[ObjectIdentifier(cell)] === record ? record : nil
    }

    @discardableResult
    private func register(session: Session, cell: Cell, itemIndex: Int) -> Record? {
        let id = ObjectIdentifier(cell)
        if let old = session.sourceRepresentations.records[id] {
            guard old.itemIndex != itemIndex else { return old }
            guard unregister(cell, item: old.itemIndex, in: session) else { return nil }
        }
        session.registerSourceRepresentation(cell, itemIndex: itemIndex)
        return session.sourceRepresentations.records[id]
    }

    func unregister(_ cell: Cell, item: Int, in session: Session) -> Bool {
        let id = ObjectIdentifier(cell)
        let generation = session.generations.content
        scheduler.removePromotion(for: id, item: item, in: session)
        scheduler.invalidate(.details([GridDetailKey(representationID: id, sourceItem: item)]), in: session) {
            planeRenderer.removeCellFrameCorrection(session: session, for: cell)
            session.unregisterSourceRepresentation(id)
        }
        return session.generations.content == generation && session.sourceRepresentations.records[id] == nil
    }

    func managedCells(session: Session?)
        -> [Cell] {
        guard let session else { return [] }
        return Array(session.sourceOverscanCells.values)
            + Array(session.phantomCells.values)
    }

    func viewportRenderCells(session: Session?)
        -> [Cell] {
        guard let session else { return visibleBrowserCells }
        guard let collectionView, let viewportView else { return [] }
        var cells = viewportSourceCells(session: session).map(\.cell)
        cells.append(contentsOf: session.phantomCells.compactMap {
            itemIndex, cell in
            MobilePlayerCollectionBrowserTransitionSupport
                .itemIntersectsViewport(
                    at: IndexPath(item: itemIndex, section: 0),
                    cell: cell,
                    collectionView: collectionView,
                    viewportView: viewportView
                ) ? cell : nil
        })
        return cells
    }

    func viewportRenderCells(
        session: Session?,
        at tokenIndex: Int
    ) -> [Cell] {
        guard let collectionView, let viewportView else { return [] }
        let indexPath = IndexPath(item: tokenIndex, section: 0)
        var cells: [Cell]
        if let session {
            cells = sourceCells(session: session, at: tokenIndex)
            if let phantom = session.phantomCells[tokenIndex],
               !cells.contains(where: { $0 === phantom }) {
                cells.append(phantom)
            }
        } else if let cell = collectionView.cellForItem(at: indexPath)
            as? Cell {
            cells = [cell]
        } else {
            return []
        }
        return cells.filter {
            $0.superview != nil && $0.represents(tokenIndex: tokenIndex)
                && MobilePlayerCollectionBrowserTransitionSupport
                    .itemIntersectsViewport(
                        at: indexPath,
                        cell: $0,
                        collectionView: collectionView,
                        viewportView: viewportView
                    )
        }
    }

    func installSourceOverscanCell(
        session: Session, candidate: PlayerBrowserGridPhantomCandidate
    ) -> Cell? {
        let item = candidate.destinationItemIndex
        let path = IndexPath(item: item, section: 0)
        guard let collectionView, session.sourceOverscanCells[item] == nil,
              collectionView.cellForItem(at: path) == nil else { return nil }
        let cell = Cell(frame: candidate.sourceFrame)
        cell.setTransitionPlaceholderTone(true)
        contentAccess.configureCell(cell, path, .sourceOverscan(imageDecodeVariant: session.sourceImageDecodeVariant))
        planeRenderer.applySourcePresentation(to: cell, role: .awaitingClassification, visibleAlpha: session.fade.alpha)
        planeRenderer.insertManualCell(cell, role: .sourceOverscan, session: session)
        if let scale = planeRenderer.appliedPlaneScale(),
           let compensation = planeRenderer.currentSourceSeamCompensation(session: session, appliedScale: scale),
           planeRenderer.applySeamCompensation(to: cell, compensation: compensation) {
            session.hasSourceSeamCompensationTransforms = true
        }
        session.sourceOverscanCells[item] = cell
        guard register(session: session, cell: cell, itemIndex: item) != nil else { return nil }
        if session.fade.alpha > 0 { session.sourceRepresentations.lockFallback(ObjectIdentifier(cell)) }
        session.resetViewportCoverage()
        return cell
    }

    @discardableResult
    func recycleSourceOverscanCells(session: Session, retaining items: Set<Int>) -> Bool {
        let retired = session.sourceOverscanCells.compactMap { item, cell -> GridDetailKey? in
            guard !items.contains(item) else { return nil }
            return GridDetailKey(representationID: ObjectIdentifier(cell), sourceItem: item)
        }
        guard !retired.isEmpty else { return false }
        recycleSourceOverscanCells(session: session, retiring: Set(retired))
        return true
    }

    private func recycleSourceOverscanCells(session: Session, retiring keys: Set<GridDetailKey>) {
        scheduler.invalidate(.details(keys), in: session) {
            var cells = [Cell]()
            cells.reserveCapacity(keys.count)
            for key in keys {
                guard let cell = session.sourceOverscanCells.removeValue(forKey: key.sourceItem) else { continue }
                scheduler.removePromotion(for: key.representationID, item: key.sourceItem, in: session)
                session.unregisterSourceRepresentation(key.representationID)
                cell.prepareForGridModePhantomReuse()
                cell.removeFromSuperview()
                cells.append(cell)
            }
            planeRenderer.removeCellFrameCorrections(session: session, for: cells)
            session.resetViewportCoverage()
        }
    }

    func installPhantomCell(
        session: Session, plane: GridModePlaneContext,
        candidate: PlayerBrowserGridPhantomCandidate, requiredImageQuality: CollectionBrowseImageQuality
    ) -> Cell? {
        let item = candidate.destinationItemIndex
        guard session.phantomCells[item] == nil, !session.sourceCoverage.coveredDestinationItems.contains(item)
        else { return nil }
        let phantom = session.reusablePhantomCells.popLast() ?? Cell(frame: candidate.sourceFrame)
        phantom.frame = candidate.sourceFrame
        phantom.setTransitionPlaceholderTone(true)
        contentAccess.configureCell(
            phantom, IndexPath(item: item, section: 0),
            .destinationPhantom(requiredImageQuality: requiredImageQuality, imageDecodeVariant: plane.imageDecodeVariant)
        )
        planeRenderer.insertManualCell(phantom, role: .destinationPhantom, session: session)
        if let scale = planeRenderer.appliedPlaneScale(),
           let compensation = planeRenderer.phantomSeamCompensation(session: session, plane: plane, appliedScale: scale),
           planeRenderer.applySeamCompensation(to: phantom, compensation: compensation) {
            session.hasPhantomSeamCompensationTransforms = true
        }
        session.phantomCells[item] = phantom
        session.refresh.phantomShape = true
        return phantom
    }

    func recyclePhantomCells(session: Session, retaining itemIndices: Set<Int>) {
        let removed = session.phantomCells.keys.filter { !itemIndices.contains($0) }
        recyclePhantomCells(session: session, removing: removed)
    }

    func recyclePhantomCells(session: Session, removing recycledItems: [Int]) {
        for itemIndex in recycledItems {
            guard let phantom = session.phantomCells.removeValue(
                forKey: itemIndex
            ) else {
                continue
            }
            scheduler.removePromotion(for: ObjectIdentifier(phantom), item: itemIndex, in: session)
            phantom.prepareForGridModePhantomReuse()
            phantom.removeFromSuperview()
            session.reusablePhantomCells.append(phantom)
        }
        if !recycledItems.isEmpty {
            session.viewportPromotionCoverage.reset()
        }
    }

    func existingManagedSourceItemIndices(
        intersecting rect: CGRect,
        layout: MobilePlayerBrowserLayout
    ) -> Set<Int> {
        guard let collectionView else { return [] }
        return Set(layout.candidateItemIndices(intersecting: rect).filter {
            collectionView.cellForItem(at: IndexPath(
                item: $0,
                section: 0
            )) != nil
        })
    }

    func sourceCells(
        session: Session,
        at itemIndex: Int
    ) -> [Cell] {
        guard let collectionView else { return [] }
        var cells = [Cell]()
        if let cell = collectionView.cellForItem(at: IndexPath(
            item: itemIndex,
            section: 0
        )) as? Cell {
            cells.append(cell)
        }
        if let cell = session.sourceOverscanCells[itemIndex],
           !cells.contains(where: { $0 === cell }) {
            cells.append(cell)
        }
        return cells
    }

    func isVisible(_ cell: UICollectionViewCell, in rect: CGRect) -> Bool {
        guard let collectionView, cell.superview != nil else { return false }
        let intersection = cell.convert(cell.bounds, to: collectionView)
            .intersection(rect)
        return !intersection.isNull
            && intersection.width > 0
            && intersection.height > 0
    }

    func sourceCells(session: Session, intersecting rect: CGRect) -> [Record] {
        registeredSourceCells(session: session, intersecting: rect, registeringVisibleCells: true)
    }

    func registeredSourceCells(
        session: Session, intersecting rect: CGRect, registeringVisibleCells: Bool = false
    ) -> [Record] {
        guard let collectionView else { return [] }
        let layout = session.plane?.transitionLayout.fromLayout ?? session.sourceLayout
        let geometry = planeRenderer.visualGeometry(for: layout)
        let visible = geometry.visibleItems(in: rect)
        if registeringVisibleCells, let visible {
            for item in visible.bounds where visible.contains(item) {
                let path = IndexPath(item: item, section: 0)
                if let cell = collectionView.cellForItem(at: path) as? Cell,
                   cell.superview != nil, cell.represents(tokenIndex: item) {
                    register(session: session, cell: cell, itemIndex: item)
                }
                if let cell = session.sourceOverscanCells[item],
                   cell.superview != nil, cell.represents(tokenIndex: item) {
                    register(session: session, cell: cell, itemIndex: item)
                }
            }
        }
        var entries = [Record]()
        for record in session.sourceRepresentations.records.values {
            guard record.cell.superview != nil, record.cell.represents(tokenIndex: record.itemIndex) else { continue }
            let live = record.isFrameTracked || !sourceRepresentationMatchesLayout(record, geometry: geometry)
            if live ? isVisible(record.cell, in: rect) : visible?.contains(record.itemIndex) == true {
                entries.append(record)
            }
        }
        if registeringVisibleCells { entries.sort { $0.order < $1.order } }
        return entries
    }

    private func sourceRepresentationMatchesLayout(
        _ representation: GridSourceRepresentationStore.Record,
        geometry: MobilePlayerBrowserVisualLayoutGeometry
    ) -> Bool {
        guard let collectionView,
              let superview = representation.cell.superview else {
            return false
        }
        guard let expectedFrame = geometry.itemFrame(
            at: representation.itemIndex
        ) else {
            return false
        }
        let cell = representation.cell
        let untransformedFrame = CGRect(
            x: cell.center.x - cell.bounds.width / 2,
            y: cell.center.y - cell.bounds.height / 2,
            width: cell.bounds.width,
            height: cell.bounds.height
        )
        let actualFrame = superview === collectionView
            ? untransformedFrame
            : superview.convert(untransformedFrame, to: collectionView)
        let epsilon: CGFloat = 0.001
        return abs(actualFrame.minX - expectedFrame.minX) <= epsilon
            && abs(actualFrame.minY - expectedFrame.minY) <= epsilon
            && abs(actualFrame.width - expectedFrame.width) <= epsilon
            && abs(actualFrame.height - expectedFrame.height) <= epsilon
    }

    func sourceRepresentation(
        session: Session,
        id: ObjectIdentifier,
        itemIndex: Int
    ) -> Cell? {
        if let representation = session.sourceRepresentations.records[id],
           representation.itemIndex == itemIndex,
           representation.cell.superview != nil,
           representation.cell.represents(tokenIndex: itemIndex) {
            return representation.cell
        }
        return sourceCells(session: session, at: itemIndex).first {
            ObjectIdentifier($0) == id && $0.represents(tokenIndex: itemIndex)
        }
    }

    func viewportSourceCells(
        session: Session
    ) -> [Record] {
        guard let collectionView, let viewportView else { return [] }
        return sourceCells(
            session: session,
            intersecting: collectionView.convert(
                viewportView.bounds,
                from: viewportView
            )
        )
    }

    var visibleBrowserCells: [Cell] {
        collectionView?.visibleCells.compactMap {
            $0 as? Cell
        } ?? []
    }

    func managedCell(
        session: Session,
        representationID: ObjectIdentifier,
        tokenIndex: Int
    ) -> Cell? {
        if let cell = sourceRepresentation(
            session: session,
            id: representationID,
            itemIndex: tokenIndex
        ) {
            return cell
        }
        guard let phantom = session.phantomCells[tokenIndex],
              ObjectIdentifier(phantom) == representationID,
              phantom.represents(tokenIndex: tokenIndex) else {
            return nil
        }
        return phantom
    }
}
