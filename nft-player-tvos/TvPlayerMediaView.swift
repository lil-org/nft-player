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
    let preferredPrefetchDirection: PlayerMediaPrefetchDirection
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
                    .onAppear { onDependencyFailureChange?(false) }
            case let .web(page):
                TvGeneratedTokenView(
                    webContent: .localHTML(string: page.html, directoryURL: DownloadableMediaCache.shared.webViewHTMLDirectoryURL),
                    localMedia: .init(
                        id: page.id,
                        kind: page.kind,
                        expectedURL: page.expectedURL,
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
                TvGeneratedTokenView(
                    webContent: .web(.html(html)),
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
        loader.load(PlayerMediaSelection(descriptor, adjacent: window?.adjacentDescriptor))
    }

    private func fallbackURL(for token: GeneratedToken) -> URL? {
        fallbackURL(for: token, descriptor: nil)
    }

    private func fallbackURL(
        for token: GeneratedToken,
        descriptor: PlayerMediaDescriptor?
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

private struct TvPlayerRenderKey: Hashable {
    let collectionId: String
    let tokenId: String
    let context: PlayerTokenContext?
    let media: PlayerMediaDescriptor.Media?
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
