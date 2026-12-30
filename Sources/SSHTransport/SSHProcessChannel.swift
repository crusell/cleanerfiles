import Foundation
import Synchronization
import VFS

/// One mux client. It is terminated when the last reference goes.
final class SSHProcessChannel: SSHChannel {
    private let client: ChildProcess
    private let connection: SSHConnection
    private let isClosed = Atomic(false)

    init(_ client: ChildProcess, on connection: SSHConnection) {
        self.client = client
        self.connection = connection
    }

    /// Of the `ssh` that serves this channel. For tests.
    var pid: pid_t { client.pid }

    // The connection holds the client too, until it has ended.
    deinit { client.terminate() }

    /// Throws `connectionLost` when the remote command no longer reads.
    func write(_ data: Data) async throws {
        do {
            try await client.write(data)
        } catch {
            guard error == .connectionLost else { throw error }
            throw try await failure() ?? error
        }
    }

    /// nil at the end of the output of a remote command, whatever its status.
    func read(upTo count: Int) async throws -> Data? {
        do {
            if let data = try await client.read(upTo: count) { return data }
        } catch {
            // `connectionLost` here means that the client was terminated or closed by us.
            throw error == .connectionLost ? connection.loss ?? error : error
        }
        if let failure = try await failure() { throw failure }
        return nil
    }

    /// The last 16 KiB. Complete after `close()`.
    func readError() async -> Data { client.errorOutput }

    /// Gives the remote command 500 ms to end after the end of its input. 255 also when it had to be terminated.
    func close() async -> Int32 {
        isClosed.store(true, ordering: .relaxed)
        return await client.close().status
    }

    /// Why the client no longer serves this channel; nil when the remote command has ended or only closed a pipe. Takes
    /// at most 1 s.
    private func failure() async throws(VFSError) -> VFSError? {
        let end = ContinuousClock.now + .seconds(1)
        func wait(until condition: () -> Bool) async throws(VFSError) {
            while !condition(), ContinuousClock.now < end {
                do {
                    try await Task.sleep(for: .milliseconds(5))
                } catch {
                    client.terminate()
                    throw .cancelled
                }
            }
        }

        if isClosed.load(ordering: .relaxed) || connection.isEnding { return .connectionLost }
        try await wait { client.exit != nil }
        guard let exit = client.exit, exit.status == 255 else { return nil }
        let output = client.errorOutput
        let failure = SSHFailure.error(standardError: output, status: exit.status, source: .channel)
        // Then the master is well.
        if case .serverBusy = failure { return failure }
        // A client that has lost its master says nothing, and it can end a little before the master.
        try await wait { connection.loss != nil }
        if let loss = connection.loss { return loss }
        // The remote command itself may end with 255.
        let isSilent = output.allSatisfy { $0 <= UInt8(ascii: " ") }
        return isSilent && exit.signal == nil ? nil : failure
    }
}
