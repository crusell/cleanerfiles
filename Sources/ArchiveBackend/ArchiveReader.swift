import CArchive
import Darwin
import VFS

/// The bytes of an archive.
struct ArchiveInput {
    let size: UInt64
    /// Fills the buffer from an offset and returns the number of bytes, 0 at the end.
    let read: (_ offset: UInt64, _ buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

/// Goes through the entries of an archive. Every call is made inside `LibArchive.withUTF8Locale`, on any one thread.
final class ArchiveReader {
    struct Header {
        /// Valid until the next call of `next()`.
        let entry: OpaquePointer
        /// Which header of the archive, counted from 0. Unreadable ones count too.
        let ordinal: UInt32
        /// False when libarchive failed for this entry only.
        let isReadable: Bool
    }

    private let archive: OpaquePointer
    private let source: Source
    private var nextOrdinal: UInt32 = 0

    init(_ input: ArchiveInput) throws {
        guard let archive = archive_read_new() else {
            throw VFSError.other(domain: "libarchive", code: Int(ENOMEM), message: "No reader")
        }
        self.archive = archive
        source = Source(input)
        _ = LibArchive.registerReaders(on: archive)
        // By default libarchive hides the files in which macOS keeps attributes.
        archive_read_set_options(archive, "!mac-ext")
        archive_read_set_callback_data(archive, Unmanaged.passUnretained(source).toOpaque())
        archive_read_set_read_callback(archive) { _, source, block in
            Source.from(source).read(block)
        }
        archive_read_set_seek_callback(archive) { _, source, offset, whence in
            Source.from(source).seek(offset, whence)
        }
        guard archive_read_open1(archive) == ARCHIVE_OK else { throw failure() }
    }

    deinit {
        archive_read_free(archive)
    }

    var isZip: Bool { archive_format(archive) & ARCHIVE_FORMAT_BASE_MASK == ARCHIVE_FORMAT_ZIP }

    /// nil at the end of the archive.
    func next() throws -> Header? {
        var entry: OpaquePointer?
        let status = archive_read_next_header(archive, &entry)
        switch status {
        case ARCHIVE_EOF:
            // Between two parts of a gzip file an error of the input looks like the end.
            guard source.error == nil else { throw failure() }
            return nil
        case ARCHIVE_OK, ARCHIVE_WARN, ARCHIVE_FAILED:
            // An error of the input can look like a failure of one entry.
            guard let entry, source.error == nil else { throw failure() }
            defer { nextOrdinal += 1 }
            return Header(entry: entry, ordinal: nextOrdinal, isReadable: status != ARCHIVE_FAILED)
        default: throw failure()
        }
    }

    private func failure() -> any Error {
        if let error = source.error { return error }
        let message = archive_error_string(archive).map { String(cString: $0) } ?? "Unreadable archive"
        let isSevenZip = archive_format(archive) & ARCHIVE_FORMAT_BASE_MASK == ARCHIVE_FORMAT_7ZIP
        // The error number is the same for every such failure.
        if isSevenZip, message.contains("encrypted") { return VFSError.unsupported(operation: "encrypted 7z") }
        if archive_errno(archive) == ENOMEM {
            return VFSError.other(domain: "libarchive", code: Int(ENOMEM), message: message)
        }
        return VFSError.protocolViolation(detail: message)
    }

    /// What libarchive reads from. It keeps the block of the last read, because libarchive uses it until the next one.
    private final class Source {
        private let input: ArchiveInput
        private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 16)
        private var offset: UInt64 = 0
        private var blockSize = Source.firstBlock
        private(set) var error: (any Error)?

        /// Small after a jump, because the index of a zip reads little at each place.
        private static let firstBlock = 4 * 1024

        init(_ input: ArchiveInput) { self.input = input }

        deinit { buffer.deallocate() }

        static func from(_ pointer: UnsafeMutableRawPointer?) -> Source {
            Unmanaged<Source>.fromOpaque(pointer!).takeUnretainedValue()
        }

        func read(_ block: UnsafeMutablePointer<UnsafeRawPointer?>?) -> Int {
            do {
                let count = try input.read(offset, UnsafeMutableRawBufferPointer(rebasing: buffer[..<blockSize]))
                offset += UInt64(count)
                blockSize = min(blockSize * 2, buffer.count)
                block?.pointee = UnsafeRawPointer(buffer.baseAddress)
                return count
            } catch {
                self.error = error
                return Int(ARCHIVE_FATAL)
            }
        }

        func seek(_ distance: Int64, _ whence: Int32) -> Int64 {
            let start =
                switch whence {
                case SEEK_SET: Int64(0)
                case SEEK_CUR: Int64(clamping: offset)
                default: Int64(clamping: input.size)
                }
            let (target, overflow) = start.addingReportingOverflow(distance)
            guard !overflow, target >= 0 else { return Int64(ARCHIVE_FATAL) }
            // Beyond the end is the end, as with a file that libarchive opens itself.
            let position = min(UInt64(target), input.size)
            if position != offset { blockSize = Self.firstBlock }
            offset = position
            return Int64(position)
        }
    }
}
