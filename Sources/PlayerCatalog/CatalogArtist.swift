import Foundation

func catalogWebURL(_ value: String) -> URL? {
    guard let url = URL(string: value),
          let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          url.host?.isEmpty == false else { return nil }
    return url
}

public nonisolated struct CatalogArtist: Identifiable, Hashable, Sendable, Decodable {
    public let id: String
    public let name: String
    public let collections: [String]
    public let website: URL?
    public let x: URL?
    public let bluesky: URL?
    let issues: [CatalogIssue]

    private enum CodingKeys: String, CodingKey {
        case name, collections, website, x, bluesky
    }

    public init(from decoder: Decoder) throws {
        guard let slug = decoder.codingPath.last?.stringValue, CatalogSlug.isValid(slug) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid artist slug."))
        }
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = slug
        name = try fields.decode(String.self, forKey: .name)
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .name, in: fields, debugDescription: "Expected a name.")
        }
        collections = try fields.decode([String].self, forKey: .collections)
        var issues = [CatalogIssue]()
        func link(_ field: CodingKeys) -> URL? {
            guard fields.contains(field), (try? fields.decodeNil(forKey: field)) != true else { return nil }
            guard let value = try? fields.decode(String.self, forKey: field), let url = catalogWebURL(value) else {
                issues.append(CatalogIssue("artists.json.\(slug).\(field.rawValue)", "Expected an HTTP or HTTPS URL."))
                return nil
            }
            return url
        }
        website = link(.website)
        x = link(.x)
        bluesky = link(.bluesky)
        self.issues = issues
    }
}

extension CatalogArtist {
    private struct Directory: Decodable {
        var artists = [String: CatalogArtist]()
        var issues = [CatalogIssue]()

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Slug.self)
            for key in fields.allKeys {
                do {
                    let artist = try fields.decode(CatalogArtist.self, forKey: key)
                    artists[artist.id] = artist
                    issues += artist.issues
                } catch {
                    issues.append(CatalogIssue(decoding: error).prefixed("artists.json"))
                }
            }
        }

        private struct Slug: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
    }

    static func load(_ data: Data?, issues: inout [CatalogIssue]) -> [String: Self] {
        guard let data else {
            issues.append(CatalogIssue("artists.json", "Missing or unreadable resource."))
            return [:]
        }
        do {
            let directory = try JSONDecoder().decode(Directory.self, from: data)
            issues += directory.issues
            return directory.artists
        } catch {
            issues.append(CatalogIssue(decoding: error).prefixed("artists.json"))
            return [:]
        }
    }
}
