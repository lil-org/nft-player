// ∅ 2026 lil org

import Foundation
import SwiftUI
import UIKit

struct TvPlayerMediaView: View {

    let token: GeneratedToken
    let context: PlayerTokenContext?
    let preferredPrefetchDirection: DownloadableMediaCache.PrefetchDirection
    var onDependencyFailureChange: ((Bool) -> Void)?

    @State private var ownerId = UUID()
    @State private var loader = PlayerMediaLoader()

    var body: some View {
        content
            .onAppear(perform: renderCurrentContent)
            .onChange(of: renderKey) { _, _ in
                renderCurrentContent()
            }
            .task(id: renderKey) {
                for await _ in NotificationCenter.default.notifications(
                    named: .downloadableMediaCacheFileAvailabilityDidChange
                ) {
                    guard !Task.isCancelled else { return }
                    if let descriptor = downloadableMediaDescriptor {
                        load(descriptor)
                    }
                }
            }
            .onDisappear {
                loader.reset()
                DownloadableMediaCache.shared.clearActiveWindow(ownerId: ownerId)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let descriptor = downloadableMediaDescriptor {
            switch loader.content(for: descriptor) {
            case let .image(staticImage):
                Image(uiImage: staticImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
            case let .web(page):
                TvGeneratedTokenView(
                    webContent: localWebContent(for: descriptor, page: page),
                    fallbackURL: fallbackURL(for: token, descriptor: descriptor),
                    onLocalLoadFailure: { loader.webPageDidFail(page.id) },
                    onDependencyFailureChange: onDependencyFailureChange
                )
            case .fallback:
                TvGeneratedTokenView(
                    contentString: token.html,
                    fallbackURL: fallbackURL(for: token, descriptor: descriptor),
                    onDependencyFailureChange: onDependencyFailureChange
                )
            case .loading:
                Color.black
            }
        } else {
            TvGeneratedTokenView(
                contentString: token.html,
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

    private var downloadableMediaDescriptor: CollectionCatalogDownloadableMediaDescriptor? {
        CollectionCatalog.downloadableMediaDescriptor(for: context)
    }

    private func renderCurrentContent() {
        let cache = DownloadableMediaCache.shared
        guard let descriptor = cache.prepareWindow(
            for: context,
            ownerId: ownerId,
            direction: preferredPrefetchDirection
        ) else {
            cache.clearActiveWindow(ownerId: ownerId)
            loader.reset()
            return
        }
        load(descriptor)
    }

    private func load(_ descriptor: CollectionCatalogDownloadableMediaDescriptor) {
        let adjacent: CollectionCatalogDownloadableMediaDescriptor?
        if case .animatedImage = descriptor.media {
            adjacent = DownloadableMediaCache.adjacentDescriptor(
                for: context, direction: preferredPrefetchDirection
            )
        } else {
            adjacent = nil
        }
        loader.load(descriptor, adjacentImage: adjacent)
    }

    private func localWebContent(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor,
        page: PlayerMediaLoader.WebPage
    ) -> TvWebContent {
        let html: String
        switch descriptor.media {
        case .animatedImage:
            html = appendingLocalMediaFailureSignal(to: page.html, elementId: DownloadableTokenHTML.imageElementId)
        case .video:
            html = appendingLocalMediaFailureSignal(to: page.html, elementId: DownloadableTokenHTML.videoElementId)
        case .html, .staticImage:
            html = page.html
        }
        return .localHTML(string: html, directoryURL: DownloadableMediaCache.shared.webViewHTMLDirectoryURL)
    }

    private func appendingLocalMediaFailureSignal(to html: String, elementId: String) -> String {
        let script = """
        <script>
        (function() {
            const element = document.getElementById("\(elementId)");
            if (!element) {
                window.location.href = "\(TvGeneratedTokenView.localMediaFailureURLString)";
                return;
            }
            element.addEventListener("error", function() {
                window.location.href = "\(TvGeneratedTokenView.localMediaFailureURLString)";
            }, { once: true });
        })();
        </script>
        """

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

    static func preparedModel(
        initialItemId: String?,
        initialTokenId: String? = nil,
        continueViewingCollectionId: String? = nil
    ) -> PlayerModel {
        if let preparedToken = PlayerTokenPrewarmer.preparedToken(
            initialCollectionId: initialItemId,
            initialTokenId: initialTokenId
        ) {
            return PlayerModel(token: preparedToken)
        }
        if let initialItemId {
            return PlayerModel(
                collectionId: initialItemId,
                initialTokenId: initialTokenId,
                continueViewingCollectionId: continueViewingCollectionId ?? initialItemId
            )
        }
        return PlayerModel(specificCollectionId: nil, notTokenId: nil)
    }
}
