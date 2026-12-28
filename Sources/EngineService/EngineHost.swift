import Dispatch
import EngineProtocol
import XPC

public enum EngineHost {
    /// Listens for sessions from the app until the process is terminated.
    public static func run() throws -> Never {
        let listener = try XPCListener(service: engineServiceName, requirement: .isFromSameTeam()) { request in
            request.reject(reason: "The engine protocol is not implemented yet.")
        }
        withExtendedLifetime(listener) { dispatchMain() }
    }
}
