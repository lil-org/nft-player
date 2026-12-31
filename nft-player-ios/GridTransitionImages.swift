import UIKit
import PlayerMedia
import PlayerMediaCache
import PlayerCatalog
import PlayerPlayback

@MainActor
struct GridTransitionImages {
    struct ImageAccess {
        typealias DecodeSelection =
            CollectionBrowseCachedImageDecodeSelection
        typealias CachedImage = (
            descriptor: PlayerMediaDescriptor,
            quality: CollectionBrowseImageQuality,
            image: UIImage,
            variant: DownloadableMediaImageDecodeVariant
        )
        typealias LoadedImage = DownloadableMediaImageEntry

        private let cachedImageProvider: (
            CollectionBrowseImageSources,
            CachedImageSelectionPolicy,
            DecodeSelection
        ) -> CachedImage?
        private let imageLoader: (
            PlayerMediaDescriptor,
            DownloadableMediaImageDecodeVariant,
            @escaping @MainActor @Sendable (LoadedImage?) -> Void
        ) -> (@MainActor @Sendable () -> Void)?

        init(
            cachedImage: @escaping (
                CollectionBrowseImageSources,
                CachedImageSelectionPolicy,
                DecodeSelection
            ) -> CachedImage?,
            loadImage: @escaping (
                PlayerMediaDescriptor,
                DownloadableMediaImageDecodeVariant,
                @escaping @MainActor @Sendable (LoadedImage?) -> Void
            ) -> (@MainActor @Sendable () -> Void)?
        ) {
            cachedImageProvider = cachedImage
            imageLoader = loadImage
        }

        func cachedImage(
            _ imageSources: CollectionBrowseImageSources,
            _ selectionPolicy: CachedImageSelectionPolicy,
            variant: DownloadableMediaImageDecodeVariant
        ) -> CachedImage? {
            cachedImageProvider(
                imageSources,
                selectionPolicy,
                .satisfying(variant.normalized)
            )
        }

        func bestAvailableCachedImage(
            _ imageSources: CollectionBrowseImageSources,
            _ selectionPolicy: CachedImageSelectionPolicy,
            preferredVariants: [DownloadableMediaImageDecodeVariant]
        ) -> CachedImage? {
            cachedImageProvider(
                imageSources,
                selectionPolicy,
                .bestAvailable(
                    preferredVariants: preferredVariants
                ).normalized
            )
        }

        func loadImage(
            _ descriptor: PlayerMediaDescriptor,
            variant: DownloadableMediaImageDecodeVariant,
            completion: @escaping @MainActor @Sendable (LoadedImage?) -> Void
        ) -> (@MainActor @Sendable () -> Void)? {
            imageLoader(descriptor, variant.normalized, completion)
        }

        static let live = Self(
            cachedImage: { imageSources, selectionPolicy, decodeSelection in
                imageSources.cachedImageEntry(
                    in: DownloadableMediaCache.shared,
                    selectionPolicy: selectionPolicy,
                    decodeSelection: decodeSelection
                )
            },
            loadImage: { descriptor, variant, completion in
                let task = Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    let entry = await DownloadableMediaCache.shared.imageEntry(
                        for: descriptor,
                        variant: variant
                    )
                    guard !Task.isCancelled else { return }
                    completion(entry)
                }
                return { task.cancel() }
            }
        )
    }

    struct Completion: PlayerBrowserGridImageCompletion {
        let loadID: UUID
        let representationID: ObjectIdentifier
        let request: GridRenderTransitionImageRequest
        let loadedImage: ImageAccess.LoadedImage?

        nonisolated var planeID: UUID { request.planeID }
        nonisolated var contentGeneration: UInt { request.contentGeneration }
    }

    struct Content {
        let destinationItem: Int
        let contentIdentity: MobilePlayerBrowserContentIdentity
        let imageSources: CollectionBrowseImageSources
        let imageDecodeVariant: DownloadableMediaImageDecodeVariant
        let cachedImage: ImageAccess.CachedImage?
    }

    enum Resolution {
        case unavailable
        case waitingForSources
        case resolved(Content)
    }

    enum Preparation {
        case ready, pending, unavailable
    }

    enum Update {
        case none
        case lockFallback
        case prepared(MobilePlayerCollectionBrowserCell, GridModePlaneContext)
    }

    let contentAccess: GridMaterializer.ContentAccess
    let imageAccess: ImageAccess

    func resolve(
        destinationItem: Int,
        imageDecodeVariant: DownloadableMediaImageDecodeVariant,
        reusing previous: Content? = nil
    ) -> Resolution {
        if let previous, previous.destinationItem == destinationItem,
           previous.imageDecodeVariant == imageDecodeVariant {
            return .resolved(previous)
        }
        guard let identity = contentAccess.contentIdentity(destinationItem) else { return .unavailable }
        guard let sources = contentAccess.imageSources(destinationItem) else { return .waitingForSources }
        return .resolved(Content(
            destinationItem: destinationItem,
            contentIdentity: identity,
            imageSources: sources,
            imageDecodeVariant: imageDecodeVariant.normalized,
            cachedImage: imageAccess.cachedImage(sources, .highestAvailable, variant: imageDecodeVariant)
        ))
    }

    func prepare(
        session: GridRenderSession,
        plane: GridModePlaneContext,
        cell: MobilePlayerCollectionBrowserCell,
        sourceItem: Int,
        destinationItem: Int,
        reusing previous: Content?,
        isEligible: () -> Bool,
        cancel: () -> Void,
        enqueue: @escaping @MainActor @Sendable (Completion) -> Void
    ) -> Preparation {
        let id = ObjectIdentifier(cell)
        let store = session.sourceRepresentations
        let content: Content
        switch resolve(destinationItem: destinationItem, imageDecodeVariant: plane.imageDecodeVariant, reusing: previous) {
        case .unavailable:
            cancel()
            return .unavailable
        case .waitingForSources:
            cancel()
            store.waitForImageSources(
                .init(sourceItem: sourceItem, destinationItem: destinationItem), for: id
            )
            return .unavailable
        case let .resolved(resolved):
            content = resolved
        }

        store.clearImageSourcesWaiter(for: id)
        let quality = plane.toMode.requiredImageQuality
        let retained = store.preparedRepresentationIDs.contains(id) && store.detailedSourceCellItems[id] == sourceItem
        let display = installCachedImage(
            content, in: cell, retainingOverlay: retained, quality: quality, alpha: session.fade.alpha
        )
        let fallback: Preparation = display == .empty ? .unavailable : .ready
        guard display != .satisfied, let descriptor = content.imageSources.descriptor(for: quality) else {
            cancel()
            return fallback
        }

        let request = GridRenderTransitionImageRequest(
            sourceItem: sourceItem,
            destinationItem: destinationItem,
            planeID: plane.id,
            contentGeneration: session.generations.content,
            contentIdentity: content.contentIdentity,
            requiredImageQuality: quality,
            requiredImageDecodeVariant: plane.imageDecodeVariant,
            descriptor: descriptor
        )
        let pending: Preparation = display == .empty ? .pending : .ready
        let eligible = isEligible()
        if let load = store.transitionImageLoads[id] {
            if eligible, load.request == request { return pending }
            cancel()
        }
        guard eligible, session.fade.alpha <= 0 else { return fallback }
        let loadID = UUID()
        let cancellation = imageAccess.loadImage(descriptor, variant: plane.imageDecodeVariant) { image in
            let completion = Completion(loadID: loadID, representationID: id, request: request, loadedImage: image)
            Task { @MainActor in enqueue(completion) }
        }
        guard let cancellation else { return fallback }
        guard session.plane?.id == request.planeID, session.generations.content == request.contentGeneration,
              cell.represents(tokenIndex: sourceItem), matchesCurrentContent(request), isEligible() else {
            cancellation()
            return fallback
        }
        store.installImageLoad(.init(id: loadID, request: request, cancellation: cancellation), for: id)
        return pending
    }

    private enum Overlay {
        case empty, preview, satisfied
    }

    private func installCachedImage(
        _ content: Content,
        in cell: MobilePlayerCollectionBrowserCell,
        retainingOverlay: Bool,
        quality: CollectionBrowseImageQuality,
        alpha: CGFloat
    ) -> Overlay {
        let identity = content.contentIdentity
        let retainedQuality = retainingOverlay
            ? cell.incomingTransitionContentQuality(representing: identity, from: content.imageSources)
            : nil
        let retainedVariant = retainedQuality == nil
            ? nil : cell.incomingTransitionContentDecodeVariant(representing: identity)
        let sufficientPixels = retainedVariant?.satisfies(content.imageDecodeVariant) == true
        var hasImage = retainedQuality != nil
        if let cached = content.cachedImage {
            let sufficientQuality = cached.quality.canReplace(quality)
            let canReplace = cached.quality.canReplace(retainedQuality) || (!sufficientPixels && sufficientQuality)
            let keepsDetail = cached.quality != retainedQuality || (retainedVariant.map { cached.variant.satisfies($0) } ?? true)
            if canReplace && keepsDetail {
                cell.installTransitionContent(
                    image: cached.image,
                    descriptor: cached.descriptor,
                    imageDecodeVariant: cached.variant,
                    usesNativeMetalCardCornerMask: cached.descriptor.usesNativeMetalCardPresentation,
                    targetAlpha: alpha,
                    animated: false,
                    identity: identity
                )
                hasImage = true
            }
            if sufficientQuality { return .satisfied }
        }
        if sufficientPixels, retainedQuality?.canReplace(quality) == true { return .satisfied }
        return hasImage ? .preview : .empty
    }

    private func matchesCurrentContent(_ request: GridRenderTransitionImageRequest) -> Bool {
        contentAccess.contentIdentity(request.destinationItem) == request.contentIdentity
            && contentAccess.imageSources(request.destinationItem)?.descriptor(for: request.requiredImageQuality) == request.descriptor
    }

    func apply(
        _ completion: Completion,
        session: GridRenderSession,
        cell: @autoclosure () -> MobilePlayerCollectionBrowserCell?
    ) -> Update {
        let id = completion.representationID
        let request = completion.request
        let store = session.sourceRepresentations
        guard session.generations.content == request.contentGeneration,
              let plane = session.plane, plane.id == request.planeID,
              plane.imageDecodeVariant == request.requiredImageDecodeVariant,
              let load = store.transitionImageLoads[id],
              load.id == completion.loadID, load.request == request else { return .none }
        store.takeImageLoad(for: id)
        guard session.destinationBySource[request.sourceItem] == request.destinationItem,
              let cell = cell(), matchesCurrentContent(request) else { return .none }
        let image = completion.loadedImage
        let action = session.sourceCoverage.imageAction(
            for: id, destination: request.destinationItem,
            hasImage: image?.variant.satisfies(request.requiredImageDecodeVariant) == true,
            hasCarryover: cell.hasCarryoverContent,
            fading: session.fade.alpha > 0,
            locked: store.lockedFallbackRepresentationIDs.contains(id),
            prepared: store.preparedRepresentationIDs.contains(id)
        )
        switch action {
        case .ignore:
            return .none
        case .restoreBase:
            cell.installDeferredBaseImageIfNoIncomingOverlay()
            return .none
        case let .lockFallback(restoreBase):
            if restoreBase { cell.installDeferredBaseImageIfNoIncomingOverlay() }
            return .lockFallback
        case .prepare, .upgrade:
            break
        }
        guard let image else { return .none }
        cell.installTransitionContent(
            image: image.image,
            descriptor: request.descriptor,
            imageDecodeVariant: image.variant,
            usesNativeMetalCardCornerMask: request.descriptor.usesNativeMetalCardPresentation,
            targetAlpha: session.transitionContentAlpha(for: id, alpha: session.fade.alpha),
            animated: action == .upgrade,
            identity: request.contentIdentity
        )
        return action == .upgrade ? .none : .prepared(cell, plane)
    }

    func fallbackCarryoverSource(
        destinationItem: Int,
        isNeeded: Bool,
        destinationImageDecodeVariant: DownloadableMediaImageDecodeVariant,
        sourceImageDecodeVariant: DownloadableMediaImageDecodeVariant,
        sourceItemByDestinationItem: [Int: Int]
    ) -> MobilePlayerBrowserCarryoverContent? {
        guard isNeeded,
              let sourceItem = sourceItemByDestinationItem[destinationItem],
              let contentIdentity = contentAccess.contentIdentity(sourceItem),
              let imageSources = contentAccess.imageSources(sourceItem) else {
            return nil
        }
        var preferredVariants = [destinationImageDecodeVariant.normalized]
        if !sourceImageDecodeVariant.satisfies(
            destinationImageDecodeVariant
        ) {
            preferredVariants.append(sourceImageDecodeVariant.normalized)
        }
        let cachedImage = imageAccess.bestAvailableCachedImage(
            imageSources,
            .highestAvailable,
            preferredVariants: preferredVariants
        )
        guard let cachedImage else { return nil }
        return MobilePlayerBrowserCarryoverContent(
            identity: contentIdentity,
            image: cachedImage.image,
            usesNativeMetalCardCornerMask:
                cachedImage.descriptor.usesNativeMetalCardPresentation
        )
    }
}
