import Diagnostics
import Foundation

private let log = Log(.engineService)

/// The directory for sockets, which only this user can open (security.md section 5.6).
struct RuntimeDirectory: Sendable {
    /// From the system and not from `TMPDIR`, because the engine does not use its environment.
    static let userTemporaryDirectory = withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX)) {
        confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) > 0 ? String(cString: $0.baseAddress!) : ""
    }

    let path: String

    /// Also removes what engines that ended without `remove()` left in `parent`.
    init(parent: String = RuntimeDirectory.userTemporaryDirectory) throws {
        let parent = parent.hasSuffix("/") ? parent : parent + "/"
        Self.removeStaleDirectories(in: parent)

        var template = Array("\(parent)cfm-\(getpid())-XXXXXX".utf8CString)
        let created = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!).map { String(cString: $0) } }
        guard let created else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        path = created
    }

    func remove() {
        Self.remove(path)
    }

    private static func removeStaleDirectories(in parent: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] {
            // The prefix first, because the folder can have thousands of names.
            guard name.hasPrefix("cfm-"), let match = name.wholeMatch(of: /cfm-([0-9]+)-[A-Za-z0-9]{6}/),
                let process = pid_t(match.1), process > 0,
                kill(process, 0) == -1, errno == ESRCH
            else { continue }
            var status = stat()
            // `lstat`, so that a symbolic link is not taken for a directory.
            guard lstat(parent + name, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid()
            else { continue }
            remove(parent + name)
        }
    }

    /// `removeItem` deletes symbolic links and does not follow them.
    private static func remove(_ path: String) {
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            log.warning("Could not remove the runtime directory \(.path(path))")
        }
    }
}
