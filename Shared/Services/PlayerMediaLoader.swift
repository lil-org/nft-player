#if os(tvOS) || os(visionOS)
import Observation
import UIKit

@MainActor
final class PlayerImageReadiness {
    private var task: Task<Void, Never>?

    isolated deinit {
        task?.cancel()
    }

    func check(
        _ url: URL,
        evaluate: @escaping @MainActor (String) async -> String?,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard task == nil else { return }
        let script = DownloadableTokenHTML.imageLoadStatusScript(for: url)
        task = Task { [weak self] in
            for delay in [Duration.zero, .milliseconds(50), .milliseconds(200), .milliseconds(750)] {
                if delay > .zero {
                    do { try await Task.sleep(for: delay) } catch { return }
                }
                guard !Task.isCancelled else { return }
                let status = await evaluate(script)
                guard !Task.isCancelled else { return }
                switch status {
                case "loaded":
                    completion(true)
                    return
                case "failed":
                    completion(false)
                    return
                case "stale":
                    self?.task = nil
                    return
                default:
                    continue
                }
            }
            completion(false)
        }
    }
}

@MainActor @Observable
final class PlayerMediaLoader {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor

    struct Dependencies {
        let cachedImage: @MainActor (Descriptor) -> DownloadableMediaImageEntry?
        let image: @MainActor (
            Descriptor, DownloadableMediaImageDecodeVariant, DownloadableMediaCache.PreviewHandler?
        ) async -> DownloadableMediaImageEntry?
        let knownFile: @MainActor (Descriptor) -> URL?
        let existingFile: @MainActor (Descriptor) async -> URL?
        let fileLease: @MainActor (Descriptor) -> DownloadableMediaFileLease
        let file: @MainActor (Descriptor) async -> URL?
        let renderDocument: @MainActor (Descriptor, URL) async -> DownloadableTokenHTMLDocument?

        @MainActor
        static func live(cache: DownloadableMediaCache = .shared) -> Self {
            Self(
                cachedImage: { cache.sharpestCachedDecodedImageEntry(for: $0) },
                image: { descriptor, variant, onPreview in
                    await cache.imageEntry(
                        for: descriptor,
                        policy: variant == .full ? .foreground : .preservingPrefetch,
                        variant: variant,
                        onPreview: onPreview
                    )
                },
                knownFile: cache.knownLocalFileURL(for:),
                existingFile: cache.existingFileURL(for:),
                fileLease: cache.fileLease(for:),
                file: cache.file(for:),
                renderDocument: { descriptor, fileURL in
                    let source = await cache.downloadedSourceURL(for: descriptor)
                    guard !Task.isCancelled else { return nil }
                    return await DownloadableTokenHTML.renderDocument(at: fileURL, baseURL: source.absoluteString)
                }
            )
        }
    }

    struct ImagePreload: Equatable {
        let current: URL
        let next: URL

        var script: String {
            DownloadableTokenHTML.preloadImageScript(current: current, next: next)
        }
    }

    struct WebPage {
        let id = UUID()
        let html: String
        let fileURL: URL
        let viewportSize: CGSize?
        var imageURL: URL?
        var nextImageURL: URL?

        var preload: ImagePreload? {
            guard let imageURL, let nextImageURL else { return nil }
            return ImagePreload(current: imageURL, next: nextImageURL)
        }
    }

    enum Content {
        case loading
        case image(DownloadableMediaImageEntry)
        case web(WebPage)
        case fallback(String, preload: ImagePreload?)
    }

    private enum ImageRecovery {
        case awaitingFile, eligible, attempted
    }

    private let dependencies: Dependencies
    private var request: PlayerMediaRequest?
    private var content = Content.loading
    private(set) var fileAvailabilityGeneration = 0
    @ObservationIgnored private var ownsWindow = true
    @ObservationIgnored private var loadingVariant: DownloadableMediaImageDecodeVariant?
    @ObservationIgnored private var renderingFile: URL?
    @ObservationIgnored private var imageLease: DownloadableMediaFileLease?
    @ObservationIgnored private var imageRecovery = ImageRecovery.awaitingFile
    @ObservationIgnored private var checkingFailureID: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var preloadTask: Task<Void, Never>?

    init(dependencies: Dependencies = .live()) {
        self.dependencies = dependencies
    }

    isolated deinit {
        task?.cancel()
        preloadTask?.cancel()
    }

    func content(for descriptor: Descriptor) -> Content {
        request?.descriptor == descriptor ? content : .loading
    }

    func observeFileAvailability(in cache: DownloadableMediaCache = .shared) async {
        for await notification in cache.notificationCenter.notifications(
            named: .downloadableMediaCacheFileAvailabilityDidChange
        ) {
            guard !Task.isCancelled else { return }
            handleFileAvailabilityChange(notification, cache: cache)
        }
    }

    func handleFileAvailabilityChange(_ notification: Notification, cache: DownloadableMediaCache) {
        guard let request else { return }
        let changes = request.changes(in: notification, cache: cache)
        if changes.current {
            fileAvailabilityGeneration &+= 1
            if case .animatedImage = request.descriptor.media {
                if renderingFile != nil { cancelLoad() }
                loadFile(for: request.descriptor, refreshing: true)
            } else {
                load(request, ownsWindow: ownsWindow)
            }
        }
        if changes.adjacent { refreshAdjacentImage() }
    }

    func load(_ request: PlayerMediaRequest, ownsWindow: Bool = true) {
        let descriptor = request.descriptor
        if self.request?.descriptor != descriptor { reset() }
        let adjacentChanged = self.request?.adjacentImage != request.adjacentImage
        let ownershipChanged = self.ownsWindow != ownsWindow
        self.request = request
        self.ownsWindow = ownsWindow
        if adjacentChanged, case let .fallback(html, _) = content {
            content = .fallback(html, preload: fallbackPreload)
            if !ownershipChanged { return }
        }
        if descriptor.isStaticImage {
            loadImage(descriptor, variant: ownsWindow ? .full : .playbackPreview)
            return
        }
        if case let .web(page) = content {
            if recoverEvictedImage(page) { return }
            if adjacentChanged { refreshAdjacentImage() }
            return
        }
        loadFile(for: descriptor)
    }

    private func recoverEvictedImage(_ page: WebPage) -> Bool {
        guard page.imageURL != nil, let request,
              dependencies.knownFile(request.descriptor) != page.fileURL else { return false }
        requestFile(for: request.descriptor)
        return true
    }

    private func loadFile(for descriptor: Descriptor, refreshing: Bool = false) {
        if case .fallback = content, refreshing || imageRecovery == .attempted,
           dependencies.knownFile(descriptor) == nil {
            if task == nil { imageLease = nil }
            return
        }
        if case .animatedImage = descriptor.media, imageLease == nil {
            imageLease = dependencies.fileLease(descriptor)
        }
        if let fileURL = dependencies.knownFile(descriptor) {
            useFile(fileURL, for: descriptor)
        } else {
            requestFile(for: descriptor)
        }
    }

    private func requestFile(for descriptor: Descriptor) {
        if renderingFile != nil { cancelLoad() }
        guard task == nil else { return }
        if case .animatedImage = descriptor.media {
            switch imageRecovery {
            case .awaitingFile: break
            case .eligible: imageRecovery = .attempted
            case .attempted:
                showFallback()
                return
            }
        }
        if case .web = content {
            cancelPreload()
            content = .loading
        }
        task = Task { [weak self, dependencies] in
            guard !Task.isCancelled else { return }
            let fileURL = await dependencies.file(descriptor)
            guard !Task.isCancelled, let self else { return }
            task = nil
            guard let fileURL else {
                showFallback()
                return
            }
            useFile(fileURL, for: descriptor)
        }
    }

    private func loadImage(_ descriptor: Descriptor, variant: DownloadableMediaImageDecodeVariant) {
        if let loadingVariant, loadingVariant != variant { cancelLoad() }
        guard displayedVariant?.satisfies(variant) != true else { return }

        if let cached = dependencies.cachedImage(descriptor) {
            if cached.variant.satisfies(variant) {
                cancelLoad()
                content = .image(cached)
                return
            }
            if displayedVariant == nil { content = .image(cached) }
        }
        guard task == nil else { return }
        if variant == .playbackPreview, case .fallback = content { content = .loading }
        loadingVariant = variant
        task = Task { [weak self, dependencies] in
            guard !Task.isCancelled else { return }
            let image = await dependencies.image(descriptor, variant) { [weak self] preview in
                guard let self, self.request?.descriptor == descriptor, self.loadingVariant == .full,
                      self.displayedVariant == nil else { return }
                self.content = .image(preview)
            }
            guard !Task.isCancelled, let self else { return }
            task = nil
            loadingVariant = nil
            if let image {
                content = .image(image)
            } else if displayedVariant == nil, variant == .full {
                showFallback()
            }
        }
    }

    private var displayedVariant: DownloadableMediaImageDecodeVariant? {
        guard case let .image(entry) = content else { return nil }
        return entry.variant
    }

    private func prepareAnimatedImage(at fileURL: URL, for descriptor: Descriptor) {
        if imageRecovery == .awaitingFile { imageRecovery = .eligible }
        renderingFile = fileURL
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let version = await PlayerMediaMetadata.FileVersion.load(fileURL: fileURL, descriptor: descriptor)
            guard !Task.isCancelled, let self else { return }
            task = nil
            renderingFile = nil
            guard dependencies.knownFile(descriptor) == fileURL else {
                requestFile(for: descriptor)
                return
            }
            let imageURL = version.imageURL
            if case let .web(page) = content, page.imageURL == imageURL { return }
            content = .web(WebPage(
                html: DownloadableTokenHTML.createImageHTML(imageURL: imageURL.absoluteString),
                fileURL: fileURL, viewportSize: nil, imageURL: imageURL
            ))
            refreshAdjacentImage()
        }
    }

    private func refreshAdjacentImage() {
        guard case let .web(page) = content, page.imageURL != nil else { return }
        cancelPreload()
        guard let next = request?.adjacentImage, let url = dependencies.knownFile(next) else {
            updatePreload(nil, for: page.id)
            return
        }
        let pageID = page.id
        preloadTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let version = await PlayerMediaMetadata.FileVersion.load(fileURL: url, descriptor: next)
            guard !Task.isCancelled, let self else { return }
            preloadTask = nil
            updatePreload(dependencies.knownFile(next) == url ? version.imageURL : nil, for: pageID)
        }
    }

    private func updatePreload(_ url: URL?, for id: UUID) {
        guard case var .web(page) = content, page.id == id, page.nextImageURL != url else { return }
        page.nextImageURL = url
        content = .web(page)
    }

    private var fallbackPreload: ImagePreload? {
        guard let request, let next = request.adjacentImage else { return nil }
        return ImagePreload(current: request.descriptor.url, next: next.url)
    }

    private func showFallback() {
        guard let request else { return }
        cancelLoad()
        cancelPreload()
        imageLease = nil
        if case .fallback = content { return }
        content = .fallback(PlayerMediaRequest(request.descriptor).fallbackHTML, preload: fallbackPreload)
    }

    func webPageDidPresent(_ id: UUID) {
        guard case let .web(page) = content, page.id == id, page.imageURL != nil else { return }
        imageRecovery = .eligible
    }

    func webPageDidFail(_ id: UUID) async {
        guard case let .web(page) = content, page.id == id, checkingFailureID != id else { return }
        checkingFailureID = id
        defer { if checkingFailureID == id { checkingFailureID = nil } }
        while !Task.isCancelled, case let .web(page) = content, page.id == id, let request {
            if let versionCheck = task {
                await versionCheck.value
                continue
            }
            if page.imageURL != nil {
                let generation = fileAvailabilityGeneration
                let file = await dependencies.existingFile(request.descriptor)
                guard !Task.isCancelled, case let .web(current) = content, current.id == id else { return }
                if generation != fileAvailabilityGeneration { continue }
                if file != page.fileURL {
                    requestFile(for: request.descriptor)
                    return
                }
            }
            showFallback()
            return
        }
    }

    func reset() {
        cancelLoad()
        cancelPreload()
        imageLease = nil
        imageRecovery = .awaitingFile
        request = nil
        content = .loading
    }

    private func cancelPreload() {
        preloadTask?.cancel()
        preloadTask = nil
    }

    private func cancelLoad() {
        task?.cancel()
        task = nil
        loadingVariant = nil
        renderingFile = nil
    }

    private func useFile(_ fileURL: URL, for descriptor: Descriptor) {
        guard renderingFile != fileURL else { return }
        cancelLoad()
        switch descriptor.media {
        case .staticImage:
            return
        case .animatedImage:
            prepareAnimatedImage(at: fileURL, for: descriptor)
        case .video:
            content = .web(WebPage(
                html: DownloadableTokenHTML.createVideoHTML(videoURL: fileURL.absoluteString),
                fileURL: fileURL, viewportSize: nil
            ))
        case .html:
            renderingFile = fileURL
            content = .loading
            task = Task { [weak self, dependencies] in
                guard !Task.isCancelled else { return }
                let document = await dependencies.renderDocument(descriptor, fileURL)
                guard !Task.isCancelled, let self else { return }
                task = nil
                renderingFile = nil
                guard let document else {
                    showFallback()
                    return
                }
                content = .web(WebPage(
                    html: document.html, fileURL: fileURL,
                    viewportSize: document.viewportSize
                ))
            }
        }
    }
}
#endif
