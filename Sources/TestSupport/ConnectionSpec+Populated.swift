import Foundation
import VFS

extension ConnectionSpec {
    /// Every field away from its default.
    public static func populated(id: UUID = UUID(), groupID: UUID = UUID()) -> ConnectionSpec {
        var options = SFTPOptions()
        options.ssh.authentication = .key
        options.ssh.privateKeyPath = "~/.ssh/id_ed25519"
        options.ssh.useUserConfig = false
        options.ssh.agentSocketPath = "~/agent.sock"
        options.ssh.jumpHost = "ops@bastion:2222"
        options.fallBackToSCP = false
        options.fsyncAfterUpload = true
        var spec = ConnectionSpec(id: id, name: "Web", protocol: .sftp, host: "web.example.com")
        spec.port = 2201
        spec.user = "deploy"
        spec.initialPath = "/srv/www"
        spec.reconnectAutomatically = false
        spec.maxTransferSessions = 2
        spec.options = .sftp(options)
        spec.groupID = groupID
        spec.sortIndex = 7
        spec.isFavourite = true
        spec.localFolder = "~/Sites"
        spec.syncWithICloud = true
        return spec
    }
}
