import Foundation

nonisolated struct PlayerDefaultsBudget {
    static let publicationLock = NSRecursiveLock()
    let domain: String?

    init(domain: String?) {
#if os(tvOS)
        self.domain = domain ?? Bundle.main.bundleIdentifier
#else
        self.domain = domain
#endif
    }

    func availableBytes(
        afterStoring value: Any?, forKey key: String, in defaults: UserDefaults,
        replacing retiredKey: String? = nil, with replacement: Any? = nil
    ) throws -> Int {
        guard let domain else { return .max }
        var snapshot = defaults.persistentDomain(forName: domain) ?? [:]
        snapshot[key] = value
        if let retiredKey { snapshot[retiredKey] = replacement }
        let data = try PropertyListSerialization.data(fromPropertyList: snapshot, format: .binary, options: 0)
        return 999_999 - data.count
    }

    func write(_ data: Data, forKey key: String, in defaults: UserDefaults) throws {
        try Self.publicationLock.withLock {
            guard try availableBytes(afterStoring: data, forKey: key, in: defaults) >= 0 else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            defaults.set(data, forKey: key)
            guard defaults.data(forKey: key) == data else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
