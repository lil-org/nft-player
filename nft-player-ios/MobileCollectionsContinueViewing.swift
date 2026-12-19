import SwiftUI
import UIKit

struct MobileCollectionCoverThumbnailImage: View {
    let assetName: String
    let size: CGFloat

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: LoadedImage?
    @State private var refreshID = 0
    @State private var isVisible = false

    var body: some View {
        ZStack {
            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.white.opacity(0.18)
            }
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .task(id: "\(thumbnailLoadKey)-\(refreshID)") {
            await loadImage(for: thumbnailLoadKey)
        }
        .onReceive(NotificationCenter.default.publisher(for: .collectionCoverDidBecomeAvailable)) { notification in
            guard isVisible, notification.object as? String == assetName, displayedImage == nil else { return }
            refreshID &+= 1
        }
        .onReceive(
            NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
                .merge(with: NotificationCenter.default.publisher(for: .collectionCoverConnectionRecovered))
        ) { _ in
            guard isVisible, displayedImage == nil else { return }
            refreshID &+= 1
        }
    }

    private var thumbnailLoadKey: String {
        "\(assetName)-\(size)-\(displayScale)"
    }

    private var displayedImage: UIImage? {
        if let loadedImage, loadedImage.loadKey == thumbnailLoadKey {
            return loadedImage.image
        }
        return MobileCollectionCoverImageCache.shared.cachedImage(
            assetName: assetName,
            targetSize: targetSize,
            displayScale: resolvedDisplayScale(displayScale)
        )
    }

    private var targetSize: CGSize {
        CGSize(width: size, height: size)
    }

    @MainActor
    private func loadImage(for loadKey: String) async {
        let scale = resolvedDisplayScale(displayScale)
        if let cachedImage = MobileCollectionCoverImageCache.shared.cachedImage(
            assetName: assetName,
            targetSize: targetSize,
            displayScale: scale
        ) {
            loadedImage = LoadedImage(loadKey: loadKey, image: cachedImage)
            return
        }

        loadedImage = nil
        let image = await MobileCollectionCoverImageCache.shared.image(
            assetName: assetName,
            targetSize: targetSize,
            displayScale: scale
        )
        guard !Task.isCancelled, let image else { return }
        loadedImage = LoadedImage(loadKey: loadKey, image: image)
    }

    private struct LoadedImage {
        let loadKey: String
        let image: UIImage
    }
}
