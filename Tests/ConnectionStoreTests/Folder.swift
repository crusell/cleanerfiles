import ConnectionStore
import Foundation
import Synchronization
import VFS

/// A before-rename hook that throws on chosen writes, counted from 1 after `arm`.
final class CrashHook: Sendable {
    private struct Crash: Error {}
    private let state = Mutex<(count: Int, fails: @Sendable (Int) -> Bool)>((0, { _ in false }))

    func arm(_ fails: @escaping @Sendable (Int) -> Bool) {
        state.withLock { $0 = (0, fails) }
    }

    func run() throws {
        let crash = state.withLock { state in
            state.count += 1
            return state.fails(state.count)
        }
        if crash {
            throw Crash()
        }
    }
}

/// A temporary Store folder whose libraries can be made to fail between write and rename. It does not exist until
/// something is written.
struct Folder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cfm-library-\(UUID().uuidString)")
    let hook = CrashHook()

    func open() throws -> ConnectionLibrary {
        let hook = hook
        return try ConnectionLibrary(directory: url, home: "/Users/test", beforeRename: { try hook.run() })
    }

    func data(_ name: String) -> Data? {
        try? Data(contentsOf: url.appendingPathComponent(name))
    }

    func write(_ name: String, _ data: Data) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try data.write(to: url.appendingPathComponent(name))
    }

    /// Every file below the folder, hidden ones too.
    func files() throws -> [String: Data] {
        var files: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
            var isDirectory: ObjCBool = false
            let file = url.appendingPathComponent(path)
            _ = FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory)
            if !isDirectory.boolValue {
                files[path] = try Data(contentsOf: file)
            }
        }
        return files
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

func connection(_ name: String, group: UUID? = nil, host: String = "h", at sortIndex: Int = 0) -> ConnectionSpec {
    var spec = ConnectionSpec(name: name, protocol: .sftp, host: host)
    spec.groupID = group
    spec.sortIndex = sortIndex
    return spec
}

extension ConnectionSpec {
    mutating func becomeSMB() {
        var smb = SMBOptions()
        smb.share = "cfm share"
        `protocol` = .smb
        options = .smb(smb)
    }
}
