import Foundation

public nonisolated enum PlayerMediaHTMLLocation: Equatable, Sendable {
    case inline
    case file(directory: URL, readAccess: URL)
}

public nonisolated struct PlayerMediaPage: Sendable {
    public typealias RenderDocument = @MainActor (
        PlayerMediaFileVersion, PlayerMediaRecoverySession.Mode
    ) async -> PlayerMediaHTML.Document?

    public enum Preparation: Sendable {
        case ready(PlayerMediaPage)
        case unreadable(PlayerMediaFileVersion)
        case changed
    }

    public let id = UUID()
    public let version: PlayerMediaFileVersion
    public let html: String
    public let viewportSize: CGSize?
    public let imageURL: URL?
    public var nextImageURL: URL?

    public var kind: PlayerMediaDescriptor.WebMediaKind { version.descriptor.webMediaKind }
    public var revision: PlayerMediaFileRevision { version.revision }
    public var fileURL: URL { version.fileURL }
    public var expectedURL: URL? { kind == .video ? fileURL : imageURL }

    init?(version: PlayerMediaFileVersion, startTime: TimeInterval) {
        self.version = version
        viewportSize = nil
#if os(tvOS)
        let reportingID: UUID? = id
#else
        let reportingID: UUID? = nil
#endif
        switch version.descriptor.webMediaKind {
        case .image:
            let url = version.imageURL
            imageURL = url
            html = PlayerMediaHTML.createImageHTML(imageURL: url.absoluteString, reportingTo: reportingID)
        case .video:
            imageURL = nil
            html = PlayerMediaHTML.videoHTML(
                videoURL: version.fileURL.absoluteString, startTime: startTime,
                signals: reportingID.map { PlayerVideoSignals.localScript(id: $0, url: version.fileURL) }
            )
        case .htmlDocument: return nil
        }
    }

    public init(version: PlayerMediaFileVersion, document: PlayerMediaHTML.Document) {
        self.version = version
        html = document.html
        viewportSize = document.viewportSize
        imageURL = version.descriptor.webMediaKind == .image ? version.imageURL : nil
    }

    public func location(
        for mode: PlayerMediaRecoverySession.Mode, directory: URL, readAccess: URL
    ) -> PlayerMediaHTMLLocation {
        guard kind == .htmlDocument else { return .file(directory: directory, readAccess: readAccess) }
        switch mode {
        case .desktop, .externalDisplay: return .inline
        case .pager, .continuous: return .file(directory: directory, readAccess: directory)
        }
    }
}
