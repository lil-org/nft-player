// ∅ 2026 lil org

import Foundation
import PlayerMedia

nonisolated enum ArtworkSource: Hashable, Sendable {
    case html(String)
    case generative(GenerativeArtwork)

    static func generative(collectionId: String, tokenId: String, tokenIndex: Int, sha256: String) -> Self {
        .generative(GenerativeArtwork(
            collectionId: collectionId, tokenId: tokenId, tokenIndex: tokenIndex, sha256: sha256
        ))
    }

    var isEmpty: Bool {
        if case let .html(html) = self { return html.isEmpty }
        return false
    }
}

nonisolated enum NativeMetalCardRenderKind: String, Hashable, CaseIterable, Sendable {
    case ponchoDrifella
    case cardNft2
}

nonisolated extension NativeMetalCardRenderKind {
    var collectionId: String {
        switch self {
        case .cardNft2:
            return "EAzEpagtyeRAx9npnpVMpygoA8ouX7DRpLTghhPvYTiu"
        case .ponchoDrifella:
            return "JCTP3kK3xGtWs5mDHxJBuRro38HftaiCDdKsfkXuK2gH"
        }
    }

    init?(collectionId: String) {
        guard let renderKind = Self.allCases.first(where: { $0.collectionId == collectionId }) else {
            return nil
        }
        self = renderKind
    }
}

typealias GeneratedTokenMedia = PlayerMediaDescriptor.Media

nonisolated struct GeneratedToken: Hashable, Identifiable, Sendable {
    enum Content: Hashable, Sendable {
        case web(ArtworkSource)
        case downloadable(CollectionCatalogDownloadableMediaDescriptor)
        case nativeCard(NativeMetalCardRenderKind)
    }

    let fullCollectionId: String
    let collectionName: String
    let address: String
    let id: String
    let tokenIndex: Int?
    let content: Content
    let displayName: String
    let displayTokenId: String
    let url: URL?

    var downloadableMediaDescriptor: CollectionCatalogDownloadableMediaDescriptor? {
        guard case let .downloadable(descriptor) = content else { return nil }
        return descriptor
    }

    var media: GeneratedTokenMedia? { downloadableMediaDescriptor?.media }

    var nativeMetalCardRenderKind: NativeMetalCardRenderKind? {
        guard case let .nativeCard(kind) = content else { return nil }
        return kind
    }

    var isWebGenerative: Bool {
        if case .web(.generative) = content { return true }
        return false
    }

    init(
        fullCollectionId: String,
        collectionName: String,
        address: String,
        id: String,
        tokenIndex: Int? = nil,
        content: Content,
        displayName: String,
        displayTokenId: String,
        url: URL?
    ) {
        self.fullCollectionId = fullCollectionId
        self.collectionName = collectionName
        self.address = address
        self.id = id
        self.tokenIndex = tokenIndex
        self.content = content
        self.displayName = displayName
        self.displayTokenId = displayTokenId
        self.url = url
    }

    static let empty = GeneratedToken(
        fullCollectionId: "",
        collectionName: "",
        address: "",
        id: "",
        content: .web(.html("")),
        displayName: "",
        displayTokenId: "",
        url: nil
    )
}
