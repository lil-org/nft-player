#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import PlayerMedia
import WebKit

nonisolated struct PlayerVideoInterruption: Equatable, Sendable {
    let position: TimeInterval
    let isStall: Bool
}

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

    private static var bufferingCheck: String {
        """
        function isBuffering() {
            return !document.hidden && !video.paused && !video.ended && video.playbackRate !== 0
                && video.readyState < HTMLMediaElement.HAVE_FUTURE_DATA;
        }
        """
    }

    func checkPlayerVideoStall(at position: TimeInterval, completion: @escaping @MainActor (TimeInterval?) -> Void) {
        callAsyncJavaScript(
            """
            const video = document.getElementById("\(DownloadableTokenHTML.videoElementId)");
            if (!(video instanceof HTMLVideoElement)) return position;
            if (video.error) return video.currentTime;
            \(Self.bufferingCheck)
            return isBuffering() && video.currentTime === position ? position : null;
            """,
            arguments: ["position": position], in: nil, in: .page
        ) { result in
            switch result {
            case let .success(value): completion(value as? TimeInterval)
            case .failure: completion(position)
            }
        }
    }

    func observePlayerVideoFailure(
        includingStalls: Bool = true,
        _ completion: @escaping @MainActor (PlayerVideoInterruption?) -> Void
    ) {
        callAsyncJavaScript(
            """
            const video = document.getElementById("\(DownloadableTokenHTML.videoElementId)");
            if (!(video instanceof HTMLVideoElement)) return includingStalls ? { position: 0, isStall: false } : null;
            video.cancelFailureObservation?.();
            const interruption = isStall => ({ position: video.currentTime, isStall });
            if (video.error) return interruption(false);
            return await new Promise(resolve => {
                const listeners = new AbortController();
                const options = { signal: listeners.signal };
                let timer, position;
                function finish(result) {
                    clearTimeout(timer);
                    listeners.abort();
                    delete video.cancelFailureObservation;
                    resolve(result);
                }
                video.cancelFailureObservation = () => finish(null);
                \(Self.bufferingCheck)
                function checkProgress() {
                    const buffering = isBuffering();
                    if (buffering && timer != null && video.currentTime === position) return;
                    clearTimeout(timer);
                    timer = null;
                    if (!buffering) return;
                    position = video.currentTime;
                    timer = setTimeout(() => {
                        timer = null;
                        if (isBuffering() && video.currentTime === position) finish(interruption(true));
                        else checkProgress();
                    }, 2000);
                }
                video.addEventListener("error", () => finish(interruption(false)), options);
                window.addEventListener("pagehide", () => finish(null), options);
                if (!includingStalls) return;
                document.addEventListener("visibilitychange", checkProgress, options);
                for (const name of ["waiting", "stalled", "timeupdate", "playing", "pause", "ratechange", "canplay"]) {
                    video.addEventListener(name, checkProgress, options);
                }
                checkProgress();
            });
            """,
            arguments: ["includingStalls": includingStalls],
            in: nil,
            in: .page
        ) { result in
            guard let value = (try? result.get()) as? [String: Any],
                  let position = value["position"] as? TimeInterval,
                  let isStall = value["isStall"] as? Bool else {
                completion(nil)
                return
            }
            completion(PlayerVideoInterruption(position: position, isStall: isStall))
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
        let cache: DownloadableMediaCache
        let knownFile: (Descriptor) -> URL?
        let existingFile: (Descriptor) async -> URL?
        let fileVersion: (URL, Descriptor) async -> Version
        let videoSize: (URL) async -> CGSize?
        let document: (Descriptor, URL) async -> DownloadableTokenHTMLDocument?

        static func live(
            cache: DownloadableMediaCache,
            fitsHTMLToViewport: Bool,
            fileVersion: @escaping (URL, Descriptor) async -> Version = Version.load
        ) -> Self {
            Self(
                cache: cache,
                knownFile: cache.knownLocalFileURL(for:),
                existingFile: cache.existingFileURL(for:),
                fileVersion: fileVersion,
                videoSize: { await DownloadableMediaVideoLayout.displaySize(at: $0) },
                document: { descriptor, file in
                    let url = await cache.downloadedSourceURL(for: descriptor)
                    guard !Task.isCancelled else { return nil }
                    return await DownloadableTokenHTML.renderDocument(
                        at: file, baseURL: url.absoluteString, includesViewportSizeInDocument: fitsHTMLToViewport
                    )
                }
            )
        }
    }

    struct Load: Equatable {
        fileprivate let id = UUID()
        let version: Version
        let imageSize: CGSize?

        var imageHTML: String {
            DownloadableTokenHTML.createImageHTML(imageURL: version.imageURL.absoluteString)
        }
    }

    private enum State {
        case pending(Load)
        case displayed(Load)
    }

    weak var presenter: (any PlayerLocalMediaPresenter)?
    let files: PlayerMediaFileResolver
    private let sources: Sources
    private var state: State?
    private let versions: PlayerMediaFileVersions
    private var documentTask: Task<Void, Never>?
    private var videoTask: Task<Void, Never>?
    private var videoSizes = PlayerMediaMetadata.VideoSizeCache()
    private var preloadTarget: (id: UUID, version: Version)?

    init(sources: Sources, leaseFiles: Bool = false) {
        self.sources = sources
        files = PlayerMediaFileResolver(
            knownFile: { sources.knownFile($0) },
            existingFile: { await sources.existingFile($0) },
            file: sources.cache.file(for:),
            retainFile: { leaseFiles ? sources.cache.fileLease(for: $0) : nil }
        )
        versions = PlayerMediaFileVersions(
            knownFile: { sources.knownFile($0) },
            read: { await sources.fileVersion($0, $1) },
            existingFile: { await sources.existingFile($0) }
        )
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
        files.reset()
        clearPresentation()
    }

    func cancel() {
        files.cancel()
        clearPresentation()
    }

    func clearPresentation() {
        cancelPreparation()
        documentTask?.cancel()
        documentTask = nil
        videoTask?.cancel()
        videoTask = nil
        versions.cancelPreload()
        preloadTarget = nil
        state = nil
    }

    func cancelPreparation() {
        versions.cancelPreparation()
    }

    func prepare(_ descriptor: Descriptor, at fileURL: URL, measureImage: Bool = false) {
        let measure: (@Sendable (URL) async -> CGSize?)? = if measureImage && current == nil {
            { url in await PlayerMediaMetadata.imageSize(at: url, allowSVGFallback: true) }
        } else { nil }
        versions.prepare(descriptor, at: fileURL, measure: measure) { [weak self] version, size in
            guard let self else { return }
            guard let version else {
                invalidate()
                return
            }
            if current?.version == version { return }
            if current != nil {
                invalidate()
                return
            }
            let load = Load(version: version, imageSize: size)
            state = .pending(load)
            presenter?.presentLocalMedia(load)
        }
    }

    func refreshPreload(_ neighbor: Descriptor?) {
        guard isDisplayed else { return }
        if preloadTarget?.version.descriptor != neighbor { preloadTarget = nil }
        versions.refreshPreload(neighbor) { [weak self] version in
            guard let self else { return }
            guard let version else {
                preloadTarget = nil
                return
            }
            preload(version)
        }
    }

    private func preload(_ next: Version) {
        guard preloadTarget?.version != next else { return }
        let id = UUID()
        preloadTarget = (id, next)
        presenter?.preloadLocalImage(next) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                guard let self, preloadTarget?.id == id else { return }
                let version = await sources.fileVersion(next.fileURL, next.descriptor)
                guard preloadTarget?.id == id else { return }
                if sources.knownFile(next.descriptor) != next.fileURL {
                    preloadTarget = nil
                } else if version != next {
                    preload(version)
                } else if !succeeded {
                    preloadTarget = nil
                }
            }
        }
    }

    private func invalidate() {
        clearPresentation()
        presenter?.localMediaDidChange()
    }

    func validate(_ load: Load, outcome: PlayerMediaPresentation.Outcome? = nil) async -> Bool {
        guard outcome != .stale, !isDisplayed, current == load else { return false }
        let valid = await versions.isCurrent(load.version)
        guard !Task.isCancelled, !isDisplayed, current == load else { return false }
        if !valid {
            invalidate()
        } else if let outcome {
            files.finishPresentation(outcome, for: load.version.descriptor)
            if outcome.isPresented { state = .displayed(load) }
        }
        return valid
    }

    func renderDocument(_ load: Load, completion: @escaping (DownloadableTokenHTMLDocument?) -> Void) {
        documentTask?.cancel()
        documentTask = Task { [weak self, sources] in
            guard !Task.isCancelled else { return }
            let document = await sources.document(load.version.descriptor, load.version.fileURL)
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
            let valid = await versions.isCurrent(load.version)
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
