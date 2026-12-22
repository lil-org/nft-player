import SwiftUI
import PlayerMedia

#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
var collectionCoverActivationNotification: Notification.Name {
#if os(macOS)
    NSApplication.didBecomeActiveNotification
#else
    UIApplication.didBecomeActiveNotification
#endif
}

@MainActor
struct CollectionCoverImage: View {
    let assetName: String
    var hasCover = true
    var placeholder = Color.black

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    if hasCover, let request = CollectionCoverRequest(
                        assetName: assetName, targetSize: geometry.size, displayScale: displayScale
                    ) {
                        Cover(request: request, placeholder: placeholder)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    } else {
                        placeholder
                    }
                }
            }
            .clipped()
    }

    private struct Cover: View {
        let request: CollectionCoverRequest
        let placeholder: Color

        @State private var loaded: (request: CollectionCoverRequest, image: CGImage)?
        @State private var loadingID: UUID?
        @State private var isVisible = false
        @State private var refreshID = 0

        private var image: CGImage? {
            if let loaded, loaded.request == request { return loaded.image }
            if let cached = CollectionCoverImageCache.shared.cachedImage(for: request) { return cached }
            return loaded?.request.assetName == request.assetName ? loaded?.image : nil
        }

        var body: some View {
            ZStack {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    placeholder
                }
            }
            .task(id: RequestID(request: request, refreshID: refreshID)) {
                guard loaded?.request != request else { return }
                if loaded?.request.assetName != request.assetName { loaded = nil }
                let id = UUID()
                loadingID = id
                defer {
                    if loadingID == id { loadingID = nil }
                }
                guard let image = await CollectionCoverImageCache.shared.image(for: request, replacing: loaded?.request),
                      !Task.isCancelled, loadingID == id else { return }
                loaded = (request, image)
            }
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .onReceive(
                NotificationCenter.default.publisher(for: collectionCoverActivationNotification)
                    .merge(with: NotificationCenter.default.publisher(for: .collectionCoverConnectionRecovered))
                    .receive(on: RunLoop.main)
            ) { _ in
                guard isVisible, loaded?.request != request else { return }
                refreshID &+= 1
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .collectionCoverDidBecomeAvailable)
                    .receive(on: RunLoop.main)
            ) { notification in
                guard isVisible, notification.object as? String == request.assetName,
                      loadingID == nil, loaded?.request != request else { return }
                refreshID &+= 1
            }
        }
    }

    private struct RequestID: Hashable {
        let request: CollectionCoverRequest
        let refreshID: Int
    }
}
