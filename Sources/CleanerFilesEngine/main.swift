import EngineService
import XPC

EngineHost.run { accept in
    guard let requirement = EngineHost.peerRequirement else {
        return try XPCListener(service: EngineHost.serviceName, incomingSessionHandler: accept)
    }
    return try XPCListener(service: EngineHost.serviceName, requirement: requirement, incomingSessionHandler: accept)
}
