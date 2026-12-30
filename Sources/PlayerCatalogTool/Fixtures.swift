import Foundation

struct FixtureDescriptor: Encodable {
    let slug: String
    let filename: String
    let url: String
    let count: Int
    var cached: Bool?
}

private func readFixture(_ file: URL) throws -> Data? {
    do {
        return try Data(contentsOf: file)
    } catch CocoaError.fileReadNoSuchFile {
        return nil
    }
}

private func prepareFixture(
    _ item: CatalogEntry, destination: URL, seed: URL?, seedOnly: Bool
) throws -> Bool {
    let staged = try seed.flatMap(readFixture)
    if seedOnly, staged == nil { return false }
    let cached = try readFixture(destination)
    if seedOnly, cached == staged { return false }
    if let cached, (try? item.validateFixture(cached)) != nil { return true }
    guard let seed, let staged, staged != cached, (try? item.validateFixture(staged)) != nil else { return false }
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try staged.write(to: destination, options: .atomic)
    try FileManager.default.removeItem(at: seed)
    return true
}

func fixtures(
    catalog: Data, directory: URL?, staging: URL?, seedOnly: Bool, download: URL?
) throws -> [FixtureDescriptor] {
    let records = try catalogRecords(from: catalog)
    if let download {
        guard records.count == 1 else { throw CatalogError("Expected one catalog entry per download.") }
        try records[0].validateFixture(Data(contentsOf: download))
        return []
    }
    let descriptors = try records.compactMap { item -> (CatalogEntry, FixtureDescriptor)? in
        guard item.requiresManifest else {
            if item.hasMetadata { throw CatalogError("\(item.slug): unexpected manifest metadata.") }
            return nil
        }
        guard let count = item.manifestCount, TokenManifest.supportedCounts.contains(count) else {
            throw CatalogError("\(item.slug): invalid manifestTokenCount.")
        }
        let filename = item.slug + ".json"
        return (item, FixtureDescriptor(
            slug: item.slug, filename: filename, url: "https://cdn.lil.org/player/collections/" + filename, count: count
        ))
    }
    return try descriptors.map { item, descriptor in
        try autoreleasepool {
            var descriptor = descriptor
            if let directory {
                descriptor.cached = try prepareFixture(
                    item, destination: directory.appendingPathComponent(descriptor.filename),
                    seed: staging?.appendingPathComponent(descriptor.filename), seedOnly: seedOnly
                )
            }
            return descriptor
        }
    }
}
