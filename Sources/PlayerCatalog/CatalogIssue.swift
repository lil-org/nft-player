import Foundation

public nonisolated struct CatalogIssue: Error, CustomStringConvertible, Hashable, Sendable {
    public let path: String
    public let message: String
    public var description: String { path.isEmpty ? message : "\(path): \(message)" }

    public init(_ path: String, _ message: String) {
        self.path = path
        self.message = message
    }

    public init(decoding error: any Error) {
        let keys: [any CodingKey]
        switch error {
        case let issue as Self:
            self = issue
            return
        case let DecodingError.keyNotFound(key, context):
            keys = context.codingPath + [key]
            message = "Missing required field."
        case let DecodingError.typeMismatch(type, context):
            keys = context.codingPath
            message = "Expected \(type)."
        case let DecodingError.valueNotFound(type, context):
            keys = context.codingPath
            message = "Expected \(type), found null."
        case let DecodingError.dataCorrupted(context):
            keys = context.codingPath
            message = context.debugDescription
        default:
            keys = []
            message = String(describing: error)
        }
        path = keys.reduce(into: "") { result, key in
            if let index = key.intValue {
                result += "[\(index)]"
            } else {
                if !result.isEmpty { result += "." }
                result += key.stringValue
            }
        }
    }

    func prefixed(_ prefix: String) -> Self {
        let separator = path.isEmpty || path.hasPrefix("[") ? "" : "."
        return Self(prefix + separator + path, message)
    }
}
