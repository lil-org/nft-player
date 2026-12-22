import Foundation

@MainActor
public final class PlayerLocalHTMLFile {
    @_spi(Testing) public typealias Write = @Sendable (String, URL) async throws -> Void

    private let write: Write
    private var preparation: Task<Void, Never>?
    private var currentURL: URL?

    public convenience init() {
        self.init(write: Self.writeHTML)
    }

    @_spi(Testing) public init(write: @escaping Write) {
        self.write = write
    }

    isolated deinit {
        reset()
    }

    public func prepare(_ html: String, in directory: URL, completion: @escaping (URL?) -> Void) {
        cancel()
        let url = directory.appendingPathComponent("\(UUID().uuidString).html", isDirectory: false)
        preparation = Task { [weak self, write] in
            guard !Task.isCancelled else { return }
            let succeeded = (try? await write(html, url)) != nil
            guard !Task.isCancelled, let self else {
                if succeeded { Self.remove(url) }
                return
            }
            preparation = nil
            guard succeeded else {
                completion(nil)
                return
            }
            Self.remove(currentURL)
            currentURL = url
            completion(url)
        }
    }

    public func cancel() {
        preparation?.cancel()
        preparation = nil
    }

    public func reset() {
        cancel()
        Self.remove(currentURL)
        currentURL = nil
    }

    @concurrent
    private static func writeHTML(_ html: String, to url: URL) async throws {
        let data = Data(html.utf8)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private static func remove(_ url: URL?) {
        guard let url else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
