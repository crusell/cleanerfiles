import Foundation
import VFS

/// Hands a document to `XMLParser` in pieces and refuses a document type declaration before the parser sees it:
/// macOS does not report every entity declaration, and on Linux FoundationXML crashes on a notation (Swift 6.4.2).
/// The words are refused in a comment or in CDATA too, which no server writes, and so is every encoding that could
/// hide them.
final class XMLSource: InputStream {
    private static let doctype = Data("<!DOCTYPE".utf8)
    private static let declaration = Data("<?xml".utf8)
    private static let maximumDeclaration = 1024
    private static let maximumSilence = 4 * 1024 * 1024
    private static let maximumAttributes = 2000

    /// Of `nextChunk`, or the refusal.
    private(set) var failure: (any Error)?
    private let nextChunk: () throws -> Data?
    private var chunk = Data()
    /// The end of the bytes before `chunk`, which can hold the start of the words.
    private var tail = Data()
    private var silence = 0
    private var attributes = 0
    private var isStarted = false
    private var isAtEnd = false
    private var status = Stream.Status.notOpen

    /// `nextChunk` can block, and returns nil at the end.
    init(_ nextChunk: @escaping () throws -> Data?) {
        self.nextChunk = nextChunk
        super.init(data: Data())
    }

    /// The document has something new to say. Without it a server could send elements or comments without end.
    func noteProgress() { silence = 0 }

    override func open() { status = .open }
    override func close() { status = .closed }
    override var streamStatus: Stream.Status { status }
    override var streamError: (any Error)? { failure }
    override var hasBytesAvailable: Bool { !isAtEnd || !chunk.isEmpty }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength length: Int) -> Int {
        do {
            if !isStarted { try start() }
            while chunk.isEmpty, let next = try next() { chunk = next }
            let count = min(length, chunk.count)
            silence += count
            guard silence <= Self.maximumSilence else {
                throw VFSError.protocolViolation(detail: "XML without a new entry for too long")
            }
            chunk.copyBytes(to: buffer, count: count)
            // A slice would keep the storage of all chunks.
            chunk = count == chunk.count ? Data() : chunk.dropFirst(count)
            return count
        } catch {
            failure = error
            isAtEnd = true
            status = .error
            return -1
        }
    }

    /// Reads the XML declaration, which names the encoding. The parser also guesses the encoding from the first four
    /// bytes, which it wants in one piece.
    private func start() throws {
        isStarted = true
        var head = Data()
        while let next = try next() {
            head += next
            if head.starts(with: [0xEF, 0xBB, 0xBF]) { head = Data(head.dropFirst(3)) }
            if head.count >= Self.declaration.count, !head.starts(with: Self.declaration) { break }
            if head.range(of: Data("?>".utf8)) != nil || head.count > Self.maximumDeclaration { break }
        }
        chunk = head
        guard let first = head.first else { return }
        guard first == UInt8(ascii: "<") || first <= UInt8(ascii: " ") else { throw Self.refusal }
        guard head.starts(with: Self.declaration) else { return }
        guard let end = head.range(of: Data("?>".utf8)), end.lowerBound <= Self.maximumDeclaration else {
            throw Self.refusal
        }
        let words = String(decoding: head[..<end.lowerBound], as: UTF8.self).lowercased()
            .split(omittingEmptySubsequences: false) { $0 == "\"" || $0 == "'" }
        // Every second one is a value.
        for (index, word) in words.enumerated() where !index.isMultiple(of: 2) {
            guard ["1.0", "1.1", "utf-8", "utf8", "us-ascii", "yes", "no"].contains(word) else { throw Self.refusal }
        }
    }

    private func next() throws -> Data? {
        guard !isAtEnd, let next = try nextChunk() else {
            isAtEnd = true
            return nil
        }
        let seen = tail + next
        // XML has no zero bytes. UTF-16 does.
        guard seen.range(of: Self.doctype) == nil, !next.contains(0) else { throw Self.refusal }
        try countAttributes(next)
        tail = Data(seen.suffix(Self.doctype.count - 1))
        return next
    }

    /// The parser of macOS compares each attribute of an element with all others, before the delegate can stop it:
    /// 80,000 take 9 seconds. Counts "=" up to the next "<", so also those of a text.
    private func countAttributes(_ next: Data) throws {
        try next.withUnsafeBytes { bytes in
            for byte in bytes {
                if byte == UInt8(ascii: "<") { attributes = 0 }
                if byte == UInt8(ascii: "=") { attributes += 1 }
                guard attributes <= Self.maximumAttributes else {
                    throw VFSError.protocolViolation(detail: "XML with too many attributes")
                }
            }
        }
    }

    private static let refusal = VFSError.protocolViolation(detail: "XML with a document type or in another encoding")
}
