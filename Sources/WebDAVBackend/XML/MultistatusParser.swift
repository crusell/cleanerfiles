import Foundation
import VFS

#if canImport(FoundationXML)
    import FoundationXML
#endif

/// Reads the 207 document that answers `PROPFIND` (protocols.md sections 8.5 and 8.6). A document that is malformed,
/// cut off, declares an entity or a notation, or breaks a limit of security.md section 4.2 throws
/// `VFSError.protocolViolation`.
package struct MultistatusParser {
    package struct Result {
        /// The file or folder that the request named. Without a value if the server knew none of the properties.
        package let requested: DAVResource
        /// Responses that were dropped because their href is on another host, outside the requested folder or no name.
        package let unsafeNames: Int
        /// Responses without any property that the server could read.
        package let unreadable: Int
    }

    private let target: HrefResolver
    private let limit: Int
    private let batchSize: Int

    /// `path` and `host` are those of the request URL, with the path decoded. `endsInSlash` says whether it did, as
    /// the URL of a folder does.
    package init(path: VFSPath, host: String, endsInSlash: Bool, limit: Int = 1_000_000, batchSize: Int = 1000) {
        target = HrefResolver(path: path, host: host, endsInSlash: endsInSlash)
        self.limit = limit
        self.batchSize = batchSize
    }

    /// `nextChunk` can block, and returns nil at the end; what it throws is thrown here. Batches that were delivered
    /// before an error are part of an incomplete listing.
    package func parse(
        _ nextChunk: @escaping () throws -> Data?, onBatch: @escaping ([Entry]) throws -> Void
    ) throws -> Result {
        let source = XMLSource(nextChunk)
        let reader = MultistatusReader(
            source: source, target: target, limit: limit, batchSize: batchSize, onBatch: onBatch)
        let parser = XMLParser(stream: source)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        let isParsed = parser.parse()
        if let failure = reader.failure ?? source.failure { throw failure }
        // On Linux `parse` returns true for a document that is cut off.
        guard isParsed, parser.parserError == nil, reader.isComplete else {
            throw VFSError.protocolViolation(detail: "malformed WebDAV multistatus")
        }
        try reader.flush()
        // Otherwise a wrong base URL would look like an empty folder.
        guard let requested = reader.requested else {
            throw VFSError.protocolViolation(detail: "WebDAV multistatus without the requested resource")
        }
        return Result(requested: requested, unsafeNames: reader.unsafeNames, unreadable: reader.unreadable)
    }
}

private final class MultistatusReader: NSObject, XMLParserDelegate {
    private enum Element: Equatable {
        case multistatus, response, href, propstat, status, prop, collection
        case property(DAVResource.Property)
        case other

        init(_ name: String, namespace: String?) {
            if let property = DAVResource.Property(name, namespace: namespace) {
                self = .property(property)
                return
            }
            guard namespace == "DAV:" else {
                self = .other
                return
            }
            self =
                switch name {
                case "multistatus": .multistatus
                case "response": .response
                case "href": .href
                case "propstat": .propstat
                case "status": .status
                case "prop": .prop
                case "collection": .collection
                default: .other
                }
        }
    }

    private static let maximumDepth = 32
    private static let maximumText = 64 * 1024

    private(set) var failure: (any Error)?
    private(set) var isComplete = false
    private(set) var requested: DAVResource?
    private(set) var unsafeNames = 0
    private(set) var unreadable = 0

    private let source: XMLSource
    private let target: HrefResolver
    private let limit: Int
    private let batchSize: Int
    private let onBatch: ([Entry]) throws -> Void

    private var open: [Element] = []
    private var text = ""
    private var batch: [Entry] = []
    private var responses = 0
    // Of the open response.
    private var href = ""
    private var resource: DAVResource?
    private var hasProperties = false
    // Of the open propstat, whose status can follow its properties.
    private var properties = DAVResource()
    private var isFound = false

    init(
        source: XMLSource, target: HrefResolver, limit: Int, batchSize: Int,
        onBatch: @escaping ([Entry]) throws -> Void
    ) {
        self.source = source
        self.target = target
        self.limit = limit
        self.batchSize = batchSize
        self.onBatch = onBatch
    }

    func flush() throws {
        guard !batch.isEmpty else { return }
        try onBatch(batch)
        batch.removeAll(keepingCapacity: true)
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attributeDict: [String: String]
    ) {
        guard failure == nil else { return }
        let element = Element(elementName, namespace: namespaceURI)
        guard open.count < Self.maximumDepth else { return fail(parser, "nested too deeply") }
        guard !open.isEmpty || element == .multistatus else { return fail(parser, "of another kind") }
        open.append(element)
        text = ""
        switch open.dropFirst() {
        case [.response]:
            responses += 1
            guard responses <= limit else { return fail(parser, "with too many responses") }
            source.noteProgress()
            href = ""
            resource = nil
            hasProperties = false
        case [.response, .propstat]:
            properties = DAVResource()
            isFound = false
            hasProperties = true
        case [.response, .propstat, .prop, .property(.resourceType), .collection]:
            properties.isCollection = true
        default: break
        }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
    ) {
        guard failure == nil else { return }
        switch open.dropFirst() {
        case []: isComplete = true
        case [.response]: finishResponse(parser)
        case [.response, .href]: href = text
        case [.response, .propstat] where isFound:
            resource = (resource ?? DAVResource()).merging(properties)
        case [.response, .propstat, .status]:
            isFound = text.split(whereSeparator: \.isWhitespace).dropFirst().first?.first == "2"
        default:
            if open.count == 5, case .property(let property) = open[4], open[1...3] == [.response, .propstat, .prop] {
                properties.set(property, to: text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        open.removeLast()
        text = ""
    }

    private func finishResponse(_ parser: XMLParser) {
        switch (target.resolve(Self.trimmed(href)), resource) {
        case (.unsafe, _): unsafeNames += 1
        // SabreDAV lists a name that is not UTF-8 under the href of the folder, after the folder itself.
        case (.requested, _) where requested != nil: unsafeNames += 1
        case (.requested, _) where hasProperties: requested = resource ?? DAVResource()
        case (.member(let name), let resource?):
            batch.append(resource.entry(named: name))
            guard batch.count >= batchSize else { return }
            do { try flush() } catch { stop(parser, error) }
        case (.requested, _), (.member, nil): unreadable += 1
        }
    }

    /// Without the indentation around it. A space at the end belongs to the name if a server does not encode it.
    private static func trimmed(_ href: String) -> String {
        let text = href.unicodeScalars.drop { " \t\r\n".unicodeScalars.contains($0) }
        let line = text.prefix { $0 != "\r" && $0 != "\n" }
        return String(String.UnicodeScalarView(line))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard failure == nil else { return }
        text += string
        if text.utf8.count > Self.maximumText { fail(parser, "with a text that is too long") }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        self.parser(parser, foundCharacters: String(decoding: block, as: UTF8.self))
    }

    private func fail(_ parser: XMLParser, _ reason: String) {
        stop(parser, VFSError.protocolViolation(detail: "WebDAV multistatus \(reason)"))
    }

    private func stop(_ parser: XMLParser, _ error: any Error) {
        guard failure == nil else { return }
        failure = error
        parser.abortParsing()
    }
}
