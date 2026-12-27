import Foundation
import Network

@MainActor
@_spi(Testing) public final class PlayerMediaNetwork {
    static let shared = PlayerMediaNetwork(monitor: NWPathMonitor())

    private let monitor: NWPathMonitor?
    private var status: NWPath.Status = .unsatisfied
    private var restricted = false
    private var bytesPerSecond: Double?
    private var lastSample: TimeInterval = 0
    private(set) var connectionID: UUID?
    var onPathChange: ((PlayerMediaWindowBuilder.Capacity, _ previousConnectionID: UUID?) -> Void)?

    public init(monitor: NWPathMonitor? = nil) {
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

    public func updatePath(status: NWPath.Status, restricted: Bool) {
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
