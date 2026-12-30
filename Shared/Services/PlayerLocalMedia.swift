#if os(iOS) || os(macOS) || os(visionOS)
import CoreGraphics
import Foundation
import PlayerMedia
import PlayerMediaCache
import WebKit

@MainActor
extension WKWebView {
    func preloadPlayerImage(_ imageURL: URL, completion: @escaping (Bool) -> Void = { _ in }) {
        callAsyncJavaScript(
            PlayerMediaHTML.preloadImageJavaScript,
            arguments: ["imageURL": imageURL.absoluteString],
            in: nil, in: .page
        ) { result in
            completion((try? result.get()) as? Bool == true)
        }
    }

    func checkPlayerVideoStall(at position: TimeInterval, completion: @escaping @MainActor (TimeInterval?) -> Void) {
        callAsyncJavaScript(
            "return \(PlayerVideoSignals.stallCheck(at: position));",
            arguments: [:], in: nil, in: .page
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
            if (document.readyState === "loading") {
                await new Promise(resolve => document.addEventListener("DOMContentLoaded", () => resolve(), { once: true }));
            }
            const video = document.getElementById("\(PlayerMediaHTML.videoElementId)");
            if (!(video instanceof HTMLVideoElement)) return includingStalls ? { position: 0, isStall: false } : null;
            video.cancelFailureObservation?.();
            const interruption = isStall => ({ position: video.currentTime, isStall });
            if (video.error) return interruption(false);
            return await new Promise(resolve => {
                const listeners = new AbortController();
                const options = { signal: listeners.signal };
                function finish(result) {
                    listeners.abort();
                    delete video.cancelFailureObservation;
                    resolve(result);
                }
                video.cancelFailureObservation = () => finish(null);
                \(PlayerVideoSignals.stallObserver)
                video.addEventListener("error", () => finish(interruption(false)), options);
                window.addEventListener("pagehide", () => finish(null), options);
                if (includingStalls) observeStalls(() => finish(interruption(true)), options);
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

#endif

#if os(iOS) || os(macOS)
@MainActor
protocol PlayerLocalMediaPresenter: PlayerMediaRecoveryPresenter {
    func presentLocalMedia(_ load: PlayerLocalMedia.Load, replacing source: PlayerMediaRecoverySession.Playback.Source)
    func resumeRemoteMedia()
    func localMediaDidChange()
    func preloadLocalImage(_ version: PlayerLocalMedia.Version, completion: @escaping (Bool) -> Void)
    func applyVideoSize(_ size: CGSize)
}

@MainActor
final class PlayerLocalMedia {
    typealias Descriptor = PlayerMediaDescriptor
    typealias Version = PlayerMediaMetadata.FileVersion

    @MainActor
    struct Sources {
        let cache: DownloadableMediaCache
        let knownFile: (Descriptor) -> URL?
        let existingFile: (Descriptor) async -> URL?
        let fileVersion: (URL, Descriptor) async -> Version
        let videoSize: (URL) async -> CGSize?
        let document: (Descriptor, URL) async -> PlayerMediaHTML.Document?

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
                    return await PlayerMediaHTML.renderDocument(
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
            PlayerMediaHTML.createImageHTML(imageURL: version.imageURL.absoluteString)
        }
    }

    private enum State {
        case pending(Load)
        case displayed(Load)
    }

    weak var presenter: (any PlayerLocalMediaPresenter)? {
        didSet { recovery.presenter = presenter }
    }
    let recovery: PlayerMediaRecoverySession
    private let sources: Sources
    private var state: State?
    var versions: PlayerMediaFileVersions { recovery.versions }
    private var documentTask: Task<Void, Never>?
    private var videoTask: Task<Void, Never>?
    private var videoSizes = PlayerMediaMetadata.VideoSizeCache()
    private var preloadTarget: (id: UUID, version: Version)?

    init(sources: Sources, mode: PlayerMediaRecoverySession.Mode = .desktop) {
        self.sources = sources
        let files = PlayerMediaFileResolver(
            knownFile: { sources.knownFile($0) },
            generation: sources.cache.fileGeneration(for:),
            existingFile: { await sources.existingFile($0) },
            file: sources.cache.file(for:),
            readVersion: { await sources.fileVersion($0, $1) },
            verifyMissingMetadata: true,
            windowFailure: sources.cache.windowDownloadFailure(for:),
            discardFile: sources.cache.discardFailedWebMedia,
            retainFile: { mode == .externalDisplay ? sources.cache.fileLease(for: $0) : nil }
        )
        recovery = PlayerMediaRecoverySession(files: files, mode: mode)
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
        recovery.reset()
        clearPresentation()
    }

    func cancel() {
        recovery.cancelFile()
        clearPresentation()
    }

    func clearPresentation(keepingPreparation: Bool = false) {
        if !keepingPreparation { cancelPreparation() }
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

    func preparedReplacement() -> Load? {
        guard let load = current else { return nil }
        guard versions.knownRevision(for: load.version.descriptor) == load.version.revision else {
            clearPresentation(keepingPreparation: true)
            return nil
        }
        return load
    }

    func recover(
        _ load: Load, failure: PlayerMediaFailure,
        policy: PlayerMediaRecoverySession.FailurePolicy = .allowFallback
    ) {
        guard current == load, recovery.selection?.descriptor == load.version.descriptor else { return }
        clearPresentation(keepingPreparation: true)
        recovery.localFailure(load.version, failure: failure, policy: policy)
    }

    func resolveReplacement(_ load: Load?) {
        let playback = recovery.playback
        if let load, recovery.mode != .desktop, load.version == playback.failedVersion, playback.isStalled {
            clearPresentation()
            return recovery.fileUnavailable()
        }
        let previous = playback.source
        recovery.replace(with: load?.version, isCurrent: { [weak self] in
            guard let self, current == load else { return false }
            guard let preparing = versions.preparingRevision else { return true }
            return preparing == load?.version.revision
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .play:
                if let load { presenter?.presentLocalMedia(load, replacing: previous) }
            case .resumed:
                clearPresentation()
                presenter?.resumeRemoteMedia()
            case .ignore, .unavailable:
                if recovery.mode == .desktop {
                    clearPresentation()
                } else if load != nil {
                    cancel()
                }
                if result == .unavailable || (recovery.mode == .desktop && recovery.playback.source == .local) {
                    recovery.replacementUnavailable()
                }
            }
        }
    }

    func prepare(_ descriptor: Descriptor, at revision: PlayerMediaFileRevision, measureImage: Bool = false) {
        let measure: (@Sendable (URL) async -> CGSize?)? = if measureImage && current == nil {
            { url in await PlayerMediaMetadata.imageSize(at: url, allowSVGFallback: true) }
        } else { nil }
        versions.prepare(descriptor, at: revision, measure: measure) { [weak self] version, size in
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
            resolveReplacement(load)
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
                let version = await versions.readVersion(at: next.fileURL, for: next.descriptor)
                guard preloadTarget?.id == id else { return }
                guard let version else {
                    preloadTarget = nil
                    return
                }
                if version != next {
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
            recovery.finishPresentation(outcome)
            if outcome.isPresented { state = .displayed(load) }
        }
        return valid
    }

    func renderDocument(_ load: Load, completion: @escaping (PlayerMediaHTML.Document?) -> Void) {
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
              versions.knownRevision(for: version.descriptor) == version.revision else { return false }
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
