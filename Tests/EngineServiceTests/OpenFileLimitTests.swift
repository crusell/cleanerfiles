import Darwin
import TestSupport
import Testing

@testable import EngineService

/// Each in a process of its own, because the limit holds for the whole process.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_OpenFileLimit {
    @Test func theLimitOfLaunchdIsRaised() async {
        await #expect(processExitsWith: .success) {
            try setSoftLimit(256)
            OpenFileLimit.raise()
            #expect(try softLimit() == OpenFileLimit.wanted)
            // The system really gives that many.
            let opened = (0..<1000).map { _ in open("/dev/null", O_RDONLY) }
            #expect(!opened.contains(-1))
        }
    }

    @Test func aHigherLimitStays() async {
        await #expect(processExitsWith: .success) {
            try setSoftLimit(OpenFileLimit.wanted + 1)
            OpenFileLimit.raise()
            #expect(try softLimit() == OpenFileLimit.wanted + 1)
        }
    }

    @Test func theHardLimitIsRespected() async {
        await #expect(processExitsWith: .success) {
            var limit = rlimit(rlim_cur: 256, rlim_max: 512)
            try #require(setrlimit(RLIMIT_NOFILE, &limit) == 0)
            OpenFileLimit.raise()
            #expect(try softLimit() == 512)
        }
    }
}

private func softLimit() throws -> rlim_t {
    var limit = rlimit()
    try #require(getrlimit(RLIMIT_NOFILE, &limit) == 0)
    return limit.rlim_cur
}

private func setSoftLimit(_ count: rlim_t) throws {
    var limit = rlimit()
    try #require(getrlimit(RLIMIT_NOFILE, &limit) == 0)
    limit.rlim_cur = count
    try #require(setrlimit(RLIMIT_NOFILE, &limit) == 0)
}
