// ∅ 2026 lil org

import PlayerPlayback
import PlayerSync

nonisolated struct PlayerWidgetTokenInsertion: Hashable, Sendable {
    let insertedToken: GeneratedToken
    let insertedTokenIndex: Int
    let anchorProgress: PlayerViewingPosition
    let isAnchorProgressResolved: Bool

    var automaticAnchorProgress: PlayerViewingPosition? {
        isAnchorProgressResolved ? anchorProgress : nil
    }

    var collectionId: String { anchorProgress.collectionId }
    var anchorTokenIndex: Int { anchorProgress.tokenIndex }

    var order: PlayerPageOrder {
        PlayerPageOrder(anchorIndex: anchorTokenIndex, insertedIndex: insertedTokenIndex)
    }
}
