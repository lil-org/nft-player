import PlayerCatalog
import PlayerMediaCache
import PlayerPlayback
import UIKit

struct MobilePlayerCollectionBrowserLayoutAspectState: Equatable {
    enum Placeholders: Equatable {
        case catalog(AspectRatioProfile, usesNativeMetalCardCornerMask: Bool)
        case sampled(PlayerMediaPlaceholderSpec)
    }

    let aspectProfile: MobilePlayerBrowserAspectProfile
    let placeholders: Placeholders

    func placeholderSpec(at tokenIndex: Int) -> PlayerMediaPlaceholderSpec {
        switch placeholders {
        case let .sampled(spec):
            return spec
        case let .catalog(profile, usesMask):
            let ratio: AspectRatio
            switch profile {
            case let .uniform(uniformRatio):
                ratio = uniformRatio
            case let .variable(ratios):
                ratio = ratios[tokenIndex]
            }
            return PlayerMediaPlaceholderSpec(aspectRatio: ratio, usesNativeMetalCardCornerMask: usesMask)
        }
    }
}

enum MobilePlayerCollectionBrowserGridImageDecodeVariant {
    static func resolve(
        for layout: MobilePlayerBrowserLayout,
        displayScale: CGFloat
    ) -> DownloadableMediaImageDecodeVariant {
        guard layout.columnCount > 2 else { return .full }
        let minimumPixelWidth = layout.columnCount == 5
            ? CollectionBrowseThumbnailWidth.width260.rawValue
            : CollectionBrowseThumbnailWidth.width140.rawValue
        let scale = displayScale.isFinite && displayScale > 0
            ? displayScale
            : 3
        let pixelWidth = max(
            Int((layout.itemWidth * scale).rounded(.up)),
            minimumPixelWidth
        )
        return .downsampled(
            maxPixelWidth: ((pixelWidth + 31) / 32) * 32
        )
    }
}

extension CollectionBrowserViewport {
    private struct LayoutAspectSample {
        let index: Int
        let size: CGSize
        let usesNativeMetalCardCornerMask: Bool
    }

    func updateLayoutAspectProfile(
        snapshot: PlayerCollectionBrowseSnapshot?,
        focusedTokenIndex: Int?,
        columnCount: Int
    ) {
        let defaultSize = CGSize(width: 1, height: 1)
        guard let snapshot,
              snapshot.itemCount > 0 else {
            aspectState = MobilePlayerCollectionBrowserLayoutAspectState(
                aspectProfile: MobilePlayerBrowserAspectProfile(
                    itemCount: 0,
                    uniformImageSize: defaultSize,
                    columnCount: columnCount
                ),
                placeholders: .sampled(PlayerMediaPlaceholderSpec(aspectRatio: nil))
            )
            return
        }

        let aspectRatioProfile = MobileCollectionBrowseMediaResolver
            .collectionBrowseAspectRatioProfile(snapshot: snapshot)
        aspectState = makeLayoutAspectState(
            snapshot: snapshot,
            columnCount: columnCount,
            focusedTokenIndex: focusedTokenIndex,
            aspectRatioProfile: aspectRatioProfile
        )
    }

    func makeLayoutAspectState(
        snapshot: PlayerCollectionBrowseSnapshot,
        columnCount: Int,
        focusedTokenIndex: Int?,
        aspectRatioProfile: AspectRatioProfile?
    ) -> MobilePlayerCollectionBrowserLayoutAspectState {
        if let aspectRatioProfile {
            return MobilePlayerCollectionBrowserLayoutAspectState(
                aspectProfile: makeLayoutAspectProfile(
                    snapshot: snapshot,
                    columnCount: columnCount,
                    aspectRatioProfile: aspectRatioProfile
                ),
                placeholders: .catalog(
                    aspectRatioProfile,
                    usesNativeMetalCardCornerMask: NativeMetalCardRenderKind(collectionId: snapshot.collectionId) != nil
                )
            )
        }
        let sampleState = makeLayoutAspectSamples(
            snapshot: snapshot,
            focusedTokenIndex: focusedTokenIndex
        )
        let layoutFallbackSize = sampleState.samples
            .map(\.size)
            .max {
                $0.height / $0.width < $1.height / $1.width
            }
            ?? CGSize(width: 1, height: 1)
        return MobilePlayerCollectionBrowserLayoutAspectState(
            aspectProfile: MobilePlayerBrowserAspectProfile(
                itemCount: snapshot.itemCount,
                uniformImageSize: layoutFallbackSize,
                columnCount: columnCount
            ),
            placeholders: .sampled(makeLayoutFallbackSpec(
                focus: sampleState.focus,
                samples: sampleState.samples
            ))
        )
    }

    private func makeLayoutAspectSamples(
        snapshot: PlayerCollectionBrowseSnapshot,
        focusedTokenIndex: Int?
    ) -> (focus: Int, samples: [LayoutAspectSample]) {
        guard snapshot.itemCount > 0 else { return (0, []) }
        let sampleCount = min(
            snapshot.itemCount,
            MobilePlayerBrowserLayout.maximumAspectSampleCount
        )
        let focus = min(max(focusedTokenIndex ?? snapshot.initialTokenIndex, 0), snapshot.itemCount - 1)
        let firstIndex = min(
            max(focus - sampleCount / 2, 0),
            snapshot.itemCount - sampleCount
        )
        let sampleRange = firstIndex..<(firstIndex + sampleCount)
        let samples = sampleRange.compactMap { tokenIndex -> LayoutAspectSample? in
            guard let descriptor = imageSourcesCache.cachedImageSources(
                snapshot: snapshot,
                tokenIndex: tokenIndex
            )?.thumbnailDescriptor else {
                return nil
            }
            let size = PlayerCollectionBrowserSupport.fallbackImageSize(for: descriptor)
            guard size.width.isFinite,
                  size.height.isFinite,
                  size.width > 0,
                  size.height > 0 else {
                return nil
            }
            return LayoutAspectSample(
                index: tokenIndex,
                size: size,
                usesNativeMetalCardCornerMask:
                    descriptor.usesNativeMetalCardPresentation
            )
        }
        return (focus, samples)
    }

    private func makeLayoutFallbackSpec(
        focus: Int,
        samples: [LayoutAspectSample]
    ) -> PlayerMediaPlaceholderSpec {
        let nearestSample = samples.min { lhs, rhs in
            let lhsDistance = abs(lhs.index - focus)
            let rhsDistance = abs(rhs.index - focus)
            return lhsDistance == rhsDistance
                ? lhs.index < rhs.index
                : lhsDistance < rhsDistance
        }
        return PlayerMediaPlaceholderSpec(
            aspectSize: nearestSample?.size ?? CGSize(width: 1, height: 1),
            usesNativeMetalCardCornerMask:
                nearestSample?.usesNativeMetalCardCornerMask ?? false
        )
    }

    private func makeLayoutAspectProfile(
        snapshot: PlayerCollectionBrowseSnapshot,
        columnCount: Int,
        aspectRatioProfile: AspectRatioProfile
    ) -> MobilePlayerBrowserAspectProfile {
        switch aspectRatioProfile {
        case let .uniform(aspectRatio):
            return MobilePlayerBrowserAspectProfile(
                itemCount: snapshot.itemCount,
                uniformImageSize: aspectRatio.size,
                columnCount: columnCount
            )
        case let .variable(aspectRatios):
            return MobilePlayerBrowserAspectProfile(
                heightToWidthRatios: aspectRatios.map {
                    CGFloat($0.height) / CGFloat($0.width)
                },
                columnCount: columnCount
            )
        }
    }
}
