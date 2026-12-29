import Darwin
import Diagnostics

private let log = Log(.engineService)

/// launchd gives a process 256 open files. That is too few here: every channel of an SSH connection takes seven
/// (architecture.md section 2, rule 7).
enum OpenFileLimit {
    static let wanted: rlim_t = 10_240

    /// Raises the soft limit to `wanted`, or to the hard limit if that is less. Never lowers it. The engine runs on
    /// with the old limit when that fails.
    static func raise() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let raised = min(wanted, limit.rlim_max)
        guard limit.rlim_cur < raised else { return }
        limit.rlim_cur = raised
        if setrlimit(RLIMIT_NOFILE, &limit) != 0 {
            log.warning("Could not raise the limit of open files: error \(.public(String(errno)))")
        }
    }
}
