import Darwin
import Foundation

private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

struct CatalogOutput {
    let url: URL
    fileprivate let identity: FileIdentity?
    private let hasHardLinks: Bool

    init(_ destination: URL, protecting inputs: [URL] = [], allowDanglingLink: Bool = true) throws {
        var path = destination.path
        var visited = Set<FileIdentity>()
        while true {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard allowDanglingLink || visited.isEmpty else {
                    throw CatalogError("Output already exists as a dangling symbolic link.")
                }
                identity = nil
                hasHardLinks = false
                break
            }
            if info.st_mode & S_IFMT == S_IFREG {
                identity = FileIdentity(info)
                for input in inputs {
                    var source = stat()
                    guard stat(input.path, &source) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    if FileIdentity(source) == identity {
                        throw CatalogError("\(destination.lastPathComponent) points to input file \(input.lastPathComponent).")
                    }
                }
                hasHardLinks = info.st_nlink > 1
                break
            }
            guard info.st_mode & S_IFMT == S_IFLNK else { throw CatalogError("Expected a regular file at \(path).") }
            guard visited.insert(FileIdentity(info)).inserted else { throw POSIXError(.ELOOP) }
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
            guard !target.hasSuffix("/") else { throw POSIXError(.EISDIR) }
            path = target.hasPrefix("/") ? target : (path as NSString).deletingLastPathComponent + "/" + target
        }
        url = URL(fileURLWithPath: path)
    }

    func write(_ data: Data) throws {
        guard hasHardLinks else { return try data.write(to: url, options: .atomic) }
        // Atomic replacement would detach this path from the other names for the same inode.
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
    }
}

private final class StagedFiles {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var pending = [(source: URL, destination: URL)]()
    var count: Int { pending.count }

    func stage(_ data: Data, to destination: URL) throws {
        if pending.isEmpty {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let source = directory.appendingPathComponent(String(pending.count))
        pending.append((source, destination))
        try data.write(to: source)
    }

    func publish(overwrite: Bool) throws {
        for (source, destination) in pending {
            try autoreleasepool {
                let data = try Data(contentsOf: source, options: .mappedIfSafe)
                if overwrite {
                    try CatalogOutput(destination).write(data)
                } else {
                    try data.write(to: destination, options: .withoutOverwriting)
                }
            }
        }
    }

    deinit {
        if !pending.isEmpty { try? FileManager.default.removeItem(at: directory) }
    }
}

struct MetadataResult: Encodable {
    var collections = 0
    var tokens = 0
    var updated = 0
}

func updateMetadata(itemsPath: URL, directory: URL, check: Bool) throws -> MetadataResult {
    let original = try Data(contentsOf: itemsPath)
    let entries = try catalogRecords(from: original)
    var records = entries.map(\.record)
    let staged = StagedFiles()
    var result = MetadataResult()
    var changed = IndexSet()
    var catalogChanged = false
    var groups = [(file: URL, indices: [Int])]()
    var groupByFile = [FileIdentity: Int]()
    for (index, item) in entries.enumerated() {
        guard item.requiresManifest else {
            if item.hasMetadata {
                for key in ManifestMetadata.fields { records[index][key] = nil }
                changed.insert(index)
                catalogChanged = true
            }
            continue
        }
        let file = directory.appendingPathComponent(item.slug + ".json")
        guard let identity = try CatalogOutput(file).identity else {
            throw CatalogError("\(item.slug): cannot read token manifest \(file.path).")
        }
        if let group = groupByFile[identity] {
            groups[group].indices.append(index)
        } else {
            groupByFile[identity] = groups.count
            groups.append((file, [index]))
        }
    }

    for (file, indices) in groups {
        try autoreleasepool {
            let first = entries[indices[0]]
            let source: Data
            do {
                source = try Data(contentsOf: file)
            } catch {
                throw CatalogError("\(first.slug): cannot read token manifest \(file.path): \(error.localizedDescription)")
            }
            var expected: Data?
            for index in indices {
                let item = entries[index]
                let (metadata, canonical) = try item.process(source)
                if let expected, expected != canonical {
                    throw CatalogError("\(first.slug) and \(item.slug) share a manifest but require different contents.")
                }
                expected = canonical
                result.collections += 1
                result.tokens += metadata.count
                if !metadata.matches(item.record) {
                    metadata.apply(to: &records[index])
                    changed.insert(index)
                    catalogChanged = true
                }
            }
            if let expected, source != expected {
                for index in indices { changed.insert(index) }
                if !check { try staged.stage(expected, to: file) }
            }
        }
    }
    if check, !changed.isEmpty {
        let slugs = changed.map { entries[$0].slug }
        throw CatalogError("Generated token manifests or metadata are out of date. Run player-catalog update --manifest-directory <directory>.\n" + slugs.joined(separator: "\n"))
    }
    if catalogChanged { try staged.stage(updatedCatalog(records, original: original), to: itemsPath) }
    try staged.publish(overwrite: true)
    result.updated = changed.count
    return result
}

struct ImportResult: Encodable {
    let manifests: Int
    let tokens: Int
    let written: Int
}

func importManifests(input: URL, output: URL) throws -> ImportResult {
    guard input.resolvingSymlinksInPath().path != output.resolvingSymlinksInPath().path else {
        throw CatalogError("Input and output directories must be different.")
    }
    let files = try FileManager.default.contentsOfDirectory(
        at: input, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
    ).filter { $0.lastPathComponent.hasSuffix(".json") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !files.isEmpty else { throw CatalogError("Input directory contains no JSON manifests.") }
    let staged = StagedFiles()
    var count = 0
    for file in files {
        do {
            try autoreleasepool {
                let properties = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard properties.isRegularFile == true, properties.isSymbolicLink != true else {
                    throw CatalogError("expected a regular JSON file.")
                }
                let manifest = try TokenManifest(data: Data(contentsOf: file), allowLegacy: true)
                let canonical = try manifest.canonicalData()
                count += manifest.tokens.items.count
                let destination = output.appendingPathComponent(file.lastPathComponent)
                let existing = try CatalogOutput(destination, allowDanglingLink: false)
                if existing.identity == nil {
                    try staged.stage(canonical, to: destination)
                } else if try Data(contentsOf: existing.url) != canonical {
                    throw CatalogError("output already exists with different content.")
                }
            }
        } catch {
            throw CatalogError("\(file.lastPathComponent): \(error)")
        }
    }
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try staged.publish(overwrite: false)
    return ImportResult(manifests: files.count, tokens: count, written: staged.count)
}
