import Foundation

nonisolated enum DownloadableWebMediaKind: Hashable, Sendable {
    case image, video, htmlDocument
}

nonisolated struct PlayerMediaRequest: Hashable, Sendable {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor

    let descriptor: Descriptor
    let adjacentImage: Descriptor?

    init(_ descriptor: Descriptor, adjacent: Descriptor? = nil) {
        self.descriptor = descriptor
        adjacentImage = descriptor.webMediaKind == .image && adjacent?.webMediaKind == .image ? adjacent : nil
    }

    init(_ descriptor: Descriptor, direction: PlayerMediaPrefetchDirection) {
        let (index, overflow) = descriptor.tokenIndex.addingReportingOverflow(direction.adjacentOffset)
        let adjacent = descriptor.webMediaKind == .image && !overflow && index >= 0
            ? CollectionCatalog.downloadableMediaDescriptor(
                specificCollectionId: descriptor.collectionId, tokenIndex: index
            )
            : nil
        self.init(descriptor, adjacent: adjacent)
    }

    var mediaKind: DownloadableWebMediaKind { descriptor.webMediaKind }

    func changes(in notification: Notification, cache: DownloadableMediaCache) -> (current: Bool, adjacent: Bool) {
        (
            cache.fileAvailabilityChange(notification, affects: descriptor),
            adjacentImage.map { cache.fileAvailabilityChange(notification, affects: $0) } ?? false
        )
    }

    var fallbackHTML: String {
        switch mediaKind {
        case .image:
            DownloadableTokenHTML.createImageHTML(
                imageURL: descriptor.url.absoluteString, nextImageURL: adjacentImage?.url.absoluteString
            )
        case .video:
            DownloadableTokenHTML.createVideoHTML(videoURL: descriptor.url.absoluteString)
        case .htmlDocument:
            DownloadableTokenHTML.createHTMLDocumentPlaceholder()
        }
    }
}

nonisolated extension CollectionCatalogDownloadableMediaDescriptor {
    fileprivate var webMediaKind: DownloadableWebMediaKind {
        switch media {
        case .staticImage, .animatedImage: .image
        case .video: .video
        case .html: .htmlDocument
        }
    }
}
