import Foundation
import PlayerMedia

typealias DownloadableWebMediaKind = PlayerMediaDescriptor.WebMediaKind
typealias PlayerMediaRequest = PlayerMediaSelection

nonisolated extension PlayerMediaSelection {
    init(_ descriptor: PlayerMediaDescriptor, direction: PlayerMediaPrefetchDirection) {
        let (index, overflow) = descriptor.tokenIndex.addingReportingOverflow(direction.adjacentOffset)
        let adjacent = descriptor.webMediaKind == .image && !overflow && index >= 0
            ? CollectionCatalog.downloadableMediaDescriptor(
                specificCollectionId: descriptor.collectionId, tokenIndex: index
            )
            : nil
        self.init(descriptor, adjacent: adjacent)
    }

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
