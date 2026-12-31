import Foundation

nonisolated struct PlayerBookmark: Codable, Hashable, Sendable {
    let bookmarkedAt: Date
    let updatedAt: Date
    let isDeleted: Bool

    init(bookmarkedAt: Date, updatedAt: Date? = nil, isDeleted: Bool = false) {
        self.bookmarkedAt = bookmarkedAt
        self.updatedAt = updatedAt ?? bookmarkedAt
        self.isDeleted = isDeleted
    }

    enum CodingKeys: String, CodingKey {
        case bookmarkedAt
        case updatedAt
        case isDeleted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookmarkedAt = try container.decode(Date.self, forKey: .bookmarkedAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? bookmarkedAt
        isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookmarkedAt, forKey: .bookmarkedAt)
        if updatedAt != bookmarkedAt {
            try container.encode(updatedAt, forKey: .updatedAt)
        }
        if isDeleted {
            try container.encode(isDeleted, forKey: .isDeleted)
        }
    }

    static func edit(_ existing: Self?, isBookmarked: Bool) -> Self {
        let date = PlayerSyncLogicalClock.next(for: .bookmarks, after: existing?.updatedAt)
        let adding = isBookmarked && existing?.isDeleted != false
        return Self(
            bookmarkedAt: adding ? date : existing?.bookmarkedAt ?? date,
            updatedAt: date,
            isDeleted: !isBookmarked
        )
    }

    func rebased(after existing: Self?, at now: Date) -> Self {
        let update = PlayerSyncTimestampPolicy.isPlausible(updatedAt, relativeTo: now)
            ? updatedAt : PlayerSyncLogicalClock.next(for: .bookmarks, after: existing?.updatedAt)
        let creation = PlayerSyncTimestampPolicy.isPlausible(bookmarkedAt, relativeTo: now)
            ? bookmarkedAt : (isDeleted ? existing?.bookmarkedAt ?? update : update)
        return Self(bookmarkedAt: creation, updatedAt: update, isDeleted: isDeleted)
    }

    func normalized(at now: Date) -> Self {
        Self(
            bookmarkedAt: PlayerSyncTimestampPolicy.normalizedLocalTimestamp(bookmarkedAt, relativeTo: now),
            updatedAt: PlayerSyncTimestampPolicy.normalizedLocalTimestamp(updatedAt, relativeTo: now),
            isDeleted: isDeleted
        )
    }

    func merged(with other: Self) -> Self {
        if isDeleted != other.isDeleted {
            if updatedAt == other.updatedAt { return isDeleted ? other : self }
            return updatedAt > other.updatedAt ? self : other
        }
        return Self(
            bookmarkedAt: min(bookmarkedAt, other.bookmarkedAt),
            updatedAt: max(updatedAt, other.updatedAt),
            isDeleted: isDeleted
        )
    }
}

nonisolated struct BookmarkMerge {
    typealias Records = BookmarkPartitions.Records
    typealias Quarantine = [String: [String: RejectedBookmarkVersions]]

    let records: Records
    let rejected: Quarantine
    let result: PlayerSyncMergeResult
    let plan: BookmarkPartitions.Plan
    let latestRemoteUpdate: Date?

    init(
        local: Records, previous: Quarantine, tree: BookmarkPartitions,
        preservingUnseen: Bool, forcing splits: Set<String>?, now: Date
    ) throws {
        var accepted = Records()
        var rejected = Quarantine()
        var unseen = previous
        var conflict = false
        var latest: Date?

        // Cloud copies must agree on a winner before the local record participates.
        for (prefix, source) in tree.leaves.sorted(by: { $0.key < $1.key }) {
            for (collection, tokens) in source {
                for (id, value) in tokens {
                    let hasLocal = local[collection]?[id] != nil
                    let prior = previous[collection]?[id]?[value]
                    if let remaining = unseen[collection]?[id] {
                        unseen[collection]?[id] = remaining.removing(value)
                    }
                    let blocked = hasLocal && prior?.eligible == false
                    if blocked || !PlayerSyncTimestampPolicy.isPlausible(value.updatedAt, relativeTo: now) {
                        let depth = max(prefix.utf8.count, prior?.depth ?? 0)
                        rejected[collection, default: [:]][id, default: .init(value, depth: depth)].reject(value, depth: depth)
                        conflict = conflict || hasLocal
                    } else {
                        let valid = value.normalized(at: now)
                        let other = accepted[collection]?[id]
                        accepted[collection, default: [:]][id] = other?.merged(with: valid) ?? valid
                        latest = max(latest ?? valid.updatedAt, valid.updatedAt)
                    }
                }
            }
        }

        latestRemoteUpdate = latest
        var merged = local
        for (collection, tokens) in accepted {
            merged[collection, default: [:]].merge(tokens) { $0.merged(with: $1) }
        }
        records = merged
        let changed = merged != local
        if conflict {
            result = .remoteWasPartiallyUntrusted(localChanged: changed)
        } else if changed {
            result = .localChanged
        } else {
            result = local == accepted ? .ignored : .remoteWasStale
        }

        var complete = !preservingUnseen
        var plan = BookmarkPartitions.Plan()
        if let splits {
            plan = try Self.plan(tree, forcing: splits, records: merged, trusted: accepted, rejected: &rejected)
            complete = complete && plan.uploads.isEmpty && plan.splits.isEmpty
        } else if complete, !unseen.isEmpty, result.shouldMirrorLocalValue, let root = tree.leaves[BookmarkPartitions.root] {
            complete = Self.upload(merged, preserving: rejected, matching: root) == root
        }
        plan.didChange = changed
        self.plan = plan

        for (collection, tokens) in unseen {
            for (id, versions) in tokens {
                let depth = complete ? tree.leafPrefix(collection: collection, token: id).utf8.count : nil
                let provisional = local[collection]?[id] == nil && accepted[collection]?[id] != nil
                let retained = versions.reconciled(with: rejected[collection]?[id], through: depth, retryAt: provisional ? now : nil)
                if let retained { rejected[collection, default: [:]][id] = retained }
            }
        }
        self.rejected = rejected
    }

    private static func plan(
        _ tree: BookmarkPartitions, forcing splits: Set<String>, records: Records,
        trusted: Records, rejected: inout Quarantine
    ) throws -> BookmarkPartitions.Plan {
        var outbound = records
        var staged = rejected
        for (collection, tokens) in rejected {
            for (id, versions) in tokens where trusted[collection]?[id] == nil {
                outbound[collection, default: [:]][id] = versions.latest
                let depth = tree.leafPrefix(collection: collection, token: id).utf8.count
                if depth > versions.latestDepth {
                    staged[collection]?[id]?.reject(versions.latest, depth: depth)
                }
            }
        }
        let plan = try tree.plan(for: outbound, forcing: splits)
        // A split causes a replan before any writes. Otherwise even a failed batch can leave staged copies.
        if plan.splits.isEmpty && !plan.uploads.isEmpty { rejected = staged }
        return plan
    }

    static func upload(_ local: Records, preserving rejected: Quarantine, matching existing: Records?) -> Records {
        var records = local
        for (collection, tokens) in rejected {
            for (id, versions) in tokens {
                if let existing {
                    guard let value = existing[collection]?[id], versions[value] != nil else { continue }
                    records[collection, default: [:]][id] = value
                } else {
                    records[collection, default: [:]][id] = versions.latest
                }
            }
        }
        return records
    }
}

nonisolated struct RejectedBookmarkVersions: Codable, Equatable {
    private struct Version: Codable, Equatable {
        private enum CodingKeys: String, CodingKey { case partitionDepth }

        let value: PlayerBookmark
        var depth: Int
        var eligible = false

        init(_ value: PlayerBookmark, depth: Int) {
            self.value = value
            self.depth = depth
        }

        init(from decoder: Decoder) throws {
            value = try PlayerBookmark(from: decoder)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            depth = try container.decodeIfPresent(Int.self, forKey: .partitionDepth) ?? 0
            guard (0...BookmarkPartitions.maximumDepth).contains(depth) else {
                throw BookmarkPartitions.Failure.invalidPartition
            }
        }

        func encode(to encoder: Encoder) throws {
            try value.encode(to: encoder)
            if depth > 0 {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(depth, forKey: .partitionDepth)
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case otherVersions, eligibleOnRetry }
    private var versions: [Version]

    var latest: PlayerBookmark { versions[0].value }
    var latestDepth: Int { versions[0].depth }
    var earliestUpdate: Date { versions.last?.value.updatedAt ?? latest.updatedAt }

    init(_ value: PlayerBookmark, depth: Int) {
        versions = [Version(value, depth: depth)]
    }

    subscript(_ value: PlayerBookmark) -> (depth: Int, eligible: Bool)? {
        versions.first { $0.value == value }.map { ($0.depth, $0.eligible) }
    }

    mutating func protectLocalEdit() {
        for index in versions.indices { versions[index].eligible = false }
    }

    mutating func reject(_ value: PlayerBookmark, depth: Int) {
        insert(Version(value, depth: depth))
    }

    func union(_ other: Self) -> Self {
        var result = self
        for version in other.versions { result.insert(version) }
        return result
    }

    private mutating func insert(_ version: Version) {
        if let index = versions.firstIndex(where: { $0.value == version.value }) {
            versions[index].depth = max(versions[index].depth, version.depth)
            if !version.eligible { versions[index].eligible = false }
        } else {
            versions.append(version)
            sort()
        }
    }

    func removing(_ value: PlayerBookmark) -> Self? {
        guard let index = versions.firstIndex(where: { $0.value == value }) else { return self }
        guard versions.count > 1 else { return nil }
        var remaining = self
        remaining.versions.remove(at: index)
        return remaining
    }

    func reconciled(with seen: Self?, through depth: Int?, retryAt date: Date?) -> Self? {
        var result = self
        if let depth { result.versions.removeAll { $0.depth <= depth } }
        if result.versions.isEmpty { return seen }
        if let date {
            for index in result.versions.indices {
                let timestamp = result.versions[index].value.updatedAt
                result.versions[index].eligible = PlayerSyncTimestampPolicy.isPlausible(timestamp, relativeTo: date)
            }
        }
        if let seen {
            result.versions.append(contentsOf: seen.versions)
            result.sort()
        }
        return result
    }

    private mutating func sort() {
        versions.sort { lhs, rhs in
            let a = lhs.value, b = rhs.value
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            if a.isDeleted != b.isDeleted { return !a.isDeleted }
            return a.bookmarkedAt < b.bookmarkedAt
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        versions = [try Version(from: decoder)]
        for other in try container.decodeIfPresent([Version].self, forKey: .otherVersions) ?? [] {
            reject(other.value, depth: other.depth)
        }
        if let eligible = try container.decodeIfPresent(Set<PlayerBookmark>.self, forKey: .eligibleOnRetry) {
            for index in versions.indices { versions[index].eligible = eligible.contains(versions[index].value) }
        }
    }

    func encode(to encoder: Encoder) throws {
        try versions[0].encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        if versions.count > 1 { try container.encode(Array(versions.dropFirst()), forKey: .otherVersions) }
        let eligible = versions.compactMap { $0.eligible ? $0.value : nil }
        if !eligible.isEmpty { try container.encode(eligible, forKey: .eligibleOnRetry) }
    }
}
