import Foundation
import PlayerMedia

@MainActor
@_spi(Testing) public final class DownloadableMediaWindowPlanner {
    public typealias Descriptor = PlayerMediaDescriptor
    public typealias Ownership = DownloadableMediaCache.WindowOwnership

    public struct DecodeRequest: Hashable {
        public let descriptor: Descriptor
        public let variant: DownloadableMediaImageDecodeVariant
    }

    public struct WorkPlan {
        let foregroundDescriptor: Descriptor
        public let foregroundDecodeVariant: DownloadableMediaImageDecodeVariant?
        public let decodedRequests: [DecodeRequest]
        public let downloadDescriptors: [Descriptor]
        let locationsByKey: [DownloadableMediaKey: DownloadableMediaDiskLocation]
    }

    public struct ActiveWindow {
        let collectionId: String
        public internal(set) var fileNames = Set<String>()
        public internal(set) var protectedPaths = Set<String>()
        public internal(set) var allowedKeys = Set<DownloadableMediaKey>()
        var decodedKeys = Set<DownloadableMediaKey>()
    }

    private struct Registration {
        let ownerId: UUID
        let ownership: Ownership
        var window: PlayerDownloadableMediaWindow
        var suspended = false
    }

    private struct File {
        let location: DownloadableMediaDiskLocation
        let names: [String]
        let paths: [String]

        init(_ descriptor: Descriptor, layout: DownloadableMediaCacheLayout) {
            let location = layout.location(for: descriptor)
            self.location = location
            names = [location.key.fileName, location.key.metadataFileName]
#if os(iOS) || os(macOS)
            paths = [location.mediaURL, location.metadataURL].map(layout.diskPath(for:))
#else
            paths = []
#endif
        }
    }

    private let layout: DownloadableMediaCacheLayout
    private var registrations = [Registration]()
    private var files = [Descriptor: File]()
    public private(set) var activeWindow: ActiveWindow?
    public private(set) var work: WorkPlan?

    public init(layout: DownloadableMediaCacheLayout) {
        self.layout = layout
    }

    public var foreground: PlayerDownloadableMediaWindow? {
        registrations.first { !$0.suspended && !$0.window.descriptors.isEmpty }?.window
    }

    var hasActivePlayback: Bool {
        registrations.contains { !$0.suspended && $0.window.playback != nil }
    }

    func playbackDescriptor(forKey key: DownloadableMediaKey) -> Descriptor? {
        for registration in registrations where !registration.suspended && registration.window.playback != nil {
            if let item = registration.window.descriptors.first(where: { self.key(for: $0) == key }) {
                return item
            }
        }
        return nil
    }

    func location(for descriptor: Descriptor) -> DownloadableMediaDiskLocation {
        files[descriptor]?.location ?? layout.location(for: descriptor)
    }

    public func key(for descriptor: Descriptor) -> DownloadableMediaKey {
        files[descriptor]?.location.key ?? layout.cacheKey(for: descriptor)
    }

    public func paths(for descriptor: Descriptor) -> [String] {
        files[descriptor]?.paths ?? layout.diskPaths(for: descriptor)
    }

    public func fileNames(for descriptor: Descriptor) -> [String] {
        files[descriptor]?.names ?? layout.fileNames(for: descriptor)
    }

    public func install(_ window: PlayerDownloadableMediaWindow, ownerId: UUID, ownership: Ownership) {
        switch ownership {
        case .exclusive:
            registrations.removeAll(keepingCapacity: true)
        case .cooperative:
            registrations.removeAll {
                $0.ownership == .exclusive || $0.ownership == ownership || $0.ownerId == ownerId
                    || $0.window.currentDescriptor.collectionId != window.currentDescriptor.collectionId
            }
        }
        registrations.insert(Registration(ownerId: ownerId, ownership: ownership, window: window), at: 0)
        rebuild()
    }

    public func remove(ownerId: UUID) -> Bool {
        guard let index = registrations.firstIndex(where: { $0.ownerId == ownerId }) else { return false }
        registrations.remove(at: index)
        rebuild()
        return true
    }

    public func resizePlayback(for capacity: PlayerMediaWindowBuilder.Capacity) -> Bool {
        var changed = false
        for index in registrations.indices where !registrations[index].suspended {
            guard let resized = registrations[index].window.playback?.resized(for: capacity) else { continue }
            registrations[index].window = resized
            changed = true
        }
        if changed { rebuild() }
        return changed
    }

    public func suspend(ownerId: UUID) -> Bool {
        guard let index = registrations.firstIndex(where: { $0.ownerId == ownerId }),
              !registrations[index].suspended else { return false }
        registrations[index].suspended = true
        rebuild()
        return true
    }

    func clear() {
        registrations.removeAll()
        files.removeAll()
        activeWindow = nil
        work = nil
    }

    private func rebuild() {
        guard let first = registrations.first else {
            clear()
            return
        }
        var active = ActiveWindow(collectionId: first.window.currentDescriptor.collectionId)
        var next = [Descriptor: File]()
        var locations = [DownloadableMediaKey: DownloadableMediaDiskLocation]()
        var downloads = [Descriptor]()
        var decoded = [DecodeRequest]()
        var decodedKeys = Set<DownloadableMediaMemoryKey>()

        func file(for descriptor: Descriptor) -> File {
            if let existing = next[descriptor] { return existing }
            let file = files[descriptor] ?? File(descriptor, layout: layout)
            next[descriptor] = file
            return file
        }

        func appendDownload(_ descriptor: Descriptor) {
            let location = file(for: descriptor).location
            guard locations[location.key] == nil else { return }
            locations[location.key] = location
            downloads.append(descriptor)
        }

        for registration in registrations {
            let window = registration.window
            for descriptor in window.descriptors {
                let file = file(for: descriptor)
                active.fileNames.formUnion(file.names)
                active.protectedPaths.formUnion(file.paths)
                if !registration.suspended { active.allowedKeys.insert(file.location.key) }
            }
            for descriptor in window.retainedOnly {
                let file = file(for: descriptor)
                active.fileNames.formUnion(file.names)
                active.protectedPaths.formUnion(file.paths)
            }
            guard !window.descriptors.isEmpty else { continue }
            if registration.suspended {
                if window.currentDescriptor.isStaticImage {
                    active.decodedKeys.insert(file(for: window.currentDescriptor).location.key)
                }
                continue
            }
            appendDownload(window.currentDescriptor)
            for descriptor in window.decodedDescriptors {
                appendDownload(descriptor)
                let key = file(for: descriptor).location.key
                active.decodedKeys.insert(key)
                let variant = window.decodeVariant(for: descriptor)
                if decodedKeys.insert(DownloadableMediaMemoryKey(key, variant: variant)).inserted {
                    decoded.append(DecodeRequest(descriptor: descriptor, variant: variant))
                }
            }
            window.descriptors.forEach(appendDownload)
        }

        files = next
        activeWindow = active
        work = foreground.map {
            WorkPlan(
                foregroundDescriptor: $0.currentDescriptor,
                foregroundDecodeVariant: $0.foregroundDecodeVariant,
                decodedRequests: decoded,
                downloadDescriptors: downloads,
                locationsByKey: locations
            )
        }
    }
}

extension PlayerDownloadableMediaWindow {
    func decodeVariant(for descriptor: PlayerMediaDescriptor) -> DownloadableMediaImageDecodeVariant {
        if playback != nil {
            return descriptor == currentDescriptor ? .full : .playbackPreview
        }
        return decodeVariant
    }

    var foregroundDecodeVariant: DownloadableMediaImageDecodeVariant? {
        currentDescriptor.isStaticImage && decodedDescriptors.contains(currentDescriptor)
            ? decodeVariant(for: currentDescriptor) : nil
    }
}
