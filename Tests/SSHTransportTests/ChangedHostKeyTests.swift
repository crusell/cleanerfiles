import Foundation
import TestSupport
import Testing

@testable import SSHTransport

@Suite(.tags(.unit, .ssh)) struct Unit_SSH_ChangedHostKey {
    static let fingerprint = "SHA256:yN9o18sPSRwrzL7zZwAk7fnrOt84Oc6y7TEhXSr9pVw"
    private static let at = String(repeating: "@", count: 59)
    private static let proxyEnd = "Connection closed by UNKNOWN port 65535\r\n"
    private static let forwardingFailed = "stdio forwarding failed\r\n"

    /// The lines that `ssh` writes for a changed key, each with its line end, as recorded from OpenSSH.
    static func lines(
        type: String = "ED25519", fingerprint: String = fingerprint, oldType: String = "RSA",
        file: String = "/tmp/known_hosts", line: String = "1", name: String = "[127.0.0.1]:22991"
    ) -> [String] {
        [
            "\(at)\r\n",
            "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\r\n",
            "\(at)\r\n",
            "IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!\r\n",
            "Someone could be eavesdropping on you right now (man-in-the-middle attack)!\r\n",
            "It is also possible that a host key has just been changed.\r\n",
            "The fingerprint for the \(type) key sent by the remote host is\n",
            "\(fingerprint).\r\n",
            "Please contact your system administrator.\r\n",
            "Add correct host key in /tmp/first to get rid of this message.\r\n",
            "Offending \(oldType) key in \(file):\(line)\r\n",
            "Host key for \(name) has changed and you have requested strict checking.\r\n",
            "Host key verification failed.\r\n",
        ]
    }

    /// The two lines that Ubuntu's `ssh` adds before the last two, as recorded from `OpenSSH_10.2p1`.
    private static func removal(
        file: String = "/tmp/known_hosts", name: String = "[127.0.0.1]:22991"
    ) -> [String] {
        ["  remove with:\r\n", "  ssh-keygen -f '\(file)' -R '\(name)'\r\n"]
    }

    private static func lines(_ lines: [String] = lines(), with added: [String], at index: Int = 11) -> [String] {
        Array(lines[..<index]) + added + lines[index...]
    }

    private static func parse(_ parts: [String]) -> ChangedHostKey? {
        ChangedHostKey(standardError: Data(parts.joined().utf8))
    }

    // MARK: Recorded text

    @Test func recordedTextGivesEveryField() throws {
        let key = try #require(Self.parse(Self.lines()))
        #expect(key.address == HostKeyAddress("[127.0.0.1]:22991"))
        #expect(key.address.name == "[127.0.0.1]:22991")
        #expect(key.address.host == "127.0.0.1")
        #expect(key.address.port == 22991)
        #expect(key.keyType == "ED25519")
        #expect(key.fingerprint == Self.fingerprint)
        #expect(key.oldKeyType == "RSA")
        #expect(key.file == "/tmp/known_hosts")
        #expect(key.line == 1)
    }

    @Test(arguments: [("ED25519", "ED25519"), ("RSA", "ECDSA"), ("ED25519-SK", "ECDSA-SK")])
    func typeOfTheOldKeyIsItsOwn(type: String, oldType: String) throws {
        let key = try #require(Self.parse(Self.lines(type: type, oldType: oldType)))
        #expect(key.keyType == type)
        #expect(key.oldKeyType == oldType)
    }

    /// The written form and the path: `ssh` writes a byte from 0x80 up as `\ooo` and a backslash doubled.
    @Test(arguments: [
        ("/tmp/a b/known_hosts", "/tmp/a b/known_hosts"),
        ("/tmp/a:b/known:hosts:", "/tmp/a:b/known:hosts:"),
        (#"/tmp/a b:\303\274/known_hosts"#, "/tmp/a b:\u{FC}/known_hosts"),
        (#"/tmp/a b:\303\274 \\q\\\\z/known hosts"#, #"/tmp/a b:ü \q\\z/known hosts"#),
        (#"/tmp/\\303/known_hosts"#, #"/tmp/\303/known_hosts"#),
    ])
    func pathIsReadBack(written: String, path: String) throws {
        let key = try #require(Self.parse(Self.lines(file: written, line: "42")))
        #expect(key.file == path)
        #expect(key.line == 42)
    }

    @Test(arguments: [
        #"/tmp/a\"#, #"/tmp/a\b"#, #"/tmp/a\30"#, #"/tmp/a\389"#, #"/tmp/a\777"#, #"/tmp/a\012"#, #"/tmp/a\303"#,
        "known_hosts", "",
    ])
    func unreadablePathIsRefused(written: String) {
        #expect(Self.parse(Self.lines(file: written)) == nil)
    }

    @Test(arguments: [
        ("host.example", "host.example", 22), ("[host.example]:2222", "host.example", 2222),
        ("myalias", "myalias", 22), ("::1", "::1", 22), ("2001:db8::7", "2001:db8::7", 22),
        ("[2001:db8::7]:2222", "2001:db8::7", 2222),
    ])
    func nameOfTheHost(name: String, host: String, port: Int) throws {
        let key = try #require(Self.parse(Self.lines(name: name)))
        #expect(key.address.name == name)
        #expect(key.address.host == host)
        #expect(key.address.port == UInt16(port))
    }

    @Test(arguments: [
        [proxyEnd], [forwardingFailed], [forwardingFailed, proxyEnd], ["Connection closed by UNKNOWN port 65535\n"],
    ])
    func linesOfAnEndedProxyMayFollow(behind: [String]) throws {
        let key = try #require(Self.parse(Self.lines() + behind))
        #expect(key == Self.parse(Self.lines()))
    }

    @Test(arguments: [
        ["Welcome\n"], ["Welcome\r\n", "\(at)\r\n"],
        // The start of an imitation, before the whole block of ssh.
        [at + "\r\n", "Offending RSA key in /tmp/x:9\r\n", "Host key for other has changed\r\n"],
    ])
    func textMayStandBeforeTheBlock(banner: [String]) throws {
        let key = try #require(Self.parse(banner + Self.lines()))
        #expect(key == Self.parse(Self.lines()))
    }

    // MARK: The two lines of Ubuntu

    @Test(arguments: [
        ("/tmp/known_hosts", "[127.0.0.1]:22991"), ("/tmp/known_hosts", "myalias"),
        (#"/tmp/a b:\303\274 \\q'z/k h"#, "[127.0.0.1]:22991"),
    ])
    func howToRemoveTheOldKeyMayBeAdded(file: String, name: String) throws {
        let plain = Self.lines(file: file, name: name)
        let key = try #require(Self.parse(Self.lines(plain, with: Self.removal(file: file, name: name))))
        #expect(key == Self.parse(plain))
        #expect(Self.parse(Self.lines(plain, with: Self.removal(file: file, name: name)) + [Self.proxyEnd]) == key)
    }

    @Test(arguments: [
        [removal()[0]], [removal()[1]], removal().reversed(), removal() + removal(),
        removal(file: "/tmp/other"), removal(file: "/tmp/known_hosts:1"), removal(name: "[127.0.0.1]:22992"),
        removal(name: "127.0.0.1"), removal().map { $0.replacing("\r\n", with: "\n") },
        [removal()[0], "  ssh-keygen -f '/tmp/known_hosts' -R '[127.0.0.1]:22991' \r\n"],
        [removal()[0], "  ssh-keygen -R '[127.0.0.1]:22991' -f '/tmp/known_hosts'\r\n"],
    ])
    func anyOtherAdditionIsRefused(added: [String]) {
        #expect(Self.parse(Self.lines(with: added)) == nil)
    }

    /// Before the whole block it is text like any other.
    @Test(arguments: Array(1...10) + [12, 13])
    func theAdditionHasOnePlace(index: Int) {
        #expect(Self.parse(Self.lines(with: Self.removal(), at: index)) == nil)
    }

    // MARK: Names in the first-contact question

    @Test(arguments: [
        ("host.example (192.0.2.1)", "host.example", "host.example", 22),
        ("[127.0.0.1]:22994 (<no hostip for proxy command>)", "[127.0.0.1]:22994", "127.0.0.1", 22994),
        ("foo.example (<no hostip for proxy command>)", "foo.example", "foo.example", 22),
        ("[foo.example]:2222 (<no hostip for proxy command>)", "[foo.example]:2222", "foo.example", 2222),
        ("myalias ([127.0.0.1]:22993)", "myalias", "myalias", 22),
        ("host.example", "host.example", "host.example", 22),
        ("fe80::1%en0 (fe80::1%en0)", "fe80::1%en0", "fe80::1%en0", 22),
    ])
    func recordedFormsOfTheName(text: String, name: String, host: String, port: Int) throws {
        let address = try #require(HostKeyAddress(text))
        #expect(address.name == name)
        #expect(address.host == host)
        #expect(address.port == UInt16(port))
    }

    @Test(arguments: [
        "", " ", "a b", " a", "a ", "a (", "a ()", "a (b) c", "a (b) (c)", "a ((b))", " (b)", "a(b)", "a\tb", "a\n",
        "a,b", "*.example", "a?", "!a", #"a\303\274"#, "h\u{E4}st", "a\u{7F}", "[h]", "[h]:", "[h]:0", "[h]:22",
        "[h]:022", "[h]:65536", "[h]:+23", "[h]:x", "[]:23", "[[h]]:23", "[h]x:23", "h]", "a[b", "[h",
    ])
    func doubtfulNamesAreRefused(text: String) {
        #expect(HostKeyAddress(text) == nil)
    }

    // MARK: Refused texts

    @Test(arguments: [
        "", "Host key verification failed.\r\n", "\r\n",
        "No ED25519 host key is known for h and you have requested strict checking.\r\nHost key verification failed.\r\n",
    ])
    func otherFailuresAreNotAChangedKey(text: String) {
        #expect(Self.parse([text]) == nil)
    }

    @Test func revokedKeyIsNotAChangedKey() {
        let revoked = [
            "\(Self.at)\r\n", "@       WARNING: REVOKED HOST KEY DETECTED!               @\r\n", "\(Self.at)\r\n",
            "The ED25519 host key for [127.0.0.1]:22991 is marked as revoked.\r\n",
            "This could mean that a stolen key is being used to\r\n", "impersonate this host.\r\n",
            "Host key verification failed.\r\n",
        ]
        #expect(Self.parse(revoked) == nil)
        #expect(Self.parse(revoked + Self.lines()) == nil)
        #expect(Self.parse(["REVOKED HOST KEY DETECTED\n"] + Self.lines()) == nil)
    }

    @Test(arguments: 0..<13)
    func everyLineMustBeThereOnce(index: Int) {
        var missing = Self.lines()
        missing.remove(at: index)
        #expect(Self.parse(missing) == nil)

        var repeated = Self.lines()
        repeated.insert(repeated[index], at: index)
        // A repeated first line is text before a whole block.
        #expect((Self.parse(repeated) == nil) == (index != 0))
    }

    @Test(arguments: 0..<13)
    func everyLineMustEndAsSSHEndsIt(index: Int) {
        var lines = Self.lines()
        lines[index] =
            index == 6
            ? lines[index].replacing("\n", with: "\r\n")
            // By scalars, because "\r\n" is one character.
            : String(String.UnicodeScalarView(lines[index].unicodeScalars.filter { $0 != "\r" }))
        #expect(Self.parse(lines) == nil)
    }

    @Test(arguments: 1..<13)
    func truncatedBlockIsRefused(count: Int) {
        #expect(Self.parse(Array(Self.lines().dropFirst(count))) == nil)
        #expect(Self.parse(Array(Self.lines().dropLast(count))) == nil)
    }

    @Test func blockWithoutItsLastLineEndIsRefused() {
        let text = Self.lines().joined().utf8.dropLast()
        #expect(ChangedHostKey(standardError: Data(text)) == nil)
    }

    @Test(arguments: [
        ["Permission denied (publickey).\r\n"], ["\r\n"], ["x"], ["Connection closed by 127.0.0.1 port 22\r\n"],
        [proxyEnd, "more\r\n"], ["Connection closed by UNKNOWN port 65535 \r\n"],
    ])
    func otherTextBehindTheBlockIsRefused(behind: [String]) {
        #expect(Self.parse(Self.lines() + behind) == nil)
    }

    @Test func twoBlocksAreRefused() {
        #expect(Self.parse(Self.lines() + Self.lines()) == nil)
        #expect(Self.parse(Self.lines() + [Self.proxyEnd] + Self.lines()) == nil)
        // The header alone, such as in a banner.
        #expect(Self.parse([Self.lines()[1]] + Self.lines()) == nil)
    }

    /// The banner of a jump host is printed as it is, so it can hold any line of the block. All lines but the last one
    /// are not in this range: nothing tells them apart from ssh's own.
    @Test(arguments: 1..<12)
    func bannerThatImitatesPartOfTheBlockDoesNotCompleteIt(count: Int) {
        let banner = Array(Self.lines().prefix(count))
        // What `ssh` itself says when a first-contact question is answered with no.
        #expect(Self.parse(banner + ["Host key verification failed.\r\n"]) == nil)
        #expect(Self.parse(banner + [Self.proxyEnd]) == nil)
    }

    @Test(arguments: [
        "MD5:00:11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff", "SHA256:short",
        "SHA256:yN9o18sPSRwrzL7zZwAk7fnrOt84Oc6y7TEhXSr9pVwA", "SHA256:yN9o18sPSRwrzL7zZwAk7fnrOt84Oc6y7TEhXSr9pV ",
        "sha256:yN9o18sPSRwrzL7zZwAk7fnrOt84Oc6y7TEhXSr9pVw",
    ])
    func fingerprintOfTheWrongFormIsRefused(fingerprint: String) {
        #expect(Self.parse(Self.lines(fingerprint: fingerprint)) == nil)
    }

    @Test(arguments: ["0", "-1", "+1", "x", "", "1 ", "99999999999999999999"])
    func lineOfTheWrongFormIsRefused(line: String) {
        #expect(Self.parse(Self.lines(line: line)) == nil)
    }

    @Test(arguments: ["", "RSA key", "R$A", "-RSA"])
    func keyTypeOfTheWrongFormIsRefused(type: String) {
        #expect(Self.parse(Self.lines(type: type)) == nil)
        #expect(Self.parse(Self.lines(oldType: type)) == nil)
    }

    @Test(arguments: ["", "a b", "h (1.2.3.4)", "a,b"])
    func nameThatIsNoHostIsRefused(name: String) {
        #expect(Self.parse(Self.lines(name: name)) == nil)
    }

    // MARK: The system ssh

    #if os(macOS)
        /// Checks the recorded text and the written form of a path against the `ssh` of this Mac. The server is
        /// `sshd -i` as the proxy command, so nothing listens and nothing goes over a network.
        @Test func systemSSHWritesWhatTheParserReads() throws {
            let manager = FileManager.default
            let root = manager.temporaryDirectory.appending(path: String(UUID().uuidString.prefix(8)))
                .path(percentEncoded: false)
            let folder = "\(root)/a b:\u{FC} \\q\\\\z"
            try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
            defer { try? manager.removeItem(atPath: root) }

            for (name, type) in [("offered", "ed25519"), ("known", "rsa")] {
                _ = try Self.run(
                    ["/usr/bin/ssh-keygen", "-q", "-t", type, "-N", "", "-C", "", "-f", "\(root)/\(name)"], home: root)
            }
            let publicKey = try String(contentsOfFile: "\(root)/known.pub", encoding: .utf8)
            let knownHosts = "\(folder)/known hosts"
            try "[h.example]:2222 \(publicKey)".write(toFile: knownHosts, atomically: true, encoding: .utf8)
            try "HostKey \(root)/offered\nPidFile none\nUsePAM no\n"
                .write(toFile: "\(root)/sshd_config", atomically: true, encoding: .utf8)
            // In the configuration file a backslash is escaped with another one.
            let quoted = knownHosts.replacing("\\", with: "\\\\")
            try """
            UserKnownHostsFile "\(quoted)"
            GlobalKnownHostsFile /dev/null
            StrictHostKeyChecking ask
            BatchMode yes
            IdentityFile none
            IdentityAgent none
            ProxyCommand /usr/sbin/sshd -i -f \(root)/sshd_config

            """.write(toFile: "\(root)/config", atomically: true, encoding: .utf8)

            let standardError = try Self.run(
                ["/usr/bin/ssh", "-F", "\(root)/config", "-p", "2222", "--", "h.example", "true"], home: root)
            let key = try #require(
                ChangedHostKey(standardError: standardError), "\(String(decoding: standardError, as: UTF8.self))")
            #expect(key.address == HostKeyAddress("[h.example]:2222"))
            #expect(key.keyType == "ED25519")
            #expect(key.oldKeyType == "RSA")
            #expect(key.file == knownHosts)
            #expect(key.line == 1)
        }

        /// Runs a program with nothing of the user's environment and returns its standard error.
        private static func run(_ arguments: [String], home: String) throws -> Data {
            let process = Process()
            let error = Pipe()
            process.executableURL = URL(filePath: arguments[0])
            process.arguments = Array(arguments.dropFirst())
            process.environment = ["HOME": home, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = error
            try process.run()
            let data = error.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }
    #endif
}
