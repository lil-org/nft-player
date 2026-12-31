#if os(macOS) || os(iOS) || os(visionOS) || os(tvOS)
import CloudKit
import Foundation
import os

let playerICloudSyncLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "org.lil.nft-player",
    category: "PlayerICloudSync"
)

@MainActor
final class PlayerCloudSyncEngine {
    private typealias Snapshot = (domain: PlayerSyncDomain, record: CKRecord?)

    let progressStore: PlayerViewingProgressStore
    let bookmarksStore: PlayerBookmarksStore
    private let records: PlayerCloudRecords
    private let partitions: BookmarkPartitionSync
    private let logRecordFailure: @MainActor (String) -> Void

    init(
        progressStore: PlayerViewingProgressStore,
        bookmarksStore: PlayerBookmarksStore,
        client: PlayerCloudRecords.Client?,
        logRecordFailure: @escaping @MainActor (String) -> Void
    ) {
        self.progressStore = progressStore
        self.bookmarksStore = bookmarksStore
        self.logRecordFailure = logRecordFailure
        records = PlayerCloudRecords(client: client)
        partitions = BookmarkPartitionSync(store: bookmarksStore, records: records)
    }

    func resetCache() {
        partitions.resetCache()
    }

    struct SyncResult {
        var failedDomains = Set<PlayerSyncDomain>()
        var didChange = false
        var pausePolling = false
    }

    func syncDomains(_ domains: Set<PlayerSyncDomain>) async -> SyncResult {
        guard !domains.isEmpty else { return SyncResult() }
        var result = SyncResult()
        if domains.contains(.bookmarks) {
            do {
                try await bookmarksStore.prepareForSync()
            } catch {
                guard !Task.isCancelled else { return SyncResult() }
                result.failedDomains.insert(.bookmarks)
                logRecordFailure("Failed to load local bookmarks (\((error as NSError).code))")
            }
        }
        guard !Task.isCancelled else { return SyncResult() }
        do {
            let status = try await records.client.accountStatus()
            guard status == .available else {
                logUnavailableAccountStatus(status)
                let pause = status == .noAccount || status == .restricted
                return SyncResult(failedDomains: pause ? [] : domains, pausePolling: pause)
            }
        } catch {
            playerICloudSyncLogger.warning("CloudKit account check failed: \(error.localizedDescription, privacy: .public)")
            return SyncResult(failedDomains: domains)
        }

        let requested = PlayerSyncDomain.allCases.filter { domains.contains($0) && !result.failedDomains.contains($0) }
        guard !requested.isEmpty else { return result }
        let ids = requested.map(records.recordID(for:))
        // A completed split always has child zero, even if publication of its root failed.
        let probeID = requested.contains(.bookmarks) ? partitions.probeID : nil
        let fetched = await records.fetch(probeID.map { ids + [$0] } ?? ids)
        guard !Task.isCancelled else { return SyncResult() }
        let discovery = partitions.discovery(probeID: probeID, fetched: fetched)

        func fail(_ domain: PlayerSyncDomain, operation: String, response: Result<CKRecord, Error>?) {
            result.failedDomains.insert(domain)
            let reason: String
            if case .failure(let error) = response {
                let cause = ((error as? PlayerCloudRecords.BatchFailure)?.cause ?? error) as NSError
                reason = "\(cause.domain) code \(cause.code)"
            } else {
                reason = "missing result"
            }
            logRecordFailure("CloudKit \(operation) failed for \(domain.logLabel) (\(reason))")
        }

        var snapshots = [Snapshot]()
        for (domain, id) in zip(requested, ids) {
            let response = fetched[id]
            switch response {
            case .success(let record):
                snapshots.append((domain, record))
            case .failure(let error) where (error as? CKError)?.code == .unknownItem:
                snapshots.append((domain, nil))
            default:
                fail(domain, operation: "fetch", response: response)
            }
        }

        var tree: BookmarkPartitionSync.Tree?
        for attempt in 0...1 {
            guard !Task.isCancelled else { return result }
            let viewing = await mergeViewingRecords(in: snapshots)
            for case let .success(merge) in viewing.values where merge.didChangeLocalValue {
                result.didChange = true
            }
            var uploads: [(domain: PlayerSyncDomain, record: CKRecord)] = []
            for (domain, existing) in snapshots {
                guard !Task.isCancelled else { return result }
                do {
                    if domain == .bookmarks {
                        switch try await partitions.prepareRoot(
                            existing, discovery: discovery, isRetry: attempt > 0, didChange: &result.didChange
                        ) {
                        case .skip: continue
                        case .partitioned(let prepared):
                            tree = prepared
                            continue
                        case .upload: break
                        }
                    } else {
                        guard let merge = try viewing[domain]?.get() else { continue }
                        guard existing == nil || merge.shouldMirrorLocalValue else { continue }
                    }
                    guard let record = try await cloudRecord(for: domain, replacing: existing) else { continue }
                    if domain == .bookmarks,
                       let data = record[PlayerCloudRecords.payloadDataField] as? Data,
                       data.count > BookmarkPartitions.payloadLimit {
                        tree = BookmarkPartitionSync.Tree(root: record)
                    } else {
                        uploads.append((domain, record))
                    }
                } catch {
                    if !Task.isCancelled { fail(domain, operation: "prepare", response: .failure(error)) }
                }
            }
            guard !uploads.isEmpty else { break }
            result.didChange = true
            let saved = await records.save(uploads.map(\.record))
            guard !Task.isCancelled else { return result }
            snapshots.removeAll(keepingCapacity: true)
            for (domain, record) in uploads {
                let response = saved[record.recordID]
                if case .success = response {
                    if domain == .bookmarks, let data = record[PlayerCloudRecords.payloadDataField] as? Data {
                        do {
                            try await bookmarksStore.confirmPublished(data)
                        } catch {
                            fail(domain, operation: "confirm", response: .failure(error))
                        }
                    }
                    continue
                }
                if domain == .bookmarks, case .failure(let error) = response,
                   (error as? CKError)?.code == .limitExceeded,
                   await partitions.shouldSplitRejectedRoot(record) {
                    tree = BookmarkPartitionSync.Tree(root: record)
                } else if attempt == 0, case .failure(let error) = response,
                   let conflict = error as? CKError, conflict.code == .serverRecordChanged,
                   let server = conflict.serverRecord {
                    snapshots.append((domain, server))
                } else {
                    fail(domain, operation: attempt == 0 ? "save" : "save retry", response: response)
                }
            }
            if snapshots.isEmpty { break }
        }

        if let tree, !Task.isCancelled {
            do {
                try await partitions.syncTree(tree, didChange: &result.didChange)
            } catch {
                if !Task.isCancelled {
                    fail(.bookmarks, operation: "partition sync", response: .failure(error))
                }
            }
        }
        return result
    }

    private func payload(_ record: CKRecord, for domain: PlayerSyncDomain) -> Data? {
        let data = records.payload(
            record, for: domain, id: records.recordID(for: domain), version: PlayerCloudRecords.schemaVersion
        )
        if data == nil {
            playerICloudSyncLogger.warning("Skipping incompatible \(domain.logLabel, privacy: .public) CloudKit record")
        }
        return data
    }

    private func mergeViewingRecords(
        in snapshots: [Snapshot]
    ) async -> [PlayerSyncDomain: Result<PlayerSyncMergeResult, Error>] {
        var incoming = [PlayerViewingProgressStore.RemoteRecord]()
        for (domain, record) in snapshots where domain != .bookmarks {
            let data = record.flatMap { payload($0, for: domain) }
            guard record == nil || data != nil else { continue }
            incoming.append(domain == .viewingProgress ? .progress(data) : .continueViewing(data))
        }
        guard !incoming.isEmpty else { return [:] }
        return await progressStore.mergeViewingBatch(incoming)
    }

    private func cloudRecord(
        for domain: PlayerSyncDomain,
        replacing existingRecord: CKRecord?
    ) async throws -> CKRecord? {
        let remote = existingRecord?[PlayerCloudRecords.payloadDataField] as? Data
        let payload: Data?
        switch domain {
        case .viewingProgress:
            payload = try await progressStore.cloudProgressData(ifDifferentFrom: remote)
        case .continueViewingState:
            payload = try await progressStore.cloudContinueViewingStateData(ifDifferentFrom: remote)
        case .bookmarks:
            payload = try await bookmarksStore.cloudBookmarksData(ifDifferentFrom: remote)
        }
        guard let payload else { return nil }
        let record = existingRecord ?? CKRecord(
            recordType: PlayerCloudRecords.recordType,
            recordID: records.recordID(for: domain)
        )
        return records.setPayload(payload, on: record, for: domain, version: PlayerCloudRecords.schemaVersion)
    }

    private func logUnavailableAccountStatus(_ status: CKAccountStatus) {
        switch status {
        case .available:
            break
        case .couldNotDetermine:
            playerICloudSyncLogger.info("Skipping CloudKit sync because account status could not be determined")
        case .noAccount:
            playerICloudSyncLogger.info("Skipping CloudKit sync because no iCloud account is available")
        case .restricted:
            playerICloudSyncLogger.info("Skipping CloudKit sync because the iCloud account is restricted")
        case .temporarilyUnavailable:
            playerICloudSyncLogger.info("Skipping CloudKit sync because the iCloud account is temporarily unavailable")
        @unknown default:
            playerICloudSyncLogger.info("Skipping CloudKit sync because the iCloud account status is unknown")
        }
    }
}

private extension CKError {

    var serverRecord: CKRecord? {
        userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord
    }
}
#endif
