import Foundation
import VFS

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// Gives a document its meaning. An error ends the parse.
protocol XMLElementReader: AnyObject {
    /// Returns whether the element is a new entry, after which the server may again send `XMLSource.maximumSilence`.
    func start(_ name: String, namespace: String?) throws -> Bool
    /// `text` is what came after the last start or end of an element.
    func end(text: String) throws
}

/// Reads a whole document under the limits of security.md section 4.2. What `nextChunk` and `reader` throw is thrown
/// here; a document that is malformed, cut off or breaks a limit throws `VFSError.protocolViolation`.
func readXML(_ nextChunk: @escaping () throws -> Data?, with reader: any XMLElementReader) throws {
    let source = XMLSource(nextChunk)
    let delegate = XMLReaderDelegate(source: source, reader: reader)
    let parser = XMLParser(stream: source)
    parser.shouldProcessNamespaces = true
    parser.delegate = delegate
    let isParsed = parser.parse()
    if let failure = delegate.failure ?? source.failure { throw failure }
    // On Linux `parse` returns true for a document that is cut off.
    guard isParsed, parser.parserError == nil, delegate.isComplete else {
        throw VFSError.protocolViolation(detail: "malformed XML")
    }
}

private final class XMLReaderDelegate: NSObject, XMLParserDelegate {
    private static let maximumDepth = 32
    private static let maximumText = 64 * 1024

    private(set) var failure: (any Error)?
    private(set) var isComplete = false
    private let source: XMLSource
    private let reader: any XMLElementReader
    private var depth = 0
    private var text = ""

    init(source: XMLSource, reader: any XMLElementReader) {
        self.source = source
        self.reader = reader
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attributeDict: [String: String]
    ) {
        run(parser) {
            depth += 1
            guard depth <= Self.maximumDepth else {
                throw VFSError.protocolViolation(detail: "XML nested too deeply")
            }
            text = ""
            if try reader.start(elementName, namespace: namespaceURI) { source.noteProgress() }
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
    ) {
        run(parser) {
            try reader.end(text: text)
            text = ""
            depth -= 1
            isComplete = depth == 0
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        run(parser) {
            text += string
            guard text.utf8.count <= Self.maximumText else {
                throw VFSError.protocolViolation(detail: "XML with a text that is too long")
            }
        }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        self.parser(parser, foundCharacters: String(decoding: block, as: UTF8.self))
    }

    /// The parser can go on for a while after `abortParsing`.
    private func run(_ parser: XMLParser, _ body: () throws -> Void) {
        guard failure == nil else { return }
        do {
            try body()
        } catch {
            failure = error
            parser.abortParsing()
        }
    }
}
