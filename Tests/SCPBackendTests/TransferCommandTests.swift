import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend

/// The bytes of the upload and download commands are run by a real `sh`, whose `scp` is a stub, and what it printed
/// and returned is then played to the client.
extension Unit_SCP_Wire {
    @Test(
        arguments: [("folder", true), ("folder", false), ("file", false), ("dangling", false)],
        [false, true])
    func theGuardsOfAnUploadArrive(target: (name: String, overwrite: Bool), isNoisy: Bool) async throws {
        let shell = try LocalShell()
        let files = FileManager.default
        try files.createDirectory(at: shell.home.appending(path: "folder"), withIntermediateDirectories: false)
        try Data().write(to: shell.home.appending(path: "file"))
        try files.createSymbolicLink(
            atPath: shell.home.appending(path: "dangling").path, withDestinationPath: "nowhere")
        let path = try path(in: shell, target.name)
        let expected: VFSError = target.name == "folder" ? .isADirectory(path) : .alreadyExists(path)
        try await expectUpload(
            to: path, overwrite: target.overwrite, throws: expected, in: shell, isNoisy: isNoisy)
        #expect(!files.fileExists(atPath: shell.home.appending(path: "nowhere").path))
    }

    @Test(arguments: [false, true])
    func aServerWithoutSCPIsFoundOut(isNoisy: Bool) async throws {
        let shell = try LocalShell()
        try shell.removeStub("scp")
        let path = try path(in: shell, "new")
        let missing = VFSError.unsupported(operation: "scp")
        try await expectUpload(to: path, overwrite: false, throws: missing, in: shell, isNoisy: isNoisy)
        try await expectDownload(of: path, throws: missing, in: shell, isNoisy: isNoisy)
    }

    @Test(arguments: [false, true])
    func theErrorRecordOfSCPArrives(isNoisy: Bool) async throws {
        let shell = try LocalShell()
        // `$3` is the path, after `-t` or `-f` and `--`.
        try shell.stub(
            "scp",
            #"""
            case $1 in -t) m='No space left on device';; *) m='not a regular file';; esac
            printf '\001scp: %s: %s\n' "$3" "$m"; exit 1
            """#)
        let path = try path(in: shell, "Permission denied")
        try await expectUpload(to: path, overwrite: false, throws: .insufficientSpace, in: shell, isNoisy: isNoisy)
        try await expectDownload(of: path, throws: .isADirectory(path), in: shell, isNoisy: isNoisy)
    }
}

private func path(in shell: LocalShell, _ name: String) throws -> VFSPath {
    let names = shell.home.pathComponents.dropFirst() + [name]
    return try VFSPath(components: names.map { FileName(raw: Data($0.utf8)) })
}

private func expectUpload(
    to path: VFSPath, overwrite: Bool, throws expected: VFSError, in shell: LocalShell, isNoisy: Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let command = try ShellCommand.upload(to: path, overwrite: overwrite, preservingTime: false)
    let channel = try await server(running: command, in: shell, isNoisy: isNoisy)
    let header = try SCPUploadHeader(WriteOptions(mode: overwrite ? .truncate : .create, expectedSize: 1))
    await #expect(throws: expected, sourceLocation: sourceLocation) {
        _ = try await SCPUpload.start(header, to: path, on: channel, startMarker: command.startMarker)
    }
    #expect(channel.closeCount == 1, sourceLocation: sourceLocation)
}

private func expectDownload(
    of path: VFSPath, throws expected: VFSError, in shell: LocalShell, isNoisy: Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let command = try ShellCommand.download(path)
    let channel = try await server(running: command, in: shell, isNoisy: isNoisy)
    await #expect(throws: expected, sourceLocation: sourceLocation) {
        _ = try await SCPDownload.start(path, on: channel, startMarker: command.startMarker)
    }
    #expect(channel.closeCount == 1, sourceLocation: sourceLocation)
}

/// A channel with all that the shell printed, after what its start-up files would have printed.
private func server(running command: ShellCommand, in shell: LocalShell, isNoisy: Bool) async throws
    -> SCPChannelDouble
{
    let result = try await shell.run(command.bytes)
    let noise = Data((isNoisy ? "Welcome\nscp: Read-only file system\nno newline" : "").utf8)
    return SCPChannelDouble(
        [.send(noise + result.stdout), .end()],
        options: .init(status: result.status, standardError: noise + result.stderr, ignoresWrites: true))
}
