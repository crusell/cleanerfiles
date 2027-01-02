import Darwin
import Dispatch
import Foundation
import VFS

/// In characters.
struct TerminalSize: Equatable, Sendable {
    var columns: Int
    var rows: Int

    fileprivate var window: winsize {
        func clamped(_ value: Int) -> UInt16 { UInt16(clamping: max(value, 1)) }
        return winsize(ws_row: clamped(rows), ws_col: clamped(columns), ws_xpixel: 0, ws_ypixel: 0)
    }
}

/// A program with a pty as its controlling terminal (ADR 0011). `forkpty` and not `posix_spawn` alone, or the program
/// hears of no change of the size.
@MainActor final class PseudoTerminal {
    /// One read. The main queue gets to other work between two of them, and a program that prints faster waits.
    private static let chunk = 65_536

    private let pid: pid_t
    /// The master side. -1 after the end.
    private var descriptor: Int32
    private let reading: any DispatchSourceRead
    private let exit: any DispatchSourceProcess
    private var writing: (any DispatchSourceWrite)?
    private var unsent: ArraySlice<UInt8> = []
    private let onOutput: @MainActor (ArraySlice<UInt8>) -> Void
    private let onEnd: @MainActor (Int32) -> Void

    /// `arguments[0]` is the absolute path. A program that cannot be started ends with 127. `onEnd` is called once, after
    /// all output, with the exit status, or with 128 and the signal that ended it.
    init(
        _ arguments: [[UInt8]], size: TerminalSize, onOutput: @escaping @MainActor (ArraySlice<UInt8>) -> Void,
        onEnd: @escaping @MainActor (Int32) -> Void
    ) throws(VFSError) {
        (pid, descriptor) = try Self.start(arguments, size: size)
        self.onOutput = onOutput
        self.onEnd = onEnd
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        reading = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        // The descriptor must stay open until the source has let go of it.
        reading.setCancelHandler { [descriptor] in close(descriptor) }
        reading.setEventHandler { [weak self] in MainActor.assumeIsolated { _ = self?.read() } }
        // Strong: the program is reaped also when nobody holds this any more.
        exit.setEventHandler { MainActor.assumeIsolated { self.ended() } }
        reading.activate()
        exit.activate()
    }

    func write(_ bytes: some Sequence<UInt8>) {
        guard descriptor >= 0 else { return }
        unsent += bytes
        send()
    }

    func resize(to size: TerminalSize) {
        guard descriptor >= 0 else { return }
        var window = size.window
        _ = ioctl(descriptor, TIOCSWINSZ, &window)
    }

    /// The program gets SIGHUP, as from a terminal that is closed.
    func hangUp() {
        guard descriptor >= 0 else { return }
        kill(pid, SIGHUP)
        closeMaster()
    }

    // MARK: - Input and output

    /// False when there is nothing to read now.
    private func read() -> Bool {
        guard descriptor >= 0 else { return false }
        var result = 0
        let bytes = [UInt8](unsafeUninitializedCapacity: Self.chunk) { buffer, count in
            result = Darwin.read(descriptor, buffer.baseAddress!, buffer.count)
            count = max(result, 0)
        }
        guard result > 0 else {
            // The other side is closed for good. The end of the program is for `exit` to tell.
            if result == 0 || (errno != EAGAIN && errno != EINTR) { closeMaster() }
            return false
        }
        onOutput(bytes[...])
        return true
    }

    private func send() {
        while !unsent.isEmpty {
            let count = unsent.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress!, $0.count) }
            if count > 0 {
                unsent = unsent.dropFirst(count)
            } else if errno == EAGAIN {
                if writing == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: .main)
                    source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.send() } }
                    source.activate()
                    writing = source
                }
                return
            } else if errno != EINTR {
                unsent = []
            }
        }
        writing?.cancel()
        writing = nil
    }

    // MARK: - The process

    private func ended() {
        exit.cancel()
        var left = 256
        while left > 0, read() { left -= 1 }
        closeMaster()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let signal = status & 0x7F
        onEnd(signal == 0 ? (status >> 8) & 0xFF : 128 + signal)
    }

    private func closeMaster() {
        guard descriptor >= 0 else { return }
        descriptor = -1
        unsent = []
        writing?.cancel()
        writing = nil
        reading.cancel()
    }

    /// Between the two processes only what is safe there: one call, with everything made before the fork.
    private static func start(
        _ arguments: [[UInt8]], size: TerminalSize
    ) throws(VFSError) -> (pid: pid_t, master: Int32) {
        guard let program = arguments.first, !program.isEmpty, arguments.allSatisfy({ !$0.contains(0) }) else {
            throw .nameInvalid("argument")
        }
        let argv = vector(arguments)
        let envp = vector(environment.map { Array("\($0.key)=\($0.value)".utf8) })
        defer {
            for vector in [argv, envp] {
                var next = vector
                while let string = next.pointee {
                    free(string)
                    next += 1
                }
                vector.deallocate()
            }
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        for descriptor in Int32(0)...2 { posix_spawn_file_actions_addinherit_np(&actions, descriptor) }
        var blocked = sigset_t()
        sigemptyset(&blocked)
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        posix_spawnattr_setsigmask(&attributes, &blocked)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        // SETEXEC: it takes the place of the forked process.
        let flags =
            Int32(POSIX_SPAWN_SETEXEC) | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var window = size.window
        var master: Int32 = -1
        let pid = forkpty(&master, nil, nil, &window)
        if pid == 0 {
            posix_spawn(nil, argv[0]!, &actions, &attributes, argv, envp)
            _exit(127)
        }
        guard pid > 0 else { throw .other(domain: NSPOSIXErrorDomain, code: Int(errno), message: "forkpty") }
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        return (pid, master)
    }

    /// As of every `ssh` (security.md section 5.6), without what is for questions: this one asks none.
    private static var environment: [String: String] {
        [
            "HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(), "PATH": "/usr/bin:/bin",
            "TERM": "xterm-256color", "LANG": language,
        ]
    }

    /// The ssh configuration of macOS sends it to the server, which may have none of its own. An app has none either.
    private static let language: String = {
        let locale = Locale.current
        let name = "\(locale.language.languageCode?.identifier ?? "")_\(locale.region?.identifier ?? "").UTF-8"
        guard let known = newlocale(LC_CTYPE_MASK, name, nil) else { return "en_US.UTF-8" }
        freelocale(known)
        return name
    }()

    /// Copies with a NUL after each, and nil at the end.
    private static func vector(_ strings: [[UInt8]]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let vector = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: strings.count + 1)
        for (index, string) in strings.enumerated() {
            (vector + index).initialize(to: strdup(string.map(CChar.init(bitPattern:)) + [0]))
        }
        (vector + strings.count).initialize(to: nil)
        return vector
    }
}
