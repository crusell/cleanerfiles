import Foundation
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// The S3 part of the suite of `testing.md` section 5. The others are in `HTTPTransportTests` and `WebDAVBackendTests`.
@Suite(.timeLimit(.minutes(1)))
struct Transcript_HTTP_Errors {
    private static let f = path("b/f")

    @Test func aBusyServerIsRetryableAndSaysWhen() async throws {
        try await play(fixture: "s3-slowdown") { files async throws in
            let error = await #expect(throws: VFSError.serverBusy(retryAfter: 2)) {
                _ = try await files.readAll(Self.f)
            }
            #expect(error?.isRetryable == true)
            #expect(try await files.readAll(Self.f).count == 5)
        }
    }

    @Test func aRedirectToAnotherRegionIsFollowedWithANewSignature() async throws {
        try await play(fixture: "s3-region") { files async throws in
            #expect(try await files.readAll(Self.f).count == 5)
        }
    }

    @Test func aFullServerIsNotRetryable() async throws {
        try await play(fixture: "s3-full") { files async throws in
            let uploads = ObjectUploads(client: files.client, place: try #require(Place(Self.f)))
            let error = await #expect(throws: S3Refusal.self) { try await uploads.put(Data("hello".utf8)) }
            let known = vfsError(try #require(error), at: Self.f, "write")
            #expect(known == .insufficientSpace)
            #expect(!known.isRetryable)
        }
    }

    @Test func aTruncatedBodyIsReadOnFromItsEnd() async throws {
        try await play(fixture: "s3-truncated") { files async throws in
            let source = try await files.openRead(Self.f, offset: 0)
            var received = 0
            await #expect(throws: VFSError.connectionLost) {
                while let data = try await source.read(upTo: 100) { received += data.count }
            }
            #expect(received == 4)
            let rest = try await files.openRead(Self.f, offset: 4)
            while let data = try await rest.read(upTo: 100) { received += data.count }
            #expect(received == 10)
        }
    }
}
