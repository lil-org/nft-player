#if os(macOS) || os(iOS) || os(visionOS) || os(tvOS)
import CloudKit
import Foundation

@MainActor
final class PlayerCloudRecords {
    private static let containerIdentifier = "iCloud.org.lil.nft-folder"
    static let recordType = "PlayerSyncState"
    static let schemaVersion = 1

    private static let schemaVersionField = "schemaVersion"
    private static let domainField = "domain"
    static let payloadDataField = "payloadData"
    private static let updatedAtField = "updatedAt"

    typealias RecordResults = [CKRecord.ID: Result<CKRecord, Error>]

    struct BatchFailure: Error {
        let cause: Error
    }

    struct Client {
        let accountStatus: @MainActor () async throws -> CKAccountStatus
        let fetch: @MainActor ([CKRecord.ID]) async throws -> RecordResults
        let save: @MainActor ([CKRecord]) async throws -> RecordResults
        var unchanged: (@MainActor ([CKRecord]) async throws -> Set<CKRecord.ID>)?
        var metadata: (@MainActor ([CKRecord.ID]) async throws -> RecordResults)?

        @MainActor
        static func live() -> Self {
            let container = CKContainer(identifier: PlayerCloudRecords.containerIdentifier)
            let database = container.privateCloudDatabase
            return Self(
                accountStatus: { try await container.accountStatus() },
                fetch: { try await database.records(for: $0) },
                save: { records in
                    try await database.modifyRecords(
                        saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false
                    ).saveResults
                },
                unchanged: { cached in
                    let versions = try await database.records(for: cached.map(\.recordID), desiredKeys: [])
                    return Set(cached.compactMap { previous in
                        guard let tag = previous.recordChangeTag,
                              case .success(let current) = versions[previous.recordID],
                              current.recordID == previous.recordID, current.recordChangeTag == tag else { return nil }
                        return previous.recordID
                    })
                },
                metadata: { try await database.records(for: $0, desiredKeys: []) }
            )
        }
    }

    private(set) lazy var client = Client.live()

    init(client: Client?) {
        if let client { self.client = client }
    }

    func fetch(_ ids: [CKRecord.ID], metadataOnly: Bool = false) async -> RecordResults {
        let operation = metadataOnly ? client.metadata ?? client.fetch : client.fetch
        return await batchResults(ids, id: \.self, operation: operation)
    }

    func save(_ records: [CKRecord]) async -> RecordResults {
        await batchResults(records, id: \.recordID, operation: client.save)
    }

    private func batchResults<Item>(
        _ items: [Item],
        id: (Item) -> CKRecord.ID,
        operation: @MainActor ([Item]) async throws -> RecordResults
    ) async -> RecordResults {
        guard !Task.isCancelled else { return [:] }
        var results: RecordResults
        do {
            results = try await operation(items)
        } catch {
            let ids = items.map(id)
            if let partial = (error as? CKError)?.partialErrorsByItemID {
                results = Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                    partial[id].map { (id, .failure($0)) }
                })
            } else {
                let isBatchFailure = ids.count > 1 && (error as? CKError)?.code != .limitExceeded
                let failure: Error = isBatchFailure ? BatchFailure(cause: error) : error
                results = Dictionary(uniqueKeysWithValues: ids.map { ($0, .failure(failure)) })
            }
        }

        guard !Task.isCancelled else { return [:] }
        guard items.count > 1 else { return results }
        let oversized = items.filter { item in
            guard case .failure(let error) = results[id(item)] else { return false }
            return (error as? CKError)?.code == .limitExceeded
        }
        guard !oversized.isEmpty else { return results }
        let middle = oversized.count / 2
        for half in [oversized.prefix(middle), oversized.dropFirst(middle)] where !half.isEmpty {
            let retried = await batchResults(Array(half), id: id, operation: operation)
            for item in half {
                let key = id(item)
                results[key] = retried[key]
            }
        }
        return results
    }

    func payload(_ record: CKRecord, for domain: PlayerSyncDomain, id: CKRecord.ID, version: Int) -> Data? {
        guard record.recordType == Self.recordType,
              record.recordID == id,
              record[Self.schemaVersionField] as? Int == version,
              record[Self.domainField] as? String == domain.key,
              record[Self.updatedAtField] is Date else { return nil }
        return record[Self.payloadDataField] as? Data
    }

    func setPayload(_ payload: Data, on record: CKRecord, for domain: PlayerSyncDomain, version: Int) -> CKRecord {
        record[Self.schemaVersionField] = NSNumber(value: version)
        record[Self.domainField] = domain.key as NSString
        record[Self.payloadDataField] = payload as NSData
        record[Self.updatedAtField] = Date() as NSDate
        return record
    }

    func recordID(for domain: PlayerSyncDomain) -> CKRecord.ID {
        CKRecord.ID(recordName: domain.cloudKitRecordName)
    }
}
#endif
