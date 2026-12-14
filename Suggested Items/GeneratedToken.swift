// ∅ 2026 lil org

import Foundation

nonisolated enum GeneratedTokenRenderKind: String, Hashable, Sendable {
    case html
    case ponchoDrifellaMetal
    case cardNft2Metal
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

nonisolated extension GeneratedTokenRenderKind {
    var nativeMetalCardRenderKind: NativeMetalCardRenderKind? {
        switch self {
        case .ponchoDrifellaMetal:
            return .ponchoDrifella
        case .cardNft2Metal:
            return .cardNft2
        case .html:
            return nil
        }
    }
}

nonisolated enum GeneratedTokenMedia: Hashable, Sendable {
    case staticImage(url: URL, fileExtension: String)
    case animatedImage(url: URL, fileExtension: String)
    case video(url: URL, fileExtension: String)
    case html(url: URL, fileExtension: String)

    var url: URL {
        switch self {
        case let .staticImage(url, _), let .animatedImage(url, _), let .video(url, _), let .html(url, _):
            return url
        }
    }

    var fileExtension: String {
        switch self {
        case let .staticImage(_, fileExtension), let .animatedImage(_, fileExtension), let .video(_, fileExtension), let .html(_, fileExtension):
            return fileExtension
        }
    }

    var isStaticImage: Bool {
        if case .staticImage = self {
            return true
        }
        return false
    }

}

nonisolated struct GeneratedToken: Hashable, Identifiable, Sendable {
    let fullCollectionId: String
    let collectionName: String
    let address: String
    let id: String
    let tokenIndex: Int?
    let html: String
    let displayName: String
    let displayTokenId: String
    let url: URL?
    let media: GeneratedTokenMedia?
    let renderKind: GeneratedTokenRenderKind?

    var nativeMetalCardRenderKind: NativeMetalCardRenderKind? {
        renderKind?.nativeMetalCardRenderKind
    }

    init(
        fullCollectionId: String,
        collectionName: String,
        address: String,
        id: String,
        tokenIndex: Int? = nil,
        html: String,
        displayName: String,
        displayTokenId: String,
        url: URL?,
        media: GeneratedTokenMedia? = nil,
        renderKind: GeneratedTokenRenderKind? = nil
    ) {
        self.fullCollectionId = fullCollectionId
        self.collectionName = collectionName
        self.address = address
        self.id = id
        self.tokenIndex = tokenIndex
        self.html = html
        self.displayName = displayName
        self.displayTokenId = displayTokenId
        self.url = url
        self.media = media
        self.renderKind = renderKind
    }

    static let empty = GeneratedToken(
        fullCollectionId: "",
        collectionName: "",
        address: "",
        id: "",
        html: "",
        displayName: "",
        displayTokenId: "",
        url: nil
    )
}
