import Foundation
import VFS

/// Reads the 207 document that answers `PROPFIND` (protocols.md sections 8.5 and 8.6). A document that is malformed,
/// cut off, declares an entity or a notation, or breaks a limit of security.md section 4.2 throws
/// `VFSError.protocolViolation`, and one that only says why the requested file cannot be read throws `WebDAVRefusal`.
package struct MultistatusParser {
    package struct Result {
        /// The file or folder that the request named. Without a value if the server knew none of the properties: one
        /// without a `resourcetype` is a file.
        package let requested: DAVResource
        /// Responses that were dropped because their href is on another host, outside the requested folder or no name.
        package let unsafeNames: Int
        /// Responses without any property that the server could read.
        package let unreadable: Int
        /// All, also those that were dropped.
        package let responses: Int
    }

    fileprivate let target: HrefResolver
    fileprivate let limit: Int
    fileprivate let batchSize: Int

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
        let reader = MultistatusReader(options: self, onBatch: onBatch)
        try readXML(nextChunk, with: reader)
        try reader.flush()
        // Otherwise a wrong base URL would look like an empty folder.
        guard let requested = reader.requested else {
            if let status = reader.refusal { throw WebDAVRefusal(status: status) }
            throw VFSError.protocolViolation(detail: "WebDAV multistatus without the requested resource")
        }
        return Result(
            requested: requested, unsafeNames: reader.unsafeNames, unreadable: reader.unreadable,
            responses: reader.responses)
    }
}

private final class MultistatusReader: XMLElementReader {
    private enum Element {
        case multistatus, response, href, responseStatus, propstat, status, prop, collection
        case property(DAVResource.Property)
        case other

        init(_ name: String, namespace: String?) {
            if let property = DAVResource.Property(name, namespace: namespace) {
                self = .property(property)
                return
            }
            switch (namespace, name) {
            case ("DAV:", "multistatus"): self = .multistatus
            case ("DAV:", "response"): self = .response
            case ("DAV:", "href"): self = .href
            case ("DAV:", "propstat"): self = .propstat
            case ("DAV:", "status"): self = .status
            case ("DAV:", "prop"): self = .prop
            case ("DAV:", "collection"): self = .collection
            default: self = .other
            }
        }

        func isChild(of parent: Element?) -> Bool {
            switch (parent, self) {
            case (nil, .multistatus), (.multistatus, .response), (.response, .href), (.response, .propstat),
                (.response, .responseStatus), (.propstat, .status), (.propstat, .prop), (.prop, .property),
                (.property(.resourceType), .collection):
                true
            default: false
            }
        }
    }

    private(set) var requested: DAVResource?
    /// The status of the requested file, if there is one in place of its properties or of its kind.
    private(set) var refusal: Int?
    private(set) var unsafeNames = 0
    private(set) var unreadable = 0
    private(set) var responses = 0

    private let options: MultistatusParser
    private let onBatch: ([Entry]) throws -> Void

    /// An element in a place where it has no meaning is `other`, so the last one tells the whole path.
    private var open: [Element] = []
    private var batch: [Entry] = []
    // Of the open response.
    private var href = ""
    private var resource: DAVResource?
    private var hasProperties = false
    private var status: Int?
    // Of the open propstat, whose status can follow its properties.
    private var properties = DAVResource()
    private var propertiesStatus = 0
    private var namesKind = false
    /// Of the open response: why the server does not tell whether it is a folder.
    private var kindRefusal: Int?

    init(options: MultistatusParser, onBatch: @escaping ([Entry]) throws -> Void) {
        self.options = options
        self.onBatch = onBatch
    }

    func flush() throws {
        guard !batch.isEmpty else { return }
        try onBatch(batch)
        batch.removeAll(keepingCapacity: true)
    }

    func start(_ name: String, namespace: String?) throws -> Bool {
        var element = Element(name, namespace: namespace)
        if case (.response, .status) = (open.last, element) { element = .responseStatus }
        if !element.isChild(of: open.last) { element = .other }
        if open.isEmpty, case .other = element {
            throw VFSError.protocolViolation(detail: "XML that is no WebDAV multistatus")
        }
        open.append(element)
        switch element {
        case .response:
            responses += 1
            guard responses <= options.limit else {
                throw VFSError.protocolViolation(detail: "WebDAV multistatus with too many responses")
            }
            href = ""
            resource = nil
            hasProperties = false
            status = nil
            kindRefusal = nil
            return true
        case .propstat:
            properties = DAVResource()
            propertiesStatus = 0
            namesKind = false
            hasProperties = true
        case .property(.resourceType): namesKind = true
        case .collection: properties.isCollection = true
        default: break
        }
        return false
    }

    func end(text: String) throws {
        switch open.last {
        case .response: try finishResponse()
        case .href: href = text
        case .propstat where isSuccess(propertiesStatus): resource = resource?.merging(properties) ?? properties
        // A file may well be without the property.
        case .propstat where namesKind && propertiesStatus != 404: kindRefusal = propertiesStatus
        case .responseStatus: status = statusCode(text)
        case .status: propertiesStatus = statusCode(text)
        case .property(let property): properties.set(property, to: text.trimmingCharacters(in: .whitespacesAndNewlines))
        default: break
        }
        open.removeLast()
    }

    private func finishResponse() throws {
        switch (options.target.resolve(Self.trimmed(href)), resource) {
        case (.unsafe, _): unsafeNames += 1
        // SabreDAV lists a name that is not UTF-8 under the href of the folder, after the folder itself.
        case (.requested, _) where requested != nil: unsafeNames += 1
        // Taken for a file, a folder would be removed or replaced with all that is in it.
        case (.requested, _) where kindRefusal != nil: refusal = kindRefusal
        case (.requested, _) where hasProperties: requested = resource ?? DAVResource()
        case (.member(let name), let resource?):
            batch.append(resource.entry(named: name))
            if batch.count >= options.batchSize { try flush() }
        case (.requested, _):
            refusal = status
            unreadable += 1
        case (.member, nil): unreadable += 1
        }
    }

    /// Without the indentation around it. A space at the end belongs to the name if a server does not encode it.
    private static func trimmed(_ href: String) -> String {
        let text = href.unicodeScalars.drop { " \t\r\n".unicodeScalars.contains($0) }
        let line = text.prefix { $0 != "\r" && $0 != "\n" }
        return String(line)
    }
}
