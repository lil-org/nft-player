import Foundation

public nonisolated enum PlayerVideoSignals {
    public enum Signal: Equatable, Sendable {
        case presented
        case error(TimeInterval)
        case stall(TimeInterval)
    }

    public static let urlScheme = "nft-player-tvos-media"

    public static func signal(from url: URL, id: UUID) -> Signal? {
        let prefix = "position="
        guard url.scheme == urlScheme, url.path == "/\(id.uuidString)",
              let query = url.query, query.hasPrefix(prefix),
              let position = TimeInterval(query.dropFirst(prefix.count)), position.isFinite, position >= 0 else { return nil }
        switch url.host {
        case "presented": return .presented
        case "error": return .error(position)
        case "stall": return .stall(position)
        default: return nil
        }
    }

    private static let bufferingCheck = """
    function isBuffering() {
        return !document.hidden && !video.error && !video.paused && !video.ended && video.playbackRate !== 0
            && video.readyState < HTMLMediaElement.HAVE_FUTURE_DATA;
    }
    """

    public static let stallObserver = """
    \(bufferingCheck)
    function observeStalls(onStall, options) {
        let timer, position = video.confirmedStall?.position ?? null;
        function watchProgress(callback, options) {
            document.addEventListener("visibilitychange", callback, options);
            for (const name of ["waiting", "stalled", "timeupdate", "play", "playing", "pause", "ratechange", "canplay", "seeking", "seeked"]) {
                video.addEventListener(name, callback, options);
            }
        }
        function confirm(at) {
            const listeners = new AbortController();
            const episode = { position: at, clear };
            video.confirmedStall = episode;
            function clear() {
                listeners.abort();
                if (video.confirmedStall === episode) delete video.confirmedStall;
            }
            watchProgress(() => {
                if (!isBuffering() || video.currentTime !== at) clear();
            }, { signal: listeners.signal });
            window.addEventListener("pagehide", clear, { signal: listeners.signal });
            onStall();
        }
        function checkProgress() {
            const current = isBuffering() ? video.currentTime : null;
            if (position === current) return;
            clearTimeout(timer);
            video.confirmedStall?.clear();
            position = current;
            if (position == null) return;
            timer = setTimeout(() => {
                if (isBuffering() && video.currentTime === position) confirm(position);
                else checkProgress();
            }, 2000);
        }
        options.signal.addEventListener("abort", () => clearTimeout(timer), { once: true });
        watchProgress(checkProgress, options);
        checkProgress();
    }
    """

    public static func stallCheck(at position: TimeInterval) -> String {
        """
        (() => {
            const position = \(position.isFinite ? position : 0);
            const video = document.getElementById("\(PlayerMediaHTML.videoElementId)");
            if (!(video instanceof HTMLVideoElement)) return position;
            if (video.error) return video.currentTime;
            \(bufferingCheck)
            return video.confirmedStall?.position === position && isBuffering() && video.currentTime === position ? position : null;
        })()
        """
    }

    public static func localScript(id: UUID, url: URL) -> String {
        """
        (() => {
            const video = document.getElementById("\(PlayerMediaHTML.videoElementId)");
            const source = \(PlayerMediaHTML.javaScriptStringLiteral(url.absoluteString));
            if (!(video instanceof HTMLVideoElement) || video.getAttribute("src") !== source) return;
            function fail() {
                if (document.getElementById(video.id) !== video || video.getAttribute("src") !== source) return;
                const time = video.currentTime;
                const position = Number.isFinite(time) && time > 0 ? time : 0;
                window.location.href = "\(urlScheme)://error/\(id.uuidString)?position=" + position;
            }
            if (video.error) return fail();
            video.addEventListener("error", fail, { once: true });
        })();
        """
    }

    public static func fallbackScript(id: UUID, url: URL) -> String {
        """
        (() => {
            const video = document.getElementById("\(PlayerMediaHTML.videoElementId)");
            const source = \(PlayerMediaHTML.javaScriptStringLiteral(url.absoluteString));
            if (!(video instanceof HTMLVideoElement) || video.getAttribute("src") !== source) return;
            const listeners = new AbortController();
            const options = { signal: listeners.signal };
            let start = video.currentTime, frame, presented = false;
            function stop() {
                cancelAnimationFrame(frame);
                listeners.abort();
            }
            function signal(event) {
                if (document.getElementById(video.id) !== video || video.getAttribute("src") !== source) return stop();
                window.location.href = "\(urlScheme)://" + event + "/\(id.uuidString)?position=" + (video.currentTime || 0);
            }
            function fail() {
                stop();
                signal("error");
            }
            \(stallObserver)
            function checkPlayback(event) {
                if (presented) return;
                cancelAnimationFrame(frame);
                if (video.error) return fail();
                if (event?.type === "seeking" || event?.type === "seeked") start = video.currentTime;
                if (video.readyState < HTMLMediaElement.HAVE_CURRENT_DATA || video.paused || video.seeking
                    || video.ended || video.playbackRate === 0 || document.hidden) {
                    start = video.currentTime;
                    return;
                }
                if (!video.videoWidth || !video.videoHeight) return fail();
                if (video.currentTime === start) {
                    if (!isBuffering()) frame = requestAnimationFrame(checkPlayback);
                    return;
                }
                presented = true;
                signal("presented");
            }
            window.addEventListener("pagehide", stop, options);
            video.addEventListener("error", fail, options);
            document.addEventListener("visibilitychange", checkPlayback, options);
            for (const name of ["playing", "timeupdate", "canplay", "loadeddata", "pause", "seeking", "seeked", "ratechange"]) {
                video.addEventListener(name, checkPlayback, options);
            }
            observeStalls(() => signal("stall"), options);
            checkPlayback();
        })();
        """
    }
}
