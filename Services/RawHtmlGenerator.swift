// ∅ 2026 lil org

import CryptoKit
import Foundation
import PlayerCatalog
import PlayerMedia

nonisolated struct ArtworkDocument: Sendable {
    struct Startup: Sendable {
        let collectionId: String
        let tokenId: String
        let profile: ArtBlocksRenderingStartupProfiles.Profile
    }

    let html: String
    let startup: Startup?
    let logicalRenderSize: CGSize?
    private let headEnd: String.Index

    init(html: String, startup: Startup? = nil, logicalRenderSize: CGSize? = nil) {
        self.html = html
        self.startup = startup
        self.logicalRenderSize = logicalRenderSize
        headEnd = html.range(of: "<head>", options: .literal)?.upperBound ?? html.startIndex
    }

    func startupProfile(collectionId: String?, tokenId: String?) -> ArtBlocksRenderingStartupProfiles.Profile? {
        guard let startup, startup.collectionId == collectionId, startup.tokenId == tokenId else { return nil }
        return startup.profile
    }

    func insertingInHead(_ marker: String) -> String {
        var document = html
        document.insert(contentsOf: marker, at: headEnd)
        return document
    }
}

nonisolated enum RawHtmlGenerator {
    nonisolated struct Library: Sendable {
        let kind: Script.Kind
        let format: PersistentJavaScriptLibrary.ReferenceFormat
        let reference: PersistentJavaScriptLibrary.Reference?

        init(_ kind: Script.Kind, format: PersistentJavaScriptLibrary.ReferenceFormat = .inline) {
            self.kind = kind
            self.format = format
            reference = kind == .twemoji ? nil : PersistentJavaScriptLibrary.library(named: kind.rawValue).map {
                PersistentJavaScriptLibrary.Reference($0, format: format)
            }
        }
    }

    private static let embeddedP5Pattern = #"<script\s+src=["']https://cdnjs\.cloudflare\.com/ajax/libs/p5\.js/1\.4\.0/p5(?:\.min)?\.js["']\s*>\s*</script>"#

    nonisolated final class RenderPlan: Sendable {
        let profile: ArtBlocksRenderingStartupProfiles.Profile?
        let encodedProfile: Data?
        let processingRetina: Bool
        let beforeArtist: String
        let afterArtist: String
        let embeddedP5: NSRange?
        let mainLibrary: Library
        let extraLibraries: [Library]
        let references: [PersistentJavaScriptLibrary.Reference]
        let dependencies: [PersistentArtworkDependency]

        init(script: Script, verifiedDigest: String?) {
            let digest = verifiedDigest ?? (script.usesArtBlocksRenderer
                ? SHA256.hash(data: Data(script.value.utf8)).map { String(format: "%02x", $0) }.joined()
                : "")
            let calibration = ArtBlocksRenderingStartupProfiles.calibration(for: script, digest: digest)
            let overrides = ArtBlocksRenderingResolutionOverrides.resolve(
                script, digest: digest, calibrated: calibration != nil
            )
            let hypertype = persistentHypertypeDependency(script, digest: digest)
            profile = calibration?.profile
            encodedProfile = profile.map { try! JSONEncoder().encode($0) }
            processingRetina = overrides.processingRetina
            beforeArtist = [overrides.before, hypertype, calibration?.before ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
            afterArtist = [overrides.after, calibration?.after ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
            embeddedP5 = script.kind == .html
                ? script.value.range(of: embeddedP5Pattern, options: .regularExpression).map { NSRange($0, in: script.value) }
                : nil
            extraLibraries = (script.additionalLibraries ?? [])
                .filter { $0 != script.kind && $0 != .three167 && $0 != .twemoji }
                .map { Library($0) }
            if embeddedP5 != nil {
                mainLibrary = Library(.p5js140, format: .escapedInline)
            } else {
                mainLibrary = Library(script.kind, format: script.kind == .three167 ? .dataURL : .inline)
            }
            var libraries = (extraLibraries + [mainLibrary]).compactMap(\.reference)
            if !hypertype.isEmpty { libraries.append(.init(.hypertype, format: .dataURL)) }
            var markers = Set<String>()
            references = script.kind.isNativeRenderer ? [] : libraries.filter { markers.insert($0.text).inserted }
            var seen = Set<PersistentArtworkDependency>()
            dependencies = references.map(\.dependency).filter { seen.insert($0).inserted }
        }
    }

    private static let viewport = #"<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1"/>"#
    private static let charset = #"<meta charset="utf-8">"#
    private static let canvas = "<canvas></canvas>"

    static func createHtml(
        script: Script,
        token: CollectionTokens.Item,
        forceLibScript: String? = nil,
        libraryScriptProvider: ((Script.Kind) -> String?)? = nil
    ) -> String {
        createDocument(
            script: script, token: token, forceLibScript: forceLibScript, libraryScriptProvider: libraryScriptProvider
        ).html
    }

    static func createDocument(
        script: Script,
        token: CollectionTokens.Item,
        forceLibScript: String? = nil,
        libraryScriptProvider: ((Script.Kind) -> String?)? = nil
    ) -> ArtworkDocument {
        guard !script.kind.isNativeRenderer, let hash = token.webGenerativeHash else { return ArtworkDocument(html: "") }

        let plan = script.renderPlan
        func librarySource(_ library: Library, force: String? = nil) -> String {
            if let source = force ?? libraryScriptProvider?(library.kind) {
                switch library.format {
                case .inline: return source
                case .escapedInline: return escapedInlineLibrary(source)
                case .dataURL: return moduleDataURL(source)
                }
            }
            return library.reference?.text ?? ""
        }
        var library: String { scriptTag(librarySource(plan.mainLibrary, force: forceLibScript)) }
        let data = scriptTag(tokenData(script: script, token: token, hash: hash))
        let tuning = script.nftPlayerDisplayTuning.map { "\n\(scriptTag($0))\n" } ?? ""
        let extraLibraries = plan.extraLibraries.map { scriptTag(librarySource($0)) }.joined(separator: "\n")
        let startup = plan.profile.map {
            ArtworkDocument.Startup(collectionId: script.id, tokenId: token.id, profile: $0)
        }
        let prelude = startupScripts(script: script, tokenId: token.id, plan: plan) + extraLibraries
        let initialCanvas = script.requiresInitialCanvas == false ? "" : canvas
        func artistScripts(type: String? = nil) -> String {
            let before = plan.beforeArtist.isEmpty ? "" : scriptTag(plan.beforeArtist)
            let after = plan.afterArtist.isEmpty ? "" : scriptTag(plan.afterArtist)
            return before + scriptTag(script.value, type: type) + after
        }
        var artist: String { artistScripts() + tuning }

        let html: String
        switch script.kind {
        case .html:
            var document = script.value
            if let range = plan.embeddedP5, let libraryTag = Range(range, in: document) {
                document.replaceSubrange(libraryTag, with: scriptTag(librarySource(plan.mainLibrary)))
            }
            let head = [prelude, viewport, embeddedCanvasStyle, data + tuning].filter { !$0.isEmpty }
            html = insertingInHead(head.joined(separator: "\n"), into: document)
        case .svg:
            html = page(prelude, head: [charset, svgStyle], body: [], afterBody: [data, artist])
        case .js:
            html = page(prelude, head: [charset, data, canvasStyle], body: [initialCanvas, artist])
        case .processingjs146:
            html = page(
                prelude, head: [charset, library, data, processingStyle],
                body: [artistScripts(type: "application/processing"), canvas + tuning]
            )
        case .p5js100, .p5js190, .p5js140, .p5js11111, .p5js160:
            html = page(prelude, head: [charset, library, data, artist, p5Style])
        case .paper, .twemoji:
            let setup = script.kind == .twemoji ? scriptTag("window.twemoji = undefined;") : library
            html = headOnlyPage(prelude, scripts: [setup, data, artist], isPaper: script.kind == .paper)
        case .three, .three160, .three155:
            html = page(
                prelude, head: [library, charset, nestedCanvasStyle],
                body: [], afterBody: [data, artist], indent: "  "
            )
        case .three167:
            let imports = moduleImportMap(script: script, threeLibrary: librarySource(plan.mainLibrary, force: forceLibScript))
            let module = artistScripts(type: script.isModule == true ? "module" : nil)
            html = page(prelude, head: [charset, data, imports, moduleStyle], body: [module + tuning])
        case .babylon500:
            let babylonCanvas = script.requiresInitialCanvas == false ? "" : #"<canvas id="babylon-canvas"></canvas>"#
            html = page(prelude, head: [charset, library, data, babylonStyle], body: [babylonCanvas, artist])
        case .regl:
            html = page(prelude, head: [library, data, charset, nestedCanvasStyle], body: [artist], indent: "  ")
        case .tone, .tone1504:
            html = page(
                prelude, head: [library, charset, nestedCanvasStyle],
                body: [initialCanvas], afterBody: [data, artist], indent: "  "
            )
        case .ort1140, .seedrandom305, .p5svg, .ponchoDrifellaNative, .cardNft2Native:
            html = prelude.isEmpty ? "" : prelude + "\n"
        }
        return ArtworkDocument(html: ArtworkAssetPolicy.protectHTML(html), startup: startup)
    }

    private static func scriptTag(_ source: String, type: String? = nil) -> String {
        let attribute = type.map { " type=\"\($0)\"" } ?? ""
        return "<script\(attribute)>\(source)</script>"
    }

    private static func startupScripts(script: Script, tokenId: String, plan: RenderPlan) -> String {
        guard script.usesArtBlocksRenderer else { return "" }
        let bootstrap = artworkErrorBootstrap(
            collectionId: script.id,
            tokenId: tokenId,
            measuresProcessingSampling: plan.processingRetina,
            frameDrivenPresentation: plan.profile != nil
        )
        guard let encodedProfile = plan.encodedProfile else { return bootstrap }
        var fields = try! JSONSerialization.jsonObject(with: encodedProfile) as! [String: Any]
        fields["collectionId"] = script.id
        fields["tokenId"] = tokenId
        let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        let metadata = "<meta name=\"artblocks-review-startup\" content=\"\(data.base64EncodedString())\">"
        return bootstrap + metadata + scriptTag(artworkPresentationScript)
    }

    private static func tokenData(script: Script, token: CollectionTokens.Item, hash: String) -> String {
        if script.usesArtBlocksRenderer {
            return artBlocksTokenData(script: script, token: token, hash: hash)
        }
        if script.address == "0x059edd72cd353df5106d2b9cc5ab83a52287ac3a" {
            return #"let tokenData = {"tokenId": "\#(token.id)", "hashes": ["\#(hash)"]}"#
        }
        return #"let tokenData = {"tokenId": "\#(token.id)", "hash": "\#(hash)"}"#
    }

    private static func page(
        _ prelude: String,
        head: [String],
        body: [String]? = nil,
        afterBody: [String] = [],
        indent: String = ""
    ) -> String {
        let childIndent = indent + "  "
        var lines = ["<html>", indent + "<head>"]
        if !prelude.isEmpty { lines.append(prelude) }
        lines.append(childIndent + viewport)
        lines += head.map { childIndent + $0 }
        lines.append(indent + "</head>")
        if let body {
            if body.isEmpty {
                lines.append(indent + "<body></body>")
            } else {
                lines.append(indent + "<body>")
                lines += body.map { childIndent + $0 }
                lines.append(indent + "</body>")
            }
        }
        lines += afterBody.map { indent + $0 }
        lines.append("</html>")
        return lines.joined(separator: "\n")
    }

    private static func headOnlyPage(_ prelude: String, scripts: [String], isPaper: Bool) -> String {
        """
        <html>
        <head>\(prelude.isEmpty ? "" : "\n" + prelude)
            \(viewport)
            <meta charset="utf-8"/>
            \(scripts.joined(separator: "\n    "))
            \(isPaper ? "    " : "")<style type="text/css">
                html {
                    height: 100%;
                }

                body {
                    min-height: 100%;
                    margin: 0;
                    padding: 0;
                }

                canvas {
                    padding: 0;
                    margin: auto;
                    display: block;
                    position: absolute;
                    top: 0;
                    bottom: 0;
                    left: 0;
                    right: 0;
                }
                </style>
            </head>
            </html>
        """
    }

    private static let svgStyle = centeredStyle(element: "svg")
    private static let canvasStyle = centeredStyle(element: "canvas")
    private static let p5Style = centeredStyle(element: "canvas", fullHeight: true)
    private static let nestedCanvasStyle = canvasStyle.split(separator: "\n").joined(separator: "\n  ")

    private static func centeredStyle(element: String, fullHeight: Bool = false) -> String {
        var lines = [#"<style type="text/css">"#]
        if fullHeight { lines += ["  html {", "    height: 100%;", "  }"] }
        lines.append("  body {")
        if fullHeight || element == "svg" { lines.append("    min-height: 100%;") }
        lines += [
            "    margin: 0;", "    padding: 0;", "  }",
            "  \(element) {",
            "    padding: 0;", "    margin: auto;", "    display: block;", "    position: absolute;",
            "    top: 0;", "    bottom: 0;", "    left: 0;", "    right: 0;",
            "  }", "</style>"
        ]
        return lines.joined(separator: "\n  ")
    }

    private static let processingStyle = """
    <style>
        html { height: 100%; }
        body { min-height: 100%; margin: 0; padding: 0; }
        canvas { display: block; margin: auto; padding: 0; position: absolute; inset: 0; }
      </style>
    """

    private static let embeddedCanvasStyle = """
    <style>html, body { width: 100%; height: 100%; margin: 0; padding: 0; overflow: hidden; } canvas { display: block; position: absolute; inset: 0; margin: auto; max-width: 100vw; max-height: 100vh; object-fit: contain; }</style>
    """

    private static let moduleStyle = """
    <style>html, body { margin: 0; padding: 0; min-height: 100%; } canvas { display: block; margin: auto; padding: 0; position: absolute; inset: 0; }</style>
    """

    private static let babylonStyle = """
    <style>html, body { width: 100%; height: 100%; margin: 0; padding: 0; overflow: hidden; } #babylon-canvas { display: block; width: 100%; height: 100%; touch-action: none; outline: none; }</style>
    """

    static let webGLDrawValidation = """
    function drawsToDefaultFramebuffer(gl, name, args) {
      if (gl.getParameter(gl.FRAMEBUFFER_BINDING)) return false;
      if (name === "blitFramebuffer") {
        return (args[8] & gl.COLOR_BUFFER_BIT) !== 0 && args[0] !== args[2] && args[1] !== args[3]
          && args[4] !== args[6] && args[5] !== args[7];
      }
      const arrays = name.startsWith("drawArrays");
      return args[arrays ? 2 : 1] > 0 && (!name.includes("Instanced") || args[arrays ? 3 : 4] > 0);
    }
    """

    private static let methodObserver = """
      function observe(target, name, after, slot = "value") {
        const descriptor = Object.getOwnPropertyDescriptor(target, name);
        const original = slot === "set" ? descriptor?.set : target[name];
        if (typeof original !== "function" || (descriptor && !(slot in descriptor))) return;
        function wrapped() {
          const result = original.apply(this, arguments);
          if (!stopped) after.call(this, result, arguments, name);
          return result;
        }
        function restore() {
          restores.delete(restore);
          if (Object.getOwnPropertyDescriptor(target, name)?.[slot] !== wrapped) return;
          if (descriptor) Object.defineProperty(target, name, descriptor); else delete target[name];
        }
        if (!Reflect.defineProperty(target, name, descriptor
          ? { ...descriptor, [slot]: wrapped }
          : { configurable: true, writable: true, value: wrapped })) return;
        restores.add(restore);
        return restore;
      }
    """

#if os(macOS)
    private static let htmlArtworkChecks = """
        if (window.__artBlocksPreviewGeneration) {
          const circles = document.getElementById("sktch");
          if (circles?.querySelector("[id^=pupil]") && visible(circles)) return true;
          const grid = document.getElementById("gridContainer");
          if (grid?.querySelector("[id^=square_]") && visible(grid)) return true;
        }
    """ + "\n"
#else
    private static let htmlArtworkChecks = ""
#endif

    static let artworkPresentationScript = """
    (function () {
      if (window.__nftPlayerArtworkPresented) return;
      \(webGLDrawValidation)
      let present;
      window.__nftPlayerArtworkPresented = new Promise(resolve => { present = resolve; });
      let frame, previous, stopped = false;
      const watchers = new WeakMap(), restores = new Set();
    \(methodObserver)
      function resetCanvas(canvas) {
        const watcher = watchers.get(canvas);
        if (!watcher?.drawn) return;
        watcher.drawn = false;
        watcher.arm();
        scheduleInspection();
      }
      const canvasPrototype = HTMLCanvasElement.prototype;
      for (const name of ["width", "height"]) {
        observe(canvasPrototype, name, function () { resetCanvas(this); }, "set");
      }
      for (const name of ["setAttribute", "removeAttribute"]) {
        observe(canvasPrototype, name, function (_, args) {
          if (/^(width|height)$/i.test(args[0])) resetCanvas(this);
        });
      }
      observe(canvasPrototype, "getContext", function (context) {
        const canvas = this;
        if (!context || watchers.has(canvas)) return;
        const is2D = context instanceof CanvasRenderingContext2D;
        const methods = is2D
          ? ["fill", "stroke", "fillRect", "strokeRect", "drawImage", "putImageData", "fillText", "strokeText"]
          : ["drawArrays", "drawElements", "drawArraysInstanced", "drawElementsInstanced", "blitFramebuffer"];
        const watcher = { arm, drawn: false, pendingPixels: null };
        const hooks = [];
        let instancing;
        function didDraw(_, args, name) {
          if (watcher.drawn) return;
          if (!is2D && !drawsToDefaultFramebuffer(context, name, args)) return;
          if (is2D) watcher.pendingPixels = context;
          watcher.drawn = true;
          for (const restore of hooks) restore();
          hooks.length = 0;
          scheduleInspection();
        }
        function watch(target, names) {
          for (const name of names) {
            const restore = observe(target, name, didDraw);
            if (restore) hooks.push(restore);
          }
        }
        function watchInstancing() {
          watch(instancing, ["drawArraysInstancedANGLE", "drawElementsInstancedANGLE"]);
        }
        function arm() {
          watch(context, methods);
          if (instancing) watchInstancing();
        }
        watchers.set(canvas, watcher);
        arm();
        if (is2D) {
          observe(context, "reset", () => resetCanvas(canvas));
          observe(context, "clearRect", () => {
            if (!watcher.drawn) return;
            watcher.pendingPixels = context;
            scheduleInspection();
          });
        } else {
          observe(context, "getExtension", function (extension, args) {
            if (!extension || instancing || String(args[0]).toLowerCase() !== "angle_instanced_arrays") return;
            instancing = extension;
            if (!watcher.drawn) watchInstancing();
          });
          function clearColorBuffer() {
            if (!watcher.drawn || context.getParameter(context.FRAMEBUFFER_BINDING)) return;
            if (context.isEnabled(context.SCISSOR_TEST)) {
              const [x, y, w, h] = context.getParameter(context.SCISSOR_BOX);
              if (x > 0 || y > 0 || x + w < context.drawingBufferWidth || y + h < context.drawingBufferHeight) return;
            }
            if (context.getParameter(context.COLOR_WRITEMASK)?.every(Boolean)) resetCanvas(canvas);
          }
          observe(context, "clear", function (_, args) {
            if (args[0] & context.COLOR_BUFFER_BIT) clearColorBuffer();
          });
          observe(context, "clearBufferfv", function (_, args) {
            if (args[0] === context.COLOR && args[1] === 0) clearColorBuffer();
          });
        }
        resizeObserver.observe(canvas);
      });
      const resizeObserver = new ResizeObserver(scheduleInspection);
      const mutations = new MutationObserver(scheduleInspection);
      if (document.documentElement) resizeObserver.observe(document.documentElement);
      mutations.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
      function scheduleInspection() {
        if (stopped || frame != null) return;
        frame = requestAnimationFrame(inspect);
      }
      function scheduleStyleInspection() {
        scheduleInspection();
        requestAnimationFrame(scheduleInspection);
      }
      function visible(element) {
        return visibleRect(element, element.getBoundingClientRect());
      }
      function visibleRect(element, rect, stroked = false) {
        if (stroked ? !rect.width && !rect.height : !rect.width || !rect.height) return false;
        if (rect.right <= 0 || rect.bottom <= 0 || rect.left >= innerWidth || rect.top >= innerHeight) return false;
        for (let node = element; node; node = node.parentElement) {
          const style = getComputedStyle(node);
          if (style.display === "none" || (node === element && style.visibility !== "visible")
              || Number(style.opacity) === 0) return false;
        }
        return true;
      }
      function hasPixels(context) {
        const { width, height } = context.canvas;
        if (!width || !height) return false;
        const rows = Math.max(1, Math.floor(1_048_576 / width));
        try {
          for (let y = 0; y < height; y += rows) {
            const data = context.getImageData(0, y, width, Math.min(rows, height - y)).data;
            for (let i = 3; i < data.length; i += 4) {
              if (data[i]) return true;
            }
          }
          return false;
        } catch {
          return true;
        }
      }
      function hasVisibleDrawing(canvas) {
        const watcher = watchers.get(canvas);
        if (!watcher?.drawn || !visible(canvas)) return false;
        const context = watcher.pendingPixels;
        watcher.pendingPixels = null;
        if (!context || hasPixels(context)) return true;
        resetCanvas(canvas);
        return false;
      }
      function hasPaint(color, opacity) {
        if (color === "none" || color === "transparent" || !(parseFloat(opacity) > 0)) return false;
        return !/^(?:rgba\\([^)]*,|[a-z0-9-]+\\([^)]*\\/)\\s*0(?:\\.0+)?%?\\)$/i.test(color);
      }
      function hasSVGArtwork(svg) {
        for (const element of svg.querySelectorAll("path,rect,circle,ellipse,line,polyline,polygon,text,use,image,foreignObject")) {
          if (element.closest("defs,clipPath,mask,pattern,marker,symbol")) continue;
          const style = getComputedStyle(element);
          const stroke = parseFloat(style.strokeWidth) > 0 && hasPaint(style.stroke, style.strokeOpacity);
          if (!stroke && (element.localName === "line" || !hasPaint(style.fill, style.fillOpacity))) continue;
          if (visibleRect(element, element.getBoundingClientRect(), stroke)) return true;
        }
        return false;
      }
      function visibleHTMLText() {
        if (!document.body) return;
        const nodes = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const range = document.createRange();
        let state;
        while (nodes.nextNode()) {
          const node = nodes.currentNode;
          const parent = node.parentElement;
          if (!(parent instanceof HTMLElement) || parent.matches("script,style,noscript")) continue;
          const text = node.data.trim();
          if (!text) continue;
          const loading = /^(?:loading|please wait)\\b/i.test(text);
          if (state && !loading) continue;
          range.selectNodeContents(node);
          if (!visibleRect(parent, range.getBoundingClientRect())) continue;
          if (loading) return "loading";
          state = "artwork";
        }
        return state;
      }
      function hasHTMLArtwork(text) {
        const container = document.querySelector(".wincontainer");
        if (container?.childElementCount && visible(container)) return true;
    \(htmlArtworkChecks)    return text === "artwork" && !document.querySelector("canvas,svg,video,img,iframe");
      }
      function inspect() {
        frame = null;
        if (stopped) return;
        const loading = document.querySelectorAll('#loading-overlay, #p5_loading, [aria-busy="true"], [role="progressbar"]');
        const text = visibleHTMLText();
        if (text === "loading" || [...loading].some(visible)) {
          previous = null;
          return;
        }
        const canvases = [...document.querySelectorAll("canvas")].filter(hasVisibleDrawing);
        const nonCanvas = [...document.querySelectorAll("svg,video,img")].some(e => visible(e)
          && (e.localName !== "svg" || hasSVGArtwork(e))
          && (e.tagName !== "IMG" || e.complete && e.naturalWidth > 0)
          && (e.tagName !== "VIDEO" || e.readyState >= 2));
        const startup = document.querySelector('meta[name="artblocks-review-startup"]');
        const ready = canvases.length > 0 || nonCanvas
          || (!startup && document.readyState === "complete" && hasHTMLArtwork(text));
        const signature = canvases.map(c => {
          const r = c.getBoundingClientRect(); return [c.width,c.height,r.x,r.y,r.width,r.height].join(":");
        }).join("|") + ":" + nonCanvas;
        if (ready) window.dispatchEvent(new Event("artBlocksPreviewInspectResolution"));
        if (ready && signature === previous) {
          present();
          if (startup && window.webkit?.messageHandlers?.artBlocksPreviewPresentation) {
            const metadata = JSON.parse(atob(startup.content));
            window.webkit.messageHandlers.artBlocksPreviewPresentation.postMessage({
              generation: window.__artBlocksPreviewGeneration,
              collectionId: metadata.collectionId, tokenId: metadata.tokenId,
              ready: true
            });
          }
          stopInspection();
          return;
        }
        const needsAnotherFrame = ready && signature !== previous;
        previous = ready ? signature : null;
        if (needsAnotherFrame) scheduleInspection();
      }
      document.addEventListener("DOMContentLoaded", scheduleInspection, { once: true });
      document.addEventListener("load", scheduleInspection, true);
      document.addEventListener("loadeddata", scheduleInspection, true);
      document.addEventListener("canplay", scheduleInspection, true);
      const styleEvents = ["transitionstart", "transitionend", "animationstart", "animationend"];
      styleEvents.forEach(name => document.addEventListener(name, scheduleStyleInspection, true));
      function stopInspection() {
        stopped = true;
        restores.forEach(restore => restore());
        if (frame != null) cancelAnimationFrame(frame);
        resizeObserver.disconnect();
        mutations.disconnect();
        window.removeEventListener("pagehide", stopInspection);
        document.removeEventListener("DOMContentLoaded", scheduleInspection);
        document.removeEventListener("load", scheduleInspection, true);
        document.removeEventListener("loadeddata", scheduleInspection, true);
        document.removeEventListener("canplay", scheduleInspection, true);
        styleEvents.forEach(name => document.removeEventListener(name, scheduleStyleInspection, true));
      }
      window.addEventListener("pagehide", stopInspection, { once: true });
    }());
    """

    private static func insertingInHead(_ content: String, into document: String) -> String {
        if let head = document.range(of: #"<head(?:\s[^>]*)?>"#, options: [.regularExpression, .caseInsensitive]) {
            var result = document
            result.insert(contentsOf: "\n" + content, at: head.upperBound)
            return result
        }
        if let doctype = document.range(of: #"<!doctype[^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            var result = document
            result.insert(contentsOf: "\n" + content, at: doctype.upperBound)
            return result
        }
        return content + "\n" + document
    }

    private static let hypertypeDependencyReference = PersistentJavaScriptLibrary.hypertypeReference

    static func requiredDependencies(in html: String, collectionId: String?) -> [PersistentArtworkDependency] {
        PersistentJavaScriptLibrary.requiredDependencies(in: html).filter {
            $0 != .hypertype || collectionId == PersistentArtworkDependency.hypertype.collectionId
        }
    }

    static func requiredDependency(in html: String, collectionId: String?) -> PersistentArtworkDependency? {
        requiredDependencies(in: html, collectionId: collectionId).first
    }

    static func resolveDependencies(
        in html: String,
        collectionId: String?,
        cache: PersistentArtworkDependencyCache
    ) async throws -> String {
        guard !requiredDependencies(in: html, collectionId: collectionId).isEmpty else { return html }
        return try await PersistentJavaScriptLibrary.resolve(html, cache: cache)
    }

    private static func persistentHypertypeDependency(_ script: Script, digest: String) -> String {
        let cid = "QmXWXHGkxYFjJF5AuPiVB91VXK31LnoPN9EXKgiWFUvfT6"
        guard script.usesArtBlocksRenderer, script.kind == .svg,
              script.name == "Hypertype", script.chain == .ethereum,
              script.address == "0xbb5471c292065d3b01b2e81e299267221ae9a250", script.abId == "0",
              script.id == "0xbb5471c292065d3b01b2e81e299267221ae9a2500",
              let dependencies = script.externalAssetDependencies, dependencies.count == 1,
              let dependency = dependencies.first, dependency.index == 0,
              dependency.dependency_type == "IPFS", dependency.cid == cid,
              dependency.data == nil, dependency.bytecode_address == nil,
              digest == "d90c56c0fe5a34593123ad9ff81cb4da43981c1f182a70ca5e2b1be777955e51" else { return "" }
        return """
        (function nftPlayerHypertypePersistentDependency() {
          const prototype = HTMLScriptElement.prototype;
          const descriptor = Object.getOwnPropertyDescriptor(prototype, "src");
          const source = tokenData.preferredIPFSGateway + "\(cid)";
          Object.defineProperty(prototype, "src", Object.assign({}, descriptor, {
            set: function (value) {
              if (String(value) === source) {
                Object.defineProperty(prototype, "src", descriptor);
                return descriptor.set.call(this, "\(hypertypeDependencyReference)");
              }
              return descriptor.set.call(this, value);
            }
          }));
        }());
        """
    }

    private static func artBlocksTokenData(script: Script, token: CollectionTokens.Item, hash: String) -> String {
        var value: [String: Any] = ["tokenId": token.id]
        if script.address.lowercased() == "0x059edd72cd353df5106d2b9cc5ab83a52287ac3a" {
            value["hashes"] = [hash]
        } else {
            value["hash"] = hash
        }
        value["preferredIPFSGateway"] = ""
        value["preferredArweaveGateway"] = ""
        value["externalAssetDependencies"] = (script.externalAssetDependencies ?? []).map { dependency in
            var fields: [String: Any] = [
                "index": dependency.index,
                "cid": dependency.cid,
                "dependency_type": dependency.dependency_type
            ]
            let numericTypes = ["IPFS": 0, "ARWEAVE": 1, "ONCHAIN": 2, "ART_BLOCKS_DEPENDENCY_REGISTRY": 3]
            fields["dependencyType"] = numericTypes[dependency.dependency_type]
            if dependency.index == 0,
               dependency.dependency_type == "ONCHAIN",
               dependency.bytecode_address?.lowercased() == "0x00000000a78e278b2d2e2935faebe19ee9f1ff14",
               let parameters = token.contractParameters {
                fields["data"] = parameters
            } else if let data = dependency.data, data != "#web3call_contract#" {
                fields["data"] = data
            }
            if let address = dependency.bytecode_address {
                fields["bytecode_address"] = address
            }
            return fields
        }
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        let json = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003c")
        return "let tokenData = \(json);"
    }

    private static func moduleImportMap(script: Script, threeLibrary: String) -> String {
        var imports = ["three": threeLibrary]
        if script.additionalLibraries?.contains(.tone1504) == true {
            imports["https://cdnjs.cloudflare.com/ajax/libs/tone/15.0.4/Tone.min.js"] = moduleDataURL("export default window.Tone;")
        }
        let data = try! JSONSerialization.data(withJSONObject: ["imports": imports], options: [.sortedKeys, .withoutEscapingSlashes])
        return "<script type=\"importmap\">\(String(decoding: data, as: UTF8.self))</script>"
    }

    private static func escapedInlineLibrary(_ source: String) -> String {
        if let library = PersistentJavaScriptLibrary.all.first(where: { PersistentJavaScriptLibrary.reference(for: $0) == source }) {
            return PersistentJavaScriptLibrary.reference(for: library, format: .escapedInline)
        }
        return source.replacingOccurrences(of: "</script", with: "<\\/script")
    }

    private static func moduleDataURL(_ source: String) -> String {
        if let reference = PersistentJavaScriptLibrary.dataURLReference(forInlineReference: source) { return reference }
        return "data:text/javascript;base64," + Data(source.utf8).base64EncodedString()
    }

    private static func artworkErrorBootstrap(
        collectionId: String,
        tokenId: String,
        measuresProcessingSampling: Bool = false,
        frameDrivenPresentation: Bool = false
    ) -> String {
        let identityData = try! JSONSerialization.data(withJSONObject: [
            "collectionId": collectionId,
            "tokenId": tokenId
        ], options: [.sortedKeys])
        let identity = String(decoding: identityData, as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
#if os(macOS)
        let resolutionListener = """
          window.addEventListener("artBlocksPreviewInspectResolution", inspectResolution);
          window.__artBlocksPreviewHasDrawing = canvas => renderedCanvases.has(canvas);
        """ + "\n          "
        let drawingObserver = """
            const restores = new Set();
            let stopped = false;
          \(methodObserver)
            function didDraw(_, args, name) {
              if (!is2D && !drawsToDefaultFramebuffer(context, name, args)) return;
              renderedCanvases.add(canvas);
              stopped = true;
              restores.forEach(restore => restore());
            }
            for (const name of methods) observe(context, name, didDraw);
            if (!is2D) {
              observe(context, "blitFramebuffer", didDraw);
              let instancing;
              observe(context, "getExtension", function (extension, args) {
                if (!extension || instancing || String(args[0]).toLowerCase() !== "angle_instanced_arrays") return;
                instancing = extension;
                observe(instancing, "drawArraysInstancedANGLE", didDraw);
                observe(instancing, "drawElementsInstancedANGLE", didDraw);
              });
            }
        """
#else
        let resolutionListener = frameDrivenPresentation
            ? "window.addEventListener(\"artBlocksPreviewInspectResolution\", inspectResolution);\n          "
            : ""
        let drawingObserver = """
            const originals = new Map();
            methods.forEach(function (name) {
              const original = context[name];
              if (typeof original !== "function") return;
              const descriptor = Object.getOwnPropertyDescriptor(context, name);
              try {
                Object.defineProperty(context, name, { configurable: true, writable: true, value: function () {
                  if (!is2D && !drawsToDefaultFramebuffer(context, name, arguments)) {
                    return original.apply(this, arguments);
                  }
                  renderedCanvases.add(canvas);
                  originals.forEach(function (entry, method) {
                    if (entry.descriptor) Object.defineProperty(context, method, entry.descriptor);
                    else delete context[method];
                  });
                  originals.clear();
                  return original.apply(this, arguments);
                } });
                originals.set(name, { descriptor: descriptor });
              } catch (_) {}
            });
        """
#endif
        return """
        <script>
        (function () {
          const identity = \(identity);
          const generation = window.__artBlocksPreviewGeneration || null;
          const measuresProcessingSampling = \(measuresProcessingSampling ? "true" : "false");
          function post(handlerName, fields) {
            const handler = window.webkit && window.webkit.messageHandlers
              && window.webkit.messageHandlers[handlerName];
            if (handler) handler.postMessage(Object.assign({ generation: generation }, identity, fields));
          }
          window.showPreviewError = function (message) {
            message = String(message || "The artwork could not be rendered.");
            console.error("Art Blocks preview", identity.collectionId, identity.tokenId, message);
            post("artBlocksPreviewError", { message: message });
          };
          const assetRecords = new WeakMap();
          const pendingAssets = new Set();
          let pageIsHidden = false;
          function reportRequestFailure(source, error) {
            if (pageIsHidden || error && error.name === "AbortError") return;
            const detail = error ? ": " + String(error.message || error) : "";
            window.showPreviewError("Could not load artwork asset: " + String(source) + detail);
          }
          function watchRequest(source) {
            if (pageIsHidden) return function () {};
            let url;
            try { url = new URL(String(source), document.baseURI); } catch (_) { return function () {}; }
            if (url.protocol !== "https:" && url.protocol !== "http:") return function () {};
            let timer;
            const record = { finish: function () {
              clearTimeout(timer);
              pendingAssets.delete(record);
            } };
            pendingAssets.add(record);
            timer = setTimeout(function () {
              record.finish();
              window.showPreviewError("Timed out loading artwork asset: " + url.href);
            }, 60000);
            return record.finish;
          }
          const watchedResponses = new WeakSet();
          function watchResponse(response, source) {
            if (watchedResponses.has(response)) return response;
            watchedResponses.add(response);
            ["arrayBuffer", "blob", "bytes", "formData", "json", "text"].forEach(function (name) {
              const consume = response[name];
              if (typeof consume !== "function") return;
              try { Object.defineProperty(response, name, { configurable: true, writable: true, value: function () {
                const finish = watchRequest(source);
                try {
                  return consume.apply(this, arguments).then(function (body) {
                    finish();
                    return body;
                  }, function (error) {
                    finish();
                    reportRequestFailure(source, error);
                    throw error;
                  });
                } catch (error) {
                  finish();
                  reportRequestFailure(source, error);
                  throw error;
                }
              } }); } catch (_) {}
            });
            const clone = response.clone;
            try { Object.defineProperty(response, "clone", { configurable: true, writable: true, value: function () {
              return watchResponse(clone.apply(this, arguments), source);
            } }); } catch (_) {}
            return response;
          }
          const fetch = window.fetch;
          window.fetch = function (input, options) {
            const source = input && input.url || input;
            const finish = watchRequest(source);
            try {
              return fetch.call(this, input, options).then(function (response) {
                finish();
                if (response.status >= 400) {
                  reportRequestFailure(response.url || source, "HTTP " + response.status);
                }
                return watchResponse(response, source);
              }, function (error) {
                finish();
                reportRequestFailure(source, error);
                throw error;
              });
            } catch (error) {
              finish();
              reportRequestFailure(source, error);
              throw error;
            }
          };
          const xhrSources = new WeakMap();
          const open = XMLHttpRequest.prototype.open;
          const send = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.open = function (method, source) {
            xhrSources.set(this, source);
            return open.apply(this, arguments);
          };
          XMLHttpRequest.prototype.send = function () {
            const finish = watchRequest(xhrSources.get(this));
            this.addEventListener("loadend", finish, { once: true });
            try { return send.apply(this, arguments); } catch (error) {
              finish();
              throw error;
            }
          };
          function watchAsset(element, source, restart) {
            const previous = assetRecords.get(element);
            function stopPrevious() {
              if (previous) previous.finish();
              assetRecords.delete(element);
            }
            let url;
            try { url = new URL(String(source), document.baseURI); } catch (_) { stopPrevious(); return; }
            if (url.protocol !== "https:" && url.protocol !== "http:") { stopPrevious(); return; }
            if (previous && previous.url === url.href && !restart) return;
            if (previous) previous.finish();
            const record = { url: url.href, finish: null };
            let timer;
            function finish() {
              clearTimeout(timer);
              element.removeEventListener("load", finish);
              element.removeEventListener("error", fail);
              pendingAssets.delete(record);
            }
            function fail() {
              finish();
              window.showPreviewError("Could not load artwork asset: " + record.url);
            }
            record.finish = finish;
            assetRecords.set(element, record);
            pendingAssets.add(record);
            element.addEventListener("load", finish);
            element.addEventListener("error", fail);
            timer = setTimeout(function () {
              finish();
              window.showPreviewError("Timed out loading artwork asset: " + record.url);
            }, 60000);
            if (!restart && element.tagName === "IMG" && element.complete && element.naturalWidth > 0) finish();
          }
          [HTMLImageElement.prototype, HTMLScriptElement.prototype].forEach(function (prototype) {
            const descriptor = Object.getOwnPropertyDescriptor(prototype, "src");
            if (!descriptor || !descriptor.set || !descriptor.configurable) return;
            Object.defineProperty(prototype, "src", {
              configurable: descriptor.configurable,
              enumerable: descriptor.enumerable,
              get: descriptor.get,
              set: function (value) {
                watchAsset(this, value, true);
                try { descriptor.set.call(this, value); } catch (error) {
                  const record = assetRecords.get(this);
                  if (record) record.finish();
                  throw error;
                }
              }
            });
          });
          function discoverAssets(node) {
            if (node.nodeType !== 1) return;
            if (node.matches("img[src],script[src]")) watchAsset(node, node.getAttribute("src"), false);
            node.querySelectorAll("img[src],script[src]").forEach(function (element) {
              watchAsset(element, element.getAttribute("src"), false);
            });
          }
          const assetObserver = new MutationObserver(function (mutations) {
            mutations.forEach(function (mutation) {
              if (mutation.type === "attributes") discoverAssets(mutation.target);
              else mutation.addedNodes.forEach(discoverAssets);
            });
          });
          assetObserver.observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: ["src"] });
          window.addEventListener("pagehide", function () {
            pageIsHidden = true;
            assetObserver.disconnect();
            pendingAssets.forEach(function (record) { record.finish(); });
          }, { once: true });
          window.addEventListener("error", function (event) {
            const target = event.target;
            if (target && assetRecords.has(target)) return;
            const source = target && (target.currentSrc || target.src || target.href);
            window.showPreviewError(event.message || (source ? "Could not load " + source : "Artwork script failed."));
          }, true);
          window.addEventListener("unhandledrejection", function (event) {
            const reason = event.reason;
            window.showPreviewError(reason && reason.message || reason || "Artwork promise failed.");
          });
          document.addEventListener("DOMContentLoaded", function () {
            post("artBlocksPreviewReady", {});
          }, { once: true });
          let resolutionTimer;
          let previousResolution;
          let reportedResolution;
          const renderedCanvases = new WeakSet();
          const observedContexts = new WeakSet();
          const canvasWidth = Object.getOwnPropertyDescriptor(HTMLCanvasElement.prototype, "width").get;
          const canvasHeight = Object.getOwnPropertyDescriptor(HTMLCanvasElement.prototype, "height").get;
          const canvasGetContext = HTMLCanvasElement.prototype.getContext;
          \(webGLDrawValidation)
          function observeDrawing(canvas, context) {
            if (observedContexts.has(context)) return;
            observedContexts.add(context);
            const is2D = context instanceof CanvasRenderingContext2D;
            const methods = is2D
              ? ["fill", "stroke", "fillRect", "strokeRect", "drawImage", "putImageData", "fillText", "strokeText"]
              : ["drawArrays", "drawElements", "drawArraysInstanced", "drawElementsInstanced"];
        \(drawingObserver)
          }
          HTMLCanvasElement.prototype.getContext = function () {
            const context = canvasGetContext.apply(this, arguments);
            if (context) observeDrawing(this, context);
            return context;
          };
          const transferCanvas = HTMLCanvasElement.prototype.transferControlToOffscreen;
          if (typeof transferCanvas === "function") {
            HTMLCanvasElement.prototype.transferControlToOffscreen = function () {
              const canvas = transferCanvas.apply(this, arguments);
              renderedCanvases.add(this);
              return canvas;
            };
          }
          function inspectResolution() {
            if (pageIsHidden) return;
            const visualViewport = window.visualViewport;
            const viewportWidth = window.innerWidth, viewportHeight = window.innerHeight;
            const viewportScale = visualViewport ? visualViewport.scale : 1;
            if (!(viewportWidth > 0 && viewportHeight > 0)) return;
            const canvases = [];
            document.querySelectorAll("canvas").forEach(function (canvas, index) {
              if (!renderedCanvases.has(canvas)) return;
              const rect = canvas.getBoundingClientRect();
              const bitmapWidth = canvasWidth.call(canvas), bitmapHeight = canvasHeight.call(canvas);
              if (!(bitmapWidth > 0 && bitmapHeight > 0 && rect.width > 0 && rect.height > 0)) return;
              let element = canvas;
              let preservesSampling = false;
              while (element) {
                const style = getComputedStyle(element);
                if (style.display === "none" || style.visibility === "hidden" || Number(style.opacity) === 0) return;
                const blur = style.filter.match(/blur\\(\\s*([\\d.]+)px\\s*\\)/);
                if ((!measuresProcessingSampling && (style.imageRendering === "pixelated" || style.imageRendering === "crisp-edges"))
                    || (blur && Number(blur[1]) > 0)) preservesSampling = true;
                element = element.parentElement;
              }
              const visibleWidth = Math.max(0, Math.min(rect.right, viewportWidth) - Math.max(rect.left, 0));
              const visibleHeight = Math.max(0, Math.min(rect.bottom, viewportHeight) - Math.max(rect.top, 0));
              const area = visibleWidth * visibleHeight;
              if (area > 0) canvases.push({canvas: canvas, key: canvas.id ? "id:" + canvas.id : "canvas:" + index, bitmapWidth: bitmapWidth, bitmapHeight: bitmapHeight,
                rect: rect, area: area, preservesSampling: preservesSampling});
            });
            if (!canvases.length) return;
            const surfaces = canvases.filter(function (entry) { return !entry.preservesSampling; });
            if (!surfaces.length) return;
            const density = Math.max(0.01, (Number(window.devicePixelRatio) || 1) * viewportScale);
            const signature = surfaces.map(function (entry) {
              return [entry.key, entry.bitmapWidth, entry.bitmapHeight, entry.rect.width, entry.rect.height, entry.rect.x, entry.rect.y].join(":");
            }).join("|") + ":" + density;
            if (signature !== previousResolution) {
              previousResolution = signature;
              return;
            }
            if (signature === reportedResolution) return;
            let factor = 0;
            let measured = surfaces[0];
            surfaces.forEach(function (entry) {
              const needed = Math.max(entry.rect.width * density / entry.bitmapWidth,
                entry.rect.height * density / entry.bitmapHeight);
              if (needed > factor) {
                factor = needed;
                measured = entry;
              }
            });
            window.__artBlocksPreviewResolution = {
              factor: factor, canvasWidth: measured.bitmapWidth, canvasHeight: measured.bitmapHeight,
              cssWidth: measured.rect.width, cssHeight: measured.rect.height, viewportScale: viewportScale,
              measuredSurfaceKey: measured.key, preservedSamplingSurfaces: canvases.length - surfaces.length,
              surfaces: surfaces.map(function (entry) {
                return { key: entry.key, canvasWidth: entry.bitmapWidth, canvasHeight: entry.bitmapHeight,
                  cssWidth: entry.rect.width, cssHeight: entry.rect.height };
              })
            };
            reportedResolution = signature;
            post("artBlocksPreviewResolution", window.__artBlocksPreviewResolution);
          }
          \(resolutionListener)function scheduleResolutionInspection() {
            inspectResolution();
            if (!pageIsHidden) resolutionTimer = setTimeout(scheduleResolutionInspection, reportedResolution ? 1000 : 250);
          }
          document.addEventListener("DOMContentLoaded", function () {
            scheduleResolutionInspection();
          }, { once: true });
          window.addEventListener("pagehide", function () { clearTimeout(resolutionTimer); }, { once: true });
        }());
        </script>
        """
    }
}
