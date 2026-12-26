#if os(tvOS) || os(visionOS)
import Observation
import PlayerMedia
import UIKit

@MainActor @Observable
final class PlayerMediaLoader {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor
    typealias StallCheck = @MainActor (@escaping @MainActor (TimeInterval?) -> Void) -> Void

    enum Failure {
        case navigation
        case media(position: TimeInterval? = nil)
    }

    struct Dependencies {
        let cachedImage: @MainActor (Descriptor) -> DownloadableMediaImageEntry?
        let image: @MainActor (
            Descriptor, DownloadableMediaImageDecodeVariant, DownloadableMediaCache.PreviewHandler?
        ) async -> DownloadableMediaImageEntry?
        let knownFile: @MainActor (Descriptor) -> URL?
        let fileGeneration: @MainActor (URL) -> UInt64?
        let canReadVideo: @MainActor (URL) -> Bool
        var existingFile: @MainActor (Descriptor) async -> URL?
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
                fileGeneration: cache.fileGeneration(for:),
                canReadVideo: { FileManager.default.isReadableFile(atPath: $0.path) },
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

    struct Fallback {
        let id: UUID
        let kind: DownloadableWebMediaKind
        let url: URL
        let onPresented: @MainActor () -> Void
        let onFailure: @MainActor (TimeInterval) -> Void
        let onStall: @MainActor (TimeInterval, @escaping StallCheck) -> Void
    }

    struct WebPage {
        let id = UUID()
        let html: String
        let fileURL: URL
        let viewportSize: CGSize?
        var fileGeneration: UInt64?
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

    private struct VideoRecovery {
        var checkStall: StallCheck?
        var checkingID: UUID?
        var retriedEviction = false
    }

    private nonisolated struct FileRevision: Equatable, Sendable {
        let url: URL
        let generation: UInt64?
    }

    private let files: PlayerMediaFileResolver
    private let versions: PlayerMediaFileVersions
    private let dependencies: Dependencies
    private var request: PlayerMediaRequest?
    private var content = Content.loading
    @ObservationIgnored private var playback = PlayerMediaPlayback<FileRevision>()
    @ObservationIgnored private var videoRecovery: VideoRecovery?
    @ObservationIgnored private var videoLookup: Task<Void, Never>?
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

    isolated deinit {
        pending?.task?.cancel()
        videoLookup?.cancel()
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
                videoRecovery = nil
                cancelLoad()
                if descriptor.webMediaKind != .video { files.cancel() }
            },
            onFailure: { [weak self] position in
                guard let self, playback.interrupt(.init(position: position, isStall: false), for: id) else { return }
                guard descriptor.webMediaKind == .video else { return }
                refreshVideoFile(descriptor, recovery: .init())
            },
            onStall: { [weak self] position, check in
                guard let self, descriptor.webMediaKind == .video else { return }
                if playback.source == .fallback(id) { return refreshVideoFile(descriptor, recovery: .init()) }
                guard playback.interrupt(.init(position: position, isStall: true), for: id) else { return }
                refreshVideoFile(descriptor, recovery: .init(checkStall: check))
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
                loadFile(for: request.descriptor, refreshing: true)
            } else if request.mediaKind == .video {
                if case .web = content { return }
                switch change {
                case .becameAvailable:
                    refreshVideoFile(request.descriptor)
                case .becameUnavailable:
                    if playback.failedVersion != nil, dependencies.knownFile(request.descriptor) == nil {
                        retryEvictedVideo(request.descriptor)
                    }
                case nil: break
                }
            } else if !request.descriptor.isStaticImage || change != .becameUnavailable {
                load(request, ownsWindow: ownsWindow)
            }
        }
        if changes.adjacent { refreshAdjacentImage() }
    }

    func load(_ request: PlayerMediaRequest, ownsWindow: Bool = true) {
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
            if page.imageURL != nil, dependencies.knownFile(descriptor) != page.fileURL {
                loadFile(for: descriptor, recheckingDisk: true)
            } else if adjacentChanged {
                refreshAdjacentImage()
            }
        } else {
            let refreshVideo = request.mediaKind == .video
                && (playback.isRemote || videoRecovery?.checkStall != nil || videoRecovery?.retriedEviction == true)
            loadFile(for: descriptor, recheckingDisk: refreshVideo)
        }
    }

    private func refreshVideoFile(_ descriptor: Descriptor, recovery: VideoRecovery? = nil) {
        guard !playback.isPlayingRemote else { return }
        if let recovery { videoRecovery = recovery }
        if let file = dependencies.knownFile(descriptor) { return useFile(file, for: descriptor) }
        if recovery != nil {
            loadFile(for: descriptor)
            return
        }
        videoLookup?.cancel()
        videoLookup = Task { [weak self, existingFile = dependencies.existingFile, source = playback.source] in
            guard !Task.isCancelled else { return }
            let file = await existingFile(descriptor)
            guard let self, !Task.isCancelled else { return }
            videoLookup = nil
            if let current = dependencies.knownFile(descriptor) {
                if current == file { useFile(current, for: descriptor) }
            } else if case let .interrupted(_, interruption) = source, playback.source == source {
                if interruption.isStall { return checkStall(for: descriptor) }
                retryEvictedVideo(descriptor)
            }
        }
    }

    private func retryEvictedVideo(_ descriptor: Descriptor) {
        guard videoRecovery?.retriedEviction == false else { return }
        if loadFile(for: descriptor, recheckingDisk: true) {
            videoRecovery?.retriedEviction = true
        }
    }

    @discardableResult
    private func loadFile(for descriptor: Descriptor, refreshing: Bool = false, recheckingDisk: Bool = false) -> Bool {
        guard !playback.isPlayingRemote || descriptor.webMediaKind == .video else { return false }
        if refreshing || pending != nil || recheckingDisk {
            let missing = recheckingDisk || dependencies.knownFile(descriptor) == nil
            if refreshing, missing, case .fallback = content {
                if pending != nil { showFallback() }
                return false
            }
            if refreshing || missing { cancelLoad() }
            if missing, case .web = content {
                versions.cancelPreload()
                content = .loading
            }
        }
        return files.resolve(descriptor, policy: .download, recheckingDisk: recheckingDisk) { [weak self] url in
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
        let fallback = playback.beginFallback(.init(request.descriptor))
        content = .fallback(fallback.html, preload: fallbackPreload)
    }

    func webPageDidPresent(_ id: UUID) {
        guard case let .web(page) = content, page.id == id, let request else { return }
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
        } else if request.mediaKind == .video {
            let revision = FileRevision(url: page.fileURL, generation: page.fileGeneration)
            switch failure {
            case .navigation: playback.navigationFailed(revision)
            case let .media(position): playback.localFailed(revision, at: position)
            }
            if let current = dependencies.knownFile(request.descriptor), revision != fileRevision(current) {
                loadFile(for: request.descriptor)
                return
            }
        }
        showFallback()
    }

    func reset() {
        cancelLoad()
        versions.cancelPreload()
        files.reset()
        playback = .init()
        clearVideoRecovery()
        request = nil
        content = .loading
    }

    private func cancelLoad() {
        versions.cancelPreparation()
        pending?.task?.cancel()
        pending = nil
    }

    private func fileRevision(_ url: URL) -> FileRevision {
        FileRevision(url: url, generation: dependencies.fileGeneration(url))
    }

    private func clearVideoRecovery() {
        videoLookup?.cancel()
        videoLookup = nil
        videoRecovery = nil
    }

    private func verifyVideoFile(for descriptor: Descriptor) {
        guard let recovery = videoRecovery, recovery.checkingID == nil else { return }
        let id = UUID()
        videoRecovery?.checkingID = id
        Task { [weak self, existingFile = dependencies.existingFile] in
            guard self?.videoRecovery?.checkingID == id else { return }
            let file = await existingFile(descriptor)
            guard let self, videoRecovery?.checkingID == id else { return }
            videoRecovery?.checkingID = nil
            guard let file, dependencies.knownFile(descriptor) == file else {
                return retryEvictedVideo(descriptor)
            }
            let revision = fileRevision(file)
            guard revision != playback.failedVersion else { return }
            if recovery.checkStall != nil {
                checkStall(for: descriptor, validated: revision)
            } else {
                useFile(file, for: descriptor)
            }
        }
    }

    private func checkStall(for descriptor: Descriptor, validated: FileRevision? = nil) {
        guard let check = videoRecovery?.checkStall, videoRecovery?.checkingID == nil else { return }
        let id = UUID()
        videoRecovery?.checkingID = id
        check { [weak self] position in
            guard let self, videoRecovery?.checkingID == id else { return }
            videoRecovery?.checkingID = nil
            guard let position else {
                videoRecovery = nil
                _ = playback.resolveStall(at: nil, preservingRemoteID: true)
                return
            }
            guard let validated else { return verifyVideoFile(for: descriptor) }
            guard let current = dependencies.knownFile(descriptor) else { return retryEvictedVideo(descriptor) }
            guard fileRevision(current) == validated else { return useFile(current, for: descriptor) }
            selectVideo(validated, for: descriptor, stalledAt: position)
        }
    }

    private func selectVideo(_ revision: FileRevision, for descriptor: Descriptor, stalledAt position: TimeInterval? = nil) {
        var next = playback
        let decision = if let position { next.resolveStall(at: position) } else { next.beginLocal(revision) }
        switch decision {
        case .keepRemote: return
        case .skipFailedVersion: return verifyVideoFile(for: descriptor)
        case .checkStall: return checkStall(for: descriptor)
        case .play: break
        }

        // Keep the stream until the last local path check, without suspending after WebKit confirms a stall.
        if playback.remoteID != nil, revision.generation == nil || !dependencies.canReadVideo(revision.url) {
            if videoRecovery == nil { videoRecovery = VideoRecovery() }
            return retryEvictedVideo(descriptor)
        }
        playback = next
        files.cancel()
        clearVideoRecovery()
        let html = DownloadableTokenHTML.createVideoHTML(
            videoURL: revision.url.absoluteString, startTime: playback.startTime
        )
        content = .web(WebPage(html: html, fileURL: revision.url, viewportSize: nil, fileGeneration: revision.generation))
    }

    private func useFile(_ url: URL, for descriptor: Descriptor) {
        guard pending?.load != .file(url) else { return }
        cancelLoad()
        switch descriptor.media {
        case .staticImage:
            return
        case .video:
            selectVideo(fileRevision(url), for: descriptor)
        case .animatedImage:
            pending = (.file(url), nil)
            versions.prepare(descriptor, at: url) { [weak self] version, _ in
                guard let self else { return }
                pending = nil
                guard let imageURL = version?.imageURL else {
                    loadFile(for: descriptor, recheckingDisk: true)
                    return
                }
                if case let .web(page) = content, page.imageURL == imageURL { return }
                guard playback.beginLocal() == .play else { return }
                let html = DownloadableTokenHTML.createImageHTML(imageURL: imageURL.absoluteString)
                content = .web(WebPage(html: html, fileURL: url, viewportSize: nil, imageURL: imageURL))
                refreshAdjacentImage()
            }
        case .html:
            guard playback.beginLocal() == .play else { return }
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
