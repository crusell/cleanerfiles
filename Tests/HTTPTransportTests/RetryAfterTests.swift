import Foundation
import Testing
import VFS

@testable import HTTPTransport

@Suite struct Unit_HTTP_RetryAfter {
    private static let date = "Wed, 30 Dec 2026 12:00:00 GMT"

    private func seconds(_ value: String?, date: String? = date) throws -> Int? {
        var headers: [String: String] = [:]
        headers["retry-AFTER"] = value
        headers["Date"] = date
        let url = try #require(URL(string: "http://127.0.0.1/"))
        return HTTPResponse(status: 503, url: url, headers: headers, body: NoBody()).retryAfter
    }

    @Test(arguments: [
        ("0", 0), ("2", 2), (" 2 ", 2), ("007", 7), ("299", 299), ("300", 300), ("301", 300), ("86400", 300),
        ("9223372036854775807", 300), ("9223372036854775808", 300), (String(repeating: "9", count: 400), 300),
    ])
    func secondsAreLimited(value: String, expected: Int) throws {
        #expect(try seconds(value) == expected)
        // They need no other header.
        #expect(try seconds(value, date: nil) == expected)
    }

    @Test(arguments: ["", " ", "+2", "-2", "2.5", "2,5", "2 s", "0x10", "1e3", "٣", "２", "soon", "2, 3"])
    func anythingElseIsNoTime(value: String) throws { #expect(try seconds(value) == nil) }

    @Test func withoutTheHeaderThereIsNoTime() throws { #expect(try seconds(nil) == nil) }

    @Test(
        arguments: [
            ("Wed, 30 Dec 2026 12:00:00 GMT", 0), ("Wed, 30 Dec 2026 12:00:02 GMT", 2),
            ("Thu, 31 Dec 2026 12:00:00 GMT", 300), ("Fri, 31 Dec 9999 23:59:59 GMT", 300),
            ("Wed, 30 Dec 2026 11:59:59 GMT", nil), ("Mon, 01 Jan 0001 00:00:00 GMT", nil),
            ("Wed, 30 Dec 2026 12:00:02 CET", nil), ("Wed, 30 Feb 2026 12:00:02 GMT", nil),
            ("2026-12-30T12:00:02Z", nil),
        ] as [(String, Int?)])
    func aDateCountsFromTheDateOfTheResponse(value: String, expected: Int?) throws {
        #expect(try seconds(value) == expected)
    }

    /// The clock of this computer says nothing about that of the server.
    @Test(arguments: [nil, "", "yesterday"])
    func aDateWithoutADateOfTheResponseIsNoTime(date: String?) throws {
        #expect(try seconds("Fri, 31 Dec 9999 23:59:59 GMT", date: date) == nil)
    }

    private struct NoBody: ByteSource {
        func read(upTo count: Int) async throws -> Data? { nil }
        func close() async {}
    }
}
