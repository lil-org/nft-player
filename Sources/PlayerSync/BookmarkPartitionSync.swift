#if os(macOS) || os(iOS) || os(visionOS) || os(tvOS)
import CloudKit
import Foundation
import os

@MainActor
final class BookmarkPartitionSync {
    private typealias Partitions = BookmarkPartitions

    private static let firstChildID = CKRecord.ID(recordName: Partitions.name(for: "0"))

    private let store: PlayerBookmarksStore
    private let records: PlayerCloudRecords
    private let bookmarkCache = NSCache<CKRecord.ID, CKRecord>()

    init(store: PlayerBookmarksStore, records: PlayerCloudRecords) {
        self.store = store
        self.records = records
        bookmarkCache.totalCostLimit = 16 * 1024 * 1024
    }

    var probeID: CKRecord.ID? {
        bookmarkCache.object(forKey: Self.firstChildID) == nil ? Self.firstChildID : nil
    }

    func discovery(probeID: CKRecord.ID?, fetched: PlayerCloudRecords.RecordResults) -> Discovery {
        guard let probeID else { return .cached }
        let discovery = Discovery(fetched[probeID])
        if let first = discovery.record, first.recordID == probeID { cacheBookmark(first) }
        return discovery
    }

    func resetCache() {
        bookmarkCache.removeAllObjects()
    }

    enum Discovery {
        case absent
        case cached
        case fetched(CKRecord)
        case failed(Error)

        init(_ response: Result<CKRecord, Error>?) {
            switch response {
            case .success(let child): self = .fetched(child)
            case .failure(let error) where (error as? CKError)?.code == .unknownItem: self = .absent
            case .failure(let error): self = .failed(error)
            case nil: self = .failed(Partitions.Failure.invalidPartition)
            }
        }

        var record: CKRecord? {
            if case .fetched(let child) = self { return child }
            return nil
        }

        fileprivate var mayHaveChildren: Bool {
            if case .absent = self { return false }
            return true
        }
    }

    struct Tree {
        fileprivate var contents = BookmarkPartitions()
        fileprivate var records = [String: CKRecord]()
        fileprivate var uncheckedLeaves = Set<String>()

        init(root: CKRecord?, firstChild: CKRecord? = nil) {
            records[Partitions.root] = root
            records["0"] = firstChild
        }
    }

    private func rootPayload(_ root: CKRecord, version: Int) -> Data? {
        records.payload(root, for: .bookmarks, id: records.recordID(for: .bookmarks), version: version)
    }

    enum RootAction {
        case skip
        case upload
        case partitioned(Tree)
    }

    func prepareRoot(
        _ root: CKRecord?, discovery: Discovery, isRetry: Bool, didChange: inout Bool
    ) async throws -> RootAction {
        if let root, isPublishedTree(root) {
            return .partitioned(Tree(root: root, firstChild: isRetry ? nil : discovery.record))
        }
        let data = root.flatMap { rootPayload($0, version: PlayerCloudRecords.schemaVersion) }
        if root != nil, data == nil {
            playerICloudSyncLogger.warning("Skipping incompatible bookmark CloudKit record")
            return .skip
        }
        guard let merge = try await mergeRoot(data, discovery: discovery) else { return .skip }
        if merge.didChangeLocalValue { didChange = true }
        if let tree = try await prepareSplit(root, discovery: discovery) { return .partitioned(tree) }
        return root == nil || merge.shouldMirrorLocalValue ? .upload : .skip
    }

    func shouldSplitRejectedRoot(_ record: CKRecord) async -> Bool {
        guard let payload = record[PlayerCloudRecords.payloadDataField] as? Data,
              let entries = try? await Partitions.decode(payload, at: Partitions.root) else { return false }
        return Partitions.canSplit(entries)
    }

    private func isPublishedTree(_ root: CKRecord) -> Bool {
        rootPayload(root, version: Partitions.schemaVersion) == Partitions.branch
    }

    private func mergeRoot(_ data: Data?, discovery: Discovery) async throws -> PlayerSyncMergeResult? {
        guard let data else { return .ignored }
        do {
            let partial = discovery.mayHaveChildren || data.count > Partitions.payloadLimit
            return try await store.mergeCloudBookmarksData(data, preservingUnseen: partial)
        } catch is DecodingError {
            playerICloudSyncLogger.warning("Skipping undecodable bookmark record")
            return nil
        }
    }

    private func prepareSplit(_ root: CKRecord?, discovery: Discovery) async throws -> Tree? {
        let oversized = ((root?[PlayerCloudRecords.payloadDataField] as? Data)?.count ?? 0) > Partitions.payloadLimit
        guard oversized || discovery.mayHaveChildren else { return nil }
        let tree = Tree(root: root, firstChild: discovery.record)
        if oversized { return tree }
        if case .failed(let error) = discovery { throw error }
        return try await recoverSplit(Partitions.root, in: tree)
    }

    private func recoverSplit(_ prefix: String, in tree: Tree) async throws -> Tree? {
        var recovered = tree
        do {
            try await expand([prefix], fillingMissing: false, tree: &recovered)
            return recovered
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    private struct SplitRequired: Error {
        let prefix: String
    }

    func syncTree(_ initial: Tree, didChange: inout Bool) async throws {
        var tree = initial
        var splits = Set<String>()
        var retriedConflict = false
        while true {
            do {
                return try await reconcileBookmarks(&tree, forcing: splits, didChange: &didChange)
            } catch let error as CKError where error.code == .serverRecordChanged && !retriedConflict {
                retriedConflict = true
            } catch let failure as SplitRequired {
                guard splits.insert(failure.prefix).inserted else { throw Partitions.Failure.indivisibleRecord }
            }
            let id = records.recordID(for: .bookmarks)
            let fetched = await records.fetch([id])
            guard let response = fetched[id] else { throw Partitions.Failure.invalidPartition }
            let previousRoot = tree.records[Partitions.root]
            if case .failure(let error) = response, (error as? CKError)?.code == .unknownItem,
               previousRoot?.recordChangeTag == nil {
                tree = Tree(root: previousRoot)
            } else {
                let root = try response.get()
                if !isPublishedTree(root) {
                    guard let data = rootPayload(root, version: PlayerCloudRecords.schemaVersion),
                          let merge = try await mergeRoot(data, discovery: .cached) else {
                        throw Partitions.Failure.invalidPartition
                    }
                    didChange = didChange || merge.didChangeLocalValue
                }
                tree = Tree(root: root)
            }
        }
    }

    private func reconcileBookmarks(
        _ tree: inout Tree, forcing splits: Set<String>, didChange: inout Bool
    ) async throws {
        let root = tree.records[Partitions.root]
        let legacy = root.flatMap { rootPayload($0, version: PlayerCloudRecords.schemaVersion) }
        if let legacy {
            tree.contents.leaves[Partitions.root] = try await Partitions.decode(legacy, at: Partitions.root)
        }
        if tree.contents.branches.isEmpty {
            try await expand([Partitions.root], fillingMissing: root == nil || legacy != nil, tree: &tree)
        }
        while true {
            do {
                try await discoverSplits(in: &tree)
            } catch {
                let merge = try await store.mergeReadablePartitions(tree.contents)
                didChange = didChange || merge.didChangeLocalValue
                throw error
            }
            let pending = tree.contents.branches.filter {
                tree.records[$0]?[PlayerCloudRecords.payloadDataField] as? Data != Partitions.branch
            }
            let plan = try await store.partitionPlan(
                tree.contents, forcing: splits, preservingUnseen: !tree.contents.incompleteSplits.isEmpty,
                unpublished: pending
            )
            didChange = didChange || plan.didChange
            if !plan.splits.isEmpty {
                try await expand(plan.splits, fillingMissing: true, tree: &tree)
                continue
            }
            if !plan.uploads.isEmpty || !pending.isEmpty { didChange = true }
            // A new intermediate node has no prior leaf through which to discover its children.
            let newParents = pending.filter { !$0.isEmpty && tree.records[$0] == nil }
            let intents = Dictionary(uniqueKeysWithValues: newParents.map { ($0, Partitions.staging) })
            try await writeBookmarks(intents, updating: &tree.records)
            try await writeBookmarks(plan.uploads, updating: &tree.records)
            // Keep each prior leaf readable until every child has been committed.
            for (_, branches) in Dictionary(grouping: pending, by: \.count).sorted(by: { $0.key > $1.key }) {
                let markers = Dictionary(uniqueKeysWithValues: branches.map { ($0, Partitions.branch) })
                try await writeBookmarks(markers, updating: &tree.records)
            }
            try await store.confirmPublished(plan.versionsToConfirm)
            return
        }
    }

    private func discoverSplits(in tree: inout Tree) async throws {
        // A leaf's change tag does not change when only its descendants have been saved.
        while !tree.uncheckedLeaves.isEmpty {
            let leaves = tree.uncheckedLeaves.sorted()
            tree.uncheckedLeaves.removeAll(keepingCapacity: true)
            for start in stride(from: 0, to: leaves.count, by: 128) {
                let batch = leaves[start...].prefix(128)
                let ids = batch.map { CKRecord.ID(recordName: Partitions.name(for: $0 + "0")) }
                let metadata = await records.fetch(ids, metadataOnly: true)
                for (prefix, id) in zip(batch, ids) {
                    guard let response = metadata[id] else { throw Partitions.Failure.invalidPartition }
                    if case .failure(let error) = response, (error as? CKError)?.code == .unknownItem { continue }
                    guard try response.get().recordID == id else { throw Partitions.Failure.invalidPartition }
                    if let recovered = try await recoverSplit(prefix, in: tree) {
                        tree = recovered
                    } else {
                        tree.contents.incompleteSplits.insert(prefix)
                    }
                }
            }
        }
    }

    private func expand(_ prefixes: Set<String>, fillingMissing: Bool, tree: inout Tree) async throws {
        var frontier = prefixes
        var writable = fillingMissing ? prefixes : []
        while !frontier.isEmpty {
            tree.contents.branches.formUnion(frontier)
            let children = try frontier.sorted().flatMap(Partitions.children)
            frontier.removeAll()
            for start in stride(from: 0, to: children.count, by: 128) {
                let batch = children[start...].prefix(128)
                let ids = batch.map { CKRecord.ID(recordName: Partitions.name(for: $0)) }
                let fetched = await fetchBookmarks(ids, firstChild: tree.records["0"])
                for (prefix, id) in zip(batch, ids) {
                    guard let response = fetched[id] else { throw Partitions.Failure.invalidPartition }
                    if case .failure(let error) = response, (error as? CKError)?.code == .unknownItem,
                       writable.contains(String(prefix.dropLast())) {
                        continue
                    }
                    let record = try response.get()
                    guard let data = records.payload(
                        record, for: .bookmarks, id: id, version: Partitions.schemaVersion
                    ) else {
                        throw Partitions.Failure.invalidPartition
                    }
                    tree.records[prefix] = record
                    if data == Partitions.branch || data == Partitions.staging {
                        if data == Partitions.staging, writable.contains(String(prefix.dropLast())) { writable.insert(prefix) }
                        frontier.insert(prefix)
                    } else {
                        tree.contents.leaves[prefix] = try await Partitions.decode(data, at: prefix)
                        if Partitions.canHaveChildren(prefix) { tree.uncheckedLeaves.insert(prefix) }
                    }
                }
            }
        }
    }

    private func fetchBookmarks(
        _ ids: [CKRecord.ID], firstChild: CKRecord?
    ) async -> PlayerCloudRecords.RecordResults {
        var results = PlayerCloudRecords.RecordResults()
        if let firstChild, ids.contains(Self.firstChildID) {
            results[Self.firstChildID] = .success(firstChild)
        }
        let cached = ids.compactMap { results[$0] == nil ? bookmarkCache.object(forKey: $0) : nil }
        if let unchanged = records.client.unchanged, !cached.isEmpty,
           let matches = try? await unchanged(cached), !Task.isCancelled {
            for record in cached where matches.contains(record.recordID) {
                results[record.recordID] = .success(record)
            }
        }
        let missing = ids.filter { results[$0] == nil }
        for start in stride(from: 0, to: missing.count, by: 8) {
            let batch = Array(missing[start...].prefix(8))
            let fetched = await records.fetch(batch)
            for id in batch {
                results[id] = fetched[id]
                if case .success(let record) = fetched[id] { cacheBookmark(record) }
            }
        }
        return results
    }

    private func cacheBookmark(_ record: CKRecord) {
        guard !Task.isCancelled, records.client.unchanged != nil,
              let data = record[PlayerCloudRecords.payloadDataField] as? Data else { return }
        bookmarkCache.setObject(record, forKey: record.recordID, cost: data.count)
    }

    private func writeBookmarks(_ changes: [String: Data], updating versions: inout [String: CKRecord]) async throws {
        let ordered = changes.sorted { $0.key < $1.key }
        for start in stride(from: 0, to: ordered.count, by: 8) {
            let batch = ordered[start...].prefix(8)
            let batchRecords = batch.map { prefix, data in
                let id = CKRecord.ID(recordName: Partitions.name(for: prefix))
                let record = versions[prefix]?.copy() as? CKRecord
                    ?? CKRecord(recordType: PlayerCloudRecords.recordType, recordID: id)
                return records.setPayload(data, on: record, for: .bookmarks, version: Partitions.schemaVersion)
            }
            let saved = await records.save(batchRecords)
            for ((prefix, data), record) in zip(batch, batchRecords) {
                guard let response = saved[record.recordID] else { throw Partitions.Failure.invalidPartition }
                if case .failure(let error) = response, (error as? CKError)?.code == .limitExceeded,
                   data != Partitions.branch, data != Partitions.staging {
                    throw SplitRequired(prefix: prefix)
                }
                let committed = try response.get()
                guard committed.recordID == record.recordID else { throw Partitions.Failure.invalidPartition }
                versions[prefix] = committed
                cacheBookmark(committed)
            }
        }
    }
}
#endif
