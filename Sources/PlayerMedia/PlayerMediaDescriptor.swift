import Foundation
import PlayerCatalog

public nonisolated struct PlayerMediaDescriptor: Hashable, Sendable {
    public enum Media: Hashable, Sendable {
        case staticImage(url: URL, fileExtension: String)
        case animatedImage(url: URL, fileExtension: String)
        case video(url: URL, fileExtension: String)
        case html(url: URL, fileExtension: String)

        public var url: URL {
            switch self {
            case let .staticImage(url, _), let .animatedImage(url, _), let .video(url, _), let .html(url, _):
                url
            }
        }

        public var fileExtension: String {
            switch self {
            case let .staticImage(_, ext), let .animatedImage(_, ext), let .video(_, ext), let .html(_, ext):
                ext
            }
        }

        public var isStaticImage: Bool {
            if case .staticImage = self { return true }
            return false
        }
    }

    public enum Purpose: Hashable, Sendable {
        case primary
        case collectionBrowserThumbnail
        case collectionBrowserMid
    }

    public enum WebMediaKind: Hashable, Sendable {
        case image, video, htmlDocument
    }

    public let collectionId: String
    public let tokenId: String
    public let tokenIndex: Int
    public let media: Media
    public let purpose: Purpose
    public let aspectRatio: AspectRatio?

    public init(
        collectionId: String,
        tokenId: String,
        tokenIndex: Int,
        media: Media,
        purpose: Purpose = .primary,
        aspectRatio: AspectRatio? = nil
    ) {
        self.collectionId = collectionId
        self.tokenId = tokenId
        self.tokenIndex = tokenIndex
        self.media = media
        self.purpose = purpose
        self.aspectRatio = aspectRatio
    }

    public var url: URL { media.url }
    public var fileExtension: String { media.fileExtension }
    public var isStaticImage: Bool { media.isStaticImage }
    public var isCollectionBrowserThumbnail: Bool { purpose == .collectionBrowserThumbnail }

    public var isCollectionBrowserImage: Bool {
        switch purpose {
        case .collectionBrowserThumbnail, .collectionBrowserMid: true
        case .primary: false
        }
    }

    public var webMediaKind: WebMediaKind {
        switch media {
        case .staticImage, .animatedImage: .image
        case .video: .video
        case .html: .htmlDocument
        }
    }
}

public nonisolated struct PlayerMediaSelection: Hashable, Sendable {
    public let descriptor: PlayerMediaDescriptor
    public let adjacentImage: PlayerMediaDescriptor?

    public init(_ descriptor: PlayerMediaDescriptor, adjacent: PlayerMediaDescriptor? = nil) {
        self.descriptor = descriptor
        adjacentImage = descriptor.webMediaKind == .image && adjacent?.webMediaKind == .image ? adjacent : nil
    }

    public var mediaKind: PlayerMediaDescriptor.WebMediaKind { descriptor.webMediaKind }
}
