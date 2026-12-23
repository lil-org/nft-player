#if os(tvOS) || os(visionOS)
import Observation
import PlayerMedia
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

    private enum Load: Equatable {
        case image(DownloadableMediaImageDecodeVariant)
        case file(URL)
    }

    private let files: PlayerMediaFileResolver
    private let versions: PlayerMediaFileVersions
    private let dependencies: Dependencies
    private var request: PlayerMediaRequest?
    private var content = Content.loading
    private(set) var fileAvailabilityGeneration = 0
    @ObservationIgnored private var ownsWindow = true
    @ObservationIgnored private var pending: (load: Load, task: Task<Void, Never>?)?
    @ObservationIgnored private var checkingFailureID: UUID?

    init(dependencies: Dependencies = .live()) {
        self.dependencies = dependencies
        versions = PlayerMediaFileVersions(knownFile: dependencies.knownFile)
        files = PlayerMediaFileResolver(
            knownFile: dependencies.knownFile,
            existingFile: dependencies.existingFile,
            file: dependencies.file,
            retainFile: { descriptor in
                guard case .animatedImage = descriptor.media else { return nil }
                return dependencies.fileLease(descriptor)
            }
        )
    }

    isolated deinit { pending?.task?.cancel() }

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
        } else if case let .web(page) = content {
            if page.imageURL != nil, dependencies.knownFile(descriptor) != page.fileURL {
                loadFile(for: descriptor, recheckingDisk: true)
            } else if adjacentChanged {
                refreshAdjacentImage()
            }
        } else {
            loadFile(for: descriptor)
        }
    }

    private func loadFile(for descriptor: Descriptor, refreshing: Bool = false, recheckingDisk: Bool = false) {
        if refreshing || pending != nil || recheckingDisk {
            let missing = recheckingDisk || dependencies.knownFile(descriptor) == nil
            if refreshing, missing, case .fallback = content {
                if pending != nil { showFallback() }
                return
            }
            if refreshing || missing { cancelLoad() }
            if missing, case .web = content {
                versions.cancelPreload()
                content = .loading
            }
        }
        files.resolve(descriptor, policy: .download, recheckingDisk: recheckingDisk) { [weak self] url in
            guard let self else { return }
            guard let url else { return showFallback() }
            useFile(url, for: descriptor)
        }
    }

    private func loadImage(_ descriptor: Descriptor, variant: DownloadableMediaImageDecodeVariant) {
        if let pending, pending.load != .image(variant) { cancelLoad() }
        guard displayedVariant?.satisfies(variant) != true else { return }

        if let cached = dependencies.cachedImage(descriptor) {
            if cached.variant.satisfies(variant) {
                cancelLoad()
                content = .image(cached)
                return
            }
            if displayedVariant == nil { content = .image(cached) }
        }
        guard pending == nil else { return }
        if variant == .playbackPreview, case .fallback = content { content = .loading }
        let task = Task { [weak self, dependencies] in
            guard !Task.isCancelled else { return }
            let image = await dependencies.image(descriptor, variant) { [weak self] preview in
                guard let self, self.request?.descriptor == descriptor, self.pending?.load == .image(.full),
                      self.displayedVariant == nil else { return }
                self.content = .image(preview)
            }
            guard !Task.isCancelled, let self else { return }
            pending = nil
            if let image {
                content = .image(image)
            } else if displayedVariant == nil, variant == .full {
                showFallback()
            }
        }
        pending = (.image(variant), task)
    }

    private var displayedVariant: DownloadableMediaImageDecodeVariant? {
        guard case let .image(entry) = content else { return nil }
        return entry.variant
    }

    private func refreshAdjacentImage() {
        guard case let .web(page) = content, page.imageURL != nil else { return }
        versions.refreshPreload(request?.adjacentImage) { [weak self, id = page.id] version in
            guard let self, case var .web(page) = content, page.id == id,
                  page.nextImageURL != version?.imageURL else { return }
            page.nextImageURL = version?.imageURL
            content = .web(page)
        }
    }

    private var fallbackPreload: ImagePreload? {
        guard let request, let next = request.adjacentImage else { return nil }
        return ImagePreload(current: request.descriptor.url, next: next.url)
    }

    private func showFallback() {
        guard let request else { return }
        cancelLoad()
        versions.cancelPreload()
        files.cancel()
        if case .fallback = content { return }
        content = .fallback(PlayerMediaRequest(request.descriptor).fallbackHTML, preload: fallbackPreload)
    }

    func webPageDidPresent(_ id: UUID) {
        guard case let .web(page) = content, page.id == id, page.imageURL != nil else { return }
        files.didPresent()
    }

    func webPageDidFail(_ id: UUID) async {
        guard case let .web(page) = content, page.id == id, checkingFailureID != id else { return }
        checkingFailureID = id
        defer { if checkingFailureID == id { checkingFailureID = nil } }
        while !Task.isCancelled, case let .web(page) = content, page.id == id, let request {
            await versions.waitForPreparation()
            guard !Task.isCancelled, case let .web(current) = content, current.id == id else { return }
            if page.imageURL != nil {
                let generation = fileAvailabilityGeneration
                let file = await dependencies.existingFile(request.descriptor)
                guard !Task.isCancelled, case let .web(current) = content, current.id == id else { return }
                if generation != fileAvailabilityGeneration { continue }
                if file != page.fileURL {
                    loadFile(for: request.descriptor, recheckingDisk: true)
                    return
                }
            }
            showFallback()
            return
        }
    }

    func reset() {
        cancelLoad()
        versions.cancelPreload()
        files.reset()
        request = nil
        content = .loading
    }

    private func cancelLoad() {
        versions.cancelPreparation()
        pending?.task?.cancel()
        pending = nil
    }

    private func useFile(_ url: URL, for descriptor: Descriptor) {
        guard pending?.load != .file(url) else { return }
        cancelLoad()
        switch descriptor.media {
        case .staticImage:
            return
        case .video:
            let html = DownloadableTokenHTML.createVideoHTML(videoURL: url.absoluteString)
            content = .web(WebPage(html: html, fileURL: url, viewportSize: nil))
        case .animatedImage:
            pending = (.file(url), nil)
            versions.prepare(descriptor, at: url) { [weak self] version, _ in
                guard let self else { return }
                pending = nil
                guard let imageURL = version?.imageURL else { return loadFile(for: descriptor, recheckingDisk: true) }
                if case let .web(page) = content, page.imageURL == imageURL { return }
                let html = DownloadableTokenHTML.createImageHTML(imageURL: imageURL.absoluteString)
                content = .web(WebPage(html: html, fileURL: url, viewportSize: nil, imageURL: imageURL))
                refreshAdjacentImage()
            }
        case .html:
            content = .loading
            let task = Task { [weak self, dependencies] in
                guard !Task.isCancelled else { return }
                let document = await dependencies.renderDocument(descriptor, url)
                guard !Task.isCancelled, let self else { return }
                pending = nil
                guard let document else { return showFallback() }
                content = .web(WebPage(html: document.html, fileURL: url, viewportSize: document.viewportSize))
            }
            pending = (.file(url), task)
        }
    }
}
#endif
