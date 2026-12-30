import Diagnostics
import Foundation
import SSHTransport

private let log = Log(.engineService)

/// The directory for sockets, which only this user can open (security.md section 5.6).
struct RuntimeDirectory: Sendable {
    /// From the system and not from `TMPDIR`, because the engine does not use its environment.
    static let userTemporaryDirectory = withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX)) {
        confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) > 0 ? String(cString: $0.baseAddress!) : ""
    }

    let path: String

    init(parent: String = RuntimeDirectory.userTemporaryDirectory) throws {
        var template = Array("\(Self.withSlash(parent))cfm-\(getpid())-XXXXXX".utf8CString)
        let created = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!).map { String(cString: $0) } }
        guard let created else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        path = created
    }

    func remove() {
        Self.remove(path)
    }

    /// Removes what engines that ended without `remove()` left in `parent` (security.md section 5.6). Empty directories
    /// are gone when this returns, so an engine that is killed at once has removed them. In the others the task first
    /// ends the ControlMasters, which can take 2 s.
    static func removeStale(in parent: String = RuntimeDirectory.userTemporaryDirectory) -> Task<Void, Never> {
        let parent = withSlash(parent)
        var withFiles: [String] = []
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
            if (try? FileManager.default.contentsOfDirectory(atPath: parent + name))?.isEmpty == true {
                remove(parent + name)
            } else {
                withFiles.append(parent + name)
            }
        }
        return Task.detached { [withFiles] in
            for directory in withFiles {
                await SSHStaleMasters.end(in: directory)
                remove(directory)
            }
        }
    }

    private static func withSlash(_ parent: String) -> String {
        parent.hasSuffix("/") ? parent : parent + "/"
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
