import Foundation
import Testing

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The REST API of the test server `sftpgo`, for accounts that one test needs for itself.
package struct SFTPGoAPI: Sendable {
    private let url: URL
    package let password: String

    package init() throws {
        let address = try #require(TestEndpoints.current.value(for: "CFM_TEST_SFTPGO_ADMIN"))
        url = try #require(URL(string: address)).appending(path: "api/v2")
        password = try #require(TestEndpoints.password)
    }

    /// The value of the header `Authorization` for later requests.
    package func token(_ path: String, user: String) async throws -> String {
        let login = "Basic \(Data("\(user):\(password)".utf8).base64EncodedString())"
        return "Bearer \(try #require(try await send("GET", path, login)["access_token"] as? String))"
    }

    package func send(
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
