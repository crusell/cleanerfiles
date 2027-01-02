import Foundation
import Testing

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A client of the REST API of `sftpgo`. Its errors name the request and the status, never a secret.
public struct SFTPGoAPI: Sendable {
    private let url: URL
    /// That of the admin and of the users that `scripts/test-servers` makes.
    public let password: String

    public init() throws {
        let address = try #require(TestEndpoints.current.value(for: "CFM_TEST_SFTPGO_ADMIN"))
        url = try #require(URL(string: address)).appending(path: "api/v2")
        password = try #require(TestEndpoints.password)
    }

    /// The value of the header `Authorization` for later requests.
    public func token(_ path: String, user: String) async throws -> String {
        let login = "Basic \(Data("\(user):\(password)".utf8).base64EncodedString())"
        return "Bearer \(try #require(try await send("GET", path, login)["access_token"] as? String))"
    }

    @discardableResult
    public func send(
        _ method: String, _ path: String, _ authorization: String, _ body: [String: Any]? = nil,
        query: [URLQueryItem] = []
    ) async throws -> [String: Any] {
        var address = url.appending(path: path)
        if !query.isEmpty { address.append(queryItems: query) }
        var request = URLRequest(url: address, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        try #require((200..<300).contains(status), "\(method) \(path): \(status)")
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}

/// Users of one test on `sftpgo`, through its REST API.
public struct SFTPGoAdmin: Sendable {
    public struct User: Sendable {
        public let name: String
        public let password: String
    }

    private let api: SFTPGoAPI
    private let admin: String
    /// Of the test user, in whose scratch folder the new users live.
    private let testUser: String
    private let testHome: String

    /// Logs in as the admin.
    public init() async throws {
        api = try SFTPGoAPI()
        admin = try await api.token("token", user: "admin")
        let name = try #require(TestEndpoints.user)
        testUser = try await api.token("user/token", user: name)
        testHome = try #require(try await api.send("GET", "users/\(name)", admin)["home_dir"] as? String)
    }

    /// A new user with a name and a password made here, and a folder of its own under the scratch folder of the server.
    /// Removes the user, which ends its sessions, and the folder afterwards.
    public func withUser(quotaBytes: Int64? = nil, _ body: (User) async throws -> Void) async throws {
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

    public func setPassword(_ password: String, of user: User) async throws {
        try await change(user, "password", to: password)
    }

    public func setEnabled(_ enabled: Bool, _ user: User) async throws {
        try await change(user, "status", to: enabled ? 1 : 0)
    }

    /// Sessions that stand stay. The server wants the whole account, and keeps a password that is not in it.
    private func change(_ user: User, _ key: String, to value: Any) async throws {
        var account = try await api.send("GET", "users/\(user.name)", admin)
        account[key] = value
        try await api.send("PUT", "users/\(user.name)", admin, account)
    }
}
