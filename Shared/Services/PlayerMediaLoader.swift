#if os(tvOS) || os(visionOS)
import Observation
import PlayerMedia
import PlayerMediaCache
import UIKit

@MainActor @Observable
final class PlayerMediaLoader: PlayerMediaRecoveryPresenter {
    typealias Descriptor = PlayerMediaDescriptor
    typealias Playback = PlayerMediaRecoverySession.Playback
    typealias StallCheck = Playback.StallCheck

    typealias Failure = PlayerMediaFailure

    struct Dependencies {
        let cachedImage: @MainActor (Descriptor) -> DownloadableMediaImageEntry?
        let image: @MainActor (
            Descriptor, DownloadableMediaImageDecodeVariant, DownloadableMediaCache.PreviewHandler?
        ) async -> DownloadableMediaImageEntry?
        var media: PlayerMediaSources

        static func live(cache: DownloadableMediaCache = .shared) -> Self {
            Self(
                cachedImage: cache.sharpestCachedDecodedImageEntry(for:),
                image: cache.playbackImage(for:variant:onPreview:),
                media: PlayerMediaSources(cache: cache)
            )
        }
    }

    struct ImagePreload: Equatable {
        let current: URL
        let next: URL

        var script: String {
            PlayerMediaHTML.preloadImageScript(current: current, next: next)
        }
    }

    struct Fallback {
        let id: UUID
        let kind: PlayerMediaDescriptor.WebMediaKind
        let url: URL
        let onPresented: @MainActor () -> Void
        let onFailure: @MainActor (TimeInterval) -> Void
        let onStall: @MainActor (TimeInterval, @escaping StallCheck) -> Void
    }

    struct Retry: Equatable {
        fileprivate let id: UUID
    }

    enum Content {
        case loading
        case unavailable(Retry)
        case image(DownloadableMediaImageEntry)
        case web(PlayerMediaPage)
        case fallback(String, preload: ImagePreload?)
    }

    private enum Load: Equatable {
        case image(DownloadableMediaImageDecodeVariant)
        case file(PlayerMediaFileRevision)
    }

    private let recovery: PlayerMediaRecoverySession
    private var versions: PlayerMediaFileVersions { recovery.versions }
    private var playback: Playback { recovery.playback }
    private let dependencies: Dependencies
    private var request: PlayerMediaSelection?
    private var content = Content.loading
    private(set) var fileAvailabilityGeneration = 0
    @ObservationIgnored private var ownsWindow = true
    @ObservationIgnored private var pending: (load: Load, task: Task<Void, Never>?)?
    @ObservationIgnored private var checkingFailureID: UUID?

    init(dependencies: Dependencies = .live()) {
        self.dependencies = dependencies
        recovery = dependencies.media.session(for: .continuous)
        recovery.presenter = self
    }

    isolated deinit {
        pending?.task?.cancel()
    }

    func content(for descriptor: Descriptor) -> Content {
        request?.descriptor == descriptor ? content : .loading
    }

    func fallback(for descriptor: Descriptor) -> Fallback? {
        guard case .fallback = content, request?.descriptor == descriptor,
              !descriptor.isStaticImage, let id = playback.remoteID else { return nil }
        return Fallback(
            id: id, kind: descriptor.webMediaKind, url: descriptor.url,
            onPresented: { [weak self] in
                guard let self, recovery.fallbackPresented(id) else { return }
                cancelLoad()
                if descriptor.webMediaKind != .video { recovery.cancelFile() }
            },
            onFailure: { [weak self] position in
                self?.recovery.fallbackFailed(id, position: position)
            },
            onStall: { [weak self] position, check in
                self?.recovery.fallbackStalled(id, position: position, check: check)
            }
        )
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
            let change = notification.object as? DownloadableMediaCacheFileAvailabilityChange
            if case .animatedImage = request.descriptor.media {
                loadFile(refreshing: true)
            } else if request.mediaKind == .video {
                if case .web = content { return }
                switch change {
                case .becameAvailable: handleVideoFile(.available)
                case .becameUnavailable: handleVideoFile(.evicted)
                case nil: break
                }
            } else if !request.descriptor.isStaticImage || change != .becameUnavailable {
                load(request, ownsWindow: ownsWindow)
            }
        }
        if changes.adjacent { refreshAdjacentImage() }
    }

    func load(_ request: PlayerMediaSelection, ownsWindow: Bool = true) {
        let descriptor = request.descriptor
        if self.request?.descriptor != descriptor {
            cancelLoad()
            content = .loading
        }
        recovery.select(request)
        playback.resetNavigationRetry()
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
            guard request.mediaKind != .video else { return }
            if let current = versions.knownRevision(for: descriptor) {
                if current != page.revision {
                    loadFile()
                    return
                }
                if request.mediaKind == .htmlDocument {
                    checkDocumentVersion(page.version, pageID: page.id)
                }
            } else if page.kind == .image {
                loadFile(recheckingDisk: true)
                return
            }
            if adjacentChanged { refreshAdjacentImage() }
        } else {
            let refreshVideo = request.mediaKind == .video && playback.shouldRecheckDisk
            loadFile(recheckingDisk: refreshVideo)
        }
    }

    private func checkDocumentVersion(_ document: PlayerMediaFileVersion, pageID: UUID) {
        versions.prepare(document.descriptor, at: document.revision) { [weak self] latest, _ in
            guard let self, case let .web(active) = content, active.id == pageID,
                  let latest, latest.hasMetadata, latest != document else { return }
            loadFile()
        }
    }

    private func loadFile(refreshing: Bool = false, recheckingDisk: Bool = false) {
        guard let descriptor = request?.descriptor,
              !playback.isPlayingRemote || descriptor.webMediaKind == .video,
              !recovery.isValidatingCurrentDocument else { return }
        if refreshing || pending != nil || recheckingDisk {
            let missing = recheckingDisk || dependencies.media.knownFile(descriptor) == nil
            if refreshing, missing, case .fallback = content {
                if pending != nil { cancelLocalLoad() }
                return
            }
            if refreshing || missing { cancelLoad() }
            if missing, case .web = content {
                versions.cancelPreload()
                content = .loading
            }
        }
        recovery.resolve(recheckingDisk: recheckingDisk)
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
        if variant == .playbackPreview, case .fallback = content, playback.beginLocal() {
            content = .loading
        }
        let task = Task { [weak self, load = dependencies.image] in
            guard !Task.isCancelled else { return }
            let image = await load(descriptor, variant) { [weak self] preview in
                guard let self, self.request?.descriptor == descriptor, self.pending?.load == .image(.full),
                      self.displayedVariant == nil else { return }
                self.content = .image(preview)
            }
            guard !Task.isCancelled, let self else { return }
            pending = nil
            if let image {
                content = .image(image)
            } else if displayedVariant == nil, variant == .full {
                recovery.fileUnavailable()
            }
        }
        pending = (.image(variant), task)
    }

    private var displayedVariant: DownloadableMediaImageDecodeVariant? {
        guard case let .image(entry) = content else { return nil }
        return entry.variant
    }

    private func refreshAdjacentImage() {
        guard case let .web(page) = content, page.kind == .image else { return }
        versions.refreshPreload(request?.adjacentImage) { [weak self, id = page.id] version in
            guard let self, case var .web(page) = content, page.id == id else { return }
            let next = version?.imageURL
            guard page.nextImageURL != next else { return }
            page.nextImageURL = next
            content = .web(page)
        }
    }

    private var fallbackPreload: ImagePreload? {
        guard let request, let next = request.adjacentImage else { return nil }
        return ImagePreload(current: request.descriptor.url, next: next.url)
    }

    func showMediaFallback(_ fallback: PlayerMediaPresentation.Fallback, id: UUID) {
        cancelLocalLoad()
#if os(tvOS)
        let reportingID = request?.descriptor.isStaticImage == false ? id : nil
#else
        let reportingID: UUID? = nil
#endif
        content = .fallback(fallback.playbackHTML(reportingTo: reportingID), preload: fallbackPreload)
    }

    func showMediaRetry(_ id: UUID, presentation: PlayerMediaRecoverySession.RetryPresentation) {
        cancelLocalLoad()
        content = .unavailable(Retry(id: id))
    }

    func waitForMediaFile() {
        content = .loading
    }

    func mediaWillRetry() {
        cancelLoad()
        content = .loading
    }

    func retry(_ attempt: Retry) {
        recovery.retry(attempt.id)
    }

    func webPageDidPresent(_ id: UUID) {
        guard case let .web(page) = content, page.id == id, let request else { return }
        if page.kind == .image, versions.knownRevision(for: request.descriptor) != page.revision { return }
        recovery.finishPresentation(.presented(nil))
    }

    func webPageDidFail(_ id: UUID, failure: Failure = .media()) async {
        guard !Task.isCancelled, case let .web(page) = content, page.id == id, let request else { return }
        if page.kind == .image {
            guard checkingFailureID != id else { return }
            checkingFailureID = id
            defer { if checkingFailureID == id { checkingFailureID = nil } }
            while true {
                await versions.waitForPreparation()
                guard !Task.isCancelled, case let .web(prepared) = content, prepared.id == id else { return }
                let generation = fileAvailabilityGeneration
                let file = await dependencies.media.existingFile(request.descriptor)
                guard !Task.isCancelled, case let .web(current) = content, current.id == id else { return }
                if generation != fileAvailabilityGeneration { continue }
                if file != page.fileURL {
                    loadFile(recheckingDisk: true)
                    return
                }
                break
            }
        } else if request.mediaKind == .htmlDocument {
            checkDocumentVersion(page.version, pageID: id)
            await versions.waitForPreparation()
            guard !Task.isCancelled, case let .web(current) = content, current.id == id else { return }
        }
        recovery.localFailure(page.version, failure: failure)
    }

    func reset() {
        cancelLoad()
        recovery.reset()
        request = nil
        content = .loading
    }

    private func cancelLoad() {
        recovery.cancelPage()
        versions.cancelPreparation()
        pending?.task?.cancel()
        pending = nil
    }

    private func cancelLocalLoad() {
        cancelLoad()
        recovery.cancelFile()
    }

    private func handleVideoFile(_ event: Playback.VideoFileEvent) {
        recovery.handleVideoFile(event) { [weak self] version in
            self?.preparePage(version)
        }
    }

    private func preparePage(_ file: PlayerMediaFileVersion) {
        recovery.preparePage(file, renderDocument: dependencies.media.document) { [weak self] result in
            guard let self else { return }
            pending = nil
            switch result {
            case let .ready(page):
                content = .web(page)
                if page.kind == .image { refreshAdjacentImage() }
            case let .unreadable(version): recovery.localFailure(version, failure: .media())
            case .changed: loadFile()
            }
        }
    }

    func prepareMediaFile(_ revision: PlayerMediaFileRevision, replacingFailed: Bool) {
        guard let descriptor = request?.descriptor, pending?.load != .file(revision) else { return }
        cancelLoad()
        switch descriptor.media {
        case .staticImage:
            return
        case .video:
            handleVideoFile(.resolved(.init(descriptor: descriptor, revision: revision)))
        case .animatedImage:
            pending = (.file(revision), nil)
            versions.prepare(descriptor, at: revision) { [weak self] version, _ in
                guard let self else { return }
                pending = nil
                guard let version else {
                    loadFile(recheckingDisk: versions.knownRevision(for: descriptor) == nil)
                    return
                }
                if case let .web(page) = content, page.version == version { return }
                guard playback.beginLocal(version) else {
                    recovery.cancelFile()
                    recovery.replacementUnavailable()
                    return
                }
                preparePage(version)
            }
        case .html:
            guard playback.beginLocal() else { return }
            content = .loading
            pending = (.file(revision), nil)
            preparePage(.init(descriptor: descriptor, revision: revision))
        }
    }
}

extension PlayerMediaPage {
    var preload: PlayerMediaLoader.ImagePreload? {
        guard let imageURL, let nextImageURL else { return nil }
        return .init(current: imageURL, next: nextImageURL)
    }
}
#endif
