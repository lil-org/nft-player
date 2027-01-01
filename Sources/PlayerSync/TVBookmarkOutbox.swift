import Foundation

nonisolated struct TVBookmarkOutbox {
    typealias Contents = BookmarkStorage.Contents
    typealias Target = BookmarkStorage.Target
    typealias Marker = TVBookmarkRecovery.Marker

    private var edits = BookmarkStorage.Records()
    private var protected = BookmarkStorage.Quarantine()

    init(_ contents: Contents, edit: (Target, BookmarkStorage.Entry)?) throws {
        for key in contents.pending where key != edit?.0 { try set(key, contents[key]) }
        if let (key, entry) = edit { try set(key, entry) }
    }

    private mutating func set(_ key: Target, _ entry: BookmarkStorage.Entry) throws {
        guard let bookmark = entry.bookmark else { throw CocoaError(.fileReadCorruptFile) }
        edits[key.collectionId, default: [:]][key.tokenId] = bookmark
        if let rejected = entry.rejected {
            protected[key.collectionId, default: [:]][key.tokenId] = rejected
        }
    }

    private var count: Int { edits.values.reduce(0) { $0 + $1.count } }

    func encode(into marker: inout Marker) throws {
        let encoder = JSONEncoder()
        guard let records = TVBookmarkRecovery.packed(try encoder.encode(edits)),
              let matches = TVBookmarkRecovery.packed(try encoder.encode(protected)) else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        marker["outbox"] = count
        marker["edits"] = records
        marker["protected"] = matches
    }

    init(_ marker: Marker) throws {
        let decoder = JSONDecoder()
        edits = try decoder.decode(BookmarkStorage.Records.self, from: LegacyBookmarks.unpack(marker["edits"]))
        protected = try decoder.decode(BookmarkStorage.Quarantine.self, from: LegacyBookmarks.unpack(marker["protected"]))
        guard marker["outbox"] as? Int == count else { throw CocoaError(.fileReadCorruptFile) }
        for (collection, tokens) in protected {
            guard tokens.keys.allSatisfy({ edits[collection]?[$0] != nil }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    func apply(to contents: inout Contents) {
        for (collection, tokens) in edits {
            for (id, value) in tokens {
                let key = Target(collectionId: collection, tokenId: id)
                contents[key] = .init(bookmark: value, rejected: protected[collection]?[id], pending: true)
            }
        }
    }

    func removeFromHistory(_ contents: inout Contents) {
        for (collection, tokens) in edits {
            for id in tokens.keys {
                contents.local[collection]?[id] = nil
                contents.rejected[collection]?[id] = nil
            }
            if contents.local[collection]?.isEmpty == true { contents.local[collection] = nil }
            if contents.rejected[collection]?.isEmpty == true { contents.rejected[collection] = nil }
        }
    }
}
