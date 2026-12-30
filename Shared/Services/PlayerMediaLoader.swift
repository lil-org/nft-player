#if os(tvOS) || os(visionOS)
import Observation
import PlayerMedia
import PlayerMediaCache
import UIKit

@MainActor @Observable
final class PlayerMediaLoader {
    typealias Descriptor = PlayerMediaDescriptor
    typealias Playback = PlayerMediaPlayback<PlayerMediaFileVersion>
    typealias StallCheck = Playback.StallCheck

    typealias Failure = PlayerMediaFailure

    struct Dependencies {
        let cachedImage: @MainActor (Descriptor) -> DownloadableMediaImageEntry?
        let image: @MainActor (
            Descriptor, DownloadableMediaImageDecodeVariant, DownloadableMediaCache.PreviewHandler?
        ) async -> DownloadableMediaImageEntry?
        let knownFile: @MainActor (Descriptor) -> URL?
        let fileGeneration: @MainActor (URL) -> UInt64?
        let canReadVideo: @MainActor (URL) -> Bool
        var existingFile: @MainActor (Descriptor) async -> URL?
        let fileLease: @MainActor (Descriptor) -> PlayerMediaFileLease
        let file: @MainActor (Descriptor) async -> URL?
        let renderDocument: @MainActor (Descriptor, URL) async -> PlayerMediaHTML.Document?
        let discardFile: @MainActor (PlayerMediaFileVersion) async -> Void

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
                fileGeneration: cache.fileGeneration(for:),
                canReadVideo: { FileManager.default.isReadableFile(atPath: $0.path) },
                existingFile: cache.existingFileURL(for:),
                fileLease: cache.fileLease(for:),
                file: cache.file(for:),
                renderDocument: { descriptor, fileURL in
                    let source = await cache.downloadedSourceURL(for: descriptor)
                    guard !Task.isCancelled else { return nil }
                    return await PlayerMediaHTML.renderDocument(at: fileURL, baseURL: source.absoluteString)
                },
                discardFile: cache.discardFailedWebMedia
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

    struct WebPage {
        let id = UUID()
        let html: String
        let version: PlayerMediaFileVersion
        let viewportSize: CGSize?
        var nextImageURL: URL?

        var revision: PlayerMediaFileRevision { version.revision }
        var fileURL: URL { version.fileURL }
        var imageURL: URL? { version.descriptor.webMediaKind == .image ? version.imageURL : nil }

        var preload: ImagePreload? {
            guard let imageURL, let nextImageURL else { return nil }
            return ImagePreload(current: imageURL, next: nextImageURL)
        }
    }

    struct Retry: Equatable {
        fileprivate let id: UUID
    }

    enum Content {
        case loading
        case unavailable(Retry)
        case image(DownloadableMediaImageEntry)
        case web(WebPage)
        case fallback(String, preload: ImagePreload?)
    }

    private enum Load: Equatable {
        case image(DownloadableMediaImageDecodeVariant)
        case file(PlayerMediaFileRevision)
        case validatingDocument(PlayerMediaFileRevision)
    }

    private let files: PlayerMediaFileResolver
    private var versions: PlayerMediaFileVersions { files.versions }
    private let dependencies: Dependencies
    private var request: PlayerMediaSelection?
    private var content = Content.loading
    @ObservationIgnored private var playback = Playback(observation: .continuous)
    private(set) var fileAvailabilityGeneration = 0
    @ObservationIgnored private var ownsWindow = true
    @ObservationIgnored private var pending: (load: Load, task: Task<Void, Never>?)?
    @ObservationIgnored private var checkingFailureID: UUID?

    init(dependencies: Dependencies = .live()) {
        self.dependencies = dependencies
        files = PlayerMediaFileResolver(
            knownFile: dependencies.knownFile,
            generation: dependencies.fileGeneration,
            existingFile: dependencies.existingFile,
            file: dependencies.file,
            discardFile: dependencies.discardFile,
            retainFile: { descriptor in
                guard case .animatedImage = descriptor.media else { return nil }
                return dependencies.fileLease(descriptor)
            }
        )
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
                guard let self, playback.fallbackPresented(id) else { return }
                cancelLoad()
                if descriptor.webMediaKind != .video { files.cancel() }
            },
            onFailure: { [weak self] position in
                guard let self else { return }
                recover(.fallbackFailed(id, position: position, filePending: files.isResolving || pending != nil))
            },
            onStall: { [weak self] position, check in
                self?.recover(.fallbackStalled(id, position: position, check: check))
            }
        )
    }

    private func resolveInterruption(for descriptor: Descriptor) {
        if descriptor.webMediaKind == .image {
            guard versions.knownRevision(for: descriptor) != nil else { return recover(.fileUnavailable) }
            content = .loading
            loadFile(for: descriptor)
        } else if let revision = versions.knownRevision(for: descriptor) {
            useFile(revision, for: descriptor)
        } else {
            loadFile(for: descriptor)
        }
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
                loadFile(for: request.descriptor, refreshing: true)
            } else if request.mediaKind == .video {
                if case .web = content { return }
                switch change {
                case .becameAvailable: handleVideoFile(.available, for: request.descriptor)
                case .becameUnavailable: handleVideoFile(.evicted, for: request.descriptor)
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
        if self.request?.descriptor != descriptor { reset() }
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
                    loadFile(for: descriptor)
                    return
                }
                if request.mediaKind == .htmlDocument {
                    checkDocumentVersion(page.version, pageID: page.id)
                }
            } else if page.imageURL != nil {
                loadFile(for: descriptor, recheckingDisk: true)
                return
            }
            if adjacentChanged { refreshAdjacentImage() }
        } else {
            let refreshVideo = request.mediaKind == .video && playback.shouldRecheckDisk
            loadFile(for: descriptor, recheckingDisk: refreshVideo)
        }
    }

    private func checkDocumentVersion(_ document: PlayerMediaFileVersion, pageID: UUID) {
        versions.prepare(document.descriptor, at: document.revision) { [weak self] latest, _ in
            guard let self, case let .web(active) = content, active.id == pageID,
                  let latest, latest.hasMetadata, latest != document else { return }
            loadFile(for: document.descriptor)
        }
    }

    @discardableResult
    private func loadFile(
        for descriptor: Descriptor, refreshing: Bool = false, recheckingDisk: Bool = false,
        discarding failed: PlayerMediaFileVersion? = nil
    ) -> Bool {
        guard !playback.isPlayingRemote || descriptor.webMediaKind == .video else { return false }
        if case let .validatingDocument(revision) = pending?.load {
            guard let current = versions.knownRevision(for: descriptor), current != revision else { return false }
        }
        if refreshing || pending != nil || recheckingDisk {
            let missing = recheckingDisk || dependencies.knownFile(descriptor) == nil
            if refreshing, missing, case .fallback = content {
                if pending != nil { cancelLocalLoad() }
                return false
            }
            if refreshing || missing { cancelLoad() }
            if missing, case .web = content {
                versions.cancelPreload()
                content = .loading
            }
        }
        return files.resolve(
            descriptor, policy: .download, recheckingDisk: recheckingDisk, discarding: failed
        ) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case let .ready(revision): useFile(revision, for: descriptor)
            case .waiting: break
            case .failed: recover(.fileUnavailable)
            }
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
        if variant == .playbackPreview, case .fallback = content, playback.beginLocal() {
            content = .loading
        }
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
                recover(.fileUnavailable)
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

    private func recover(_ event: Playback.RecoveryEvent) {
        guard let request else { return }
        switch playback.recover(event, for: .init(request.descriptor)) {
        case .ignore: break
        case let .replacement(revision):
            useFile(revision, for: request.descriptor)
        case let .fallback(_, fallback):
            cancelLocalLoad()
            content = .fallback(fallback.html, preload: fallbackPreload)
        case let .retry(id):
            cancelLocalLoad()
            content = .unavailable(Retry(id: id))
        case .waitForFile:
            content = .loading
        case .resolveInterruption:
            resolveInterruption(for: request.descriptor)
        }
    }

    func retry(_ attempt: Retry) {
        guard let descriptor = request?.descriptor else { return }
        playback.retry(attempt.id, waitingForFile: true) { failed in
            files.reset()
            content = .loading
            loadFile(for: descriptor, recheckingDisk: true, discarding: failed)
        }
    }

    func webPageDidPresent(_ id: UUID) {
        guard case let .web(page) = content, page.id == id, let request else { return }
        if page.imageURL != nil, versions.knownRevision(for: request.descriptor) != page.revision { return }
        playback.localPresented()
        files.finishPresentation(.presented(nil), for: request.descriptor)
    }

    func webPageDidFail(_ id: UUID, failure: Failure = .media()) async {
        guard !Task.isCancelled, case let .web(page) = content, page.id == id, let request else { return }
        if page.imageURL != nil {
            guard checkingFailureID != id else { return }
            checkingFailureID = id
            defer { if checkingFailureID == id { checkingFailureID = nil } }
            while true {
                await versions.waitForPreparation()
                guard !Task.isCancelled, case let .web(prepared) = content, prepared.id == id else { return }
                let generation = fileAvailabilityGeneration
                let file = await dependencies.existingFile(request.descriptor)
                guard !Task.isCancelled, case let .web(current) = content, current.id == id else { return }
                if generation != fileAvailabilityGeneration { continue }
                if file != page.fileURL {
                    loadFile(for: request.descriptor, recheckingDisk: true)
                    return
                }
                break
            }
        } else if request.mediaKind == .htmlDocument {
            checkDocumentVersion(page.version, pageID: id)
            await versions.waitForPreparation()
            guard !Task.isCancelled, case let .web(current) = content, current.id == id else { return }
        }
        let replacement = versions.replacement(for: request.descriptor, since: page.revision)
        recover(.local(page.version, failure: failure, replacement: replacement))
    }

    func reset() {
        cancelLoad()
        versions.cancelPreload()
        files.reset()
        playback = Playback(observation: .continuous)
        request = nil
        content = .loading
    }

    private func cancelLoad() {
        versions.cancelPreparation()
        pending?.task?.cancel()
        pending = nil
    }

    private func cancelLocalLoad() {
        cancelLoad()
        versions.cancelPreload()
        files.cancel()
    }

    private func handleVideoFile(_ event: Playback.VideoFileEvent, for descriptor: Descriptor) {
        let current: @MainActor () -> PlayerMediaFileVersion? = { [versions] in
            versions.knownRevision(for: descriptor).map { .init(descriptor: descriptor, revision: $0) }
        }
        let access = Playback.FileAccess(
            current: current,
            verify: { [existingFile = dependencies.existingFile] in
                let file = await existingFile(descriptor)
                guard !Task.isCancelled, let version = current(), version.fileURL == file else { return nil }
                return version
            },
            isReadable: { [canRead = dependencies.canReadVideo] in $0.generation != nil && canRead($0.fileURL) },
            request: { [weak self] in self?.loadFile(for: descriptor, recheckingDisk: true) ?? false }
        )
        playback.handleVideoFile(event, using: access) { [weak self] selected in
            guard let self else { return }
            files.cancel()
            let html = PlayerMediaHTML.createVideoHTML(
                videoURL: selected.fileURL.absoluteString, startTime: playback.startTime
            )
            content = .web(WebPage(html: html, version: selected, viewportSize: nil))
        }
    }

    private func useFile(_ revision: PlayerMediaFileRevision, for descriptor: Descriptor) {
        guard pending?.load != .file(revision) else { return }
        cancelLoad()
        switch descriptor.media {
        case .staticImage:
            return
        case .video:
            handleVideoFile(.resolved(.init(descriptor: descriptor, revision: revision)), for: descriptor)
        case .animatedImage:
            pending = (.file(revision), nil)
            versions.prepare(descriptor, at: revision) { [weak self] version, _ in
                guard let self else { return }
                pending = nil
                guard let version else {
                    loadFile(for: descriptor, recheckingDisk: versions.knownRevision(for: descriptor) == nil)
                    return
                }
                if case let .web(page) = content, page.version == version { return }
                guard playback.beginLocal(version) else {
                    files.cancel()
                    return recover(.replacementUnavailable(keepStream: false))
                }
                let html = PlayerMediaHTML.createImageHTML(imageURL: version.imageURL.absoluteString)
                content = .web(WebPage(html: html, version: version, viewportSize: nil))
                refreshAdjacentImage()
            }
        case .html:
            guard playback.beginLocal() else { return }
            content = .loading
            let task = Task { [weak self, dependencies, versions] in
                guard !Task.isCancelled else { return }
                let version = await versions.readVersion(at: revision.url, for: descriptor)
                guard !Task.isCancelled else { return }
                let document = await dependencies.renderDocument(descriptor, revision.url)
                guard !Task.isCancelled else { return }
                let changed: Bool
                if let version, version.hasMetadata {
                    if document != nil { self?.pending?.load = .validatingDocument(revision) }
                    let latest = await versions.readVersion(at: revision.url, for: descriptor)
                    changed = latest?.hasMetadata == true && latest != version
                } else {
                    changed = false
                }
                guard !Task.isCancelled, let self else { return }
                pending = nil
                let current = versions.knownRevision(for: descriptor) ?? versions.revision(at: revision.url)
                let evicted = current.url == revision.url && current.generation == nil
                guard !changed, current == revision || (evicted && document != nil) else {
                    loadFile(for: descriptor)
                    return
                }
                let file = version ?? .init(descriptor: descriptor, revision: revision)
                guard let document else { return recover(.local(file, failure: .media(), replacement: nil)) }
                content = .web(WebPage(html: document.html, version: file, viewportSize: document.viewportSize))
            }
            pending = (.file(revision), task)
        }
    }
}
#endif
