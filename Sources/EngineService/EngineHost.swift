import Darwin
import Diagnostics
import Dispatch
import EngineProtocol
import XPC

private let log = Log(.engineService)

public enum EngineHost {
    public typealias AcceptHandler =
        @Sendable (XPCListener.IncomingSessionRequest) -> XPCListener.IncomingSessionRequest.Decision

    public static let serviceName = engineServiceName

    /// Serves the sessions of the listener until the last one has been gone for 2 s and nothing is being transferred any
    /// more, then ends the transfer queue, the connections and the process.
    /// The caller makes the listener, with `peerRequirement`, so that this module does not depend on its host
    /// (ADR 0001, decision 9). Ends with status 1 when the engine cannot start.
    public static func run(makeListener: (@escaping AcceptHandler) throws -> XPCListener) -> Never {
        OpenFileLimit.raise()
        let directory: RuntimeDirectory
        do {
            directory = try RuntimeDirectory()
        } catch {
            fail("the runtime directory", error)
        }
        // Its task is not waited for, because a control master of an earlier run can take 2 s to answer.
        _ = RuntimeDirectory.removeStale()
        let owner = SessionOwner(engine: Engine(runtimeDirectory: directory.path), requirement: peerRequirement) {
            directory.remove()
            exit(0)
        }
        let listener: XPCListener
        do {
            listener = try makeListener { owner.accept($0) }
        } catch {
            directory.remove()
            fail("the listener", error)
        }
        withExtendedLifetime(listener) { dispatchMain() }
    }

    /// An error that leaves `main.swift` would end the process with a trap and a crash report.
    private static func fail(_ part: String, _ error: any Error) -> Never {
        log.error("The engine cannot start without \(.public(part)): \(.public(String(describing: error)))")
        exit(1)
    }
}
