import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

#if canImport(CryptoKit)
    import CryptoKit
#endif

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

@Suite(.tags(.unit, .ssh, .security), .timeLimit(.minutes(1)))
struct Unit_SSH_KnownHosts {
    // MARK: The files

    @Test func theFileIsCreatedWithMode0600InAFolderWith0700() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        #expect(try await store.list() == [])
        #expect(!FileManager.default.fileExists(atPath: folder.appDirectory), "init or list created something")

        try await store.prepare()
        #expect(try mode(folder.appDirectory) == 0o700)
        #expect(try mode(folder.knownHosts) == 0o600)
        #expect(try content(folder.knownHosts) == "")

        // A second time nothing changes.
        try write("a \(Key().field)\n", to: folder.knownHosts)
        let before = try content(folder.knownHosts)
        try await store.prepare()
        #expect(try content(folder.knownHosts) == before)
    }

    @Test func aFolderThatIsThereKeepsItsMode() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        try FileManager.default.createDirectory(atPath: folder.appDirectory, withIntermediateDirectories: false)
        try #require(chmod(folder.appDirectory, 0o755) == 0)

        try await folder.store.prepare()

        #expect(try mode(folder.appDirectory) == 0o755)
        #expect(try mode(folder.knownHosts) == 0o600)
    }

    @Test func listGivesEachEntryOfTheAppsFileAndNothingElse() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (first, second, users) = (Key(), Key("ssh-rsa"), Key())
        try await store.prepare()
        try write(
            "one.test,10.0.0.1 \(first.field)\n[two.test]:2222\t\(second.field) a comment\n", to: folder.knownHosts)
        try folder.writeUserFile("users.test \(users.field)\n")

        let date = Date(timeIntervalSince1970: 1_800_000_000.125)
        #expect(await store.recordTrust(host: "[two.test]:2222", fingerprint: second.fingerprint, at: date))

        #expect(
            try await store.list() == [
                KnownHost(
                    hostPattern: "one.test,10.0.0.1", keyType: "ssh-ed25519", fingerprint: first.fingerprint,
                    trustedAt: nil),
                KnownHost(
                    hostPattern: "[two.test]:2222", keyType: "ssh-rsa", fingerprint: second.fingerprint,
                    trustedAt: date),
            ])
        // Another store of the same file reads the date from the sidecar.
        #expect(try await KnownHostsStore(path: folder.knownHosts).list().last?.trustedAt == date)
        #expect(try mode(folder.sidecar) == 0o600)
    }

    @Test(arguments: [nil, "", "{", "[1, 2]", "{\"a\": \"b\"}"])
    func aMissingOrDamagedSidecarGivesEntriesWithoutDates(sidecar: String?) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let key = Key()
        try await store.prepare()
        try write("a.test \(key.field)\n", to: folder.knownHosts)
        if let sidecar { try write(sidecar, to: folder.sidecar) }

        #expect(try await store.list().map(\.trustedAt) == [nil])
        #expect(await store.recordTrust(host: "a.test", fingerprint: key.fingerprint))
        #expect(try await store.list().map(\.trustedAt) != [nil])
    }

    @Test func forgetRemovesTheEntryAndItsDateFromTheAppsFileOnly() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (key, other) = (Key(), Key())
        try await store.prepare()
        let kept = "a.test \(other.field)\nb.test \(key.field)\n"
        try write("a.test \(key.field)\n\(kept)a.test \(key.field) again\n", to: folder.knownHosts)
        try folder.writeUserFile("a.test \(key.field)\n")
        let users = try folder.userFileState()
        #expect(await store.recordTrust(host: "a.test", fingerprint: key.fingerprint))
        let entry = try #require(try await store.list().first)

        try await store.forget(entry)

        #expect(try content(folder.knownHosts) == kept)
        #expect(try content(folder.sidecar) == "{}")
        #expect(try folder.userFileState() == users)
        // No such line any more.
        try await store.forget(entry)
        #expect(try content(folder.knownHosts) == kept)
        #expect(try mode(folder.knownHosts) == 0o600)
    }

    @Test func theUsersFileIsNeverWritten() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (old, new) = (Key(), Key())
        try folder.writeUserFile("a.test \(old.field)\nc.test \(new.field)\n")
        let users = try folder.userFileState()
        try await store.prepare()
        try write("a.test \(old.field)\n", to: folder.knownHosts)

        _ = try await store.list()
        let removed = try await store.remove(host: "a.test", line: 1, keyType: "ED25519", offered: new.fingerprint)
        try await store.restore(removed)
        #expect(await store.adopt(host: "c.test", fingerprint: new.fingerprint, from: folder.userFile))
        for entry in try await store.list() { try await store.forget(entry) }
        #expect(
            KnownHostsStore.fingerprint(file: folder.userFile, line: 1, keyType: "ED25519") == old.fingerprint)

        #expect(try folder.userFileState() == users)
    }

    /// An edit replaces the link and never writes through it.
    @Test func aLinkToTheUsersFileIsReplaced() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let key = Key()
        try folder.writeUserFile("a.test \(key.field)\n")
        let users = try folder.userFileState()
        try FileManager.default.createDirectory(atPath: folder.appDirectory, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: folder.knownHosts, withDestinationPath: folder.userFile)
        let store = folder.store

        try await store.forget(try #require(try await store.list().first))

        #expect(try folder.userFileState() == users)
        #expect(try content(folder.knownHosts) == "")
        #expect(try mode(folder.knownHosts) == 0o600)
    }

    @Test func concurrentEditsAreSerialised() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let keys = (0..<100).map { _ in Key() }
        let lines = keys.enumerated().map { "h\($0.offset).test \($0.element.field)" }
        try await store.prepare()
        try write("# head\n" + lines[..<50].map { "\($0)\n" }.joined(), to: folder.knownHosts)
        let source = "\(folder.root)/scratch"
        try write(lines[50...].map { "\($0)\n" }.joined(), to: source)
        let old = try await store.list()

        await withTaskGroup(of: Void.self) { group in
            for entry in old {
                group.addTask {
                    do { try await store.forget(entry) } catch { Issue.record(error) }
                }
            }
            for index in 50..<100 {
                group.addTask {
                    #expect(
                        await store.adopt(
                            host: "h\(index).test", fingerprint: keys[index].fingerprint, from: source))
                }
            }
        }

        let written = try content(folder.knownHosts).split(separator: "\n").map(String.init)
        #expect(written.sorted() == (["# head"] + lines[50...]).sorted())
        let entries = try await store.list()
        #expect(entries.count == 50)
        #expect(entries.allSatisfy { $0.trustedAt != nil })
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.appDirectory).sorted()
                == ["known_hosts", "known_hosts.meta.json"])
    }

    // MARK: Lines

    @Test func linesThatAreNoPlainEntryStayByteForByte() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (key, added) = (Key(), Key())
        let damaged = Data([0xFF, 0x00, 0x20, 0xFE, 0x0A])
        var unknown = Data(
            """
            # a comment a.test \(key.field)

            @cert-authority a.test \(key.field)
            @revoked a.test \(key.field)
            a.test ssh-ed25519 not-base-64
            a.test ssh-rsa \(Data(key.blob).base64EncodedString())
            a.test ssh-ed25519
               \r

            """.utf8)
        unknown.append(damaged)
        // No newline at the end.
        unknown.append(Data("# last".utf8))
        try await store.prepare()
        try unknown.write(to: URL(filePath: folder.knownHosts))
        #expect(try await store.list() == [])

        let source = "\(folder.root)/scratch"
        try write("b.test \(added.field)", to: source)
        #expect(await store.adopt(host: "b.test", fingerprint: added.fingerprint, from: source))
        let adopted = unknown + Data("\nb.test \(added.field)\n".utf8)
        #expect(try Data(contentsOf: URL(filePath: folder.knownHosts)) == adopted)

        try await store.forget(try #require(try await store.list().first))
        #expect(try Data(contentsOf: URL(filePath: folder.knownHosts)) == unknown + Data("\n".utf8))
    }

    @Test func adoptCopiesOnlyTheNamedKey() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (key, other) = (Key(), Key())
        try await store.prepare()
        let source = "\(folder.root)/scratch"
        try write("b.test \(other.field)\n[A.test]:22022 \(key.field)\n", to: source)

        #expect(!(await store.adopt(host: "[a.test]:22022", fingerprint: other.fingerprint, from: source)))
        #expect(!(await store.adopt(host: "a.test", fingerprint: key.fingerprint, from: source)))
        #expect(
            !(await store.adopt(host: "b.test", fingerprint: other.fingerprint, from: "\(folder.root)/no such file")))
        #expect(try content(folder.knownHosts) == "")

        for _ in 0..<2 {
            #expect(await store.adopt(host: "[a.test]:22022", fingerprint: key.fingerprint, from: source))
        }
        #expect(try content(folder.knownHosts) == "[A.test]:22022 \(key.field)\n")
        #expect(try await store.list().first?.trustedAt != nil)
    }

    @Test func trustIsRecordedForTheKeyOfTheFileOnly() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let key = Key()
        try await store.prepare()
        try write("a.test \(key.field)\n*.test \(Key().field)\n", to: folder.knownHosts)

        #expect(!(await store.recordTrust(host: "a.test", fingerprint: Key().fingerprint)))
        #expect(!(await store.recordTrust(host: "b.test", fingerprint: key.fingerprint)))
        #expect(!(await store.recordTrust(host: "*.test", fingerprint: key.fingerprint)))
        #expect(!FileManager.default.fileExists(atPath: folder.sidecar))
        #expect(await store.recordTrust(host: "A.Test", fingerprint: key.fingerprint))
    }

    // MARK: A changed key

    @Test(arguments: [
        "b.test @old", "# a.test @old", "|1|c2FsdA==|aGFzaA== @old", "*.test @old", "a.test,!b.test @old",
        "a.tes? @old", "@revoked a.test @old", "@cert-authority a.test @old", "a.test @rsa", "a.test @offered",
    ])
    func aLineThatIsNotTheOldKeyIsNotReplaced(pattern: String) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (old, offered, rsa) = (Key(), Key(), Key("ssh-rsa"))
        let line =
            pattern.replacingOccurrences(of: "@old", with: old.field)
            .replacingOccurrences(of: "@rsa", with: rsa.field)
            .replacingOccurrences(of: "@offered", with: offered.field)
        try await store.prepare()
        // The second line would be replaceable, so that only the named line decides.
        let text = "\(line)\na.test \(old.field)\n"
        try write(text, to: folder.knownHosts)

        for number in [1, 3, 0, -1] {
            #expect(
                await store.replaceableKey(
                    host: "a.test", line: number, keyType: "ED25519", offered: offered.fingerprint) == nil)
            await #expect(throws: VFSError.hostKeyRejected) {
                try await store.remove(host: "a.test", line: number, keyType: "ED25519", offered: offered.fingerprint)
            }
        }
        #expect(try content(folder.knownHosts) == text)
    }

    @Test func removeTakesEveryPlainLineOfTheHostAndRestorePutsThemBack() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (old, rsa, other, offered) = (Key(), Key("ssh-rsa"), Key(), Key())
        let kept = "# comment\nb.test \(other.field)\n*.test \(other.field)\n@revoked a.test \(other.field)\n"
        try await store.prepare()
        try write("a.test \(rsa.field)\n\(kept)a.test,10.0.0.1 \(old.field)", to: folder.knownHosts)
        let date = Date(timeIntervalSince1970: 1_700_000_000.5)
        #expect(await store.recordTrust(host: "a.test", fingerprint: old.fingerprint, at: date))
        let before = try await store.list()

        let found = await store.replaceableKey(
            host: "a.test", line: 6, keyType: "ED25519", offered: offered.fingerprint)
        #expect(found?.fingerprint == old.fingerprint)
        #expect(found?.trustedAt == date)

        let removed = try await store.remove(
            host: "a.test", line: 6, keyType: "ED25519", offered: offered.fingerprint)
        #expect(try content(folder.knownHosts) == kept)
        #expect(try content(folder.sidecar) == "{}")

        try await store.restore(removed)
        #expect(
            try content(folder.knownHosts) == "\(kept)a.test \(rsa.field)\na.test,10.0.0.1 \(old.field)\n")
        let after = try await store.list()
        #expect(after.count == before.count)
        #expect(before.allSatisfy { after.contains($0) })
    }

    @Test(arguments: [
        ("ED25519", "ssh-ed25519"), ("RSA", "ssh-rsa"), ("ECDSA", "ecdsa-sha2-nistp256"),
        ("ECDSA", "ecdsa-sha2-nistp521"), ("ED25519-SK", "sk-ssh-ed25519@openssh.com"),
        ("ECDSA-SK", "sk-ecdsa-sha2-nistp256@openssh.com"),
    ])
    func theWordOfSSHNamesTheTypeInTheFile(word: String, type: String) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let key = Key(type)
        try folder.writeUserFile("a.test \(key.field)\n")

        #expect(KnownHostsStore.fingerprint(file: folder.userFile, line: 1, keyType: word) == key.fingerprint)
        for other in ["ED25519", "RSA", "ECDSA", "ED25519-SK", "ECDSA-SK", "DSA", type] where other != word {
            #expect(KnownHostsStore.fingerprint(file: folder.userFile, line: 1, keyType: other) == nil)
        }
        #expect(KnownHostsStore.fingerprint(file: folder.userFile, line: 2, keyType: word) == nil)
        #expect(KnownHostsStore.fingerprint(file: folder.userFile, line: 0, keyType: word) == nil)
        #expect(KnownHostsStore.fingerprint(file: "\(folder.root)/none", line: 1, keyType: word) == nil)
    }

    // MARK: A folder that cannot be written

    @Test(.enabled(if: getuid() != 0))
    func nothingIsChangedInAReadOnlyFolder() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = folder.store
        let (old, new) = (Key(), Key())
        try FileManager.default.createDirectory(atPath: folder.appDirectory, withIntermediateDirectories: false)
        try #require(chmod(folder.appDirectory, 0o500) == 0)
        defer { chmod(folder.appDirectory, 0o700) }
        await #expect(throws: VFSError.self) { try await store.prepare() }

        try #require(chmod(folder.appDirectory, 0o700) == 0)
        let text = "a.test \(old.field)\n"
        try write(text, to: folder.knownHosts)
        try #require(chmod(folder.appDirectory, 0o500) == 0)
        let source = "\(folder.root)/scratch"
        try write("b.test \(new.field)\n", to: source)
        let entry = try #require(try await store.list().first)

        await #expect(throws: VFSError.self) { try await store.forget(entry) }
        await #expect(throws: VFSError.self) {
            try await store.remove(host: "a.test", line: 1, keyType: "ED25519", offered: new.fingerprint)
        }
        #expect(!(await store.adopt(host: "b.test", fingerprint: new.fingerprint, from: source)))
        // The key is in the file; only its date cannot be saved.
        #expect(await store.recordTrust(host: "a.test", fingerprint: old.fingerprint))
        #expect(try content(folder.knownHosts) == text)
    }

    // MARK: Fingerprints

    @Test(
        .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen")),
        arguments: ["ed25519", "ecdsa", "rsa"])
    func theFingerprintIsThatOfSSHKeygen(type: String) async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let keyFile = "\(folder.root)/key"
        _ = try sshKeygen(["-q", "-t", type, "-N", "", "-C", "test", "-f", keyFile])
        let publicKey = try content("\(keyFile).pub")
        let listed = try sshKeygen(["-l", "-E", "sha256", "-f", "\(keyFile).pub"])
        let expected = String(try #require(listed.split(separator: " ").dropFirst().first))
        try await folder.store.prepare()
        try write("a.test \(publicKey)", to: folder.knownHosts)

        let entry = try #require(try await folder.store.list().first)

        #expect(entry.fingerprint == expected)
        #expect(entry.keyType == String(publicKey.prefix { $0 != " " }))
    }

    @Test(arguments: [
        ("", 1, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        ("abc", 1, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        (
            "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", 1,
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        ),
        ("a", 1_000_000, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"),
    ])
    func sha256GivesThePublishedDigests(text: String, times: Int, digest: String) {
        let message = [UInt8](String(repeating: text, count: times).utf8)
        #expect(HostKeyFingerprint.sha256(message).map { String(format: "%02x", $0) }.joined() == digest)
    }

    #if canImport(CryptoKit)
        @Test(arguments: [0, 55, 56, 63, 64, 65, 1000])
        func sha256EqualsCryptoKit(length: Int) {
            let message = (0..<length).map { _ in UInt8.random(in: .min ... .max) }
            #expect(HostKeyFingerprint.sha256(message) == Array(SHA256.hash(data: message)))
        }
    #endif

    // MARK: Helpers

    /// A key as far as a known-hosts file is concerned: its type, then random bytes.
    private struct Key {
        let type: String
        let blob: [UInt8]

        init(_ type: String = "ssh-ed25519") {
            self.type = type
            blob = [0, 0, 0, UInt8(type.utf8.count)] + type.utf8 + (0..<32).map { _ in .random(in: .min ... .max) }
        }

        var field: String { "\(type) \(Data(blob).base64EncodedString())" }
        var fingerprint: String { HostKeyFingerprint.of(Data(blob)) }
    }

    /// The app's folder and, in `home`, a stand-in for the user's `~/.ssh`.
    private struct Folder {
        let root: String
        var appDirectory: String { "\(root)/app" }
        var knownHosts: String { "\(appDirectory)/known_hosts" }
        var sidecar: String { "\(appDirectory)/known_hosts.meta.json" }
        var userFile: String { "\(root)/home/.ssh/known_hosts" }
        var store: KnownHostsStore { KnownHostsStore(path: knownHosts) }

        init() throws {
            root = URL(filePath: NSTemporaryDirectory()).appending(path: "kh-\(UUID().uuidString)")
                .path(percentEncoded: false)
            try FileManager.default.createDirectory(atPath: "\(root)/home/.ssh", withIntermediateDirectories: true)
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: root)
        }

        func writeUserFile(_ text: String) throws {
            try Data(text.utf8).write(to: URL(filePath: userFile))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o644, .modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
                ofItemAtPath: userFile)
        }

        /// Bytes, mode and modification date.
        func userFileState() throws -> [String] {
            let attributes = try FileManager.default.attributesOfItem(atPath: userFile)
            return [
                try Data(contentsOf: URL(filePath: userFile)).base64EncodedString(),
                String(describing: attributes[.posixPermissions]),
                String(describing: attributes[.modificationDate]),
            ]
        }
    }

    private func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(filePath: path))
    }

    private func content(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self)
    }

    private func mode(_ path: String) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
    }

    private func sshKeygen(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ssh-keygen")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self)
    }
}
