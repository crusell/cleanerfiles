import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Starts a program as the leader of a session of its own, with an empty signal mask, default signal handlers and
/// only the descriptors 0 to 2 (protocols.md section 3.2). `arguments[0]` is its absolute path. The caller has to reap
/// it and to close the three descriptors, which must be above 2.
func spawn(
    _ arguments: [String], environment: [String: String], input: Int32, output: Int32, error: Int32
) throws(VFSError) -> pid_t {
    try spawn(arguments.map { Array($0.utf8) }, environment: environment, input: input, output: output, error: error)
}

/// As above, with arguments as bytes: a remote command can hold a path that is not UTF-8, and each byte reaches the
/// program unchanged. An argument with a NUL, which would end it early, is refused.
func spawn(
    _ arguments: [[UInt8]], environment: [String: String], input: Int32, output: Int32, error: Int32
) throws(VFSError) -> pid_t {
    guard let program = arguments.first, !program.isEmpty, arguments.allSatisfy({ !$0.contains(0) }) else {
        throw .nameInvalid("argument")
    }
    #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
    #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
    #endif
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
    }

    posix_spawn_file_actions_adddup2(&actions, input, 0)
    posix_spawn_file_actions_adddup2(&actions, output, 1)
    posix_spawn_file_actions_adddup2(&actions, error, 2)
    var flags = Int32(POSIX_SPAWN_SETSIGMASK) | Int32(POSIX_SPAWN_SETSIGDEF)
    #if canImport(Darwin)
        flags |= Int32(POSIX_SPAWN_SETSID) | Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
    #else
        // POSIX_SPAWN_SETSID, which glibc declares only with _GNU_SOURCE, and Swift does not define that.
        flags |= 0x80
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
    #endif

    var blocked = sigset_t()
    sigemptyset(&blocked)
    var defaults = sigset_t()
    sigfillset(&defaults)
    sigdelset(&defaults, SIGKILL)
    sigdelset(&defaults, SIGSTOP)
    posix_spawnattr_setsigmask(&attributes, &blocked)
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    posix_spawnattr_setflags(&attributes, Int16(flags))

    let argv = arguments.map(cString) + [nil]
    let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { for string in argv + envp { free(string) } }
    var pid = pid_t()
    let code = posix_spawn(&pid, argv[0]!, &actions, &attributes, argv, envp)
    guard code == 0 else { throw .posix(code) }
    return pid
}

/// A copy of `bytes` with a NUL after it, for `free`.
private func cString(_ bytes: [UInt8]) -> UnsafeMutablePointer<CChar>? {
    guard let copy = malloc(bytes.count + 1)?.assumingMemoryBound(to: CChar.self) else { return nil }
    bytes.withUnsafeBytes { UnsafeMutableRawPointer(copy).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    copy[bytes.count] = 0
    return copy
}

struct PipeDescriptors {
    let reader: Int32
    let writer: Int32
}

/// Close-on-exec from the start, because another thread may start a program at any moment. On Linux only just after it:
/// `pipe2` is hidden like POSIX_SPAWN_SETSID, and `spawn` closes everything above 2 anyway.
func makePipe() throws(VFSError) -> PipeDescriptors {
    var ends: [Int32] = [-1, -1]
    #if canImport(Darwin)
        guard pipe2(&ends, O_CLOEXEC) == 0 else { throw .posix(errno) }
    #else
        guard pipe(&ends) == 0 else { throw .posix(errno) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    #endif
    return PipeDescriptors(reader: ends[0], writer: ends[1])
}
