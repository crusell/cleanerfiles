import Foundation
import VFS

/// How the server's `ls` is called and read (protocols.md section 5.5).
/// The order is the one in which the probe prefers them.
package enum ListingVariant: String, CaseIterable, Sendable { case gnu, bsd, busybox, plain }

/// What the probe command found out about the server (protocols.md section 5.2).
package struct ServerProbe: Equatable, Sendable {
    /// Far more than the probe prints: what is longer is not its output.
    private static let outputLimit = 64 * 1024

    package let listing: ListingVariant
    package let hasFreeSpace: Bool
    package let home: VFSPath

    /// `output` is what the probe printed. `fixedString` is the line that must come back unchanged after `CFM-PROBE-1`.
    package init(output: Data, fixedString: String) throws {
        guard output.count <= Self.outputLimit else { throw Self.violation("probe output too long") }
        var rest = ArraySlice<UInt8>(output)
        func nextLine() -> ArraySlice<UInt8>? {
            guard !rest.isEmpty else { return nil }
            let end = rest.firstIndex(of: UInt8(ascii: "\n")) ?? rest.endIndex
            defer { rest = rest[end...].dropFirst() }
            return rest[..<end]
        }

        // Start-up files can print before the script does.
        var line = nextLine()
        while let other = line, !other.elementsEqual("CFM-PROBE-1".utf8) { line = nextLine() }
        guard line != nil, let echo = nextLine(), echo.elementsEqual(fixedString.utf8) else {
            throw VFSError.unsupported(operation: "POSIX shell")
        }

        // What `command -v scp` printed stands before the first status.
        var hasSCP = false
        line = nextLine()
        while let other = line, !other.starts(with: "gnu=".utf8) {
            hasSCP = hasSCP || !other.isEmpty
            line = nextLine()
        }
        guard line != nil else { throw Self.violation("probe status missing") }
        guard hasSCP else { throw VFSError.unsupported(operation: "scp on server") }

        func succeeded(_ name: String, _ line: ArraySlice<UInt8>?) throws -> Bool {
            let prefix = "\(name)=".utf8
            guard let line, line.starts(with: prefix) else { throw Self.violation("probe status missing") }
            let status = line.dropFirst(prefix.count)
            guard !status.isEmpty, status.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
            else { throw Self.violation("probe status malformed") }
            return status.allSatisfy { $0 == UInt8(ascii: "0") }
        }
        let gnu = try succeeded("gnu", line)
        let bsd = try succeeded("bsd", nextLine())
        let busybox = try succeeded("busybox", nextLine())
        hasFreeSpace = try succeeded("df", nextLine())
        listing = gnu ? .gnu : bsd ? .bsd : busybox ? .busybox : .plain

        // The rest is what `pwd` printed. A folder name can hold a newline, so only the last one is the terminator.
        if rest.last == UInt8(ascii: "\n") { rest = rest.dropLast() }
        guard rest.first == UInt8(ascii: "/") else { throw Self.violation("home folder is not an absolute path") }
        do {
            home = try VFSPath(components: rest.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) })
        } catch {
            // The error from VFSPath carries the name, which is server text.
            throw Self.violation("home folder is not a valid path")
        }
    }

    private static func violation(_ detail: String) -> VFSError {
        .protocolViolation(detail: detail)
    }
}
