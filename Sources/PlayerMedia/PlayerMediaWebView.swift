#if os(iOS) || os(macOS) || os(visionOS)
import Foundation
import WebKit

@MainActor
public extension WKWebViewConfiguration {
    static func player(suppressesIncrementalRendering: Bool = true) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.suppressesIncrementalRendering = suppressesIncrementalRendering
#if os(macOS)
        configuration.allowsAirPlayForMediaPlayback = true
#else
        configuration.allowsInlineMediaPlayback = true
#endif
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.addUserScript(WKUserScript(
            source: "document.addEventListener('contextmenu', function(e) { e.preventDefault(); }, false);",
            injectionTime: .atDocumentEnd, forMainFrameOnly: true
        ))
        return configuration
    }
}

@MainActor
public protocol PlayerWebContentHost: WKWebView {
    func applyPlayerDefaults()
    func navigate(toHTML string: String, baseURL: URL?) -> WKNavigation?
    func navigate(toFile fileURL: URL, allowingReadAccessTo readAccessURL: URL) -> WKNavigation?
    func stopPlayerNavigation()
}

public extension PlayerWebContentHost {
    static var prewarmFrame: CGRect { CGRect(x: 0, y: 0, width: 8, height: 8) }

    func prewarmed() -> Self {
        isHidden = true
#if os(iOS)
        isUserInteractionEnabled = false
#endif
        applyPlayerDefaults()
        loadHTMLString("<!doctype html><html><head><meta charset=\"utf-8\"></head><body></body></html>", baseURL: nil)
        return self
    }

    var hasVisibleSize: Bool { hasVisibleSize(bounds) }

    func hasVisibleSize(_ rect: CGRect) -> Bool {
        rect.width > 5 && rect.height > 5
    }

    func makeContentLoadCoordinator() -> PlayerWebContentLoadCoordinator {
        PlayerWebContentLoadCoordinator(
            hasVisibleSize: { [weak self] in self?.hasVisibleSize == true },
            stopLoading: { [weak self] in self?.stopPlayerNavigation() },
            loadHTMLString: { [weak self] in self?.navigate(toHTML: $0, baseURL: $1) },
            loadFileURL: { [weak self] in self?.navigate(toFile: $0, allowingReadAccessTo: $1) }
        )
    }
}

@MainActor
public extension WKWebView {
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
