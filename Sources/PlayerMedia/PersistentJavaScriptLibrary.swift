import Foundation
import PlayerCatalog

public nonisolated enum PersistentJavaScriptLibrary {
    public enum Failure: Error, Equatable {
        case overlappingReferences
    }

    public enum ReferenceFormat: CaseIterable, Sendable {
        case inline, escapedInline, dataURL
    }

    public static let all = CatalogJavaScriptLibrary.all.map { PersistentArtworkDependency($0.pin) }

    public static let hypertypeReference = "nft-player-dependency:hypertype:" + PersistentArtworkDependency.hypertype.sha256

    public struct Reference: Sendable {
        public let dependency: PersistentArtworkDependency
        public let format: ReferenceFormat
        public let text: String
        let prefixOffset: Int
        let length: Int

        public init(_ dependency: PersistentArtworkDependency, format: ReferenceFormat = .inline) {
            let text = PersistentJavaScriptLibrary.reference(for: dependency, format: format)
            self.dependency = dependency
            self.format = format
            self.text = text
            prefixOffset = text.hasPrefix("/*") ? 2 : 0
            length = text.utf8.count
        }
    }

    private struct Occurrence {
        let reference: Reference
        let range: NSRange
    }

    private static let librariesByName = Dictionary(uniqueKeysWithValues: all.map {
        (String($0.id.dropFirst("library:".count)), $0)
    })

    private static let references = all.flatMap { dependency in
        ReferenceFormat.allCases.map { format in
            Reference(dependency, format: format)
        }
    } + [Reference(.hypertype, format: .dataURL)]

    private static let dataURLReferencesByInlineReference = Dictionary(uniqueKeysWithValues: all.map {
        (reference(for: $0), reference(for: $0, format: .dataURL))
    })

    public static func library(named name: String) -> PersistentArtworkDependency? {
        let name = name.hasSuffix(".js") ? String(name.dropLast(3)) : name
        return librariesByName[name]
    }

    public static func reference(for dependency: PersistentArtworkDependency, format: ReferenceFormat = .inline) -> String {
        if dependency == .hypertype { return hypertypeReference }
        let identity = dependency.id + ":" + dependency.sha256
        switch format {
        case .inline: return "/*nft-player-library:" + identity + ":inline*/"
        case .escapedInline: return "/*nft-player-library:" + identity + ":escaped-inline*/"
        case .dataURL: return "nft-player-library:" + identity + ":data-url"
        }
    }

    public static func dataURLReference(forInlineReference reference: String) -> String? {
        dataURLReferencesByInlineReference[reference]
    }

    private static func occurrences(
        in document: NSString, firstOnly: Bool, matching candidates: [Reference] = references
    ) -> [Occurrence] {
        let length = document.length
        var search = NSRange(location: 0, length: length)
        var prefix = document.range(of: "nft-player-", options: .literal, range: search)
        guard prefix.location != NSNotFound else { return [] }
        var found: [Occurrence] = []
        var seen: Set<String> = []
        while prefix.location != NSNotFound {
            for reference in candidates where !firstOnly || !seen.contains(reference.text) {
                let start = prefix.location - reference.prefixOffset
                guard start >= 0, start + reference.length <= length else { continue }
                let window = NSRange(location: start, length: reference.length)
                let range = document.range(of: reference.text, options: .literal, range: window)
                guard range.location != NSNotFound else { continue }
                found.append(Occurrence(reference: reference, range: range))
                seen.insert(reference.text)
            }
            let next = NSMaxRange(prefix)
            search = NSRange(location: next, length: length - next)
            prefix = document.range(of: "nft-player-", options: .literal, range: search)
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    private static func dependencies(in occurrences: [Occurrence]) -> [PersistentArtworkDependency] {
        var seen: Set<PersistentArtworkDependency> = []
        return occurrences.compactMap { occurrence in
            seen.insert(occurrence.reference.dependency).inserted ? occurrence.reference.dependency : nil
        }
    }

    public static func requiredDependencies(in html: String) -> [PersistentArtworkDependency] {
        dependencies(in: occurrences(in: html as NSString, firstOnly: true))
    }

    public static func resolve(
        _ references: [Reference],
        cache: PersistentArtworkDependencyCache,
        allowsDownloads: Bool
    ) async throws -> [String: String] {
        guard let first = references.first else { return [:] }
        var replacements: [String: String] = [:]
        if references.count == 1 {
            replacements[first.text] = try await cache.javaScript(
                for: first.dependency, format: first.format, allowsDownloads: allowsDownloads
            )
        } else {
            try await withThrowingTaskGroup(of: (String, String).self) { group in
                var seen: Set<String> = []
                for reference in references where seen.insert(reference.text).inserted {
                    group.addTask {
                        let value = try await cache.javaScript(
                            for: reference.dependency, format: reference.format, allowsDownloads: allowsDownloads
                        )
                        return (reference.text, value)
                    }
                }
                for try await (key, value) in group { replacements[key] = value }
            }
        }
        try Task.checkCancellation()
        return replacements
    }

    @concurrent
    public static func resolve(
        _ html: String,
        matching candidates: [Reference]? = nil,
        cache: PersistentArtworkDependencyCache = .shared,
        allowsDownloads: Bool = true
    ) async throws -> String {
        try Task.checkCancellation()
        let candidates = candidates ?? references
        guard !candidates.isEmpty else { return html }
        let occurrences = occurrences(in: html as NSString, firstOnly: false, matching: candidates)
        for (previous, current) in zip(occurrences, occurrences.dropFirst())
        where NSMaxRange(previous.range) > current.range.location {
            throw Failure.overlappingReferences
        }
        guard !occurrences.isEmpty else { return html }
        let replacements = try await resolve(
            occurrences.map(\.reference), cache: cache, allowsDownloads: allowsDownloads
        )
        let capacity = occurrences.reduce(html.utf8.count) { size, occurrence in
            size - occurrence.reference.length + (replacements[occurrence.reference.text]?.utf8.count ?? 0)
        }
        var result = ""
        result.reserveCapacity(capacity)
        var cursor = html.startIndex
        for occurrence in occurrences {
            guard let replacement = replacements[occurrence.reference.text] else { continue }
            let start = String.Index(utf16Offset: occurrence.range.location, in: html)
            result.append(contentsOf: html[cursor..<start])
            result.append(replacement)
            cursor = String.Index(utf16Offset: NSMaxRange(occurrence.range), in: html)
        }
        result.append(contentsOf: html[cursor...])
        return result
    }
}
