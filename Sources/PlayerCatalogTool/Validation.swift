import Foundation
import PlayerCatalog

func validateCatalog(
    directory: URL, shipping: Bool = false, manifestDirectory: URL? = nil
) throws -> CatalogSnapshot {
    let items = try CatalogJSON(contentsOf: directory.appendingPathComponent("items.json"))
    let artists = try CatalogJSON(contentsOf: directory.appendingPathComponent("artists.json"))
    let snapshot = CatalogSnapshot(items: items.data, artists: artists.data)
    guard snapshot.issues.isEmpty else {
        throw CatalogError(snapshot.issues.map(\.description).joined(separator: "\n"))
    }
    let data = try generateWidgetResources(directory: directory, check: true, catalog: items)
    let widget = WidgetCollection.catalog(from: data)
    var issues = widget.issues
    let selection = "widget-eligible-collections.json"
    var eligible = [String: WidgetCollection]()
    for entry in widget.collections {
        guard let item = snapshot.collection(id: entry.id), item.playback == entry.playback else {
            issues.append(CatalogIssue(selection, "Playback mode for '\(entry.resourceName)' differs from the app."))
            continue
        }
        guard !item.isDownloadableCollection || item.tokenCount != 0 else {
            issues.append(CatalogIssue(selection, "Collection '\(entry.resourceName)' has no playable tokens."))
            continue
        }
        eligible[entry.id] = entry
    }
    let platforms: [CollectionPlatformAvailability.Platform] = [.iOS, .macOS, .visionOS]
    let empty = platforms.filter { platform in
        !eligible.values.contains { $0.isAvailable(on: platform) }
    }
    if !empty.isEmpty {
        issues.append(CatalogIssue(selection, "No nonempty widget collection available on \(platformNames(empty))."))
    }
    for builtIn in WidgetCollection.BuiltIn.allCases {
        let id = builtIn.rawValue
        let item = snapshot.collection(id: id)
        guard shipping || item != nil else { continue }
        let selected = eligible[id]
        let missing = platforms.filter { selected?.isAvailable(on: $0) != true }
        if !missing.isEmpty {
            issues.append(CatalogIssue(
                selection, "Required widget collection '\(item?.internalSlug ?? id)' (\(builtIn)) unavailable on \(platformNames(missing))."
            ))
        }
    }
    guard issues.isEmpty else {
        throw CatalogError(issues.map(\.description).joined(separator: "\n"))
    }
    if let manifestDirectory {
        for item in snapshot.collections where item.manifestTokenCount != nil {
            let widget = eligible[item.id]
            guard widget != nil || !item.isDownloadableCollection else { continue }
            try autoreleasepool { try validateManifest(item, widget: widget, directory: manifestDirectory) }
        }
    }
    return snapshot
}

private func platformNames(_ platforms: [CollectionPlatformAvailability.Platform]) -> String {
    platforms.map { String(describing: $0) }.joined(separator: ", ")
}

private func validateManifest(_ collection: CatalogCollection, widget: WidgetCollection?, directory: URL) throws {
    let file = directory.appendingPathComponent(collection.resourceName + ".json")
    let media: CompactTokenManifest.Media
    do {
        media = try TokenManifest.media(from: Data(contentsOf: file))
        guard media.count == collection.manifestTokenCount else {
            throw CatalogIssue("count", "Manifest count does not match the catalog.")
        }
        try media.validateGenerativePlayback(collection.playback)
    } catch {
        throw CatalogIssue(file.lastPathComponent, CatalogIssue(decoding: error).description)
    }
    if let widget, media.randomStaticImageReference(collection: widget) == nil {
        throw CatalogIssue(file.lastPathComponent, "No playable token has a usable widget preview.")
    }
}
