import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService
@testable import SSHTransport

/// The pool ends the `ssh` processes of a login that hangs: the server here accepts and never sends a banner.
/// Serialised, because it measures times.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(1)))
struct Unit_Engine_PoolSSHProcess {
    enum Ending: String, CaseIterable {
        case disconnect, shutdown
    }

    @Test(arguments: Ending.allCases)
    func aHangingLoginIsEndedWithinASecond(ending: Ending) async throws {
        // Never accepted by the test; the kernel completes the TCP connection.
        let listener = try LoopbackSocket.listen()
        defer { listener.close() }
        try await withSSHPool(
            SSHPoolHarness(host: "127.0.0.1", port: listener.port, user: "test", password: "unused")
        ) { test in
            let connecting = test.connect()
            try await waitUntil { await test.masterPID() != nil }
            // The connection stands, but nothing comes.
            try await Task.sleep(for: .milliseconds(200))
            #expect(try await !test.processes().isEmpty)

            let start = ContinuousClock.now
            switch ending {
            case .disconnect: await test.disconnect()
            case .shutdown: await test.pools.beginShutdown()()
            }
            let time = try await test.timeUntilNoProcess(since: start)
            print("\(ending.rawValue) during a login: \(time)")
            #expect(time < .seconds(1))
            await #expect(throws: VFSError.cancelled) { try await connecting.value }
            #expect(await test.masterPID() == nil)
            #expect(test.states == [.connecting, .disconnected(.requested)])
            #expect(test.app.log.values.filter(\.isRequest) == [])
        }
    }
}
