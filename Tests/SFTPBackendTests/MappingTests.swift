import Diagnostics
import Foundation
import SSHTransport
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// The tables of protocols.md sections 4.3 and 4.5 and the column SFTP of section 10.
@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_SFTP_Mapping {
    // MARK: Session

    @Test func openStartsTheSubsystemAndDisconnectClosesIt() async throws {
        let channel = ScriptedChannel()
        channel.answer { homeReply($0) }
        let provider = ScriptedProvider(channel: channel)
        let gaps = SFTPGapRecord()
        let id = FileSystemID.connection(UUID())
        let fileSystem = try await SFTPFileSystem.open(id: id, on: provider, options: SFTPOptions(), gaps: gaps)
        #expect(provider.names.values == ["sftp"])
        #expect(fileSystem.id == id)
        #expect(fileSystem.gaps === gaps)
        #expect(!channel.hasEnded)
        await fileSystem.disconnect()
        await fileSystem.disconnect()
        #expect(channel.closeCount == 1)
        await expect(.connectionLost) { try await fileSystem.stat(.root, followSymlinks: false) }
    }

    /// The server says it itself: what it makes of the path `/\` is asked when the session opens. SFTPGo answers `/`.
    @Test(arguments: [("/", true), ("/\\", false), ("/home", false), (nil, false)] as [(String?, Bool)])
    func aServerThatTakesABackslashForASlashIsKnownByItsAnswer(_ answer: String?, _ isRefused: Bool) async throws {
        let channel = ScriptedChannel()
        channel.answer { request in
            guard case .realpath(let id, bytes("/\\")) = request else { return homeReply(request) }
            guard let answer else { return .status(id: id, code: .noSuchFile, text: nil) }
            return .name(id: id, names: [name(answer, SFTPAttributes())])
        }
        let fileSystem = try await SFTPFileSystem.open(
            id: .connection(UUID()), on: ScriptedProvider(channel: channel), options: SFTPOptions(),
            gaps: SFTPGapRecord())
        if isRefused {
            #expect(throws: VFSError.nameInvalid("a\\b")) { try fileSystem.makeName("a\\b") }
        } else {
            #expect(try fileSystem.makeName("a\\b").raw == Data("a\\b".utf8))
        }
        await fileSystem.disconnect()
    }

    @Test func aReplyOfAnotherTypeToTheBackslashQuestionEndsTheOpen() async throws {
        let channel = ScriptedChannel()
        channel.answer { request in
            guard case .realpath(let id, bytes("/\\")) = request else { return homeReply(request) }
            return .data(id: id, data: Data([1]))
        }
        await expect(.protocolViolation(detail: "SFTP reply of the wrong type to REALPATH")) {
            try await SFTPFileSystem.open(
                id: .connection(UUID()), on: ScriptedProvider(channel: channel), options: SFTPOptions(),
                gaps: SFTPGapRecord())
        }
        #expect(channel.closeCount == 1)
    }

    /// `a\b` would be the file `b` in the folder `a`.
    @Test func aNameWithABackslashIsNeverSentToSuchAServer() async throws {
        let setup = try await MappingSetup(extensions: all, takesBackslashForSlash: true)
        let fileSystem = setup.fileSystem
        let refused = VFSError.nameInvalid("a\\b")
        for bad in [path("/a\\b"), path("/a\\b/file")] {
            await expect(refused) { try await setup.batches(bad) }
            await expect(refused) { try await fileSystem.stat(bad, followSymlinks: false) }
            await expect(refused) { try await fileSystem.openRead(bad, offset: 0) }
            await expect(refused) { try await fileSystem.openWrite(bad, options: WriteOptions(mode: .create)) }
            await expect(refused) { try await fileSystem.createDirectory(bad) }
            await expect(refused) { try await fileSystem.remove(bad) }
            await expect(refused) { try await fileSystem.remove(bad, isDirectory: false) }
            await expect(refused) { try await fileSystem.remove(bad, isDirectory: true) }
            await expect(refused) { try await fileSystem.rename(source, to: bad, overwrite: true) }
            await expect(refused) { try await fileSystem.rename(bad, to: target, overwrite: false) }
            await expect(refused) { try await fileSystem.setAttributes(bad, AttributeChanges(permissions: 0)) }
            await expect(refused) { try await fileSystem.createSymlink(at: bad, target: "a") }
            await expect(refused) { try await fileSystem.freeSpace(at: bad) }
            await expect(refused) { try await fileSystem.copyWithinFileSystem(source, to: bad, progress: nil) }
            await expect(refused) { try await fileSystem.copyWithinFileSystem(bad, to: target, progress: nil) }
        }
        #expect(setup.wire == [])
    }

    @Test(arguments: [false, true]) func openLeavesNothingOpenWhenItFails(isCancelled: Bool) async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        let provider = ScriptedProvider(channel: channel)
        let task = Task {
            try await SFTPFileSystem.open(
                id: .connection(UUID()), on: provider, options: SFTPOptions(), gaps: SFTPGapRecord())
        }
        try await channel.waitForRequests(1)
        if isCancelled { task.cancel() } else { channel.end() }
        await expect(isCancelled ? .cancelled : .unsupported(operation: "sftp subsystem")) {
            try await task.valueInTime
        }
        #expect(channel.closeCount == 1)
    }

    // MARK: Capabilities

    @Test(arguments: [[], [.posixRename], [.copyData], [.statvfs], [.fsync, .hardlink, .limits], all])
    func capabilitiesFollowTheOfferedExtensions(_ extensions: Set<SFTPExtension>) async throws {
        let setup = try await MappingSetup(extensions: extensions)
        let expected = Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: true,
            atomicRename: extensions.contains(.posixRename), sinkPublishesAtomically: false, bulkRemove: false,
            copyWithinFileSystem: extensions.contains(.copyData), checksums: [], setModifiedOnWrite: true,
            setModified: true, posixPermissions: true, symlinks: true, trash: false,
            freeSpace: extensions.contains(.statvfs), maxConcurrentOperations: 8, readOnly: false, limited: false)
        #expect(setup.fileSystem.capabilities(at: .root) == expected)
        #expect(setup.fileSystem.capabilities(at: path("/a/b")) == expected)
        #expect(setup.wire == [])
    }

    // MARK: list

    @Test func listReadsUntilTheEndAndCloses() async throws {
        let setup = try await MappingSetup()
        setup.server.putFolder(bytes("/folder"))
        setup.server.put(bytes("/folder/a"), Data([1, 2, 3]))
        setup.server.putFolder(bytes("/folder/b"))
        setup.server.put(bytes("/other"), Data())
        let batches = try await setup.batches(path("/folder"))
        #expect(batches.map { $0.map(\.name.display) } == [["a", "b"]])
        try await setup.expectClosedOnce()
        // The third takes the place of the first. It is taken back if the end is known before it is sent.
        let reads = setup.wire.count { $0 == "READDIR" }
        #expect((2...3).contains(reads))
        #expect(setup.wire == ["OPENDIR /folder"] + Array(repeating: "READDIR", count: reads) + ["CLOSE"])
    }

    @Test func listTakesTheAttributesFromTheReply() async throws {
        let setup = try await MappingSetup()
        setup.answerListing(with: [
            name(
                "file",
                SFTPAttributes(
                    size: 5, owner: .init(uid: 501, gid: 20), permissions: 0o104755,
                    times: .init(accessed: 1, modified: 4_000_000_000))),
            name(".folder", SFTPAttributes(size: 4096, permissions: 0o040700)),
            name("link", SFTPAttributes(size: 4, permissions: 0o120777)),
            name("pipe", SFTPAttributes(size: 4, permissions: 0o010644)),
            name("unknown", SFTPAttributes(size: 4)),
            SFTPName(filename: [0x61, 0xFF], longname: [], attributes: SFTPAttributes(permissions: 0o100644)),
        ])
        let entries = try await setup.batches(.root).flatMap { $0 }
        #expect(
            entries == [
                Entry(
                    name: FileName(raw: Data("file".utf8)), kind: .file, size: 5, modified: time(4_000_000_000),
                    permissions: POSIXPermissions(mode: 0o4755, owner: "501", group: "20"), isHidden: false,
                    backendSpecific: [:]),
                Entry(
                    name: FileName(raw: Data(".folder".utf8)), kind: .directory,
                    permissions: POSIXPermissions(mode: 0o700), isHidden: true, backendSpecific: [:]),
                Entry(
                    name: FileName(raw: Data("link".utf8)), kind: .symlink,
                    permissions: POSIXPermissions(mode: 0o777), isHidden: false, backendSpecific: [:]),
                Entry(
                    name: FileName(raw: Data("pipe".utf8)), kind: .other,
                    permissions: POSIXPermissions(mode: 0o644), isHidden: false, backendSpecific: [:]),
                Entry(
                    name: FileName(raw: Data("unknown".utf8)), kind: .other, isHidden: false, backendSpecific: [:]),
                Entry(
                    name: FileName(raw: Data([0x61, 0xFF])), kind: .file,
                    permissions: POSIXPermissions(mode: 0o644), isHidden: false, backendSpecific: [:]),
            ])
    }

    @Test func listKeepsTwoREADDIRsOutstandingAndTheOrderOfTheRequests() async throws {
        let setup = try await MappingSetup()
        for name in "abcdef" { setup.server.put(bytes("/\(name)"), Data()) }
        setup.server.setNamesPerReply(2)
        setup.server.override = { if case .readdir = $0 { .hold } else { nil } }
        let task = Task { try await setup.batches(.root) }
        let isRunning = Mutex(true)
        let releasing = Task {
            while isRunning.withLock({ $0 }) {
                try await waitUntil { setup.server.held.count == 2 || !isRunning.withLock { $0 } }
                // A third would have come by now.
                try await Task.sleep(for: .milliseconds(20))
                #expect(setup.server.held.count <= 2)
                setup.server.release(in: setup.server.held.indices.reversed())
            }
        }
        // The first two replies go out in the wrong order; after them there is a pair for each two replies read.
        let batches = try await task.valueInTime
        isRunning.withLock { $0 = false }
        try await releasing.value
        #expect(batches.map { $0.map(\.name.display) } == [["a", "b"], ["c", "d"], ["e", "f"]])
        #expect(setup.channel.peakRequests == 2)
    }

    @Test func listReadsNoFurtherAheadThanTwoReplies() async throws {
        let setup = try await MappingSetup()
        for number in 0..<50 { setup.server.put(bytes("/\(number + 10)"), Data()) }
        setup.server.setNamesPerReply(1)
        var batches = setup.fileSystem.list(.root).makeAsyncIterator()
        #expect(try await batches.next()?.map(\.name.display) == ["10"])
        // `.`, `..` and the first file were read.
        try await setup.expectWire(["OPENDIR /"] + Array(repeating: "READDIR", count: 5))
        try await Task.sleep(for: .milliseconds(50))
        #expect(setup.wire.count == 6)
        #expect(try await batches.next()?.map(\.name.display) == ["11"])
        #expect(try await batches.next()?.map(\.name.display) == ["12"])
    }

    @Test func listClosesOnceAfterAnError() async throws {
        let setup = try await MappingSetup()
        setup.refuse("READDIR", .permissionDenied)
        await expect(.permissionDenied(.root)) { try await setup.batches(.root) }
        try await setup.expectClosedOnce()
    }

    @Test func listClosesOnceWhenItIsCancelled() async throws {
        let setup = try await MappingSetup()
        setup.server.override = { if case .readdir = $0 { .hold } else { nil } }
        let task = Task { try await setup.batches(.root) }
        try await waitUntil { setup.server.held.count == 2 }
        task.cancel()
        await expect(.cancelled) { try await task.valueInTime }
        try await setup.expectClosedOnce()
        setup.server.release(in: [0, 1])
        #expect(try await setup.fileSystem.stat(.root, followSymlinks: false).kind == .directory)
    }

    @Test func listClosesOnceWhenItIsDroppedHalfRead() async throws {
        let setup = try await MappingSetup()
        for name in "abc" { setup.server.put(bytes("/\(name)"), Data()) }
        setup.server.setNamesPerReply(1)
        func readOne() async throws {
            for try await _ in setup.fileSystem.list(.root) { return }
        }
        try await readOne()
        try await setup.expectClosedOnce()
    }

    @Test func listStopsPastItsLimit() async throws {
        let setup = try await MappingSetup()
        for name in "abc" { setup.server.put(bytes("/\(name)"), Data()) }
        // With `.` and `..`.
        #expect(try await names(setup.listing(.root, limit: 5)) == ["a", "b", "c"])
        await expect(tooLong) { try await names(setup.listing(.root, limit: 4)) }
        try await waitUntil { setup.wire.count { $0 == "CLOSE" } == 2 }
        #expect(!setup.channel.hasEnded)
    }

    @Test func listEndsWhenTheServerSendsEmptyRepliesForEver() async throws {
        let setup = try await MappingSetup()
        setup.server.override = { request in
            guard case .readdir(let id, _) = request else { return nil }
            return .reply(.name(id: id, names: []))
        }
        await expect(tooLong) { try await names(setup.listing(.root, limit: 10)) }
        try await setup.expectClosedOnce()
    }

    @Test func listTellsAFileFromNothing() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data())
        await expect(.notADirectory(path("/file"))) { try await setup.batches(path("/file")) }
        try await setup.expectWire(["OPENDIR /file", "STAT /file"])
        await expect(.notFound(path("/none"))) { try await setup.batches(path("/none")) }
        setup.refuse("OPENDIR", .permissionDenied)
        await expect(.permissionDenied(path("/file"))) { try await setup.batches(path("/file")) }
    }

    /// SFTPGo opens a file as a folder, and refuses only to read it.
    @Test func listTellsAFileThatWasOpenedAsAFolder() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data())
        setup.server.putFolder(bytes("/folder"))
        setup.server.override = { request in
            switch request {
            case .opendir(let id, _): .reply(.handle(id: id, handle: [1]))
            case .readdir(let id, _): .reply(.status(id: id, code: .failure, text: nil))
            case .close(let id, _): .reply(.status(id: id, code: .ok, text: nil))
            default: nil
            }
        }
        await expect(.notADirectory(path("/file"))) { try await setup.batches(path("/file")) }
        try await waitUntil { setup.wire.contains("CLOSE") }
        #expect(setup.wire.count { $0 == "STAT /file" } == 1)
        await expect(failure) { try await setup.batches(path("/folder")) }
    }

    // MARK: stat

    @Test func statOfAFileIsOneRequest() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data([1]))
        let entry = try await setup.fileSystem.stat(path("/file"), followSymlinks: false)
        #expect(
            entry
                == Entry(
                    name: FileName(raw: Data("file".utf8)), kind: .file, size: 1, modified: time(1000),
                    permissions: POSIXPermissions(mode: 0o644), isHidden: false, backendSpecific: [:]))
        try await setup.expectWire(["LSTAT /file"])
        let root = try await setup.fileSystem.stat(.root, followSymlinks: false)
        #expect(root.name.display == "/")
        #expect(root.kind == .directory)
        await expect(.notFound(path("/none"))) {
            try await setup.fileSystem.stat(path("/none"), followSymlinks: false)
        }
    }

    @Test func statOfALinkAsksForItsTarget() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data([1]))
        setup.server.putLink(bytes("/link"), to: "/file")
        let link = try await setup.fileSystem.stat(path("/link"), followSymlinks: false)
        #expect(link.kind == .symlink)
        #expect(link.size == nil)
        #expect(link.symlinkTarget == "/file")
        let file = try await setup.fileSystem.stat(path("/link"), followSymlinks: true)
        #expect(file.name.display == "link")
        #expect(file.kind == .file)
        #expect(file.symlinkTarget == nil)
        try await setup.expectWire(["LSTAT /link", "READLINK /link", "STAT /link"])

        setup.refuse("READLINK", .failure)
        let unread = try await setup.fileSystem.stat(path("/link"), followSymlinks: false)
        #expect(unread.kind == .symlink)
        #expect(unread.symlinkTarget == nil)
        setup.refuse("READLINK", .noSuchFile)
        await expect(.notFound(path("/link"))) {
            try await setup.fileSystem.stat(path("/link"), followSymlinks: false)
        }
    }

    /// SFTPGo answers FAILURE for a loop of links, where OpenSSH says that there is nothing.
    @Test func aLinkThatCannotBeFollowedLeadsToNothing() async throws {
        let setup = try await MappingSetup()
        setup.server.putLink(bytes("/link"), to: "/link")
        setup.server.put(bytes("/file"), Data())
        setup.refuse("STAT", .failure)
        await expect(.notFound(path("/link"))) {
            try await setup.fileSystem.stat(path("/link"), followSymlinks: true)
        }
        try await setup.expectWire(["STAT /link", "LSTAT /link"])
        await expect(failure) { try await setup.fileSystem.stat(path("/file"), followSymlinks: true) }
        setup.refuse("STAT", .permissionDenied)
        await expect(.permissionDenied(path("/link"))) {
            try await setup.fileSystem.stat(path("/link"), followSymlinks: true)
        }
    }

    @Test(arguments: [0, 2]) func aLinkHasExactlyOneTarget(_ count: Int) async throws {
        let setup = try await MappingSetup()
        setup.server.putLink(bytes("/link"), to: "/file")
        setup.server.override = { request in
            guard case .readlink(let id, _) = request else { return nil }
            return .reply(.name(id: id, names: Array(repeating: name("a", SFTPAttributes()), count: count)))
        }
        let error = VFSError.protocolViolation(detail: "SFTP reply to READLINK without exactly one name")
        await expect(error) { try await setup.fileSystem.stat(path("/link"), followSymlinks: false) }
        try await setup.channel.waitForEnd()
        await expect(error) { try await setup.fileSystem.stat(path("/link"), followSymlinks: false) }
    }

    @Test func eightCallsAreOnTheWireTogetherAndGetTheirOwnReplies() async throws {
        let setup = try await MappingSetup()
        for number in 0..<8 { setup.server.put(bytes("/\(number)"), Data(count: number)) }
        setup.server.override = { if case .lstat = $0 { .hold } else { nil } }
        let tasks = (0..<8).map { number in
            Task { try await setup.fileSystem.stat(path("/\(number)"), followSymlinks: false) }
        }
        try await waitUntil { setup.server.held.count == 8 }
        setup.server.release(in: (0..<8).reversed())
        for (number, task) in tasks.enumerated() {
            let entry = try await task.valueInTime
            #expect(entry.name.display == "\(number)")
            #expect(entry.size == UInt64(number))
        }
    }

    // MARK: Files

    @Test func openReadAndOpenWriteSendTheirRows() async throws {
        let setup = try await MappingSetup(extensions: all)
        let sink = try await setup.fileSystem.openWrite(path("/file"), options: WriteOptions(mode: .create))
        try await sink.write(Data([1, 2, 3]))
        try await sink.finish()
        // Without `sftp.fsyncAfterUpload` there is no fsync.
        try await setup.expectWire(["OPEN /file wcx", "WRITE", "CLOSE"])
        let source = try await setup.fileSystem.openRead(path("/file"), offset: 1)
        #expect(try await source.read(upTo: 10) == Data([2, 3]))
        await source.close()
        try await setup.expectWire([
            "OPEN /file wcx", "WRITE", "CLOSE", "OPEN /file r", "FSTAT", "READ", "READ", "CLOSE",
        ])
    }

    @Test func theOptionAsksForFsync() async throws {
        var options = SFTPOptions()
        options.fsyncAfterUpload = true
        let setup = try await MappingSetup(extensions: all, options: options)
        try await setup.fileSystem.openWrite(path("/file"), options: WriteOptions(mode: .create)).finish()
        try await setup.expectWire(["OPEN /file wcx", "fsync", "CLOSE"])
    }

    @Test func aFailedOpenIsExplained() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data([1]))
        setup.server.putFolder(bytes("/folder"))
        let (file, folder) = (path("/file"), path("/folder"))
        await expect(.alreadyExists(file)) {
            try await setup.fileSystem.openWrite(file, options: WriteOptions(mode: .create))
        }
        try await setup.expectWire(["OPEN /file wcx", "LSTAT /file"])
        for mode in [WriteOptions.Mode.create, .truncate] {
            await expect(.isADirectory(folder)) {
                try await setup.fileSystem.openWrite(folder, options: WriteOptions(mode: mode))
            }
        }
        await expect(.isADirectory(folder)) { try await setup.fileSystem.openRead(folder, offset: 0) }
        setup.refuse("OPEN", .failure)
        await expect(.isADirectory(folder)) { try await setup.fileSystem.openRead(folder, offset: 0) }
        // As SFTPGo says it.
        setup.refuse("OPEN", .unsupported)
        await expect(.isADirectory(folder)) { try await setup.fileSystem.openRead(folder, offset: 0) }
        for mode in [WriteOptions.Mode.create, .truncate] {
            await expect(.isADirectory(folder)) {
                try await setup.fileSystem.openWrite(folder, options: WriteOptions(mode: mode))
            }
            await expect(.unsupported(operation: "OPEN")) {
                try await setup.fileSystem.openWrite(file, options: WriteOptions(mode: mode))
            }
        }
        setup.refuse("OPEN", .failure)
        // LSTAT says nothing that explains these.
        await expect(failure) { try await setup.fileSystem.openRead(file, offset: 0) }
        await expect(failure) {
            try await setup.fileSystem.openWrite(file, options: WriteOptions(mode: .truncate))
        }
        await expect(failure) {
            try await setup.fileSystem.openWrite(path("/new"), options: WriteOptions(mode: .create))
        }
        #expect(setup.server.content(bytes("/file")) == Data([1]))
    }

    @Test func aGapIsKnownToTheNextSessionOfTheConnection() async throws {
        let first = try await MappingSetup()
        let target = path("/file")
        let sink = try await first.fileSystem.openWrite(target, options: WriteOptions(mode: .create))
        try await sink.write(Data([1, 2, 3]))
        first.refuse("CLOSE", .failure)
        await expect(failure) { try await sink.finish() }

        let options = WriteOptions(mode: .resume(at: 3))
        let second = try await MappingSetup(server: first.server, gaps: first.fileSystem.gaps)
        await expect(.unsupported(operation: "resume")) {
            try await second.fileSystem.openWrite(target, options: options)
        }
        #expect(second.wire == [])
        // Without the record it would be continued.
        let other = try await MappingSetup(server: first.server)
        first.server.override = nil
        await (try other.fileSystem.openWrite(target, options: options)).abort()
    }

    // MARK: Creating and removing

    @Test func createDirectory() async throws {
        let setup = try await MappingSetup()
        try await setup.fileSystem.createDirectory(path("/a"))
        try await setup.expectWire(["MKDIR /a"])
        await expect(.alreadyExists(path("/a"))) { try await setup.fileSystem.createDirectory(path("/a")) }
        try await setup.expectWire(["MKDIR /a", "MKDIR /a", "LSTAT /a"])
        setup.refuse("MKDIR", .failure)
        await expect(failure) { try await setup.fileSystem.createDirectory(path("/b")) }
        setup.refuse("MKDIR", .noSuchFile)
        await expect(.notFound(path("/b/c"))) { try await setup.fileSystem.createDirectory(path("/b/c")) }
    }

    @Test(arguments: [SFTPStatusCode.failure, .permissionDenied])
    func removeTriesRMDIROnlyForAFolder(_ code: SFTPStatusCode) async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data())
        setup.server.putFolder(bytes("/folder"))
        setup.server.putLink(bytes("/link"), to: "/folder")
        try await setup.fileSystem.remove(path("/file"))
        try await setup.expectWire(["REMOVE /file"])
        setup.refuse("REMOVE", code)
        try await setup.fileSystem.remove(path("/folder"))
        try await setup.expectWire(["REMOVE /file", "REMOVE /folder", "LSTAT /folder", "RMDIR /folder"])
        setup.server.putFolder(bytes("/folder"))
        await expect(code == .failure ? failure : .permissionDenied(path("/link"))) {
            try await setup.fileSystem.remove(path("/link"))
        }
        #expect(setup.wire.suffix(2) == ["REMOVE /link", "LSTAT /link"])
        #expect(setup.server.paths == ["/folder", "/link"])
    }

    @Test func removeOfAFolderThatIsNotEmpty() async throws {
        let setup = try await MappingSetup()
        setup.server.putFolder(bytes("/folder"))
        setup.server.put(bytes("/folder/file"), Data())
        let folder = path("/folder")
        await expect(.directoryNotEmpty(folder)) { try await setup.fileSystem.remove(folder) }
        await expect(.directoryNotEmpty(folder)) { try await setup.fileSystem.remove(folder, isDirectory: true) }
        await expect(.notFound(path("/none"))) { try await setup.fileSystem.remove(path("/none")) }
        await expect(.unsupported(operation: "remove the root folder")) { try await setup.fileSystem.remove(.root) }
        await expect(.unsupported(operation: "remove the root folder")) {
            try await setup.fileSystem.remove(.root, isDirectory: true)
        }
        #expect(setup.server.paths == ["/folder", "/folder/file"])
    }

    @Test func removeWithAKindRemovesNothingElse() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data())
        setup.server.putFolder(bytes("/folder"))
        setup.server.putLink(bytes("/link"), to: "/folder")
        let fileSystem = setup.fileSystem
        await expect(.isADirectory(path("/folder"))) {
            try await fileSystem.remove(path("/folder"), isDirectory: false)
        }
        await expect(.notADirectory(path("/file"))) { try await fileSystem.remove(path("/file"), isDirectory: true) }
        await expect(.notADirectory(path("/link"))) { try await fileSystem.remove(path("/link"), isDirectory: true) }
        for isDirectory in [false, true] {
            await expect(.notFound(path("/none"))) {
                try await fileSystem.remove(path("/none"), isDirectory: isDirectory)
            }
        }
        #expect(setup.server.paths == ["/file", "/folder", "/link"])
        let count = setup.wire.count
        try await fileSystem.remove(path("/folder"), isDirectory: true)
        try await fileSystem.remove(path("/file"), isDirectory: false)
        #expect(setup.wire.dropFirst(count) == ["RMDIR /folder", "REMOVE /file"])
    }

    /// SFTPGo answers FAILURE also when the item is no folder.
    @Test func aRefusedRMDIRIsExplainedByLSTAT() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data())
        setup.server.putFolder(bytes("/folder"))
        setup.server.putLink(bytes("/link"), to: "/folder")
        setup.refuse("RMDIR", .failure)
        for (name, error) in [
            ("/file", VFSError.notADirectory(path("/file"))), ("/link", .notADirectory(path("/link"))),
            ("/folder", .directoryNotEmpty(path("/folder"))),
            // LSTAT says nothing that explains it.
            ("/none", failure),
        ] {
            let count = setup.wire.count
            await expect(error) { try await setup.fileSystem.remove(path(name), isDirectory: true) }
            #expect(setup.wire.dropFirst(count) == ["RMDIR \(name)", "LSTAT \(name)"])
        }
        #expect(setup.server.paths == ["/file", "/folder", "/link"])
    }

    /// The protocol lets a server leave the kind out.
    @Test func aRefusedRMDIROfAnItemOfUnknownKindIsAFolderWithContent() async throws {
        let setup = try await MappingSetup()
        setup.server.override = { request in
            switch request {
            case .rmdir(let id, _): .reply(.status(id: id, code: .failure, text: nil))
            case .lstat(let id, _): .reply(.attributes(id: id, attributes: SFTPAttributes(size: 20)))
            default: nil
            }
        }
        await expect(.directoryNotEmpty(path("/folder"))) {
            try await setup.fileSystem.remove(path("/folder"), isDirectory: true)
        }
    }

    // MARK: rename

    @Test func renameWithoutOverwriteLooksFirst() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data([1]))
        try await setup.fileSystem.rename(source, to: target, overwrite: false)
        try await setup.expectWire(["LSTAT /target", "RENAME /source /target"])
        setup.server.put(bytes("/source"), Data([2]))
        await expect(.alreadyExists(target)) {
            try await setup.fileSystem.rename(source, to: target, overwrite: false)
        }
        #expect(setup.wire.dropFirst(2) == ["LSTAT /target"])
        #expect(setup.server.content(bytes("/target")) == Data([1]))
        // Nobody knows whether there is something at the target.
        setup.refuse("LSTAT", .permissionDenied)
        await expect(.permissionDenied(target)) {
            try await setup.fileSystem.rename(source, to: target, overwrite: false)
        }
        #expect(setup.server.content(bytes("/target")) == Data([1]))
    }

    @Test func renameWithPosixRenameIsOneRequest() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.put(bytes("/target"), Data([2]))
        try await setup.fileSystem.rename(source, to: target, overwrite: true)
        try await setup.expectWire(["posix-rename /source /target"])
        #expect(setup.server.content(bytes("/target")) == Data([1]))
        await expect(.notFound(source)) { try await setup.fileSystem.rename(source, to: target, overwrite: true) }
    }

    @Test func renameWithoutPosixRenameMovesTheTargetAside() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/source"), Data([1]))
        try await setup.fileSystem.rename(source, to: target, overwrite: true)
        try await setup.expectWire(["RENAME /source /target"])
        setup.server.put(bytes("/source"), Data([2]))
        try await setup.fileSystem.rename(source, to: target, overwrite: true)
        #expect(
            setup.wire.dropFirst() == [
                "RENAME /source /target", "LSTAT /target", "LSTAT /source", "RENAME /target /aside",
                "RENAME /source /target", "REMOVE /aside",
            ])
        #expect(setup.server.paths == ["/target"])
        #expect(setup.server.content(bytes("/target")) == Data([2]))
        #expect(setup.warnings == [])
    }

    /// As OpenSSH answers when the folders are on two disks. The engine copies after `unsupported` only.
    @Test(arguments: [Set<SFTPExtension>(), all], [false, true])
    func aRefusedMoveToAnotherFolderIsUnsupported(_ extensions: Set<SFTPExtension>, overwrite: Bool) async throws {
        let setup = try await MappingSetup(extensions: extensions)
        let (operation, moved) = (overwrite && !extensions.isEmpty ? "posix-rename" : "RENAME", path("/folder/moved"))
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.putFolder(bytes("/folder"))
        setup.refuse("\(operation) /source /folder/moved", .failure)
        await expect(.unsupported(operation: operation)) {
            try await setup.fileSystem.rename(source, to: moved, overwrite: overwrite)
        }
        if overwrite {
            setup.server.put(bytes("/folder/moved"), Data([2]))
            await expect(.unsupported(operation: operation)) {
                try await setup.fileSystem.rename(source, to: moved, overwrite: true)
            }
            #expect(setup.server.content(bytes("/folder/moved")) == Data([2]))
        }
        #expect(setup.server.content(bytes("/source")) == Data([1]))
        // Every other answer keeps its meaning, and so does this one within a folder.
        setup.refuse("\(operation) /source /folder/moved", .permissionDenied)
        await expect(.permissionDenied(source)) {
            try await setup.fileSystem.rename(source, to: moved, overwrite: overwrite)
        }
        setup.refuse("\(operation) /source /target", .failure)
        await expect(failure) { try await setup.fileSystem.rename(source, to: target, overwrite: overwrite) }
    }

    @Test func aFolderInTheWayOfPosixRenameIsNamed() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.putFolder(bytes("/folder"))
        setup.server.putFolder(bytes("/folder/inner"))
        setup.refuse("posix-rename", .failure)
        await expect(.isADirectory(path("/folder/inner"))) {
            try await setup.fileSystem.rename(source, to: path("/folder/inner"), overwrite: true)
        }
    }

    @Test(arguments: [false, true]) func renameThatFailsHalfwayKeepsBothFiles(isCancelled: Bool) async throws {
        let setup = try await MappingSetup()
        setup.putSourceAndTarget()
        let count = Mutex(0)
        setup.server.override = { request in
            switch wire(request) {
            case "RENAME /target /aside" where isCancelled: return .hold
            case "RENAME /source /target":
                // The first is refused by the server, because there is a target.
                let isFirst = count.withLock { count in
                    count += 1
                    return count == 1
                }
                return isFirst
                    ? nil : .reply(.status(id: request.id ?? 0, code: .permissionDenied, text: nil))
            default: return nil
            }
        }
        let task = Task { try await setup.fileSystem.rename(source, to: target, overwrite: true) }
        if isCancelled {
            try await waitUntil { setup.server.held.count == 1 }
            task.cancel()
            setup.server.release(0)
        }
        await expect(.permissionDenied(source)) { try await task.valueInTime }
        #expect(setup.wire.last == "RENAME /aside /target")
        setup.expectBothFiles()
    }

    @Test func renameThatHasMovedTheTargetAsideIsNotCancelled() async throws {
        let setup = try await MappingSetup()
        setup.putSourceAndTarget()
        setup.server.override = { wire($0) == "RENAME /target /aside" ? .hold : nil }
        let task = Task { try await setup.fileSystem.rename(source, to: target, overwrite: true) }
        try await waitUntil { setup.server.held.count == 1 }
        task.cancel()
        setup.server.release(0)
        try await task.valueInTime
        #expect(setup.server.paths == ["/target"])
        #expect(setup.server.content(bytes("/target")) == Data([1]))
    }

    @Test func renameChangesNothingIfTheTargetCannotBeMovedAside() async throws {
        let setup = try await MappingSetup()
        setup.putSourceAndTarget()
        setup.refuse("RENAME /target /aside", .permissionDenied)
        // The first error, not that of our own step.
        await expect(failure) { try await setup.fileSystem.rename(source, to: target, overwrite: true) }
        setup.expectBothFiles()
    }

    @Test func aFileThatStaysAsideIsLogged() async throws {
        let setup = try await MappingSetup()
        setup.putSourceAndTarget()
        setup.refuse("REMOVE /aside", .failure)
        try await setup.fileSystem.rename(source, to: target, overwrite: true)
        #expect(setup.server.paths == ["/aside", "/target"])
        #expect(setup.warnings.count == 1)

        let lost = try await MappingSetup()
        lost.putSourceAndTarget()
        lost.server.override = { wire($0) == "RENAME /target /aside" ? .hold : nil }
        let task = Task { try await lost.fileSystem.rename(source, to: target, overwrite: true) }
        try await waitUntil { lost.server.held.count == 1 }
        lost.channel.end()
        await expect(.connectionLost) { try await task.valueInTime }
        #expect(lost.server.paths == ["/aside", "/source"])
        #expect(lost.lines.values.map(\.level) == [.error])
    }

    @Test(arguments: [Set<SFTPExtension>(), all])
    func renameOntoItselfLosesNothing(_ extensions: Set<SFTPExtension>) async throws {
        let setup = try await MappingSetup(extensions: extensions)
        setup.server.put(bytes("/source"), Data([1]))
        for overwrite in [false, true] {
            try await setup.fileSystem.rename(source, to: source, overwrite: overwrite)
            await expect(.notFound(target)) {
                try await setup.fileSystem.rename(target, to: target, overwrite: overwrite)
            }
        }
        #expect(Set(setup.wire) == ["LSTAT /source", "LSTAT /target"])
        #expect(setup.server.content(bytes("/source")) == Data([1]))
    }

    @Test func renameWithoutPosixRenameReplacesOnlyAFileByAFile() async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data([1]))
        setup.server.putFolder(bytes("/folder"))
        let (file, folder) = (path("/file"), path("/folder"))
        await expect(.isADirectory(folder)) { try await setup.fileSystem.rename(file, to: folder, overwrite: true) }
        await expect(.notADirectory(file)) { try await setup.fileSystem.rename(folder, to: file, overwrite: true) }
        await expect(.notFound(path("/none"))) {
            try await setup.fileSystem.rename(path("/none"), to: file, overwrite: true)
        }
        // Another reason than the target.
        setup.refuse("RENAME", .failure)
        await expect(failure) { try await setup.fileSystem.rename(file, to: path("/new"), overwrite: true) }
        await expect(.notFound(path("/none"))) {
            try await setup.fileSystem.rename(path("/none"), to: file, overwrite: true)
        }
        #expect(setup.server.paths == ["/file", "/folder"])
        #expect(!setup.wire.contains { $0.contains("aside") })
    }

    // MARK: setAttributes

    @Test(
        arguments: [
            (AttributeChanges(permissions: 0o4755), SFTPAttributes(permissions: 0o4755)),
            (AttributeChanges(modified: time(5)), SFTPAttributes(times: .init(accessed: 5, modified: 5))),
            (
                AttributeChanges(modified: time(0xFFFF_FFFF), permissions: 0o600),
                SFTPAttributes(permissions: 0o600, times: .init(accessed: .max, modified: .max))
            ),
        ])
    func setAttributesIsOneSETSTATAfterLSTAT(_ changes: AttributeChanges, _ expected: SFTPAttributes) async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data())
        try await setup.fileSystem.setAttributes(path("/file"), changes)
        #expect(setup.wire == ["LSTAT /file", "SETSTAT /file"])
        guard case .setstat(_, _, let attributes) = setup.requests.last else {
            Issue.record("no SETSTAT")
            return
        }
        #expect(attributes == expected)
    }

    /// Every server that was tried changes the target of the link instead (protocols.md section 4.3).
    @Test(
        arguments: [
            ("modified", AttributeChanges(modified: time(5))), ("permissions", AttributeChanges(permissions: 0o600)),
            ("modified", AttributeChanges(modified: time(5), permissions: 0o600)),
        ], ["/file", "/folder", "/none"])
    func theAttributesOfALinkAreNeverSet(_ change: (String, AttributeChanges), _ target: String) async throws {
        let setup = try await MappingSetup()
        setup.server.put(bytes("/file"), Data())
        setup.server.putFolder(bytes("/folder"))
        setup.server.putLink(bytes("/link"), to: target)
        await expect(.unsupported(operation: change.0)) {
            try await setup.fileSystem.setAttributes(path("/link"), change.1)
        }
        #expect(setup.wire == ["LSTAT /link"])
    }

    @Test func setAttributesOfNothingSendsNoSETSTAT() async throws {
        let setup = try await MappingSetup()
        await expect(.notFound(path("/none"))) {
            try await setup.fileSystem.setAttributes(path("/none"), AttributeChanges(permissions: 0o600))
        }
        #expect(setup.wire == ["LSTAT /none"])
    }

    @Test(
        arguments: [
            ("owner", AttributeChanges(permissions: 0o600, owner: "0")),
            ("group", AttributeChanges(permissions: 0o600, group: "0")),
            ("created", AttributeChanges(created: time(5))),
            ("locked", AttributeChanges(locked: true)),
            ("tags", AttributeChanges(modified: time(5), tags: [])),
            ("modified", AttributeChanges(modified: time(-1), permissions: 0o600)),
            ("modified", AttributeChanges(modified: time(0x1_0000_0000))),
        ])
    func whatCannotBeSetIsRefusedWithoutARequest(_ field: String, _ changes: AttributeChanges) async throws {
        let setup = try await MappingSetup()
        await expect(.unsupported(operation: field)) { try await setup.fileSystem.setAttributes(.root, changes) }
        try await setup.fileSystem.setAttributes(.root, AttributeChanges())
        #expect(setup.wire == [])
    }

    // MARK: copyWithinFileSystem

    @Test func copyIsMadeByTheServer() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data([1, 2, 3]))
        try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        try await setup.expectWire(["OPEN /source r", "FSTAT", "OPEN /target wcx", "copy-data", "CLOSE", "CLOSE"])
        #expect(setup.copies == [copyData(at: 0, length: 0)])
        #expect(setup.server.content(bytes("/target")) == Data([1, 2, 3]))
        #expect(setup.server.openHandles == 0)
    }

    /// The setup copies 4 bytes with one request.
    @Test(arguments: [(0, []), (4, []), (5, [4]), (8, [4]), (9, [4, 8])] as [(Int, [UInt64])])
    func aLongCopyIsMadeInPieces(_ count: Int, _ ends: [UInt64]) async throws {
        let setup = try await MappingSetup(extensions: all)
        let content = Data((0..<UInt8(count)))
        setup.server.put(bytes("/source"), content)
        let progress = Recorder<UInt64>()
        try await setup.fileSystem.copyWithinFileSystem(source, to: target) { progress.append($0) }
        #expect(setup.server.content(bytes("/target")) == content)
        #expect(
            setup.copies == ends.map { copyData(at: $0 - 4, length: 4) } + [copyData(at: ends.last ?? 0, length: 0)])
        #expect(progress.values == ends + [UInt64(count)])
    }

    /// Each piece has the whole limit.
    @Test func allPiecesTogetherMayTakeLongerThanTheLimit() async throws {
        let clock = ManualClock()
        let setup = try await MappingSetup(extensions: all, clock: clock)
        setup.server.put(bytes("/source"), Data(count: 9))
        setup.server.override = { wire($0) == "copy-data" ? .hold : nil }
        let task = Task { try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil) }
        for piece in 1...3 {
            try await waitUntil {
                setup.copies.count == piece && setup.server.held.count == 1 && clock.sleeperCount > 0
            }
            clock.advance(by: .seconds(100))
            setup.server.release(0)
        }
        try await task.valueInTime
        #expect(setup.server.content(bytes("/target")) == Data(count: 9))
    }

    @Test func aSourceThatIsCutDuringTheCopyFailsIt() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data(count: 9))
        setup.server.override = { request in
            guard case .fstat(let id, _) = request else { return nil }
            return .reply(.attributes(id: id, attributes: SFTPAttributes(size: 20)))
        }
        await #expect(throws: VFSError.self) {
            try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        }
        #expect(setup.server.paths == ["/source"])
    }

    @Test func copyNeedsTheExtensionAndASource() async throws {
        let without = try await MappingSetup()
        await expect(.unsupported(operation: "copyWithinFileSystem")) {
            try await without.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        }
        #expect(without.wire == [])
        let setup = try await MappingSetup(extensions: all)
        await expect(.notFound(source)) {
            try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        }
        #expect(setup.server.paths == [])
    }

    @Test func copyNeverTouchesAnExistingTarget() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.putSourceAndTarget()
        await expect(.alreadyExists(target)) {
            try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        }
        await expect(.alreadyExists(source)) {
            try await setup.fileSystem.copyWithinFileSystem(source, to: source, progress: nil)
        }
        try await waitUntil { setup.server.openHandles == 0 }
        #expect(!setup.wire.contains { $0.hasPrefix("REMOVE") })
        setup.expectBothFiles()
    }

    @Test(arguments: [false, true]) func aFailedCopyRemovesItsTarget(failsAtClose: Bool) async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.override = { request in
            let fails =
                if case .close(_, [0, 0, 0, 1]) = request { failsAtClose } else {
                    !failsAtClose && wire(request) == "copy-data"
                }
            return fails ? .reply(.status(id: request.id ?? 0, code: .failure, text: nil)) : nil
        }
        await expect(failure) {
            try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        }
        #expect(setup.server.paths == ["/source"])
        try await waitUntil { setup.wire.count { $0 == "CLOSE" } == 2 }
        #expect(setup.server.violations == [])
    }

    /// The space is asked for while the unfinished copy still fills it.
    @Test(arguments: [0, 1] as [UInt64]) func aFailedCopyOnAFullDiskSaysSo(freeBlocks: UInt64) async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.override = { request in
            switch wire(request) {
            case "copy-data": return .reply(.status(id: request.id ?? 0, code: .failure, text: nil))
            case "statvfs /target":
                return .reply(.extendedReply(id: request.id ?? 0, body: statistics(freeBlocks, of: 4096).body))
            default: return nil
            }
        }
        await expect(freeBlocks == 0 ? .insufficientSpace : failure) {
            try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        }
        #expect(setup.server.paths == ["/source"])
        let end = setup.wire.drop { $0 != "copy-data" }
        #expect(end.first { $0.hasPrefix("statvfs") || $0.hasPrefix("REMOVE") } == "statvfs /target")
    }

    @Test func aCancelledCopyRemovesItsTarget() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.override = { wire($0) == "copy-data" ? .hold : nil }
        let task = Task { try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil) }
        try await waitUntil { setup.server.held.count == 1 }
        task.cancel()
        await expect(.cancelled) { try await task.valueInTime }
        try await waitUntil { setup.server.paths == ["/source"] && setup.server.openHandles == 0 }
        #expect(setup.wire.count { $0 == "CLOSE" } == 2)
        setup.server.release(0)
        #expect(try await setup.fileSystem.stat(source, followSymlinks: false).size == 1)
    }

    /// The pool closes the session of a cancelled item, and the server would then not get to the removal. So the copy
    /// waits for it, but not for ever.
    @Test(arguments: [false, true]) func aCancelledCopyWaitsForTheRemoval(isAnswered: Bool) async throws {
        let clock = ManualClock()
        let setup = try await MappingSetup(extensions: all, clock: clock)
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.override = { wire($0) == "copy-data" || wire($0) == "REMOVE /target" ? .hold : nil }
        let hasEnded = Recorder<Void>()
        let task = Task {
            defer { hasEnded.append(()) }
            try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
        }
        try await waitUntil { setup.server.held.count == 1 }
        task.cancel()
        try await waitUntil { setup.server.held.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(hasEnded.values.isEmpty)
        if isAnswered {
            setup.server.release(1)
        } else {
            try await waitUntil {
                clock.advance(by: .milliseconds(100))
                return !hasEnded.values.isEmpty
            }
        }
        await expect(.cancelled) { try await task.valueInTime }
    }

    @Test func aCopyMayTakeLongerThanOtherRequests() async throws {
        let clock = ManualClock()
        let setup = try await MappingSetup(extensions: all, clock: clock)
        setup.server.put(bytes("/source"), Data([1]))
        setup.server.override = { wire($0) == "copy-data" ? .hold : nil }
        let task = Task { try await setup.fileSystem.copyWithinFileSystem(source, to: target, progress: nil) }
        try await waitUntil { setup.server.held.count == 1 && clock.sleeperCount > 0 }
        clock.advance(by: .seconds(119))
        setup.server.release(0)
        try await task.valueInTime
    }

    // MARK: The other operations

    @Test(arguments: [(3, 4096, 12_288), (0, 4096, 0), (.max, 2, .max)] as [(UInt64, UInt64, UInt64)])
    func freeSpaceIsWhatTheUserMayUse(_ blocks: UInt64, _ size: UInt64, _ expected: UInt64) async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.override = { request in
            guard case .extended(let id, _, _) = request else { return nil }
            return .reply(.extendedReply(id: id, body: statistics(blocks, of: size).body))
        }
        #expect(try await setup.fileSystem.freeSpace(at: path("/a")) == expected)
        try await setup.expectWire(["statvfs /a"])
    }

    @Test func freeSpaceNeedsTheExtensionAndAWholeReply() async throws {
        let without = try await MappingSetup()
        await expect(.unsupported(operation: "freeSpace")) { try await without.fileSystem.freeSpace(at: .root) }
        #expect(without.wire == [])
        let setup = try await MappingSetup(extensions: all)
        setup.server.override = { request in
            guard case .extended(let id, _, _) = request else { return nil }
            return .reply(.extendedReply(id: id, body: [1]))
        }
        let error = await #expect(throws: VFSError.self) { try await setup.fileSystem.freeSpace(at: .root) }
        #expect(isProtocolViolation(error))
        try await setup.channel.waitForEnd()
    }

    /// The scripted server offers extensions with `@openssh.com`, or none.
    @Test(arguments: [true, false]) func createSymlinkFollowsTheOrderOfTheServer(isOpenSSH: Bool) async throws {
        let setup = try await MappingSetup(extensions: isOpenSSH ? all : [])
        try await setup.fileSystem.createSymlink(at: path("/link"), target: "../a b")
        try await setup.expectWire(["LSTAT /link", isOpenSSH ? "SYMLINK ../a b /link" : "SYMLINK /link ../a b"])
    }

    @Test func createSymlinkRefusesWhatIsThereAndWhatIsNoTarget() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.putLink(bytes("/link"), to: "/none")
        await expect(.alreadyExists(path("/link"))) {
            try await setup.fileSystem.createSymlink(at: path("/link"), target: "a")
        }
        try await setup.expectWire(["LSTAT /link"])
        for target in ["", "a\0b"] {
            await expect(.nameInvalid(target)) {
                try await setup.fileSystem.createSymlink(at: path("/new"), target: target)
            }
        }
        #expect(setup.wire.count == 1)
    }

    @Test func makeNameAsksNobody() async throws {
        let setup = try await MappingSetup()
        #expect(try setup.fileSystem.makeName("e\u{301}\n").raw == Data([0xC3, 0xA9, 0x0A]))
        for text in ["", ".", "..", "a/b", "a\0b"] {
            await expect(.nameInvalid(text)) { try setup.fileSystem.makeName(text) }
        }
        #expect(setup.wire == [])
    }

    @Test func whatSFTPDoesNotHaveIsUnsupported() async throws {
        let setup = try await MappingSetup(extensions: all)
        let fileSystem = setup.fileSystem
        await expect(.unsupported(operation: "checksum")) {
            try await fileSystem.checksum(.root, algorithm: .sha256)
        }
        await expect(.unsupported(operation: "trash")) { try await fileSystem.trash(.root) }
        await expect(.unsupported(operation: "removeMany")) { try await fileSystem.removeMany([source]) }
        await expect(.unsupported(operation: "resumableWriteOffset")) {
            try await fileSystem.resumableWriteOffset(source, uploadID: "")
        }
        #expect(setup.wire == [])
    }

    // MARK: Errors

    @Test(
        arguments: [
            (.noSuchFile, .notFound(source)),
            (.permissionDenied, .permissionDenied(source)),
            (.failure, .other(domain: "sftp", code: 4, message: #"no\u{1B}"#)),
            (.badMessage, .other(domain: "sftp", code: 5, message: #"no\u{1B}"#)),
            (.noConnection, .connectionLost),
            (.connectionLost, .connectionLost),
            (.unsupported, .unsupported(operation: "LSTAT")),
            (SFTPStatusCode(rawValue: 99), .other(domain: "sftp", code: 99, message: #"no\u{1B}"#)),
        ] as [(SFTPStatusCode, VFSError)])
    func aStatusBecomesItsError(_ code: SFTPStatusCode, _ expected: VFSError) async throws {
        let setup = try await MappingSetup()
        setup.server.override = { request in
            .reply(.status(id: request.id ?? 0, code: code, text: .init(message: bytes("no\u{1B}"), language: nil)))
        }
        await expect(expected) { try await setup.fileSystem.stat(source, followSymlinks: false) }
        #expect(!setup.channel.hasEnded)
    }

    /// OpenSSH says BAD_MESSAGE of what it cannot do. It is the answer to that one request.
    @Test func aBadMessageAnswerToARenameLeavesTheSessionUsable() async throws {
        let setup = try await MappingSetup()
        setup.server.putFolder(bytes("/folder"))
        setup.refuse("RENAME /folder /folder/inner", .badMessage)
        await expect(.other(domain: "sftp", code: 5, message: "")) {
            try await setup.fileSystem.rename(path("/folder"), to: path("/folder/inner"), overwrite: false)
        }
        // The server refused it, not a check of the client.
        try await setup.expectWire(["LSTAT /folder/inner", "RENAME /folder /folder/inner"])
        let folder = try await setup.fileSystem.stat(path("/folder"), followSymlinks: false)
        #expect(folder.kind == .directory)
        #expect(!setup.channel.hasEnded)
    }

    @Test(arguments: [false, true]) func aBrokenSessionAnswersEveryCallWithItsError(isMalformed: Bool) async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.override = { _ in .drop }
        let waiting = Task { try await setup.fileSystem.stat(source, followSymlinks: false) }
        try await waitUntil { setup.wire.count == 1 }
        // A packet of a type that there is not.
        if isMalformed { setup.channel.send(bytes: Data([0, 0, 0, 1, 77])) } else { setup.channel.end() }
        let error = await #expect(throws: VFSError.self) { try await waiting.valueInTime }
        #expect(isMalformed ? isProtocolViolation(error) : error == .connectionLost)
        let first = try #require(error)
        let fileSystem = setup.fileSystem
        await expect(first) { try await setup.batches(.root) }
        await expect(first) { try await fileSystem.stat(source, followSymlinks: true) }
        await expect(first) { try await fileSystem.openRead(source, offset: 0) }
        await expect(first) { try await fileSystem.openWrite(source, options: WriteOptions(mode: .create)) }
        await expect(first) { try await fileSystem.createDirectory(source) }
        await expect(first) { try await fileSystem.remove(source) }
        await expect(first) { try await fileSystem.rename(source, to: target, overwrite: true) }
        await expect(first) { try await fileSystem.setAttributes(source, AttributeChanges(permissions: 0)) }
        await expect(first) { try await fileSystem.copyWithinFileSystem(source, to: target, progress: nil) }
        await expect(first) { try await fileSystem.freeSpace(at: source) }
        await expect(first) { try await fileSystem.createSymlink(at: source, target: "a") }
        #expect(setup.wire.count == 1)
    }

    /// The transfer engine skips a link for this error and no other.
    @Test func aServerThatMakesNoLinksSaysSo() async throws {
        let setup = try await MappingSetup(extensions: all)
        setup.server.override = { request in
            guard wire(request).hasPrefix("SYMLINK"), let id = request.id else { return nil }
            return .reply(.status(id: id, code: .unsupported, text: nil))
        }
        await expect(.unsupported(operation: "createSymlink")) {
            try await setup.fileSystem.createSymlink(at: target, target: "a")
        }
    }

    /// DATA answers nothing but READ.
    @Test(arguments: Operation.allCases)
    func aReplyOfTheWrongTypeEndsTheSession(_ operation: Operation) async throws {
        let setup = try await MappingSetup(extensions: operation == .rename ? [] : all)
        setup.server.putLink(bytes("/source"), to: "/none")
        setup.server.put(bytes("/file"), Data())
        setup.server.override = { request in
            guard wire(request).hasPrefix(operation.request) else { return nil }
            return .reply(.data(id: request.id ?? 0, data: Data([1])))
        }
        await expect(.protocolViolation(detail: "SFTP reply of the wrong type to \(operation.request)")) {
            try await operation.run(setup)
        }
        try await setup.channel.waitForEnd()
    }

    enum Operation: CaseIterable, Sendable {
        case openFolder, readFolder, stat, follow, readLink, create, remove, removeFolder, rename, posixRename, set,
            copy,
            space, link

        var request: String {
            switch self {
            case .openFolder: "OPENDIR"
            case .readFolder: "READDIR"
            case .stat: "LSTAT"
            case .follow: "STAT"
            case .readLink: "READLINK"
            case .create: "MKDIR"
            case .remove: "REMOVE"
            case .removeFolder: "RMDIR"
            case .rename: "RENAME"
            case .posixRename: "posix-rename"
            case .set: "SETSTAT"
            case .copy: "copy-data"
            case .space: "statvfs"
            case .link: "SYMLINK"
            }
        }

        fileprivate func run(_ setup: MappingSetup) async throws {
            let fileSystem = setup.fileSystem
            switch self {
            case .openFolder, .readFolder: _ = try await setup.batches(.root)
            case .stat, .readLink: _ = try await fileSystem.stat(source, followSymlinks: false)
            case .follow: _ = try await fileSystem.stat(source, followSymlinks: true)
            case .create: try await fileSystem.createDirectory(source)
            case .remove: try await fileSystem.remove(source)
            case .removeFolder: try await fileSystem.remove(source, isDirectory: true)
            case .rename, .posixRename: try await fileSystem.rename(source, to: target, overwrite: true)
            case .set: try await fileSystem.setAttributes(path("/file"), AttributeChanges(permissions: 0o600))
            case .copy: try await fileSystem.copyWithinFileSystem(source, to: target, progress: nil)
            case .space: _ = try await fileSystem.freeSpace(at: source)
            case .link: try await fileSystem.createSymlink(at: target, target: "a")
            }
        }
    }
}

// MARK: - Helpers

private let all = Set(SFTPExtension.allCases)
private let source = path("/source")
private let target = path("/target")
private let failure = VFSError.other(domain: "sftp", code: 4, message: "")
private let tooLong = VFSError.protocolViolation(detail: "SFTP listing with too many entries")

private func statistics(_ availableBlocks: UInt64, of size: UInt64) -> SFTPFileSystemStatistics {
    SFTPFileSystemStatistics(
        blockSize: 1, fragmentSize: size, blocks: 0, freeBlocks: 7, availableBlocks: availableBlocks, files: 0,
        freeFiles: 0, availableFiles: 0, fileSystemID: 0, flags: 0, maximumNameLength: 0)
}

/// From the first handle of the server to the second.
private func copyData(at offset: UInt64, length: UInt64) -> SFTPExtendedRequest {
    .copyData(from: [0, 0, 0, 0], offset: offset, length: length, to: [0, 0, 0, 1], targetOffset: offset)
}

private func time(_ seconds: Int64) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
}

private func path(_ text: String) -> VFSPath {
    // Constants of a test, so they are always valid.
    try! VFSPath(components: text.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
}

private func name(_ text: String, _ attributes: SFTPAttributes) -> SFTPName {
    SFTPName(filename: bytes(text), longname: bytes("not to be read"), attributes: attributes)
}

private func names(_ listing: SFTPListing) async throws -> [String] {
    var names: [String] = []
    for try await batch in listing.entries { names += batch.map(\.name.display) }
    return names
}

/// For a session without limits@openssh.com.
private func homeReply(_ request: SFTPRequest) -> SFTPReply? {
    guard case .realpath(let id, _) = request else { return nil }
    return .name(id: id, names: [name("/home", SFTPAttributes())])
}

/// What a request is, with its paths but without its handle.
private func wire(_ request: SFTPRequest) -> String {
    func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }
    switch request {
    case .initialize: return "INIT"
    case .open(_, let path, let flags, _):
        let names: [(SFTPOpenFlags, String)] = [
            (.read, "r"), (.write, "w"), (.append, "a"), (.create, "c"), (.truncate, "t"), (.exclusive, "x"),
        ]
        return "OPEN \(text(path)) " + names.filter { flags.contains($0.0) }.map(\.1).joined()
    case .close: return "CLOSE"
    case .read: return "READ"
    case .write: return "WRITE"
    case .lstat(_, let path): return "LSTAT \(text(path))"
    case .fstat: return "FSTAT"
    case .setstat(_, let path, _): return "SETSTAT \(text(path))"
    case .fsetstat: return "FSETSTAT"
    case .opendir(_, let path): return "OPENDIR \(text(path))"
    case .readdir: return "READDIR"
    case .remove(_, let path): return "REMOVE \(text(path))"
    case .mkdir(_, let path, _): return "MKDIR \(text(path))"
    case .rmdir(_, let path): return "RMDIR \(text(path))"
    case .realpath(_, let path): return "REALPATH \(text(path))"
    case .stat(_, let path): return "STAT \(text(path))"
    case .rename(_, let from, let to): return "RENAME \(text(from)) \(text(to))"
    case .readlink(_, let path): return "READLINK \(text(path))"
    case .symlink(_, let first, let second): return "SYMLINK \(text(first)) \(text(second))"
    case .extended(_, let name, let body):
        switch try? SFTPExtendedRequest(name: name, body: body) {
        case .posixRename(let from, let to): return "posix-rename \(text(from)) \(text(to))"
        case .statvfs(let path): return "statvfs \(text(path))"
        case .fsync: return "fsync"
        case .copyData: return "copy-data"
        case .hardlink, .limits, nil: return "another"
        }
    }
}

private struct ScriptedProvider: SSHChannelProvider {
    let channel: ScriptedChannel
    let names = Recorder<String>()

    func connect(_ spec: ConnectionSpec, prompts: any SSHPromptHandler) async throws {}
    func openSubsystem(_ name: String) async throws -> any SSHChannel {
        names.append(name)
        return channel
    }
    func openExec(_ command: [UInt8]) async throws -> any SSHChannel { throw VFSError.unsupported(operation: "exec") }
    func terminalInvocation() async throws -> [String] { [] }
    func disconnect() async {}
}

/// A file system on a session of the scripted server. A file that is moved aside is called `aside`.
struct MappingSetup: Sendable {
    let server: ScriptedFileServer
    let channel: ScriptedChannel
    let fileSystem: SFTPFileSystem
    let lines = Recorder<Log.Line>()
    /// Those of the start of the session.
    private let first: Int

    init(
        server: ScriptedFileServer = ScriptedFileServer(), extensions: Set<SFTPExtension> = [],
        options: SFTPOptions = SFTPOptions(), gaps: SFTPGapRecord = SFTPGapRecord(), clock: ManualClock = ManualClock(),
        takesBackslashForSlash: Bool = false
    ) async throws {
        self.server = server
        let (session, channel) = try await server.session(extensions: extensions, clock: clock)
        self.channel = channel
        first = channel.requests.count
        fileSystem = SFTPFileSystem(
            id: .connection(UUID()), session: session, takesBackslashForSlash: takesBackslashForSlash,
            options: options, gaps: gaps,
            log: Log(.sftpBackend, sink: { [lines] in lines.append($0) }), copyLength: 4,
            temporaryName: { "aside" })
    }

    var requests: [SFTPRequest] { Array(channel.requests.dropFirst(first)) }
    var wire: [String] { requests.map(SFTPBackendTests.wire) }
    var copies: [SFTPExtendedRequest] {
        requests.compactMap { request in
            guard case .extended(_, let name, let body) = request,
                case .copyData? = try? SFTPExtendedRequest(name: name, body: body)
            else { return nil }
            return try? SFTPExtendedRequest(name: name, body: body)
        }
    }
    var warnings: [String] {
        lines.values.filter { $0.level == .warning }.map { line in
            line.segments.map { segment in
                switch segment {
                case .literal(let text): text
                case .value(let value): value.text
                }
            }.joined()
        }
    }

    func batches(_ directory: VFSPath) async throws -> [[Entry]] {
        var batches: [[Entry]] = []
        for try await batch in fileSystem.list(directory) { batches.append(batch) }
        return batches
    }

    func listing(_ directory: VFSPath, limit: Int = 1_000_000) -> SFTPListing {
        SFTPListing(
            fileSystem.session.pipeline, directory, limit: limit,
            log: Log(.sftpBackend, sink: { [lines] in lines.append($0) }))
    }

    /// Answers the first READDIR with these names and the others with EOF.
    func answerListing(with names: [SFTPName]) {
        let isFirst = Mutex(true)
        server.override = { request in
            guard case .readdir(let id, _) = request else { return nil }
            let answers = isFirst.withLock { isFirst in
                defer { isFirst = false }
                return isFirst
            }
            return .reply(answers ? .name(id: id, names: names) : .status(id: id, code: .endOfFile, text: nil))
        }
    }

    /// Requests whose text starts with these words.
    fileprivate func refuse(_ request: String, _ code: SFTPStatusCode) {
        server.override = { sent in
            guard let id = sent.id, (SFTPBackendTests.wire(sent) + " ").hasPrefix(request + " ") else { return nil }
            return .reply(.status(id: id, code: code, text: nil))
        }
    }

    fileprivate func putSourceAndTarget() {
        server.put(bytes("/source"), Data([1]))
        server.put(bytes("/target"), Data([2]))
    }

    fileprivate func expectBothFiles(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(server.paths == ["/source", "/target"], sourceLocation: sourceLocation)
        #expect(server.content(bytes("/source")) == Data([1]), sourceLocation: sourceLocation)
        #expect(server.content(bytes("/target")) == Data([2]), sourceLocation: sourceLocation)
    }

    /// Waits, because the last CLOSE can come from a task of its own.
    func expectWire(_ expected: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil { wire.count >= expected.count }
        #expect(wire == expected, sourceLocation: sourceLocation)
    }

    /// The one handle of the server.
    func expectClosedOnce(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil { wire.contains("CLOSE") }
        // A second one would have come by now.
        try await Task.sleep(for: .milliseconds(20))
        #expect(wire.count { $0 == "CLOSE" } == 1, sourceLocation: sourceLocation)
        #expect(server.openHandles == 0, sourceLocation: sourceLocation)
        #expect(server.violations == [], sourceLocation: sourceLocation)
    }
}
