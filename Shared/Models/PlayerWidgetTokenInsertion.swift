// ∅ 2026 lil org

import Foundation
import PlayerSync

nonisolated struct PlayerWidgetTokenInsertion: Hashable, Sendable {
    let insertedToken: GeneratedToken
    let insertedTokenIndex: Int
    let anchorProgress: PlayerViewingPosition
    let isAnchorProgressResolved: Bool

    var automaticAnchorProgress: PlayerViewingPosition? {
        isAnchorProgressResolved ? anchorProgress : nil
    }

    var collectionId: String {
        anchorProgress.collectionId
    }

    var anchorTokenIndex: Int {
        anchorProgress.tokenIndex
    }

    func tokenIndex(for pagePosition: PlayerPagePosition) -> Int? {
        if pagePosition.position == 0 {
            return insertedTokenIndex
        }
        return tokenIndex(adjacentToInsertedTokenBy: pagePosition.position)
    }

    func pagePosition(forTokenIndex tokenIndex: Int) -> PlayerPagePosition {
        if tokenIndex < anchorTokenIndex {
            return PlayerPagePosition(position: tokenIndex - anchorTokenIndex)
        }
        return PlayerPagePosition(position: tokenIndex - anchorTokenIndex + 1)
    }

    func tokenIndex(adjacentToInsertedTokenBy offset: Int) -> Int? {
        let relativeIndex = offset < 0 ? offset : offset - 1
        let (tokenIndex, overflow) = anchorTokenIndex.addingReportingOverflow(relativeIndex)
        return overflow ? nil : tokenIndex
    }
}
