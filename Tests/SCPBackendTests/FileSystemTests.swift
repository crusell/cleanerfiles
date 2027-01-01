import Foundation
import SSHTransport
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SCPBackend

/// A server that answers each exec channel from a script. What a command prints is put between the markers that the
/// command holds, as the script on a server prints them.
final class ScriptedProvider: SSHChannelProvider {
    struct Reply: Sendable {
        var output = Data()
        var error = Data()
        var status: Int32 = 0
        /// What start-up files print before the script runs.
        var noise = Data()
        /// Whether the script ran at all: a login shell that is not `sh` prints no marker.
        var ranScript = true
        var hasEndMarker = true
        /// What `read` throws after the output, in place of its end.
        var readError: VFSError?
        /// The channel never ends.
        var hangs = false

        init(
            _ output: String = "", error: String = "", status: Int32 = 0, noise: String = "", ranScript: Bool = true,
            hasEndMarker: Bool = true
        ) {
            self.output = Data(output.utf8)
            self.error = Data(error.utf8)
            self.status = status
            self.noise = Data(noise.utf8)
            self.ranScript = ranScript
            self.hasEndMarker = hasEndMarker
        }

        init(data: Data) { output = data }
    }

    struct Unexpected: Error {}

    private let replies: Mutex<[Reply]>
    private let sent = Mutex<[[UInt8]]>([])

    init(_ replies: [Reply]) { self.replies = Mutex(replies) }

    /// The commands, as they went to `ssh`.
    var commands: [String] { sent.withLock { $0.map { String(decoding: $0, as: UTF8.self) } } }
    var isDone: Bool { replies.withLock { $0.isEmpty } }

    func openExec(_ command: [UInt8]) async throws -> any SSHChannel {
        sent.withLock { $0.append(command) }
        guard let reply = replies.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else { throw Unexpected() }
        let markers = Self.markers(in: command)
        let start = reply.ranScript ? markers.first.map { Data("\($0)\n".utf8) } ?? Data() : Data()
        let end = reply.ranScript && reply.hasEndMarker && markers.count > 1 ? Data("\(markers[1])\n".utf8) : Data()
        var options = SCPChannelDouble.Options()
        options.status = reply.status
        options.standardError = reply.noise + start + reply.error
        let output = SCPChannelDouble.Step.send(reply.noise + start + reply.output + end)
        return SCPChannelDouble(reply.hangs ? [output] : [output, .end(reply.readError)], options: options)
    }

    /// The random markers, in the order in which the script prints them.
    static func markers(in command: [UInt8]) -> [String] {
        let text = String(decoding: command, as: UTF8.self)
        var found: [String] = []
        for match in text.matches(of: /echo ([0-9a-f]{32})/) where !found.contains(String(match.1)) {
            found.append(String(match.1))
        }
        return found
    }

    func connect(_ spec: ConnectionSpec, prompts: any SSHPromptHandler) async throws {}
    func openSubsystem(_ name: String) async throws -> any SSHChannel { throw Unexpected() }
    func terminalInvocation() async throws -> [String] { throw Unexpected() }
    func disconnect() async {}
}

/// What the probe prints on a server with GNU `ls` and `df`.
func probeReply(listing: ListingVariant = .gnu, hasFreeSpace: Bool = true, home: String = "/home/u")
    -> ScriptedProvider.Reply
{
    let statuses = ListingVariant.allCases.filter { $0 != .plain }.map { "\($0)=\($0 == listing ? 0 : 2)" }
    let lines =
        ["CFM-PROBE-1", ShellCommand.probeString, "/usr/bin/scp"] + statuses + [
            "df=\(hasFreeSpace ? 0 : 127)", home,
        ]
    return ScriptedProvider.Reply(lines.joined(separator: "\n") + "\n")
}

private func fileSystem(
    _ replies: [ScriptedProvider.Reply], listing: ListingVariant = .gnu, hasFreeSpace: Bool = true
) async throws -> (SCPFileSystem, ScriptedProvider) {
    let provider = ScriptedProvider([probeReply(listing: listing, hasFreeSpace: hasFreeSpace)] + replies)
    let now = Date(timeIntervalSince1970: 1_700_100_000)
    return (try await SCPFileSystem.open(id: .local, on: provider, now: { now }), provider)
}

private func path(_ text: String) throws -> VFSPath {
    try VFSPath(components: text.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
}

@Suite(.tags(.unit, .ssh))
struct Unit_SCP_Capabilities {
    /// protocols.md section 10, column Legacy SCP, as a fixed value.
    @Test(arguments: [true, false])
    func theLegacySCPColumn(hasFreeSpace: Bool) async throws {
        let expected = Capabilities(
            caseSensitive: true, resumeRead: false, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
            setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: true, trash: false,
            freeSpace: hasFreeSpace, maxConcurrentOperations: 1, readOnly: false, limited: true)
        let (scp, _) = try await fileSystem([], hasFreeSpace: hasFreeSpace)
        #expect(scp.capabilities(at: try path("/a/b")) == expected)
        #expect(scp.capabilities(at: .root) == expected)
    }
}

@Suite(.tags(.unit, .ssh), .timeLimit(.minutes(1)))
struct Unit_SCP_FileSystem {
    // MARK: Probe

    @Test func theProbeReadsOnlyWhatLiesBetweenTheMarkers() async throws {
        var reply = probeReply(listing: .busybox, hasFreeSpace: false, home: "/root")
        reply.noise = Data("Welcome\nCFM-PROBE-1\nnot this\n".utf8)
        let provider = ScriptedProvider([reply])
        let scp = try await SCPFileSystem.open(id: .local, on: provider)
        #expect(scp.probe.listing == .busybox && !scp.probe.hasFreeSpace)
        #expect(scp.probe.home == (try path("/root")))
        #expect(provider.commands.count == 1 && provider.commands[0].hasPrefix("sh -c '"))
    }

    /// `printf 'Welcome '` or `tput clear` in a start-up file: the marker then does not begin a line.
    @Test func textWithoutANewlineBeforeTheMarkerIsDropped() async throws {
        var reply = probeReply()
        reply.noise = Data("Welcome \u{1B}[H\u{1B}[2J".utf8)
        let provider = ScriptedProvider([reply])
        let scp = try await SCPFileSystem.open(id: .local, on: provider)
        #expect(scp.probe.home.components.map(\.display) == ["home", "u"])
    }

    @Test func aLoginShellThatDidNotRunTheScriptIsNoPOSIXShell() async throws {
        for status: Int32 in [0, 1, 127] {
            let provider = ScriptedProvider([.init("Unknown command\n", status: status, ranScript: false)])
            await #expect(throws: VFSError.unsupported(operation: "POSIX shell")) {
                try await SCPFileSystem.open(id: .local, on: provider)
            }
        }
    }

    @Test func aLostConnectionDuringTheProbeIsNoVerdictOnTheShell() async throws {
        let provider = ScriptedProvider([.init(status: 255, ranScript: false)])
        await #expect(throws: VFSError.connectionLost) { try await SCPFileSystem.open(id: .local, on: provider) }
    }

    @Test func aServerWithoutSCPIsRefused() async throws {
        let lines = ["CFM-PROBE-1", ShellCommand.probeString, "gnu=0", "bsd=2", "busybox=2", "df=0", "/home/u"]
        let provider = ScriptedProvider([.init(lines.joined(separator: "\n") + "\n")])
        await #expect(throws: VFSError.unsupported(operation: "scp on server")) {
            try await SCPFileSystem.open(id: .local, on: provider)
        }
    }

    @Test func eachSessionProbesAgain() async throws {
        let provider = ScriptedProvider([probeReply(listing: .gnu), probeReply(listing: .busybox)])
        let first = try await SCPFileSystem.open(id: .local, on: provider)
        let second = try await SCPFileSystem.open(id: .local, on: provider)
        #expect(first.probe.listing == .gnu && second.probe.listing == .busybox)
    }

    // MARK: Listing

    @Test func aListingComesInBatchesOfOneThousand() async throws {
        let lines = (0..<2_500).map { "-rw-r--r-- 1 1000 1000 5 1700000000 \"f\($0)\"" }
        let (scp, provider) = try await fileSystem([.init("total 8\n" + lines.joined(separator: "\n") + "\n")])
        var batches: [Int] = []
        for try await batch in scp.list(try path("/home/u")) { batches.append(batch.count) }
        #expect(batches == [1_000, 1_000, 500])
        #expect(provider.commands[1].contains("ls -lan --time-style=+%s --quoting-style=c -- '\\''/home/u/'\\''"))
    }

    @Test func aBusyBoxListingTakesItsSecondPass() async throws {
        let listing = try Fixtures.data("shell-ls/dropbear/names.busybox.txt")
        let records = try Fixtures.data("shell-ls/dropbear/names.recover.txt")
        let (scp, provider) = try await fileSystem([.init(data: listing), .init(data: records)], listing: .busybox)
        var entries: [Entry] = []
        for try await batch in scp.list(try path("/data")) { entries += batch }
        #expect(provider.isDone)
        #expect(Set(entries.map(\.name)).count == entries.count)
        #expect(entries.contains { $0.name.raw == Data("\nfirst".utf8) })
        #expect(entries.allSatisfy { $0.backendSpecific.isEmpty })
    }

    @Test func aFailedSecondPassKeepsTheEntriesMarked() async throws {
        let listing = try Fixtures.data("shell-ls/dropbear/names.busybox.txt")
        let (scp, _) = try await fileSystem([.init(data: listing), .init(status: 1)], listing: .busybox)
        var entries: [Entry] = []
        for try await batch in scp.list(try path("/data")) { entries += batch }
        #expect(entries.contains { $0.backendSpecific == RecoveryPass.uncertainMark })
    }

    @Test func aFolderThatCannotBeReadGivesTheErrorOfStandardError() async throws {
        // GNU `ls` on a folder with `r` but without `x`: lines that the parser refuses, and status 1.
        let lines = "total 0\nl????????? ? ? ? ?            ? \"a\"\n"
        let error = "ls: cannot access '/d/a': Permission denied\n"
        let (scp, _) = try await fileSystem([.init(lines, error: error, status: 1)])
        await #expect(throws: VFSError.permissionDenied(try path("/d"))) {
            for try await _ in scp.list(try path("/d")) {}
        }
    }

    /// `ls` ends with 1 also after a good listing that lacks an entry which vanished in between (protocols.md
    /// section 5.5).
    @Test func aListingThatEndsWithOneKeepsWhatItListed() async throws {
        let folder = "drwxr-xr-x 2 1000 1000 4096 1700000000 \".\"\n"
        let file = "-rw-r--r-- 1 1000 1000 5 1700000000 \"a\"\n"
        let error = "ls: cannot access '/d/x': No such file or directory\n"
        let (scp, _) = try await fileSystem([
            .init("total 4\n" + folder + file, error: error, status: 1),
            .init("total 4\n" + folder, error: error, status: 1),
        ])
        var names: [String] = []
        for try await batch in scp.list(try path("/d")) { names += batch.map(\.name.display) }
        #expect(names == ["a"])
        // Only the folder itself is left: an empty folder, not a missing one.
        for try await batch in scp.list(try path("/d")) { #expect(batch.isEmpty) }
    }

    @Test func aListingThatEndsWithOneWithoutItsEndFails() async throws {
        let file = "-rw-r--r-- 1 1000 1000 5 1700000000 \"a\"\n"
        let error = "ls: cannot access '/d/x': No such file or directory\n"
        let (scp, _) = try await fileSystem([.init(file, error: error, status: 1, hasEndMarker: false)])
        await #expect(throws: VFSError.notFound(try path("/d"))) { for try await _ in scp.list(try path("/d")) {} }
    }

    /// A drop is no verdict on the path, whatever start-up files printed on standard error.
    @Test(arguments: [VFSError.connectionLost, .serverBusy(retryAfter: nil)])
    func anErrorOfTheChannelIsNotReplacedByStandardError(_ failure: VFSError) async throws {
        var reply = ScriptedProvider.Reply("total 0\n", error: "No such file or directory\n")
        reply.readError = failure
        let (scp, _) = try await fileSystem([reply])
        await #expect(throws: failure) { for try await _ in scp.list(try path("/d")) {} }
    }

    @Test func aMissingFolderIsNotFound() async throws {
        let error = "ls: cannot access '/x/': No such file or directory\n"
        let (scp, _) = try await fileSystem([.init(error: error, status: 2)])
        await #expect(throws: VFSError.notFound(try path("/x"))) { for try await _ in scp.list(try path("/x")) {} }
    }

    @Test func aListingWithoutItsEndIsRefused() async throws {
        let (scp, _) = try await fileSystem([.init("total 0\n", hasEndMarker: false)])
        await #expect(throws: VFSError.protocolViolation(detail: "the end of the output is missing")) {
            for try await _ in scp.list(try path("/d")) {}
        }
    }

    // MARK: Stat

    @Test func statNamesTheEntryAfterThePath() async throws {
        let line = "lrwxrwxrwx 1 1000 1000 3 1700000000 \"/d/a b\" -> \"t\"\n"
        let (scp, provider) = try await fileSystem([.init(line)])
        let entry = try await scp.stat(try path("/d/a b"), followSymlinks: false)
        #expect(entry.name.raw == Data("a b".utf8) && entry.kind == .symlink && entry.symlinkTarget == "t")
        #expect(provider.commands[1].contains(" -d -- "))
    }

    @Test func aLinkThatStaysALinkWithLIsDangling() async throws {
        let line = "lrwxrwxrwx 1 1000 1000 3 1700000000 \"/d/a\" -> \"t\"\n"
        let (scp, provider) = try await fileSystem([.init(line)])
        await #expect(throws: VFSError.notFound(try path("/d/a"))) {
            try await scp.stat(try path("/d/a"), followSymlinks: true)
        }
        #expect(provider.commands[1].contains(" -d -L -- "))
    }

    /// BusyBox prints `?` for a byte outside printable ASCII, so the target comes from `readlink`.
    @Test func aBusyBoxLinkWithAQuestionMarkReadsItsTarget() async throws {
        let line = "lrwxrwxrwx    1 1000     1000             3 2023-11-14 22:13:20 +0000 /d/a -> ??b\n"
        let (scp, provider) = try await fileSystem([.init(line), .init("\u{E9}b\n")], listing: .busybox)
        let entry = try await scp.stat(try path("/d/a"), followSymlinks: false)
        #expect(entry.symlinkTarget == "\u{E9}b")
        #expect(provider.commands.count == 3 && provider.commands.last?.contains("readlink -- ") == true)
    }

    /// The engine then says that the target is unknown, instead of making a link to a wrong one.
    @Test func aBusyBoxLinkWhoseTargetCannotBeReadHasNoTarget() async throws {
        let line = "lrwxrwxrwx    1 1000     1000             3 2023-11-14 22:13:20 +0000 /d/a -> ??b\n"
        let (scp, _) = try await fileSystem(
            [.init(line), .init(error: "readlink: /d/a: Permission denied\n", status: 1)], listing: .busybox)
        let entry = try await scp.stat(try path("/d/a"), followSymlinks: false)
        #expect(entry.kind == .symlink && entry.symlinkTarget == nil)
    }

    @Test func aBusyBoxLinkWithoutAQuestionMarkNeedsNoSecondCommand() async throws {
        let line = "lrwxrwxrwx    1 1000     1000             3 2023-11-14 22:13:20 +0000 /d/a -> a b\n"
        let (scp, provider) = try await fileSystem([.init(line)], listing: .busybox)
        #expect(try await scp.stat(try path("/d/a"), followSymlinks: false).symlinkTarget == "a b")
        #expect(provider.isDone)
    }

    // MARK: Files

    /// The engine cancels the task of a transfer and then calls `abort()` in it.
    @Test func whatAnAbortedUploadLeftIsRemovedAlsoInACancelledTask() async throws {
        let (scp, provider) = try await fileSystem([.init()])
        let file = try path("/f")
        let removed = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await scp.removeLeftover(file)
        }.value
        #expect(removed)
        #expect(provider.isDone)
    }

    @Test func aRemovalThatHangsDoesNotHoldTheAbort() async throws {
        var reply = ScriptedProvider.Reply()
        reply.hangs = true
        let (scp, _) = try await fileSystem([reply])
        let clock = ContinuousClock()
        let start = clock.now
        #expect(await !scp.removeLeftover(try path("/f"), within: .milliseconds(200)))
        #expect(clock.now - start < .seconds(5))
    }

    @Test func resumeIsUnsupported() async throws {
        let (scp, provider) = try await fileSystem([])
        await #expect(throws: VFSError.unsupported(operation: "resume")) {
            try await scp.openRead(try path("/a"), offset: 1)
        }
        await #expect(throws: VFSError.unsupported(operation: "resume")) {
            try await scp.openWrite(try path("/a"), options: .init(mode: .resume(at: 1), expectedSize: 2))
        }
        await #expect(throws: VFSError.unsupported(operation: "upload of unknown size")) {
            try await scp.openWrite(try path("/a"), options: .init(mode: .truncate))
        }
        #expect(provider.commands.count == 1)
    }

    @Test func anUploadOntoAFolderIsRefusedBeforeSCPStarts() async throws {
        let (scp, provider) = try await fileSystem([.init(error: "Is a directory\n", status: 21)])
        await #expect(throws: VFSError.isADirectory(try path("/d"))) {
            try await scp.openWrite(try path("/d"), options: .init(mode: .truncate, expectedSize: 1))
        }
        #expect(provider.commands[1].contains("scp -t -- "))
    }

    @Test func permissionsThatWereAskedForUseP() async throws {
        let (scp, provider) = try await fileSystem([.init(error: "File exists\n", status: 17)])
        await #expect(throws: VFSError.alreadyExists(try path("/f"))) {
            try await scp.openWrite(
                try path("/f"), options: .init(mode: .create, expectedSize: 1, permissions: 0o600))
        }
        #expect(provider.commands[1].contains("scp -t -p -- "))
    }

    // MARK: Changes

    @Test func errorsComeFromTheTable() async throws {
        let (scp, _) = try await fileSystem([
            .init(error: "mkdir: can't create directory '/a': File exists\n", status: 1),
            .init(error: "rmdir: '/d': Directory not empty\n", status: 1),
            .init(error: "File exists\n", status: 17),
            .init(error: "sh: mv: not found\n", status: 127),
        ])
        await #expect(throws: VFSError.alreadyExists(try path("/a"))) { try await scp.createDirectory(try path("/a")) }
        await #expect(throws: VFSError.directoryNotEmpty(try path("/d"))) { try await scp.remove(try path("/d")) }
        // As SFTP and FTP say it: the target exists.
        await #expect(throws: VFSError.alreadyExists(try path("/l"))) {
            try await scp.rename(try path("/a"), to: try path("/l"), overwrite: true)
        }
        await #expect(throws: VFSError.unsupported(operation: "mv")) {
            try await scp.rename(try path("/a"), to: try path("/b"), overwrite: false)
        }
    }

    @Test func setAttributesSetsTheModeAndThenTheTime() async throws {
        let (scp, provider) = try await fileSystem([.init(), .init()])
        let time = Timestamp(seconds: 1_700_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await scp.setAttributes(try path("/f"), .init(modified: time, permissions: 0o10644))
        #expect(provider.commands[1].contains("chmod -- '\\''644'\\''"))
        #expect(provider.commands[2].contains("touch -c -t '\\''202311142213.20'\\''"))
        await #expect(throws: VFSError.unsupported(operation: "owner")) {
            try await scp.setAttributes(try path("/f"), .init(owner: "root"))
        }
        #expect(provider.commands.count == 3)
    }

    @Test func freeSpaceIsTheFourthColumnInKiB() async throws {
        let output = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda1 100 40 60 40% /\n"
        let (scp, _) = try await fileSystem([.init(output), .init("nonsense\n")])
        #expect(try await scp.freeSpace(at: .root) == 60 * 1_024)
        await #expect(throws: VFSError.protocolViolation(detail: "unknown output of df")) {
            try await scp.freeSpace(at: .root)
        }
        let (without, provider) = try await fileSystem([], hasFreeSpace: false)
        await #expect(throws: VFSError.unsupported(operation: "freeSpace")) { try await without.freeSpace(at: .root) }
        #expect(provider.commands.count == 1)
    }

    /// A device name with a space shifts the columns; the field before the capacity stays the available space.
    @Test func freeSpaceIsFoundAlsoAfterADeviceNameWithSpaces() async throws {
        let output =
            "Filesystem 1024-blocks Used Available Capacity Mounted on\n//nas/My Files 100 40 60 40% /mnt/My 5 Files\n"
        let (scp, _) = try await fileSystem([.init(output)])
        #expect(try await scp.freeSpace(at: .root) == 60 * 1_024)
    }

    @Test(arguments: ["a\nb", "a\u{7F}", "a/b", "", ".", ".."])
    func namesThatCannotBeUsedAreRefused(name: String) async throws {
        let (scp, _) = try await fileSystem([])
        #expect(throws: VFSError.nameInvalid(name)) { try scp.makeName(name) }
    }

    @Test func aNameIsTheNFCForm() async throws {
        let (scp, _) = try await fileSystem([])
        #expect(try scp.makeName("e\u{301}").raw == Data("\u{E9}".utf8))
    }
}
