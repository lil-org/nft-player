#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import WebKit

@MainActor
extension WKWebView {
    func preloadPlayerImage(_ imageURL: URL, completion: @escaping (Bool) -> Void = { _ in }) {
        callAsyncJavaScript(
            DownloadableTokenHTML.preloadImageJavaScript,
            arguments: ["imageURL": imageURL.absoluteString],
            in: nil, in: .page
        ) { result in
            completion((try? result.get()) as? Bool == true)
        }
    }
}

@MainActor
protocol PlayerLocalMediaPresenter: AnyObject {
    func presentLocalMedia(_ load: PlayerLocalMedia.Load)
    func localMediaDidChange()
    func preloadLocalImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void)
    func applyVideoSize(_ size: CGSize)
}

@MainActor
final class PlayerLocalMedia {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor
    typealias Version = PlayerMediaMetadata.FileVersion

    @MainActor
    struct Sources {
        let knownFile: (Descriptor) -> URL?
        let fileVersion: (URL, Descriptor) async -> Version
        let videoSize: (URL) async -> CGSize?
        let downloadedSourceURL: (Descriptor) async -> URL
        let renderDocument: (URL, String) async -> DownloadableTokenHTMLDocument?
    }

    struct Load: Equatable {
        fileprivate let id = UUID()
        let version: Version
        let imageSize: CGSize?

        var imageHTML: String {
            DownloadableTokenHTML.createImageHTML(imageURL: version.imageURL.absoluteString)
        }
    }

    private struct Preparation: Equatable {
        let descriptor: Descriptor
        let fileURL: URL
    }

    private enum State {
        case pending(Load)
        case displayed(Load)
    }

    weak var presenter: (any PlayerLocalMediaPresenter)?
    private let sources: Sources
    private var state: State?
    private var preparation: (key: Preparation, task: Task<Void, Never>)?
    private var documentTask: Task<Void, Never>?
    private var videoTask: Task<Void, Never>?
    private var videoSizes = PlayerMediaMetadata.VideoSizeCache()
    private var preloadTask: Task<Void, Never>?
    private var pendingPreload: (id: UUID, version: Version)?
    private var preloaded: Version?

    init(sources: Sources) {
        self.sources = sources
    }

    isolated deinit {
        reset()
    }

    var current: Load? {
        switch state {
        case .pending(let load), .displayed(let load): load
        case nil: nil
        }
    }

    var isDisplayed: Bool {
        if case .displayed = state { return true }
        return false
    }

    func reset() {
        cancelPreparation()
        documentTask?.cancel()
        documentTask = nil
        videoTask?.cancel()
        videoTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        pendingPreload = nil
        preloaded = nil
        state = nil
    }

    func cancelPreparation() {
        preparation?.task.cancel()
        preparation = nil
    }

    func prepare(_ descriptor: Descriptor, at fileURL: URL, measureImage: Bool = false) {
        let key = Preparation(descriptor: descriptor, fileURL: fileURL)
        guard preparation?.key != key else { return }
        cancelPreparation()

        let needsSize = measureImage && current == nil
        let task = Task { [weak self, sources] in
            guard !Task.isCancelled else { return }
            async let size = needsSize ? PlayerMediaMetadata.imageSize(at: fileURL, allowSVGFallback: true) : nil
            let version = await sources.fileVersion(fileURL, descriptor)
            let imageSize = await size
            guard !Task.isCancelled, let self else { return }
            preparation = nil
            guard sources.knownFile(descriptor) == fileURL else {
                invalidate()
                return
            }
            if current?.version == version { return }
            if current != nil {
                invalidate()
                return
            }
            let load = Load(version: version, imageSize: imageSize)
            state = .pending(load)
            presenter?.presentLocalMedia(load)
        }
        preparation = (key, task)
    }

    func refreshPreload(_ neighbor: Descriptor?) {
        guard isDisplayed else { return }
        preloadTask?.cancel()
        preloadTask = nil
        guard let neighbor, let url = sources.knownFile(neighbor) else {
            pendingPreload = nil
            preloaded = nil
            return
        }
        if pendingPreload?.version.fileURL != url { pendingPreload = nil }
        if preloaded?.fileURL != url { preloaded = nil }
        preloadTask = Task { [weak self, sources] in
            guard !Task.isCancelled else { return }
            let version = await sources.fileVersion(url, neighbor)
            guard !Task.isCancelled, let self else { return }
            preloadTask = nil
            guard sources.knownFile(neighbor) == url else { return }
            preload(version)
        }
    }

    private func preload(_ next: Version) {
        guard pendingPreload?.version != next, preloaded != next else { return }
        let id = UUID()
        preloaded = nil
        pendingPreload = (id, next)
        presenter?.preloadLocalImage(next) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                guard let self, pendingPreload?.id == id else { return }
                let version = await sources.fileVersion(next.fileURL, next.descriptor)
                guard pendingPreload?.id == id else { return }
                pendingPreload = nil
                guard sources.knownFile(next.descriptor) == next.fileURL else { return }
                if version != next {
                    preload(version)
                } else if succeeded {
                    preloaded = next
                }
            }
        }
    }

    private func invalidate() {
        reset()
        presenter?.localMediaDidChange()
    }

    private func isCurrent(_ load: Load) async -> Bool {
        let version = load.version
        guard sources.knownFile(version.descriptor) == version.fileURL else { return false }
        let latest = await sources.fileVersion(version.fileURL, version.descriptor)
        while !Task.isCancelled, current == load, let task = preparation?.task {
            await task.value
        }
        return latest == version && sources.knownFile(version.descriptor) == version.fileURL
    }

    func validate(_ load: Load) async -> Bool {
        guard !isDisplayed, current == load else { return false }
        let valid = await isCurrent(load)
        guard !Task.isCancelled, !isDisplayed, current == load else { return false }
        if !valid { invalidate() }
        return valid
    }

    func didPresent(_ load: Load) async -> Bool {
        guard await validate(load) else { return false }
        state = .displayed(load)
        return true
    }

    func renderDocument(_ load: Load, completion: @escaping (DownloadableTokenHTMLDocument?) -> Void) {
        documentTask?.cancel()
        documentTask = Task { [weak self, sources] in
            guard !Task.isCancelled else { return }
            let url = await sources.downloadedSourceURL(load.version.descriptor)
            guard !Task.isCancelled else { return }
            let document = await sources.renderDocument(load.version.fileURL, url.absoluteString)
            guard !Task.isCancelled, let self, await validate(load) else { return }
            documentTask = nil
            completion(document)
        }
    }

    @discardableResult
    func reapplyVideoSize() -> Bool {
        guard let version = current?.version, let size = videoSizes[version],
              sources.knownFile(version.descriptor) == version.fileURL else { return false }
        presenter?.applyVideoSize(size)
        return true
    }

    func loadVideoSize(_ load: Load, priority: TaskPriority? = nil, onMiss: () -> Void = {}) {
        guard !reapplyVideoSize(), videoTask == nil else { return }
        onMiss()
        videoTask = Task(priority: priority) { [weak self, sources] in
            guard !Task.isCancelled else { return }
            let size = await sources.videoSize(load.version.fileURL)
            guard !Task.isCancelled, let self, current == load else { return }
            let valid = await isCurrent(load)
            guard !Task.isCancelled, current == load else { return }
            videoTask = nil
            guard valid else {
                invalidate()
                return
            }
            guard let size else { return }
            videoSizes.insert(size, for: load.version)
            presenter?.applyVideoSize(size)
        }
    }
}
#endif
