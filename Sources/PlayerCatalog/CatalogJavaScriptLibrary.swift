import Foundation

package nonisolated struct CatalogJavaScriptLibrary: Sendable {
    package struct Pin: Sendable {
        package let id: String
        package let remoteURL: URL
        package let expectedByteCount: Int
        package let sha256: String
    }

    package static let hypertype = Pin(
        id: "0xbb5471c292065d3b01b2e81e299267221ae9a2500",
        remoteURL: URL(string: "https://cdn.lil.org/player/hypertype/dependency.js")!,
        expectedByteCount: 712_587,
        sha256: "48d2613055cacdf43217ed43710990150ef2afaa15540c69d2b840d80fd4b6c8"
    )

    let kind: CatalogScript.Kind
    package let pin: Pin

    private init(kind: CatalogScript.Kind, expectedByteCount: Int, sha256: String) {
        self.kind = kind
        pin = Pin(
            id: "library:" + kind.rawValue,
            remoteURL: URL(string: "https://cdn.lil.org/player/lib/\(kind.rawValue).js")!,
            expectedByteCount: expectedByteCount, sha256: sha256
        )
    }

    package static let all: [Self] = [
        .init(
            kind: .p5js100, expectedByteCount: 623_013,
            sha256: "3e0d5d8be7c1179dd16e1f68651fc5783d71b05cd32c2f7ade571a7350f489ab"
        ),
        .init(
            kind: .p5js11111, expectedByteCount: 1_057_680,
            sha256: "1343f616bf9914da8253faae00201ea5f72772916998bc6add4c2a07e00a662c"
        ),
        .init(
            kind: .p5js190, expectedByteCount: 1_029_097,
            sha256: "726ac96626b93f5bcaff83a910b6c60d3a9728f063e0eb73b5d0819ffc356915"
        ),
        .init(
            kind: .paper, expectedByteCount: 235_545,
            sha256: "7cef19f56270df49c30d5c6246f3806e3990d847ff9e3b6f9cdf1e4db72d16e9"
        ),
        .init(
            kind: .processingjs146, expectedByteCount: 224_507,
            sha256: "5fe82ab91f2aa66bc7c736e4a5b50981b9e694318472217457b1b2acead6b1f6"
        ),
        .init(
            kind: .regl, expectedByteCount: 86_891,
            sha256: "1e85c84ef254125921378d82f4da4e457a0a399bc315880c8c997dd5af8c534d"
        ),
        .init(
            kind: .three, expectedByteCount: 653_449,
            sha256: "a8a966c3de0bac23630957e8b6ceb1330725bc2889a0b2dad952d710797ba179"
        ),
        .init(
            kind: .three167, expectedByteCount: 684_042,
            sha256: "54a7a52ddce0ad06fbd1d021fd03b1e1812d946114a2111e1260bcd490c6b840"
        ),
        .init(
            kind: .tone, expectedByteCount: 349_761,
            sha256: "4d7c4cf19549784271e12048a2492326cfddd1f1f769b8e414f683f409d33890"
        ),
        .init(
            kind: .tone1504, expectedByteCount: 345_744,
            sha256: "33c3fdc2f26f66f203631deb2c51a5ade54cdffb8271d2d98106c295de89bc0d"
        ),
        .init(
            kind: .twemoji, expectedByteCount: 17_437,
            sha256: "706224d8dc5440460f8ed91c1a6aad25d732af6e0ee6fb31151b157ab485babb"
        )
    ]

    static let kinds = Set(all.map(\.kind))
    package static let pins = all.map(\.pin) + [hypertype]
}
