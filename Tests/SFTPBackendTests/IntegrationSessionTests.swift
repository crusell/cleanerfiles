import Foundation
import SSHTransport
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(2)))
struct Integration_SFTP_Session {
    @Test(.requires(.sshMain)) func openSSHOpensASession() async throws {
        try await withSFTPChannel(to: .sshMain) { channel in
            let session = try await SFTPSession.open(on: channel)
            #expect(session.home.first == UInt8(ascii: "/"))
            #expect(session.extensions.supported == [.posixRename, .statvfs, .fsync, .hardlink, .limits, .copyData])
            #expect(session.readLength == 261_120)
            #expect(session.writeLength == 261_120)
            try await expectClosedAfterwards(session)
        }
    }

    @Test(.requires(.sshSFTPGo)) func sftpGoOpensASession() async throws {
        try await withSFTPChannel(to: .sshSFTPGo) { channel in
            let session = try await SFTPSession.open(on: channel)
            #expect(session.home == Array("/".utf8))
            #expect(session.extensions.supported == [.statvfs])
            #expect(session.limits == nil)
            #expect(session.readLength == 32 << 10)
            #expect(session.writeLength == 32 << 10)
            try await expectClosedAfterwards(session)
        }
    }

    @Test(.requires(.sshMain)) func openSSHAnswers1000ConcurrentRequests() async throws {
        try await answers1000ConcurrentRequests(.sshMain)
    }

    @Test(.requires(.sshSFTPGo)) func sftpGoAnswers1000ConcurrentRequests() async throws {
        try await answers1000ConcurrentRequests(.sshSFTPGo)
    }

    /// The reader of `ssh`'s output is never cancelled, or the `ssh` would end.
    @Test(.requires(.sshMain)) func cancelledRequestsLeaveTheSessionUsable() async throws {
        try await withSFTPChannel(to: .sshMain) { channel in
            let gate = GatedChannel(channel)
            // Before the pipeline ends, so that its reader is never left at the gate.
            defer { gate.open() }
            let session = try await SFTPSession.open(on: gate)
            let pipeline = session.pipeline
            let path = seedFile(1, under: session.home)

            gate.shut()
            let before = gate.writes
            @Sendable func stat() async throws -> SFTPReply {
                try await pipeline.request { .lstat(id: $0, path: path) }
            }
            // The window takes the first 64, so the others wait for it.
            let written = (0..<64).map { _ in Task { try await stat() } }
            try await waitUntil { gate.writes == before + 64 }
            let waiting = (0..<136).map { _ in Task { try await stat() } }
            try await withDeadline(.seconds(30)) {
                while await pipeline.load.waiting < 136 { try await Task.sleep(for: .milliseconds(10)) }
            }
            #expect(await pipeline.load.outstanding == 64)

            // Those that wait first: a slot that a written one gives up would let one of them be sent.
            for calls in [waiting, written] {
                for call in calls { call.cancel() }
                for call in calls {
                    await #expect(throws: VFSError.cancelled) {
                        try await withDeadline(.seconds(30)) { try await call.value }
                    }
                }
            }
            #expect(await pipeline.load.discarded == 64)
            #expect(await pipeline.load.outstanding == 0)
            #expect(await pipeline.load.waiting == 0)
            #expect(gate.writes == before + 64)

            gate.open()
            let reply = try await withDeadline(.seconds(30), stat)
            guard case .attributes(_, let attributes) = reply else {
                Issue.record("No attributes after the cancelled requests")
                return
            }
            #expect(attributes.size == 1)
            #expect(await pipeline.load.discarded == 0)
            await pipeline.close()
        }
    }

    // MARK: -

    private func expectClosedAfterwards(_ session: SFTPSession) async throws {
        await session.pipeline.close()
        await #expect(throws: VFSError.connectionLost) {
            try await session.pipeline.request { .lstat(id: $0, path: session.home) }
        }
    }

    /// Neighbours always expect different replies, so a reply that goes to the wrong caller shows.
    private func answers1000ConcurrentRequests(_ server: TestServer) async throws {
        try await withSFTPChannel(to: server) { channel in
            let session = try await SFTPSession.open(on: channel)
            let (pipeline, home) = (session.pipeline, session.home)
            let sizes: [UInt64] = [0, 1, 262_143, 262_144, 262_145, 8_388_608]
            let replies = try await withDeadline(.seconds(60)) {
                try await withThrowingTaskGroup(of: (Int, SFTPReply).self) { group in
                    for index in 0..<1000 {
                        let path: [UInt8] =
                            switch index % 8 {
                            case 6: home
                            case 7: Array("\(String(decoding: home, as: UTF8.self))/no-such-\(index)".utf8)
                            case let file: seedFile(sizes[file], under: home)
                            }
                        group.addTask { (index, try await pipeline.request { .lstat(id: $0, path: path) }) }
                    }
                    var replies: [Int: SFTPReply] = [:]
                    for try await (index, reply) in group { replies[index] = reply }
                    return replies
                }
            }
            #expect(replies.count == 1000)
            var wrong: [Int] = []
            for (index, reply) in replies {
                let isRight =
                    switch (index % 8, reply) {
                    case (6, .attributes(_, let attributes)):
                        attributes.permissions.map { $0 & 0o170000 == 0o040000 } == true
                    case (7, .status(_, let code, _)): code == .noSuchFile
                    case (6..., _): false
                    case (let file, .attributes(_, let attributes)): attributes.size == sizes[file]
                    default: false
                    }
                if !isRight { wrong.append(index) }
            }
            #expect(wrong.sorted() == [])
            await pipeline.close()
        }
    }
}

/// A file of the seed tree (testing.md section 7), whose size is in its name.
private func seedFile(_ size: UInt64, under home: [UInt8]) -> [UInt8] {
    // The home of SFTPGo is the root.
    let separator = home.last == UInt8(ascii: "/") ? "" : "/"
    return home + Array("\(separator)seed/size-\(size)".utf8)
}

/// Passes everything on to a channel, counts the writes and, while the gate is shut, holds back what `read` returns.
private final class GatedChannel: SSHChannel {
    private struct State {
        var writes = 0
        var isShut = false
        var reader: CheckedContinuation<Void, Never>?
    }

    private let channel: any SSHChannel
    private let state = Mutex(State())

    init(_ channel: any SSHChannel) {
        self.channel = channel
    }

    var writes: Int { state.withLock { $0.writes } }

    func shut() { state.withLock { $0.isShut = true } }

    func open() {
        let reader = state.withLock { state in
            state.isShut = false
            defer { state.reader = nil }
            return state.reader
        }
        reader?.resume()
    }

    func write(_ data: Data) async throws {
        try await channel.write(data)
        state.withLock { $0.writes += 1 }
    }

    /// The pipeline reads from one task only.
    func read(upTo count: Int) async throws -> Data? {
        let data = try await channel.read(upTo: count)
        await withCheckedContinuation { continuation in
            let isShut = state.withLock { state in
                if state.isShut { state.reader = continuation }
                return state.isShut
            }
            if !isShut { continuation.resume() }
        }
        return data
    }

    func readError() async -> Data { await channel.readError() }

    func close() async -> Int32 {
        open()
        return await channel.close()
    }
}
