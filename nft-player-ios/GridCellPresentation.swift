import UIKit
import PlayerPlayback

extension GridPlaneRenderer {
    func applySourceContentFade(
        session: GridRenderSession,
        representationID: ObjectIdentifier,
        cell: MobilePlayerCollectionBrowserCell,
        alpha: CGFloat,
        interruptingAnimation: Bool = false
    ) {
        let role = session.sourceRepresentations.role(for: representationID, coverage: session.sourceCoverage)
        applySourcePresentation(
            to: cell, role: role, visibleAlpha: alpha,
            interruptingAnimation: interruptingAnimation
        )
    }

    func registerCellFrameCorrection(
        session: GridRenderSession,
        cell: MobilePlayerCollectionBrowserCell,
        destinationItem: Int,
        plane: GridModePlaneContext,
        geometry: GridModeCellFrameCorrectionGeometry? = nil,
        defersStableTransform: Bool = false,
        defersPresentationUpdate: Bool = false
    ) {
        let id = ObjectIdentifier(cell)
        guard let record = session.sourceRepresentations.records[id],
              let geometry = geometry ?? cellFrameCorrectionGeometry(session: session, plane: plane),
              let correction = cellFrameCorrection(
                for: cell, destinationItem: destinationItem, geometry: geometry,
                settleProgress: session.lastSettleProgress
              ) else { return }

        let previous = record.geometry
        let changedRole: Bool
        if correction.destinationVisibilityProgress > 0, !record.tracksUnpreparedMargin {
            changedRole = previous.correction == nil
            session.addCellFrameCorrection(correction, for: cell)
            if !defersStableTransform, applyCellFrameCorrection(correction, to: cell, session: session, plane: plane) {
                session.hasCellFrameCorrectionTransforms = true
            }
        } else {
            if correction.destinationVisibilityProgress > 0 {
                session.releaseUnpreparedMarginCoverage(for: id)
            } else {
                session.holdSourceRepresentationForMargin(id)
            }
            changedRole = previous != record.geometry
            guard !defersStableTransform || changedRole else { return }
            if let scale = appliedPlaneScale(),
               let compensation = sourceSeamCompensation(session: session, plane: plane, appliedScale: scale) {
                applySeamCompensation(to: cell, compensation: compensation)
                session.hasSourceSeamCompensationTransforms = true
            } else {
                setTransform(.identity, on: cell)
            }
        }
        if !defersPresentationUpdate {
            applySourceContentFade(
                session: session, representationID: id, cell: cell, alpha: session.fade.target,
                interruptingAnimation: changedRole
            )
        }
    }

    func reconcileCellFrameCorrectionClassifications(
        session: GridRenderSession,
        plane: GridModePlaneContext,
        defersStableTransform: Bool,
        defersPresentationUpdate: Bool
    ) {
        let store = session.sourceRepresentations
        let ids = store.frameTrackedRepresentationIDs
        guard !ids.isEmpty, let geometry = cellFrameCorrectionGeometry(session: session, plane: plane) else { return }
        for id in ids {
            guard let record = store.records[id], record.cell.superview != nil,
                  record.cell.represents(tokenIndex: record.itemIndex),
                  let destination = session.destinationBySource[record.itemIndex] else { continue }
            registerCellFrameCorrection(
                session: session, cell: record.cell, destinationItem: destination, plane: plane,
                geometry: geometry, defersStableTransform: defersStableTransform,
                defersPresentationUpdate: defersPresentationUpdate
            )
        }
    }
}
