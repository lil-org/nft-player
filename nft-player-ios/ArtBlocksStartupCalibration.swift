import CryptoKit
import PlayerMedia
import UIKit

@MainActor
struct ArtBlocksStartupCalibration {
    typealias Saved = ArtBlocksCalibration.Saved

    private static let storageKey = "artBlocksReview.startupCalibrations.v1"
    private static var values = load()
    private let key: String

    init(artwork: ArtBlocksCalibration.Key, revision: String, idiom: UIUserInterfaceIdiom) {
        let fields = [
            artwork.collectionId, artwork.tokenId, revision,
            String(Double(artwork.viewportSize.width)), String(Double(artwork.viewportSize.height)),
            String(Double(artwork.screenScale)), String(idiom.rawValue), ProcessInfo.processInfo.operatingSystemVersionString
        ]
        key = SHA256.hash(data: Data(fields.joined(separator: "|").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func load() -> [String: Saved] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode([String: Saved].self, from: data),
              saved.count <= ArtBlocksCalibration.Cache.capacity else { return [:] }
        return saved.filter { $0.value.zoom.isFinite && $0.value.zoom > 0 && $0.value.zoom <= 1 }
    }

    var saved: Saved? { Self.values[key] }

    func save(_ value: Saved) {
        guard saved != value else { return }
        if saved == nil, Self.values.count >= ArtBlocksCalibration.Cache.capacity,
           let evicted = Self.values.keys.min() {
            Self.values.removeValue(forKey: evicted)
        }
        Self.values[key] = value
        if let data = try? JSONEncoder().encode(Self.values) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

#if DEBUG || targetEnvironment(simulator)
    static func resetForTesting() {
        values = [:]
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    static func reloadForTesting() {
        values = load()
    }
#endif
}
