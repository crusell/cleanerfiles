import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend

/// The names of `testing.md` section 15 and a few more, as raw bytes: a name that is not UTF-8 too.
private let hostileNames: [FileName] =
    [
        "$(touch pwned)", "`touch pwned`", "a; touch pwned", "a b", "a'b", #"a"b"#, "a!b", #"a\b"#, "-rf", "a\nb",
        "'; touch pwned; '", #"\'; touch pwned; \'"#, "!!", "$HOME", "*", "é",
    ].map { FileName(raw: Data($0.utf8)) } + [FileName(raw: Data([0x61, 0xFF, 0xE9, 0x80]))]

/// Against both servers without SFTP, with every kind of login shell: listing, uploading, downloading and deleting
/// files with hostile names. Nothing may run, and each file round-trips or is refused with `nameInvalid`. Serialised,
/// because Dropbear takes only a few connections at a time that have not logged in.
@Suite(.serialized, .tags(.ssh, .security), .timeLimit(.minutes(3)))
struct Integration_SCP_ShellInjection {
    @Test(.requires(.sshNoSFTP), arguments: SCPTestUser.allCases)
    func sshdNoSFTP(_ user: SCPTestUser) async throws { try await roundTrips(on: .sshNoSFTP, as: user) }

    @Test(.requires(.sshDropbear), arguments: SCPTestUser.allCases)
    func dropbear(_ user: SCPTestUser) async throws { try await roundTrips(on: .sshDropbear, as: user) }

    private func roundTrips(on server: TestServer, as user: SCPTestUser) async throws {
        try await withSCPFileSystem(on: server, as: user) { files in
            let folder = try files.home.appending("injection-\(UUID().uuidString)")
            try await files.createDirectory(folder)
            for (index, name) in hostileNames.enumerated() {
                let path = try folder.appending(name)
                let content = SeededContent(seed: UInt64(index)).bytes(at: 0, count: 100 + index)
                guard !name.raw.contains(UInt8(ascii: "\n")) else {
                    await #expect {
                        try await files.writeSized(path, content)
                    } throws: { error in
                        if case .nameInvalid = error as? VFSError { true } else { false }
                    }
                    continue
                }
                try await files.writeSized(path, content)
                #expect(try await files.entries(folder).map(\.name) == [name], "\(name.display) in the listing")
                #expect(try await files.stat(path, followSymlinks: false).size == UInt64(content.count))
                #expect(try await files.readAll(path) == content, "\(name.display) round-trips")
                try await files.remove(path)
                await #expect(throws: VFSError.notFound(path)) { try await files.stat(path, followSymlinks: false) }
            }
            try await files.remove(folder)
            // A command that ran would have made the file where its shell stands, or in the folder.
            for place in [
                files.home, folder.parent ?? .root, .root, try DiskFileSystem.path("/tmp"),
            ] {
                #expect(
                    try await !files.entries(place).map(\.name).contains(FileName(raw: Data("pwned".utf8))),
                    "pwned in \(place)")
            }
        }
    }
}

/// What the commands of protocols.md section 5.3 do on the two servers, beyond the conformance suite.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(1)))
struct Integration_SCP_Operations {
    /// `mv -f` would move the file into the folder that the link leads to; BusyBox `mv` has no `-T` to stop it.
    @Test(.requires(.sshNoSFTP)) func sshdNoSFTP() async throws { try await renameOntoALinkToAFolder(.sshNoSFTP) }

    @Test(.requires(.sshDropbear)) func dropbear() async throws { try await renameOntoALinkToAFolder(.sshDropbear) }

    /// BusyBox `ls` prints `?` for the bytes of `é`; a real `?` must stay one. GNU `ls` quotes both.
    @Test(.requires(.sshNoSFTP)) func sshdNoSFTPLinkTargets() async throws { try await linkTargets(.sshNoSFTP) }

    @Test(.requires(.sshDropbear)) func dropbearLinkTargets() async throws { try await linkTargets(.sshDropbear) }

    private func linkTargets(_ server: TestServer) async throws {
        try await withSCPFileSystem(on: server) { files in
            let folder = try files.home.appending("scratch").appending("targets-\(UUID().uuidString)")
            try await files.createDirectory(folder)
            for (index, target) in ["caf\u{E9}", "a?b", "\u{E9}?\u{E9} x"].enumerated() {
                let link = try folder.appending("link\(index)")
                try await files.createSymlink(at: link, target: target)
                #expect(try await files.stat(link, followSymlinks: false).symlinkTarget == target)
                try await files.remove(link)
            }
            try await files.remove(folder)
        }
    }

    /// A time alone sends no `-p`, so the sink keeps the mode of the file that it writes over.
    @Test(.requires(.sshNoSFTP)) func sshdNoSFTPKeepsTheMode() async throws { try await keepsTheMode(.sshNoSFTP) }

    @Test(.requires(.sshDropbear)) func dropbearKeepsTheMode() async throws { try await keepsTheMode(.sshDropbear) }

    private func keepsTheMode(_ server: TestServer) async throws {
        try await withSCPFileSystem(on: server) { files in
            let file = try files.home.appending("scratch").appending("mode-\(UUID().uuidString)")
            try await files.writeSized(file, Data("old".utf8), options: WriteOptions(mode: .create, permissions: 0o600))
            #expect(try await files.stat(file, followSymlinks: false).permissions.map { $0.mode & 0o7777 } == 0o600)

            let time = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
            try await files.writeSized(file, Data("new".utf8), options: WriteOptions(mode: .truncate, modified: time))
            let entry = try await files.stat(file, followSymlinks: false)
            #expect(entry.permissions.map { $0.mode & 0o7777 } == 0o600)
            #expect(entry.modified?.seconds == time.seconds)
            #expect(try await files.readAll(file) == Data("new".utf8))
            try await files.remove(file)
        }
    }

    private func renameOntoALinkToAFolder(_ server: TestServer) async throws {
        try await withSCPFileSystem(on: server) { files in
            let folder = try files.home.appending("scratch").appending("rename-\(UUID().uuidString)")
            try await files.createDirectory(folder)
            let (file, directory, link) = (
                try folder.appending("file"), try folder.appending("directory"), try folder.appending("link")
            )
            try await files.writeSized(file, Data("content".utf8))
            try await files.createDirectory(directory)
            try await files.createSymlink(at: link, target: "directory")

            await #expect(throws: VFSError.alreadyExists(link)) {
                try await files.rename(file, to: link, overwrite: true)
            }
            #expect(try await files.readAll(file) == Data("content".utf8))
            #expect(try await files.entries(directory).isEmpty, "nothing was moved into the folder")
            #expect(try await files.stat(link, followSymlinks: false).kind == .symlink)

            for path in [file, link, directory, folder] { try await files.remove(path) }
        }
    }
}
