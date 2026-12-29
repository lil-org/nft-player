// ∅ 2026 lil org

import Foundation
import PlayerCatalog

nonisolated struct GenerativeArtwork: Hashable, Sendable {
    let collectionId: String
    let tokenId: String
    let tokenIndex: Int
    let sha256: String
    let token: CollectionTokens.Item?

    init(collectionId: String, tokenId: String, tokenIndex: Int, sha256: String) {
        self.collectionId = collectionId
        self.tokenId = tokenId
        self.tokenIndex = tokenIndex
        self.sha256 = sha256
        token = nil
    }

    fileprivate init(item: SuggestedItem, token: CollectionTokens.Item, tokenIndex: Int, sha256: String) {
        collectionId = item.id
        tokenId = token.id
        self.tokenIndex = tokenIndex
        self.sha256 = sha256
        self.token = token.resolvingAspectRatio(default: item.aspectRatio)
    }
}

nonisolated enum TokenGenerator {
    
    private static let cardNft2NativeCollection = RangedNativeCollection(
        collectionId: NativeMetalCardRenderKind.cardNft2.collectionId,
        tokenCount: { cardNft2RangedTokenCount },
        tokenAtIndex: { cardNft2Token(at: $0) }
    )
    private static let rangedNativeCollectionsById: [String: RangedNativeCollection] = [
        cardNft2NativeCollection.collectionId: cardNft2NativeCollection
    ]
    private static let nativeRendererCollectionIds = Set(NativeMetalCardRenderKind.allCases.map(\.collectionId))

    private struct RangedNativeCollection: Sendable {
        let collectionId: String
        let tokenCount: @Sendable () -> Int
        let tokenAtIndex: @Sendable (Int) -> CollectionTokens.Item?

        var count: Int {
            tokenCount()
        }

        func token(at tokenIndex: Int) -> CollectionTokens.Item? {
            guard tokenIndex >= 0,
                  tokenIndex < count else { return nil }
            return tokenAtIndex(tokenIndex)
        }

        func tokenIndex(for tokenId: String) -> Int? {
            guard let tokenID = Int(tokenId),
                  tokenID >= 1,
                  tokenID <= count else { return nil }
            return tokenID - 1
        }
    }

    private static let generativeCollectionIds: Set<String> = {
        Set(SuggestedItemsService.allItems.compactMap { item in
            guard let metadata = item.script,
                  !isCollectionDisabledOnCurrentPlatform(id: item.id),
                  metadata.kind.isNativeRenderer || item.scriptDependency != nil else {
                return nil
            }
            return item.id
        })
    }()

    static func canGenerate(id: String) -> Bool {
        return generativeCollectionIds.contains(id)
    }

    static func canGenerate(id: String, tokenIndex: Int, preparedCollection: PreparedCollection?) -> Bool {
        tokenSource(specificCollectionId: id, tokenIndex: tokenIndex, preparedCollection: preparedCollection) != nil
    }

    static func isWebGenerativeCollection(id: String) -> Bool {
        guard canGenerate(id: id),
              let metadata = SuggestedItemsService.item(id: id)?.script else {
            return false
        }
        return !metadata.kind.isNativeRenderer
    }

    static func webGenerativeToken(
        specificCollectionId: String,
        tokenIndex: Int,
        preparedCollection: PreparedCollection? = nil
    ) -> CollectionTokens.Item? {
        guard isWebGenerativeCollection(id: specificCollectionId),
              let source = tokenSource(
                specificCollectionId: specificCollectionId,
                tokenIndex: tokenIndex,
                preparedCollection: preparedCollection
              ) else {
            return nil
        }
        return source.token.resolvingAspectRatio(default: source.item.aspectRatio)
    }

    static func aspectRatioProfile(
        specificCollectionId: String,
        preparedCollection: PreparedCollection? = nil
    ) -> AspectRatioProfile? {
        guard !isRangedNativeCollection(specificCollectionId),
              let item = generativeItem(specificCollectionId: specificCollectionId),
              let count = item.manifestTokenCount,
              let isUniform = item.hasUniformAspectRatio else { return nil }
        return CollectionTokenMetadata.aspectRatioProfile(
            count: count,
            isUniform: isUniform,
            defaultAspectRatio: item.aspectRatio
        ) {
            collectionData(
                specificCollectionId: specificCollectionId,
                preparedCollection: preparedCollection
            )?.sourceIndex.aspectRatioProfile
        }
    }

    static func needsArtworkPreparation(collectionId: String) -> Bool {
        isWebGenerativeCollection(id: collectionId)
    }

    static func usesArtBlocksRenderer(collectionId: String) -> Bool {
        guard canGenerate(id: collectionId) else { return false }
        return SuggestedItemsService.item(id: collectionId)?.script?.renderingProfile == .artBlocks
    }

    static func isCollectionDisabledOnCurrentPlatform(id: String) -> Bool {
        !SuggestedItemsService.isCollectionAvailableOnCurrentPlatform(id: id)
            || !CollectionPlatformAvailability.isRendererAvailable(
                collectionId: id,
                isNative: nativeRendererCollectionIds.contains(id)
            )
    }

    static let allGenerativeSuggestedItems = SuggestedItemsService.visibleItems.filter {
        canGenerate(id: $0.id)
    }
    
    static func tokenCount(specificCollectionId: String) -> Int {
        if isRangedNativeCollection(specificCollectionId) {
            return activeRangedNativeCollection(specificCollectionId: specificCollectionId)?.count ?? 0
        }
        return generativeItem(specificCollectionId: specificCollectionId)?.manifestTokenCount ?? 0
    }

    static func tokenIndex(
        specificCollectionId: String,
        tokenId: String,
        preparedCollection: PreparedCollection? = nil
    ) -> Int? {
        if isRangedNativeCollection(specificCollectionId) {
            guard let collection = activeRangedNativeCollection(specificCollectionId: specificCollectionId) else { return nil }
            return collection.tokenIndex(for: tokenId)
        }
        return collectionData(
            specificCollectionId: specificCollectionId,
            preparedCollection: preparedCollection
        )?.sourceIndex.index(for: tokenId)
    }

#if os(macOS)
    static func tokenIdentity(
        specificCollectionId: String,
        tokenIndex: Int,
        preparedCollection: PreparedCollection? = nil
    ) -> (collectionName: String, tokenId: String)? {
        guard let source = tokenSource(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex,
            preparedCollection: preparedCollection
        ) else {
            return nil
        }
        return (source.item.name, source.token.id)
    }
#endif

    static func generateToken(
        specificCollectionId: String,
        tokenIndex: Int,
        preparedCollection: PreparedCollection? = nil
    ) -> GeneratedToken? {
        guard let source = tokenSource(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex,
            preparedCollection: preparedCollection
        ) else {
            return nil
        }
        return generateToken(source.token, item: source.item, tokenIndex: tokenIndex)
    }

    static func collectionWebURL(specificCollectionId: String) -> URL? {
        guard let item = generativeItem(specificCollectionId: specificCollectionId) else { return nil }
        if item.chain == .solana {
            return URL(string: "https://explorer.solana.com/address/\(item.address)")
        }
        return NftGallery.blockExplorer.url(network: item.network, chain: .ethereum, collectionAddress: item.address, tokenId: nil)
    }

    static func isRangedNativeCollection(_ specificCollectionId: String) -> Bool {
        rangedNativeCollectionsById[specificCollectionId] != nil
    }

    private static func activeRangedNativeCollection(specificCollectionId: String) -> RangedNativeCollection? {
        guard let collection = rangedNativeCollectionsById[specificCollectionId],
              collection.count > 0,
              canGenerate(id: specificCollectionId) else { return nil }
        return collection
    }

    private static func tokenSource(
        specificCollectionId: String,
        tokenIndex: Int,
        preparedCollection: PreparedCollection?
    ) -> (token: CollectionTokens.Item, item: SuggestedItem)? {
        if isRangedNativeCollection(specificCollectionId) {
            guard let collection = activeRangedNativeCollection(
                specificCollectionId: specificCollectionId
            ),
                  let item = generativeItem(specificCollectionId: specificCollectionId),
                  let token = collection.token(at: tokenIndex) else {
                return nil
            }
            return (token, item)
        }

        guard let collectionData = collectionData(
            specificCollectionId: specificCollectionId,
            preparedCollection: preparedCollection
        ),
              let token = collectionData.sourceIndex.token(at: tokenIndex),
              let script = collectionData.item.script,
              script.kind.isNativeRenderer || token.webGenerativeHash != nil else {
            return nil
        }
        return (token, collectionData.item)
    }

    private static let cardNft2RangedTokenCount: Int = {
#if os(visionOS) || os(tvOS)
        return 0
#else
        return CardNft2CardMetadata.tokenCount
#endif
    }()

    private static func cardNft2Token(at tokenIndex: Int) -> CollectionTokens.Item? {
        guard tokenIndex >= 0,
              tokenIndex < cardNft2RangedTokenCount else { return nil }
        return CollectionTokens.Item(id: String(tokenIndex + 1), name: nil, hash: nil)
    }

    private static func collectionData(
        specificCollectionId: String,
        preparedCollection: PreparedCollection?
    ) -> PreparedCollection? {
        guard canGenerate(id: specificCollectionId) else { return nil }
        return SuggestedItemsService.preparedCollection(id: specificCollectionId, preferring: preparedCollection)
    }

    private static func generativeItem(specificCollectionId: String) -> SuggestedItem? {
        guard canGenerate(id: specificCollectionId) else { return nil }
        return SuggestedItemsService.item(id: specificCollectionId)
    }
    
    private static func generateToken(_ token: CollectionTokens.Item, item: SuggestedItem, tokenIndex: Int) -> GeneratedToken? {
        guard let metadata = item.script else { return nil }
        let content: GeneratedToken.Content
        if let kind = metadata.kind.nativeMetalCardRenderKind {
            content = .nativeCard(kind)
        } else {
            guard let sha256 = metadata.sha256 else { return nil }
            let artwork = GenerativeArtwork(item: item, token: token, tokenIndex: tokenIndex, sha256: sha256)
            content = .web(.generative(artwork))
        }
        let projectId = item.scriptProjectId
        let cleanId = (token.id.hasPrefix(projectId) && token.id != projectId) ? String(token.id.dropFirst(projectId.count).drop(while: { $0 == "0" })) : token.id
        let displayTokenId = "#" + (cleanId.isEmpty ? "0" : cleanId)
        let name = item.name + " " + displayTokenId
        
        return GeneratedToken(
            fullCollectionId: item.id,
            collectionName: item.name,
            address: item.address,
            id: token.id,
            tokenIndex: tokenIndex,
            content: content,
            displayName: name,
            displayTokenId: displayTokenId,
            url: webURL(item: item, token: token)
        )
    }

    private static func webURL(item: SuggestedItem, token: CollectionTokens.Item) -> URL? {
        if item.chain == .solana {
            return URL(string: "https://explorer.solana.com/address/\(item.address)")
        }

        return NftGallery.blockExplorer.url(network: item.network, chain: .ethereum, collectionAddress: item.address, tokenId: token.id)
    }
}
