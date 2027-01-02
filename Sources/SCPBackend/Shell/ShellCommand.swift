import Foundation
import VFS

/// A finished command for an exec channel (protocols.md sections 5.2, 5.3 and 5.5). Every command that the backend sends
/// is made here, by the one initialiser that quotes a script for the login shell.
package struct ShellCommand: Equatable, Sendable {
    /// Dropbear closes the whole connection on a longer one.
    package static let maximumLength = 9_000

    /// The line that must come back unchanged after `CFM-PROBE-1`; pass it to `ServerProbe(output:fixedString:)`. It has
    /// what a login shell may treat in its own way between single quotes.
    package static let probeString = #"CFM \ \\ ! \! ' \' quoting"#

    package let bytes: Data
    /// 32 hexadecimal digits. The script prints them and a newline on standard output and on standard error before
    /// anything else, so what stands before them is not its output.
    package let startMarker: Data
    /// The same after the output, on standard output only. nil for an upload and a download, whose output is a protocol.
    package let endMarker: Data?

    private init(_ script: ShellScript, hasEndMarker: Bool = true) throws {
        let start = Self.randomMarker()
        let end = Self.randomMarker()
        // The script can use `exit`, so it runs in a subshell where a line follows it.
        let (before, after) = hasEndMarker ? ("( ", " ); rc=$?; echo \(end); exit $rc") : ("", "")
        let setUp = "LC_ALL=C; export LC_ALL; TZ=UTC0; export TZ; echo \(start); echo \(start) >&2; "
        let whole = Array((setUp + before).utf8) + script.bytes + Array(after.utf8)
        bytes = Data(Array("sh -c ".utf8) + outerQuoted(whole))
        startMarker = Data(start.utf8)
        endMarker = hasEndMarker ? Data(end.utf8) : nil
        guard bytes.count <= Self.maximumLength else { throw VFSError.nameInvalid(script.longestName) }
    }

    /// 128 random bits, so that a server cannot have text ready that looks like a marker.
    private static func randomMarker() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(Int.random(in: 0..<16, using: &generator), radix: 16) }.joined()
    }
}

// MARK: - The commands

extension ShellCommand {
    package static func probe() throws -> ShellCommand {
        try ShellCommand(
            #"""
            echo CFM-PROBE-1; printf "%s\n" \#(ShellOperand(own: probeString)); command -v scp; \#
            ls \#(options(.gnu)) -- / >/dev/null 2>&1; echo gnu=$?; \#
            ls \#(options(.bsd)) -- / >/dev/null 2>&1; echo bsd=$?; \#
            ls \#(options(.busybox)) -- / >/dev/null 2>&1; echo busybox=$?; \#
            df -Pk -- / >/dev/null 2>&1; echo df=$?; pwd
            """#)
    }

    package static func list(_ folder: VFSPath, as variant: ListingVariant) throws -> ShellCommand {
        try ShellCommand("ls \(options(variant)) -- \(ShellOperand(folder, asFolder: true))")
    }

    /// The second pass over a BusyBox folder. `RecoveryPass` reads the records, and `ShellListingLine.isListedAgain`
    /// must agree with the choice of names here.
    package static func recoverNames(in folder: VFSPath) throws -> ShellCommand {
        // Whether a target follows is decided by what `ls` printed, because the parser goes by that too. A link that
        // vanishes after that has an empty target; one that is there but cannot be read fails the pass.
        try ShellCommand(
            #"""
            cd -- \#(ShellOperand(folder)) || exit; st=0; for f in * .[!.]* ..?*; do \#
            r=; case $f in *[!\ -~]*|*\?*) r=1;; esac; [ -L "$f" ] && r=1; \#
            if [ "$r" ] && { [ -e "$f" ] || [ -L "$f" ]; }; then \#
            if l=$(ls \#(options(.busybox)) -d -- "$f"); then printf "%s/%s\n" "$f" "$l"; \#
            case $l in l*) readlink -- "$f" 2>/dev/null || { echo; [ -L "$f" ] && st=1; };; esac; \#
            else st=1; fi; fi; done; exit $st
            """#)
    }

    package static func stat(
        _ path: VFSPath, as variant: ListingVariant, followSymlinks: Bool
    ) throws -> ShellCommand {
        let link: ShellScript = followSymlinks ? "-d -L" : "-d"
        return try ShellCommand("ls \(options(variant)) \(link) -- \(ShellOperand(path))")
    }

    package static func download(_ path: VFSPath) throws -> ShellCommand {
        try ShellCommand("scp -f -- \(ShellOperand(path))", hasEndMarker: false)
    }

    /// `scp -t` would write into a folder and report success. `settingPermissions` is for permissions that were asked
    /// for: with `-p` scp gives an existing file the mode of the C record, so a private one would become readable for
    /// everybody. A T record needs no `-p`.
    package static func upload(to path: VFSPath, overwrite: Bool, settingPermissions: Bool) throws -> ShellCommand {
        let path = try ShellOperand(path)
        let isFolder: ShellScript = #"if [ -d \#(path) ]; then echo "Is a directory" >&2; exit 21; fi; "#
        let exists: ShellScript = overwrite ? "" : unlessExists(path)
        let options: ShellScript = settingPermissions ? "-t -p" : "-t"
        return try ShellCommand("\(isFolder)\(exists)scp \(options) -- \(path)", hasEndMarker: false)
    }

    package static func createDirectory(_ path: VFSPath) throws -> ShellCommand {
        try ShellCommand("mkdir -- \(ShellOperand(path))")
    }

    /// A missing path fails: `rm -f` alone would end with 0.
    package static func remove(_ path: VFSPath) throws -> ShellCommand {
        let path = try ShellOperand(path)
        return try ShellCommand(
            #"""
            if [ -d \#(path) ] && [ ! -L \#(path) ]; then rmdir -- \#(path); \#
            elif [ -e \#(path) ] || [ -L \#(path) ]; then rm -f -- \#(path); \#
            else echo "No such file or directory" >&2; exit 1; fi
            """#)
    }

    package static func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) throws -> ShellCommand {
        let from = try ShellOperand(from)
        let to = try ShellOperand(to)
        // `mv` would move into a folder, also into one that a link leads to.
        let guardLine: ShellScript =
            overwrite ? #"if [ -d \#(to) ]; then echo "File exists" >&2; exit 17; fi; "# : unlessExists(to)
        return try ShellCommand("\(guardLine)mv -f -- \(from) \(to)")
    }

    package static func setPermissions(_ mode: UInt16, of path: VFSPath) throws -> ShellCommand {
        let octal = ShellOperand(own: String(mode & 0o7777, radix: 8))
        return try ShellCommand("chmod -- \(octal) \(ShellOperand(path))")
    }

    /// `seconds` since 1970. Without the check and `-c`, `touch` would make a file that is not there.
    package static func setModified(_ seconds: Int64, of path: VFSPath) throws -> ShellCommand {
        guard let time = touchTime(seconds) else {
            throw VFSError.unsupported(operation: "modification time outside the years 1 to 9999")
        }
        let path = try ShellOperand(path)
        return try ShellCommand(
            #"""
            if [ ! -e \#(path) ]; then echo "No such file or directory" >&2; exit 1; fi; \#
            touch -c -t \#(ShellOperand(own: time)) -- \#(path)
            """#)
    }

    package static func freeSpace(at path: VFSPath) throws -> ShellCommand {
        try ShellCommand("df -Pk -- \(ShellOperand(path))")
    }

    /// The target of a link as bytes, with a newline after it.
    package static func readLink(_ path: VFSPath) throws -> ShellCommand {
        try ShellCommand("readlink -- \(ShellOperand(path))")
    }

    package static func createSymlink(at path: VFSPath, target: String) throws -> ShellCommand {
        let path = try ShellOperand(path)
        return try ShellCommand("\(unlessExists(path))ln -s -- \(ShellOperand(linkTarget: target)) \(path)")
    }

    // MARK: Parts

    private static func options(_ variant: ListingVariant) -> ShellScript {
        switch variant {
        case .gnu: "-lan --time-style=+%s --quoting-style=c"
        case .bsd: "-lan -B -D %s"
        case .busybox: "-lan --full-time"
        case .plain: "-lan"
        }
    }

    private static func unlessExists(_ path: ShellOperand) -> ShellScript {
        #"if [ -e \#(path) ] || [ -L \#(path) ]; then echo "File exists" >&2; exit 17; fi; "#
    }

    /// `CCYYMMDDhhmm.SS` in UTC; nil outside the years 1 to 9999.
    private static func touchTime(_ seconds: Int64) -> String? {
        guard (-62_135_596_800...253_402_300_799).contains(seconds) else { return nil }
        var time = time_t(seconds)
        var date = tm()
        gmtime_r(&time, &date)
        let parts = [date.tm_mon + 1, date.tm_mday, date.tm_hour, date.tm_min].map { padded($0, to: 2) }
        return padded(date.tm_year + 1_900, to: 4) + parts.joined() + "." + padded(date.tm_sec, to: 2)
    }
}

/// With zeros before it up to `width` digits.
func padded(_ number: some BinaryInteger, to width: Int, radix: Int = 10) -> String {
    let digits = String(number, radix: radix)
    return String(repeating: "0", count: width - digits.count) + digits
}
