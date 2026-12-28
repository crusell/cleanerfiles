import Diagnostics
import Foundation
import VFS

/// Reads the content of entries with one `ArchiveReader`, which can only go forward. Every call is made on the queue
/// of the archive.
struct EntryReader {
    /// What of an archive entry is read.
    struct Place {
        let ordinal: UInt32
        /// The size that the archive declares, if it does.
        let size: UInt64?
    }

    private static let largestRead = 1 << 20

    private let file: ArchiveFile
    private let key: IndexCache.Key
    private let cancellation = Cancellation()
    private var reader: ArchiveReader?
    private var password: Secret?
    /// How much of the reader's entry has been read.
    private var offset: UInt64 = 0

    /// The reader asks it during a call, and lives longer than the call.
    private final class Cancellation {
        var isCancelled: () -> Bool = { false }

        func check() throws {
            if isCancelled() { throw VFSError.cancelled }
        }
    }

    /// `key` tells the state of the file that the ordinals belong to.
    init(_ file: ArchiveFile, _ key: IndexCache.Key) {
        self.file = file
        self.key = key
    }

    /// Up to `count` bytes from an offset, empty at the end of the entry. Throws `WrongPassword` also when a password
    /// is missing.
    mutating func read(
        _ place: Place, at start: UInt64, upTo count: Int, password: Secret?,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> Data {
        cancellation.isCancelled = isCancelled
        defer { cancellation.isCancelled = { false } }
        do {
            return try LibArchive.withUTF8Locale {
                let reader = try reader(at: place.ordinal, before: start, password)
                while offset < start {
                    try cancellation.check()
                    let step = Int(min(start - offset, UInt64(Self.largestRead)))
                    if try read(place, from: reader, upTo: step).isEmpty { return Data() }
                }
                return try read(place, from: reader, upTo: min(count, Self.largestRead))
            }
        } catch {
            reader = nil  // It may be of no more use.
            self.password = nil
            throw error
        }
    }

    /// The reader at an entry of which no more than `start` bytes have been read.
    private mutating func reader(
        at ordinal: UInt32, before start: UInt64, _ password: Secret?
    ) throws -> ArchiveReader {
        if let reader, reader.ordinal == ordinal, offset <= start, password === self.password { return reader }
        guard try file.key() == key else {
            throw VFSError.protocolViolation(detail: "The archive changed while it was open")
        }
        var reader: ArchiveReader
        if let current = self.reader, current.ordinal.map({ $0 < ordinal }) ?? true, password === self.password {
            reader = current
        } else {
            let input = ArchiveInput(
                size: key.size,
                read: { [file, cancellation] offset, buffer in
                    try cancellation.check()
                    return try file.read(offset, buffer)
                }, checkCancellation: cancellation.check)
            reader = try ArchiveReader(input, password: password)
            self.reader = reader
            self.password = password
        }
        while reader.ordinal != ordinal {
            try cancellation.check()
            guard let header = try reader.next() else {
                throw VFSError.protocolViolation(detail: "The archive ends before the entry")
            }
            if header.ordinal == ordinal, !header.isReadable { throw reader.failure() }
        }
        offset = 0
        return reader
    }

    /// Goes on in the entry, and never beyond its declared size.
    private mutating func read(_ place: Place, from reader: ArchiveReader, upTo count: Int) throws -> Data {
        let rest = place.size.map { $0 - offset } ?? .max
        // One byte more shows whether there is too much, and has libarchive check the content at its end.
        var data = Data(count: rest < UInt64(count) ? Int(rest) + 1 : count)
        let done = try data.withUnsafeMutableBytes { try reader.read(into: $0) }
        guard UInt64(done) <= rest else { throw reader.failure("An entry is larger than its declared size") }
        offset += UInt64(done)
        data.count = done
        return data
    }
}
