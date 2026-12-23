// ∅ 2026 lil org

import AVFoundation
import CoreGraphics
import Foundation
import os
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

nonisolated enum PlayerMediaPrefetchDirection: Hashable, Sendable {
    case forward, backward

    var adjacentOffset: Int {
        switch self {
        case .forward:
            return 1
        case .backward:
            return -1
        }
    }
}

nonisolated enum PlayerDownloadableMediaWindowLayout {
#if os(iOS)
    static let windowRadius = 60
    static let decodedPreferredRadius = 12
    static let decodedOppositeRadius = 4
#else
    static let windowRadius = 10
    static let decodedPreferredRadius = 3
    static let decodedOppositeRadius = 1
#endif
    static let decodedWindowCapacity = decodedPreferredRadius + decodedOppositeRadius + 1

    static func orderedOffsets(
        direction: PlayerMediaPrefetchDirection,
        preferredRadius: Int,
        oppositeRadius: Int
    ) -> [Int] {
        [0]
            + preferredOffsets(radius: preferredRadius, direction: direction)
            + oppositeOffsets(radius: oppositeRadius, direction: direction)
    }

    private static func preferredOffsets(radius: Int, direction: PlayerMediaPrefetchDirection) -> [Int] {
        guard radius > 0 else { return [] }

        let offsets = Array(1...radius)
        switch direction {
        case .forward:
            return offsets
        case .backward:
            return offsets.map { -$0 }
        }
    }

    private static func oppositeOffsets(radius: Int, direction: PlayerMediaPrefetchDirection) -> [Int] {
        guard radius > 0 else { return [] }

        let offsets = Array(1...radius)
        switch direction {
        case .forward:
            return offsets.map { -$0 }
        case .backward:
            return offsets
        }
    }

    static func indices(currentIndex: Int, tokenCount: Int, offsets: [Int]) -> [Int] {
        guard tokenCount > 0 else { return [] }

        return offsets.compactMap { offset in
            let (index, overflow) = currentIndex.addingReportingOverflow(offset)
            guard !overflow,
                  index >= 0,
                  index < tokenCount else {
                return nil
            }
            return index
        }
    }
}

nonisolated struct PlayerDownloadableMediaWindow: Hashable, Sendable {
    let playback: PlayerMediaWindowBuilder.Playback?
    let currentDescriptor: CollectionCatalogDownloadableMediaDescriptor
    let descriptors: [CollectionCatalogDownloadableMediaDescriptor]
    let retainedOnly: [CollectionCatalogDownloadableMediaDescriptor]
    let decodedDescriptors: [CollectionCatalogDownloadableMediaDescriptor]
    let adjacentDescriptor: CollectionCatalogDownloadableMediaDescriptor?
    let decodeVariant: DownloadableMediaImageDecodeVariant

    init?(
        browsing requests: [CollectionCatalogDownloadableMediaDescriptor],
        decodeCount: Int,
        retaining cached: [CollectionCatalogDownloadableMediaDescriptor],
        decodeVariant: DownloadableMediaImageDecodeVariant
    ) {
        guard let first = requests.first ?? cached.first else { return nil }
        playback = nil
        currentDescriptor = first
        descriptors = requests
        retainedOnly = cached
        decodedDescriptors = Array(requests.prefix(decodeCount))
        adjacentDescriptor = nil
        self.decodeVariant = decodeVariant.normalized
    }

    init(
        playback: PlayerMediaWindowBuilder.Playback? = nil,
        currentDescriptor: CollectionCatalogDownloadableMediaDescriptor,
        descriptors: [CollectionCatalogDownloadableMediaDescriptor],
        decodedDescriptors: [CollectionCatalogDownloadableMediaDescriptor],
        adjacentDescriptor: CollectionCatalogDownloadableMediaDescriptor?,
        retainedOnly: [CollectionCatalogDownloadableMediaDescriptor] = [],
        includesCurrentInDecodedDescriptors: Bool = true,
        decodeVariant: DownloadableMediaImageDecodeVariant = .full
    ) {
        self.descriptors = Self.uniqueDescriptors(
            currentDescriptor: currentDescriptor,
            descriptors: descriptors
        )
        self.playback = playback
        self.currentDescriptor = currentDescriptor
        self.retainedOnly = retainedOnly
        self.decodedDescriptors = Array(
            Self.uniqueDescriptors(
                currentDescriptor: includesCurrentInDecodedDescriptors
                    ? currentDescriptor
                    : nil,
                descriptors: decodedDescriptors
            )
            .filter(\.isStaticImage)
            .prefix(PlayerDownloadableMediaWindowLayout.decodedWindowCapacity)
        )
        self.adjacentDescriptor = adjacentDescriptor
        self.decodeVariant = decodeVariant.normalized
    }

    private static func uniqueDescriptors(
        currentDescriptor: CollectionCatalogDownloadableMediaDescriptor?,
        descriptors: [CollectionCatalogDownloadableMediaDescriptor]
    ) -> [CollectionCatalogDownloadableMediaDescriptor] {
        var orderedDescriptors = [CollectionCatalogDownloadableMediaDescriptor]()
        var usedDescriptors = Set<CollectionCatalogDownloadableMediaDescriptor>()

        func appendDescriptor(_ descriptor: CollectionCatalogDownloadableMediaDescriptor) {
            guard usedDescriptors.insert(descriptor).inserted else { return }
            orderedDescriptors.append(descriptor)
        }

        if let currentDescriptor {
            appendDescriptor(currentDescriptor)
        }
        descriptors.forEach(appendDescriptor)
        return orderedDescriptors
    }
}

nonisolated enum CollectionCatalog {
    private static let shuffledCollectionIds = OSAllocatedUnfairLock(
        initialState: Set<String>()
    )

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

    @concurrent
    static func prepareCollection(
        collectionId: String,
        allowsDownloads: Bool = true,
        cache: PersistentCollectionTokenCache = .shared
    ) async throws {
        try Task.checkCancellation()
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId) else {
            throw PreparationFailure.unknownCollection
        }
        guard let expectedCount = item.manifestTokenCount else { return }
        guard SuggestedItemsService.preparedCollection(id: item.id) == nil else { return }
        let resource = PersistentCollectionTokenCache.Resource(name: item.resourceName, expectedCount: expectedCount)
        let manifest: CompactTokenManifest
        if allowsDownloads {
            manifest = try await cache.manifest(for: resource)
        } else {
            guard let cached = try await cache.cachedManifest(for: resource) else {
                throw PreparationFailure.notCached
            }
            manifest = cached
        }
        try Task.checkCancellation()
        SuggestedItemsService.installTokens(CollectionTokens(manifest: manifest), for: item)
    }

    static func installPreparedTokens(_ data: Data, collectionId: String) throws {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId) else {
            throw PreparationFailure.unknownCollection
        }
        try SuggestedItemsService.installTokens(CollectionTokens(data: data), for: item)
    }

#if DEBUG
    static func resetPreparedCollectionForTesting(collectionId: String) {
        guard let item = SuggestedItemsService.scriptItem(collectionId: collectionId) else { return }
        SuggestedItemsService.removePreparedTokens(collectionId: item.id)
    }
#endif

    static func nextShuffledCollectionId() -> String? {
        shuffledCollectionIds.withLock { collectionIds in
            if collectionIds.isEmpty {
                collectionIds = Set(allItems.map(\.id))
            }
            let nextCollectionId = collectionIds.randomElement()
            if let nextCollectionId {
                collectionIds.remove(nextCollectionId)
            }
            return nextCollectionId
        }
    }

    static func tokenCount(specificCollectionId: String) -> Int {
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.tokenCount(collectionId: specificCollectionId)
        }
        return TokenGenerator.tokenCount(specificCollectionId: specificCollectionId)
    }

    static func canOpenCollection(specificCollectionId: String) -> Bool {
        guard SuggestedItemsService.isCollectionAvailableOnCurrentPlatform(id: specificCollectionId) else { return false }
        if let tokenCount = DownloadableCollectionService.indexedTokenCount(collectionId: specificCollectionId) {
            return tokenCount > 0
        }
        return TokenGenerator.canGenerate(id: specificCollectionId)
    }

    static func isDownloadableCollection(specificCollectionId: String) -> Bool {
        DownloadableCollectionService.hasCollection(id: specificCollectionId)
    }

    static func hasDownloadableMediaDescriptor(specificCollectionId: String) -> Bool {
        DownloadableCollectionService.hasCollection(id: specificCollectionId)
            || isDescriptorBackedNativeCollection(specificCollectionId)
    }

    static func tokenIndex(specificCollectionId: String, tokenId: String) -> Int? {
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.tokenIndex(collectionId: specificCollectionId, tokenId: tokenId)
        }
        return TokenGenerator.tokenIndex(specificCollectionId: specificCollectionId, tokenId: tokenId)
    }

    static func tokenContext(for token: GeneratedToken) -> PlayerTokenContext? {
        guard !token.fullCollectionId.isEmpty,
              !token.id.isEmpty,
              let tokenIndex = token.tokenIndex ?? tokenIndex(
                specificCollectionId: token.fullCollectionId,
                tokenId: token.id
              ) else {
            return nil
        }

        let tokenCount = tokenCount(specificCollectionId: token.fullCollectionId)
        guard (0..<tokenCount).contains(tokenIndex) else { return nil }
        return PlayerTokenContext(
            collectionId: token.fullCollectionId,
            tokenIndex: tokenIndex,
            tokenCount: tokenCount
        )
    }

    static func restorationResolution(
        collectionId: String,
        tokenId: String?,
        tokenIndex: Int?
    ) -> PlayerCollectionRestorationResolution {
        PlayerCollectionScrollPolicy.restorationResolution(
            savedIndex: tokenIndex,
            tokenIdIndex: tokenId.flatMap { Self.tokenIndex(specificCollectionId: collectionId, tokenId: $0) },
            itemCount: tokenCount(specificCollectionId: collectionId),
            hasRequestedPosition: tokenId != nil || tokenIndex != nil,
            isIndexAvailable: { canGenerateToken(specificCollectionId: collectionId, tokenIndex: $0) }
        )
    }

    static func widgetTokenInsertion(
        collectionId: String,
        widgetTokenId: String,
        progress: PlayerViewingProgress?
    ) -> PlayerWidgetTokenInsertion? {
        guard allItems.contains(where: { $0.id == collectionId }),
              let insertedTokenIndex = tokenIndex(specificCollectionId: collectionId, tokenId: widgetTokenId),
              let insertedToken = generateToken(specificCollectionId: collectionId, tokenIndex: insertedTokenIndex) else {
            return nil
        }

        let tokenCount = tokenCount(specificCollectionId: collectionId)
        guard tokenCount > 0 else { return nil }

        let matchingProgress = progress.flatMap {
            $0.collectionId == collectionId ? $0 : nil
        }
        let anchorResolution = restorationResolution(
            collectionId: collectionId,
            tokenId: matchingProgress?.tokenId,
            tokenIndex: matchingProgress?.tokenIndex
        )
        guard let anchorTokenIndex = anchorResolution.tokenIndex else { return nil }

        guard let anchorToken = generateToken(specificCollectionId: collectionId, tokenIndex: anchorTokenIndex) else {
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
            isAnchorProgressResolved: anchorResolution.didResolveRequestedPosition
        )
    }

    static func generateToken(specificCollectionId: String, tokenIndex: Int) -> GeneratedToken? {
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.generateToken(collectionId: specificCollectionId, tokenIndex: tokenIndex)
        }
        return TokenGenerator.generateToken(specificCollectionId: specificCollectionId, tokenIndex: tokenIndex)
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

    static func canGenerateToken(specificCollectionId: String, tokenIndex: Int) -> Bool {
        guard tokenIndex >= 0 else { return false }
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.mediaDescriptor(collectionId: specificCollectionId, tokenIndex: tokenIndex) != nil
        }
        return tokenIndex < TokenGenerator.tokenCount(specificCollectionId: specificCollectionId)
    }

#if os(macOS)
    static func tokenIdentity(
        specificCollectionId: String,
        tokenIndex: Int
    ) -> (collectionName: String, tokenId: String)? {
        guard canGenerateToken(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex
        ) else {
            return nil
        }
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.tokenIdentity(
                collectionId: specificCollectionId,
                tokenIndex: tokenIndex
            )
        }
        return TokenGenerator.tokenIdentity(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex
        )
    }
#endif

    static func downloadableMediaDescriptor(specificCollectionId: String, tokenIndex: Int) -> CollectionCatalogDownloadableMediaDescriptor? {
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.mediaDescriptor(collectionId: specificCollectionId, tokenIndex: tokenIndex)
        }
        return descriptorBackedNativeMediaDescriptor(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex
        )
    }

    static func collectionBrowseMidImagesAvailable(
        specificCollectionId: String
    ) -> Bool {
        DownloadableCollectionService.hasMid(collectionId: specificCollectionId)
    }

    static func collectionBrowseAspectRatioProfile(
        specificCollectionId: String
    ) -> AspectRatioProfile? {
        if DownloadableCollectionService.hasCollection(id: specificCollectionId) {
            return DownloadableCollectionService.aspectRatioProfile(
                collectionId: specificCollectionId
            )
        }
        if let profile = TokenGenerator.aspectRatioProfile(
            specificCollectionId: specificCollectionId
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

    static func tokenCount(collectionId: String) -> Int {
        guard let collection = index.collectionById[collectionId] else { return 0 }
        return tokenData(collectionId: collectionId)?.tokens.count ?? collection.tokenCount
    }

    static func indexedTokenCount(collectionId: String) -> Int? {
        index.collectionById[collectionId]?.tokenCount
    }

    static func tokenIndex(collectionId: String, tokenId: String) -> Int? {
        tokenData(collectionId: collectionId)?.index(for: tokenId)
    }

    private static func tokenSource(
        collectionId: String,
        tokenIndex: Int
    ) -> (
        collection: DownloadableCollectionIndexItem,
        token: CollectionTokens.Item
    )? {
        guard let collection = index.collectionById[collectionId],
              let tokenData = tokenData(collectionId: collectionId),
              let token = tokenData.token(at: tokenIndex) else {
            return nil
        }
        return (collection, token)
    }

#if os(macOS)
    static func tokenIdentity(
        collectionId: String,
        tokenIndex: Int
    ) -> (collectionName: String, tokenId: String)? {
        guard let source = tokenSource(
            collectionId: collectionId,
            tokenIndex: tokenIndex
        ) else {
            return nil
        }
        return (source.collection.name, source.token.id)
    }
#endif

    static func generateToken(collectionId: String, tokenIndex: Int) -> GeneratedToken? {
        guard let source = tokenSource(
            collectionId: collectionId,
            tokenIndex: tokenIndex
        ) else {
            return nil
        }
        let collection = source.collection
        let token = source.token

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

    static func mediaDescriptor(collectionId: String, tokenIndex: Int) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard let source = tokenSource(
            collectionId: collectionId,
            tokenIndex: tokenIndex
        ) else {
            return nil
        }
        return mediaDescriptor(collection: source.collection, token: source.token, tokenIndex: tokenIndex)
    }

    private static func mediaDescriptor(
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

    static func aspectRatioProfile(
        collectionId: String
    ) -> AspectRatioProfile? {
        guard let collection = index.collectionById[collectionId] else { return nil }
        if let cachedTokenData = tokenData(collectionId: collectionId) {
            return cachedTokenData.aspectRatioProfile
        }
        return CollectionTokenMetadata.aspectRatioProfile(
            count: collection.tokenCount,
            isUniform: collection.hasUniformAspectRatio,
            defaultAspectRatio: collection.aspectRatio
        ) {
            tokenData(collectionId: collectionId)?.aspectRatioProfile
        }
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

    private static func tokenData(collectionId: String) -> CollectionTokenIndex? {
        SuggestedItemsService.preparedCollection(id: collectionId)?.downloadableIndex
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
              let resolved = ArtworkMediaResolver.resolve(urlString),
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
