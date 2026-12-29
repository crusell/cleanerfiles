import Foundation
import VFS

/// Hands a document to `XMLParser` in pieces and refuses a document type declaration before the parser sees it:
/// macOS does not report every entity declaration, and on Linux FoundationXML crashes on a notation (Swift 6.4.2).
/// The words are refused in a comment or in CDATA too, which no server writes.
final class XMLSource: InputStream {
    private static let doctype = Data("<!DOCTYPE".utf8)

    /// Of the source, or the refusal.
    private(set) var failure: (any Error)?
    private let nextChunk: () throws -> Data?
    private var chunk = Data()
    /// The end of the bytes before `chunk`, which can hold the start of the words.
    private var tail = Data()
    private var isAtEnd = false
    /// The parser guesses the encoding from the first four bytes, which it wants in one piece.
    private var needed = 4
    private var status = Stream.Status.notOpen

    /// `nextChunk` can block, and returns nil at the end.
    init(_ nextChunk: @escaping () throws -> Data?) {
        self.nextChunk = nextChunk
        super.init(data: Data())
    }

    override func open() { status = .open }
    override func close() { status = .closed }
    override var streamStatus: Stream.Status { status }
    override var streamError: (any Error)? { failure }
    override var hasBytesAvailable: Bool { !isAtEnd || !chunk.isEmpty }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength length: Int) -> Int {
        do {
            while chunk.count < needed, !isAtEnd {
                if let next = try nextChunk() { chunk += try checked(next) } else { isAtEnd = true }
            }
        } catch {
            failure = error
            isAtEnd = true
            status = .error
            return -1
        }
        needed = 1
        let count = min(length, chunk.count)
        chunk.copyBytes(to: buffer, count: count)
        chunk = chunk.dropFirst(count)
        return count
    }

    private func checked(_ next: Data) throws -> Data {
        let seen = tail + next
        // XML has no zero bytes. UTF-16 does, and would hide the words.
        guard seen.range(of: Self.doctype) == nil, !next.contains(0) else {
            throw VFSError.protocolViolation(detail: "XML with a document type or in another encoding")
        }
        tail = Data(seen.suffix(Self.doctype.count - 1))
        return next
    }
}
