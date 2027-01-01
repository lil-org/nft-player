// ∅ 2026 lil org

import Foundation
import os

public nonisolated enum AspectRatioProfile: Hashable, Sendable {
    case uniform(AspectRatio)
    case variable([AspectRatio])

    public func isCompatible(withItemCount itemCount: Int) -> Bool {
        guard itemCount > 0 else { return false }
        switch self {
        case .uniform:
            return true
        case let .variable(aspectRatios):
            return aspectRatios.count == itemCount
        }
    }
}

public nonisolated enum CollectionTokenMetadata {
    public static func aspectRatioProfile(
        count: Int,
        isUniform: Bool,
        defaultAspectRatio: AspectRatio?,
        loading fallback: () async -> AspectRatioProfile?
    ) async -> AspectRatioProfile? {
        if count == 0 {
            return nil
        }
        if isUniform,
           let defaultAspectRatio {
            return .uniform(defaultAspectRatio)
        }
        return await fallback()
    }
}

public nonisolated struct AspectRatioProfileBuilder: Sendable {
    private var itemCount = 0
    private var firstAspectRatio: AspectRatio?
    private var variableAspectRatios: [AspectRatio]?
    private var hasMissingAspectRatio = false

    public init() {}

    public mutating func append(_ aspectRatio: AspectRatio?) {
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

    public var profile: AspectRatioProfile? {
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

nonisolated struct DeferredTokenIndex<Value: Sendable>: Sendable {
    private let work = OSAllocatedUnfairLock<Task<Value, Never>?>(initialState: nil)

    var hasStarted: Bool { work.withLock { $0 != nil } }

    func value(_ build: @escaping @Sendable () -> Value) async -> Value {
        let task = work.withLock { pending in
            if let pending { return pending }
            let task = Task.detached(priority: Task.currentPriority) { build() }
            pending = task
            return task
        }
        return await task.value
    }
}

public nonisolated final class CollectionTokenIndex: Sendable {
    private struct Identifiers: Sendable {
        let first: [String: Int]
        private let nextDuplicate: [Int: Int]

        init(ids: [String], exclusions: [Int]) {
            var first = [String: Int](minimumCapacity: ids.count - exclusions.count)
            var nextDuplicate = [Int: Int]()
            var skipped = exclusions.count
            for source in ids.indices.reversed() {
                if skipped > 0, exclusions[skipped - 1] == source {
                    skipped -= 1
                    continue
                }
                let index = source - skipped
                if let next = first.updateValue(index, forKey: ids[source]) {
                    nextDuplicate[index] = next
                }
            }
            self.first = first
            self.nextDuplicate = nextDuplicate
        }

        @concurrent
        func firstIndex(for tokenID: String, where isAvailable: @Sendable (Int) -> Bool) async -> Int? {
            var index = first[tokenID]
            while let current = index {
                if isAvailable(current) { return current }
                index = nextDuplicate[current]
            }
            return nil
        }
    }

    public let tokens: CollectionTokens.Items
    private let defaultAspectRatio: AspectRatio?
    private let identifiers = DeferredTokenIndex<Identifiers>()
    private let ratios = DeferredTokenIndex<AspectRatioProfile?>()

    public init(tokens: CollectionTokens.Items, defaultAspectRatio: AspectRatio?) {
        self.tokens = tokens
        self.defaultAspectRatio = defaultAspectRatio
    }

    var requestedIndexesForTesting: (identifiers: Bool, aspectRatios: Bool) {
        (identifiers.hasStarted, ratios.hasStarted)
    }

    public var aspectRatioProfile: AspectRatioProfile? {
        get async {
            guard !tokens.isEmpty else { return nil }
            guard let overrides = tokens.manifest.aspectRatios else {
                return defaultAspectRatio.map(AspectRatioProfile.uniform)
            }
            return await ratios.value { [exclusions = tokens.exclusions, defaultAspectRatio] in
                var builder = AspectRatioProfileBuilder()
                var skipped = 0
                for source in overrides.indices {
                    if skipped < exclusions.count, exclusions[skipped] == source {
                        skipped += 1
                        continue
                    }
                    guard let ratio = overrides[source] ?? defaultAspectRatio else { return nil }
                    builder.append(ratio)
                }
                return builder.profile
            }
        }
    }

    public func token(at index: Int) -> CollectionTokens.Item? {
        tokens.indices.contains(index) ? tokens[index] : nil
    }

    public func index(for tokenID: String) async -> Int? {
        guard !tokenID.isEmpty, !tokens.isEmpty else { return nil }
        let media = tokens.manifest.media
        if let ids = media.explicitIDs { return await lookup(ids).first[tokenID] }
        guard let source = media.rangeIndex(for: tokenID) else { return nil }
        return tokens.index(forSourceIndex: source)
    }

    public func firstIndex(for tokenID: String, where isAvailable: @Sendable (Int) -> Bool) async -> Int? {
        guard !tokenID.isEmpty, !tokens.isEmpty else { return nil }
        if let ids = tokens.manifest.media.explicitIDs {
            return await lookup(ids).firstIndex(for: tokenID, where: isAvailable)
        }
        guard let index = await index(for: tokenID), isAvailable(index) else { return nil }
        return index
    }

    private func lookup(_ ids: [String]) async -> Identifiers {
        await identifiers.value { [exclusions = tokens.exclusions] in
            Identifiers(ids: ids, exclusions: exclusions)
        }
    }
}

public nonisolated struct CollectionTokens: Codable, Sendable {
    
    public struct Item: Codable, Hashable, Sendable {
        public let id: String
        public let name: String?
        public let urlSuffix: String?
        public let hash: String?
        public let aspectRatio: AspectRatio?
        public let contractParameters: [String: String]?

        public var webGenerativeHash: String? {
            Self.hasWebGenerativeHash(hash) ? hash : nil
        }

        static func hasWebGenerativeHash(_ value: String?) -> Bool {
            value?.contains(where: { !$0.isWhitespace }) == true
        }

        public init(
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

        public func resolvingAspectRatio(default defaultAspectRatio: AspectRatio?) -> Self {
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

    public struct Items: RandomAccessCollection, Sendable, Equatable, Encodable {
        fileprivate let manifest: CompactTokenManifest
        fileprivate let exclusions: [Int]

        public var startIndex: Int { 0 }
        public var endIndex: Int { manifest.media.count - exclusions.count }

        public subscript(index: Int) -> Item {
            precondition(indices.contains(index))
            let source = sourceIndex(at: index)
            let id = manifest.media.id(at: source)
            return Item(
                id: id,
                name: manifest.names?[source],
                hash: manifest.media.hashes?[source],
                aspectRatio: manifest.aspectRatios?[source],
                contractParameters: manifest.contractParameters?[source],
                urlSuffix: manifest.media.urlSuffix(at: source, id: id)
            )
        }

        fileprivate func sourceIndex(at index: Int) -> Int {
            index + exclusionCount { exclusions[$0] - $0 <= index }
        }

        fileprivate func index(forSourceIndex source: Int) -> Int? {
            let skipped = exclusionCount { exclusions[$0] < source }
            if skipped < exclusions.count, exclusions[skipped] == source { return nil }
            return source - skipped
        }

        private func exclusionCount(while included: (Int) -> Bool) -> Int {
            var lower = 0
            var upper = exclusions.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if included(middle) {
                    lower = middle + 1
                } else {
                    upper = middle
                }
            }
            return lower
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.elementsEqual(rhs)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(contentsOf: self)
        }
    }

    public let items: Items
    package var media: CompactTokenManifest.Media { items.manifest.media }
    public var excludedMediaIndices: [Int] { items.manifest.excludedMediaIndices }

    public var downloadableItems: Items {
        Items(manifest: items.manifest, exclusions: excludedMediaIndices)
    }

    public func playbackCandidates(for playback: CatalogCollection.Playback, urlPrefix: String? = nil) -> IndexSet {
        media.playbackCandidates(for: playback, urlPrefix: urlPrefix ?? "")
    }

    public init(from decoder: Decoder) throws {
        try self.init(manifest: CompactTokenManifest(from: decoder))
    }

    public init(manifest: CompactTokenManifest) {
        items = Items(manifest: manifest, exclusions: [])
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CompactTokenManifest.CodingKeys.self)
        let manifest = items.manifest
        let ids = manifest.media.explicitIDs ?? items.indices.map(manifest.media.id(at:))

        func encodeColumn<T: Encodable>(_ values: [T?]?, forKey key: CompactTokenManifest.CodingKeys) throws {
            if let values, values.contains(where: { $0 != nil }) {
                try container.encode(values, forKey: key)
            }
        }

        try container.encode(2, forKey: .version)
        try container.encode(items.count, forKey: .count)
        try container.encode(ids, forKey: .ids)
        try encodeColumn(manifest.names, forKey: .name)
        try encodeColumn(manifest.media.hashes, forKey: .hash)
        try encodeColumn(manifest.media.expandedURLSuffixes(for: ids), forKey: .urlSuffix)
        try encodeColumn(manifest.aspectRatios, forKey: .aspectRatio)
        try encodeColumn(manifest.contractParameters, forKey: .contractParameters)
        if !excludedMediaIndices.isEmpty {
            try container.encode(excludedMediaIndices, forKey: .excludedMediaIndices)
        }
    }

    public init(data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
    }
}
