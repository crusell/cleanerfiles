import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

@Suite(.tags(.unit))
struct Unit_Engine_JobSessions {
    @Test func theLocalFileSystemIsAlwaysThere() async throws {
        let sessions = JobSessions(backends: BackendRegistry())

        #expect(
            sessions.status(of: .local)
                == SessionStatus(
                    isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true,
                    canRemoveMany: false))
        #expect(try await sessions.browseSession(.local).id == .local)
        let transfer = try await sessions.openTransferSession(.local)
        #expect(transfer.fileSystem.id == .local)
        await transfer.close()
    }

    @Test func theStatusOfTheLocalFileSystemIsWhatItCanDo() async throws {
        let sessions = JobSessions(backends: BackendRegistry())
        let status = sessions.status(of: .local)

        let capabilities = try await sessions.browseSession(.local).capabilities(at: .root)

        #expect(status.canResumeRead == capabilities.resumeRead)
        #expect(status.canResumeWrite == capabilities.resumeWrite)
        #expect(status.canRemoveMany == capabilities.bulkRemove)
    }

    @Test(arguments: [false, true])
    func noConnectionIsThere(isRegistered: Bool) async {
        let backends = BackendRegistry()
        let id = FileSystemID.connection(UUID())
        if isRegistered { backends.register(InMemoryFileSystem(id: id)) }
        let sessions = JobSessions(backends: backends)

        #expect(!sessions.status(of: id).isConnected)
        await #expect(throws: VFSError.connectionLost) { try await sessions.browseSession(id) }
        await #expect(throws: VFSError.connectionLost) { try await sessions.openTransferSession(id) }
    }

    @Test func theBootTimeIsInThePastAndStaysTheSame() throws {
        let date = try #require(SystemBoot.date())

        #expect(date < Date())
        #expect(SystemBoot.date() == date)
    }
}
