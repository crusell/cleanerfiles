import Diagnostics
import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

private let log = Log(.sshTransport)

/// The lines that `remove` took away, and their dates.
struct RemovedKnownHosts: Sendable, Equatable {
    fileprivate var lines: [Data]
    fileprivate var dates: [String: Date]
}

/// The app's own known-hosts file and, beside it, the dates when its keys were trusted (security.md sections 6.1 and
/// 6.3). One actor makes all edits. No other known-hosts file is ever written.
///
/// An edit writes a new file and renames it over the old one. `ssh` may append to the file at the same moment; a key
/// that is lost that way is asked about again. The dates play no part in a trust decision.
public actor KnownHostsStore {
    public nonisolated let path: String
    private let datesPath: String

    /// The sidecar `known_hosts.meta.json` is in the same folder. Reads and creates nothing.
    public init(path: String) {
        self.path = path
        datesPath = "\((path as NSString).deletingLastPathComponent)/known_hosts.meta.json"
    }

    /// The plain entries of the file, in its order. A file that does not exist gives none.
    public func list() throws(VFSError) -> [KnownHost] {
        let dates = dates()
        return try Self.lines(of: path).compactMap(KnownHostsLine.init).map { line in
            var entry = line.knownHost
            entry.trustedAt = dates[Self.dateKey(entry)]
            return entry
        }
    }

    /// Removes every line with this host pattern, key type and fingerprint, and its date. No such line is no error.
    public func forget(_ entry: KnownHost) throws(VFSError) {
        var wanted = entry
        wanted.trustedAt = nil
        _ = try remove(from: Self.lines(of: path)) { $0.knownHost == wanted }
    }

    /// Before an `ssh` starts: creates the folder (0700) and an empty file (0600) when they are missing.
    func prepare() throws(VFSError) {
        let folder = (path as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: folder) {
            do {
                try FileManager.default.createDirectory(
                    atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                let error = error as NSError
                throw .other(domain: error.domain, code: error.code, message: "Could not create the folder")
            }
        }
        if !FileManager.default.fileExists(atPath: path) {
            try Self.create(path, with: Data())
        }
    }

    /// Whether the file has exactly this key for `host`; if so, records the date. A sidecar that cannot be written is
    /// only logged.
    func recordTrust(host: String, fingerprint: String, at date: Date = Date()) -> Bool {
        let trusted = ((try? Self.lines(of: path)) ?? []).compactMap(KnownHostsLine.init)
            .filter { $0.names(host) && $0.fingerprint == fingerprint }
        guard !trusted.isEmpty else { return false }
        changeDates { dates in
            for line in trusted { dates[Self.dateKey(line.knownHost)] = date }
        }
        return true
    }

    /// Copies the line with this host and fingerprint from the scratch file `source` and records the date. True also
    /// when the file has it already. False when it is not there or cannot be saved.
    func adopt(host: String, fingerprint: String, from source: String) -> Bool {
        if recordTrust(host: host, fingerprint: fingerprint) { return true }
        do throws(VFSError) {
            let found = try Self.lines(of: source).first { line in
                guard let entry = KnownHostsLine(line) else { return false }
                return entry.names(host) && entry.fingerprint == fingerprint
            }
            guard let found else { return false }
            try Self.replace(path, with: Self.appending([found], to: Self.lines(of: path)))
        } catch {
            log.warning("Could not save a trusted host key")
            return false
        }
        return recordTrust(host: host, fingerprint: fingerprint)
    }

    /// The changed key that `ssh` named, if line `line` (from 1) of OUR file really is a plain entry for `host`, of
    /// the type `keyType` and with a fingerprint other than `offered`. Otherwise nil. Changes nothing.
    func replaceableKey(
        host: String, line: Int, keyType: String, offered: String
    ) -> (fingerprint: String, trustedAt: Date?)? {
        guard let lines = try? Self.lines(of: path),
            let old = Self.oldKey(in: lines, host: host, line: line, keyType: keyType, offered: offered)
        else { return nil }
        return (old.fingerprint, dates()[Self.dateKey(old.knownHost)])
    }

    /// As `ssh-keygen -R`: removes every plain line that names `host`. First checks the same as `replaceableKey`;
    /// throws `hostKeyRejected` and changes nothing when that gives nil. Returns what it removed.
    func remove(host: String, line: Int, keyType: String, offered: String) throws(VFSError) -> RemovedKnownHosts {
        let lines = try Self.lines(of: path)
        guard Self.oldKey(in: lines, host: host, line: line, keyType: keyType, offered: offered) != nil else {
            throw .hostKeyRejected
        }
        return try remove(from: lines) { $0.names(host) }
    }

    /// Writes `lines` without the entries that match, if there are any, and takes away their dates.
    private func remove(
        from lines: [Data], where matches: (KnownHostsLine) -> Bool
    ) throws(VFSError) -> RemovedKnownHosts {
        var kept: [Data] = []
        var removed = RemovedKnownHosts(lines: [], dates: [:])
        let dates = dates()
        for line in lines {
            if let entry = KnownHostsLine(line), matches(entry) {
                removed.lines.append(line)
                let key = Self.dateKey(entry.knownHost)
                removed.dates[key] = dates[key]
            } else {
                kept.append(line)
            }
        }
        guard !removed.lines.isEmpty else { return removed }
        try Self.replace(path, with: Data(kept.joined()))
        changeDates { dates in
            for key in removed.dates.keys { dates[key] = nil }
        }
        return removed
    }

    /// Puts them back, with their dates.
    func restore(_ removed: RemovedKnownHosts) throws(VFSError) {
        try Self.replace(path, with: Self.appending(removed.lines, to: Self.lines(of: path)))
        changeDates { $0.merge(removed.dates) { _, removed in removed } }
    }

    /// The fingerprint of the key in a line of a known-hosts file that is not ours, for display only. nil when the line
    /// is no entry of this key type.
    nonisolated static func fingerprint(file: String, line: Int, keyType: String) -> String? {
        guard let lines = try? lines(of: file), lines.indices.contains(line - 1),
            let entry = KnownHostsLine(lines[line - 1]), entry.hasType(keyType)
        else { return nil }
        return entry.fingerprint
    }

    private static func oldKey(
        in lines: [Data], host: String, line: Int, keyType: String, offered: String
    ) -> KnownHostsLine? {
        guard line >= 1, line <= lines.count, let entry = KnownHostsLine(lines[line - 1]), entry.names(host),
            entry.hasType(keyType), entry.fingerprint != offered
        else { return nil }
        return entry
    }

    // MARK: The dates

    /// No field of a line has a space in it.
    private static func dateKey(_ host: KnownHost) -> String {
        "\(host.hostPattern) \(host.keyType) \(host.fingerprint)"
    }

    /// None when the sidecar is missing or damaged.
    private func dates() -> [String: Date] {
        guard let data = try? Self.contents(of: datesPath) else { return [:] }
        return (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
    }

    private func changeDates(_ change: (inout [String: Date]) -> Void) {
        let old = dates()
        var new = old
        change(&new)
        guard new != old else { return }
        do {
            try Self.replace(datesPath, with: JSONEncoder().encode(new))
        } catch {
            log.warning("Could not save the dates of the trusted host keys")
        }
    }

    // MARK: Files

    /// nil when there is no such file.
    private static func contents(of path: String) throws(VFSError) -> Data? {
        // O_NONBLOCK: opening a FIFO must not wait for a writer.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw .posix(errno)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            return try file.readToEnd() ?? Data()
        } catch {
            throw .posix(EIO)
        }
    }

    private static func lines(of path: String) throws(VFSError) -> [Data] {
        KnownHostsLine.lines(of: try contents(of: path) ?? Data())
    }

    /// `added` after `lines`, each on a line of its own, also when the last one had no newline.
    private static func appending(_ added: [Data], to lines: [Data]) -> Data {
        var content = Data(lines.joined())
        for line in added {
            if let last = content.last, last != 0x0A { content.append(0x0A) }
            content.append(line)
        }
        if let last = content.last, last != 0x0A { content.append(0x0A) }
        return content
    }

    /// Writes a new file and renames it to `path`, so a symbolic link there is replaced and never written through.
    private static func replace(_ path: String, with content: Data) throws(VFSError) {
        let temporary = "\(path).\(UUID().uuidString)"
        try create(temporary, with: content)
        guard rename(temporary, path) == 0 else {
            let code = errno
            unlink(temporary)
            throw .posix(code)
        }
    }

    /// A new file with mode 0600, whatever the umask is.
    static func create(_ path: String, with content: Data) throws(VFSError) {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .posix(errno) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fchmod(descriptor, 0o600) == 0 else {
            let code = errno
            unlink(path)
            throw .posix(code)
        }
        do {
            try file.write(contentsOf: content)
            try file.close()
        } catch {
            unlink(path)
            throw .posix(EIO)
        }
    }
}
