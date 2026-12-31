import Foundation

enum ObjectToken {
    case start, key(String), end
}

struct CatalogJSON {
    let data: Data

    init(_ data: Data) throws {
        try checkJSONStructure(data)
        // Decodable projections can skip malformed scalars in fields they don't read.
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        } catch {
            let reason = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
            throw CatalogError("Invalid JSON. \(reason)")
        }
        self.data = data
    }

    init(contentsOf url: URL) throws {
        do {
            try self.init(Data(contentsOf: url))
        } catch {
            throw CatalogError("\(url.lastPathComponent): \(error)")
        }
    }
}

// Foundation tolerates trailing commas and collapses equal keys before Decodable sees them.
func checkJSONStructure(_ data: Data, visit: (ObjectToken) -> Void = { _ in }) throws {
    try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        guard !bytes.starts(with: [0xEF, 0xBB, 0xBF]), !bytes.contains(0) else {
            throw CatalogError("Expected UTF-8 JSON without a byte order mark.")
        }
        var keys = [Set<String>]()
        var index = 0
        let decoder = JSONDecoder()

        func skipWhitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D: index += 1
                default: return
                }
            }
        }

        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "{"):
                keys.append([])
                visit(.start)
            case UInt8(ascii: "}"):
                guard keys.popLast() != nil else { throw CatalogError("Unexpected closing brace.") }
                visit(.end)
            case UInt8(ascii: ","):
                skipWhitespace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "}") || bytes[index] == UInt8(ascii: "]") {
                    throw CatalogError("Trailing comma in JSON.")
                }
            case UInt8(ascii: "\""):
                let start = index - 1
                while index < bytes.count, bytes[index] != byte {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard index < bytes.count else { throw CatalogError("Unterminated JSON string.") }
                index += 1
                let end = index
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { continue }
                guard !keys.isEmpty else { throw CatalogError("Unexpected JSON key.") }
                let key = try decoder.decode(String.self, from: Data(bytes[start..<end]))
                guard keys[keys.count - 1].insert(key).inserted else {
                    throw CatalogError("Duplicate or Unicode-equivalent JSON key \(String(reflecting: key)).")
                }
                visit(.key(key))
            default:
                continue
            }
        }
    }
}
