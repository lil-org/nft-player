// ∅ 2026 lil org

import Foundation
import PlayerCatalog
import PlayerMedia

typealias SuggestedItem = CatalogCollection
typealias SuggestedArtist = CatalogArtist

nonisolated extension CatalogCollection {
    var scriptDependency: PersistentArtworkDependency? {
        guard let source = try? script?.sourceDescriptor(for: internalSlug) else { return nil }
        return PersistentArtworkDependency(
            id: "script:" + source.slug, remoteURL: source.url,
            expectedByteCount: source.expectedByteCount, sha256: source.sha256
        )
    }

    var network: Network { Network(rawValue: chainId) ?? .mainnet }
}

nonisolated extension CatalogArtist {
    var links: [SuggestedArtistLink] {
        [
            website.map {
                SuggestedArtistLink(
                    kind: .website,
                    destination: $0
                )
            },
            x.map {
                SuggestedArtistLink(
                    kind: .x,
                    destination: $0
                )
            },
            bluesky.map {
                SuggestedArtistLink(
                    kind: .bluesky,
                    destination: $0
                )
            },
        ]
        .compactMap { $0 }
    }

}

nonisolated struct SuggestedArtistLink: Identifiable, Hashable, Sendable {

    enum Kind: Hashable, Sendable {
        case website
        case x
        case bluesky
    }

    var id: Kind { kind }

    let kind: Kind
    let destination: URL

    var title: String {
        switch kind {
        case .website:
            return Self.websiteAddress(from: destination)
        case .x, .bluesky:
            return Self.socialHandle(from: destination)
        }
    }

    private static func websiteAddress(from url: URL) -> String {
        var address = url.absoluteString
        if let scheme = url.scheme {
            let schemePrefix = scheme + "://"
            if address.lowercased().hasPrefix(schemePrefix.lowercased()) {
                address.removeFirst(schemePrefix.count)
            }
        }
        return address.hasSuffix("/")
            ? String(address.dropLast())
            : address
    }

    private static func socialHandle(from url: URL) -> String {
        let pathComponent = url.lastPathComponent.removingPercentEncoding
            ?? url.lastPathComponent
        guard !pathComponent.isEmpty else { return url.absoluteString }
        return pathComponent.hasPrefix("@") ? pathComponent : "@" + pathComponent
    }

}
