// ∅ 2026 lil org

import Foundation
import PlayerMediaCache
import SwiftUI
import UIKit
import PlayerCatalog
import PlayerMedia
import PlayerSync

struct TvPlayerMediaView: View {

    let token: GeneratedToken
    let context: PlayerTokenContext?
    let preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection
    let mediaWindowBuilder: PlayerMediaWindowBuilder
    var onDependencyFailureChange: ((Bool) -> Void)?

    @State private var ownerId = UUID()
    @State private var loader = PlayerMediaLoader()

    var body: some View {
        content
            .onAppear(perform: renderCurrentContent)
            .onChange(of: renderKey) { _, _ in
                renderCurrentContent()
            }
            .task { await loader.observeFileAvailability() }
            .onDisappear {
                loader.reset()
                DownloadableMediaCache.shared.clearActiveWindow(ownerId: ownerId)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let descriptor = token.downloadableMediaDescriptor {
            switch loader.content(for: descriptor) {
            case let .image(entry):
                Image(uiImage: entry.image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            case let .web(page):
                TvGeneratedTokenView(
                    webContent: localWebContent(for: descriptor, page: page),
                    localMedia: .init(
                        id: page.id,
                        kind: descriptor.webMediaKind,
                        expectedURL: descriptor.webMediaKind == .video ? page.fileURL : page.imageURL,
                        onPresented: { [weak loader, id = page.id] in loader?.webPageDidPresent(id) },
                        onFailure: { [weak loader, id = page.id] failure in
                            await loader?.webPageDidFail(id, failure: failure)
                        }
                    ),
                    imagePreload: page.preload,
                    fallbackURL: fallbackURL(for: token, descriptor: descriptor),
                    onDependencyFailureChange: onDependencyFailureChange
                )
                .id(page.id)
            case let .fallback(html, preload):
                let fallback = loader.fallback(for: descriptor)
                let content = fallback.map {
                    appendingMediaSignals(to: html, kind: $0.kind, id: $0.id, url: $0.url, isFallback: true)
                } ?? html
                TvGeneratedTokenView(
                    webContent: .web(.html(content)),
                    fallbackMedia: fallback,
                    imagePreload: preload,
                    fallbackURL: fallbackURL(for: token, descriptor: descriptor),
                    onDependencyFailureChange: onDependencyFailureChange
                )
                .id(fallback?.id)
            case let .unavailable(attempt):
                PlayerMediaRetryView { loader.retry(attempt) }
                    .onAppear { onDependencyFailureChange?(true) }
                    .onDisappear { onDependencyFailureChange?(false) }
            case .loading:
                Color.black
            }
        } else if case let .web(source) = token.content {
            TvGeneratedTokenView(
                webContent: .web(source),
                fallbackURL: fallbackURL(for: token),
                onDependencyFailureChange: onDependencyFailureChange
            )
        }
    }

    private var renderKey: TvPlayerRenderKey {
        TvPlayerRenderKey(
            collectionId: context?.collectionId ?? token.fullCollectionId,
            tokenId: token.id,
            context: context,
            media: token.media,
            preferredPrefetchDirection: preferredPrefetchDirection
        )
    }

    private func renderCurrentContent() {
        let cache = DownloadableMediaCache.shared
        guard let descriptor = token.downloadableMediaDescriptor else {
            cache.clearActiveWindow(ownerId: ownerId)
            loader.reset()
            return
        }
        let window = cache.prepareWindow(
            for: context, ownerId: ownerId, direction: preferredPrefetchDirection, using: mediaWindowBuilder
        )
        if window == nil { cache.clearActiveWindow(ownerId: ownerId) }
        loader.load(PlayerMediaRequest(descriptor, adjacent: window?.adjacentDescriptor))
    }

    private func localWebContent(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        page: PlayerMediaLoader.WebPage
    ) -> TvWebContent<ArtworkSource> {
        let html = appendingMediaSignals(
            to: page.html, kind: descriptor.webMediaKind, id: page.id, url: page.fileURL, isFallback: false
        )
        return .localHTML(string: html, directoryURL: DownloadableMediaCache.shared.webViewHTMLDirectoryURL)
    }

    private func appendingMediaSignals(
        to html: String, kind: DownloadableWebMediaKind, id: UUID, url: URL, isFallback: Bool
    ) -> String {
        guard kind != .htmlDocument else { return html }
        let signals: String
        if kind == .video {
            signals = isFallback
                ? PlayerVideoSignals.fallbackScript(id: id, url: url)
                : PlayerVideoSignals.localScript(id: id, url: url)
        } else {
            signals = """
            (() => {
                const element = document.getElementById("\(kind.elementID)");
                function signalFailure() {
                    window.location.href = "\(PlayerVideoSignals.urlScheme)://error/\(id.uuidString)?position=0";
                }
                if (element?.error) return signalFailure();
                element?.addEventListener("error", signalFailure, { once: true });
            })();
            """
        }
        let script = "<script>\n\(signals)\n</script>"

        guard let bodyCloseRange = html.range(
            of: "</body>",
            options: [.caseInsensitive, .backwards]
        ) else {
            return html + "\n" + script
        }

        var html = html
        html.insert(contentsOf: "\n\(script)\n", at: bodyCloseRange.lowerBound)
        return html
    }

    private func fallbackURL(for token: GeneratedToken) -> URL? {
        fallbackURL(for: token, descriptor: nil)
    }

    private func fallbackURL(
        for token: GeneratedToken,
        descriptor: CollectionCatalogDownloadableMediaDescriptor?
    ) -> URL? {
        if let imageURL = directlyDecodableImageFallbackURL(for: descriptor) {
            return imageURL
        }

        let collectionId = context?.collectionId ?? token.fullCollectionId
        guard let collection = SuggestedItemsService.item(id: collectionId),
              collection.hasMid != false else {
            return nil
        }
        if let descriptor {
            return CollectionBrowseImageURLMapping.downloadableMidURL(
                for: descriptor.url,
                standardThumbsPathsAvailable: collection.standardThumbsPathsAvailable == true,
                standardThumbsBaseURL: collection.standardThumbsBaseURL
            )
        }
        guard let script = collection.script, !script.kind.isNativeRenderer else {
            return nil
        }
        let sourceIndex = context?.tokenIndex ?? CollectionCatalog.tokenIndex(
            specificCollectionId: collectionId,
            tokenId: token.id
        )
        return CollectionBrowseImageURLMapping.generativeMidURL(
            slug: collection.internalSlug,
            sourceIndex: sourceIndex
        )
    }

    private func directlyDecodableImageFallbackURL(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor?
    ) -> URL? {
        guard let descriptor, ArtworkAssetPolicy.allowsRemoteURL(descriptor.url) else {
            return nil
        }

        switch descriptor.media {
        case .staticImage, .animatedImage:
            return descriptor.fileExtension == "svg" ? nil : descriptor.url
        case .video, .html:
            return nil
        }
    }
}

private struct TvPlayerRenderKey: Hashable {
    let collectionId: String
    let tokenId: String
    let context: PlayerTokenContext?
    let media: GeneratedTokenMedia?
    let preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection
}

enum TvPlayerPrewarmer {

    static func scheduleAfterLaunch(continueViewingProgress: PlayerViewingProgress?, initialCollectionIds: [String]) {
        TvGeneratedTokenView.scheduleFirstUsePrewarm()
        PlayerTokenPrewarmer.scheduleAfterLaunch(
            continueViewingProgress: continueViewingProgress,
            initialCollectionIds: initialCollectionIds
        )
    }
}
