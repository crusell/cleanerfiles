import Foundation
import TestSupport
import Testing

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
    try await withCleanup {
        // Only users themselves can switch on their one-time codes.
        _ = try await api.send(
            "POST", "user/totp/save", try await api.token("user/token", user: user),
            [
                "enabled": true, "config_name": "Default", "protocols": ["SSH"],
                "secret": ["status": "Plain", "payload": secret],
            ])
        try await body(user, secret)
    } cleanup: {
        _ = try await api.send("DELETE", "users/\(user)", admin)
    }
}
