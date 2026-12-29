import Foundation
import TestSupport
import Testing

@testable import SSHTransport

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

@Suite(
    .tags(.unit, .ssh), .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")),
    .timeLimit(.minutes(1)))
struct Unit_SSH_StaleMasters {
    @Test func everyControlSocketIsAskedAndNothingIsDeleted() async throws {
        let directory = URL(filePath: NSTemporaryDirectory()).appending(path: String(UUID().uuidString.prefix(8)))
            .path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }

        // A socket that nobody listens on any more, and a file that is no socket.
        close(try boundSocket("\(directory)/cdead"))
        try Data("x".utf8).write(to: URL(filePath: "\(directory)/cplain"))
        // Two masters that never answer, and a socket that is no control socket.
        let silent = try ["csilent1", "csilent2"].map { try listener("\(directory)/\($0)") }
        let askpass = try listener("\(directory)/a1")
        defer { for descriptor in silent + [askpass] { close(descriptor) } }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory).sorted()

        async let asked = onDedicatedThread { try silent.map { try connection(to: $0) } }
        let start = ContinuousClock.now
        await SSHStaleMasters.end(in: directory)
        // Less than the two seconds of each, one after the other.
        #expect(ContinuousClock.now - start < .seconds(3))

        for connection in try await asked {
            defer { close(connection.descriptor) }
            // `ssh` greets the master as soon as it is connected.
            var byte: UInt8 = 0
            #expect(read(connection.descriptor, &byte, 1) == 1)
            #if canImport(Darwin)
                let pid = try #require(connection.peer)
                #expect(kill(pid, 0) == -1 && errno == ESRCH, "ssh \(pid) is still there")
            #endif
        }
        var other = pollfd(fd: askpass, events: Int16(POLLIN), revents: 0)
        #expect(poll(&other, 1, 0) == 0, "somebody connected to the askpass socket")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == names)
    }

    @Test func aDirectoryThatIsNotThereIsNoError() async {
        await SSHStaleMasters.end(in: "/nonexistent/runtime")
    }

    private func boundSocket(_ path: String) throws -> Int32 {
        let socket = try #require(AskpassSocket.make())
        try #require(AskpassSocket.withAddress(path) { bind(socket.descriptor, $0, $1) } == 0)
        return socket.descriptor
    }

    private func listener(_ path: String) throws -> Int32 {
        let descriptor = try boundSocket(path)
        try #require(listen(descriptor, 8) == 0)
        return descriptor
    }
}

/// Accepts, and takes the id of the peer while it is still connected.
private func connection(to listener: Int32) throws -> (descriptor: Int32, peer: pid_t?) {
    var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    try #require(poll(&waiting, 1, 5000) == 1, "nobody connected")
    let descriptor = accept(listener, nil, nil)
    try #require(descriptor >= 0)
    #if canImport(Darwin)
        var peer: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        try #require(getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0)
        return (descriptor, peer)
    #else
        return (descriptor, nil)
    #endif
}
