import CryptoKit
import Foundation

nonisolated struct BookmarkPartitions: Sendable {
    typealias Records = [String: [String: PlayerBookmark]]

    enum Failure: Error {
        case invalidPartition
        case indivisibleRecord
    }

    static let payloadLimit = 128 * 1024
    private static let singleEntryLimit = 512 * 1024
    static let branch = Data("bookmark-partitions:sha256:16:v1".utf8)
    static let staging = Data("bookmark-partitions:sha256:16:v1:staging".utf8)
    static let root = ""
    static let schemaVersion = 2
    static let maximumDepth = SHA256.Digest.byteCount * 2

    private static let alphabet = Array("0123456789abcdef")

    static func fitsSingleEntry(collectionId: String, tokenId: String) -> Bool {
        // Reserve both timestamps and the deletion flag. JSON escaping expands each byte at most sixfold.
        let budget = singleEntryLimit - 128
        let bytes = collectionId.utf8.count + tokenId.utf8.count
        if bytes <= budget / 6 { return true }
        guard bytes <= budget, let ids = try? JSONEncoder().encode([collectionId, tokenId]) else { return false }
        return ids.count <= budget
    }

    static func canHaveChildren(_ prefix: String) -> Bool {
        prefix.utf8.count < maximumDepth
    }

    static func children(of prefix: String) throws -> [String] {
        guard canHaveChildren(prefix) else { throw Failure.invalidPartition }
        return alphabet.map { prefix + String($0) }
    }

    static func name(for prefix: String) -> String {
        let base = PlayerSyncDomain.bookmarks.cloudKitRecordName
        return prefix.isEmpty ? base : base + "-" + prefix
    }

    private static func route(_ collection: String, _ token: String) -> SHA256.Digest {
        let id = collection.precomposedStringWithCanonicalMapping
        let key = "\(id.utf8.count):\(id)" + token.precomposedStringWithCanonicalMapping
        return SHA256.hash(data: Data(key.utf8))
    }

    private static func path(_ collection: String, _ token: String, while extend: (String) -> Bool) -> String {
        var path = ""
        for byte in route(collection, token) {
            if !extend(path) { break }
            path.append(alphabet[Int(byte >> 4)])
            if !extend(path) { break }
            path.append(alphabet[Int(byte & 15)])
        }
        return path
    }

    struct Plan {
        var uploads: [String: Data] = [:]
        var splits = Set<String>()
        var didChange = false
        var versionsToConfirm = Records()
    }

    var branches = Set<String>()
    var leaves: [String: Records] = [:]
    var incompleteSplits = Set<String>()

    func leafPrefix(collection: String, token: String) -> String {
        guard !branches.isEmpty else { return Self.root }
        return Self.path(collection, token, while: branches.contains)
    }

    @concurrent
    static func decode(_ data: Data, at prefix: String) async throws -> Records {
        let records = try JSONDecoder().decode(Records.self, from: data)
        guard !prefix.isEmpty else { return records }
        for (collection, tokens) in records {
            for token in tokens.keys {
                guard path(collection, token, while: { $0.utf8.count < prefix.utf8.count }) == prefix else {
                    throw Failure.invalidPartition
                }
            }
        }
        return records
    }

    static func canSplit(_ records: Records) -> Bool {
        records.count > 1 || (records.values.first?.count ?? 0) > 1
    }

    func plan(for records: Records, forcing splits: Set<String>) throws -> Plan {
        var plan = Plan(versionsToConfirm: records)
        var buckets = [String: Records]()
        for (collection, tokens) in records {
            for (id, bookmark) in tokens {
                let prefix = leafPrefix(collection: collection, token: id)
                buckets[prefix, default: [:]][collection, default: [:]][id] = bookmark
                if incompleteSplits.contains(prefix) { plan.versionsToConfirm[collection]?[id] = nil }
            }
        }
        for branch in branches {
            for prefix in try Self.children(of: branch) where !branches.contains(prefix) {
                let bucket = buckets[prefix] ?? [:]
                if bucket == leaves[prefix], !splits.contains(prefix) { continue }
                let data = try JSONEncoder().encode(bucket)
                if splits.contains(prefix) || (data.count > Self.payloadLimit && Self.canSplit(bucket)) {
                    guard Self.canSplit(bucket), Self.canHaveChildren(prefix) else {
                        throw Failure.indivisibleRecord
                    }
                    plan.splits.insert(prefix)
                } else {
                    guard data.count <= Self.singleEntryLimit else { throw Failure.indivisibleRecord }
                    plan.uploads[prefix] = data
                }
            }
        }
        return plan
    }
}
