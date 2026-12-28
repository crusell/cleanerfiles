import Dispatch
import XPC

public enum EngineHost {
    /// The bundle identifier of `CleanerFilesEngine.xpc`, which launchd uses as the service name.
    public static let serviceName = "org.crusell.cleanerfiles.Engine"

    /// Listens for sessions from the app until the process is terminated.
    public static func run() throws -> Never {
        let listener = try XPCListener(service: serviceName, requirement: .isFromSameTeam()) { request in
            request.reject(reason: "The engine protocol is not implemented yet.")
        }
        withExtendedLifetime(listener) { dispatchMain() }
    }
}
