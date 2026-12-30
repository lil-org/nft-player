@MainActor
public final class PlayerPersistenceUpdates {
    public typealias Operation = @MainActor @Sendable () async -> Void

    public static let viewing = PlayerPersistenceUpdates()
    @_spi(Testing) public static let bookmarks = PlayerPersistenceUpdates()

    private var tail: Task<Void, Never>?
    private var revision: UInt = 0

    private init() {}

    public func enqueue(_ operation: @escaping Operation) {
        revision &+= 1
        tail = Task { [tail, revision] in
            await tail?.value
            await operation()
            if self.revision == revision { self.tail = nil }
        }
    }

    public func flush() async {
        while let tail { await tail.value }
    }

    public static func flush() async {
        while let tail = viewing.tail ?? bookmarks.tail { await tail.value }
    }
}
