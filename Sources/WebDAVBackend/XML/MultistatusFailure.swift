import Foundation
import VFS

/// The first status that is not a success in the 207 document that answers `DELETE`, `MOVE` or `COPY`. nil if there
/// is none.
func firstFailure(in document: Data) throws -> Int? {
    var rest: Data? = document
    let reader = FailureReader()
    try readXML(
        {
            defer { rest = nil }
            return rest
        }, with: reader)
    return reader.failure
}

/// The code in `HTTP/1.1 404 Not Found`. A text without one is no success.
func statusCode(_ text: String) -> Int {
    text.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int($0) } ?? 0
}

func isSuccess(_ status: Int) -> Bool { (200..<300).contains(status) }

private final class FailureReader: XMLElementReader {
    private(set) var failure: Int?
    private var open: [String] = []

    func start(_ name: String, namespace: String?) throws -> Bool {
        let name = namespace == "DAV:" ? name : ""
        guard !open.isEmpty || name == "multistatus" else {
            throw VFSError.protocolViolation(detail: "XML that is no WebDAV multistatus")
        }
        open.append(name)
        return open == ["multistatus", "response"]
    }

    func end(text: String) {
        let status = statusCode(text)
        if failure == nil, open == ["multistatus", "response", "status"], !isSuccess(status) { failure = status }
        open.removeLast()
    }
}
