import CArchive
import Darwin
import Diagnostics
import VFS

/// The bytes of an archive.
struct ArchiveInput {
    let size: UInt64
    /// Throws when the work is to stop. Called before each reading, and again and again while little input unpacks to
    /// much.
    var checkCancellation: () throws -> Void
    private let content: (_ offset: UInt64, _ buffer: UnsafeMutableRawBufferPointer) throws -> Int

    init(
        size: UInt64, checkCancellation: @escaping () throws -> Void = {},
        read: @escaping (_ offset: UInt64, _ buffer: UnsafeMutableRawBufferPointer) throws -> Int
    ) {
        self.size = size
        self.checkCancellation = checkCancellation
        content = read
    }

    /// Fills the buffer from an offset and returns the number of bytes, 0 at the end.
    func read(_ offset: UInt64, _ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try checkCancellation()
        return try content(offset, buffer)
    }
}

/// An encrypted entry could not be read with the password, or there was none.
struct WrongPassword: Error {}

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
    /// The entry of the last header; nil before the first.
    private(set) var ordinal: UInt32?
    /// Whether the content of that entry is encrypted.
    private var isEncrypted = false

    init(_ input: ArchiveInput, password: Secret? = nil) throws {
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
        password?.withUnsafeBytes { bytes in
            // libarchive takes a C string, and keeps a copy until the reader is closed.
            withUnsafeTemporaryAllocation(of: CChar.self, capacity: bytes.count + 1) { text in
                UnsafeMutableRawBufferPointer(text).copyBytes(from: bytes)
                text[bytes.count] = 0
                archive_read_add_passphrase(archive, text.baseAddress)
                memset_s(text.baseAddress, text.count, 0, text.count)
            }
        }
        guard archive_read_open1(archive) == ARCHIVE_OK else { throw failure() }
    }

    deinit {
        archive_read_free(archive)
    }

    var isZip: Bool { archive_format(archive) & ARCHIVE_FORMAT_BASE_MASK == ARCHIVE_FORMAT_ZIP }

    /// nil at the end of the archive.
    func next() throws -> Header? {
        isEncrypted = false
        try skipContent()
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
            isEncrypted = archive_entry_is_data_encrypted(entry) != 0
            let ordinal = ordinal.map { $0 + 1 } ?? 0
            self.ordinal = ordinal
            return Header(entry: entry, ordinal: ordinal, isReadable: status != ARCHIVE_FAILED)
        default: throw failure()
        }
    }

    /// libarchive would skip the content of an entry in one call, which can take many seconds: 5 KB of bzip2 can unpack
    /// to 6 GB. Without a filter it seeks.
    private func skipContent() throws {
        guard ordinal != nil, archive_filter_count(archive) > 1 else { return }
        var status = ARCHIVE_OK
        while status == ARCHIVE_OK {
            try source.input.checkCancellation()
            var block: UnsafeRawPointer?
            var count = 0
            var offset: Int64 = 0
            status = archive_read_data_block(archive, &block, &count, &offset)
        }
        // An entry that cannot be read, such as an encrypted one in a zip.gz, is no obstacle.
        guard status != ARCHIVE_FATAL, source.error == nil else { throw failure() }
    }

    /// Fills the buffer from the content of the entry. Returns less only at its end.
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = archive_read_data(archive, buffer.baseAddress, buffer.count)
        guard count >= 0, source.error == nil else { throw failure() }
        return count
    }

    /// What went wrong in the last call.
    func failure() -> any Error {
        if let error = source.error { return error }
        let message = archive_error_string(archive).map { String(cString: $0) } ?? "Unreadable archive"
        func says(_ words: String...) -> Bool { words.contains { message.contains($0) } }
        // The error number is the same for all of these.
        let isSevenZip = archive_format(archive) & ARCHIVE_FORMAT_BASE_MASK == ARCHIVE_FORMAT_7ZIP
        if isSevenZip, says("encrypted") { return VFSError.unsupported(operation: "encrypted 7z") }
        if archive_errno(archive) == ENOMEM {
            return VFSError.other(domain: "libarchive", code: Int(ENOMEM), message: message)
        }
        if says("nsupported", "not supported") {
            return VFSError.unsupported(operation: "this compression or encryption method")
        }
        return says("Truncated") ? VFSError.protocolViolation(detail: message) : damage(message)
    }

    /// The error for content that is not what it should be. A wrong password can pass the first check, and what it
    /// decrypts to then fails in one way or another.
    func damage(_ detail: String) -> any Error {
        isEncrypted ? WrongPassword() : VFSError.protocolViolation(detail: detail)
    }

    /// What libarchive reads from. It keeps the block of the last read, because libarchive uses it until the next one.
    private final class Source {
        let input: ArchiveInput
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
