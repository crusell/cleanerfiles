import Foundation
import VFS

/// An element of an S3 document. A page of a listing has at most 1,000 entries, so a document is read whole. The
/// namespace is left out, because servers do: Garage gives the list of buckets none.
struct XMLTree {
    /// Ten elements for each of the 10,000 buckets that an account can have.
    static let maximumElements = 100_000

    let name: String
    private(set) var text = ""
    private(set) var children: [XMLTree] = []

    /// Throws `S3Error` for an error document, which can come with status 200.
    init(_ document: Data, root names: String...) throws {
        let reader = Reader()
        var rest: Data? = document
        try readXML(
            {
                defer { rest = nil }
                return rest
            }, with: reader)
        guard let root = reader.root else { throw VFSError.protocolViolation(detail: "S3 document without a root") }
        if root.name == "Error", !names.contains("Error") { throw try S3Error(root) }
        guard names.contains(root.name) else { throw VFSError.protocolViolation(detail: "S3 document of another kind") }
        self = root
    }

    private init(name: String) { self.name = name }

    /// The text of the first child of that name; nil if it is missing or empty.
    subscript(_ name: String) -> String? {
        children.first { $0.name == name }.flatMap { $0.text.isEmpty ? nil : $0.text }
    }

    func all(_ name: String) -> [XMLTree] { children.filter { $0.name == name } }

    func required(_ name: String) throws -> String {
        guard let text = self[name] else { throw VFSError.protocolViolation(detail: "S3 document without \(name)") }
        return text
    }

    func number<Number: FixedWidthInteger>(_ name: String) throws -> Number {
        guard let number = Number(try required(name)) else {
            throw VFSError.protocolViolation(detail: "S3 document with a \(name) that is no number")
        }
        return number
    }

    private final class Reader: XMLElementReader {
        private(set) var root: XMLTree?
        private var open: [XMLTree] = []
        private var count = 0

        func start(_ name: String) throws {
            count += 1
            guard count <= XMLTree.maximumElements else {
                throw VFSError.protocolViolation(detail: "S3 document with too many elements")
            }
            open.append(XMLTree(name: name))
        }

        func end(text: String) {
            guard var element = open.popLast() else { return }
            if element.children.isEmpty { element.text = text }
            if open.isEmpty { root = element } else { open[open.count - 1].children.append(element) }
        }
    }
}
