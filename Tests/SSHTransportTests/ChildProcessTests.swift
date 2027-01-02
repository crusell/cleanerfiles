import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The children are plain system tools. A test signals only processes it started, by their recorded id.
@Suite(.tags(.unit, .ssh), .timeLimit(.minutes(1)), .serialized)
struct Unit_SSH_ChildProcess {
    // MARK: The end of a child

    @Test func theEndIsReportedWhileAChildWithoutDescriptorsStillRuns() async throws {
        let silent = try shell("exec 0<&- 1>&- 2>&-; exec sleep 60")
        // End of file shows that it has closed them.
        #expect(try await silent.read(upTo: 1) == nil)
        let short = try shell("exit 7")
        let exit = try await withDeadline(.seconds(1)) { await short.waitForExit() }
        #expect(exit == .init(status: 7, signal: nil))
        #expect(silent.exit == nil)
    }

    @Test func sigtermEndsAChildThatDoesNotHandleIt() async throws {
        let child = try ChildProcess(["/bin/sleep", "60"], environment: [:])
        #expect(child.exit == nil)
        child.terminate()
        child.terminate()
        #expect(try await end(of: child) == .init(status: 255, signal: SIGTERM))
        #expect(child.exit == .init(status: 255, signal: SIGTERM))
        #expect(hasEnded(child.pid))
    }

    @Test func aChildThatIgnoresSigtermIsKilled() async throws {
        let child = try shell("trap '' TERM; echo ready; while :; do sleep 1; done")
        #expect(try await line(from: child) == "ready")
        child.terminate()
        #expect(try await end(of: child) == .init(status: 255, signal: SIGKILL))
        #expect(hasEnded(child.pid))
    }

    @Test func aGrandchildEndsWithTerminate() async throws {
        let child = try shell("sleep 60 & echo $!; wait")
        let grandchild = try await processID(from: child)
        #expect(!hasEnded(grandchild))
        child.terminate()
        #expect(await hasEnded(grandchild, by: .now + .seconds(1)))
    }

    @Test func aGrandchildEndsWhenTheLeaderHasEndedByItself() async throws {
        let child = try shell("sleep 60 & echo $!")
        let grandchild = try await processID(from: child)
        #expect(try await end(of: child) == .init(status: 0, signal: nil))
        #expect(await hasEnded(grandchild, by: .now + .seconds(1)))
    }

    @Test func droppingTheLastReferenceEndsTheChild() async throws {
        var child: ChildProcess? = try ChildProcess(["/bin/sleep", "60"], environment: [:])
        let pid = try #require(child?.pid)
        #expect(!hasEnded(pid))
        child = nil
        #expect(await hasEnded(pid, by: .now + .seconds(1)))
    }

    /// The reaper counts on this: until `waitpid`, no other process can get the id of the leader or of its group.
    @Test func aWaitWithoutReapingKeepsTheProcessAndItsGroup() async throws {
        let output = try makePipe()
        let null = open("/dev/null", O_RDWR | O_CLOEXEC)
        let pid = try spawn(
            ["/bin/sh", "-c", "sleep 60 & echo $!"], environment: ["PATH": "/usr/bin:/bin"], input: null,
            output: output.writer, error: null)
        for descriptor in [null, output.writer] { close(descriptor) }
        defer { close(output.reader) }
        try await onDedicatedThread {
            var line = [UInt8](repeating: 0, count: 32)
            let count = read(output.reader, &line, line.count)
            let grandchild = try #require(
                pid_t(String(decoding: line.prefix(max(count, 0)), as: UTF8.self).trimmingCharacters(in: .newlines)))
            for _ in 0..<2 {
                var info = siginfo_t()
                #expect(waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == 0)
            }
            #expect(getpgid(grandchild) == pid)
            #expect(kill(-pid, SIGKILL) == 0)
            var status: Int32 = 0
            #expect(waitpid(pid, &status, 0) == pid)
            #expect(waitpid(pid, &status, 0) == -1 && errno == ECHILD)
        }
    }

    // MARK: close()

    @Test func closeEndsAChildThatDoesNotReadItsInput() async throws {
        let child = try ChildProcess(["/bin/sleep", "60"], environment: [:])
        let exit = try await withDeadline(.seconds(1)) { await child.close() }
        #expect(exit == .init(status: 255, signal: SIGTERM))
        #expect(hasEnded(child.pid))
    }

    @Test func closeGivesTheStatusOfAChildThatEndsWithItsInput() async throws {
        let child = try shell("cat; echo bye; exit 3")
        let exit = try await withDeadline(.seconds(1)) { await child.close() }
        #expect(exit == .init(status: 3, signal: nil))
        #expect(await child.close() == exit)
    }

    @Test func terminateCutsTheGraceOfCloseShort() async throws {
        // The best of three, because the Mac may be busy. Waiting for the grace would take 500 ms every time.
        var fastest = Duration.seconds(60)
        for _ in 0..<3 where fastest > .milliseconds(400) {
            let child = try ChildProcess(["/bin/sleep", "60"], environment: [:])
            let start = ContinuousClock.now
            async let closed = child.close()
            try await Task.sleep(for: .milliseconds(50))
            child.terminate()
            #expect(await closed == .init(status: 255, signal: SIGTERM))
            fastest = min(fastest, .now - start)
        }
        #expect(fastest < .milliseconds(400))
    }

    // MARK: What a child gets

    @Test func aChildLeadsASessionAndAGroupOfItsOwn() async throws {
        let child = try ChildProcess(["/bin/sleep", "60"], environment: [:])
        #expect(getsid(child.pid) == child.pid)
        #expect(getpgid(child.pid) == child.pid)
    }

    @Test func aChildInheritsNoDescriptorAboveTwo() async throws {
        // Without close-on-exec, as a library in the engine may open them.
        let extra = (0..<5).map { _ in open("/dev/null", O_RDONLY) }
        defer { for descriptor in extra { close(descriptor) } }
        #expect(extra.allSatisfy { fcntl($0, F_GETFD) == 0 })
        let last = try #require(extra.max()) + 20
        let child = try shell(
            "n=0; while [ $n -le \(last) ]; do [ -e /dev/fd/$n ] && echo $n; n=$((n + 1)); done; exit 0")
        #expect(try await text(from: child) == "0\n1\n2\n")
    }

    @Test func aChildGetsExactlyTheGivenEnvironmentAndArguments() async throws {
        let child = try ChildProcess(
            ["/usr/bin/env"], environment: ["CFM_ONE": "a b", "CFM_TWO": "ü=\"$x"], input: .null)
        #expect(Set(try await text(from: child).split(separator: "\n")) == ["CFM_ONE=a b", "CFM_TWO=ü=\"$x"])
        let echo = try ChildProcess(["/bin/echo", "$HOME", "", "a  b"], environment: [:])
        #expect(try await text(from: echo) == "$HOME  a  b\n")
    }

    @Test func aChildStartsWithoutBlockedOrIgnoredSignals() async throws {
        let previous = signal(SIGUSR2, SIG_IGN)
        defer { signal(SIGUSR2, previous) }
        let child = try await onDedicatedThread {
            var all = sigset_t()
            sigfillset(&all)
            pthread_sigmask(SIG_BLOCK, &all, nil)
            return try shell("kill -USR2 $$; echo alive")
        }
        #expect(try await end(of: child) == .init(status: 255, signal: SIGUSR2))
    }

    @Test func aNullStreamIsEmptyAndTakesEverything() async throws {
        let child = try shell("cat; echo text; exit 4", input: .null, output: .null)
        #expect(try await end(of: child) == .init(status: 4, signal: nil))
        #expect(try await child.read(upTo: 1) == nil)
    }

    @Test func aProgramThatIsMissingIsAnError() {
        #expect(throws: VFSError.posix(ENOENT)) {
            try ChildProcess(["/nonexistent/program"], environment: [:])
        }
    }

    // MARK: Reading and writing

    @Test func sixtyFourMebibytesArriveUnchanged() async throws {
        let child = try ChildProcess(["/bin/cat"], environment: [:])
        var generator = SystemRandomNumberGenerator()
        let block = Data((0..<(1 << 17)).flatMap { _ in withUnsafeBytes(of: generator.next(), Array.init) })
        let sent = Data((0..<64).flatMap { _ in block })
        try #require(sent.count == 64 << 20)

        async let writing: Void = {
            for start in stride(from: 0, to: sent.count, by: 3 << 20) {
                try await child.write(sent[start..<min(start + (3 << 20), sent.count)])
            }
        }()
        var received = Data()
        while received.count < sent.count, let data = try await child.read(upTo: 1 << 20) {
            #expect(!data.isEmpty && data.count <= 256 << 10)
            received += data
        }
        try await writing
        #expect(received == sent)
        #expect(await child.close() == .init(status: 0, signal: nil))
    }

    /// A remote command can hold a path that is not UTF-8: its bytes must reach `ssh` unchanged.
    @Test func argumentBytesReachTheProgramUnchanged() async throws {
        let name: [UInt8] = [0x61, 0xFF, 0xFE, 0x80, 0x27, 0x20, 0x24, 0x28, 0xC3, 0x28, 0x7E]
        let child = try ChildProcess(
            [Array("/bin/sh".utf8), Array("-c".utf8), Array(#"printf %s "$1" | od -An -v -tx1"#.utf8), [0x73], name],
            environment: ["PATH": "/usr/bin:/bin"])
        _ = try await end(of: child)
        let hex = try await text(from: child).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        #expect(hex == name.map { String(format: "%02x", $0) }.joined(separator: " "))
    }

    @Test func anArgumentWithANulIsRefused() {
        #expect(throws: VFSError.nameInvalid("argument")) {
            try ChildProcess([Array("/bin/echo".utf8), [0x61, 0, 0x62]], environment: [:])
        }
    }

    @Test func outputIsReadToTheEndAfterTheChildHasEnded() async throws {
        let child = try shell("echo first; echo last")
        _ = try await end(of: child)
        #expect(try await text(from: child) == "first\nlast\n")
        #expect(try await child.read(upTo: 1) == nil)
    }

    @Test func aReadTakesNoMoreThanAsked() async throws {
        let child = try shell("printf abcdef")
        _ = try await end(of: child)
        #expect(try await child.read(upTo: 4) == Data("abcd".utf8))
        #expect(try await child.read(upTo: 4) == Data("ef".utf8))
    }

    @Test func aWriteToAClosedInputFailsAndNothingElseHappens() async throws {
        let child = try shell("exec 0<&-; echo closed; exec sleep 60")
        #expect(try await line(from: child) == "closed")
        await #expect(throws: VFSError.connectionLost) { try await child.write(Data("x".utf8)) }
        await #expect(throws: VFSError.connectionLost) { try await child.write(Data("x".utf8)) }
        #expect(child.exit == nil)
    }

    @Test func aCancelledCallEndsTheChildAndReturnsAlthoughAnotherProcessHoldsThePipes() async throws {
        for cancelTheRead in [true, false] {
            let (child, holder) = try await childWithHeldPipes(then: "exec sleep 60")
            defer { kill(holder, SIGKILL) }
            let read = Task { try await child.read(upTo: 1) }
            // More than a pipe takes, so it waits for a reader.
            let write = Task { try await child.write(Data(count: 1 << 20)) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(child.exit == nil)
            if cancelTheRead { read.cancel() } else { write.cancel() }
            try await withDeadline(.seconds(1)) {
                await #expect(throws: cancelTheRead ? VFSError.cancelled : .connectionLost) { try await read.value }
                await #expect(throws: cancelTheRead ? VFSError.connectionLost : .cancelled) { try await write.value }
            }
            #expect(try await end(of: child).signal == SIGTERM)
            #expect(!hasEnded(holder))
        }
    }

    @Test func terminateAndCloseEndWaitingCallsAlthoughAnotherProcessHoldsThePipes() async throws {
        for byClosing in [true, false] {
            let (child, holder) = try await childWithHeldPipes(then: "exec sleep 60")
            defer { kill(holder, SIGKILL) }
            let read = Task { try await child.read(upTo: 1) }
            let write = Task { try await child.write(Data(count: 1 << 20)) }
            try await Task.sleep(for: .milliseconds(100))
            try await withDeadline(.seconds(1)) {
                if byClosing { _ = await child.close() } else { child.terminate() }
                await #expect(throws: VFSError.connectionLost) { try await read.value }
                await #expect(throws: VFSError.connectionLost) { try await write.value }
            }
            await #expect(throws: VFSError.connectionLost) { try await child.read(upTo: 1) }
            await #expect(throws: VFSError.connectionLost) { try await child.write(Data("x".utf8)) }
        }
    }

    @Test func theEndIsReportedAndStopsAWriteAlthoughAnotherProcessHoldsThePipes() async throws {
        let (child, holder) = try await childWithHeldPipes(then: "echo problem >&2; sleep 0.3; exit 5")
        defer { kill(holder, SIGKILL) }
        try await withDeadline(.seconds(2)) {
            await #expect(throws: VFSError.connectionLost) { try await child.write(Data(count: 1 << 20)) }
            #expect(await child.waitForExit() == .init(status: 5, signal: nil))
        }
        #expect(child.errorOutput == Data("problem\n".utf8))
        #expect(!hasEnded(holder))
    }

    @Test func aCancelledWaitForTheEndStillWaits() async throws {
        let child = try shell("sleep 0.3; exit 6")
        let wait = Task { await child.waitForExit() }
        wait.cancel()
        #expect(await wait.value == .init(status: 6, signal: nil))
    }

    // MARK: Standard error

    @Test func standardErrorNeverBlocksTheChildAndItsEndIsKept() async throws {
        let child = try shell(
            "i=0; while [ $i -lt 20000 ]; do echo \"line $i\"; i=$((i + 1)); done >&2; printf END >&2; exit 2")
        #expect(try await withDeadline(.seconds(20)) { await child.waitForExit() } == .init(status: 2, signal: nil))
        let everything = Data((0..<20000).map { "line \($0)\n" }.joined().utf8) + Data("END".utf8)
        #expect(everything.count > 64 << 10)
        #expect(child.errorOutput == Data(everything.suffix(16 << 10)))
    }

    @Test func whatTheChildWroteLastIsThereWhenItsEndIsReported() async throws {
        let text = (0..<10000).map { "\($0) " }.joined()
        let expected = Data("\(text)\n".utf8.suffix(16 << 10))
        for _ in 0..<200 {
            // In one piece, just before the end, and more than is read at a time.
            let child = try ChildProcess(["/bin/sh", "-c", "exec /bin/echo \"$0\" >&2", text], environment: [:])
            _ = await child.waitForExit()
            #expect(child.errorOutput == expected)
        }
    }

    // MARK: Leaks

    @Test func twoHundredChildrenLeaveNothingBehind() async throws {
        let before = openDescriptors()
        var pids: [pid_t] = []
        for number in 0..<200 {
            let child = try shell("exit \(number % 5)")
            #expect(await child.waitForExit().status == Int32(number % 5))
            pids.append(child.pid)
        }
        for pid in pids {
            // Without reaping: the id may already belong to a child of another test.
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG)
            #expect((result == -1 && errno == ECHILD) || info.si_signo == 0, "\(pid) is a zombie")
        }
        // Other suites open files meanwhile. One descriptor per child would be 200.
        try await waitUntil { openDescriptors() < before + 100 }
    }

    // MARK: Threads

    /// Swift's tasks share one thread for each core, so a call that blocked its thread could stop the whole engine.
    @Test func callsThatWaitForAChildLeaveTheThreadsToOtherTasks() async throws {
        let children = try (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { _ in
            try ChildProcess(["/bin/sleep", "60"], environment: [:])
        }
        let isFree = DispatchSemaphore(value: 0)
        let wasFree = Recorder<Bool>()
        // Not a task, because in case of an error none would run any more.
        Thread.detachNewThread {
            wasFree.append(isFree.wait(timeout: .now() + 5) == .success)
            for child in children { child.terminate() }
        }
        await withTaskGroup { group in
            for child in children {
                group.addTask { _ = try? await child.read(upTo: 1) }
                group.addTask { try? await child.write(Data(count: 1 << 20)) }
                group.addTask { _ = await child.waitForExit() }
            }
            try? await Task.sleep(for: .milliseconds(200))
            isFree.signal()
        }
        #expect(wasFree.values == [true])
    }
}

// MARK: - Helpers

private func shell(
    _ script: String, input: ChildProcess.Stream = .pipe, output: ChildProcess.Stream = .pipe
) throws -> ChildProcess {
    try ChildProcess(
        ["/bin/sh", "-c", script], environment: ["PATH": "/usr/bin:/bin"], input: input, output: output)
}

/// A child whose three pipes are also open in a process outside its group, as in the `ssh` master of a mux client.
/// The caller has to kill the holder.
private func childWithHeldPipes(then script: String) async throws -> (ChildProcess, holder: pid_t) {
    #if canImport(Darwin)
        let hold = "set -m; sleep 30 <&3 & echo $!; set +m"
    #else
        let hold = "setsid sleep 30 <&3 & echo $!"
    #endif
    let child = try shell("exec 3<&0; \(hold); exec 3<&-; \(script)")
    let holder = try await processID(from: child)
    try await waitUntil { getpgid(holder) != child.pid }
    return (child, holder)
}

private func end(of child: ChildProcess) async throws -> ChildProcess.Exit {
    try await withDeadline(.seconds(1)) { await child.waitForExit() }
}

private func text(from child: ChildProcess) async throws -> String {
    var output = Data()
    while let data = try await child.read(upTo: 4096) { output += data }
    return String(decoding: output, as: UTF8.self)
}

private func line(from child: ChildProcess) async throws -> String {
    var line = Data()
    while let byte = try await child.read(upTo: 1), byte != Data("\n".utf8) { line += byte }
    return String(decoding: line, as: UTF8.self)
}

private func processID(from child: ChildProcess) async throws -> pid_t {
    let line = try await line(from: child)
    return try #require(pid_t(line))
}

private func openDescriptors() -> Int { (0..<min(getdtablesize(), 10240)).count { fcntl($0, F_GETFD) != -1 } }
