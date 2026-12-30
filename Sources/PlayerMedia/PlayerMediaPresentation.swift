import Foundation
#if os(iOS) || os(macOS) || os(visionOS)
import WebKit
#endif

nonisolated extension PlayerMediaDescriptor.WebMediaKind {
    public var elementID: String {
        switch self {
        case .image: "tokenImage"
        case .video: "tokenVideo"
        case .htmlDocument: "tokenDocument"
        }
    }
}

@MainActor
public final class PlayerMediaPresentation {
    public nonisolated enum Fallback: Equatable, Sendable {
        case image(URL, adjacent: URL?)
        case video(URL, startTime: TimeInterval)
        case unavailable

        public init(_ selection: PlayerMediaSelection, startTime: TimeInterval = 0) {
            switch selection.mediaKind {
            case .image: self = .image(selection.descriptor.url, adjacent: selection.adjacentImage?.url)
            case .video: self = .video(selection.descriptor.url, startTime: startTime)
            case .htmlDocument: self = .unavailable
            }
        }
    }

    enum Recovery {
        case awaitingFile
        case eligible
        case attempted

        mutating func beginDownload(for item: PlayerMediaDescriptor) -> Bool {
            guard case .animatedImage = item.media else { return true }
            switch self {
            case .awaitingFile: return true
            case .eligible:
                self = .attempted
                return true
            case .attempted: return false
            }
        }

        mutating func receivedFile() {
            if self == .awaitingFile { self = .eligible }
        }

        mutating func finish(_ outcome: Outcome) {
            if outcome.isPresented { self = .eligible }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case presented(CGSize?)
        case navigationFailed
        case failed
        case stale

        public var isPresented: Bool {
            if case .presented = self { return true }
            return false
        }

        public var failure: PlayerMediaFailure? {
            switch self {
            case .navigationFailed: .navigation
            case .failed: .media()
            case .presented, .stale: nil
            }
        }
    }

    private enum Phase {
        case awaitingNavigation
        case checking
        case presented
        case failed
        case cancelled
    }

    private var phase = Phase.awaitingNavigation
    private var task: Task<Void, Never>?

    public init() {}

    isolated deinit { task?.cancel() }

    public var isPresented: Bool { phase == .presented }

    public func cancel() {
        task?.cancel()
        task = nil
        phase = .cancelled
    }

    public func check(
        loaded: Bool = true,
        probe: @escaping @MainActor () async -> Outcome,
        completion: @escaping @MainActor (Outcome) async -> Void
    ) {
        guard phase == .awaitingNavigation else { return }
        phase = .checking
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let outcome = loaded ? await probe() : .navigationFailed
            guard !Task.isCancelled, self?.phase == .checking else { return }
            defer { self?.task = nil }
            switch outcome {
            case .stale:
                self?.phase = .awaitingNavigation
                return
            case .navigationFailed, .failed:
                self?.phase = .failed
            case .presented:
                self?.phase = .presented
            }
            await completion(outcome)
        }
    }

    private static let documentChecks = #"""
    function isLoadingDocument(frame) {
        const doc = frame.contentDocument;
        return doc?.readyState !== "complete" || doc.URL === "about:blank";
    }
    function isBlankDocument(frame) {
        const doc = frame.contentDocument;
        if (doc?.URL !== "about:srcdoc" || !doc.body || doc.body.textContent.trim()) return false;
        if (/<script\b|\son\w+\s*=/i.test(frame.srcdoc)) return false;
        return !doc.querySelector("canvas, svg, img, video, iframe, style, link[rel~=stylesheet], " +
            "[style], [background], [bgcolor], meta[http-equiv=refresh i]");
    }
    """#

    public static func poll(
        kind: PlayerMediaDescriptor.WebMediaKind,
        expectedURL: URL?,
        evaluate: @MainActor (String) async -> String?
    ) async -> Outcome {
        let script = """
        (() => {
            const element = document.getElementById("\(kind.elementID)");
            const expectedURL = \(PlayerMediaHTML.javaScriptStringLiteral(expectedURL?.absoluteString));
            if (!element) return "pending";
            if (expectedURL && element.getAttribute("src") !== expectedURL) return "stale";
            if (element instanceof HTMLImageElement) {
                if (element.decode && !element.playerDecodeStatus) {
                    element.playerDecodeStatus = "decoding";
                    element.decode().then(
                        () => element.playerDecodeStatus = "loaded",
                        () => element.playerDecodeStatus = "failed"
                    );
                }
                if (element.playerDecodeStatus === "failed") return "failed";
                if (!element.complete) return element.playerDecodeStatus === "decoding" ? "decoding" : "pending";
                if (!element.naturalWidth || !element.naturalHeight) return "failed";
                return element.playerDecodeStatus ?? "loaded";
            }
            if (element instanceof HTMLVideoElement) {
                if (element.error) return "failed";
                if (element.readyState < HTMLMediaElement.HAVE_CURRENT_DATA) return "pending";
                return element.videoWidth && element.videoHeight ? "loaded" : "failed";
            }
            if (!(element instanceof HTMLIFrameElement) || !element.srcdoc) return "navigationFailed";
            \(documentChecks)
            if (isLoadingDocument(element)) return "pending";
            return isBlankDocument(element) ? "failed" : "loaded";
        })()
        """
        let retries: [Duration] = [.milliseconds(50), .milliseconds(200), .milliseconds(750)]
        var delays = [Duration.zero] + retries
        if kind != .image { delays += [.seconds(1), .seconds(2), .seconds(4)] }
        var remaining = delays[...]
        var waitingForDecode = false
        while let delay = remaining.popFirst() {
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return .stale }
            }
            guard !Task.isCancelled else { return .stale }
            let status = await evaluate(script)
            guard !Task.isCancelled else { return .stale }
            switch status {
            case "loaded": return .presented(nil)
            case "failed": return .failed
            case "navigationFailed": return .navigationFailed
            case "stale": return .stale
            case "decoding" where kind == .image && !waitingForDecode:
                waitingForDecode = true
                remaining = retries[...]
            default: continue
            }
        }
        return kind == .video ? .failed : .navigationFailed
    }
}

#if os(iOS) || os(macOS) || os(visionOS)
extension PlayerMediaPresentation {
    public static func probe(
        _ webView: WKWebView,
        kind: PlayerMediaDescriptor.WebMediaKind?,
        expectedURL: URL? = nil,
        requiresVideoProgress: Bool = false
    ) async -> Outcome {
        if kind == .image, let expectedURL {
            return await poll(kind: .image, expectedURL: expectedURL) { script in
                try? await webView.evaluateJavaScript(script) as? String
            }
        }
        guard !Task.isCancelled else { return .stale }
        let (results, callback) = AsyncStream<Outcome>.makeStream()
        webView.callAsyncJavaScript(
            readinessScript,
            arguments: [
                "elementID": kind?.elementID ?? "",
                "expectedURL": expectedURL?.absoluteString ?? "",
                "requiresVideoProgress": requiresVideoProgress
            ],
            in: nil, in: .page
        ) { result in
            defer { callback.finish() }
            guard case let .success(value) = result else {
                callback.yield(kind == nil ? .stale : .navigationFailed)
                return
            }
            if value as? String == "stale" {
                callback.yield(.stale)
            } else if value as? String == "navigationFailed" {
                callback.yield(.navigationFailed)
            } else if let size = value as? [String: Double],
                      let width = size["width"], let height = size["height"], width > 0, height > 0 {
                callback.yield(.presented(CGSize(width: width, height: height)))
            } else if value as? String == "presented" {
                callback.yield(.presented(nil))
            } else {
                callback.yield(.failed)
            }
        }
        var iterator = results.makeAsyncIterator()
        return await iterator.next() ?? .stale
    }

    private static let readinessScript = """
    const element = elementID ? document.getElementById(elementID)
        : document.getElementById("\(PlayerMediaDescriptor.WebMediaKind.image.elementID)")
        ?? document.getElementById("\(PlayerMediaDescriptor.WebMediaKind.video.elementID)")
        ?? document.getElementById("\(PlayerMediaDescriptor.WebMediaKind.htmlDocument.elementID)");
    if (elementID && !element) return "navigationFailed";
    if (element?.error) return null;
    const source = expectedURL || element?.getAttribute("src");
    function isCurrent() {
        return document.getElementById(element.id) === element && element.getAttribute("src") === source;
    }
    if (element && !isCurrent()) return "stale";

    function waitFor(...events) {
        return new Promise(resolve => {
            const listeners = new AbortController();
            const options = { signal: listeners.signal };
            function finish(success) {
                listeners.abort();
                resolve(success);
            }
            for (const name of events) element.addEventListener(name, () => finish(true), options);
            for (const name of ["error", "emptied"]) element.addEventListener(name, () => finish(false), options);
            window.addEventListener("pagehide", () => finish(false), options);
        });
    }

    const painted = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    if (element instanceof HTMLImageElement) {
        if (!element.complete && !await waitFor("load")) return null;
        if (element.decode) {
            try {
                await element.decode();
            } catch {
                if (!isCurrent()) return "stale";
                element.playerFailedDecodeURL = source;
                return null;
            }
            if (!isCurrent()) return "stale";
            delete element.playerFailedDecodeURL;
        }
        if (!element.naturalWidth || !element.naturalHeight) return null;
        await painted();
        if (!isCurrent()) return "stale";
        if (!element.complete) return null;
        return { width: element.naturalWidth, height: element.naturalHeight };
    }
    if (element instanceof HTMLVideoElement) {
        const needsData = () => element.readyState < HTMLMediaElement.HAVE_CURRENT_DATA;
        const interrupted = () => requiresVideoProgress && (element.paused || element.seeking);
        if (needsData() && !await waitFor("loadeddata", "canplay")) return null;
        if (element.error || !element.videoWidth || !element.videoHeight) return null;
        if (requiresVideoProgress) {
            try {
                await element.play();
            } catch (error) {
                if (!isCurrent()) return "stale";
                if (element.error) return null;
                if (error?.name !== "AbortError") return "navigationFailed";
            }
        }
        do {
            const start = element.currentTime;
            while (needsData() || interrupted() || (requiresVideoProgress && element.currentTime === start)) {
                if (element.error || element.ended) return null;
                if (!await waitFor("loadeddata", "canplay", "playing", "seeked", "timeupdate")) return null;
                if (!isCurrent()) return "stale";
            }
            await painted();
            if (!isCurrent()) return "stale";
            if (element.error || (requiresVideoProgress && element.ended)) return null;
        } while (needsData() || interrupted());
        return { width: element.videoWidth, height: element.videoHeight };
    }
    if (element instanceof HTMLIFrameElement) {
        if (!element.srcdoc) return "navigationFailed";
        \(documentChecks)
        const artworkPresented = () => !elementID && element.dataset.artworkPresented;
        if (!artworkPresented() && isLoadingDocument(element)) {
            const events = elementID ? ["load"] : ["load", "artworkPresented"];
            if (!await waitFor(...events)) return "navigationFailed";
        }
        if (!artworkPresented()) {
            if (isBlankDocument(element)) return null;
            if (elementID) await painted();
            else if (!await waitFor("artworkPresented")) return null;
        }
        if (!isCurrent()) return "stale";
    } else {
        if (elementID || !window.__nftPlayerArtworkPresented) return null;
        await window.__nftPlayerArtworkPresented;
    }
    return "presented";
    """
}
#endif
