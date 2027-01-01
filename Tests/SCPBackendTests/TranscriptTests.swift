import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend

/// What `Integration_SCP_Record` recorded from the two servers without SFTP, read as the backend reads it.
@Suite(.tags(.ssh))
struct Transcript_SCP_Replies {
    static let servers: [TestServer] = [.sshNoSFTP, .sshDropbear]

    @Test(arguments: servers)
    func theProbeOfTheSettledCommandPasses(_ server: TestServer) throws {
        let recording = try SCPRecording.load(server)
        let probe = try ServerProbe(output: Data(recording.probe.utf8), fixedString: ShellCommand.probeString)
        #expect(probe.listing == (server.recordingName == "dropbear" ? .busybox : .gnu))
        #expect(probe.hasFreeSpace)
        #expect(probe.home.components.map(\.display) == ["home", "test"])
    }

    @Test(arguments: servers)
    func everyFailureHasItsError(_ server: TestServer) throws {
        let path = try DiskFileSystem.path("/a/b")
        let recording = try SCPRecording.load(server)
        #expect(Set(recording.failures.map(\.label)) == Set(Self.expected.keys))
        for failure in recording.failures {
            let error = SCPFailure.error(
                Data(failure.errorText.utf8), status: failure.status, path: path, command: failure.command)
            #expect(failure.status != 0, "\(failure.label)")
            #expect(error == Self.expected[failure.label]?(path), "\(failure.label): \(failure.errorText)")
        }
    }

    /// GNU `ls` prints lines of question marks for a folder without `x`, and BusyBox prints nothing: standard error
    /// decides.
    @Test(arguments: servers)
    func aFolderThatCannotBeEnteredIsDenied(_ server: TestServer) throws {
        let path = try DiskFileSystem.path("/a/b")
        let listing = try SCPRecording.load(server).readableButClosed
        #expect(listing.status != 0)
        let error = SCPFailure.error(Data(listing.errorText.utf8), status: listing.status, path: path, command: "ls")
        #expect(error == .permissionDenied(path))
    }

    private static let expected: [String: @Sendable (VFSPath) -> VFSError] = [
        "listMissing": { .notFound($0) },
        "listFile": { .notADirectory($0) },
        "createExisting": { .alreadyExists($0) },
        "createInDenied": { .permissionDenied($0) },
        "removeFull": { .directoryNotEmpty($0) },
        "removeMissing": { .notFound($0) },
        "renameIntoMissing": { .notFound($0) },
        "renameOntoExisting": { .alreadyExists($0) },
        "chmodNotOwned": { .permissionDenied($0) },
        "touchMissing": { .notFound($0) },
        "statLoop": { .notFound($0) },
    ]
}
