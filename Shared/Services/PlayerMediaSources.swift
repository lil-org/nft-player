import Foundation
import PlayerMedia
import PlayerMediaCache

@MainActor
struct PlayerMediaSources {
    let cache: DownloadableMediaCache
    var knownFile: @MainActor (PlayerMediaDescriptor) -> URL?
    var existingFile: PlayerMediaFileResolver.Lookup
    var file: PlayerMediaFileResolver.Lookup
    var fileGeneration: @MainActor (URL) -> UInt64?
    var fileLease: @MainActor (PlayerMediaDescriptor) -> PlayerMediaFileLease
    var discardFile: @MainActor (PlayerMediaFileVersion) async -> Void
    var fileVersion: PlayerMediaFileVersions.Read
    var document: PlayerMediaPage.RenderDocument
    var videoSize: @MainActor (URL) async -> CGSize? = PlayerMediaMetadata.videoSize(at:)
    var canReadVideo: @MainActor (URL) -> Bool = { FileManager.default.isReadableFile(atPath: $0.path) }

    init(cache: DownloadableMediaCache, fileVersion: @escaping PlayerMediaFileVersions.Read = PlayerMediaFileVersion.load) {
        self.cache = cache
        self.fileVersion = fileVersion
        knownFile = cache.knownLocalFileURL(for:)
        existingFile = cache.existingFileURL(for:)
        file = cache.file(for:)
        fileGeneration = cache.fileGeneration(for:)
        fileLease = cache.fileLease(for:)
        discardFile = cache.discardFailedWebMedia
        document = { version, mode in
            let source = await cache.downloadedSourceURL(for: version.descriptor)
            guard !Task.isCancelled else { return nil }
            return await PlayerMediaHTML.renderDocument(at: version.fileURL, baseURL: source.absoluteString, mode: mode)
        }
    }

#if os(iOS) || os(macOS)
    func localMedia(for mode: PlayerMediaRecoverySession.Mode) -> PlayerLocalMedia {
        PlayerLocalMedia(recovery: session(for: mode), renderDocument: document, measureVideo: videoSize)
    }
#endif

    func session(for mode: PlayerMediaRecoverySession.Mode) -> PlayerMediaRecoverySession {
        let files = PlayerMediaFileResolver(
            knownFile: knownFile, generation: fileGeneration, existingFile: existingFile, file: file,
            readVersion: fileVersion, verifyMissingMetadata: mode != .continuous,
            windowFailure: cache.windowDownloadFailure(for:), discardFile: discardFile,
            retainFile: { [fileLease] in mode.retainsFile(for: $0) ? fileLease($0) : nil }
        )
        return PlayerMediaRecoverySession(files: files, mode: mode, canReadVideo: canReadVideo)
    }
}

extension DownloadableMediaCache {
    func location(for page: PlayerMediaPage, mode: PlayerMediaRecoverySession.Mode) -> PlayerMediaHTMLLocation {
        page.location(for: mode, directory: webViewHTMLDirectoryURL, readAccess: webViewReadAccessURL)
    }

    func playbackImage(
        for descriptor: PlayerMediaDescriptor, variant: DownloadableMediaImageDecodeVariant,
        onPreview: PreviewHandler?
    ) async -> DownloadableMediaImageEntry? {
        await imageEntry(
            for: descriptor, policy: variant == .full ? .foreground : .preservingPrefetch,
            variant: variant, onPreview: onPreview
        )
    }
}
