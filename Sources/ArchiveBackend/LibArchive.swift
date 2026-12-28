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

    /// Runs `body`, which calls libarchive, with a UTF-8 locale: in the C locale non-ASCII names are lost. The locale
    /// belongs to this thread, so `body` cannot suspend.
    static func withUTF8Locale<T>(_ body: () throws -> T) throws -> T {
        guard let utf8 = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nil) else {
            throw VFSError.other(domain: "libarchive", code: Int(errno), message: "No UTF-8 locale")
        }
        let previous = uselocale(utf8)
        defer {
            uselocale(previous)
            freelocale(utf8)
        }
        return try body()
    }
}
