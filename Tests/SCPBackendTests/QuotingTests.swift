import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend

typealias Login = LocalShell.Login

/// Every command is evaluated by a real shell whose programs are stubs that print their arguments, and the arguments
/// are compared byte for byte. The payloads need no program: they redirect the builtin `:` into a file `pwned`.
@Suite(.tags(.unit, .ssh, .security))
struct Unit_SCP_Quoting {
    // MARK: Hostile names

    @Test(arguments: Sample.all, LocalShell.locales)
    func everyCommandKeepsHostileNames(_ sample: Sample, locale: String) async throws {
        let shell = try LocalShell()
        let path = try path(in: shell, hostileNames)
        let command = try sample.command(path)
        try await expect(command, prints: sample.arguments(bytes(path)), in: shell, locale: locale)
        #expect(!shell.isPwned)
    }

    @Test(.enabled(if: Login.sh.isInstalled, "sh is not installed"), arguments: LocalShell.locales)
    func shKeepsHostileNames(locale: String) async throws { try await keepsHostileNames(.sh, locale) }

    @Test(.enabled(if: Login.bash.isInstalled, "bash is not installed"), arguments: LocalShell.locales)
    func bashKeepsHostileNames(locale: String) async throws { try await keepsHostileNames(.bash, locale) }

    @Test(.enabled(if: Login.dash.isInstalled, "dash is not installed"), arguments: LocalShell.locales)
    func dashKeepsHostileNames(locale: String) async throws { try await keepsHostileNames(.dash, locale) }

    @Test(.enabled(if: Login.zsh.isInstalled, "zsh is not installed"), arguments: LocalShell.locales)
    func zshKeepsHostileNames(locale: String) async throws { try await keepsHostileNames(.zsh, locale) }

    @Test(.enabled(if: Login.tcsh.isInstalled, "tcsh is not installed"), arguments: LocalShell.locales)
    func tcshKeepsHostileNames(locale: String) async throws { try await keepsHostileNames(.tcsh, locale) }

    @Test(.enabled(if: Login.fish.isInstalled, "fish is not installed"), arguments: LocalShell.locales)
    func fishKeepsHostileNames(locale: String) async throws { try await keepsHostileNames(.fish, locale) }

    @Test func shKeepsRandomNames() async throws { try await keepsRandomNames(.sh) }

    @Test(.enabled(if: Login.tcsh.isInstalled, "tcsh is not installed"))
    func tcshKeepsRandomNames() async throws { try await keepsRandomNames(.tcsh) }

    /// Shows that `isPwned` can be true: here the name is quoted for the inner layer only.
    @Test(arguments: [Login.sh, .tcsh].filter(\.isInstalled))
    func aWrongCommandIsFoundOut(login: Login) async throws {
        let shell = try LocalShell()
        _ = try await shell.run(Data("sh -c 'mkdir -- 'x; : >pwned; ''".utf8), as: login)
        #expect(shell.isPwned)
    }

    /// The longer scripts have `!`, `\` and quotation marks of their own. dash stands for the `sh` of small servers.
    @Test(arguments: Login.allCases.filter(\.isInstalled), [Login.sh, .dash].filter(\.isInstalled))
    func everyShellReadsTheLongerScripts(login: Login, inner: Login) async throws {
        let shell = try entries(inner: inner)
        for (name, program) in [("folder!", "rmdir --"), ("link to 'folder'", "rm -f --"), ("file $x", "rm -f --")] {
            let path = try path(in: shell, name)
            try await expect(.remove(path), prints: words(program) + [bytes(path)], in: shell, as: login)
        }
        for sample in Sample.all {
            let path = try path(in: shell, hostileNames)
            try await expect(sample.command(path), prints: sample.arguments(bytes(path)), in: shell, as: login)
        }
        #expect(!shell.isPwned)
        try await recoversNames(login: login, inner: inner, locale: "C")
    }

    // MARK: Refused names

    @Test(arguments: Array(UInt8(0x01)...0x1F) + [0x7F])
    func aControlCharacterIsRefused(byte: UInt8) throws {
        let bad = FileName(raw: Data([0x61, byte]))
        let path = try VFSPath(components: [name("folder"), bad, name("file")])
        for sample in Sample.all {
            #expect(throws: VFSError.nameInvalid(bad.display)) { try sample.command(path) }
        }
        #expect(throws: VFSError.nameInvalid(bad.display)) { try ShellCommand.recoverNames(in: path) }
        #expect(throws: VFSError.nameInvalid(bad.display)) {
            try ShellCommand.rename(path, to: .root, overwrite: true)
        }
        #expect(throws: VFSError.nameInvalid(bad.display)) {
            try ShellCommand.createSymlink(at: .root, target: bad.display)
        }
    }

    /// A `VFSPath` cannot hold a NUL, but a link target is any text.
    @Test(arguments: ["", "a\0b"])
    func aTargetThatNoLinkCanHaveIsRefused(target: String) {
        #expect(throws: VFSError.nameInvalid(target)) { try ShellCommand.createSymlink(at: .root, target: target) }
    }

    // MARK: Length

    @Test func aCommandCanHave9000Bytes() throws {
        let empty = try length("a") - 1
        let longest = String(repeating: "a", count: 9_000 - empty)
        #expect(try length(longest) == 9_000)
        #expect(throws: VFSError.nameInvalid(longest + "a")) { try length(longest + "a") }
    }

    @Test(arguments: [("a", 1), ("'", 16), (#"\"#, 4), ("!", 4), ("é", 2), ("$", 1)])
    func aCharacterCosts(_ character: String, bytes: Int) throws {
        #expect(try length("a" + character) == length("a") + bytes)
    }

    // MARK: Form

    @Test func theFinishedCommand() throws {
        let command = try ShellCommand.createDirectory(path("it's"))
        let start = String(decoding: command.startMarker, as: UTF8.self)
        let end = try String(decoding: #require(command.endMarker), as: UTF8.self)
        let expected =
            "sh -c 'LC_ALL=C; export LC_ALL; TZ=UTC0; export TZ; echo \(start); echo \(start) >&2; "
            + #"( mkdir -- '\''/it'\'''\\''\'''\''s'\'' ); rc=$?; echo \#(end); exit $rc'"#
        #expect(String(decoding: command.bytes, as: UTF8.self) == expected)
    }

    @Test func theMarkersAreRandom() throws {
        let commands = try (0..<20).map { _ in try ShellCommand.freeSpace(at: .root) }
        let markers = commands.flatMap { [$0.startMarker, $0.endMarker ?? Data()] }
        #expect(Set(markers).count == 40)
        for marker in markers {
            #expect(marker.count == 32 && marker.allSatisfy { "0123456789abcdef".utf8.contains($0) })
        }
        #expect(try ShellCommand.download(.root).endMarker == nil)
        #expect(try ShellCommand.upload(to: .root, overwrite: true, settingPermissions: true).endMarker == nil)
    }

    @Test func theRootHasOneSlash() async throws {
        let shell = try LocalShell()
        try await expect(.list(.root, as: .plain), prints: words("ls -lan -- /"), in: shell)
        try await expect(.stat(.root, as: .plain, followSymlinks: false), prints: words("ls -lan -d -- /"), in: shell)
    }

    @Test(
        arguments: [
            (0, "197001010000.00"), (1_700_000_000, "202311142213.20"), (-1, "196912312359.59"),
            (951_782_400, "200002290000.00"), (4_107_542_400, "210003010000.00"), (-62_135_596_800, "000101010000.00"),
            (253_402_300_799, "999912312359.59"),
        ] as [(Int64, String)])
    func aTimeIsWrittenInUTC(seconds: Int64, text: String) async throws {
        let shell = try LocalShell()
        let path = try path(in: shell, hostileFile)
        try Data().write(to: shell.home.appending(path: hostileFile))
        try await expect(
            .setModified(seconds, of: path), prints: words("touch -c -t \(text) --") + [bytes(path)], in: shell)
        #expect(!shell.isPwned)
    }

    @Test(arguments: [.min, -62_135_596_801, 253_402_300_800, .max] as [Int64])
    func aTimeOutsideTheYears1To9999IsUnsupported(seconds: Int64) {
        #expect {
            try ShellCommand.setModified(seconds, of: .root)
        } throws: { error in
            if case .unsupported = error as? VFSError { true } else { false }
        }
    }

    /// `rm -f` alone would succeed (M7-T10).
    @Test func removingAMissingPathFails() async throws {
        let shell = try LocalShell()
        let path = try path(in: shell, hostileNames)
        let command = try ShellCommand.remove(path)
        let result = try await shell.run(command.bytes)
        #expect(result.stdout == lines(command.startMarker, command.endMarker))
        let text = SCPFailure.text(ofStandardError: result.stderr, after: command.startMarker)
        #expect(SCPFailure.error(text, status: result.status, path: path, command: "rm") == .notFound(path))
        #expect(!shell.isPwned)
    }

    @Test(arguments: LocalShell.locales)
    func removingAFileWithAHostileNameKeepsTheName(locale: String) async throws {
        let shell = try LocalShell()
        let path = try path(in: shell, hostileFile)
        try Data().write(to: shell.home.appending(path: hostileFile))
        try await expect(.remove(path), prints: words("rm -f --") + [bytes(path)], in: shell, locale: locale)
        #expect(!shell.isPwned)
    }

    /// `touch` would make the file.
    @Test func aTimeIsNotSetOnAMissingPath() async throws {
        let shell = try LocalShell()
        let path = try path(in: shell, hostileNames)
        let command = try ShellCommand.setModified(0, of: path)
        let result = try await shell.run(command.bytes)
        #expect(result.stdout == lines(command.startMarker, command.endMarker))
        let text = SCPFailure.text(ofStandardError: result.stderr, after: command.startMarker)
        #expect(SCPFailure.error(text, status: result.status, path: path, command: "touch") == .notFound(path))
        #expect(!shell.isPwned)
    }

    @Test(
        arguments: [(0, "0"), (0o640, "640"), (0o4755, "4755"), (0o100644, "644"), (.max, "7777")] as [(UInt16, String)]
    )
    func aModeIsOctal(mode: UInt16, text: String) async throws {
        try await expect(
            .setPermissions(mode, of: path("f")), prints: words("chmod -- \(text) /f"), in: LocalShell())
    }

    // MARK: Guards and exit status

    @Test(arguments: ["folder!", "link to 'folder'"], [true, false])
    func anUploadStopsAtAFolder(name: String, overwrite: Bool) async throws {
        let shell = try entries()
        let command = try ShellCommand.upload(
            to: path(in: shell, name), overwrite: overwrite, settingPermissions: false)
        let result = try await shell.run(command.bytes)
        #expect(result.status == 21)
        #expect(result.stdout == command.startMarker + Data("\n".utf8))
        #expect(result.stderr == command.startMarker + Data("\nIs a directory\n".utf8))
    }

    @Test(arguments: ["file $x", "dangling;"])
    func anUploadOverwritesOnlyWhenAsked(name: String) async throws {
        let shell = try entries()
        let path = try path(in: shell, name)
        let refused = try ShellCommand.upload(to: path, overwrite: false, settingPermissions: false)
        let result = try await shell.run(refused.bytes)
        #expect(result.status == 17)
        #expect(result.stdout == refused.startMarker + Data("\n".utf8))
        #expect(result.stderr == refused.startMarker + Data("\nFile exists\n".utf8))
        try await expect(
            .upload(to: path, overwrite: true, settingPermissions: false),
            prints: words("scp -t --") + [bytes(path)], in: shell)
    }

    @Test(arguments: [
        ("folder!", true), ("link to 'folder'", true), ("folder!", false), ("link to 'folder'", false),
        ("file $x", false), ("dangling;", false),
    ])
    func aRenameStopsAt(name: String, overwrite: Bool) async throws {
        let shell = try entries()
        try await expectFileExists(
            .rename(path(in: shell, "new"), to: path(in: shell, name), overwrite: overwrite), in: shell)
    }

    @Test(arguments: ["file $x", "dangling;"])
    func aRenameOverwritesWhenAsked(name: String) async throws {
        let shell = try entries()
        let (from, to) = try (path(in: shell, "new"), path(in: shell, name))
        try await expect(
            .rename(from, to: to, overwrite: true), prints: words("mv -f --") + [bytes(from), bytes(to)], in: shell)
    }

    @Test(arguments: ["folder!", "link to 'folder'", "file $x", "dangling;"])
    func aLinkIsNotMadeOver(name: String) async throws {
        let shell = try entries()
        try await expectFileExists(.createSymlink(at: path(in: shell, name), target: "t"), in: shell)
    }

    @Test(arguments: [("folder!", "rmdir --"), ("link to 'folder'", "rm -f --"), ("file $x", "rm -f --")])
    func onlyAFolderIsRemovedAsOne(name: String, program: String) async throws {
        let shell = try entries()
        let path = try path(in: shell, name)
        try await expect(.remove(path), prints: words(program) + [bytes(path)], in: shell)
    }

    @Test func theStatusOfTheProgramComesBack() async throws {
        let shell = try LocalShell()
        try shell.stub("mkdir", "echo No >&2; exit 3")
        let command = try ShellCommand.createDirectory(path("f"))
        let result = try await shell.run(command.bytes)
        #expect(result.status == 3)
        #expect(result.stdout == lines(command.startMarker, command.endMarker))
        #expect(result.stderr == lines(command.startMarker, Data("No".utf8)))
    }

    // MARK: Recovery pass

    @Test(arguments: LocalShell.locales)
    func theRecoveryPassReadsTheRecords(locale: String) async throws {
        try await recoversNames(login: .sh, inner: .sh, locale: locale)
    }

    private func recoversNames(login: Login, inner: Login, locale: String) async throws {
        let (shell, folder) = try busyBoxFolder(inner: inner)
        let command = try ShellCommand.recoverNames(in: folder)
        let result = try await shell.run(command.bytes, as: login, locale: locale)
        #expect(result.status == 0)
        #expect(result.stderr == lines(command.startMarker))
        let output = try #require(betweenMarkers(result.stdout, of: command))
        let file = "-rw-r--r--    1 1000     1000             6 2023-11-14 22:14:04 +0000"
        let link = "lrwxrwxrwx    1 1000     1000             5 2023-11-14 22:13:20 +0000"
        let expected = """
            -n?/\(file) -n?
            café/\(file) caf??
            dangling/\(link) dangling -> no\\ne
            no\\ne
            link/\(link) link -> plain
            plain
            .h?/\(file) .h?
            ..h?/\(file) ..h?

            """
        #expect(String(decoding: output, as: UTF8.self) == expected)

        var parser = ShellListingParser(.busybox, now: Date(timeIntervalSince1970: 1_700_000_000))
        let listed = ["-n?", "caf??", "plain", ".h?", "..h?"].map { "\(file) \($0)\n" }
        let links = ["dangling -> no\\ne", "link -> plain"].map { "\(link) \($0)\n" }
        var entries = try parser.parse(Data((listed + links).joined().utf8))
        var pass = try #require(try parser.finish().recovery)
        try pass.parse(output)
        let recovered = pass.finish(succeeded: result.status == 0)
        #expect(!recovered.isIncomplete)
        entries += recovered.entries
        #expect(entries.count == 7)
        #expect(Set(entries.map(\.name.display)) == ["-n?", "café", "plain", ".h?", "..h?", "dangling", "link"])
        #expect(!shell.isPwned)
    }

    @Test func aFailingListingFailsTheRecoveryPass() async throws {
        let (shell, folder) = try busyBoxFolder()
        // Only one of them fails, and not the last.
        try shell.stub("ls", #"for n; do :; done; case $n in caf*) exit 1;; esac; echo "- $n""#)
        let command = try ShellCommand.recoverNames(in: folder)
        let result = try await shell.run(command.bytes)
        #expect(result.status == 1)
        #expect(betweenMarkers(result.stdout, of: command) != nil)
    }

    @Test func aLinkThatCannotBeReadFailsTheRecoveryPass() async throws {
        let (shell, folder) = try busyBoxFolder()
        try shell.stub("readlink", "exit 1")
        #expect(try await shell.run(ShellCommand.recoverNames(in: folder).bytes).status == 1)
    }

    /// `ls` still saw a link, so the parser waits for a target.
    @Test func aLinkThatVanishesHasAnEmptyTarget() async throws {
        let shell = try LocalShell()
        try Data().write(to: shell.home.appending(path: "a?"))
        try shell.stub("ls", "echo l")
        try shell.stub("readlink", "exit 1")
        let command = try ShellCommand.recoverNames(in: path(in: shell))
        let result = try await shell.run(command.bytes)
        #expect(result.status == 0)
        #expect(betweenMarkers(result.stdout, of: command) == Data("a?/l\n\n".utf8))
    }

    @Test func aMissingFolderFailsTheRecoveryPass() async throws {
        let shell = try LocalShell()
        let command = try ShellCommand.recoverNames(in: path(in: shell, hostileNames))
        let result = try await shell.run(command.bytes)
        #expect(result.status != 0)
        #expect(result.stdout == lines(command.startMarker, command.endMarker))
        #expect(!shell.isPwned)
    }

    @Test func anEmptyFolderHasNoRecords() async throws {
        let shell = try LocalShell()
        try await expect(.recoverNames(in: path(in: shell)), prints: [], in: shell)
    }

    // MARK: Probe

    /// The string must have what a login shell can treat in its own way inside single quotes.
    @Test func theProbeStringHasTheDifficultCharacters() {
        for text in [#" \ "#, #"\\"#, "!", "'"] { #expect(ShellCommand.probeString.contains(text)) }
    }

    @Test(.enabled(if: Login.bash.isInstalled, "bash is not installed"))
    func bashPassesTheProbe() async throws { try await passesTheProbe(.bash) }

    @Test func shPassesTheProbe() async throws { try await passesTheProbe(.sh) }

    @Test(.enabled(if: Login.dash.isInstalled, "dash is not installed"))
    func dashPassesTheProbe() async throws { try await passesTheProbe(.dash) }

    @Test(.enabled(if: Login.zsh.isInstalled, "zsh is not installed"))
    func zshPassesTheProbe() async throws { try await passesTheProbe(.zsh) }

    @Test(.enabled(if: Login.tcsh.isInstalled, "tcsh is not installed"))
    func tcshPassesTheProbe() async throws { try await passesTheProbe(.tcsh) }

    @Test(.enabled(if: Login.fish.isInstalled, "fish is not installed"))
    func fishPassesTheProbe() async throws { try await passesTheProbe(.fish) }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/scp"), "scp is not installed"))
    func theProbeOfThisComputerIsUnderstood() async throws {
        let shell = try LocalShell(usesSystemPrograms: true)
        let command = try ShellCommand.probe()
        let result = try await shell.run(command.bytes)
        #expect(result.status == 0)
        let output = try #require(betweenMarkers(result.stdout, of: command))
        let probe = try ServerProbe(output: output, fixedString: ShellCommand.probeString)
        #if canImport(Darwin)
            #expect(probe.listing == .bsd)
        #endif
        #expect(probe.hasFreeSpace)
        #expect(probe.home.components.suffix(2).map(\.display) == shell.home.pathComponents.suffix(2))
    }
}

// MARK: - Hostile names

/// What a shell can misread. `/` cannot be in a name, so the payload with a path takes two components.
private let hostileNames: [FileName] =
    [
        "$(: >pwned)", "`: >pwned`", "; : >pwned; ", "'; : >pwned; '", "\"; : >pwned; \"", #"\'; : >pwned; \'"#,
        #">"$HOME""#, "pwned", "& : >pwned &", "| : >pwned", "a b", " a  b ", "a'b", "''", #"a"b"#, #"""#, "-rf", "--",
        "a!b", "!!", "!$", "!", #"a\b"#, #"a\\b"#, #"\"#, #"a\"#, #"\!"#, #"\'"#, #"'\''"#, #"\n"#, "*", "?", "[a-z]",
        "{a,b}", "$HOME", "$?", "~", "#a", "=a", "%s", "^a^b", "(a)", "é", "\u{85}",
    ].map(name) + [FileName(raw: Data([0x61, 0xFF, 0xE9, 0x80])), FileName(raw: Data([0xC3]))]

/// One name that a file system takes.
private let hostileFile = #"-$(: >pwned)`: >pwned`; '"\! é"#

private func keepsHostileNames(_ login: Login, _ locale: String) async throws {
    let shell = try LocalShell()
    // Each is once the last of a path, where a quotation mark follows it, and all are together in one path.
    let paths = try hostileNames.map { try path(in: shell, [$0]) } + [path(in: shell, hostileNames)]
    for index in stride(from: 0, to: paths.count, by: 2) {
        let (from, to) = (paths[index], paths[(index + 1) % paths.count])
        try await expect(
            .rename(from, to: to, overwrite: true), prints: words("mv -f --") + [bytes(from), bytes(to)], in: shell,
            as: login, locale: locale)
    }
    #expect(!shell.isPwned)
}

/// 200 names in 100 commands.
private func keepsRandomNames(_ login: Login) async throws {
    let shell = try LocalShell()
    var generator = SeededGenerator(seed: 709)
    let allowed = (UInt8(0x20)...0xFF).filter { $0 != 0x7F && $0 != UInt8(ascii: "/") }
    // Half of the bytes are those that the shells treat specially.
    let special = Array(#"'"\!$`;&|<>*?~ "#.utf8)
    func randomPath() throws -> VFSPath {
        let count = Int.random(in: 3...40, using: &generator)
        let raw = (0..<count).map { _ in
            (Bool.random(using: &generator) ? special : allowed).randomElement(using: &generator)!
        }
        return try path(in: shell, [FileName(raw: Data(raw))])
    }
    for _ in 0..<100 {
        let (from, to) = try (randomPath(), randomPath())
        try await expect(
            .rename(from, to: to, overwrite: true), prints: words("mv -f --") + [bytes(from), bytes(to)], in: shell,
            as: login, locale: LocalShell.utf8Locale)
    }
}

private func passesTheProbe(_ login: Login) async throws {
    let shell = try LocalShell()
    let command = try ShellCommand.probe()
    let result = try await shell.run(command.bytes, as: login)
    let output = try #require(betweenMarkers(result.stdout, of: command))
    let start = Data("CFM-PROBE-1\n\(ShellCommand.probeString)\n".utf8)
    #expect(output.prefix(start.count) == start)
}

// MARK: - Commands

/// A command for one path, and what it must run.
struct Sample: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let command: @Sendable (VFSPath) throws -> ShellCommand
    /// For the bytes of the path.
    let arguments: @Sendable (Data) -> [Data]

    /// `call` ends with the path, or with `P` where it stands. Its words are separated by one space.
    private init(_ call: String, _ command: @escaping @Sendable (VFSPath) throws -> ShellCommand) {
        testDescription = call
        self.command = command
        arguments = { path in
            words(call).map { word in
                word.starts(with: "P".utf8) ? path + word.dropFirst() : word
            }
        }
    }

    /// Every command of a path that need not exist. The recovery pass and the time have their own tests.
    static let all: [Sample] = [
        Sample("ls -lan --time-style=+%s --quoting-style=c -- P/") { try .list($0, as: .gnu) },
        Sample("ls -lan -B -D %s -- P/") { try .list($0, as: .bsd) },
        Sample("ls -lan --full-time -- P/") { try .list($0, as: .busybox) },
        Sample("ls -lan -- P/") { try .list($0, as: .plain) },
        Sample("ls -lan --time-style=+%s --quoting-style=c -d -- P") {
            try .stat($0, as: .gnu, followSymlinks: false)
        },
        Sample("ls -lan -B -D %s -d -- P") { try .stat($0, as: .bsd, followSymlinks: false) },
        Sample("ls -lan --full-time -d -- P") { try .stat($0, as: .busybox, followSymlinks: false) },
        Sample("ls -lan -d -- P") { try .stat($0, as: .plain, followSymlinks: false) },
        Sample("ls -lan --full-time -d -L -- P") { try .stat($0, as: .busybox, followSymlinks: true) },
        Sample("scp -f -- P") { try .download($0) },
        Sample("scp -t -- P") { try .upload(to: $0, overwrite: true, settingPermissions: false) },
        Sample("scp -t -p -- P") { try .upload(to: $0, overwrite: false, settingPermissions: true) },
        Sample("mkdir -- P") { try .createDirectory($0) },
        Sample("mv -f -- P P2") { try .rename($0, to: sibling($0), overwrite: false) },
        Sample("mv -f -- P P2") { try .rename($0, to: sibling($0), overwrite: true) },
        Sample("chmod -- 640 P") { try .setPermissions(0o640, of: $0) },
        Sample("df -Pk -- P") { try .freeSpace(at: $0) },
        Sample("ln -s -- -$(:>pwned)'\\! P") { try .createSymlink(at: $0, target: #"-$(:>pwned)'\!"#) },
    ]

    /// The path with a `2` at the end.
    private static func sibling(_ path: VFSPath) throws -> VFSPath {
        let last = path.components.last?.raw ?? Data()
        return try VFSPath(components: path.components.dropLast() + [FileName(raw: last + Data("2".utf8))])
    }
}

/// Runs `command` and compares the words that the stub of the program prints.
private func expect(
    _ command: ShellCommand, prints arguments: [Data], in shell: LocalShell, as login: Login = .sh,
    locale: String = "C", sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let result = try await shell.run(command.bytes, as: login, locale: locale)
    #expect(result.status == 0, sourceLocation: sourceLocation)
    #expect(result.stderr == lines(command.startMarker), sourceLocation: sourceLocation)
    let output = betweenMarkers(result.stdout, of: command)
    // An array, because its difference shows which word is wrong.
    let printed = output?.split(separator: 0, omittingEmptySubsequences: false).map { Array($0) }
    #expect(printed == arguments.map { Array($0) } + [[]], sourceLocation: sourceLocation)
}

private func expectFileExists(
    _ command: ShellCommand, in shell: LocalShell, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let result = try await shell.run(command.bytes)
    #expect(result.status == 17, sourceLocation: sourceLocation)
    #expect(result.stdout == lines(command.startMarker, command.endMarker), sourceLocation: sourceLocation)
    #expect(
        result.stderr == lines(command.startMarker, Data("File exists".utf8)), sourceLocation: sourceLocation)
}

/// nil if a marker that the command announces is missing or is not where it must be.
private func betweenMarkers(_ output: Data, of command: ShellCommand) -> Data? {
    let start = lines(command.startMarker)
    let end = command.endMarker.map { lines($0) } ?? Data()
    guard output.count >= start.count + end.count, output.starts(with: start), output.suffix(end.count) == end else {
        return nil
    }
    return Data(output.dropFirst(start.count).dropLast(end.count))
}

private func lines(_ texts: Data?...) -> Data {
    Data(texts.compactMap { $0 }.flatMap { $0 + [0x0A] })
}

// MARK: - Paths and entries

private func name(_ text: String) -> FileName { FileName(raw: Data(text.utf8)) }

private func words(_ call: String) -> [Data] { call.split(separator: " ").map { Data($0.utf8) } }

private func path(_ name: String) throws -> VFSPath { try VFSPath.root.appending(name) }

func path(in shell: LocalShell, _ names: [FileName] = []) throws -> VFSPath {
    try VFSPath(components: shell.home.pathComponents.dropFirst().map(name) + names)
}

func path(in shell: LocalShell, _ text: String) throws -> VFSPath { try path(in: shell, [name(text)]) }

private func bytes(_ path: VFSPath) -> Data { Data(path.components.flatMap { [0x2F] + $0.raw }) }

private func length(_ text: String) throws -> Int { try ShellCommand.createDirectory(path(text)).bytes.count }

/// A shell whose home has a file, a folder, a link to it and a dangling link.
private func entries(inner: Login = .sh) throws -> LocalShell {
    let shell = try LocalShell(inner: inner)
    try Data().write(to: shell.home.appending(path: "file $x"))
    try FileManager.default.createDirectory(
        at: shell.home.appending(path: "folder!"), withIntermediateDirectories: false)
    try link("link to 'folder'", to: "folder!", in: shell.home)
    try link("dangling;", to: "nowhere", in: shell.home)
    return shell
}

private func link(_ name: String, to target: String, in folder: URL) throws {
    try FileManager.default.createSymbolicLink(
        atPath: folder.appending(path: name).path, withDestinationPath: target)
}

/// A folder with a hostile name of its own, and an `ls` and a `readlink` that print what BusyBox prints for its entries.
private func busyBoxFolder(inner: Login = .sh) throws -> (shell: LocalShell, folder: VFSPath) {
    let shell = try LocalShell(inner: inner)
    let folder = shell.home.appending(path: hostileFile)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    for name in ["-n?", "café", "plain", ".h?", "..h?"] { try Data().write(to: folder.appending(path: name)) }
    try link("link", to: "plain", in: folder)
    try link("dangling", to: #"no\ne"#, in: folder)
    try shell.stub(
        "ls",
        #"""
        [ "$1 $2 $3" = '-lan --full-time -d' ] && [ "$4" = -- ] && [ $# = 5 ] || exit 2
        file='-rw-r--r--    1 1000     1000             6 2023-11-14 22:14:04 +0000'
        link='lrwxrwxrwx    1 1000     1000             5 2023-11-14 22:13:20 +0000'
        case $5 in
        caf*) printf '%s\n' "$file caf??";;
        link) printf '%s\n' "$link link -> plain";;
        dangling) printf '%s\n' "$link dangling -> no\ne";;
        *) printf '%s\n' "$file $5";;
        esac
        """#)
    try shell.stub(
        "readlink",
        #"""
        [ "$1" = -- ] || exit 2
        case $2 in
        link) printf '%s\n' plain;;
        dangling) printf '%s\n' 'no\ne';;
        esac
        """#)
    return (shell, try path(in: shell, hostileFile))
}
