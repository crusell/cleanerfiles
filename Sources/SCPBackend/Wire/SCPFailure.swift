import Diagnostics
import Foundation
import VFS

/// The error table of protocols.md section 5.6.
package enum SCPFailure {
    /// By the first line of `text`; nil when no row fits and the status is not 127. Without a status, as for the text of
    /// an scp record, it is never `unsupported`.
    package static func known(_ text: Data, status: Int32?, path: VFSPath, command: String) -> VFSError? {
        // Only the status: `not found` can also be about a file.
        if status == 127 { return .unsupported(operation: command) }
        let line = Data(firstLine(text).map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 })
        // The message stands last. What is before it can be the path, with the text of any row in it.
        var last: (end: Data.Index, error: VFSError)?
        for (message, error) in rows(path) {
            guard let end = line.range(of: Data(message.utf8), options: .backwards)?.upperBound else { continue }
            if end > last?.end ?? line.startIndex { last = (end, error) }
        }
        return last?.error
    }

    /// The same, with `other` for the last row.
    package static func error(_ text: Data, status: Int32, path: VFSPath, command: String) -> VFSError {
        known(text, status: status, path: path, command: command) ?? other(text, code: Int(status))
    }

    /// Standard error after the line with the marker, so without what start-up files of the shell print. All of it when
    /// the marker is missing, because only the last 16 KiB are kept.
    package static func text(ofStandardError data: Data, after startMarker: Data) -> Data {
        guard let marker = data.range(of: startMarker + "\n".utf8) else { return data }
        return data[marker.upperBound...]
    }

    static func other(_ text: Data, code: Int) -> VFSError {
        .other(
            domain: "scp", code: code,
            message: ServerText.cleaned(String(decoding: firstLine(text), as: UTF8.self)))
    }

    /// A mistake of the caller.
    static func misuse(_ message: String) -> VFSError { .other(domain: "scp", code: 0, message: message) }

    private static func firstLine(_ text: Data) -> Data {
        text.prefix { $0 != UInt8(ascii: "\n") }
    }

    private static func rows(_ path: VFSPath) -> [(message: String, error: VFSError)] {
        [
            ("no such file or directory", .notFound(path)),
            ("permission denied", .permissionDenied(path)),
            ("operation not permitted", .permissionDenied(path)),
            ("file exists", .alreadyExists(path)),
            ("directory not empty", .directoryNotEmpty(path)),
            ("not a directory", .notADirectory(path)),
            ("is a directory", .isADirectory(path)),
            ("not a regular file", .isADirectory(path)),
            ("no space left on device", .insufficientSpace),
            // Also in `Disk quota exceeded`.
            ("quota exceeded", .quotaExceeded),
            ("read-only file system", .readOnly),
            // A loop of links leads nowhere, as the SFTP server of OpenSSH says of one.
            ("symbolic link loop", .notFound(path)),
            ("too many levels of symbolic links", .notFound(path)),
        ]
    }
}
