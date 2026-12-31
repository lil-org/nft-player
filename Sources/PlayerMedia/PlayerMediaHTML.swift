import Foundation
import PlayerCatalog

nonisolated extension PlayerMediaSelection {
    public var fallbackHTML: String {
        PlayerMediaPresentation.Fallback(self).html
    }
}

nonisolated extension PlayerMediaPresentation.Fallback {
    public var html: String {
        if case let .image(url, adjacent?) = self {
            return PlayerMediaHTML.createImageHTML(imageURL: url.absoluteString, nextImageURL: adjacent.absoluteString)
        }
        return playbackHTML()
    }

    // Live players update the neighbor after presentation without rebuilding the current page.
    public func playbackHTML(reportingTo id: UUID? = nil) -> String {
        switch self {
        case let .image(url, _):
            PlayerMediaHTML.createImageHTML(imageURL: url.absoluteString, reportingTo: id)
        case let .video(url, startTime):
            PlayerMediaHTML.videoHTML(
                videoURL: url.absoluteString, startTime: startTime,
                signals: id.map { PlayerVideoSignals.fallbackScript(id: $0, url: url) }
            )
        case .unavailable:
            PlayerMediaHTML.createHTMLDocumentPlaceholder()
        }
    }
}

public nonisolated enum PlayerMediaHTML {
    public struct Document: Sendable {
        public let html: String
        public let viewportSize: CGSize?

        public init(html: String, viewportSize: CGSize?) {
            self.html = html
            self.viewportSize = viewportSize
        }
    }

    public static let imageElementId = PlayerMediaDescriptor.WebMediaKind.image.elementID
    public static let videoElementId = PlayerMediaDescriptor.WebMediaKind.video.elementID
    public static let htmlDocumentElementId = PlayerMediaDescriptor.WebMediaKind.htmlDocument.elementID

    private static let trustedHTMLDocumentSandbox = "allow-scripts allow-same-origin"

    @concurrent
    public static func renderDocument(
        at fileURL: URL,
        baseURL: String,
        mode: PlayerMediaRecoverySession.Mode = .continuous
    ) async -> Document? {
        guard let documentHTML = try? String(contentsOf: fileURL, encoding: .utf8),
              documentHTML.contains(where: { !$0.isWhitespace && $0 != "\u{FEFF}" }) else { return nil }
        let viewportSize = rootSVGViewBoxSize(in: documentHTML)
        return Document(
            html: createInlineHTMLDocumentHTML(
                documentHTML: documentHTML,
                baseURL: baseURL,
                contentSize: mode == .pager ? nil : viewportSize
            ),
            viewportSize: viewportSize
        )
    }

    public static func createImageHTML(
        imageURL: String, nextImageURL: String? = nil, reportingTo id: UUID? = nil
    ) -> String {
        let signals = id.map { id in
            """
            (() => {
                const element = document.getElementById("\(imageElementId)");
                function signalFailure() {
                    window.location.href = "\(PlayerVideoSignals.urlScheme)://error/\(id.uuidString)?position=0";
                }
                if (element?.error) return signalFailure();
                element?.addEventListener("error", signalFailure, { once: true });
            })();
            """
        }
        let script = """
        \(retainedPreloadFunctionJavaScript)
        const imageURL = \(javaScriptStringLiteral(imageURL));
        const nextImageURL = \(javaScriptStringLiteral(nextImageURL));
        const tokenImage = document.getElementById(\(javaScriptStringLiteral(imageElementId)));
        tokenImage.decoding = "async";
        tokenImage.src = imageURL;

        if (nextImageURL) {
            retainDownloadableTokenImagePreload(nextImageURL);
        }
        """
        return page(
            for: .image,
            element: #"<img id="\#(imageElementId)" alt="">"#,
            script: script, signals: signals
        )
    }

    public static func createVideoHTML(videoURL: String, startTime: TimeInterval = 0) -> String {
        videoHTML(videoURL: videoURL, startTime: startTime, signals: nil)
    }

    static func videoHTML(videoURL: String, startTime: TimeInterval, signals: String?) -> String {
        let resumePlayback = startTime.isFinite && startTime > 0 ? """
        tokenVideo.addEventListener("loadedmetadata", () => {
            if (\(startTime) < tokenVideo.duration) tokenVideo.currentTime = \(startTime);
        }, { once: true });
        """ : ""
#if os(tvOS) && targetEnvironment(simulator)
        // WebCore crashes during the native loop seek on the tvOS 27.2 simulator.
        let loopAttribute = ""
        let loopSetup = """
        tokenVideo.addEventListener("ended", () => {
            tokenVideo.load();
            playTokenVideo();
        });
        """
#else
        let loopAttribute = " loop"
        let loopSetup = "tokenVideo.loop = true;"
#endif
        let script = """
        const videoURL = \(javaScriptStringLiteral(videoURL));
        const tokenVideo = document.getElementById(\(javaScriptStringLiteral(videoElementId)));
        tokenVideo.muted = true;
        \(loopSetup)
        tokenVideo.playsInline = true;
        tokenVideo.autoplay = true;
        \(resumePlayback)
        tokenVideo.src = videoURL;

        function playTokenVideo() {
            const playPromise = tokenVideo.play();
            if (playPromise && playPromise.catch) {
                playPromise.catch(() => {});
            }
        }

        tokenVideo.addEventListener("canplay", playTokenVideo, { once: true });
        tokenVideo.addEventListener("loadeddata", playTokenVideo, { once: true });
        document.addEventListener("visibilitychange", () => {
            if (!document.hidden) {
                playTokenVideo();
            }
        });
        playTokenVideo();
        """
        return page(
            for: .video,
            element: #"<video id="\#(videoElementId)" autoplay\#(loopAttribute) muted playsinline webkit-playsinline preload="auto"></video>"#,
            script: script, signals: signals
        )
    }

    public static func createHTMLDocumentPlaceholder() -> String {
        createHTMLDocumentFrameHTML(iframeSourceJavaScript: "")
    }

    public static func createInlineHTMLDocumentHTML(
        documentHTML: String,
        baseURL: String?,
        contentSize: CGSize? = nil
    ) -> String {
        let documentHTML = ArtworkAssetPolicy.protectHTML(
            htmlDocument(documentHTML, insertingBaseURL: baseURL)
        )
        return createHTMLDocumentFrameHTML(
            contentSize: contentSize,
            iframeSourceJavaScript: """
        const documentHTML = \(javaScriptStringLiteral(documentHTML));
        document.getElementById(\(javaScriptStringLiteral(htmlDocumentElementId))).srcdoc = documentHTML;
        """
        )
    }

    private static func createHTMLDocumentFrameHTML(
        contentSize: CGSize? = nil,
        iframeSourceJavaScript: String
    ) -> String {
        let script = """
        \(htmlDocumentAspectFitJavaScript(contentSize: contentSize))
        \(iframeSourceJavaScript)
        """
        return page(
            for: .htmlDocument,
            element: #"<iframe id="\#(htmlDocumentElementId)" sandbox="\#(trustedHTMLDocumentSandbox)" allow="autoplay; fullscreen"></iframe>"#,
            script: script
        )
    }

    private static func page(
        for kind: PlayerMediaDescriptor.WebMediaKind, element: String, script: String, signals: String? = nil
    ) -> String {
        let style = kind == .htmlDocument ? """
            border: 0;
            display: block;
            background: transparent;
        """ : """
            object-fit: contain;
            display: block;
        """
        let signalScript = signals.map { "\n<script>\n" + $0 + "\n</script>" } ?? ""
        return ArtworkAssetPolicy.protectHTML("""
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover">
        <style>
        html, body {
            width: 100%;
            height: 100%;
            margin: 0;
            padding: 0;
            background: transparent;
            overflow: hidden;
        }
        body {
            display: flex;
            align-items: center;
            justify-content: center;
        }
        #\(kind.elementID) {
            width: 100%;
            height: 100%;
        \(style)
        }
        </style>
        </head>
        <body>
        \(element)
        <script>
        \(script)
        </script>\(signalScript)
        </body>
        </html>
        """)
    }

    public static let retryFailedImageJavaScript = """
        function watchImage() {
            const image = document.getElementById("\(imageElementId)");
            if (!image || image.getAttribute("src") !== expectedURL) return;
            function retry() {
                if (image.getAttribute("src") !== expectedURL || !image.complete) return;
                if (image.playerFailedDecodeURL !== expectedURL && (image.naturalWidth > 0 || image.naturalHeight > 0)) return;
                delete image.playerFailedDecodeURL;
                image.removeAttribute("src");
                image.src = expectedURL;
            }
            if (image.complete) retry();
            else image.addEventListener("error", retry, { once: true });
        }
        if (document.readyState === "loading") {
            document.addEventListener("DOMContentLoaded", watchImage, { once: true });
        } else {
            watchImage();
        }
        """

    public static let preloadImageJavaScript = """
        return typeof window.retainDownloadableTokenImagePreload === "function"
            && await window.retainDownloadableTokenImagePreload(imageURL);
        """

#if os(tvOS) || os(visionOS)
    public static func preloadImageScript(current: URL, next: URL) -> String {
        """
        if (document.getElementById('\(imageElementId)')?.getAttribute('src') === \(javaScriptStringLiteral(current.absoluteString))) {
            void window.retainDownloadableTokenImagePreload?.(\(javaScriptStringLiteral(next.absoluteString)));
        }
        """
    }
#endif

    private static let retainedPreloadFunctionJavaScript =
        """
        function retainDownloadableTokenImagePreload(url) {
            if (!url) {
                return Promise.resolve(false);
            }

            const maximumRetainedPreloads = 4;
            const releasePreload = (entry) => {
                if (!entry) {
                    return;
                }
                if (entry.cancel) {
                    entry.cancel();
                    return;
                }
                if (entry.timeoutId) {
                    clearTimeout(entry.timeoutId);
                    entry.timeoutId = null;
                }
                if (entry.image) {
                    entry.image.onload = null;
                    entry.image.onerror = null;
                    entry.image.removeAttribute("src");
                }
                entry.promise = null;
            };

            let existingPreloads = window.__downloadableTokenImagePreloads || [];
            const key = url.startsWith("file:") ? url.split("?")[0] : url;
            const existingPreload = existingPreloads.find((entry) => entry.key === key);
            if (existingPreload && existingPreload.url === url) {
                if (existingPreload.promise) {
                    return existingPreload.promise;
                }
                if (existingPreload.didLoad === true) {
                    return Promise.resolve(true);
                }

                const existingImage = existingPreload.image;
                if (existingImage && existingImage.complete && (existingImage.naturalWidth > 0 || existingImage.naturalHeight > 0)) {
                    existingPreload.didLoad = true;
                    return Promise.resolve(true);
                }
            }
            if (existingPreload) {
                existingPreloads = existingPreloads.filter((entry) => entry !== existingPreload);
                releasePreload(existingPreload);
            }

            const preloadImage = new Image();
            const preloadEntry = {
                url,
                key,
                image: preloadImage,
                didLoad: false,
                promise: null,
                timeoutId: null,
                cancel: null
            };
            let finishPreload = null;
            const preloadPromise = new Promise((resolve) => {
                let didFinish = false;
                const finish = (didLoad) => {
                    if (didFinish) {
                        return;
                    }
                    didFinish = true;
                    if (preloadEntry.timeoutId) {
                        clearTimeout(preloadEntry.timeoutId);
                        preloadEntry.timeoutId = null;
                    }
                    preloadImage.onload = null;
                    preloadImage.onerror = null;
                    preloadEntry.didLoad = didLoad;
                    preloadEntry.promise = null;
                    preloadEntry.cancel = null;
                    resolve(didLoad);
                };
                finishPreload = finish;

                preloadEntry.timeoutId = setTimeout(() => finish(false), 8000);
                preloadImage.onload = () => finish(true);
                preloadImage.onerror = () => finish(false);
            });
            preloadEntry.promise = preloadPromise;
            preloadEntry.cancel = () => {
                preloadImage.onload = null;
                preloadImage.onerror = null;
                preloadImage.removeAttribute("src");
                if (finishPreload) {
                    finishPreload(false);
                }
            };

            preloadImage.decoding = "async";
            preloadImage.src = url;
            Promise.resolve().then(() => {
                if (preloadImage.complete && finishPreload) {
                    finishPreload(preloadImage.naturalWidth > 0 || preloadImage.naturalHeight > 0);
                }
            });

            const nextPreloads = existingPreloads.concat(preloadEntry);
            const evictedPreloads = nextPreloads.slice(0, Math.max(0, nextPreloads.length - maximumRetainedPreloads));
            window.__downloadableTokenImagePreloads = nextPreloads.slice(-maximumRetainedPreloads);
            evictedPreloads.forEach(releasePreload);
            return preloadPromise;
        }
        """

    private static func htmlDocument(_ html: String, insertingBaseURL baseURL: String?) -> String {
        guard let baseURL,
              !baseURL.isEmpty,
              openingTagRange("base", in: html) == nil else {
            return html
        }

        let baseElement = "<base href=\"\(htmlAttributeValue(baseURL))\">"
        if let headRange = openingTagRange("head", in: html) {
            var html = html
            html.insert(contentsOf: "\n\(baseElement)", at: headRange.upperBound)
            return html
        }

        if let htmlRange = openingTagRange("html", in: html) {
            var html = html
            html.insert(contentsOf: "\n<head>\(baseElement)</head>", at: htmlRange.upperBound)
            return html
        }

        return "\(baseElement)\n\(html)"
    }

    private static func htmlDocumentAspectFitJavaScript(contentSize: CGSize?) -> String {
        guard let contentSize,
              contentSize.width > 0,
              contentSize.height > 0,
              contentSize.width.isFinite,
              contentSize.height.isFinite else {
            return ""
        }

        return """
        const tokenDocumentAspectWidth = \(javaScriptNumberLiteral(Double(contentSize.width)));
        const tokenDocumentAspectHeight = \(javaScriptNumberLiteral(Double(contentSize.height)));
        const tokenDocumentAspectRatio = tokenDocumentAspectWidth / tokenDocumentAspectHeight;
        const tokenDocument = document.getElementById(\(javaScriptStringLiteral(htmlDocumentElementId)));

        function layoutTokenDocument() {
            const viewportWidth = window.innerWidth || document.documentElement.clientWidth || 0;
            const viewportHeight = window.innerHeight || document.documentElement.clientHeight || 0;
            if (!viewportWidth || !viewportHeight || !tokenDocumentAspectRatio) {
                tokenDocument.style.width = "100%";
                tokenDocument.style.height = "100%";
                return;
            }

            let width = viewportWidth;
            let height = width / tokenDocumentAspectRatio;
            if (height > viewportHeight) {
                height = viewportHeight;
                width = height * tokenDocumentAspectRatio;
            }

            tokenDocument.style.width = `${width}px`;
            tokenDocument.style.height = `${height}px`;
        }

        window.addEventListener("resize", layoutTokenDocument);
        layoutTokenDocument();
        requestAnimationFrame(layoutTokenDocument);
        """
    }

    private static func openingTagRange(_ tagName: String, in html: String) -> Range<String.Index>? {
        html.range(
            of: "<\(tagName)(?=\\s|/?>)[^>]*>",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func htmlAttributeValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func javaScriptStringLiteral(_ value: String?) -> String {
        guard let value,
              let data = try? JSONEncoder().encode(value),
              var literal = String(data: data, encoding: .utf8) else {
            return "null"
        }
        literal = literal
            .replacingOccurrences(of: "<", with: "\\u003C")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return literal
    }

    private static func javaScriptNumberLiteral(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        return String(value)
    }
}

nonisolated extension PlayerMediaHTML {
    public static func rootSVGViewBoxSize(in html: String) -> CGSize? {
        guard let svgOpeningTag = rootSVGOpeningTag(in: html) else { return nil }

        if let viewBox = attribute("viewBox", in: svgOpeningTag),
           let viewBoxSize = size(fromViewBox: viewBox) {
            return viewBoxSize
        }

        guard let width = absoluteLengthAttribute("width", in: svgOpeningTag),
              let height = absoluteLengthAttribute("height", in: svgOpeningTag),
              width > 0,
              height > 0 else {
            return nil
        }

        return CGSize(width: width, height: height)
    }

    private static func size(fromViewBox viewBox: String) -> CGSize? {
        let components = viewBox
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .compactMap { Double($0) }

        guard components.count == 4,
              components.allSatisfy({ $0.isFinite }),
              components[2] > 0,
              components[3] > 0 else {
            return nil
        }

        return CGSize(width: components[2], height: components[3])
    }

    private static func rootSVGOpeningTag(in html: String) -> String? {
        let patterns = [
            "<body(?=\\s|>)[^>]*>\\s*(<svg(?=\\s|/?>)[^>]*>)",
            "^\\s*(?:(?:<\\?xml\\b[^>]*\\?>|<!doctype\\b[^>]*>)\\s*)*(<svg(?=\\s|/?>)[^>]*>)",
        ]

        for pattern in patterns {
            if let match = firstCapturedMatch(pattern: pattern, in: html) {
                return match
            }
        }

        return nil
    }

    private static func firstCapturedMatch(pattern: String, in html: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return nil
        }

        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              match.numberOfRanges > 1,
              let capturedRange = Range(match.range(at: 1), in: html) else {
            return nil
        }

        return String(html[capturedRange])
    }

    private static func absoluteLengthAttribute(_ name: String, in openingTag: String) -> CGFloat? {
        guard let value = attribute(name, in: openingTag)?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }

        guard let regex = try? NSRegularExpression(
            pattern: "^([-+]?(?:\\d+\\.?\\d*|\\.\\d+))(?:px)?$",
            options: [.caseInsensitive]
        ) else {
            return nil
        }

        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = regex.firstMatch(in: value, range: range),
              let numberRange = Range(match.range(at: 1), in: value),
              let number = Double(value[numberRange]),
              number.isFinite else {
            return nil
        }

        return CGFloat(number)
    }

    private static func attribute(_ name: String, in openingTag: String) -> String? {
        let escapedName = NSRegularExpression.escapedPattern(for: name)
        let pattern = "(?:^|[\\s<])\(escapedName)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))"

        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }

        let range = NSRange(openingTag.startIndex..<openingTag.endIndex, in: openingTag)
        guard let match = regex.firstMatch(in: openingTag, range: range) else {
            return nil
        }

        for index in 1..<match.numberOfRanges {
            guard let capturedRange = Range(match.range(at: index), in: openingTag) else {
                continue
            }
            return String(openingTag[capturedRange])
        }

        return nil
    }
}
