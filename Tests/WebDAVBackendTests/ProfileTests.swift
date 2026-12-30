import Foundation
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

/// The kind of a server, from what eight of them have answered (protocols.md section 8.5).
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_WebDAV_Profiles {
    private static let servers: [(String, WebDAVProfile)] = [
        ("httpd-2.4.72", .apache), ("nginx-1.31.11", .nginx), ("nextcloud-35.0.4", .nextcloud),
        ("owncloud-10.16.8", .ownCloud), ("sabredav-4.7.0", .sabreDAV), ("hacdias-6.0.2", .generic),
        ("rclone-1.76.1", .generic), ("sftpgo-2.8.0", .generic),
    ]

    @Test(arguments: servers, ["options", "depth0"])
    func eachServerHasItsProfile(server: (String, WebDAVProfile), request: String) async throws {
        let (path, header) = try recorded(server.0, request)
        let profile = try await WebDAVProfile(path: path, header: header) { folder in
            #expect(folder == .root)
            return try Fixtures.data("webdav/\(server.0)/status-php.body")
        }
        #expect(profile == server.1)
    }

    /// The path of a recorded request, and the headers of its answer.
    private func recorded(_ server: String, _ request: String) throws -> (VFSPath, (String) -> String?) {
        let text = String(decoding: try Fixtures.data("webdav/\(server)/\(request).headers"), as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)
        let headers = lines.dropFirst().reduce(into: [String: String]()) { headers, line in
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts.last?.trimmingCharacters(in: .whitespaces)
        }
        return (path(String(try #require(lines.first).split(separator: " ")[1])), { headers[$0.lowercased()] })
    }

    /// What a server that is no Nextcloud, or that nobody can ask, would not take.
    @Test(arguments: [
        ("{\"productname\":\"Our files\",\"extendedSupport\":false}", WebDAVProfile.nextcloud),
        ("{\"productname\":\"Infinite Scale\",\"product\":\"Infinite Scale\"}", .ownCloud), ("{}", .ownCloud),
        ("<html>", .ownCloud), ("", .ownCloud),
    ])
    func onlyNextcloudCountsAsIt(status: String, profile: WebDAVProfile) {
        #expect(WebDAVProfile(status: Data(status.utf8)) == profile)
    }

    @Test func thePathsBesideTheFiles() throws {
        let inFolder = try #require(try CloudPaths(path("cloud/remote.php/dav/files/me@home/a/b")))
        #expect(inFolder.installation == path("cloud"))
        #expect(inFolder.uploads == path("cloud/remote.php/dav/uploads/me@home"))
        for older in ["remote.php/webdav/a", "remote.php/dav", "remote.php/dav/files", "remote.php/dav/calendars/me"] {
            let paths = try #require(try CloudPaths(path(older)))
            #expect(paths.installation == .root)
            #expect(paths.uploads == nil)
        }
        for other in ["", "dav", "remote.php", "remote.php/other", "a/dav/files/me"] {
            #expect(try CloudPaths(path(other)) == nil)
        }
    }

    @Test(arguments: WebDAVProfile.allCases) func onlyACloudKeepsDates(profile: WebDAVProfile) throws {
        let client = try WebDAVClient(configuration(port: 1)) { secret("") }
        let files = WebDAVFileSystem(id: .local, client: client, profile: profile, hasFreeSpace: false)
        defer { files.disconnect() }
        let capabilities = files.capabilities(at: .root)
        #expect(capabilities.setModifiedOnWrite == [.nextcloud, .ownCloud].contains(profile))
        #expect(!capabilities.setModified)
        #expect(!capabilities.resumeWrite)
    }

    @Test func aChosenProfileIsNotLookedFor() async throws {
        let root = "remote.php/dav/files/demo"
        let answers = [
            Exchange("OPTIONS /\(root)/", status(200, "DAV: 1")),
            look("/\(root)/", multistatus(folder("/\(root)/"))),
        ]
        let asked = Exchange(
            "GET /status.php", "S: HTTP/1.1 200 OK\nS: Content-Length: {length}\nS:\nS: {\"extendedSupport\":true}\n")
        let cases: [([Exchange], WebDAVProfile?, WebDAVProfile)] = [
            (answers + [asked], nil, .nextcloud),
            (answers + [Exchange("GET /status.php", status(404))], nil, .ownCloud),
            (
                answers + [
                    Exchange("GET /status.php", "S: HTTP/1.1 200 OK\nS: Content-Length: 9\nS:\nS: {\nS: close\n")
                ], nil, .ownCloud
            ), (answers, .sabreDAV, .sabreDAV),
        ]
        for (exchanges, chosen, expected) in cases {
            try await withServer(exchanges) { port in
                var configuration = configuration(port: port, root: root)
                configuration.profile = chosen
                let files = try await WebDAVFileSystem.connect(configuration, id: .local) { _ in secret("") }
                #expect(files.profile == expected)
                files.disconnect()
            }
        }
    }

    @Test func aHugeFileGetsLargerChunks() {
        #expect(ChunkedUpload.chunkSize(for: 64 << 20) == 32 << 20)
        #expect(ChunkedUpload.chunkSize(for: 10_000 * (32 << 20)) == 32 << 20)
        #expect(ChunkedUpload.chunkSize(for: 10_000 * (32 << 20) + 1) == 32 << 20 + 1)
        // What a server states need not be possible.
        #expect(ChunkedUpload.chunkSize(for: .max) == UInt64.max / 10_000 + 1)
    }
}
