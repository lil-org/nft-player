import CoreGraphics
import Foundation

public nonisolated struct AspectRatio: Codable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        precondition(width > 0 && height > 0, "Aspect-ratio dimensions must be positive")
        let divisor = Self.greatestCommonDivisor(width, height)
        self.width = width / divisor
        self.height = height / divisor
    }

    // Metadata updates need the original pair even though playback compares reduced ratios.
    package struct Dimensions: Codable {
        let width: Int
        let height: Int

        package init(from decoder: Decoder) throws {
            let valid = 1...9_007_199_254_740_991
            guard var container = try? decoder.unkeyedContainer(),
                  let width = try? container.decode(Int.self), valid.contains(width),
                  let height = try? container.decode(Int.self), valid.contains(height), container.isAtEnd else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: decoder.codingPath, debugDescription: "aspectRatio must be a positive integer pair"
                ))
            }
            self.width = width
            self.height = height
        }

        package func encode(to encoder: Encoder) throws {
            var container = encoder.unkeyedContainer()
            try container.encode(width)
            try container.encode(height)
        }
    }

    public init(from decoder: Decoder) throws {
        let dimensions = try Dimensions(from: decoder)
        self.init(width: dimensions.width, height: dimensions.height)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(width)
        try container.encode(height)
    }

    public var size: CGSize {
        CGSize(width: width, height: height)
    }

    public var value: CGFloat {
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

public nonisolated struct CompactTokenManifest: Decodable, Sendable {
    enum CodingKeys: String, CodingKey {
        case version, count, firstId, ids, items
        case name, hash, urlSuffix, aspectRatio, contractParameters
        case urlTemplate, excludedMediaIndices
    }

    struct URLTemplate: Decodable, Sendable {
        enum Value: String, Decodable, Sendable {
            case id, index0, index1
        }

        let value: Value
        let suffix: String

        func resolve(id: String, index: Int) -> String {
            switch value {
            case .id: id + suffix
            case .index0: String(index) + suffix
            case .index1: String(index + 1) + suffix
            }
        }
    }

    public struct Media: Sendable {
        enum IDs: Sendable {
            case range(first: Int64)
            case explicit([String])
        }

        public let count: Int
        fileprivate let ids: IDs
        let hashes: [String?]?
        let excludedMediaIndices: [Int]
        fileprivate let urlSuffixes: [String?]?
        fileprivate let urlTemplate: URLTemplate?

        var explicitIDs: [String]? {
            guard case let .explicit(values) = ids else { return nil }
            return values
        }

        var hasWebGenerativeHash: Bool {
            hashes?.contains(where: CollectionTokens.Item.hasWebGenerativeHash) == true
        }

        func playbackCandidates(for playback: CatalogCollection.Playback, urlPrefix: String) -> IndexSet {
            switch playback {
            case .native:
                return IndexSet(integersIn: 0..<count)
            case .webGenerative:
                guard let hashes else { return [] }
                return candidates(excluding: []) { CollectionTokens.Item.hasWebGenerativeHash(hashes[$0]) }
            case .downloadable:
                guard count > excludedMediaIndices.count else { return [] }
                func supported(_ suffix: String) -> Bool {
                    ArtworkMediaResolver.resolveDownloadable(urlPrefix + suffix) != nil
                }
                if let urlTemplate {
                    if urlTemplate.value != .id || explicitIDs == nil {
                        guard !urlPrefix.isEmpty else { return [] }
                        if urlPrefix.hasSuffix("/") {
                            guard supported(urlTemplate.resolve(id: id(at: 0), index: 0)) else { return [] }
                            return IndexSet(integersIn: 0..<(count - excludedMediaIndices.count))
                        }
                    }
                    return candidates(excluding: excludedMediaIndices) { source in
                        supported(urlTemplate.resolve(id: id(at: source), index: source))
                    }
                }
                guard let urlSuffixes else { return [] }
                return candidates(excluding: excludedMediaIndices) { source in
                    guard let suffix = urlSuffixes[source] else { return false }
                    return supported(suffix)
                }
            }
        }

        private func candidates(excluding exclusions: [Int], matching matches: (Int) -> Bool) -> IndexSet {
            var result = IndexSet()
            var skipped = 0
            var start = 0
            for source in 0..<count {
                if skipped < exclusions.count, exclusions[skipped] == source {
                    skipped += 1
                } else if !matches(source) {
                    let index = source - skipped
                    if start < index { result.insert(integersIn: start..<index) }
                    start = index + 1
                }
            }
            let end = count - skipped
            if start < end { result.insert(integersIn: start..<end) }
            return result
        }

        var hasNativeCardIDs: Bool {
            guard count > 0 else { return false }
            switch ids {
            case let .range(first): return first == 1
            case let .explicit(values): return values.indices.allSatisfy { values[$0] == String($0 + 1) }
            }
        }

        package func validateGenerativePlayback(_ playback: CatalogCollection.Playback) throws {
            switch playback {
            case .webGenerative where !hasWebGenerativeHash:
                throw CatalogIssue("hash", "Web playback requires at least one nonblank token hash.")
            case .native where !hasNativeCardIDs:
                throw CatalogIssue("ids", "Native card IDs must be consecutive decimal strings starting at 1.")
            default:
                break
            }
        }

        public func id(at index: Int) -> String {
            switch ids {
            case let .range(first): String(first + Int64(index))
            case let .explicit(values): values[index]
            }
        }

        func rangeIndex(for id: String) -> Int? {
            guard case let .range(first) = ids,
                  let value = CompactTokenManifest.rangeStart(id), value >= first,
                  let index = Int(exactly: value - first), index < count else { return nil }
            return index
        }

        func expandedURLSuffixes(for ids: [String]) -> [String?]? {
            guard let urlTemplate else { return urlSuffixes }
            return ids.enumerated().map { urlTemplate.resolve(id: $0.element, index: $0.offset) }
        }

        func urlSuffix(at index: Int, id: String) -> String? {
            if let urlTemplate { return urlTemplate.resolve(id: id, index: index) }
            return urlSuffixes?[index]
        }
    }

    public let media: Media
    let names: [String?]?
    let aspectRatios: [AspectRatio?]?
    let contractParameters: [[String: String]?]?
    var excludedMediaIndices: [Int] { media.excludedMediaIndices }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == 2 else {
            throw Self.invalid(.version, in: container, "Unsupported token manifest version")
        }
        guard !container.contains(.items) else {
            throw Self.invalid(.items, in: container, "Legacy items cannot be combined with compact token columns")
        }
        let count = try container.decode(Int.self, forKey: .count)
        guard count >= 0 else {
            throw Self.invalid(.count, in: container, "Token count must be nonnegative")
        }
        let ids: Media.IDs
        guard container.contains(.firstId) != container.contains(.ids) else {
            throw Self.invalid(.ids, in: container, "Provide exactly one of firstId and ids")
        }
        if container.contains(.firstId) {
            let value = try container.decode(String.self, forKey: .firstId)
            guard let firstId = Self.rangeStart(value),
                  count == 0 || !firstId.addingReportingOverflow(Int64(count - 1)).overflow else {
                throw Self.invalid(.firstId, in: container, "ID range must contain canonical nonnegative Int64 values")
            }
            ids = .range(first: firstId)
        } else {
            let values = try container.decode([String].self, forKey: .ids)
            guard values.count == count, values.allSatisfy({ !$0.isEmpty }) else {
                throw Self.invalid(.ids, in: container, "IDs must be nonempty and match token count")
            }
            ids = .explicit(values)
        }

        func column<T: Decodable>(_ key: CodingKeys) throws -> [T?]? {
            guard container.contains(key) else { return nil }
            let column = try container.nestedUnkeyedContainer(forKey: key)
            guard column.count == count else {
                throw Self.invalid(key, in: container, "Column length does not match token count")
            }
            return try container.decode([T?].self, forKey: key)
        }

        guard !container.contains(.urlTemplate) || !container.contains(.urlSuffix) else {
            throw Self.invalid(.urlTemplate, in: container, "URL templates and URL suffix columns are mutually exclusive")
        }
        names = try column(.name)
        aspectRatios = try column(.aspectRatio)
        contractParameters = try column(.contractParameters)
        let exclusions = container.contains(.excludedMediaIndices)
            ? try container.decode([Int].self, forKey: .excludedMediaIndices)
            : []
        var previous = -1
        for index in exclusions {
            guard index > previous, index < count else {
                throw Self.invalid(.excludedMediaIndices, in: container, "Excluded media indices must be sorted, unique, and within the manifest")
            }
            previous = index
        }
        media = Media(
            count: count,
            ids: ids,
            hashes: try column(.hash),
            excludedMediaIndices: exclusions,
            urlSuffixes: try column(.urlSuffix),
            urlTemplate: container.contains(.urlTemplate) ? try container.decode(URLTemplate.self, forKey: .urlTemplate) : nil
        )
    }

    private static func rangeStart(_ value: String) -> Int64? {
        guard !value.isEmpty,
              value == "0" || value.first != "0",
              value.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let result = Int64(value) else { return nil }
        return result
    }

    private static func invalid(
        _ key: CodingKeys,
        in container: KeyedDecodingContainer<CodingKeys>,
        _ description: String
    ) -> DecodingError {
        .dataCorruptedError(forKey: key, in: container, debugDescription: description)
    }
}
