// ∅ 2026 lil org

#if os(iOS) || os(macOS) || os(visionOS)
import Foundation
import WebKit

@MainActor
public final class PlayerWebContentLoadCoordinator {
    private enum Content: Equatable {
        case html(String, baseURL: URL?)
        case localHTML(String, directory: URL, readAccess: URL)
    }

    private final class Request {
        enum Phase {
            case waitingForSize(preparedFile: URL?)
            case preparingFile
            case navigating(WKNavigation, committed: Bool = false)
            case loaded
        }

        let content: Content
        var phase = Phase.waitingForSize(preparedFile: nil)
        var onHTMLCommit: (() -> Void)?
        var onLoad: (key: URL?, action: () -> Void)?
        var onPresentationRetry: (() -> Void)?
        var successHandlers = [() -> Void]()
        var failureHandlers = [() -> Void]()

        init(_ content: Content) {
            self.content = content
        }

        func addHandlers(onSuccess: (() -> Void)?, onFailure: (() -> Void)?) {
            if let onSuccess { successHandlers.append(onSuccess) }
            if let onFailure { failureHandlers.append(onFailure) }
        }

        func matches(_ navigation: WKNavigation?) -> Bool {
            guard case let .navigating(active, _) = phase else { return false }
            return active === navigation
        }

        func deliverHTMLCommit() {
            let action = onHTMLCommit
            onHTMLCommit = nil
            action?()
        }
    }

    public var onContentLoaded: (() -> Void)?

    private var current: Request?
    private let localFile: PlayerLocalHTMLFile
    private let hasVisibleSize: () -> Bool
    private let performStopLoading: () -> Void
    private let performHTMLLoad: (String, URL?) -> WKNavigation?
    private let performFileLoad: (URL, URL) -> WKNavigation?

    public init(
        hasVisibleSize: @escaping () -> Bool,
        stopLoading: @escaping () -> Void,
        loadHTMLString: @escaping (String, URL?) -> WKNavigation?,
        loadFileURL: @escaping (URL, URL) -> WKNavigation?,
        localFile: PlayerLocalHTMLFile = PlayerLocalHTMLFile()
    ) {
        self.hasVisibleSize = hasVisibleSize
        self.performStopLoading = stopLoading
        self.performHTMLLoad = loadHTMLString
        self.performFileLoad = loadFileURL
        self.localFile = localFile
    }

    @discardableResult
    public func loadHTMLString(
        _ string: String,
        baseURL: URL?,
        onPresentationRetry: (() -> Void)? = nil,
        onSuccess: (() -> Void)? = nil,
        onFailure: (() -> Void)? = nil
    ) -> WKNavigation? {
        load(
            .html(string, baseURL: baseURL),
            onPresentationRetry: onPresentationRetry,
            onSuccess: onSuccess,
            onFailure: onFailure
        )
    }

    public func hasHTMLRequest(_ html: String, baseURL: URL?) -> Bool {
        current?.content == .html(html, baseURL: baseURL)
    }

    public func whenCurrentHTMLCommits(_ action: @escaping () -> Void) {
        guard let current, case .html = current.content else { return }
        switch current.phase {
        case .navigating(_, committed: true), .loaded:
            action()
        case .waitingForSize, .navigating(_, committed: false):
            current.onHTMLCommit = action
        case .preparingFile:
            break
        }
    }

    public func whenCurrentContentLoads(key: URL? = nil, _ action: (() -> Void)?) {
        guard let current else { return }
        if let key, current.onLoad?.key == key { return }
        current.onLoad = action.map { (key, $0) }
        if case .loaded = current.phase { action?() }
    }

    public func loadMediaHTML(
        _ html: String, location: PlayerMediaHTMLLocation,
        onPresentationRetry: (() -> Void)? = nil, onSuccess: (() -> Void)? = nil, onFailure: (() -> Void)? = nil
    ) {
        let content: Content = switch location {
        case .inline: .html(html, baseURL: nil)
        case let .file(directory, readAccess): .localHTML(html, directory: directory, readAccess: readAccess)
        }
        load(content, onPresentationRetry: onPresentationRetry, onSuccess: onSuccess, onFailure: onFailure)
    }

    public func invalidateRequestedContent() {
        current = nil
        performStopLoading()
        localFile.reset()
    }

    public func retryActionForCurrentContent() -> (() -> Void)? {
        guard let request = current else { return nil }
        return { [weak self] in
            guard let self, self.current == nil || self.current === request else { return }
            if let retry = request.onPresentationRetry {
                guard self.current === request else { return }
                self.invalidateRequestedContent()
                retry()
                return
            }
            self.current = request
            request.phase = .waitingForSize(preparedFile: nil)
            self.performStopLoading()
            if self.hasVisibleSize() { self.start(request) }
        }
    }

    public func unloadContent() {
        invalidateRequestedContent()
        _ = performHTMLLoad("", nil)
    }

    public func prepareForStopLoading() {
        guard let current else { return }
        if case .loaded = current.phase { return }
        cancelPendingFile()
        self.current = nil
    }

    private func cancelPendingFile() {
        if case .waitingForSize(_?) = current?.phase {
            localFile.reset()
        } else {
            localFile.cancel()
        }
    }

    public func didCommit(_ navigation: WKNavigation?) {
        guard let request = current, case .html = request.content,
              let navigation, request.matches(navigation) else { return }
        request.phase = .navigating(navigation, committed: true)
        request.deliverHTMLCommit()
    }

    public func didFinish(_ navigation: WKNavigation?) {
        guard let request = current, request.matches(navigation) else { return }
        request.phase = .loaded
        onContentLoaded?()
        if current === request { request.onLoad?.action() }
        request.deliverHTMLCommit()
        let handlers = request.successHandlers
        request.successHandlers = []
        request.failureHandlers = []
        handlers.forEach { $0() }
    }

    @discardableResult
    public func didFail(_ navigation: WKNavigation?, error: Error) -> Bool {
        guard let request = current, request.matches(navigation) else { return false }
        current = nil
        localFile.reset()
        let error = error as NSError
        guard error.domain != NSURLErrorDomain || error.code != NSURLErrorCancelled else { return false }
        request.failureHandlers.forEach { $0() }
        return true
    }

    public func loadPendingContentIfNeeded(wasVisible: Bool, isVisible: Bool) {
        guard !wasVisible, isVisible, let request = current,
              case .waitingForSize = request.phase else { return }
        start(request)
    }

    @discardableResult
    private func load(
        _ content: Content,
        onPresentationRetry: (() -> Void)? = nil,
        onSuccess: (() -> Void)? = nil,
        onFailure: (() -> Void)? = nil
    ) -> WKNavigation? {
        let visible = hasVisibleSize()
        if let current, current.content == content {
            current.onPresentationRetry = onPresentationRetry
            switch current.phase {
            case .waitingForSize:
                current.addHandlers(onSuccess: onSuccess, onFailure: onFailure)
                return visible ? start(current) : nil
            case .preparingFile, .navigating:
                current.addHandlers(onSuccess: onSuccess, onFailure: onFailure)
                return nil
            case .loaded where visible:
                if let onSuccess {
                    Task { @MainActor [weak self, weak current] in
                        guard let current, self?.current === current else { return }
                        onSuccess()
                    }
                }
                return nil
            case .loaded:
                break
            }
        }

        cancelPendingFile()
        let request = Request(content)
        request.onPresentationRetry = onPresentationRetry
        request.addHandlers(onSuccess: onSuccess, onFailure: onFailure)
        let previous = current
        current = request
        guard visible else {
            performStopLoading()
            return nil
        }
        if case .localHTML = content, case .navigating = previous?.phase {
            performStopLoading()
        }
        return start(request)
    }

    @discardableResult
    private func start(_ request: Request) -> WKNavigation? {
        switch request.content {
        case let .html(string, baseURL):
            localFile.reset()
            let navigation = performHTMLLoad(string, baseURL)
            request.phase = navigation.map { .navigating($0) } ?? .loaded
            if navigation == nil {
                request.onLoad?.action()
                request.deliverHTMLCommit()
            }
            return navigation
        case let .localHTML(string, directory, readAccess):
            if case let .waitingForSize(url?) = request.phase {
                navigate(request, to: url, readAccess: readAccess)
                return nil
            }
            request.phase = .preparingFile
            localFile.prepare(string, in: directory) { [weak self, weak request] url in
                guard let self, let request, current === request else { return }
                navigate(request, to: url, readAccess: readAccess)
            }
            return nil
        }
    }

    private func navigate(_ request: Request, to url: URL?, readAccess: URL) {
        if let url, !hasVisibleSize() {
            request.phase = .waitingForSize(preparedFile: url)
            return
        }
        guard let url, let navigation = performFileLoad(url, readAccess) else {
            current = nil
            localFile.reset()
            request.failureHandlers.forEach { $0() }
            return
        }
        request.phase = .navigating(navigation)
    }
}
#endif
