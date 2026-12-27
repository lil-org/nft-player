import Foundation
import Network

@MainActor
final class PlayerMediaNetwork {
    static let shared = PlayerMediaNetwork(monitor: NWPathMonitor())

    private let monitor: NWPathMonitor?
    private var status: NWPath.Status = .unsatisfied
    private var restricted = false
    private var bytesPerSecond: Double?
    private var lastSample: TimeInterval = 0
    private(set) var connectionID: UUID?
    var onPathChange: ((PlayerMediaWindowBuilder.Capacity, _ previousConnectionID: UUID?) -> Void)?

    init(monitor: NWPathMonitor? = nil) {
        self.monitor = monitor
        guard let monitor else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            let restricted = path.isConstrained || path.isExpensive
            DispatchQueue.main.async { [weak self] in
                self?.updatePath(status: status, restricted: restricted)
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.lil.player.media-network", qos: .utility))
    }

    isolated deinit {
        monitor?.cancel()
    }

    func updatePath(status: NWPath.Status, restricted: Bool) {
        guard self.status != status || self.restricted != restricted else { return }
        let previousConnectionID = connectionID
        self.status = status
        self.restricted = restricted
        if status == .satisfied, connectionID == nil { connectionID = UUID() }
        if status != .satisfied { connectionID = nil }
        bytesPerSecond = nil
        onPathChange?(capacity, previousConnectionID)
    }

    func recordTransfer(bytes: Int64, seconds: TimeInterval) {
        guard bytes >= 64 * 1024, seconds > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let rate = Double(bytes) / seconds
        if let previous = bytesPerSecond, now - lastSample < 30 {
            bytesPerSecond = previous * 0.75 + rate * 0.25
        } else {
            bytesPerSecond = rate
        }
        lastSample = now
    }

    var capacity: PlayerMediaWindowBuilder.Capacity {
        .estimate(
            status: status,
            restricted: restricted,
            bytesPerSecond: bytesPerSecond,
            sampleAge: ProcessInfo.processInfo.systemUptime - lastSample
        )
    }
}

@MainActor
final class PlayerMediaWindowBuilder {
    typealias Descriptor = CollectionCatalogDownloadableMediaDescriptor

    nonisolated struct Playback: Hashable, Sendable {
        let context: PlayerTokenContext
        let direction: PlayerMediaPrefetchDirection
        let page: PlayerPagePosition
        let insertion: PlayerWidgetTokenInsertion?
        let capacity: Capacity
    }

    nonisolated enum Capacity: Hashable, Sendable {
        case limited, standard, high

        static func estimate(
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

    private var collectionId: String?
    private var descriptors = [Int: Descriptor]()
    private var lastPosition: Int?
    private var lastMoveTime: TimeInterval?
    private var lastDirection: PlayerMediaPrefetchDirection?
    private var rapidMove = false
    private let resolve: (String, Int) -> Descriptor?

    init(
        resolve: @escaping (String, Int) -> Descriptor? =
            CollectionCatalog.downloadableMediaDescriptor(specificCollectionId:tokenIndex:)
    ) {
        self.resolve = resolve
    }

    func resized(_ window: PlayerDownloadableMediaWindow, for capacity: Capacity) -> PlayerDownloadableMediaWindow {
        guard let playback = window.playback, playback.capacity != capacity else { return window }
        return PlayerMediaWindowBuilder(resolve: resolve).makeWindow(
            context: playback.context, direction: playback.direction,
            page: playback.page, insertion: playback.insertion, capacity: capacity
        ) ?? window
    }

    func makeWindow(
        context: PlayerTokenContext,
        direction: PlayerMediaPrefetchDirection,
        page: PlayerPagePosition = .initial,
        insertion: PlayerWidgetTokenInsertion? = nil,
        capacity: Capacity = PlayerMediaNetwork.shared.capacity,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> PlayerDownloadableMediaWindow? {
        if collectionId != context.collectionId {
            descriptors.removeAll(keepingCapacity: true)
            collectionId = context.collectionId
            lastPosition = nil
            lastMoveTime = nil
            lastDirection = nil
        }
        let position = insertion == nil ? context.tokenIndex : page.position
        if lastPosition != position {
            let expected = lastPosition?.addingReportingOverflow(direction.adjacentOffset)
            rapidMove = expected?.overflow == false && expected?.partialValue == position
                && lastDirection == direction && now - (lastMoveTime ?? -.infinity) < 0.4
            lastMoveTime = now
            lastPosition = position
            lastDirection = direction
        }
        let isRapid = rapidMove && lastDirection == direction && now - (lastMoveTime ?? -.infinity) < 0.4
        let budget = capacity.budget(rapid: isRapid)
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
            let (logical, overflow) = position.addingReportingOverflow(offset)
            guard !overflow else { continue }
            let index: Int
            if let insertion {
                guard let token = insertion.tokenIndex(for: PlayerPagePosition(position: logical)) else { continue }
                index = token
            } else {
                index = logical
            }
            guard index >= 0, index < context.tokenCount,
                  let descriptor = next[index] ?? descriptors[index] ?? resolve(context.collectionId, index) else {
                if offset == 0 { return nil }
                continue
            }
            if offset == direction.adjacentOffset { adjacent = descriptor }
            next[index] = descriptor
            let distance = offset * direction.adjacentOffset
            if distance < -budget.opposite || distance > budget.preferred {
                retainedOnly.append(descriptor)
                continue
            }
            if offset != 0, case .video = descriptor.media {
                guard remainingVideos > 0 else {
#if os(tvOS) || os(visionOS)
                    retainedOnly.append(descriptor)
#endif
                    continue
                }
                if insertion != nil, ordered.contains(descriptor) { continue }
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
            playback: Playback(
                context: context, direction: direction, page: page, insertion: insertion, capacity: capacity
            ),
            currentDescriptor: current,
            descriptors: ordered,
            decodedDescriptors: decoded,
            adjacentDescriptor: adjacent,
            retainedOnly: retainedOnly
        )
    }
}
