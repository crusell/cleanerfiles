import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// The decisions about host keys during one `connect`, without an `ssh`: the test appends the lines that `ssh` would
/// (security.md sections 6.2 and 6.3).
@Suite(.tags(.unit, .ssh, .security), .timeLimit(.minutes(1)))
struct Unit_SSH_HostKeyFlow {
    private static let host = "[target.test]:2222"

    // MARK: First contact

    @Test(arguments: [HostKeyDecision.trust, .connectOnce, .replace, .cancel])
    func onlyTrustIsAnsweredWithTheShownFingerprint(decision: HostKeyDecision) async throws {
        let test = try Connect { _ in decision }
        defer { test.remove() }
        try await test.begin()
        let key = Key()

        #expect(await test.flow.answer(question(key)) == (decision == .trust ? key.fingerprint : nil))

        #expect(
            test.prompts.hostKeyRequests == [
                HostKeyRequest(
                    connection: test.connection, host: "target.test", port: 2222, keyType: "ED25519",
                    fingerprint: key.fingerprint, state: .unknown)
            ])
        // Only "connect once" goes on, with a scratch file.
        if decision == .connectOnce {
            try await test.fail()
            #expect(try await test.begin() == test.scratch)
        } else {
            await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
        }
        #expect(try content(test.appFile) == "")
    }

    @Test(arguments: ["", "a*b (192.0.2.1)", "h\\200 (192.0.2.1)", "a,b (192.0.2.1)", "[h]:22 (192.0.2.1)", "a b c"])
    func aNameThatCannotBeReadIsRefusedWithoutAQuestion(name: String) async throws {
        let test = try Connect { _ in .trust }
        defer { test.remove() }
        try await test.begin()
        #expect(await test.flow.answer(question(name, Key())) == nil)
        #expect(test.prompts.hostKeyRequests == [])
        await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
    }

    /// The question of `ssh` names an alias without a port.
    @Test func theRequestHasThePortOfTheHopWithThisAlias() async throws {
        let test = try Connect { _ in .trust }
        defer { test.remove() }
        try await test.begin(
            target: "user u\nhostname target.test\nport 2222\nhostkeyalias Target.Alias\nproxyjump jump",
            jump: "user u\nhostname jump.test\nport 2200\nhostkeyalias jump.alias")

        _ = await test.flow.answer(question("jump.alias (192.0.2.1)", Key()))
        _ = await test.flow.answer(question("Target.Alias (<no hostip for proxy command>)", Key()))
        _ = await test.flow.answer(question("other.test (192.0.2.1)", Key()))

        #expect(test.prompts.hostKeyRequests.map(\.host) == ["jump.alias", "Target.Alias", "other.test"])
        #expect(test.prompts.hostKeyRequests.map(\.port) == [2200, 2222, 22])
    }

    @Test func aCancelledQuestionIsNoDecision() async throws {
        let (opened, continuation) = AsyncStream.makeStream(of: Void.self)
        let test = try Connect { _ in
            continuation.yield()
            try? await Task.sleep(for: .seconds(60))
            return .connectOnce
        }
        defer { test.remove() }
        try await test.begin()
        let question = question(Key())
        let answer = Task { await test.flow.answer(question) }
        for await _ in opened { break }
        answer.cancel()
        #expect(await answer.value == nil)
        // No second attempt.
        await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
    }

    // MARK: Trust

    @Test func aTrustedKeyGetsItsDateAlsoWhenTheLoginFails() async throws {
        let test = try Connect { _ in .trust }
        defer { test.remove() }
        try await test.begin()
        let key = Key()
        _ = await test.flow.answer(question(key))
        try test.append(key, to: test.appFile)
        await #expect(throws: VFSError.authenticationFailed(reason: "")) {
            try await test.fail(.authenticationFailed(reason: ""))
        }
        let entry = try #require(try await test.store.list().first)
        #expect(entry.fingerprint == key.fingerprint)
        #expect(entry.trustedAt != nil)
        #expect(test.prompts.notSaved == [])
    }

    /// `ssh` could not write the file, or wrote another key.
    @Test(arguments: [true, false])
    func aTrustedKeyThatIsNotInTheFileGivesANotice(hasAnotherKey: Bool) async throws {
        let test = try Connect { _ in .trust }
        defer { test.remove() }
        try await test.begin()
        _ = await test.flow.answer(question(Key()))
        if hasAnotherKey { try test.append(Key(), to: test.appFile) }
        await test.flow.finishLogin()
        #expect(test.prompts.notSaved == ["target.test:2222"])
        #expect(try await test.store.list().compactMap(\.trustedAt) == [])
    }

    /// The `ssh` of a `ProxyCommand` has files of its own. The target's key is still ours to save.
    @Test func aKeyThatTheProxyCommandsSSHAskedAboutGivesNoNotice() async throws {
        let test = try Connect { _ in .trust }
        defer { test.remove() }
        try await test.begin(target: "user u\nhostname target.test\nport 2222\nproxycommand ssh -W %h:%p jump.test")
        _ = await test.flow.answer(question("jump.test", Key()))
        _ = await test.flow.answer(question(Key()))
        await test.flow.finishLogin()
        #expect(test.prompts.hostKeyRequests.count == 2)
        #expect(test.prompts.notSaved == ["target.test:2222"])
    }

    @Test func aFileThatCannotBeMadeDoesNotStopTheAttempt() async throws {
        let test = try Connect { _ in .trust }
        defer { test.remove() }
        try FileManager.default.removeItem(atPath: test.folder)
        try Data("no folder".utf8).write(to: URL(filePath: test.folder))
        #expect(try await test.flow.prepareAttempt() == nil)
    }

    // MARK: Connect once

    @Test func anApprovedPairIsAnsweredOnlyForTheSameNameAndFingerprint() async throws {
        let test = try Connect { _ in .connectOnce }
        defer { test.remove() }
        let (key, other) = (Key(), Key())
        try await test.begin()
        #expect(await test.flow.answer(question(key)) == nil)
        // The attempt without a scratch file would store the key.
        #expect(await test.flow.answer(question(key)) == nil)
        #expect(test.prompts.hostKeyRequests.count == 1)
        try await test.fail()

        #expect(try await test.begin() == test.scratch)
        #expect(try content(test.scratch) == "")
        let attributes = try FileManager.default.attributesOfItem(atPath: test.scratch)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(await test.flow.answer(question(key)) == key.fingerprint)
        #expect(test.prompts.hostKeyRequests.count == 1)
        #expect(await test.flow.answer(question("[target.test]:2223", key)) == nil)
        #expect(await test.flow.answer(question(other)) == nil)
        #expect(test.prompts.hostKeyRequests.map(\.port) == [2222, 2223, 2222])
        #expect(test.prompts.hostKeyRequests.map(\.fingerprint) == [key, key, other].map(\.fingerprint))
    }

    @Test func nothingIsSavedAfterConnectOnce() async throws {
        let test = try Connect { _ in .connectOnce }
        defer { test.remove() }
        let key = Key()
        try await test.begin()
        _ = await test.flow.answer(question(key))
        try await test.fail()
        try await test.begin()
        _ = await test.flow.answer(question(key))
        try test.append(key, to: test.scratch)
        await test.flow.finishLogin()
        #expect(try content(test.appFile) == "")
        #expect(test.prompts.notSaved == [])
    }

    /// `ssh` stores the key of the target in the scratch file, because that is the first one.
    @Test func aKeyThatIsTrustedBesideAConnectOnceIsSaved() async throws {
        let test = try Connect { $0.host == "jump.test" ? .connectOnce : .trust }
        defer { test.remove() }
        let (jump, target) = (Key(), Key())
        try await test.begin()
        _ = await test.flow.answer(question("jump.test", jump))
        try await test.fail()
        try await test.begin()
        #expect(await test.flow.answer(question("jump.test", jump)) == jump.fingerprint)
        try test.append(jump, for: "jump.test", to: test.scratch)
        #expect(await test.flow.answer(question(target)) == target.fingerprint)
        try test.append(target, to: test.scratch)
        await test.flow.finishLogin()
        #expect(try await test.store.list().map(\.fingerprint) == [target.fingerprint])
        #expect(try await test.store.list().first?.trustedAt != nil)
        #expect(test.prompts.notSaved == [])
    }

    // MARK: Changed key

    @Test func aChangedKeyInTheAppsFileCanBeReplaced() async throws {
        let test = try Connect { _ in .replace }
        defer { test.remove() }
        let (old, new) = (Key(), Key())
        let date = try await test.trust(old)
        try await test.begin()
        await test.flow.readChangedKey(in: Self.changed(to: new, in: test.appFile))
        try await test.fail()

        #expect(
            test.prompts.hostKeyRequests == [
                HostKeyRequest(
                    connection: test.connection, host: "target.test", port: 2222, keyType: "ED25519",
                    fingerprint: new.fingerprint,
                    state: .changed(
                        TrustedHostKey(
                            fingerprint: old.fingerprint, trustedAt: date, file: test.appFile, line: 1,
                            isReplaceable: true)))
            ])
        #expect(try content(test.appFile) == "")
        try await test.begin()
        #expect(await test.flow.answer(question(new)) == new.fingerprint)
        #expect(test.prompts.hostKeyRequests.count == 1)
    }

    @Test(arguments: [HostKeyDecision.trust, .connectOnce, .cancel])
    func everyOtherDecisionAboutAChangedKeyIsARefusal(decision: HostKeyDecision) async throws {
        let test = try Connect { _ in decision }
        defer { test.remove() }
        try await test.trust(Key())
        let before = try content(test.appFile)
        try await test.begin()
        await test.flow.readChangedKey(in: Self.changed(to: Key(), in: test.appFile))
        await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
        #expect(test.prompts.hostKeyRequests.count == 1)
        #expect(try content(test.appFile) == before)
        #expect(try await test.flow.prepareAttempt() == nil)
    }

    enum ForeignFile: CaseIterable { case user, system }

    @Test(arguments: ForeignFile.allCases)
    func aChangedKeyInAnotherFileCannotBeReplaced(file: ForeignFile) async throws {
        let test = try Connect { _ in .replace }
        defer { test.remove() }
        let old = Key()
        // The same line in the app's file, which must stay as well.
        for file in [test.userFile, test.appFile] { try test.append(old, to: file) }
        let users = try content(test.userFile)
        // The system file of this Mac has no such line, so there is no fingerprint.
        let (path, line) = file == .user ? (test.userFile, 1) : ("/etc/ssh/ssh_known_hosts", 1_000_000)
        try await test.begin()
        await test.flow.readChangedKey(in: Self.changed(to: Key(), in: path, line: line))
        await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
        #expect(
            test.prompts.hostKeyRequests.map(\.state) == [
                .changed(
                    TrustedHostKey(
                        fingerprint: file == .user ? old.fingerprint : nil, trustedAt: nil, file: path, line: line,
                        isReplaceable: false))
            ])
        #expect(try content(test.userFile) == users)
        #expect(try content(test.appFile) == users)
    }

    enum Forgery: CaseIterable { case noHop, foreignFile, unusedScratchFile, lineOfAnotherHost, sameKey, noSuchLine }

    /// A server that is already trusted can print any text.
    @Test(arguments: Forgery.allCases)
    func aBlockThatDoesNotFitAsksAndChangesNothing(forgery: Forgery) async throws {
        let test = try Connect { _ in .replace }
        defer { test.remove() }
        let (old, new) = (Key(), Key())
        try await test.trust(old)
        try test.append(Key(), for: "other.test", to: test.appFile)
        let foreign = "\(test.root)/foreign"
        try test.append(old, to: foreign)
        let before = try content(test.appFile)
        let output =
            switch forgery {
            case .noHop: Self.changed("other.test", to: new, in: test.appFile, line: 2)
            case .foreignFile: Self.changed(to: new, in: foreign)
            case .unusedScratchFile: Self.changed(to: new, in: test.scratch)
            case .lineOfAnotherHost: Self.changed(to: new, in: test.appFile, line: 2)
            case .sameKey: Self.changed(to: old, in: test.appFile)
            case .noSuchLine: Self.changed(to: new, in: test.appFile, line: 3)
            }
        // So it is not the parser that refuses it.
        try #require(ChangedHostKey(standardError: output) != nil)
        try await test.begin()
        await test.flow.readChangedKey(in: output)
        await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
        #expect(test.prompts.hostKeyRequests == [])
        #expect(try content(test.appFile) == before)
    }

    // MARK: After a confirmed replacement

    @Test func anotherFingerprintAfterAReplacementIsRefusedWithoutAQuestion() async throws {
        let test = try Connect { _ in .replace }
        defer { test.remove() }
        let old = Key()
        let date = try await test.replace(old, with: Key())
        #expect(await test.flow.answer(question(Key())) == nil)
        await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
        #expect(test.prompts.hostKeyRequests.count == 1)
        #expect(try await test.store.list().map(\.fingerprint) == [old.fingerprint])
        #expect(try await test.store.list().map(\.trustedAt) == [date])
    }

    /// `ssh` prefers the type of a known key, and takes its own order when that is gone.
    @Test(arguments: [HostKeyDecision.trust, .connectOnce, .cancel])
    func aKeyOfAnotherTypeAfterAReplacementIsAskedAbout(decision: HostKeyDecision) async throws {
        let test = try Connect { $0.state == .unknown ? decision : .replace }
        defer { test.remove() }
        let (old, other) = (Key(), Key("ssh-rsa"))
        let date = try await test.replace(old, with: Key())
        let question = HostKeyQuestion(host: Self.host, keyType: "RSA", fingerprint: other.fingerprint)
        #expect(await test.flow.answer(question) == (decision == .trust ? other.fingerprint : nil))
        #expect(test.prompts.hostKeyRequests.map(\.state).last == .unknown)
        #expect(test.prompts.hostKeyRequests.count == 2)
        if decision == .trust {
            try test.append(other, to: test.appFile)
            await test.flow.finishLogin()
            #expect(try await test.store.list().map(\.fingerprint) == [other.fingerprint])
            #expect(test.prompts.notSaved == [])
        } else {
            await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
            #expect(try await test.store.list().map(\.fingerprint) == [old.fingerprint])
            #expect(try await test.store.list().map(\.trustedAt) == [date])
        }
    }

    @Test func aSecondChangedKeyOfTheSameHostIsRefusedWithoutAQuestion() async throws {
        let test = try Connect { _ in .replace }
        defer { test.remove() }
        let (old, new) = (Key(), Key())
        try test.append(Key(), to: test.userFile)
        try await test.replace(old, with: new)
        await test.flow.readChangedKey(in: Self.changed(to: new, in: test.userFile))
        await #expect(throws: VFSError.hostKeyRejected) { try await test.fail() }
        #expect(test.prompts.hostKeyRequests.count == 1)
        #expect(try await test.store.list().map(\.fingerprint) == [old.fingerprint])
    }

    /// Also when the login failed or was cancelled: with the old key as well, both would be trusted.
    @Test(arguments: [nil, VFSError.authenticationFailed(reason: ""), .cancelled], [false, true])
    func aNewKeyThatIsStoredStaysAlone(failure: VFSError?, isInScratchFile: Bool) async throws {
        let test = try Connect { $0.state == .unknown ? .connectOnce : .replace }
        defer { test.remove() }
        let (old, new) = (Key(), Key())
        if isInScratchFile {
            try await test.begin()
            _ = await test.flow.answer(question("jump.test", Key()))
            try await test.fail()
        }
        try await test.replace(old, with: new)
        #expect(await test.flow.answer(question(new)) == new.fingerprint)
        try test.append(new, to: isInScratchFile ? test.scratch : test.appFile)
        if let failure {
            await #expect(throws: failure) { try await test.fail(failure) }
        } else {
            await test.flow.finishLogin()
        }
        #expect(try await test.store.list().map(\.fingerprint) == [new.fingerprint])
        #expect(try await test.store.list().first?.trustedAt != nil)
        #expect(test.prompts.notSaved == [])
    }

    /// `isAnswered`: `ssh` got the fingerprint and ended before it stored the key.
    @Test(arguments: [VFSError.connectionLost, .cancelled, .timedOut], [false, true])
    func theOldKeysComeBackWhenTheNewOneIsNotStored(failure: VFSError, isAnswered: Bool) async throws {
        let test = try Connect { _ in .replace }
        defer { test.remove() }
        let (old, new) = (Key(), Key())
        let date = try await test.replace(old, with: new)
        if isAnswered { _ = await test.flow.answer(question(new)) }
        await #expect(throws: failure) { try await test.fail(failure) }
        #expect(try await test.store.list().map(\.fingerprint) == [old.fingerprint])
        #expect(try await test.store.list().map(\.trustedAt) == [date])
    }

    /// The handler does not even react to the cancellation.
    @Test func cancellingEndsTheQuestionAboutAChangedKey() async throws {
        let held = Recorder<CheckedContinuation<Void, Never>>()
        defer { for question in held.values { question.resume() } }
        let (opened, continuation) = AsyncStream.makeStream(of: Void.self)
        let test = try Connect { _ in
            await withCheckedContinuation {
                held.append($0)
                continuation.yield()
            }
            return .replace
        }
        defer { test.remove() }
        let old = Key()
        try await test.trust(old)
        try await test.begin()
        await test.flow.readChangedKey(in: Self.changed(to: Key(), in: test.appFile))
        let connect = Task { try await test.fail() }
        for await _ in opened { break }
        connect.cancel()
        await #expect(throws: VFSError.cancelled) { try await connect.value }
        #expect(try await test.store.list().map(\.fingerprint) == [old.fingerprint])
    }

    // MARK: Helpers

    /// One `connect` to `[target.test]:2222`, with a home of its own.
    private struct Connect: Sendable {
        let root: String
        let connection = ConnectionID()
        let prompts: ScriptedPrompts
        let store: KnownHostsStore
        let flow: HostKeyFlow

        var folder: String { "\(root)/app" }
        var appFile: String { "\(folder)/known_hosts" }
        var userFile: String { "\(root)/home/.ssh/known_hosts" }
        var scratch: String { "\(root)/scratch" }

        init(decide: @escaping @Sendable (HostKeyRequest) async -> HostKeyDecision) throws {
            root = URL(filePath: NSTemporaryDirectory()).appending(path: "hk-\(UUID().uuidString)")
                .path(percentEncoded: false)
            for folder in ["home/.ssh", "app"] {
                try FileManager.default.createDirectory(
                    atPath: "\(root)/\(folder)", withIntermediateDirectories: true)
            }
            prompts = ScriptedPrompts(decide: decide)
            store = KnownHostsStore(path: "\(root)/app/known_hosts")
            flow = HostKeyFlow(
                connection: connection, store: store, scratchPath: "\(root)/scratch", homeDirectory: "\(root)/home",
                handler: prompts)
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }

        /// The start of an attempt. Returns the scratch file that it uses.
        @discardableResult
        func begin(
            target: String = "user u\nhostname target.test\nport 2222", jump: String? = nil
        ) async throws -> String? {
            let scratch = try await flow.prepareAttempt()
            func host(_ output: String) throws -> SSHResolvedHost {
                try #require(SSHResolvedHost(output: output, homeDirectory: "/h"))
            }
            await flow.setHops(
                SSHResolution(target: try host(target), jumpHosts: try jump.map { ["jump": try host($0)] } ?? [:]))
            return scratch
        }

        /// The end of an attempt that did not log in. Throws when there is no other one.
        func fail(_ error: VFSError = .hostKeyRejected) async throws {
            await flow.settle()
            unlink(scratch)
            try await flow.prepareRetry(after: error)
        }

        func append(_ key: Key, for name: String = host, to path: String) throws {
            let old = (try? Data(contentsOf: URL(filePath: path))) ?? Data()
            try (old + Data("\(name) \(key.field)\n".utf8)).write(to: URL(filePath: path))
        }

        /// Puts the key into the app's file, trusted since the date.
        @discardableResult
        func trust(_ key: Key) async throws -> Date {
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            try append(key, to: appFile)
            try #require(await store.recordTrust(host: host, fingerprint: key.fingerprint, at: date))
            return date
        }

        /// Up to the start of the attempt after a confirmed replacement.
        @discardableResult
        func replace(_ old: Key, with new: Key) async throws -> Date {
            let date = try await trust(old)
            try await begin()
            await flow.readChangedKey(in: changed(to: new, in: appFile))
            try await fail()
            try #require(try await store.list() == [])
            try await begin()
            return date
        }
    }

    private func question(_ key: Key) -> HostKeyQuestion { question(Self.host, key) }

    private func question(_ name: String, _ key: Key) -> HostKeyQuestion {
        HostKeyQuestion(host: name, keyType: "ED25519", fingerprint: key.fingerprint)
    }

    /// What `ssh` writes for a changed key.
    private static func changed(_ name: String = host, to new: Key, in file: String, line: Int = 1) -> Data {
        Data(
            Unit_SSH_ChangedHostKey.lines(
                fingerprint: new.fingerprint, oldType: "ED25519", file: file, line: String(line), name: name
            ).joined().utf8)
    }

    private func content(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self)
    }
}
