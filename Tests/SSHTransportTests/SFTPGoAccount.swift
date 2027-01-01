import Foundation
import TestSupport
import Testing

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Makes an account on `sftpgo` that logs in with the test password and then a one-time code, and deletes it after
/// `body`. SFTPGo takes each code of a secret only once, so tests that shared an account would fail each other.
func withSFTPGoAccount(_ body: (_ user: String, _ secret: String) async throws -> Void) async throws {
    let api = try SFTPGoAPI()
    let admin = try await api.token("token", user: "admin")
    let model = try #require(TestEndpoints.user) + "-totp"
    let home = try #require(try await api.send("GET", "users/\(model)", admin)["home_dir"] as? String)
    let user = randomUser()
    let secret = String((0..<32).map { _ in base32Alphabet.randomElement()! })

    _ = try await api.send(
        "POST", "users", admin,
        [
            "username": user, "password": api.password, "status": 1, "home_dir": home, "permissions": ["/": ["list"]],
            "filters": ["denied_login_methods": ["password-over-SSH"]],
        ])
    do {
        // Only users themselves can switch on their one-time codes.
        _ = try await api.send(
            "POST", "user/totp/save", try await api.token("user/token", user: user),
            [
                "enabled": true, "config_name": "Default", "protocols": ["SSH"],
                "secret": ["status": "Plain", "payload": secret],
            ])
        try await body(user, secret)
    } catch {
        _ = try? await api.send("DELETE", "users/\(user)", admin)
        throw error
    }
    _ = try await api.send("DELETE", "users/\(user)", admin)
}

private struct SFTPGoAPI {
    let url: URL
    let password: String

    init() throws {
        let address = try #require(TestEndpoints.current.value(for: "CFM_TEST_SFTPGO_ADMIN"))
        url = try #require(URL(string: address)).appending(path: "api/v2")
        password = try #require(TestEndpoints.password)
    }

    /// The value of the header `Authorization` for later requests.
    func token(_ path: String, user: String) async throws -> String {
        let login = "Basic \(Data("\(user):\(password)".utf8).base64EncodedString())"
        return "Bearer \(try #require(try await send("GET", path, login)["access_token"] as? String))"
    }

    func send(
        _ method: String, _ path: String, _ authorization: String, _ body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        var request = URLRequest(url: url.appending(path: path), timeoutInterval: 10)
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
