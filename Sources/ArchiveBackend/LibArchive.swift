import CArchive
import Darwin
import VFS

/// The bundled libarchive, limited to the formats of ADR 0010 and to built-in filters.
enum LibArchive {
    /// For example "libarchive 3.8.12".
    static var version: String { String(cString: archive_version_string()) }

    /// Registers the readers on `archive` and returns libarchive's status for each. ARCHIVE_WARN from a filter means
    /// that it would run an external program.
    static func registerReaders(on archive: OpaquePointer) -> [(name: String, status: Int32)] {
        [
            ("zip", archive_read_support_format_zip(archive)),
            ("tar", archive_read_support_format_tar(archive)),
            ("7zip", archive_read_support_format_7zip(archive)),
            ("gzip", archive_read_support_filter_gzip(archive)),
            ("bzip2", archive_read_support_filter_bzip2(archive)),
            ("xz", archive_read_support_filter_xz(archive)),
            ("zstd", archive_read_support_filter_zstd(archive)),
        ]
    }

    /// The statuses of `registerReaders` on a new reader.
    static func readerStatuses() -> [(name: String, status: Int32)] {
        guard let reader = archive_read_new() else { return [] }
        defer { archive_read_free(reader) }
        return registerReaders(on: reader)
    }

    /// The stored name bytes of every entry of an archive held in memory. nil for a name libarchive could not convert.
    static func entryNames(of archive: [UInt8]) throws -> [[UInt8]?] {
        // In the C locale non-ASCII names are lost. The locale belongs to this thread, so nothing here may suspend.
        guard let utf8 = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nil) else {
            throw VFSError.other(domain: "libarchive", code: Int(errno), message: "No UTF-8 locale")
        }
        let previous = uselocale(utf8)
        defer {
            uselocale(previous)
            freelocale(utf8)
        }

        guard let reader = archive_read_new() else {
            throw VFSError.other(domain: "libarchive", code: Int(ENOMEM), message: "No reader")
        }
        defer { archive_read_free(reader) }
        _ = registerReaders(on: reader)

        return try archive.withUnsafeBytes { bytes in
            guard archive_read_open_memory(reader, bytes.baseAddress, bytes.count) == ARCHIVE_OK else {
                throw failure(of: reader)
            }
            var names: [[UInt8]?] = []
            var entry: OpaquePointer?
            while true {
                switch archive_read_next_header(reader, &entry) {
                case ARCHIVE_EOF:
                    return names
                case ARCHIVE_OK, ARCHIVE_WARN:
                    let name = archive_entry_pathname(entry)
                    names.append(name.map { [UInt8](UnsafeRawBufferPointer(start: $0, count: strlen($0))) })
                default:
                    throw failure(of: reader)
                }
            }
        }
    }

    private static func failure(of reader: OpaquePointer) -> VFSError {
        .other(
            domain: "libarchive",
            code: Int(archive_errno(reader)),
            message: archive_error_string(reader).map { String(cString: $0) } ?? ""
        )
    }
}

/// Keeps the library in a release engine. Nothing calls it yet, so the linker would strip all of it, and the checks
/// that it links and loads in the engine would prove nothing. M7-T02 or the first caller in EngineService removes this.
@used private let keepReaders: @convention(c) () -> OpaquePointer? = {
    guard let reader = archive_read_new() else { return nil }
    _ = LibArchive.registerReaders(on: reader)
    return reader
}
