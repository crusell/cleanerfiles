import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let passive = "C: EPSV\nS: 229 Entering (|||{dataport}|)\n"
private let facts = "MLST type*;size*;modify*;"
/// The features of a server without `MLST`, such as vsftpd.
private let old = ["SIZE", "MDTM", "REST STREAM"]
private let file = path("d/a b")

/// Each transcript also proves that the client sends nothing else.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Unit_FTP_Mapping {
    // MARK: - Listing

    @Test(arguments: [[facts], ["MLSD"]])
    func listWithFacts(_ features: [String]) async throws {
        try await play(
            features,
            passive + """
                C: MLSD /d
                S: 150 Go
                D: type=cdir; .
                D: type=file;size=5;modify=20200101000000; a b
                D: type=dir; c
                D: close
                S: 226 Done
                """
        ) { files in
            let entries = try await files.entries(path("d"))
            #expect(entries.map(\.name.display) == ["a b", "c"])
            #expect(entries.map(\.size) == [5, nil])
        }
    }

    /// `LIST -a` is not tried again after a refusal.
    @Test func listWithoutFacts() async throws {
        try await play(
            old,
            passive + "C: CWD /d\nS: 250 OK\nC: LIST -a\nS: 502 No\n" + listing("d", "LIST", [line("a b", 5)])
                // Twice, because the refusal has left a data connection.
                + listing("d", "LIST", []) + listing("d", "LIST", [])
        ) { files async throws in
            #expect(try await files.entries(path("d")).map(\.name.display) == ["a b"])
            #expect(try await files.entries(path("d")).isEmpty)
        }
    }

    /// Others look for a file of that name and report success. A folder that is empty in both ways proves nothing.
    @Test func anEmptyAnswerToTheOption() async throws {
        let nothing = listing("d", "LIST -a", []) + listing("d", "LIST", [])
        try await play(
            old,
            nothing + listing("d", "LIST -a", []) + listing("d", "LIST", [line("a b", 5)]) + listing("d", "LIST", [])
        ) { files async throws in
            #expect(try await files.entries(path("d")).isEmpty)
            #expect(try await files.entries(path("d")).map(\.name.display) == ["a b"])
            #expect(try await files.entries(path("d")).isEmpty)
        }
    }

    /// The server knows the option, so the names with a dot must not be left out from then on.
    @Test func aListingThatFailsKeepsTheOption() async throws {
        let broken =
            passive + "C: CWD /d\nS: 250 OK\nC: LIST -a\nS: 150 Go\nD: \(line(".x", 5))\nD: close\n"
            + "S[delay=1000]: 551 Failed\n"
        try await play(old, broken + listing("d", "LIST -a", [line(".x", 5)])) { files async throws in
            await expect(.other(domain: "ftp", code: 551, message: "Failed")) { _ = try await files.entries(path("d")) }
            #expect(try await files.entries(path("d")).count == 1)
        }
    }

    /// The error can have overtaken the lines, so it does not prove that the server does not know the option.
    @Test func aListingThatFailsWithoutLinesKeepsTheOption() async throws {
        let broken = passive + "C: CWD /d\nS: 250 OK\nC: LIST -a\nS: 150 Go\nD: close\nS: 551 Failed\n"
        try await play(
            old, broken + listing("d", "LIST", [line("a", 5)]) + listing("d", "LIST -a", [line(".x", 5)])
        ) { files async throws in
            #expect(try await files.entries(path("d")).map(\.name.display) == ["a"])
            #expect(try await files.entries(path("d")).map(\.name.display) == [".x"])
        }
    }

    /// It is about the data connection and not about the option.
    @Test func aRefusedTLSSessionIsNoReasonForPlainLIST() async throws {
        let refused = passive + "C: CWD /d\nS: 250 OK\nC: LIST -a\nS: 150 Go\nD: close\nS: 522 Session reuse required\n"
        try await play(old, refused + listing("d", "LIST -a", [line(".x", 5)])) { files async throws in
            await expect(.other(domain: "ftp", code: 522, message: "Session reuse required")) {
                _ = try await files.entries(path("d"))
            }
            #expect(try await files.entries(path("d")).map(\.name.display) == [".x"])
        }
    }

    /// Some servers take `-a` for the name of a file, and say so before or after the first reply, or not at all. The
    /// names that `LIST` then leaves out count as unknown and not as absent, also while `-a` stays.
    @Test(arguments: [
        "S: 502 No\n", "S: 150 Go\nD: close\nS: 550 No such file\n", "S: 150 Go\nD: close\nS: 226 Done\n",
    ])
    func aHiddenFileAfterAnAnswerWithoutLines(_ answer: String) async throws {
        try await play(
            old,
            passive + "C: CWD /d\nS: 250 OK\nC: LIST -a\n" + answer + listing("d", "LIST", [])
                // The refusal has left a data connection.
                + (answer.hasPrefix("S: 502") ? listing("d", "LIST", []) : "")
                + "C: CWD /d/.x\nS: 550 No\nC: SIZE /d/.x\nS: 213 5\nC: MDTM /d/.x\nS: 550 No\n"
        ) { files async throws in
            #expect(try await files.stat(path("d/.x"), followSymlinks: true).size == 5)
        }
    }

    /// The entries would come twice. The delay lets the client take the first batch before the refusal.
    @Test func aListingThatBreaksOffIsNotRepeated() async throws {
        let lines = (0..<1500).map { "D: " + line("n\($0)", 1) + "\n" }.joined()
        try await play(
            old,
            passive + "C: CWD /d\nS: 250 OK\nC: LIST -a\nS: 150 Go\n" + lines + "D: close\nS[delay=2000]: 551 Failed"
        ) { files in
            await expect(.other(domain: "ftp", code: 551, message: "Failed")) { _ = try await files.entries(path("d")) }
        }
    }

    @Test(arguments: [(FTPOptions.ListCommand.listAll, "LIST -a"), (.list, "LIST")])
    func theListCommandOfTheUser(_ option: FTPOptions.ListCommand, _ command: String) async throws {
        var options = FTPOptions()
        options.listCommand = option
        try await play(old, listing("d", command, [line(".x", 5)]), options: options) { files async throws in
            #expect(try await files.entries(path("d")).map(\.isHidden) == [true])
        }
    }

    @Test func aLongListingComesInBatches() async throws {
        let lines = (0..<2500).map { "type=file;size=1; n\($0)" }
        try await play([facts], facts(of: "d", lines)) { files in
            var counts: [Int] = []
            var names: Set<String> = []
            for try await batch in files.list(path("d")) {
                counts.append(batch.count)
                names.formUnion(batch.map(\.name.display))
            }
            #expect(counts == [1000, 1000, 500])
            #expect(names.count == 2500)
        }
    }

    @Test func theTimeZoneOfTheServer() async throws {
        var options = FTPOptions()
        options.serverTimeZone = "GMT+0100"
        try await play(old, listing("d", "LIST -a", ["-rw-r--r-- 1 u g 5 Jan  1  2020 a"]), options: options) {
            files async throws in
            #expect(try await files.entries(path("d")).first?.modified?.seconds == 1_577_836_800 - 3600)
        }
    }

    // MARK: - stat

    @Test func statWithFacts() async throws {
        try await play(
            [facts],
            """
            C: MLST /d/a b
            S: 250-Listing
            S:  type=file;size=5;modify=20200101000000; /d/a b
            S: 250 End
            C: MLST /d
            S: 250-Listing
            S:  type=cdir; /d
            S: 250 End
            C: MLST /no
            S: 550 '/no' cannot be listed
            C: MLST /secret
            S: 550 Permission denied
            C: MLST /odd
            S: 250 Nothing
            C: CWD /
            S: 250 OK
            """
        ) { files in
            let entry = try await files.stat(file, followSymlinks: true)
            #expect(entry.name.display == "a b")
            #expect(entry.kind == .file)
            #expect(entry.size == 5)
            #expect(entry.modified?.seconds == 1_577_836_800)
            #expect(try await files.stat(path("d"), followSymlinks: true).kind == .directory)
            await expect(.notFound(path("no"))) { _ = try await files.stat(path("no"), followSymlinks: true) }
            await expect(.permissionDenied(path("secret"))) {
                _ = try await files.stat(path("secret"), followSymlinks: true)
            }
            await expect(.protocolViolation(detail: "no facts in the reply to MLST")) {
                _ = try await files.stat(path("odd"), followSymlinks: true)
            }
            #expect(try await files.stat(.root, followSymlinks: true).kind == .directory)
        }
    }

    @Test func statWithoutFacts() async throws {
        let folder = listing("d", "LIST -a", [line("a b", 1), "drwxr-xr-x 2 u g 9 Jan  1  2020 c"])
        try await play(
            old, folder + "C: SIZE /d/a b\nS: 213 5\nC: MDTM /d/a b\nS: 213 20200102030405\n" + folder + folder
        ) { files in
            let entry = try await files.stat(file, followSymlinks: true)
            #expect(entry.size == 5)
            #expect(entry.modified?.seconds == 1_577_934_245)
            #expect(entry.modified?.precision == .second)
            #expect(entry.permissions != nil)
            #expect(try await files.stat(path("d/c"), followSymlinks: true).kind == .directory)
            await expect(.notFound(path("d/no"))) { _ = try await files.stat(path("d/no"), followSymlinks: true) }
        }
    }

    @Test func statOfALink() async throws {
        let folder = listing("d", "LIST -a", ["lrwxrwxrwx 1 u g 1 Jan  1  2020 a b -> x"])
        try await play(
            ["SIZE"],
            folder + folder + "C: CWD /d/a b\nS: 250 OK\n" + folder
                + "C: CWD /d/a b\nS: 550 No\nC: SIZE /d/a b\nS: 213 7\n" + folder
                + "C: CWD /d/a b\nS: 550 No\nC: SIZE /d/a b\nS: 550 No"
        ) { files in
            #expect(try await files.stat(file, followSymlinks: false).symlinkTarget == "x")
            #expect(try await files.stat(file, followSymlinks: true).kind == .directory)
            let target = try await files.stat(file, followSymlinks: true)
            #expect(target.kind == .file)
            #expect(target.size == 7)
            await expect(.notFound(file)) { _ = try await files.stat(file, followSymlinks: true) }
        }
    }

    /// The size is not known then, but the file is there.
    @Test func statOfALinkWithoutSIZE() async throws {
        let folder = listing("d", "LIST -a", ["lrwxrwxrwx 1 u g 1 Jan  1  2020 a b -> x"])
        try await play([], folder + "C: CWD /d/a b\nS: 550 No") { files in
            let target = try await files.stat(file, followSymlinks: true)
            #expect(target.kind == .file)
            #expect(target.size == nil)
        }
    }

    /// `LIST` leaves out the names with a dot, such as the temporary names of the transfer engine.
    @Test func statOfAHiddenName() async throws {
        var options = FTPOptions()
        options.listCommand = .list
        let folder = listing("d", "LIST", [])
        try await play(
            old,
            folder + "C: CWD /d/.x\nS: 550 No\nC: SIZE /d/.x\nS: 213 7\nC: MDTM /d/.x\nS: 550 No\n" + folder
                + "C: CWD /d/.x\nS: 250 OK\n" + folder + "C: CWD /d/.x\nS: 550 No\nC: SIZE /d/.x\nS: 550 No",
            options: options
        ) { files in
            let hidden = path("d/.x")
            #expect(try await files.stat(hidden, followSymlinks: true).size == 7)
            let folder = try await files.stat(hidden, followSymlinks: true)
            #expect(folder.kind == .directory)
            await expect(.notFound(hidden)) { _ = try await files.stat(hidden, followSymlinks: true) }
        }
    }

    /// `MLSD` alone in the features does not promise `MLST`.
    @Test func statWithMLSDAlone() async throws {
        try await play(["MLSD"], facts(of: "d", ["type=file;size=5; a b"])) { files in
            let entry = try await files.stat(file, followSymlinks: true)
            #expect(entry.size == 5)
        }
    }

    // MARK: - Reading

    /// A listing would need a data connection, and the one that the refusal left over can get in its way. `CWD` goes first,
    /// because some servers tell the size of a folder.
    @Test func aRefusedDownloadIsExplainedWithoutAListing() async throws {
        let refused = noSize + passive + "C: RETR /d/a b\nS: 550 Failed\nC: CWD /d/a b\n"
        try await play(old, refused + "S: 250 OK\n" + refused + "S: 550 No\nC: SIZE /d/a b\nS: 213 5") { files in
            await expect(.isADirectory(file)) { _ = try await files.openRead(file, offset: 0) }
            await expect(.permissionDenied(file)) { _ = try await files.openRead(file, offset: 0) }
        }
    }

    /// An answer that is neither yes nor no is not the reason of the refusal.
    @Test(arguments: ["C: CWD /d/a b\nS: 450 Busy\n", "C: CWD /d/a b\nS: 550 No\nC: SIZE /d/a b\nS: 501 No\n"])
    func anOddAnswerLeadsToTheListing(_ odd: String) async throws {
        let folder = listing("d", "LIST -a", ["drwxr-xr-x 1 u g 1 Jan  1  2020 a b"])
        try await play(old, noSize + passive + "C: RETR /d/a b\nS: 550 Failed\n" + odd + folder) { files in
            await expect(.isADirectory(file)) { _ = try await files.openRead(file, offset: 0) }
        }
    }

    /// The unused data connection of a refused transfer can take the place of the next one (protocols.md section 6.8).
    @Test(arguments: [
        "C: RETR /d/a b\nS: 550 Permission denied\n",
        "C: REST 1\nS: 350 Go on\nC: RETR /d/a b\nS: 550 Permission denied\n",
        "C: REST 1\nS: 550 Permission denied\n",
    ])
    func anEmptyListingAfterARefusalIsAskedForAgain(_ refusal: String) async throws {
        let empty = facts(of: "d", [])
        let one = facts(of: "d", ["type=file;size=1; x"])
        let script = mlst(size: 9) + passive + refusal + one + empty + one + empty + empty + empty + one
        try await play([facts, "REST STREAM"], script) { files async throws in
            let folder = path("d")
            let offset: UInt64 = refusal.contains("REST") ? 1 : 0
            await expect(.permissionDenied(file)) { _ = try await files.openRead(file, offset: offset) }
            for _ in 1...2 { #expect(try await files.entries(folder).map(\.name.display) == ["x"]) }
            // An empty folder proves nothing about the next one: the connection can still come.
            #expect(try await files.entries(folder).isEmpty)
            #expect(try await files.entries(folder).map(\.name.display) == ["x"])
        }
    }

    /// `LIST -a` does not count as unknown to the server because of it.
    @Test func anEmptyListingAfterARefusalDoesNotChangeTheCommand() async throws {
        let lines = ["-rw-r--r-- 1 u g 1 Jan  1  2020 .x"]
        let refused = noSize + passive + "C: RETR /d/a b\nS: 550 Permission denied\n"
        let script =
            refused + listing("d", "LIST -a", []) + listing("d", "LIST -a", lines) + listing("d", "LIST -a", lines)
        try await play(old, script) { files async throws in
            await expect(.permissionDenied(file)) { _ = try await files.openRead(file, offset: 0) }
            for _ in 1...2 { #expect(try await files.entries(path("d")).map(\.name.display) == [".x"]) }
        }
    }

    /// `226` does not prove that no byte was lost.
    @Test(arguments: [0, 3] as [UInt64]) func aDownloadWithoutAByteIsCheckedBySize(offset: UInt64) async throws {
        let get =
            passive + (offset > 0 ? "C: REST \(offset)\nS: 350 Go on\n" : "")
            + "C: RETR /d/a b\nS: 150 Go\nD: close\nS: 226 Done\n"
        try await play(old, size(5) + get + size(Int(offset)) + get + noSize + get + noSize) {
            files async throws in
            await expect(.connectionLost) { _ = try await readAll(files.openRead(file, offset: offset)) }
            #expect(try await readAll(files.openRead(file, offset: offset)).isEmpty)
            // It does not tell.
            #expect(try await readAll(files.openRead(file, offset: offset)).isEmpty)
        }
    }

    @Test func aLateRefusalOfADownload() async throws {
        let refused = noSize + passive + "C: RETR /d/a b\nS: 150 Go\nD: close\n"
        try await play(old, refused + "S: 550 Permission denied") { files in
            await expect(.permissionDenied(file)) { _ = try await files.readAll(file) }
        }
    }

    @Test func read() async throws {
        let retrieve = "C: RETR /d/a b\nS: 150 Go\nD: hello\nD: close\nS: 226 Done\n"
        try await play(
            old, size(7) + passive + retrieve + size(10) + passive + "C: REST 3\nS: 350 OK\n" + retrieve
        ) { files async throws in
            #expect(try await files.readAll(file) == Data("hello\r\n".utf8))
            #expect(try await readAll(files.openRead(file, offset: 3)) == Array("hello\r\n".utf8))
        }
    }

    /// The data connection of plain FTP can end in order before the file does, and the server says `226` all the same.
    @Test(arguments: [0, 3]) func aShortDownloadIsALostConnection(offset: Int) async throws {
        let get =
            passive + (offset > 0 ? "C: REST \(offset)\nS: 350 Go on\n" : "")
            + "C: RETR /d/a b\nS: 150 Go\nD: hello\nD: close\nS: 226 Done\n"
        // The second time it has grown since the client asked, as a log does. The third time the server does not tell.
        let script = size(8 + offset) + get + size(6 + offset) + get + noSize + get
        try await play(old, script) { files async throws in
            await expect(.connectionLost) { _ = try await readAll(files.openRead(file, offset: UInt64(offset))) }
            for _ in 1...2 {
                #expect(try await readAll(files.openRead(file, offset: UInt64(offset))).count == 7)
            }
        }
    }

    /// One command, whichever the server has. Without one nothing is listed for it.
    @Test(arguments: [([facts, "SIZE"], mlst(size: 7)), (["MFMT"], "")])
    func theSizeOfADownloadCostsOneCommandAtMost(_ features: [String], _ question: String) async throws {
        let get = passive + "C: RETR /d/a b\nS: 150 Go\nD: hello\nD: close\nS: 226 Done\n"
        try await play(features, question + get) { files async throws in
            #expect(try await files.readAll(file).count == 7)
        }
    }

    @Test func readFromAnOffsetNeedsREST() async throws {
        try await play(["REST"], "") { files in
            await expect(.unsupported(operation: "resume")) { _ = try await files.openRead(file, offset: 3) }
        }
    }

    /// ProFTPD.
    @Test func readFromTheEnd() async throws {
        let refused =
            size(5) + passive + "C: REST 5\nS: 350 OK\nC: RETR /d/a b\nS: 554 REST: invalid argument\nC: SIZE /d/a b\n"
        try await play(old, refused + "S: 213 5\n" + refused + "S: 213 9") { files async throws in
            #expect(try await readAll(files.openRead(file, offset: 5)).isEmpty)
            await expect(.unsupported(operation: "resume")) { _ = try await files.openRead(file, offset: 5) }
        }
    }

    // MARK: - Writing

    @Test func create() async throws {
        try await play(
            old, "C: SIZE /d/a b\nS: 550 No\nC: CWD /d/a b\nS: 550 No\n" + store(allocates: true) + size(5)
        ) { files in
            try await files.writeFile(file, hello, options: WriteOptions(mode: .create, expectedSize: 5))
        }
    }

    @Test func createWhatIsThere() async throws {
        try await play(
            old, "C: SIZE /d/a b\nS: 213 0\nC: SIZE /d/a b\nS: 550 No\nC: CWD /d/a b\nS: 250 OK"
        ) { files in
            await expect(.alreadyExists(file)) { try await files.writeFile(file, hello) }
            await expect(.isADirectory(file)) { try await files.writeFile(file, hello) }
        }
    }

    @Test func truncateWithDateAndPermissions() async throws {
        try await play(
            [facts, "MFMT"],
            store() + mlst(size: 5)
                + "C: MFMT 20200101000000 /d/a b\nS: 213 OK\nC: SITE CHMOD 640 /d/a b\nS: 200 OK",
            system: "UNIX", facts: "UNIX.mode*;"
        ) { files in
            try await files.writeFile(
                file, hello,
                options: WriteOptions(
                    mode: .truncate,
                    modified: Timestamp(seconds: 1_577_836_800, nanoseconds: 0, precision: .second, zoneKnown: true),
                    permissions: 0o640))
        }
    }

    @Test func theFileIsThereWithoutItsPermissions() async throws {
        try await play(old, store() + size(5) + "C: SITE CHMOD 640 /d/a b\nS: 550 Not permitted here") { files in
            await expect(.attributesNotSet) {
                try await files.writeFile(file, hello, options: WriteOptions(mode: .truncate, permissions: 0o640))
            }
        }
    }

    @Test func resume() async throws {
        let transfer = "C: STOR /d/a b\nS: 150 Go\nR: 5\nR: end\nS: 226 Done\n"
        try await play(old, size(3) + passive + "C: REST 3\nS: 350 OK\n" + transfer + size(8)) { files in
            try await files.writeFile(file, hello, options: WriteOptions(mode: .resume(at: 3), expectedSize: 8))
        }
    }

    @Test func resumeWithoutREST() async throws {
        let transfer = "C: APPE /d/a b\nS: 150 Go\nR: 5\nR: end\nS: 226 Done\n"
        try await play(["SIZE"], size(3) + passive + transfer + size(8)) { files in
            try await files.writeFile(file, hello, options: WriteOptions(mode: .resume(at: 3)))
        }
    }

    /// A refused `ALLO` does not stop the command behind it.
    @Test func resumeFromTheStart() async throws {
        let first = passive + "C: ALLO 5\nS: 502 No\nC: REST 0\nS: 350 OK\n"
        let transfer = "C: STOR /d/a b\nS: 150 Go\nR: 5\nR: end\nS: 226 Done\n"
        try await play(old, size(0) + first + transfer + size(5)) { files in
            try await files.writeFile(file, hello, options: WriteOptions(mode: .resume(at: 0), expectedSize: 5))
        }
    }

    @Test func resumeOfAnotherSize() async throws {
        try await play(old, size(4) + "C: SIZE /d/a b\nS: 550 No") { files in
            for _ in 1...2 {
                await expect(.unsupported(operation: "resume")) {
                    _ = try await files.openWrite(file, options: WriteOptions(mode: .resume(at: 3)))
                }
            }
        }
    }

    /// ProFTPD without `AllowStoreRestart`.
    @Test func aRefusedResume() async throws {
        let refused = "C: REST 3\nS: 350 OK\nC: STOR /d/a b\nS: 451 Append/Restart not permitted, try again"
        try await play(old, size(3) + passive + refused) { files in
            await expect(.unsupported(operation: "resume")) {
                _ = try await files.openWrite(file, options: WriteOptions(mode: .resume(at: 3)))
            }
        }
    }

    /// The refusal says nothing about resuming.
    @Test func aResumeWithoutADataConnection() async throws {
        try await play(old, size(3) + "C: EPSV\nS: 500 No\nC: PASV\nS: 502 No") { files in
            await expect(.unsupported(operation: "PASV")) {
                _ = try await files.openWrite(file, options: WriteOptions(mode: .resume(at: 3)))
            }
        }
    }

    // MARK: - The size check

    @Test(arguments: [4, 6])
    func anotherSizeAfterTheUpload(_ count: Int) async throws {
        try await play(old, store() + size(count)) { files in
            await expect(.connectionLost) { try await files.writeFile(file, hello, options: truncate) }
        }
    }

    @Test func anotherSizeAfterAnAppend() async throws {
        let transfer = "C: APPE /d/a b\nS: 150 Go\nR: 5\nR: end\nS: 226 Done\n"
        try await play(["SIZE"], size(3) + passive + transfer + size(5)) { files in
            await expect(.connectionLost) {
                try await files.writeFile(file, hello, options: WriteOptions(mode: .resume(at: 3)))
            }
        }
    }

    /// The listing is all there is.
    @Test func theSizeInTheListing() async throws {
        let folder = { listing("d", "LIST -a", [line("a b", $0)]) }
        try await play([], store() + folder(5) + store() + folder(4)) { files in
            try await files.writeFile(file, hello, options: truncate)
            await expect(.connectionLost) { try await files.writeFile(file, hello, options: truncate) }
        }
    }

    @Test func aServerThatTellsNoSize() async throws {
        let noSize = "C: MLST /d/a b\nS: 250-Listing\nS:  type=file; a b\nS: 250 End\n"
        try await play([facts], store() + noSize + noSize) { files in
            try await files.writeFile(file, hello, options: truncate)
            #expect(try await files.stat(file, followSymlinks: true).size == nil)
        }
        // The refusal can be of the `-a` too.
        let refused = passive + "C: CWD /d\nS: 550 Permission denied\n"
        try await play([], store() + refused + refused) { files in
            try await files.writeFile(file, hello, options: truncate)
        }
    }

    @Test func theSizeOfALinkIsNotThatOfTheFile() async throws {
        let folder = listing("d", "LIST -a", ["lrwxrwxrwx 1 u g 1 Jan  1  2020 a b -> x"])
        try await play([], store() + folder) { files in
            try await files.writeFile(file, hello, options: truncate)
        }
    }

    @Test func theSizeWithoutTheFact() async throws {
        try await play(
            [facts, "SIZE"], store() + "C: MLST /d/a b\nS: 250-Listing\nS:  type=file; a b\nS: 250 End\n" + size(4)
        ) {
            files in
            await expect(.connectionLost) { try await files.writeFile(file, hello, options: truncate) }
        }
    }

    // MARK: - Changing

    /// Without `SIZE` and `LIST -a`, a file such as `.htaccess` would be overwritten.
    @Test func createOverAHiddenFileWithoutSIZE() async throws {
        var options = FTPOptions()
        options.listCommand = .list
        let look = listing("d", "LIST", []) + "C: CWD /d/.x\nS: 550 No\nC: RNFR /d/.x\n"
        try await play([], look + "S: 350 Go on\n" + look + "S: 550 No\n" + look + "S: 502 No", options: options) {
            files in
            let hidden = path("d/.x")
            await expect(.alreadyExists(hidden)) { try await files.writeFile(hidden, hello) }
            for _ in 1...2 {
                await expect(.notFound(hidden)) { _ = try await files.stat(hidden, followSymlinks: true) }
            }
        }
    }

    @Test func createDirectory() async throws {
        let absent = "C: SIZE /d/a b\nS: 550 No\nC: CWD /d/a b\nS: 550 No\n"
        try await play(
            old,
            absent + "C: MKD /d/a b\nS: 257 Made\nC: SIZE /d/a b\nS: 550 No\nC: CWD /d/a b\nS: 250 OK\n" + absent
                + "C: MKD /d/a b\nS: 550 No such file or directory"
        ) { files in
            try await files.createDirectory(file)
            await expect(.alreadyExists(file)) { try await files.createDirectory(file) }
            await expect(.notFound(file)) { try await files.createDirectory(file) }
        }
    }

    @Test func remove() async throws {
        let refused = "C: DELE /d/a b\nS: 550 Failed\nC: RMD /d/a b\nS: 550 Failed\n"
        let isDirectory = "C: MLST /d/a b\nS: 250-Listing\nS:  type=dir; a b\nS: 250 End\n"
        try await play(
            [facts],
            "C: DELE /d/a b\nS: 250 Done\nC: DELE /d/a b\nS: 550 Is a directory\nC: RMD /d/a b\nS: 250 Done\n"
                + refused + isDirectory + facts(of: "d/a b", ["type=file; x"]) + refused + isDirectory
                + facts(of: "d/a b", []) + isDirectory + refused + "C: MLST /d/a b\nS: 550 No\n"
                + "C: DELE /d/a b\nS: 550 Permission denied\nC: RMD /d/a b\nS: 550 Not a directory\n" + mlst(size: 5)
        ) { files in
            try await files.remove(file)
            try await files.remove(file)
            await expect(.directoryNotEmpty(file)) { try await files.remove(file) }
            await expect(.permissionDenied(file)) { try await files.remove(file) }
            await expect(.notFound(file)) { try await files.remove(file) }
            await expect(.permissionDenied(file)) { try await files.remove(file) }
        }
    }

    /// Only a `550` can mean that it is a folder.
    @Test func anotherRefusalOfDELE() async throws {
        try await play(old, "C: DELE /d/a b\nS: 450 Busy") { files in
            await expect(.serverBusy()) { try await files.remove(file) }
        }
    }

    @Test func theRootStays() async throws {
        try await play(old, "") { files in
            await expect(.unsupported(operation: "remove the root folder")) { try await files.remove(.root) }
        }
    }

    private let move = "C: RNFR /d/a b\nS: 350 Go on\nC: RNTO /d/c\n"
    private let target = "C: SIZE /d/c\nS: 213 1\n"
    private let isAbsent = "C: SIZE /d/c\nS: 550 No\nC: CWD /d/c\nS: 550 No\n"

    @Test func rename() async throws {
        try await play(old, isAbsent + move + "S: 250 Done\n" + target + "C: SIZE /d/a b\nS: 213 1") { files in
            try await files.rename(file, to: path("d/c"), overwrite: false)
            await expect(.alreadyExists(path("d/c"))) {
                try await files.rename(file, to: path("d/c"), overwrite: false)
            }
        }
    }

    private let source = "C: SIZE /d/a b\nS: 213 1\n"
    private let aside = "C: RNFR /d/c\nS: 350 Go on\nC: RNTO /d/.aside\n"
    private let back = "C: RNFR /d/.aside\nS: 350 Go on\nC: RNTO /d/c\n"

    /// A server that does not replace a file by itself: the old one goes aside first.
    @Test func renameOverAFile() async throws {
        let refused = target + move + "S: 553 Exists\n" + source + aside + "S: 250 Done\n" + move + "S: 250 Done\n"
        try await play(
            old,
            target + move + "S: 250 Done\n" + refused + "C: DELE /d/.aside\nS: 250 Done\n" + refused
                + "C: DELE /d/.aside\nS: 550 No"
        ) { files in
            for _ in 1...3 { try await files.rename(file, to: path("d/c"), overwrite: true) }
        }
    }

    /// The old file would stay under the other name.
    @Test func aCancelledRenameOverAFile() async throws {
        let done = aside + "S: 250 Done\n" + move + "S: 250 Done\nC: DELE /d/.aside\nS: 250 Done"
        try await play(
            old, target + move + "S: 553 Exists\n" + source + done,
            temporaryName: cancelAndName
        ) { files in
            try await Task { try await files.rename(file, to: path("d/c"), overwrite: true) }.value
        }
    }

    /// Whatever the reason of the refusal is, the old file stays.
    @Test func aRefusedRenameOverAFile() async throws {
        let refused = target + move + "S: 550 Failed\n" + source
        let look = "C: CWD /d/c\nS: 550 No\nC: SIZE /d/c\nS: 213 1\n"
        try await play(
            old,
            refused + aside + "S: 550 Failed\n" + look
                + refused + aside + "S: 250 Done\n" + move + "S: 550 Failed\n" + back + "S: 250 Done\n" + look
                + target + move + "S: 502 No\n" + target + move + "S: 553 Permission denied\n"
                + target + move + "S: 552 Full\n" + target + move
                + "S: 550 No such file\n" + target + move + "S: 550 Failed\nC: SIZE /d/a b\nS: 550 No\n"
                + "C: CWD /d/a b\nS: 550 No"
        ) { files in
            let target = path("d/c")
            for error in [
                VFSError.permissionDenied(target), .permissionDenied(target), .unsupported(operation: "RNTO"),
                .permissionDenied(target), .quotaExceeded, .notFound(target), .notFound(file),
            ] {
                await expect(error) { try await files.rename(file, to: target, overwrite: true) }
            }
        }
    }

    /// Nothing is removed for a source that is not there, or for a folder.
    @Test func renameKeepsTheTarget() async throws {
        let isDirectory = "S: 550 No\nC: CWD /d/a b\nS: 250 OK\n"
        try await play(
            old,
            target + "C: RNFR /d/a b\nS: 550 Not found\n" + target + move + "S: 553 Exists\nC: SIZE /d/a b\n"
                + isDirectory
                + "C: SIZE /d/c\nS: 550 No\nC: CWD /d/c\nS: 250 OK\nC: SIZE /d/a b\nS: 213 1\n"
                + isAbsent + "C: RNFR /d/a b\nS: 550 Not found"
        ) { files in
            let target = path("d/c")
            await expect(.notFound(file)) { try await files.rename(file, to: target, overwrite: true) }
            await expect(.notADirectory(target)) { try await files.rename(file, to: target, overwrite: true) }
            await expect(.isADirectory(target)) { try await files.rename(file, to: target, overwrite: true) }
            await expect(.notFound(file)) { try await files.rename(file, to: target, overwrite: true) }
        }
    }

    /// `A B` can be the same file, and must not be removed to make room for itself. Windows says so, a Mac does not.
    @Test(arguments: [("Windows_NT", ""), ("UNIX", "C: SIZE /d/A B\nS: 213 1\n")])
    func aNewSpellingOfTheSameName(_ system: String, _ look: String) async throws {
        try await play(
            old, look + "C: RNFR /d/a b\nS: 350 Go on\nC: RNTO /d/A B\nS: 550 Exists", system: system
        ) { files in
            await expect(.alreadyExists(path("d/A B"))) {
                try await files.rename(file, to: path("d/A B"), overwrite: true)
            }
        }
    }

    @Test func setAttributes() async throws {
        let time = Timestamp(seconds: 951_827_696, nanoseconds: 0, precision: .second, zoneKnown: true)
        let look = listing("d", "LIST -a", [line("a b", 5)])
        try await play(
            ["MFMT"],
            look + "C: MFMT 20000229123456 /d/a b\nS: 213 OK\nC: SITE CHMOD 4755 /d/a b\nS: 200 OK\n"
                + look + "C: SITE CHMOD 7 /d/a b\nS: 500 Disabled"
        ) { files in
            try await files.setAttributes(file, AttributeChanges(modified: time, permissions: 0o4755))
            await expect(.unsupported(operation: "permissions")) {
                try await files.setAttributes(file, AttributeChanges(permissions: 7))
            }
            // Nothing is sent if one of them cannot be set.
            await expect(.unsupported(operation: "owner")) {
                try await files.setAttributes(file, AttributeChanges(modified: time, owner: "a"))
            }
            let tooLate = Timestamp(seconds: 253_402_300_800, nanoseconds: 0, precision: .second, zoneKnown: true)
            await expect(.unsupported(operation: "modified")) {
                try await files.setAttributes(file, AttributeChanges(modified: tooLate))
            }
        }
        try await play([], "", system: "Windows_NT") { files in
            await expect(.unsupported(operation: "modified")) {
                try await files.setAttributes(file, AttributeChanges(modified: time))
            }
            await expect(.unsupported(operation: "permissions")) {
                try await files.setAttributes(file, AttributeChanges(permissions: 7))
            }
        }
    }

    /// The server would change the target, which is another file. Neither command is sent.
    @Test(arguments: [true, false])
    func setAttributesOfALink(hasMLST: Bool) async throws {
        let time = Timestamp(seconds: 0, nanoseconds: 0, precision: .second, zoneKnown: true)
        let look =
            hasMLST
            ? "C: MLST /d/a b\nS: 250-Listing\nS:  type=OS.unix=slink:x; a b\nS: 250 End\n"
            : listing("d", "LIST -a", ["lrwxrwxrwx 1 u g 1 Jan  1  2020 a b -> x"])
        try await play(
            hasMLST ? [facts, "MFMT"] : ["MFMT"], look + look + look, facts: hasMLST ? "UNIX.mode*;" : ""
        ) { files in
            await expect(.unsupported(operation: "modified")) {
                try await files.setAttributes(file, AttributeChanges(modified: time))
            }
            await expect(.unsupported(operation: "modified")) {
                try await files.setAttributes(file, AttributeChanges(modified: time, permissions: 0o600))
            }
            await expect(.unsupported(operation: "permissions")) {
                try await files.setAttributes(file, AttributeChanges(permissions: 0o600))
            }
        }
    }

    @Test func setAttributesOfNothing() async throws {
        try await play([facts, "MFMT"], "C: MLST /d/a b\nS: 550 No such file") { files in
            let time = Timestamp(seconds: 0, nanoseconds: 0, precision: .second, zoneKnown: true)
            await expect(.notFound(file)) {
                try await files.setAttributes(file, AttributeChanges(modified: time))
            }
        }
    }

    // MARK: - Checksums

    @Test func checksumWithHASH() async throws {
        let sum = String(repeating: "AB", count: 20)
        let hash = "C: OPTS HASH SHA-1\nS: 200 SHA-1\nC: HASH /d/a b\n"
        try await play(
            ["SIZE", "HASH SHA-256*;SHA-1;SHA-512"],
            size(5) + hash + "S: 213 SHA-1 0-5 \(sum) a b\n" + size(5) + hash + "S: 213 MD5 0-5 \(sum) a b"
        ) { files async throws in
            #expect(files.capabilities(at: .root).checksums == [.sha1, .sha256])
            #expect(try await files.checksum(file, algorithm: .sha1) == Data(repeating: 0xAB, count: 20))
            await expect(.protocolViolation(detail: "no checksum in the reply to HASH")) {
                _ = try await files.checksum(file, algorithm: .sha1)
            }
            await expect(.unsupported(operation: "checksum")) {
                _ = try await files.checksum(file, algorithm: .md5)
            }
        }
    }

    @Test(arguments: [
        ("XCRC", ChecksumAlgorithm.crc32, "1F", Data([0, 0, 0, 0x1F])),
        ("XMD5", .md5, String(repeating: "0a", count: 16), Data(repeating: 10, count: 16)),
        ("XSHA1", .sha1, String(repeating: "0a", count: 20), Data(repeating: 10, count: 20)),
        ("XSHA256", .sha256, String(repeating: "0a", count: 32), Data(repeating: 10, count: 32)),
    ])
    func checksumWithout(_ command: String, _ algorithm: ChecksumAlgorithm, _ text: String, _ sum: Data) async throws {
        try await play(["SIZE", command], size(5) + "C: \(command) /d/a b\nS: 250 \(text)") { files async throws in
            #expect(files.capabilities(at: .root).checksums == [algorithm])
            #expect(try await files.checksum(file, algorithm: algorithm) == sum)
        }
    }

    // MARK: - What FTP cannot do

    @Test func unsupportedOperations() async throws {
        try await play(old, "") { files in
            await expectUnsupported { try await files.createSymlink(at: file, target: "x") }
            await expectUnsupported { try await files.copyWithinFileSystem(file, to: path("x"), progress: nil) }
            await expectUnsupported { _ = try await files.freeSpace(at: .root) }
            await expectUnsupported { _ = try await files.trash(file) }
        }
    }

    // MARK: - Capabilities

    @Test func capabilities() async throws {
        try await play([], "") { files in
            let none = files.capabilities(at: .root)
            #expect(!none.resumeRead && none.resumeWrite && !none.setModified && !none.setModifiedOnWrite)
            #expect(none.checksums.isEmpty)
            #expect(none.caseSensitive && none.posixPermissions && none.maxConcurrentOperations == 1)
            #expect(!none.symlinks && !none.atomicRename && !none.freeSpace && !none.trash && !none.bulkRemove)
        }
        try await play(["REST STREAM", "MFMT", "XCRC", facts], "") { files in
            let some = files.capabilities(at: .root)
            #expect(some.resumeRead && some.setModified && some.setModifiedOnWrite)
            #expect(some.checksums == [.crc32])
            #expect(!some.posixPermissions, "the facts have no UNIX.mode")
        }
        try await play([facts], "", facts: "UNIX.mode*;") {
            #expect($0.capabilities(at: .root).posixPermissions)
        }
        try await play([], "", system: "Windows_NT") { files in
            #expect(!files.capabilities(at: .root).caseSensitive)
            #expect(!files.capabilities(at: .root).posixPermissions)
        }
        // It lists no facts, calls itself UNIX and refuses SITE CHMOD.
        try await play(["MLST"], "", greeting: "SFTPGo_2.8.0") {
            #expect(!$0.capabilities(at: .root).posixPermissions)
        }
    }

    // MARK: - Names

    @Test func namesInUTF8() async throws {
        try await play(["UTF8"], "") { files async throws in
            #expect(try files.makeName("e\u{301}\u{1F600}").raw == Data("\u{E9}\u{1F600}".utf8))
            for name in ["", ".", "..", "a/b", "a\rb", "a\nb", "a\0"] {
                #expect(throws: VFSError.nameInvalid(name)) { try files.makeName(name) }
            }
            #expect(try files.makeName("a\\b").display == "a\\b")
        }
    }

    @Test(
        arguments: [
            (FTPOptions.Encoding.utf8, "é", [0xC3, 0xA9], nil), (.windows1252, "€", [0x80], "я"),
            (.latin1, "é", [0xE9], "€"), (.cp437, "é", [0x82], "я"), (.windows1251, "я", [0xFF], "é"),
            (.shiftJIS, "表", [0x95, 0x5C], "é"), (.gbk, "中", [0xD6, 0xD0], "\u{1F600}"),
            (.big5, "中", [0xA4, 0xA4], "\u{1F600}"), (.eucKR, "한", [0xC7, 0xD1], "\u{1F600}"),
        ] as [(FTPOptions.Encoding, String, [UInt8], String?)])
    func namesInAnotherEncoding(
        _ encoding: FTPOptions.Encoding, _ text: String, _ raw: [UInt8], _ missing: String?
    ) async throws {
        var options = FTPOptions()
        options.encoding = encoding
        // The choice of the user goes before the offer of the server.
        try await play(["UTF8"], "", options: options) { files in
            let name = try files.makeName(text)
            #expect(Array(name.raw) == raw)
            #expect(name.display == text)
            if let missing { #expect(throws: VFSError.nameInvalid(missing)) { try files.makeName(missing) } }
        }
    }

    /// Nothing is sent.
    @Test func aBackslashOnWindows() async throws {
        try await play([], "", system: "Windows_NT") { files in
            let error = VFSError.nameInvalid("a\\b")
            #expect(throws: error) { try files.makeName("a\\b") }
            await expect(error) { try await files.remove(path("a\\b")) }
        }
        // Its second byte is that of the backslash.
        var options = FTPOptions()
        options.encoding = .shiftJIS
        try await play([], "", system: "Windows_NT", options: options) { files in
            let name = try files.makeName("表")
            #expect(Array(name.raw) == [0x95, 0x5C])
            #expect(throws: VFSError.nameInvalid("a\\")) { try files.makeName("a\\") }
        }
    }

    /// Nothing is sent.
    @Test func aPathThatCannotBeSent() async throws {
        let line = try VFSPath(components: [FileName(raw: Data("a\r\nDELE b".utf8))])
        let slash = path("a\\b")
        let time = Timestamp(seconds: 0, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await play([facts, "MFMT"], "", greeting: "SFTPGo") { files in
            #expect(throws: VFSError.nameInvalid("a\\b")) { try files.makeName("a\\b") }
            for bad in [line, slash] {
                let error = VFSError.nameInvalid(bad.components[0].display)
                await expect(error) { _ = try await files.stat(bad, followSymlinks: true) }
                await expect(error) { _ = try await files.entries(bad) }
                await expect(error) { _ = try await files.openRead(bad, offset: 0) }
                await expect(error) { _ = try await files.openWrite(bad, options: truncate) }
                await expect(error) { try await files.createDirectory(bad) }
                await expect(error) { try await files.remove(bad) }
                await expect(error) { try await files.rename(bad, to: file, overwrite: true) }
                await expect(error) { try await files.setAttributes(bad, AttributeChanges(modified: time)) }
            }
        }
    }

    // MARK: - Errors

    @Test(arguments: [
        (425, VFSError.connectionLost), (426, .connectionLost), (450, .serverBusy()), (452, .insufficientSpace),
        (500, .unsupported(operation: "RETR")), (501, .unsupported(operation: "RETR")),
        (502, .unsupported(operation: "RETR")), (504, .unsupported(operation: "RETR")),
        (503, .protocolViolation(detail: "the FTP server refused the order of the commands")),
        (530, .connectionLost), (552, .quotaExceeded), (451, .other(domain: "ftp", code: 451, message: "Text")),
    ])
    func theErrorOfAReply(_ code: Int, _ error: VFSError) async throws {
        try await play(old, noSize + passive + "C: RETR /d/a b\nS: \(code) Text") { files in
            await expect(error) { _ = try await files.openRead(file, offset: 0) }
        }
    }

    @Test func aFullDiskAtTheEndOfAnUpload() async throws {
        for (code, error) in [(452, VFSError.insufficientSpace), (552, .quotaExceeded)] {
            try await play(old, passive + "C: STOR /d/a b\nS: 150 Go\nR: 5\nR: end\nS: \(code) Full") { files in
                await expect(error) { try await files.writeFile(file, hello, options: truncate) }
            }
        }
    }

    @Test func aRefusalAtTheEndOfAnUpload() async throws {
        let transfer = passive + "C: STOR /d/a b\nS: 150 Go\nR: 5\nR: end\nS: 550 Failed\n"
        try await play([facts], transfer + mlst(size: 0)) { files in
            await expect(.permissionDenied(file)) { try await files.writeFile(file, hello, options: truncate) }
        }
    }

    @Test(arguments: [
        ("No such file or directory", VFSError.notFound(file)), ("File Not Found", .notFound(file)),
        ("file does not exist", .notFound(file)), ("PERMISSION denied", .permissionDenied(file)),
        ("Access is denied.", .permissionDenied(file)), ("File exists", .alreadyExists(file)),
        ("Directory not empty", .directoryNotEmpty(file)), ("Is a directory", .isADirectory(file)),
        ("not a plain file", .isADirectory(file)), ("Not a regular file", .isADirectory(file)),
        ("Not a directory", .notADirectory(file)),
    ])
    func theErrorOfAText(_ text: String, _ error: VFSError) async throws {
        for code in [550, 553] {
            try await play(old, noSize + passive + "C: RETR /d/a b\nS: \(code) /d/a b: \(text)") { files in
                await expect(error) { _ = try await files.openRead(file, offset: 0) }
            }
        }
    }

    /// The path in the text does not count.
    @Test func aNameThatReadsLikeAReason() async throws {
        let name = path("not found")
        let script = "C: SIZE /not found\nS: 550 No\n" + passive + "C: RETR /not found\n"
        try await play(old, script + "S: 550 /not found: Permission denied") { files in
            await expect(.permissionDenied(name)) { _ = try await files.openRead(name, offset: 0) }
        }
    }

    @Test func a553AboutTheName() async throws {
        try await play(old, passive + "C: STOR /d/a b\nS: 553 File name not allowed") { files in
            await expect(.nameInvalid("a b")) { _ = try await files.openWrite(file, options: truncate) }
        }
    }

    /// The text does not tell, so the client looks.
    @Test func refusalsWithoutAReason() async throws {
        let read = "C: MLST /d/a b\nS: 550 No\n" + passive + "C: RETR /d/a b\nS: 550 Failed\n"
        let write = passive + "C: STOR /d/a b\nS: 553 Failed\n"
        let isDirectory = "S: 250-Listing\nS:  type=dir; x\nS: 250 End\n"
        let look = "C: MLST /d/a b\n"
        try await play(
            [facts],
            read + look + "S: 550 No\n" + read + mlst(size: 1) + read + look + isDirectory
                + write + look + "S: 550 No\nC: CWD /d\nS: 250 OK\n"
                + write + look + "S: 550 No\nC: CWD /d\nS: 550 No\n" + write + look + isDirectory
                + passive + "C: MLSD /d/a b\nS: 550 No such file\n" + mlst(size: 1)
                + passive + "C: MLSD /d/a b\nS: 550 Failed\n" + look + isDirectory
        ) { files in
            for error in [VFSError.notFound(file), .permissionDenied(file), .isADirectory(file)] {
                await expect(error) { _ = try await files.openRead(file, offset: 0) }
            }
            for error in [VFSError.permissionDenied(file), .notFound(file), .isADirectory(file)] {
                await expect(error) { _ = try await files.openWrite(file, options: truncate) }
            }
            await expect(.notADirectory(file)) { _ = try await files.entries(file) }
            await expect(.permissionDenied(file)) { _ = try await files.entries(file) }
        }
    }

    /// Some servers tell the size of a folder, so that proves no file. The folder that it is in tells what it is.
    @Test func aRefusedListingWithoutMLST() async throws {
        let refused = passive + "C: CWD /d/a b\nS: 550 Failed\n"
        let look = refused + refused + "C: CWD /d/a b\nS: 550 Failed\n"
        let locked = listing("d", "LIST -a", ["drwx------ 1 u g 1 Jan  1  2020 a b"])
        try await play(old, look + locked + look + listing("d", "LIST -a", [line("a b", 1)]) + size(1) + noTime) {
            files in
            await expect(.permissionDenied(file)) { _ = try await files.entries(file) }
            await expect(.notADirectory(file)) { _ = try await files.entries(file) }
        }
    }

    /// vsftpd, when all its passive ports are taken: it says one line or two and closes the connection. They come together
    /// here, so the client has read the second one before it knows what the first one means. That is no broken protocol,
    /// which would not be retried.
    @Test(
        arguments: ["C: EPSV\n", "C: EPSV\nS: 500 Unknown command\nC: PASV\n"],
        ["", "S: 500 OOPS: priv_sock_get_int\n"])
    func withoutAPassivePortTheServerIsBusy(_ question: String, _ second: String) async throws {
        try await play(old, noSize + question + "S: 500 OOPS: vsf_sysutil_bind\n" + second + "S: close") { files in
            await expect(.serverBusy()) { _ = try await files.openRead(file, offset: 0) }
            await expect(.connectionLost) { _ = try await files.openRead(file, offset: 0) }
        }
    }

    /// The process of the server has ended, which says nothing about the command.
    @Test func vsftpdThatGivesUpIsALostConnection() async throws {
        try await play(old, noSize + passive + "C: RETR /d/a b\nS: 500 OOPS: child died\nS: close") { files in
            for _ in 1...2 {
                await expect(.connectionLost) { _ = try await files.openRead(file, offset: 0) }
            }
        }
    }

    @Test func a421EndsTheSession() async throws {
        try await play(old, "C: SIZE /d/a b\nS: 421 Bye\nS: close") { files in
            await expect(.connectionLost) { try await files.createDirectory(file) }
        }
    }
}

// MARK: - Helpers

private let hello = Data("hello".utf8)

@Sendable private func cancelAndName() -> String {
    withUnsafeCurrentTask { $0?.cancel() }
    return ".aside"
}

private let truncate = WriteOptions(mode: .truncate)

private func store(allocates: Bool = false) -> String {
    passive + (allocates ? "C: ALLO 5\nS: 502 No\n" : "") + "C: STOR /d/a b\nS: 150 Go\nR: 5\nR: end\nS: 226 Done\n"
}

private let noTime = "C: MDTM /d/a b\nS: 550 No\n"

private let noSize = "C: SIZE /d/a b\nS: 550 No\n"
private func size(_ count: Int) -> String { "C: SIZE /d/a b\nS: 213 \(count)\n" }

private func mlst(size: Int) -> String {
    "C: MLST /d/a b\nS: 250-Listing\nS:  type=file;size=\(size); a b\nS: 250 End\n"
}

private func line(_ name: String, _ size: Int) -> String { "-rw-r--r-- 1 u g \(size) Jan  1  2020 \(name)" }

private func listing(_ folder: String, _ command: String, _ lines: [String]) -> String {
    passive + "C: CWD /\(folder)\nS: 250 OK\nC: \(command)\nS: 150 Go\n" + data(lines)
}

private func facts(of folder: String, _ lines: [String]) -> String {
    passive + "C: MLSD /\(folder)\nS: 150 Go\n" + data(lines)
}

private func data(_ lines: [String]) -> String { lines.map { "D: \($0)\n" }.joined() + "D: close\nS: 226 Done\n" }

/// Logs in to a server with these features and plays `script` to its end. `facts` goes behind the first feature.
private func play(
    _ features: [String], _ script: String, system: String = "UNIX Type: L8", greeting: String = "Ready",
    facts: String = "", options: FTPOptions = FTPOptions(),
    temporaryName: @escaping @Sendable () -> String = { ".aside" }, _ body: (FTPFileSystem) async throws -> Void
) async throws {
    let listed = (features.prefix(1).map { $0 + facts } + features.dropFirst()).map { "S:  \($0)\n" }.joined()
    let agreed = features.isEmpty ? "S: 502 Unknown command\n" : "S: 211-Features\n\(listed)S: 211 End\n"
    let login = """
        S: 220 \(greeting)
        C: USER demo
        S: 331 Password
        C: PASS secret
        S: 230 Logged in
        C: FEAT
        \(agreed)\(features.contains("UTF8") && options.encoding == .utf8 ? "C: OPTS UTF8 ON\nS: 200 OK\n" : "")C: TYPE I
        S: 200 Binary
        C: SYST
        S: 215 \(system)
        C: PWD
        S: 257 "/"

        """
    try await playFiles(
        Transcript(name: "inline", text: login + script), options: options, temporaryName: temporaryName, body)
}

private func expectUnsupported(
    _ location: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
) async {
    let error = await #expect(throws: VFSError.self, sourceLocation: location) { try await body() }
    guard case .unsupported? = error else {
        Issue.record("\(String(describing: error)) is not unsupported", sourceLocation: location)
        return
    }
}
