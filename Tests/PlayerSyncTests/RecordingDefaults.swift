import Foundation

nonisolated final class RecordingDefaults: UserDefaults {
    let domain: String
    var snapshots: [[String: Any]] = []

    init(domain: String) {
        self.domain = domain
        super.init(suiteName: domain)!
    }

    override func set(_ value: Any?, forKey key: String) {
        super.set(value, forKey: key)
        snapshots.append(persistentDomain(forName: domain) ?? [:])
    }

    override func removeObject(forKey key: String) {
        super.removeObject(forKey: key)
        snapshots.append(persistentDomain(forName: domain) ?? [:])
    }
}
