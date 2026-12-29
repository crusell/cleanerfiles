import Foundation
import TestSupport

#if canImport(Glibc)
    import Glibc
#endif

/// Evaluates the raw bytes of a command as a login shell on a server does, with `<shell> -c`, in a temporary folder of
/// its own. The commands under test hold hostile names, so if the quoting is wrong they must still do no harm:
/// `PATH` has only stubs, which print their arguments, and nothing of the environment is inherited.
final class LocalShell: Sendable {
    /// A shell that a server's user can have as login shell.
    enum Login: String, CaseIterable {
        case sh, bash, dash, zsh, tcsh, fish

        var url: URL? {
            ["/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
                .map { URL(filePath: $0).appending(path: rawValue) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
        var isInstalled: Bool { url != nil }

        /// Without start-up files.
        fileprivate var flags: [String] {
            switch self {
            case .sh, .dash: []
            case .bash: ["--noprofile", "--norc"]
            case .zsh, .tcsh: ["-f"]
            case .fish: ["--no-config"]
            }
        }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    struct Result {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    /// The locale in which the login shell reads the command.
    static let locales = ["C", utf8Locale]
    #if canImport(Darwin)
        static let utf8Locale = "en_US.UTF-8"
    #else
        static let utf8Locale = "C.UTF-8"
    #endif

    /// The working folder and `HOME` of the shell. It starts empty.
    let home: URL
    private let root: URL
    private let stubs: URL
    private let path: String

    /// `inner` is what the server has as `sh`. `usesSystemPrograms` is only for the probe, which looks and writes nothing.
    init(inner: Login = .sh, usesSystemPrograms: Bool = false) throws {
        guard let sh = inner.url else { throw Failure(description: "\(inner) is not installed") }
        root = FileManager.default.temporaryDirectory.appending(path: "cfm-shell-\(UUID().uuidString)")
        home = root.appending(path: "home")
        stubs = root.appending(path: "stubs")
        path = usesSystemPrograms ? "/usr/bin:/bin" : stubs.path
        do {
            for folder in [home, stubs] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try FileManager.default.createSymbolicLink(
                at: stubs.appending(path: "sh"), withDestinationURL: sh)
            for name in ["ls", "mkdir", "rmdir", "rm", "mv", "chmod", "touch", "ln", "df", "scp", "readlink"] {
                try stub(name, #"printf '%s\0' \#(name) "$@""#)
            }
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Replaces the stub of a program. `script` can use only what is built into `sh`.
    func stub(_ name: String, _ script: String) throws {
        let file = stubs.appending(path: name)
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    /// As on a server that does not have the program.
    func removeStub(_ name: String) throws {
        try FileManager.default.removeItem(at: stubs.appending(path: name))
    }

    /// Whether a payload ran: each of them makes a file with this name.
    var isPwned: Bool {
        FileManager.default.enumerator(atPath: root.path)?.contains { ($0 as? String)?.hasSuffix("pwned") == true }
            ?? true
    }

    /// `command` must hold no NUL and must not end with a newline.
    func run(_ command: Data, as login: Login = .sh, locale: String = "C") async throws -> Result {
        guard let shell = login.url else { throw Failure(description: "\(login) is not installed") }
        // Not `self`: the thread could be the last to let go of it, and the tests can end before the folder is deleted.
        return try await onDedicatedThread { [root, home, path] in
            // Files and not pipes, so that no output can block the child.
            let files = root.appending(path: "run-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: files) }
            let input = files.appending(path: "in")
            let output = files.appending(path: "out")
            let errors = files.appending(path: "err")
            try command.write(to: input)
            for file in [output, errors] { try Data().write(to: file) }

            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            // `Process` takes only strings as arguments, and a command is any bytes.
            process.arguments = ["-c", #"exec "$@" "$(/bin/cat)""#, "sh", shell.path] + login.flags + ["-c"]
            process.currentDirectoryURL = home
            process.environment = ["PATH": path, "HOME": home.path, "LC_ALL": locale]
            process.standardInput = try FileHandle(forReadingFrom: input)
            process.standardOutput = try FileHandle(forWritingTo: output)
            process.standardError = try FileHandle(forWritingTo: errors)
            let ended = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in ended.signal() }
            try process.run()
            if ended.wait(timeout: .now() + 20) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                ended.wait()
                throw Failure(description: "\(login) did not end")
            }
            return try Result(
                status: process.terminationStatus, stdout: Data(contentsOf: output), stderr: Data(contentsOf: errors))
        }
    }
}
