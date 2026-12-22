import Foundation
import Network

#if os(iOS)
import UIKit
#endif

public nonisolated extension Notification.Name {
    static let collectionCoverConnectionRecovered = Notification.Name("CollectionCoverConnectionRecovered")
}

@MainActor
public final class CollectionCoverRecovery {
    public static let shared = CollectionCoverRecovery()

    private let cache: PersistentCollectionCoverCache
    private var monitor: NWPathMonitor?
    private var wasAvailable: Bool?
#if os(iOS)
    private var activationObserver: NotificationCenter.ObservationToken?
#endif

    @_spi(Testing) public init(cache: PersistentCollectionCoverCache = .shared) {
        self.cache = cache
    }

    public func start() {
        guard monitor == nil else { return }
#if os(iOS)
        activationObserver = NotificationCenter.default.addObserver(
            of: UIApplication.shared,
            for: .didBecomeActive
        ) { [cache] _ in
            cache.requestRecovery()
        }
#endif
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let isAvailable = path.status == .satisfied
            DispatchQueue.main.async { [weak self] in
                self?.update(isAvailable: isAvailable)
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.lil.player.cover-recovery", qos: .utility))
    }

    @_spi(Testing) public func update(isAvailable: Bool) {
        let recovered = wasAvailable == false && isAvailable
        wasAvailable = isAvailable
        guard recovered else { return }
        cache.requestRecovery()
        NotificationCenter.default.post(name: .collectionCoverConnectionRecovered, object: self)
    }

    isolated deinit {
        monitor?.cancel()
    }
}
