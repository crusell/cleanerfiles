import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend

/// What a server without SFTP prints for the probe, for failing commands and for a folder that can be read but not
/// entered, as `Transcript_SCP_Replies` replays it.
struct SCPRecording: Codable, Equatable {
    struct Failure: Codable, Equatable {
        /// What the case stands for, the key of the expected error in `Transcript_SCP_Replies`.
        let label: String
        /// The program, as `CommandRunner.check` is given it.
        let command: String
        let status: Int32
        /// Standard error after the start marker.
        let errorText: String
    }

    struct Listing: Codable, Equatable {
        let status: Int32
        let output: String
        let errorText: String
    }

    /// What the probe printed between the markers.
    let probe: String
    let failures: [Failure]
    /// A listing of a folder with mode 0644.
    let readableButClosed: Listing

    /// `Fixtures/scp/<server>/recording.json`.
    static func path(of server: TestServer) -> String { "scp/\(server.recordingName)/recording.json" }

    static func load(_ server: TestServer) throws -> SCPRecording {
        try JSONDecoder().decode(SCPRecording.self, from: Fixtures.data(path(of: server)))
    }
}

extension TestServer {
    var recordingName: String { key == TestServer.sshDropbear.key ? "dropbear" : "sshd-nosftp" }
}

/// Writes `Fixtures/scp/<server>/recording.json` from the running servers. Only with `CFM_TEST_RECORD=1`: the file goes
/// into the public repository, so look through it before committing it. What it holds comes from the containers and
/// from the fixed folder `scratch/record`; no marker, address or time of this Mac is in it.
@Suite(
    .serialized, .tags(.ssh), .timeLimit(.minutes(1)),
    .enabled(if: ProcessInfo.processInfo.environment["CFM_TEST_RECORD"] == "1", "set CFM_TEST_RECORD=1 to record"))
struct Integration_SCP_Record {
    @Test(.requires(.sshNoSFTP)) func sshdNoSFTP() async throws { try await record(.sshNoSFTP) }

    @Test(.requires(.sshDropbear)) func dropbear() async throws { try await record(.sshDropbear) }

    private func record(_ server: TestServer) async throws {
        let connection = try await SCPTestConnection.open(to: server)
        try await withCleanup {
            let files = try await connection.openFileSystem(id: .connection(UUID()))
            let runner = CommandRunner(provider: connection.transport)
            let recording = try await Self.recording(files, runner)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let url = Self.fixtures.appending(path: SCPRecording.path(of: server))
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (encoder.encode(recording) + Data("\n".utf8)).write(to: url)
        } cleanup: {
            try await connection.close()
        }
    }

    /// `Sources/TestSupport/Fixtures` of this checkout.
    private static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Sources/TestSupport/Fixtures")

    private static func recording(_ files: SCPFileSystem, _ runner: CommandRunner) async throws -> SCPRecording {
        let home = files.home
        let folder = try home.appending("scratch").appending("record")
        try? await files.setAttributes(try folder.appending("closed"), AttributeChanges(permissions: 0o755))
        try? await files.removeTree(folder)
        try await files.createDirectory(folder)
        let (file, full, closed) = (
            try folder.appending("file"), try folder.appending("full"), try folder.appending("closed")
        )
        let time = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await files.writeFile(file, Data("content".utf8))
        try await files.createDirectory(full)
        try await files.writeFile(try full.appending("a"), Data())
        try await files.createDirectory(closed)
        for name in ["a", "b"] {
            try await files.writeFile(try closed.appending(name), Data(), options: WriteOptions(mode: .create))
            try await files.setAttributes(try closed.appending(name), AttributeChanges(modified: time))
        }
        try await files.setAttributes(closed, AttributeChanges(modified: time))
        try await files.setAttributes(folder, AttributeChanges(modified: time))
        try await files.setAttributes(closed, AttributeChanges(permissions: 0o644))

        let missing = try folder.appending("missing")
        let cases: [(String, String, ShellCommand)] = [
            ("listMissing", "ls", try .list(missing, as: files.probe.listing)),
            ("listFile", "ls", try .list(file, as: files.probe.listing)),
            ("createExisting", "mkdir", try .createDirectory(full)),
            (
                "createInDenied", "mkdir",
                try .createDirectory(home.appending("denied").appending("directory").appending("x"))
            ),
            ("removeFull", "rm", try .remove(full)),
            ("removeMissing", "rm", try .remove(missing)),
            ("renameIntoMissing", "mv", try .rename(file, to: missing.appending("x"), overwrite: false)),
            ("renameOntoExisting", "mv", try .rename(file, to: full, overwrite: false)),
            (
                "chmodNotOwned", "chmod",
                try .setPermissions(
                    0o644, of: VFSPath(components: ["etc", "passwd"].map { FileName(raw: Data($0.utf8)) }))
            ),
            ("touchMissing", "touch", try .setModified(0, of: missing)),
            (
                "statLoop", "ls",
                try .stat(home.appending("seed").appending("link-loop"), as: files.probe.listing, followSymlinks: true)
            ),
        ]
        var failures: [SCPRecording.Failure] = []
        for (label, command, shell) in cases {
            let ending = try await runner.stream(shell, path: folder) { _ in }
            failures.append(
                .init(
                    label: label, command: command, status: ending.status,
                    errorText: String(decoding: ending.errorText, as: UTF8.self)))
        }

        var output = Data()
        let listed = try await runner.stream(.list(closed, as: files.probe.listing), path: closed) { output += $0 }
        var probeOutput = Data()
        _ = try await runner.stream(.probe(), path: home) { probeOutput += $0 }

        try await files.setAttributes(closed, AttributeChanges(permissions: 0o755))
        try await files.removeTree(folder)
        return SCPRecording(
            probe: String(decoding: probeOutput, as: UTF8.self), failures: failures,
            readableButClosed: .init(
                status: listed.status, output: String(decoding: output, as: UTF8.self),
                errorText: String(decoding: listed.errorText, as: UTF8.self)))
    }
}
