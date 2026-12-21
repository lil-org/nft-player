import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

struct XcodeResults: Decodable {
    struct Node: Decodable {
        let nodeType: String
        let name: String
        let nodeIdentifier: String?
        let result: String?
        let children: [Node]?
    }
    let testNodes: [Node]

    func verify(_ selectors: [String]) {
        var matched = Set<String>()
        func visit(_ node: Node, target: String?) {
            let bundle = node.nodeType == "Unit test bundle" ? node.name : target
            if node.nodeType == "Test Case", node.result != nil, let bundle, let id = node.nodeIdentifier {
                let method = id.hasSuffix("()") ? String(id.dropLast(2)) : id
                matched.insert(bundle)
                matched.insert(bundle + "/" + method.prefix(while: { $0 != "/" }))
                matched.insert(bundle + "/" + method)
                matched.insert(bundle + "/" + id)
            }
            for child in node.children ?? [] { visit(child, target: bundle) }
        }
        for test in testNodes { visit(test, target: nil) }
        let missing = selectors.filter { !matched.contains($0) }
        if !missing.isEmpty { fail("No XCTest cases matched \(missing.joined(separator: ", "))") }
        if matched.isEmpty { fail("No XCTest cases ran") }
    }
}

func verifyPackageTests(_ arguments: [String]) {
    var tests = Set<String>()
    while let line = readLine() {
        if let match = line.prefixMatch(of: #/Test Case '-\[([^ ]+) ([^\]]+)\]' (?:passed|skipped) /#) {
            tests.insert("\(match.1)/\(match.2)")
        } else if let match = line.prefixMatch(of: #/\[\d+/\d+\] Testing (\S+)/#) {
            tests.insert(String(match.1))
        }
    }
    guard !tests.isEmpty else { fail("No Swift package tests ran") }
    var args = arguments.makeIterator()
    while let arg = args.next() {
        let filter: String
        if arg == "--filter", let value = args.next() {
            filter = value
        } else if arg.hasPrefix("--filter=") {
            filter = String(arg.dropFirst("--filter=".count))
        } else {
            continue
        }
        if !tests.contains(where: { $0.range(of: filter, options: .regularExpression) != nil }) {
            fail("No Swift package tests matched \(filter)")
        }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst(2))
switch CommandLine.arguments.dropFirst().first {
case "xcode":
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let results = try? JSONDecoder().decode(XcodeResults.self, from: data) else {
        fail("Could not read the XCTest result bundle")
    }
    results.verify(arguments)
case "swift":
    verifyPackageTests(arguments)
default:
    fail("Expected xcode or swift")
}
