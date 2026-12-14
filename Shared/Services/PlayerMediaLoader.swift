import Observation
import UIKit

@MainActor @Observable
final class PlayerMediaLoader {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor

    struct Dependencies {
        let cachedImage: @MainActor (Descriptor) -> UIImage?
        let image: @MainActor (Descriptor) async -> UIImage?
        let knownFile: @MainActor (Descriptor) -> URL?
        let file: @MainActor (Descriptor) async -> URL?
        let renderDocument: @MainActor (Descriptor, URL) async -> DownloadableTokenHTMLDocument?

        static var live: Self {
            Self(
                cachedImage: { DownloadableMediaCache.shared.cachedDecodedImage(for: $0) },
                image: { await DownloadableMediaCache.shared.image(for: $0) },
                knownFile: { DownloadableMediaCache.shared.knownLocalFileURL(for: $0) },
                file: { descriptor in
                    let cache = DownloadableMediaCache.shared
                    if let existing = await cache.existingFileURL(for: descriptor) { return existing }
                    guard !Task.isCancelled else { return nil }
                    return await cache.file(for: descriptor)
                },
                renderDocument: { descriptor, fileURL in
                    let source = await DownloadableMediaCache.shared.downloadedSourceURL(for: descriptor)
                    guard !Task.isCancelled else { return nil }
                    return await DownloadableTokenHTML.renderDocument(at: fileURL, baseURL: source.absoluteString)
                }
            )
        }
    }

    struct WebPage {
        let id = UUID()
        let html: String
        let fileURL: URL
        let viewportSize: CGSize?
        let nextImageURL: URL?
    }

    enum Content {
        case loading
        case image(UIImage)
        case web(WebPage)
        case fallback
    }

    private let dependencies: Dependencies
    private var descriptor: Descriptor?
    private var content = Content.loading
    @ObservationIgnored private var adjacentImage: Descriptor?
    @ObservationIgnored private var renderingFile: URL?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(dependencies: Dependencies = .live) {
        self.dependencies = dependencies
    }

    isolated deinit {
        task?.cancel()
    }

    func content(for descriptor: Descriptor) -> Content {
        self.descriptor == descriptor ? content : .loading
    }

    func load(_ descriptor: Descriptor, adjacentImage: Descriptor? = nil) {
        if self.descriptor != descriptor {
            reset()
            self.descriptor = descriptor
        }
        let adjacentChanged = self.adjacentImage != adjacentImage
        self.adjacentImage = adjacentImage
        switch content {
        case .image:
            return
        case .web:
            if adjacentChanged { refreshAdjacentImage() }
            return
        case .loading, .fallback:
            break
        }

        if descriptor.isStaticImage {
            if let image = dependencies.cachedImage(descriptor) {
                cancelLoad()
                content = .image(image)
            } else if task == nil {
                task = Task { [weak self, dependencies] in
                    guard !Task.isCancelled else { return }
                    let image = await dependencies.image(descriptor)
                    guard !Task.isCancelled, let self else { return }
                    task = nil
                    content = image.map(Content.image) ?? .fallback
                }
            }
        } else if let fileURL = dependencies.knownFile(descriptor) {
            useFile(fileURL, for: descriptor)
        } else {
            if renderingFile != nil { cancelLoad() }
            guard task == nil else { return }
            task = Task { [weak self, dependencies] in
                guard !Task.isCancelled else { return }
                let fileURL = await dependencies.file(descriptor)
                guard !Task.isCancelled, let self else { return }
                task = nil
                guard let fileURL else {
                    content = .fallback
                    return
                }
                useFile(fileURL, for: descriptor)
            }
        }
    }

    func refreshAdjacentImage() {
        guard let descriptor, case .animatedImage = descriptor.media,
              case let .web(page) = content,
              let fileURL = dependencies.knownFile(descriptor) else { return }
        let nextImageURL = adjacentImage.flatMap(dependencies.knownFile)
        guard fileURL != page.fileURL || nextImageURL != page.nextImageURL else { return }
        showAnimatedImage(fileURL, nextImageURL: nextImageURL)
    }

    func webPageDidFail(_ id: UUID) {
        guard case let .web(page) = content, page.id == id else { return }
        content = .fallback
    }

    func reset() {
        cancelLoad()
        descriptor = nil
        adjacentImage = nil
        content = .loading
    }

    private func cancelLoad() {
        task?.cancel()
        task = nil
        renderingFile = nil
    }

    private func useFile(_ fileURL: URL, for descriptor: Descriptor) {
        guard renderingFile != fileURL else { return }
        cancelLoad()
        switch descriptor.media {
        case .staticImage:
            return
        case .animatedImage:
            showAnimatedImage(fileURL, nextImageURL: adjacentImage.flatMap(dependencies.knownFile))
        case .video:
            content = .web(WebPage(
                html: DownloadableTokenHTML.createVideoHTML(videoURL: fileURL.absoluteString),
                fileURL: fileURL, viewportSize: nil, nextImageURL: nil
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
                    content = .fallback
                    return
                }
                content = .web(WebPage(
                    html: document.html, fileURL: fileURL,
                    viewportSize: document.viewportSize, nextImageURL: nil
                ))
            }
        }
    }

    private func showAnimatedImage(_ fileURL: URL, nextImageURL: URL?) {
        let html = DownloadableTokenHTML.createImageHTML(
            imageURL: fileURL.absoluteString,
            nextImageURL: nextImageURL?.absoluteString
        )
        content = .web(WebPage(
            html: html, fileURL: fileURL, viewportSize: nil, nextImageURL: nextImageURL
        ))
    }
}
