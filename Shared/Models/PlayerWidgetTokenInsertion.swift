// ∅ 2026 lil org

import Foundation
import PlayerMediaCache
import PlayerSync
import PlayerPlayback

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

    var windowInsertion: PlayerMediaWindowBuilder.Insertion {
        .init(insertedIndex: insertedTokenIndex, anchorIndex: anchorTokenIndex)
    }

    func tokenIndex(for pagePosition: PlayerPagePosition) -> Int? {
        windowInsertion.tokenIndex(for: pagePosition.position)
    }

    func pagePosition(forTokenIndex tokenIndex: Int) -> PlayerPagePosition {
        PlayerPagePosition(position: windowInsertion.page(for: tokenIndex))
    }
}
