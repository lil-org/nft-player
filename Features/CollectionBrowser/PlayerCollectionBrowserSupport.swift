// ∅ 2026 lil org

import CoreGraphics
import PlayerMediaCache
import Foundation
import PlayerPlayback

nonisolated enum PlayerAspectFitLayout {
    static func size(for contentSize: CGSize, fitting maximumSize: CGSize) -> CGSize {
        guard contentSize.width > 0,
              contentSize.height > 0,
              maximumSize.width > 0,
              maximumSize.height > 0 else {
            return .zero
        }

        let scale = min(
            maximumSize.width / contentSize.width,
            maximumSize.height / contentSize.height
        )
        return CGSize(
            width: contentSize.width * scale,
            height: contentSize.height * scale
        )
    }

    static func centeredRect(for contentSize: CGSize, in bounds: CGRect) -> CGRect {
        let fittedSize = size(for: contentSize, fitting: bounds.size)
        guard fittedSize.width > 0, fittedSize.height > 0 else { return bounds }

        return CGRect(
            x: bounds.midX - fittedSize.width / 2,
            y: bounds.midY - fittedSize.height / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
    }
}

nonisolated enum PlayerDisplayMode: Hashable, Sendable {
    case collectionBrowser
    case onePerPage

    static func initialMode(
        hasWidgetTokenInsertion: Bool,
        collectionBrowserAvailable: Bool
    ) -> PlayerDisplayMode {
        guard !hasWidgetTokenInsertion, collectionBrowserAvailable else {
            return .onePerPage
        }
        return .collectionBrowser
    }
}

nonisolated enum PlayerCollectionBrowserSupport {
    static let cardNftCollectionId = "HpGDYGz6aRUs5qbvp1dmWGKTicQctX4PixfcouAQDCHF"
    static let drifella2CollectionId = "7cHTjqr2S8uUCrG3TVFvFix3vcLjhPiwrtRsAeJtESRj"
    static let driladyCollectionId = "96THxzqE5yukFxzsqJaR2SrsLL2wJtuapi6827gkUD6T"
    static let johnCollectionId = "r1pCPYkbbpZWv7RCvuCMtpA3NSQY3fzVFo6HL43A4ot"
    static let miladyAura2AfterDeathCollectionId = "0x30f9efa712dde239a13a5fef1a8c7a6ac530a26d"
    static let miladyAuraPetzCollectionId = "0xc62e3fd5b02618f90dd07d1e478963038fa9089c"
    static let superMetalMonsCollectionId = "0x17abd4cc1382397ec2b675f98621c3ba809897desmm"

    private static let explicitlySupportedCollectionIds: Set<String> = {
        var collectionIds: Set<String> = [
            cardNftCollectionId,
            drifella2CollectionId,
            driladyCollectionId,
            johnCollectionId,
            miladyAura2AfterDeathCollectionId,
            miladyAuraPetzCollectionId,
            superMetalMonsCollectionId,
        ]
        for renderKind in NativeMetalCardRenderKind.allCases {
            collectionIds.insert(renderKind.collectionId)
        }
        return collectionIds
    }()

    static func isAvailable(for descriptor: CollectionCatalogDownloadableMediaDescriptor?) -> Bool {
        guard let descriptor,
              descriptor.isStaticImage else {
            return false
        }
        return isAvailable(forCollectionId: descriptor.collectionId)
            || descriptor.isCollectionBrowserImage
    }

    static func isAvailable(forCollectionId collectionId: String) -> Bool {
        guard SuggestedItemsService.item(id: collectionId)?.hasThumbnails != false else { return false }
        return TokenGenerator.isWebGenerativeCollection(id: collectionId)
            || explicitlySupportedCollectionIds.contains(collectionId)
            || CollectionCatalog.standardThumbsPathsAvailable(
                specificCollectionId: collectionId
            )
    }

    static func fallbackImageSize(
        for descriptor: CollectionCatalogDownloadableMediaDescriptor
    ) -> CGSize {
        if let aspectRatio = descriptor.aspectRatio {
            return aspectRatio.size
        }

        if let renderKind = descriptor.nativeMetalCardRenderKind {
            return renderKind.staticImageSize
        }

        switch descriptor.collectionId {
        case cardNftCollectionId:
            return CGSize(width: 776, height: 1098)
        case drifella2CollectionId:
            return CGSize(width: 1200, height: 1295)
        case driladyCollectionId:
            return CGSize(width: 932, height: 1006)
        default:
            return CGSize(width: 1, height: 1)
        }
    }
}

nonisolated enum PlayerCollectionBrowseMediaWindowLayout {
    enum Candidate {
        case request(CollectionCatalogDownloadableMediaDescriptor)
        case retain(CollectionCatalogDownloadableMediaDescriptor)
    }

    private static let fileDescriptorCapacity = 60
    private static let decodedDescriptorCapacity = 30

    static func makeWindow(
        centeredAt tokenIndex: Int,
        itemCount: Int,
        direction: DownloadableMediaCache.PrefetchDirection,
        prefetchStride: Int,
        columnCount: Int,
        compactCoverage: PlayerCollectionBrowseMediaWindowPolicy.CompactCoverage? = nil,
        visibleTokenRange: ClosedRange<Int>? = nil,
        includesDecodedDescriptors: Bool = true,
        decodeVariant: DownloadableMediaImageDecodeVariant = .full,
        candidateForTokenIndex: (Int) -> Candidate?
    ) -> PlayerDownloadableMediaWindow? {
        guard itemCount > 0, (0..<itemCount).contains(tokenIndex) else { return nil }

        typealias Policy = PlayerCollectionBrowseMediaWindowPolicy
        let compact = validatedCompactCoverage(compactCoverage, centeredAt: tokenIndex, itemCount: itemCount)
        let forward = direction == .forward
        var visited = Set<Int>()
        var requests = [CollectionCatalogDownloadableMediaDescriptor]()
        var retained = [CollectionCatalogDownloadableMediaDescriptor]()

        func append(_ indices: [Int], upTo capacity: Int) {
            for index in indices {
                guard requests.count < capacity else { break }
                guard visited.insert(index).inserted else { continue }
                switch candidateForTokenIndex(index) {
                case let .request(descriptor):
                    if PlayerCollectionBrowserSupport.isAvailable(for: descriptor) {
                        requests.append(descriptor)
                    }
                case let .retain(descriptor):
                    retained.append(descriptor)
                case nil:
                    continue
                }
            }
        }

        func nearestFirst(_ range: ClosedRange<Int>) -> [Int] {
            Policy.nearestFirstTokenIndices(
                centeredAt: min(max(tokenIndex, range.lowerBound), range.upperBound),
                in: range,
                prefersIncreasingIndices: forward
            )
        }

        func directional(_ radii: Policy.Radii) -> [Int] {
            let offsets = PlayerDownloadableMediaWindowLayout.orderedOffsets(
                direction: direction, preferredRadius: radii.preferred, oppositeRadius: radii.opposite
            )
            return PlayerDownloadableMediaWindowLayout.indices(
                currentIndex: tokenIndex, tokenCount: itemCount, offsets: offsets
            )
        }

        let bounds = 0...(itemCount - 1)
        if let visible = visibleTokenRange ?? compact?.decodedRange, visible.overlaps(bounds) {
            append(nearestFirst(visible.clamped(to: bounds)), upTo: itemCount)
        }

        let lookahead = Policy.rowAlignedRefreshDistance(prefetchStride: prefetchStride, columnCount: columnCount)
        let fileLimit = max(fileDescriptorCapacity, requests.count + min(lookahead, itemCount - requests.count))
        if includesDecodedDescriptors, requests.count < decodedDescriptorCapacity {
            let indices = compact.map { nearestFirst($0.decodedRange) }
                ?? directional(Policy.decodedRadii(prefetchStride: prefetchStride))
            append(indices, upTo: decodedDescriptorCapacity)
        }
        let decodeCount = includesDecodedDescriptors ? requests.count : 0

        let fileRadii: Policy.Radii
        if let range = compact?.fileRange {
            let before = tokenIndex - range.lowerBound
            let after = range.upperBound - tokenIndex
            fileRadii = .init(preferred: forward ? after : before, opposite: forward ? before : after)
        } else {
            fileRadii = Policy.fileRadii(prefetchStride: prefetchStride)
        }
        append(directional(fileRadii), upTo: fileLimit)

        return PlayerDownloadableMediaWindow(
            browsing: requests, decodeCount: decodeCount, retaining: retained, decodeVariant: decodeVariant
        )
    }

    private static func validatedCompactCoverage(
        _ coverage: PlayerCollectionBrowseMediaWindowPolicy.CompactCoverage?,
        centeredAt tokenIndex: Int,
        itemCount: Int
    ) -> PlayerCollectionBrowseMediaWindowPolicy.CompactCoverage? {
        guard let coverage,
              coverage.fileRange.lowerBound >= 0,
              coverage.fileRange.upperBound < itemCount,
              coverage.fileRange.contains(tokenIndex),
              coverage.decodedRange.lowerBound >= coverage.fileRange.lowerBound,
              coverage.decodedRange.upperBound <= coverage.fileRange.upperBound,
              coverage.decodedRange.contains(tokenIndex) else {
            return nil
        }
        return coverage
    }
}
