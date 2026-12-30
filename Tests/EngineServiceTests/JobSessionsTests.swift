import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

@Suite(.tags(.unit))
struct Unit_Engine_JobSessions {
    /// What the transfer queue gets.
    private let sessions = Engine().pools

    @Test func theLocalFileSystemIsAlwaysThere() async throws {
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
        let status = sessions.status(of: .local)

        let capabilities = try await sessions.browseSession(.local).capabilities(at: .root)

        #expect(status.canResumeRead == capabilities.resumeRead)
        #expect(status.canResumeWrite == capabilities.resumeWrite)
        #expect(status.canRemoveMany == capabilities.bulkRemove)
    }

    @Test(arguments: [false, true])
    func noConnectionIsThere(isRegistered: Bool) async {
        let engine = Engine()
        let id = FileSystemID.connection(UUID())
        if isRegistered { engine.backends.register(InMemoryFileSystem(id: id)) }
        let sessions = engine.pools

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
