import Foundation

@main
enum PlayerCatalogTool {
    private static let usage = """
    Usage:
      player-catalog validate [--directory <directory>] [--shipping] [--manifest-directory <directory>]
      player-catalog update --manifest-directory <directory> [--items-path <items.json>] [--check]
      player-catalog import --input-directory <directory> --output-directory <directory>
      player-catalog widgets [--directory <directory>] [--check]
    """

    static func main() {
        do {
            try run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            let prefix = CommandLine.arguments.dropFirst().first == "validate" ? "error: " : ""
            for line in String(describing: error).split(separator: "\n") {
                FileHandle.standardError.write(Data("\(prefix)\(line)\n".utf8))
            }
            exit(1)
        }
    }

    private static func run(_ arguments: [String]) throws {
        if arguments == ["--help"] { print(usage); return }
        let invalid = CatalogError(usage)
        guard let command = arguments.first else { throw invalid }
        let paths: Set<String>
        let switches: Set<String>
        switch command {
        case "validate":
            paths = ["--directory", "--manifest-directory"]
            switches = ["--shipping"]
        case "artwork-sources":
            paths = []
            switches = []
        case "update":
            paths = ["--manifest-directory", "--items-path"]
            switches = ["--check", "--json"]
        case "import":
            paths = ["--input-directory", "--output-directory"]
            switches = ["--json"]
        case "widgets":
            paths = ["--directory"]
            switches = ["--check"]
        case "fixtures":
            paths = ["--manifest-directory", "--staging-directory", "--download"]
            switches = ["--seed-only"]
        default: throw invalid
        }
        var flags = Set<String>()
        var urls = [String: URL]()
        var args = arguments.dropFirst().makeIterator()
        while let key = args.next() {
            guard flags.insert(key).inserted else { throw invalid }
            if switches.contains(key) { continue }
            guard paths.contains(key), let value = args.next(), !value.isEmpty, !value.hasPrefix("--") else {
                throw invalid
            }
            urls[key] = URL(fileURLWithPath: value)
        }

        let suggested = URL(fileURLWithPath: "Suggested Items", isDirectory: true)
        let check = flags.contains("--check")
        func report<T: Encodable>(_ result: T, _ description: String) throws {
            if flags.contains("--json") {
                FileHandle.standardOutput.write(try JSONEncoder().encode(result))
            } else {
                print(description)
            }
        }

        switch command {
        case "validate":
            let snapshot = try validateCatalog(
                directory: urls["--directory"] ?? suggested,
                shipping: urls["--directory"] == nil || flags.contains("--shipping"),
                manifestDirectory: urls["--manifest-directory"]
            )
            print("Validated \(snapshot.collections.count) collections, \(snapshot.artistsBySlug.count) artists and widget resources.")
        case "artwork-sources":
            let sources = try artworkSources(catalog: FileHandle.standardInput.readDataToEndOfFile())
            FileHandle.standardOutput.write(try JSONEncoder().encode(sources))
        case "update":
            guard let directory = urls["--manifest-directory"] else { throw invalid }
            let result = try updateMetadata(
                itemsPath: urls["--items-path"] ?? suggested.appendingPathComponent("items.json"),
                directory: directory, check: check
            )
            try report(result, "Token manifests and metadata verified: \(result.collections) collections, \(result.tokens) tokens, \(result.updated) updated.")
        case "import":
            guard let input = urls["--input-directory"], let output = urls["--output-directory"] else { throw invalid }
            let result = try importManifests(input: input, output: output)
            try report(result, "Imported \(result.manifests) manifests, \(result.tokens) tokens; \(result.written) files written.")
        case "widgets":
            try generateWidgetResources(directory: urls["--directory"] ?? suggested, check: check)
            print(check ? "Widget resources are current." : "Generated widget-items.json")
        case "fixtures":
            let result = try fixtures(
                catalog: FileHandle.standardInput.readDataToEndOfFile(),
                directory: urls["--manifest-directory"], staging: urls["--staging-directory"],
                seedOnly: flags.contains("--seed-only"), download: urls["--download"]
            )
            FileHandle.standardOutput.write(try JSONEncoder().encode(result))
        default: throw invalid
        }
    }
}
