import Foundation
import Network
import PlayerMedia

@MainActor
public final class PlayerMediaWindowBuilder {
    public typealias Resolver = @MainActor @Sendable (String, Int) -> PlayerMediaDescriptor?
    private typealias Descriptor = PlayerMediaDescriptor

    public nonisolated struct Insertion: Hashable, Sendable {
        private let insertedIndex: Int
        private let anchorIndex: Int

        public init(insertedIndex: Int, anchorIndex: Int) {
            self.insertedIndex = insertedIndex
            self.anchorIndex = anchorIndex
        }

        public func tokenIndex(for page: Int) -> Int? {
            guard page != 0 else { return insertedIndex }
            let offset = page < 0 ? page : page - 1
            let (index, overflow) = anchorIndex.addingReportingOverflow(offset)
            return overflow ? nil : index
        }

        public func page(for tokenIndex: Int) -> Int {
            tokenIndex - anchorIndex + (tokenIndex < anchorIndex ? 0 : 1)
        }
    }

    public nonisolated struct Position: Hashable, Sendable {
        let collectionId: String
        let tokenIndex: Int
        let tokenCount: Int
        let page: Int
        let insertion: Insertion?

        public init(
            collectionId: String, tokenIndex: Int, tokenCount: Int,
            page: Int = 0, insertion: Insertion? = nil
        ) {
            self.collectionId = collectionId
            self.tokenIndex = tokenIndex
            self.tokenCount = tokenCount
            self.page = insertion == nil ? tokenIndex : page
            self.insertion = insertion
        }

        func tokenIndex(offset: Int) -> Int? {
            let (target, overflow) = page.addingReportingOverflow(offset)
            guard !overflow else { return nil }
            if let insertion { return insertion.tokenIndex(for: target) }
            return target
        }
    }

    @_spi(Testing) public nonisolated struct Playback: Hashable, Sendable {
        let context: Position
        let direction: PlayerMediaPrefetchDirection
        let capacity: Capacity
        let resolve: Resolver

        @MainActor
        func resized(for capacity: Capacity) -> PlayerDownloadableMediaWindow? {
            guard self.capacity != capacity else { return nil }
            return PlayerMediaWindowBuilder(resolve: resolve).makeWindow(
                at: context, direction: direction, capacity: capacity
            )
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.context == rhs.context && lhs.direction == rhs.direction && lhs.capacity == rhs.capacity
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(context)
            hasher.combine(direction)
            hasher.combine(capacity)
        }
    }

    public nonisolated enum Capacity: Hashable, Sendable {
        case limited, standard, high

        @_spi(Testing) public static func estimate(
            status: NWPath.Status,
            restricted: Bool,
            bytesPerSecond: Double?,
            sampleAge: TimeInterval
        ) -> Self {
            guard status == .satisfied, !restricted else { return .limited }
            guard let bytesPerSecond, sampleAge < 30 else { return .standard }
            if bytesPerSecond < 512 * 1024 { return .limited }
            if bytesPerSecond >= 3 * 1024 * 1024 { return .high }
            return .standard
        }

        func budget(rapid: Bool) -> (preferred: Int, opposite: Int, videos: Int) {
            let radius = PlayerDownloadableMediaWindowLayout.windowRadius
            switch self {
            case .limited: return (rapid ? 4 : 2, 1, 1)
            case .standard: return (min(radius, rapid ? 32 : 16), min(radius, 4), rapid ? 2 : 1)
            case .high: return (rapid ? radius : min(radius, 32), min(radius, 8), rapid ? 3 : 2)
            }
        }
    }

    private let resolve: Resolver
    private var collectionId: String?
    private var descriptors = [Int: Descriptor]()
    private var lastMove: (page: Int, direction: PlayerMediaPrefetchDirection, time: TimeInterval, rapid: Bool)?

    public init(resolve: @escaping Resolver) {
        self.resolve = resolve
    }

    private func isContinuing(_ context: Position, direction: PlayerMediaPrefetchDirection, now: TimeInterval) -> Bool {
        guard let lastMove, collectionId == context.collectionId else { return false }
        return lastMove.direction == direction && now - lastMove.time < 0.4
    }

    public func previewNeighbor(
        at context: Position,
        direction: PlayerMediaPrefetchDirection,
        capacity: Capacity? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> PlayerMediaDescriptor? {
        let rapid = isContinuing(context, direction: direction, now: now) && lastMove?.rapid == true
        let radius = (capacity ?? PlayerMediaNetwork.shared.capacity).budget(rapid: rapid).preferred
        for distance in 1...radius {
            guard let index = context.tokenIndex(offset: distance * direction.adjacentOffset),
                  (0..<context.tokenCount).contains(index) else { break }
            if collectionId == context.collectionId, let cached = descriptors[index] { return cached }
            if let descriptor = resolve(context.collectionId, index) { return descriptor }
        }
        return nil
    }

    public func makeWindow(
        at context: Position,
        direction: PlayerMediaPrefetchDirection,
        capacity: Capacity? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> PlayerDownloadableMediaWindow? {
        if collectionId != context.collectionId {
            descriptors.removeAll(keepingCapacity: true)
            collectionId = context.collectionId
            lastMove = nil
        }
        let continuing = isContinuing(context, direction: direction, now: now)
        if lastMove?.page != context.page {
            let expected = lastMove?.page.addingReportingOverflow(direction.adjacentOffset)
            let rapid = continuing && expected?.overflow == false && expected?.partialValue == context.page
            lastMove = (context.page, direction, now, rapid)
        }
        let capacity = capacity ?? PlayerMediaNetwork.shared.capacity
        let budget = capacity.budget(rapid: continuing && lastMove?.rapid == true)
        var next = [Int: Descriptor]()
        var ordered = [Descriptor]()
        var decoded = [Descriptor]()
        var adjacent: Descriptor?
        var retainedOnly = [Descriptor]()
#if os(tvOS) || os(visionOS)
        let retentionRadius = PlayerDownloadableMediaWindowLayout.windowRadius
#else
        let retentionRadius = 0
#endif
        var remainingVideos = budget.videos
        let offsets = PlayerDownloadableMediaWindowLayout.orderedOffsets(
            direction: direction,
            preferredRadius: max(retentionRadius, budget.preferred),
            oppositeRadius: max(retentionRadius, budget.opposite)
        )
        for offset in offsets {
            guard let index = context.tokenIndex(offset: offset),
                  index >= 0, index < context.tokenCount,
                  let descriptor = next[index] ?? descriptors[index] ?? resolve(context.collectionId, index) else {
                if offset == 0 { return nil }
                continue
            }
            next[index] = descriptor
            let distance = offset * direction.adjacentOffset
            if distance < -budget.opposite || distance > budget.preferred {
                retainedOnly.append(descriptor)
                continue
            }
            if distance > 0, adjacent == nil { adjacent = descriptor }
            if offset != 0, case .video = descriptor.media {
                guard remainingVideos > 0 else {
#if os(tvOS) || os(visionOS)
                    retainedOnly.append(descriptor)
#endif
                    continue
                }
                if context.insertion != nil, ordered.contains(descriptor) { continue }
                remainingVideos -= 1
            }
            ordered.append(descriptor)
            if distance >= -PlayerDownloadableMediaWindowLayout.decodedOppositeRadius,
               distance <= PlayerDownloadableMediaWindowLayout.decodedPreferredRadius,
               descriptor.isStaticImage {
                decoded.append(descriptor)
            }
        }
        guard let current = ordered.first, current.tokenIndex == context.tokenIndex else { return nil }
        descriptors = next
        return PlayerDownloadableMediaWindow(
            playback: Playback(context: context, direction: direction, capacity: capacity, resolve: resolve),
            currentDescriptor: current,
            descriptors: ordered,
            decodedDescriptors: decoded,
            adjacentDescriptor: adjacent,
            retainedOnly: retainedOnly
        )
    }
}
