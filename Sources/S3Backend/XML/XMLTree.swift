import Foundation
import VFS

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// An element of an S3 document. A page of a listing has at most 1,000 entries, so a document is read whole. The
/// namespace is left out, because servers do: Garage gives the list of buckets none.
struct XMLTree {
    /// 1,000 keys of 1,024 bytes, each byte written as "%20", need 3 MiB.
    static let maximumSize = 16 * 1024 * 1024
    /// Ten elements for each of the 10,000 buckets that an account can have.
    static let maximumElements = 100_000
    static let maximumAttributes = 2000

    let name: String
    fileprivate(set) var text = ""
    fileprivate(set) var children: [XMLTree] = []

    /// Throws `S3Error` for an error document, which can come with status 200. A document that is malformed, cut off or
    /// breaks a limit of security.md section 4.2 throws `VFSError.protocolViolation`.
    init(_ document: Data, root names: String...) throws {
        let parser = XMLParser(data: try checked(document))
        let builder = XMLTreeBuilder()
        parser.delegate = builder
        // Local names, whatever prefix the server uses.
        parser.shouldProcessNamespaces = true
        let isParsed = parser.parse()
        if let failure = builder.failure { throw failure }
        // On Linux `parse` returns true for a document that is cut off.
        guard isParsed, parser.parserError == nil, let root = builder.root else {
            throw VFSError.protocolViolation(detail: "malformed XML")
        }
        if root.name == "Error", !names.contains("Error") { throw try S3Error(root) }
        guard names.contains(root.name) else { throw VFSError.protocolViolation(detail: "S3 document of another kind") }
        self = root
    }

    fileprivate init(name: String) { self.name = name }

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
}

/// Refuses a document type declaration before the parser sees it: macOS does not report every entity declaration, and
/// on Linux FoundationXML crashes on a notation (Swift 6.4.2). The words are refused in a comment or in CDATA too, which
/// no server writes, and so is every encoding that could hide them.
private func checked(_ document: Data) throws -> Data {
    guard document.count <= XMLTree.maximumSize else {
        throw VFSError.protocolViolation(detail: "XML that is too long")
    }
    let refusal = VFSError.protocolViolation(detail: "XML with a document type or in another encoding")
    let hasMark = document.starts(with: [0xEF, 0xBB, 0xBF])
    // S3 can send white space while it completes an upload, and nothing may come before the declaration.
    let content = Data(document.dropFirst(hasMark ? 3 : 0).drop { $0 <= UInt8(ascii: " ") })
    // XML has no zero bytes. UTF-16 does.
    guard content.first == UInt8(ascii: "<"), !content.contains(0), content.range(of: Data("<!DOCTYPE".utf8)) == nil
    else { throw refusal }
    guard !hasTooManyAttributes(content) else {
        throw VFSError.protocolViolation(detail: "XML with too many attributes")
    }
    guard content.starts(with: Data("<?xml".utf8)) else { return content }
    guard let end = content.prefix(1024).range(of: Data("?>".utf8)) else { throw refusal }
    let words = String(decoding: content[..<end.lowerBound], as: UTF8.self).lowercased()
        .split(omittingEmptySubsequences: false) { $0 == "\"" || $0 == "'" }
    // Every second one is a value.
    for (index, word) in words.enumerated() where !index.isMultiple(of: 2) {
        guard ["1.0", "1.1", "utf-8", "utf8", "us-ascii", "yes", "no"].contains(word) else { throw refusal }
    }
    return content
}

/// The parser of macOS compares each attribute of an element with all others, before the delegate can stop it: 80,000
/// take 9 seconds. Counts "=" up to the next "<", so also those of a text, which can be a key of 1,024 bytes.
private func hasTooManyAttributes(_ document: Data) -> Bool {
    document.withUnsafeBytes { bytes in
        var count = 0
        for byte in bytes {
            if byte == UInt8(ascii: "<") { count = 0 }
            if byte == UInt8(ascii: "=") { count += 1 }
            if count > XMLTree.maximumAttributes { return true }
        }
        return false
    }
}

private final class XMLTreeBuilder: NSObject, XMLParserDelegate {
    private static let maximumDepth = 32
    private static let maximumText = 64 * 1024

    private(set) var failure: VFSError?
    private(set) var root: XMLTree?
    private var open: [XMLTree] = []
    private var count = 0

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attributeDict: [String: String]
    ) {
        count += 1
        guard count <= XMLTree.maximumElements else { return fail(parser, "XML with too many elements") }
        guard open.count < Self.maximumDepth else { return fail(parser, "XML nested too deeply") }
        if !open.isEmpty { open[open.count - 1].text = "" }
        open.append(XMLTree(name: elementName))
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
    ) {
        guard failure == nil, let element = open.popLast() else { return }
        if open.isEmpty { root = element } else { open[open.count - 1].children.append(element) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard failure == nil, !open.isEmpty else { return }
        open[open.count - 1].text += string
        if open[open.count - 1].text.utf8.count > Self.maximumText { fail(parser, "XML with a text that is too long") }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        self.parser(parser, foundCharacters: String(decoding: block, as: UTF8.self))
    }

    private func fail(_ parser: XMLParser, _ reason: String) {
        failure = failure ?? .protocolViolation(detail: reason)
        parser.abortParsing()
    }
}
