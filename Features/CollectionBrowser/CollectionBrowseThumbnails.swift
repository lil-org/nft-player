// ∅ 2026 lil org

import Foundation
import PlayerCatalog
import PlayerPlayback

nonisolated extension PlayerCollectionBrowseSnapshot {
    func generateToken(at tokenIndex: Int) -> GeneratedToken? {
        CollectionCatalog.generateToken(
            specificCollectionId: collectionId,
            tokenIndex: tokenIndex,
            preparedCollection: preparedCollection
        )
    }
}

nonisolated struct CollectionBrowseImageSources: Hashable, Sendable {
    let smallestThumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor?
    let smallThumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor
    let thumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor
    let largeDescriptor: CollectionCatalogDownloadableMediaDescriptor

    init(
        smallestThumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor? = nil,
        smallThumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor? = nil,
        thumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor,
        largeDescriptor: CollectionCatalogDownloadableMediaDescriptor
    ) {
        self.smallThumbnailDescriptor = smallThumbnailDescriptor
            ?? thumbnailDescriptor
        self.smallestThumbnailDescriptor = smallestThumbnailDescriptor
        self.thumbnailDescriptor = thumbnailDescriptor
        self.largeDescriptor = largeDescriptor
    }

    func descriptor(
        for quality: CollectionBrowseImageQuality
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        switch quality {
        case .smallestThumbnail:
            return smallestThumbnailDescriptor
        case .smallThumbnail:
            return smallThumbnailDescriptor
        case .thumbnail:
            return thumbnailDescriptor
        case .large:
            return largeDescriptor
        }
    }

    func quality(
        of descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> CollectionBrowseImageQuality? {
        if descriptor == largeDescriptor {
            return .large
        }
        if descriptor == thumbnailDescriptor {
            return .thumbnail
        }
        if descriptor == smallThumbnailDescriptor {
            return .smallThumbnail
        }
        if let smallestThumbnailDescriptor,
           descriptor == smallestThumbnailDescriptor {
            return .smallestThumbnail
        }
        return nil
    }

    func candidateDescriptors(
        satisfying quality: CollectionBrowseImageQuality,
        allowsLocalLargeUpgrade: Bool
    ) -> [CollectionCatalogDownloadableMediaDescriptor] {
        switch quality {
        case .large:
            return [largeDescriptor]
        case .thumbnail:
            guard allowsLocalLargeUpgrade, largeDescriptor != thumbnailDescriptor else {
                return [thumbnailDescriptor]
            }
            return [largeDescriptor, thumbnailDescriptor]
        case .smallThumbnail, .smallestThumbnail:
            var candidates = [CollectionCatalogDownloadableMediaDescriptor]()
            if quality == .smallestThumbnail, let smallestThumbnailDescriptor {
                candidates.append(smallestThumbnailDescriptor)
            }
            if !candidates.contains(smallThumbnailDescriptor) {
                candidates.append(smallThumbnailDescriptor)
            }
            if !candidates.contains(thumbnailDescriptor) {
                candidates.append(thumbnailDescriptor)
            }
            return candidates
        }
    }

    var descriptorsByDescendingQuality: [CollectionCatalogDownloadableMediaDescriptor] {
        [
            largeDescriptor,
            thumbnailDescriptor,
            smallThumbnailDescriptor,
            smallestThumbnailDescriptor,
        ]
            .compactMap { $0 }
            .reduce(into: []) { descriptors, descriptor in
                if !descriptors.contains(descriptor) {
                    descriptors.append(descriptor)
                }
            }
    }
}

nonisolated extension CollectionCatalog {

    private static let generativeThumbnailBaseURL = URL(string: "https://cdn.lil.org/player")!
    static func standardThumbsPathsAvailable(specificCollectionId: String) -> Bool {
        SuggestedItemsService.item(id: specificCollectionId)?.standardThumbsPathsAvailable == true
    }

    static func desktopCollectionBrowseColumnCount(
        specificCollectionId: String
    ) -> Int {
        SuggestedItemsService.item(id: specificCollectionId)?
            .iosCollectionBrowserColumnCount == 2
            ? 2
            : MobilePlayerBrowserLayout.defaultColumnCount
    }

    static func collectionBrowseThumbnailDescriptor(
        specificCollectionId: String,
        tokenIndex: Int,
        preparedCollection: PreparedCollection? = nil
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        browseDescriptors(
            specificCollectionId: specificCollectionId, tokenIndex: tokenIndex, preparedCollection: preparedCollection
        )?.thumbnail
    }

    private static func browseDescriptors(
        specificCollectionId: String, tokenIndex: Int, preparedCollection: PreparedCollection?
    ) -> (thumbnail: CollectionCatalogDownloadableMediaDescriptor, primary: CollectionCatalogDownloadableMediaDescriptor?)? {
        guard SuggestedItemsService.item(id: specificCollectionId)?.hasThumbnails != false else { return nil }
        if let descriptor = generativeThumbnailDescriptor(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex,
            preparedCollection: preparedCollection
        ) {
            return (descriptor, nil)
        }

        if let descriptor = nativeMetalCardThumbnailDescriptor(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex
        ) {
            return (descriptor, nil)
        }

        guard let primaryDescriptor = downloadableMediaDescriptor(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex,
            preparedCollection: preparedCollection
        ) else {
            return nil
        }

        return (collectionBrowseThumbnailDescriptor(for: primaryDescriptor), primaryDescriptor)
    }

    static func collectionBrowseThumbnailDescriptor(
        for primaryDescriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> CollectionCatalogDownloadableMediaDescriptor {
        return standardThumbnailDescriptor(for: primaryDescriptor) ?? primaryDescriptor
    }

    static func collectionBrowseImageSources(
        specificCollectionId: String,
        tokenIndex: Int,
        preparedCollection: PreparedCollection? = nil
    ) -> CollectionBrowseImageSources? {
        guard let descriptors = browseDescriptors(
            specificCollectionId: specificCollectionId,
            tokenIndex: tokenIndex,
            preparedCollection: preparedCollection
        ) else {
            return nil
        }
        return collectionBrowseImageSources(for: descriptors.thumbnail, primaryDescriptor: descriptors.primary)
    }

    static func collectionBrowseImageSources(
        for thumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor,
        primaryDescriptor: CollectionCatalogDownloadableMediaDescriptor? = nil
    ) -> CollectionBrowseImageSources {
        let smallThumbnailDescriptor = sizedThumbnailDescriptor(
            for: thumbnailDescriptor,
            width: .width260
        ) ?? thumbnailDescriptor
        let smallestThumbnailDescriptor = sizedThumbnailDescriptor(
            for: thumbnailDescriptor,
            width: .width140
        )

        return CollectionBrowseImageSources(
            smallestThumbnailDescriptor: smallestThumbnailDescriptor,
            smallThumbnailDescriptor: smallThumbnailDescriptor,
            thumbnailDescriptor: thumbnailDescriptor,
            largeDescriptor: largeDescriptor(for: thumbnailDescriptor, primaryDescriptor: primaryDescriptor)
        )
    }

    private static func largeDescriptor(
        for thumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor,
        primaryDescriptor: CollectionCatalogDownloadableMediaDescriptor?
    ) -> CollectionCatalogDownloadableMediaDescriptor {
#if os(iOS) || os(macOS)
        if let renderKind = NativeMetalCardRenderKind(collectionId: thumbnailDescriptor.collectionId) {
            return nativeMetalCardStaticMediaDescriptor(
                renderKind: renderKind,
                tokenIndex: thumbnailDescriptor.tokenIndex
            ) ?? thumbnailDescriptor
        }
#endif
        guard collectionBrowseMidImagesAvailable(
            specificCollectionId: thumbnailDescriptor.collectionId
        ) else {
            guard let primaryDescriptor, primaryDescriptor.isStaticImage else { return thumbnailDescriptor }
            return primaryDescriptor
        }

        return midDescriptor(for: thumbnailDescriptor) ?? thumbnailDescriptor
    }

    private static func standardThumbnailDescriptor(
        for primaryDescriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard primaryDescriptor.purpose == .primary,
              let suggestedItem = SuggestedItemsService.item(id: primaryDescriptor.collectionId),
              suggestedItem.standardThumbsPathsAvailable == true,
              let thumbnailURL = CollectionBrowseImageURLMapping.standardThumbnailURL(
                for: primaryDescriptor.url,
                standardThumbsBaseURL: suggestedItem.standardThumbsBaseURL
              ) else {
            return nil
        }

        return CollectionCatalogDownloadableMediaDescriptor(
            collectionId: primaryDescriptor.collectionId,
            tokenId: primaryDescriptor.tokenId,
            tokenIndex: primaryDescriptor.tokenIndex,
            media: .staticImage(url: thumbnailURL, fileExtension: "webp"),
            purpose: .collectionBrowserThumbnail,
            aspectRatio: primaryDescriptor.aspectRatio
        )
    }

    private static func midDescriptor(
        for thumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard thumbnailDescriptor.isCollectionBrowserThumbnail,
              let midURL = CollectionBrowseImageURLMapping.midURL(
                for: thumbnailDescriptor.url
              ) else {
            return nil
        }

        return CollectionCatalogDownloadableMediaDescriptor(
            collectionId: thumbnailDescriptor.collectionId,
            tokenId: thumbnailDescriptor.tokenId,
            tokenIndex: thumbnailDescriptor.tokenIndex,
            media: .staticImage(url: midURL, fileExtension: "webp"),
            purpose: .collectionBrowserMid,
            aspectRatio: thumbnailDescriptor.aspectRatio
        )
    }

    private static func sizedThumbnailDescriptor(
        for thumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor,
        width: CollectionBrowseThumbnailWidth
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        let offset = SuggestedItemsService.item(
            id: thumbnailDescriptor.collectionId
        )?.sizedThumbsIndexOffset ?? 0
        let (sizedThumbnailIndex, overflow) = thumbnailDescriptor.tokenIndex
            .addingReportingOverflow(offset)

        guard !overflow,
              sizedThumbnailIndex >= 0,
              thumbnailDescriptor.isCollectionBrowserThumbnail,
              let mappingSourceURL = sizedThumbnailMappingSourceURL(
                for: thumbnailDescriptor
              ),
              let sizedThumbnailURL = CollectionBrowseImageURLMapping
                .thumbnailURL(
                    for: mappingSourceURL,
                    tokenIndex: sizedThumbnailIndex,
                    width: width
                ) else {
            return nil
        }

        return CollectionCatalogDownloadableMediaDescriptor(
            collectionId: thumbnailDescriptor.collectionId,
            tokenId: thumbnailDescriptor.tokenId,
            tokenIndex: thumbnailDescriptor.tokenIndex,
            media: .staticImage(url: sizedThumbnailURL, fileExtension: "webp"),
            purpose: .collectionBrowserThumbnail,
            aspectRatio: thumbnailDescriptor.aspectRatio
        )
    }

    private static func sizedThumbnailMappingSourceURL(
        for thumbnailDescriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> URL? {
        guard thumbnailDescriptor.collectionId
                == NativeMetalCardRenderKind.ponchoDrifella.collectionId else {
            return thumbnailDescriptor.url
        }

        let thumbnailDirectoryURL = thumbnailDescriptor.url
            .deletingLastPathComponent()
        let frontsDirectoryURL = thumbnailDirectoryURL
            .deletingLastPathComponent()
        guard thumbnailDirectoryURL.lastPathComponent == "thumbs",
              frontsDirectoryURL.lastPathComponent == "fronts" else {
            return nil
        }
        return frontsDirectoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("thumbs", isDirectory: true)
            .appendingPathComponent(
                thumbnailDescriptor.url.lastPathComponent,
                isDirectory: false
            )
    }

    /// Native metal card collections have no downloadable primary descriptor on macOS —
    /// the pager renders them with Metal — so derive the browse thumbnail straight from
    /// the render kind's static face image. iOS reaches the same thumbnail URLs through
    /// `downloadableMediaDescriptor`, which is iOS-only for these collections.
    private static func nativeMetalCardThumbnailDescriptor(
        specificCollectionId: String,
        tokenIndex: Int
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
#if os(macOS)
        guard let renderKind = NativeMetalCardRenderKind(collectionId: specificCollectionId),
              let primaryDescriptor = nativeMetalCardStaticMediaDescriptor(
                renderKind: renderKind,
                tokenIndex: tokenIndex
              ) else {
            return nil
        }

        return standardThumbnailDescriptor(for: primaryDescriptor) ?? primaryDescriptor
#else
        return nil
#endif
    }

    private static func generativeThumbnailDescriptor(
        specificCollectionId: String,
        tokenIndex: Int,
        preparedCollection: PreparedCollection?
    ) -> CollectionCatalogDownloadableMediaDescriptor? {
        guard let token = TokenGenerator.webGenerativeToken(
                specificCollectionId: specificCollectionId,
                tokenIndex: tokenIndex,
                preparedCollection: preparedCollection
              ),
              let internalSlug = SuggestedItemsService.item(id: specificCollectionId)?.internalSlug,
              !internalSlug.isEmpty else {
            return nil
        }

        let thumbnailURL = generativeThumbnailBaseURL
            .appendingPathComponent(internalSlug, isDirectory: true)
            .appendingPathComponent("thumbs", isDirectory: true)
            .appendingPathComponent("\(tokenIndex).webp", isDirectory: false)
        return CollectionCatalogDownloadableMediaDescriptor(
            collectionId: specificCollectionId,
            tokenId: token.id,
            tokenIndex: tokenIndex,
            media: .staticImage(url: thumbnailURL, fileExtension: "webp"),
            purpose: .collectionBrowserThumbnail,
            aspectRatio: token.aspectRatio
        )
    }
}
