import Foundation
import Testing

/// Users of one test on `sftpgo`, through its REST API.
package struct SFTPGoAdmin: Sendable {
    package struct User: Sendable {
        package let name: String
        package let password: String
    }

    private let api: SFTPGoAPI
    private let admin: String
    /// Of the test user, in whose scratch folder the new users live.
    private let testUser: String
    private let testHome: String

    /// Logs in as the admin.
    package init() async throws {
        api = try SFTPGoAPI()
        admin = try await api.token("token", user: "admin")
        let name = try #require(TestEndpoints.user)
        testUser = try await api.token("user/token", user: name)
        testHome = try #require(try await api.send("GET", "users/\(name)", admin)["home_dir"] as? String)
    }

    /// A new user with a name and a password made here, and a folder of its own under the scratch folder of the server.
    /// Removes the user, which ends its sessions, and the folder afterwards.
    package func withUser(quotaBytes: Int64? = nil, _ body: (User) async throws -> Void) async throws {
        let user = User(name: "cfm-\(UUID().uuidString.lowercased())", password: UUID().uuidString)
        let folder = [URLQueryItem(name: "path", value: "/scratch/\(user.name)")]
        // As `create_sftpgo_user` of `scripts/test-servers`.
        var account: [String: Any] = [
            "username": user.name, "password": user.password, "status": 1,
            "home_dir": "\(testHome)/scratch/\(user.name)", "permissions": ["/": ["*"]],
        ]
        account["quota_size"] = quotaBytes
        try await api.send("POST", "user/dirs", testUser, query: folder)
        try await withCleanup {
            try await api.send("POST", "users", admin, account)
            try await withCleanup {
                try await body(user)
            } cleanup: {
                try await api.send("DELETE", "users/\(user.name)", admin)
            }
        } cleanup: {
            try await api.send("DELETE", "user/dirs", testUser, query: folder)
        }
    }

    package func setPassword(_ password: String, of user: User) async throws {
        try await change(user, "password", to: password)
    }

    package func setEnabled(_ enabled: Bool, _ user: User) async throws {
        try await change(user, "status", to: enabled ? 1 : 0)
    }

    /// Sessions that stand stay. The server wants the whole account, and keeps a password that is not in it.
    private func change(_ user: User, _ key: String, to value: Any) async throws {
        var account = try await api.send("GET", "users/\(user.name)", admin)
        account[key] = value
        try await api.send("PUT", "users/\(user.name)", admin, account)
    }
}
