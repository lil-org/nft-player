import Foundation
import PlayerMedia

public nonisolated enum PlayerMediaPrefetchDirection: Hashable, Sendable {
    case forward, backward

    public var adjacentOffset: Int {
        switch self {
        case .forward:
            return 1
        case .backward:
            return -1
        }
    }
}

public nonisolated enum PlayerDownloadableMediaWindowLayout {
#if os(iOS)
    static let windowRadius = 60
    static let decodedPreferredRadius = 12
    static let decodedOppositeRadius = 4
#else
    static let windowRadius = 10
    static let decodedPreferredRadius = 3
    static let decodedOppositeRadius = 1
#endif
    static let decodedWindowCapacity = decodedPreferredRadius + decodedOppositeRadius + 1

    public static func orderedOffsets(
        direction: PlayerMediaPrefetchDirection,
        preferredRadius: Int,
        oppositeRadius: Int
    ) -> [Int] {
        func offsets(radius: Int, step: Int) -> [Int] {
            guard radius > 0 else { return [] }
            return (1...radius).map { $0 * step }
        }
        return [0]
            + offsets(radius: preferredRadius, step: direction.adjacentOffset)
            + offsets(radius: oppositeRadius, step: -direction.adjacentOffset)
    }

    public static func indices(currentIndex: Int, tokenCount: Int, offsets: [Int]) -> [Int] {
        guard tokenCount > 0 else { return [] }

        return offsets.compactMap { offset in
            let (index, overflow) = currentIndex.addingReportingOverflow(offset)
            guard !overflow,
                  index >= 0,
                  index < tokenCount else {
                return nil
            }
            return index
        }
    }
}

public nonisolated struct PlayerDownloadableMediaWindow: Hashable, Sendable {
    let playback: PlayerMediaWindowBuilder.Playback?
    public let currentDescriptor: PlayerMediaDescriptor
    @_spi(Testing) public let descriptors: [PlayerMediaDescriptor]
    @_spi(Testing) public let retainedOnly: [PlayerMediaDescriptor]
    @_spi(Testing) public let decodedDescriptors: [PlayerMediaDescriptor]
    public let adjacentDescriptor: PlayerMediaDescriptor?
    public let decodeVariant: DownloadableMediaImageDecodeVariant

    public init?(
        browsing requests: [PlayerMediaDescriptor],
        decodeCount: Int,
        retaining cached: [PlayerMediaDescriptor],
        decodeVariant: DownloadableMediaImageDecodeVariant
    ) {
        guard let first = requests.first ?? cached.first else { return nil }
        playback = nil
        currentDescriptor = first
        descriptors = requests
        retainedOnly = cached
        decodedDescriptors = Array(requests.prefix(decodeCount))
        adjacentDescriptor = nil
        self.decodeVariant = decodeVariant.normalized
    }

    @_spi(Testing) public init(
        playback: PlayerMediaWindowBuilder.Playback? = nil,
        currentDescriptor: PlayerMediaDescriptor,
        descriptors: [PlayerMediaDescriptor],
        decodedDescriptors: [PlayerMediaDescriptor],
        adjacentDescriptor: PlayerMediaDescriptor?,
        retainedOnly: [PlayerMediaDescriptor] = [],
        includesCurrentInDecodedDescriptors: Bool = true,
        decodeVariant: DownloadableMediaImageDecodeVariant = .full
    ) {
        self.descriptors = Self.uniqueDescriptors(
            currentDescriptor: currentDescriptor,
            descriptors: descriptors
        )
        self.playback = playback
        self.currentDescriptor = currentDescriptor
        self.retainedOnly = retainedOnly
        self.decodedDescriptors = Array(
            Self.uniqueDescriptors(
                currentDescriptor: includesCurrentInDecodedDescriptors
                    ? currentDescriptor
                    : nil,
                descriptors: decodedDescriptors
            )
            .filter(\.isStaticImage)
            .prefix(PlayerDownloadableMediaWindowLayout.decodedWindowCapacity)
        )
        self.adjacentDescriptor = adjacentDescriptor
        self.decodeVariant = decodeVariant.normalized
    }

    private static func uniqueDescriptors(
        currentDescriptor: PlayerMediaDescriptor?,
        descriptors: [PlayerMediaDescriptor]
    ) -> [PlayerMediaDescriptor] {
        var orderedDescriptors = [PlayerMediaDescriptor]()
        var usedDescriptors = Set<PlayerMediaDescriptor>()

        func appendDescriptor(_ descriptor: PlayerMediaDescriptor) {
            guard usedDescriptors.insert(descriptor).inserted else { return }
            orderedDescriptors.append(descriptor)
        }

        if let currentDescriptor {
            appendDescriptor(currentDescriptor)
        }
        descriptors.forEach(appendDescriptor)
        return orderedDescriptors
    }
}
