// ∅ 2026 lil org

import AVFoundation
import CoreGraphics
import Foundation
import PlayerCatalog
import PlayerMedia
import PlayerPlayback
import PlayerSync

nonisolated struct PlayerBackgroundColorComponents: Sendable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    private init(red: CGFloat, green: CGFloat, blue: CGFloat) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init?(string: String) {
        let normalized = string.trimmingCharacters(in: .whitespacesAndNewlines)
        switch normalized.lowercased() {
        case "black":
            self.init(red: 0, green: 0, blue: 0)
            return
        case "white":
            self.init(red: 1, green: 1, blue: 1)
            return
        default:
            break
        }

        var hex = normalized
        if hex.hasPrefix("#") {
            hex.removeFirst()
        } else if hex.lowercased().hasPrefix("0x") {
            hex.removeFirst(2)
        }

        if hex.count == 3 {
            hex = hex.map { "\($0)\($0)" }.joined()
        }

        guard hex.count == 6, let value = UInt32(hex, radix: 16) else {
            return nil
        }

        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255
        )
    }
}

nonisolated struct CollectionCatalogItem: Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let coverAssetName: String
    let hasCover: Bool

    init(item: SuggestedItem) {
        id = item.id
        name = item.name
        coverAssetName = item.resourceName
        hasCover = item.hasCover != false
    }
}

typealias PreparedCollection = SuggestedItemsService.PreparedCollection

typealias CollectionCatalogDownloadableMediaPurpose = PlayerMediaDescriptor.Purpose
typealias CollectionCatalogDownloadableMediaDescriptor = PlayerMediaDescriptor

nonisolated extension PlayerMediaDescriptor {
    var nativeMetalCardRenderKind: NativeMetalCardRenderKind? {
        guard purpose == .primary else { return nil }
        return NativeMetalCardRenderKind(collectionId: collectionId)
    }

    var usesNativeMetalCardPresentation: Bool {
        NativeMetalCardRenderKind(collectionId: collectionId) != nil
    }
}

nonisolated enum CollectionCatalog {
    static let allItems: [CollectionCatalogItem] = {
        dedupedItems(
            generativeItemsForGrid
                + downloadableItemsForGrid
        )
        .filter { SuggestedItemsService.isCollectionAvailableOnCurrentPlatform(id: $0.id) }
        .filter { !TokenGenerator.isCollectionDisabledOnCurrentPlatform(id: $0.id) }
        .map { CollectionCatalogItem(item: $0) }
    }()

    enum PreparationFailure: Error {
        case unknownCollection
        case notCached
    }

    struct Repair: Sendable {
        let failed: PreparedCollection
        let canOpen: @Sendable (Source) async -> Bool
    }

    @discardableResult
    @concurrent
    static func prepareCollection(
        collectionId: String,
        allowsDownloads: Bool = true,
        repair: Repair? = nil,
        cache: PersistentCollectionTokenCache = .shared
    ) async throws -> PreparedCollection? {
        try Task.checkCancellation()
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId) else {
            throw PreparationFailure.unknownCollection
        }
        guard let expectedCount = item.manifestTokenCount else { return nil }
        if let prepared = SuggestedItemsService.preparedCollection(id: item.id) {
            guard allowsDownloads, let repair, prepared === repair.failed else { return prepared }
            if await repair.canOpen(Source(id: item.id, preparedCollection: prepared)) { return prepared }
            try Task.checkCancellation()
        }
        let resource = PersistentCollectionTokenCache.Resource(name: item.resourceName, expectedCount: expectedCount)
        let manifest: CompactTokenManifest
        if !allowsDownloads {
            guard let cached = try await cache.cachedManifest(for: resource) else {
                throw PreparationFailure.notCached
            }
            manifest = cached
        } else if let repair, repair.failed.item.id == item.id {
            manifest = try await cache.repairManifest(for: resource) { candidate in
                let prepared = PreparedCollection(item: item, tokens: CollectionTokens(manifest: candidate))
                return await repair.canOpen(Source(id: item.id, preparedCollection: prepared))
            }
        } else {
            manifest = try await cache.manifest(for: resource)
        }
        try Task.checkCancellation()
        return SuggestedItemsService.installTokens(CollectionTokens(manifest: manifest), for: item, replacing: repair?.failed)
    }

    @discardableResult
    static func installPreparedTokens(_ data: Data, collectionId: String) throws -> PreparedCollection {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId) else {
            throw PreparationFailure.unknownCollection
        }
        return try SuggestedItemsService.installTokens(CollectionTokens(data: data), for: item)
    }

#if DEBUG
    static func resetPreparedCollectionForTesting(collectionId: String) {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId) else { return }
        SuggestedItemsService.removePreparedTokens(collectionId: item.id)
    }
#endif

    nonisolated struct Source: Hashable, Sendable {
        let id: String
        let preparedCollection: PreparedCollection?
        private let downloadable: DownloadableCollectionIndexItem?
        let tokenCount: Int

        init(id: String, preparedCollection: PreparedCollection? = nil) {
            self.id = id
            self.preparedCollection = SuggestedItemsService.preparedCollection(id: id, preferring: preparedCollection)
            downloadable = DownloadableCollectionService.collection(id: id)
            if let downloadable {
                tokenCount = self.preparedCollection?.downloadableIndex.tokens.count ?? downloadable.tokenCount
            } else if let prepared = self.preparedCollection, prepared.item.manifestTokenCount != nil,
                      TokenGenerator.canGenerate(id: id) {
                tokenCount = prepared.sourceIndex.tokens.count
            } else {
                tokenCount = TokenGenerator.tokenCount(specificCollectionId: id)
            }
        }

        var isPreparedForPlayback: Bool {
            tokenCount > 0 && (preparedCollection != nil || TokenGenerator.isRangedNativeCollection(id))
        }

        var hasMediaDescriptors: Bool {
            downloadable != nil || CollectionCatalog.isDescriptorBackedNativeCollection(id)
        }

        func tokenIndex(for tokenId: String) -> Int? {
            guard isPreparedForPlayback else { return nil }
            if downloadable != nil {
                return preparedCollection?.downloadableIndex.index(for: tokenId)
            }
            return TokenGenerator.tokenIndex(specificCollectionId: id, tokenId: tokenId, preparedCollection: preparedCollection)
        }

        func widgetTokenIndex(for tokenId: String) -> Int? {
            guard let preparedCollection else { return tokenIndex(for: tokenId) }
            let index = downloadable == nil ? preparedCollection.sourceIndex : preparedCollection.downloadableIndex
            return index.firstIndex(for: tokenId, where: canGenerateToken(at:))
        }

        func generateToken(at index: Int) -> GeneratedToken? {
            guard isPreparedForPlayback else { return nil }
            if let downloadable {
                guard let token = preparedCollection?.downloadableIndex.token(at: index) else { return nil }
                return DownloadableCollectionService.generateToken(collection: downloadable, token: token, tokenIndex: index)
            }
            return TokenGenerator.generateToken(specificCollectionId: id, tokenIndex: index, preparedCollection: preparedCollection)
        }

        func mediaDescriptor(at index: Int) -> CollectionCatalogDownloadableMediaDescriptor? {
            if let downloadable {
                guard let token = preparedCollection?.downloadableIndex.token(at: index) else { return nil }
                return DownloadableCollectionService.mediaDescriptor(collection: downloadable, token: token, tokenIndex: index)
            }
            return CollectionCatalog.descriptorBackedNativeMediaDescriptor(specificCollectionId: id, tokenIndex: index)
        }

        func canGenerateToken(at index: Int) -> Bool {
            guard isPreparedForPlayback, (0..<tokenCount).contains(index) else { return false }
            if downloadable != nil { return mediaDescriptor(at: index) != nil }
            return TokenGenerator.canGenerate(id: id, tokenIndex: index, preparedCollection: preparedCollection)
        }

        func firstPlayableTokenIndex(upTo playableIndex: Int) -> Int {
            (0..<playableIndex).first(where: canGenerateToken(at:)) ?? playableIndex
        }

        func context(for token: GeneratedToken) -> PlayerTokenContext? {
            guard !id.isEmpty, token.fullCollectionId == id, !token.id.isEmpty,
                  let index = token.tokenIndex ?? tokenIndex(for: token.id),
                  (0..<tokenCount).contains(index) else { return nil }
            return PlayerTokenContext(collectionId: id, tokenIndex: index, tokenCount: tokenCount)
        }

        func restorationResolution(tokenId: String?, tokenIndex: Int?) -> PlayerCollectionRestorationResolution {
            PlayerCollectionScrollPolicy.restorationResolution(
                savedIndex: tokenIndex,
                tokenIdIndex: tokenId.flatMap { self.tokenIndex(for: $0) },
                itemCount: tokenCount,
                hasRequestedPosition: tokenId != nil || tokenIndex != nil,
                isIndexAvailable: canGenerateToken
            )
        }

#if os(macOS)
        func tokenIdentity(at index: Int) -> (collectionName: String, tokenId: String)? {
            guard canGenerateToken(at: index) else { return nil }
            if let downloadable {
                guard let token = preparedCollection?.downloadableIndex.token(at: index) else { return nil }
                return (downloadable.name, token.id)
            }
            return TokenGenerator.tokenIdentity(specificCollectionId: id, tokenIndex: index, preparedCollection: preparedCollection)
        }
#endif
    }

    static func tokenCount(specificCollectionId: String) -> Int {
        Source(id: specificCollectionId).tokenCount
    }

    static func canOpenCollection(specificCollectionId: String) -> Bool {
        guard SuggestedItemsService.isCollectionAvailableOnCurrentPlatform(id: specificCollectionId) else { return false }
        if let tokenCount = DownloadableCollectionService.collection(id: specificCollectionId)?.tokenCount {
            return tokenCount > 0
        }
        return TokenGenerator.canGenerate(id: specificCollectionId)
    }

    static func isDownloadableCollection(specificCollectionId: String) -> Bool {
        DownloadableCollectionService.hasCollection(id: specificCollectionId)
    }

    static func tokenIndex(specificCollectionId: String, tokenId: String) -> Int? {
        Source(id: specificCollectionId).tokenIndex(for: tokenId)
    }

    static func tokenContext(for token: GeneratedToken) -> PlayerTokenContext? {
        Source(id: token.fullCollectionId).context(for: token)
    }

    static func widgetTokenInsertion(
        collectionId: String,
        widgetTokenId: String,
        progress: PlayerViewingProgress?
    ) -> PlayerWidgetTokenInsertion? {
        widgetTokenInsertion(source: Source(id: collectionId), widgetTokenId: widgetTokenId, progress: progress)
    }

    static func widgetTokenInsertion(
        source: Source, widgetTokenId: String, progress: PlayerViewingProgress?
    ) -> PlayerWidgetTokenInsertion? {
        let collectionId = source.id
        guard allItems.contains(where: { $0.id == collectionId }),
              let insertedTokenIndex = source.widgetTokenIndex(for: widgetTokenId),
              let insertedToken = source.generateToken(at: insertedTokenIndex) else {
            return nil
        }

        let tokenCount = source.tokenCount
        guard tokenCount > 0 else { return nil }

        let matchingProgress = progress.flatMap {
            $0.collectionId == collectionId ? $0 : nil
        }
        let anchorResolution = source.restorationResolution(
            tokenId: matchingProgress?.tokenId,
            tokenIndex: matchingProgress?.tokenIndex
        )
        let anchorTokenIndex = anchorResolution.tokenIndex
            ?? source.firstPlayableTokenIndex(upTo: insertedTokenIndex)

        guard let anchorToken = source.generateToken(at: anchorTokenIndex) else {
            return nil
        }

        let anchorProgress = PlayerViewingPosition(
            collectionId: collectionId,
            collectionName: anchorToken.collectionName,
            tokenId: anchorToken.id,
            tokenIndex: anchorTokenIndex,
            tokenCount: tokenCount,
            hasViewedToEnd: matchingProgress?.hasBeenViewedToEnd == true
        )

        return PlayerWidgetTokenInsertion(
            insertedToken: insertedToken,
            insertedTokenIndex: insertedTokenIndex,
            anchorProgress: anchorProgress,
            isAnchorProgressResolved: matchingProgress == nil || anchorResolution.didResolveRequestedPosition
        )
    }

    static func generateToken(
        specificCollectionId: String, tokenIndex: Int, preparedCollection: PreparedCollection? = nil
    ) -> GeneratedToken? {
        Source(id: specificCollectionId, preparedCollection: preparedCollection).generateToken(at: tokenIndex)
    }

    static func collectionWebURL(specificCollectionId: String) -> URL? {
        if let collectionWebURLString = SuggestedItemsService.item(
            id: specificCollectionId
        )?.collectionWebURL,
           let collectionWebURL = URL(string: collectionWebURLString) {
            return collectionWebURL
        }
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.collectionWebURL(collectionId: specificCollectionId)
        }
        return TokenGenerator.collectionWebURL(specificCollectionId: specificCollectionId)
    }

    static func canGenerateToken(
        specificCollectionId: String, tokenIndex: Int, preparedCollection: PreparedCollection? = nil
    ) -> Bool {
        Source(id: specificCollectionId, preparedCollection: preparedCollection).canGenerateToken(at: tokenIndex)
    }

    static func downloadableMediaDescriptor(
        specificCollectionId: String, tokenIndex: Int, preparedCollection: PreparedCollection? = nil
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        Source(id: specificCollectionId, preparedCollection: preparedCollection).mediaDescriptor(at: tokenIndex)
    }

    static func collectionBrowseMidImagesAvailable(
        specificCollectionId: String
    ) -> Bool {
        DownloadableCollectionService.hasMid(collectionId: specificCollectionId)
    }

    static func collectionBrowseAspectRatioProfile(
        specificCollectionId: String, preparedCollection: PreparedCollection? = nil
    ) -> AspectRatioProfile? {
        if let collection = DownloadableCollectionService.collection(id: specificCollectionId) {
            let source = Source(id: specificCollectionId, preparedCollection: preparedCollection)
            if let index = source.preparedCollection?.downloadableIndex { return index.aspectRatioProfile }
            return CollectionTokenMetadata.aspectRatioProfile(
                count: collection.tokenCount,
                isUniform: collection.hasUniformAspectRatio,
                defaultAspectRatio: collection.aspectRatio
            ) { nil }
        }
        if let profile = TokenGenerator.aspectRatioProfile(
            specificCollectionId: specificCollectionId, preparedCollection: preparedCollection
        ) {
            return profile
        }
#if os(iOS) || os(macOS)
        if let renderKind = NativeMetalCardRenderKind(collectionId: specificCollectionId) {
            return .uniform(AspectRatio(
                width: Int(renderKind.staticImageSize.width),
                height: Int(renderKind.staticImageSize.height)
            ))
        }
#endif
        return nil
    }

    static func downloadableMediaDescriptor(for context: PlayerTokenContext?) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard let context else { return nil }
        return downloadableMediaDescriptor(
            specificCollectionId: context.collectionId,
            tokenIndex: context.tokenIndex
        )
    }

    static func playerBackgroundColor(specificCollectionId: String) -> String? {
        SuggestedItemsService.item(id: specificCollectionId)?.playerBackgroundColor
    }

    private static func isDescriptorBackedNativeCollection(_ specificCollectionId: String) -> Bool {
#if os(iOS)
        return NativeMetalCardRenderKind(collectionId: specificCollectionId) != nil
#else
        return false
#endif
    }

    private static func descriptorBackedNativeMediaDescriptor(
        specificCollectionId: String,
        tokenIndex: Int
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
#if os(iOS)
        guard let renderKind = NativeMetalCardRenderKind(collectionId: specificCollectionId) else {
            return nil
        }
        return nativeMetalCardStaticMediaDescriptor(renderKind: renderKind, tokenIndex: tokenIndex)
#else
        return nil
#endif
    }

#if os(iOS) || os(macOS)
    static func nativeMetalCardStaticMediaDescriptor(
        renderKind: NativeMetalCardRenderKind,
        tokenIndex: Int
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard tokenIndex >= 0,
              tokenIndex < renderKind.tokenCount else {
            return nil
        }

        let tokenID = tokenIndex + 1
        guard let url = renderKind.staticImageURL(tokenID: tokenID) else {
            return nil
        }
        return CollectionCatalogDownloadableMediaDescriptor(
            collectionId: renderKind.collectionId,
            tokenId: String(tokenID),
            tokenIndex: tokenIndex,
            media: .staticImage(url: url, fileExtension: renderKind.staticImageFileExtension),
            aspectRatio: AspectRatio(
                width: Int(renderKind.staticImageSize.width),
                height: Int(renderKind.staticImageSize.height)
            )
        )
    }
#endif

    private static func dedupedItems(_ items: [SuggestedItem]) -> [SuggestedItem] {
        var seenIds = Set<String>()
        return items.filter { item in
            guard !seenIds.contains(item.id) else { return false }
            seenIds.insert(item.id)
            return true
        }
    }

    private static let generativeItemsForGrid = TokenGenerator.allGenerativeSuggestedItems.filter {
        !$0.isSolanaCollection && !$0.isTezosCollection
    }

    private static let downloadableItemsForGrid = SuggestedItemsService.allDownloadableCollectionItems.filter {
        $0.tokenCount != nil || TokenGenerator.canGenerate(id: $0.id)
    }
}

nonisolated struct DownloadableCollectionIndexItem: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let address: String
    let chain: Chain
    let network: Network
    let tokenCount: Int
    let hasUniformAspectRatio: Bool
    let webURL: URL?
    let urlPrefix: String?
    let aspectRatio: AspectRatio?
    let hasMid: Bool

    init?(item: SuggestedItem) {
        guard item.isDownloadableCollection,
              let tokenCount = item.tokenCount,
              let hasUniformAspectRatio = item.hasUniformAspectRatio else {
            return nil
        }
        id = item.id
        name = item.name
        address = item.address
        chain = item.chain
        network = item.network
        self.tokenCount = tokenCount
        self.hasUniformAspectRatio = hasUniformAspectRatio
        webURL = item.webURL.flatMap(URL.init(string:))
        urlPrefix = item.urlPrefix
        aspectRatio = item.aspectRatio
        hasMid = item.hasMid ?? true
    }
}

nonisolated private enum DownloadableCollectionService {
    private static let collectionAddressOnlyBlockExplorerAddresses: Set<String> = [
        "0xc2276a4a03e7c2e2fa122692b07a870eff43cf51",
    ]
    private static let index = loadIndex()

    static func hasCollection(id: String) -> Bool {
        index.collectionById[id] != nil
    }

    static func hasMid(collectionId: String) -> Bool {
        index.collectionById[collectionId]?.hasMid ?? true
    }

    static func collection(id: String) -> DownloadableCollectionIndexItem? {
        index.collectionById[id]
    }

    static func generateToken(
        collection: DownloadableCollectionIndexItem, token: CollectionTokens.Item, tokenIndex: Int
    ) -> GeneratedToken? {
        guard let descriptor = mediaDescriptor(collection: collection, token: token, tokenIndex: tokenIndex) else {
            return nil
        }

        let displayTokenId = Self.displayTokenId(
            chain: collection.chain,
            token: token,
            tokenIndex: tokenIndex
        )
        let webURL = Self.webURL(collection: collection, tokenId: token.id)

        return GeneratedToken(
            fullCollectionId: collection.id,
            collectionName: collection.name,
            address: collection.address,
            id: token.id,
            tokenIndex: tokenIndex,
            content: .downloadable(descriptor),
            displayName: token.name ?? "\(collection.name) \(displayTokenId)",
            displayTokenId: displayTokenId,
            url: webURL
        )
    }

    static func mediaDescriptor(
        collection: DownloadableCollectionIndexItem,
        token: CollectionTokens.Item,
        tokenIndex: Int
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard let media = token.resolvedMedia(collection: collection) else {
            return nil
        }

        return CollectionCatalogDownloadableMediaDescriptor(
            collectionId: collection.id,
            tokenId: token.id,
            tokenIndex: tokenIndex,
            media: media,
            aspectRatio: token.resolvedAspectRatio(collection: collection)
        )
    }

    private static func displayTokenId(
        chain: Chain,
        token: CollectionTokens.Item,
        tokenIndex: Int
    ) -> String {
        if chain == .solana {
            return "#\(tokenIndex + 1)"
        }
        return "#\(token.id)"
    }

    static func collectionWebURL(collectionId: String) -> URL? {
        guard let collection = index.collectionById[collectionId] else { return nil }
        if collection.chain == .solana {
            return URL(string: "https://explorer.solana.com/address/\(collection.address)")
        }
        return NftGallery.blockExplorer.url(
            network: collection.network,
            chain: collection.chain,
            collectionAddress: collection.address,
            tokenId: nil
        )
    }

    private static func webURL(collection: DownloadableCollectionIndexItem, tokenId: String) -> URL? {
        if collection.chain == .ethereum, let webURL = collection.webURL {
            return webURL
        }
        if collection.chain == .solana {
            let address = tokenId.hasPrefix("unminted-") ? collection.address : tokenId
            return URL(string: "https://explorer.solana.com/address/\(address)")
        }
        if collection.chain == .tezos {
            return URL(string: "https://tzkt.io/\(collection.address)/tokens/\(tokenId)")
        }
        let blockExplorerTokenId = collectionAddressOnlyBlockExplorerAddresses.contains(collection.address.lowercased())
            ? nil
            : tokenId
        return NftGallery.blockExplorer.url(
            network: collection.network,
            chain: collection.chain,
            collectionAddress: collection.address,
            tokenId: blockExplorerTokenId
        )
    }

    private static func loadIndex() -> DownloadableCollectionsIndex {
        DownloadableCollectionsIndex(
            collections: SuggestedItemsService.allDownloadableCollectionItems.compactMap(DownloadableCollectionIndexItem.init(item:))
        )
    }


}

nonisolated private struct DownloadableCollectionsIndex: Sendable {
    let collectionById: [String: DownloadableCollectionIndexItem]

    init(collections: [DownloadableCollectionIndexItem]) {
        collectionById = Dictionary(uniqueKeysWithValues: collections.map { ($0.id, $0) })
    }
}

nonisolated extension CollectionTokens.Item {
    func resolvedAspectRatio(collection: DownloadableCollectionIndexItem) -> AspectRatio? {
        aspectRatio ?? collection.aspectRatio
    }

    func resolvedURLString(collection: DownloadableCollectionIndexItem) -> String? {
        if let urlSuffix {
            return (collection.urlPrefix ?? "") + urlSuffix
        }
        return nil
    }

    func resolvedFileExtension(collection: DownloadableCollectionIndexItem) -> String? {
        guard let url = resolvedURLString(collection: collection) else { return nil }
        return ArtworkMediaResolver.resolve(url)?.fileExtension
    }

    func resolvedMedia(collection: DownloadableCollectionIndexItem) -> GeneratedTokenMedia? {
        guard let urlString = resolvedURLString(collection: collection),
              let resolved = ArtworkMediaResolver.resolveDownloadable(urlString),
              let fileExtension = resolved.fileExtension,
              let kind = resolved.kind else {
            return nil
        }

        switch kind {
        case .animatedImage:
            return .animatedImage(url: resolved.url, fileExtension: fileExtension)
        case .video:
            return .video(url: resolved.url, fileExtension: fileExtension)
        case .html:
            return .html(url: resolved.url, fileExtension: fileExtension)
        case .staticImage:
            return .staticImage(url: resolved.url, fileExtension: fileExtension)
        }
    }
}

nonisolated enum DownloadableMediaVideoLayout {
    @concurrent
    static func displaySize(at fileURL: URL) async -> CGSize? {
        let asset = AVURLAsset(url: fileURL)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (naturalSize, preferredTransform) = try? await track.load(
                .naturalSize,
                .preferredTransform
              ) else {
            return nil
        }

        let transformedSize = naturalSize.applying(preferredTransform)
        let size = CGSize(
            width: abs(transformedSize.width),
            height: abs(transformedSize.height)
        )
        guard size.width > 0, size.height > 0 else { return nil }
        return size
    }
}
