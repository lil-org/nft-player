// ∅ 2026 lil org

import Foundation
import PlayerMediaCache
import SwiftUI
import UIKit
import PlayerCatalog
import PlayerMedia
import PlayerSync

struct TvPlayerMediaView: View {

    let page: PlayerPlaybackPage
    let playback: PlayerPlaybackSession
    let preferredPrefetchDirection: PlayerMediaPrefetchDirection
    var onDependencyFailureChange: ((Bool) -> Void)?

    private var token: GeneratedToken { page.token }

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
                    .onAppear { onDependencyFailureChange?(false) }
            case let .web(webPage):
                TvGeneratedTokenView(
                    webContent: .localHTML(string: webPage.html, directoryURL: DownloadableMediaCache.shared.webViewHTMLDirectoryURL),
                    localMedia: .init(
                        id: webPage.id,
                        kind: webPage.kind,
                        expectedURL: webPage.expectedURL,
                        onPresented: { [weak loader, id = webPage.id] in loader?.webPageDidPresent(id) },
                        onFailure: { [weak loader, id = webPage.id] failure in
                            await loader?.webPageDidFail(id, failure: failure)
                        }
                    ),
                    imagePreload: webPage.preload,
                    fallbackURL: fallbackURL(for: descriptor),
                    onDependencyFailureChange: onDependencyFailureChange
                )
                .id(webPage.id)
            case let .fallback(html, preload):
                let fallback = loader.fallback(for: descriptor)
                TvGeneratedTokenView(
                    webContent: .web(.html(html)),
                    fallbackMedia: fallback,
                    imagePreload: preload,
                    fallbackURL: fallbackURL(for: descriptor),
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
                fallbackURL: fallbackURL(for: nil),
                onDependencyFailureChange: onDependencyFailureChange
            )
        }
    }

    private var renderKey: TvPlayerRenderKey {
        TvPlayerRenderKey(page: page, preferredPrefetchDirection: preferredPrefetchDirection)
    }

    private func renderCurrentContent() {
        let cache = DownloadableMediaCache.shared
        guard let descriptor = token.downloadableMediaDescriptor else {
            cache.clearActiveWindow(ownerId: ownerId)
            loader.reset()
            return
        }
        let adjacent: PlayerMediaDescriptor?
        if let window = playback.downloadableMediaWindow(for: page, direction: preferredPrefetchDirection) {
            adjacent = cache.prepareWindow(window, ownerId: ownerId).adjacentDescriptor
        } else {
            cache.clearActiveWindow(ownerId: ownerId)
            adjacent = nil
        }
        loader.load(PlayerMediaSelection(descriptor, adjacent: adjacent))
    }

    private func fallbackURL(for descriptor: PlayerMediaDescriptor?) -> URL? {
        if let imageURL = directlyDecodableImageFallbackURL(for: descriptor) {
            return imageURL
        }

        guard let collection = SuggestedItemsService.item(id: page.context.collectionId),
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
        return CollectionBrowseImageURLMapping.generativeMidURL(
            slug: collection.internalSlug,
            sourceIndex: page.context.tokenIndex
        )
    }

    private func directlyDecodableImageFallbackURL(
        for descriptor: PlayerMediaDescriptor?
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

private struct TvPlayerRenderKey: Equatable {
    let page: PlayerPlaybackPage
    let preferredPrefetchDirection: PlayerMediaPrefetchDirection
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
