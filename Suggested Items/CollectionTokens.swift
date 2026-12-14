// ∅ 2026 lil org

import CoreGraphics
import Foundation

nonisolated struct AspectRatio: Codable, Hashable, Sendable {
    let width: Int
    let height: Int

    init(width: Int, height: Int) {
        precondition(width > 0 && height > 0, "Aspect-ratio dimensions must be positive")
        let divisor = Self.greatestCommonDivisor(width, height)
        self.width = width / divisor
        self.height = height / divisor
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        let width = try container.decode(Int.self)
        let height = try container.decode(Int.self)
        guard width > 0, height > 0, container.isAtEnd else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Aspect ratio must be a [positiveWidth, positiveHeight] pair"
            )
        }
        self.init(width: width, height: height)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(width)
        try container.encode(height)
    }

    var size: CGSize {
        CGSize(width: width, height: height)
    }

    var value: CGFloat {
        CGFloat(width) / CGFloat(height)
    }

    private static func greatestCommonDivisor(_ left: Int, _ right: Int) -> Int {
        var a = left
        var b = right
        while b != 0 {
            (a, b) = (b, a % b)
        }
        return a
    }
}

nonisolated enum AspectRatioProfile: Hashable, Sendable {
    case uniform(AspectRatio)
    case variable([AspectRatio])

    func isCompatible(withItemCount itemCount: Int) -> Bool {
        guard itemCount > 0 else { return false }
        switch self {
        case .uniform:
            return true
        case let .variable(aspectRatios):
            return aspectRatios.count == itemCount
        }
    }
}

nonisolated enum CollectionTokenMetadata {
    static func aspectRatioProfile(
        count: Int,
        isUniform: Bool,
        defaultAspectRatio: AspectRatio?,
        loading fallback: () -> AspectRatioProfile?
    ) -> AspectRatioProfile? {
        if count == 0 {
            return nil
        }
        if isUniform,
           let defaultAspectRatio {
            return .uniform(defaultAspectRatio)
        }
        return fallback()
    }
}

nonisolated struct AspectRatioProfileBuilder: Sendable {
    private var itemCount = 0
    private var firstAspectRatio: AspectRatio?
    private var variableAspectRatios: [AspectRatio]?
    private var hasMissingAspectRatio = false

    mutating func append(_ aspectRatio: AspectRatio?) {
        defer { itemCount += 1 }
        guard !hasMissingAspectRatio,
              let aspectRatio else {
            hasMissingAspectRatio = true
            variableAspectRatios = nil
            return
        }

        guard let firstAspectRatio else {
            self.firstAspectRatio = aspectRatio
            return
        }
        if variableAspectRatios != nil {
            variableAspectRatios?.append(aspectRatio)
        } else if aspectRatio != firstAspectRatio {
            variableAspectRatios = Array(repeating: firstAspectRatio, count: itemCount)
            variableAspectRatios?.append(aspectRatio)
        }
    }

    var profile: AspectRatioProfile? {
        guard itemCount > 0,
              !hasMissingAspectRatio,
              let firstAspectRatio else {
            return nil
        }
        if let variableAspectRatios {
            return .variable(variableAspectRatios)
        }
        return .uniform(firstAspectRatio)
    }
}

nonisolated struct CollectionTokenIndex: Sendable {
    let tokens: [CollectionTokens.Item]
    let tokenIndicesById: [String: Int]
    let aspectRatioProfile: AspectRatioProfile?

    init(tokens: [CollectionTokens.Item], defaultAspectRatio: AspectRatio?) {
        self.tokens = tokens
        var tokenIndicesById = [String: Int](minimumCapacity: tokens.count)
        var profileBuilder = AspectRatioProfileBuilder()
        for (index, token) in tokens.enumerated() {
            profileBuilder.append(token.aspectRatio ?? defaultAspectRatio)
            if tokenIndicesById[token.id] == nil {
                tokenIndicesById[token.id] = index
            }
        }
        self.tokenIndicesById = tokenIndicesById
        self.aspectRatioProfile = profileBuilder.profile
    }

    func token(at index: Int) -> CollectionTokens.Item? {
        tokens.indices.contains(index) ? tokens[index] : nil
    }
}

nonisolated struct CollectionTokens: Codable, Sendable {
    
    struct Item: Codable, Equatable, Sendable {
        let id: String
        let name: String?
        let urlSuffix: String?
        let hash: String?
        let aspectRatio: AspectRatio?
        let contractParameters: [String: String]?

        init(
            id: String,
            name: String?,
            hash: String?,
            aspectRatio: AspectRatio? = nil,
            contractParameters: [String: String]? = nil,
            urlSuffix: String? = nil
        ) {
            self.id = id
            self.name = name
            self.urlSuffix = urlSuffix
            self.hash = hash
            self.aspectRatio = aspectRatio
            self.contractParameters = contractParameters
        }

        func resolvingAspectRatio(default defaultAspectRatio: AspectRatio?) -> Self {
            guard aspectRatio == nil, let defaultAspectRatio else { return self }
            return Self(
                id: id,
                name: name,
                hash: hash,
                aspectRatio: defaultAspectRatio,
                contractParameters: contractParameters,
                urlSuffix: urlSuffix
            )
        }
    }

    let items: [Item]
    let excludedMediaIndices: [Int]

    var downloadableItems: [Item] {
        guard !excludedMediaIndices.isEmpty else { return items }
        var nextExcluded = 0
        return items.enumerated().compactMap { index, item in
            guard nextExcluded < excludedMediaIndices.count,
                  excludedMediaIndices[nextExcluded] == index else { return item }
            nextExcluded += 1
            return nil
        }
    }

    init(from decoder: Decoder) throws {
        let manifest = try CompactTokenManifest(from: decoder)
        let names = try manifest.decodeColumn(String.self, forKey: .name)
        let hashes = try manifest.decodeColumn(String.self, forKey: .hash)
        let aspectRatios = try manifest.decodeColumn(AspectRatio.self, forKey: .aspectRatio)
        let parameters = try manifest.decodeColumn([String: String].self, forKey: .contractParameters)
        var items: [Item] = []
        items.reserveCapacity(manifest.count)
        for index in 0..<manifest.count {
            let id = manifest.id(at: index)
            items.append(Item(
                id: id,
                name: names?[index],
                hash: hashes?[index],
                aspectRatio: aspectRatios?[index],
                contractParameters: parameters?[index],
                urlSuffix: manifest.urlSuffix(at: index, id: id)
            ))
        }
        self.items = items
        excludedMediaIndices = manifest.excludedMediaIndices
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CompactTokenManifest.CodingKeys.self)
        try container.encode(2, forKey: .version)
        try container.encode(items.count, forKey: .count)
        try container.encode(items.map(\.id), forKey: .ids)
        try encodeColumn(\.name, forKey: .name, into: &container)
        try encodeColumn(\.hash, forKey: .hash, into: &container)
        try encodeColumn(\.urlSuffix, forKey: .urlSuffix, into: &container)
        try encodeColumn(\.aspectRatio, forKey: .aspectRatio, into: &container)
        try encodeColumn(\.contractParameters, forKey: .contractParameters, into: &container)
        if !excludedMediaIndices.isEmpty {
            try container.encode(excludedMediaIndices, forKey: .excludedMediaIndices)
        }
    }

    private func encodeColumn<T: Encodable>(
        _ keyPath: KeyPath<Item, T?>,
        forKey key: CompactTokenManifest.CodingKeys,
        into container: inout KeyedEncodingContainer<CompactTokenManifest.CodingKeys>
    ) throws {
        let values = items.map { $0[keyPath: keyPath] }
        if values.contains(where: { $0 != nil }) {
            try container.encode(values, forKey: key)
        }
    }

    init(data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
    }
}
