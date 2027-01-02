import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// F12 of `testing.md` section 8.2, against vsftpd 3.0.5, which demands that a data connection resumes the TLS session of
/// its control connection. That all three operations pass with reuse, also over TLS 1.3, is in
/// `Integration_FTP_SessionReuse.listUploadAndDownload`.
///
/// In both cases vsftpd closes the control connection too, so the session is lost:
/// - Refused session: `150`, the whole handshake, `522 SSL connection failed: session reuse required`.
/// - Reset during the handshake: `150`, then no reply at all but `500 OOPS: …` in clear text on the TLS connection. So it
///   is told from a refused session, and nothing is repeated.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_DataTLS {
    enum Operation: CaseIterable { case list, download, upload, emptyUpload }

    private static let server = FaultedServer.mainTLS
    private static let content = SeededContent(seed: 61).bytes(at: 0, count: 1 << 20)
    private static let refusal = VFSError.other(
        domain: "ftp", code: 522, message: "SSL connection failed: session reuse required")

    // MARK: - A refused session

    @Test(arguments: [Operation.list, .download, .emptyUpload])
    func aRefusedSessionIsRepeatedOnce(operation: Operation) async throws {
        try await check(operation, fails: Self.refusal, newLogins: 1, reusesTLSSession: false)
    }

    /// The end of the server's handshake and its refusal arrive together as a rule, and then the first write finds the
    /// refusal and has sent nothing. Here the client gets the refusal at least 50 ms after the end of the handshake.
    @Test func aRefusalAfterTheFirstDataIsNotRepeated() async throws {
        try await check(.upload, fails: .connectionLost, newLogins: 0, reusesTLSSession: false) {
            // The refusal is a TLS record of 31 bytes.
            try await Self.server.addToData(.slicer(averageSize: 20, delay: .milliseconds(50), .downstream))
        }
    }

    /// Every session is refused, as for a client that cannot resume. The first listing already fails, because one session
    /// cannot offer its TLS session for a listing and not for the file. `copy` looks at the final name.
    @Test(arguments: [false, true]) func aCopyWithoutReuseLeavesNothing(fromMemory: Bool) async throws {
        let result = try await copy(
            fromMemory: fromMemory, connect: { try await Self.server.connect(reusesTLSSession: false, id: $0) })
        #expect(result.state == .failed)
    }

    // MARK: - A reset during the handshake

    @Test(arguments: [Operation.list, .download, .upload])
    func aResetIsALostConnection(operation: Operation) async throws {
        try await check(operation, fails: .connectionLost, newLogins: 0) {
            try await Self.resetData()
        }
    }

    @Test func aDownloadGoesOnAfterAReset() async throws {
        let result = try await copy(fromMemory: false, onOpen: Self.resetData)
        #expect(result.errors == [.connectionLost])
        #expect(result.state == .completed)
    }

    /// The `STOR` has made an empty temporary file. The connection was lost before the queue could note it, so the next run
    /// takes it for the file of somebody else and asks (transfers.md section 7.2).
    @Test func anUploadAsksAfterAReset() async throws {
        let result = try await copy(fromMemory: true, onOpen: Self.resetData)
        #expect(result.errors == [.connectionLost])
        #expect(result.question == .partialExists)
    }

    private static func resetData() async throws {
        try await server.addToData(.resetPeer(.downstream))
    }

    // MARK: - Helpers

    /// Copies a file, and checks that its final name is there only when the job is completed.
    private func copy(
        fromMemory: Bool, connect: (@Sendable (FileSystemID) async throws -> FTPFileSystem)? = nil,
        onOpen: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> FaultedCopy.Result {
        let results = Recorder<FaultedCopy.Result>()
        try await withFaultFolder(on: Self.server) { files, folder in
            let memory = InMemoryFileSystem()
            if fromMemory {
                try await memory.writeFile(path("f"), Self.content)
            } else {
                try await Self.server.outside { try await $0.writeFile(folder.appending("f"), Self.content) }
            }
            let result = try await FaultedCopy(
                memory: memory, ftp: files.id, server: Self.server, folder: folder, connect: connect, onOpen: onOpen
            ).run(fromMemory: fromMemory, size: UInt64(Self.content.count))
            results.append(result)
            try await Self.server.outside {
                let target: any FileSystem = fromMemory ? $0 : memory
                let targetFolder = fromMemory ? folder : VFSPath.root
                let names = try await target.entries(targetFolder).map(\.name.display)
                #expect(names.contains("f") == (result.state == .completed))
                if result.state == .completed {
                    #expect(try await target.readAll(targetFolder.appending("f")) == Self.content)
                }
            }
        }
        return try #require(results.values.first)
    }

    /// The operation fails with `error` after `newLogins` logins of the backend, the session is then lost, and a new one
    /// works at once.
    private func check(
        _ operation: Operation, fails error: VFSError, newLogins: Int, reusesTLSSession: Bool = true,
        fault: () async throws -> Void = {}
    ) async throws {
        try await withFaultFolder(on: Self.server) { _, folder in
            let old = try folder.appending("old")
            let new = try folder.appending("new")
            try await Self.server.outside { try await $0.writeFile(old, Self.content) }
            // The limits of the app, because the slicer slows the handshake.
            let files = try await Self.server.connect(limits: FTPTimeLimits(), reusesTLSSession: reusesTLSSession)
            let start = try await mark(files.session)
            try await fault()
            await expect(error) {
                switch operation {
                case .list: _ = try await files.entries(folder)
                case .download: _ = try await files.readAll(old)
                case .upload: try await files.writeFile(new, Self.content)
                case .emptyUpload: try await files.writeFile(new, Data())
                }
            }
            await expect(.connectionLost) { try await expectInStep(files.session) }
            await files.disconnect()

            try await Toxiproxy.current?.reset()
            let next = try await Self.server.connect()
            try await expectInStep(next.session)
            #expect(try await next.entries(folder).contains { $0.name.display == "old" })
            let end = try await mark(next.session)
            await next.disconnect()

            let text = Recorder<Substring>()
            // The log can come a little later than the reply.
            try await waitUntil {
                let log = try await ComposeStack().logs(Self.server.service, lines: 1_000)
                guard let from = log.range(of: start, options: .backwards),
                    let to = log.range(of: end, range: from.upperBound..<log.endIndex)
                else { return false }
                text.append(log[from.upperBound..<to.lowerBound])
                return true
            }
            // One is the login of `next`.
            #expect(text.values[0].components(separatedBy: "OK LOGIN").count - 1 == newLogins + 1)
        }
    }

    /// Puts a name into the log of the server and returns it.
    private func mark(_ session: FTPSession) async throws -> String {
        let marker = "marker-\(UUID().uuidString)"
        _ = try await session.command("SIZE", Array(marker.utf8))
        return marker
    }
}
