import CryptoKit
import Darwin
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService

@Suite(.tags(.unit, .security), .timeLimit(.minutes(1)))
final class Unit_Engine_KnownHosts {
    private let engine = Engine()
    private let session: EngineSession
    /// The support folder that the app sends with `hello`.
    private let support: String
    private var knownHosts: String { "\(support)/known_hosts" }

    private let first = TrustedKey(host: "one.test,192.0.2.1", type: "ssh-ed25519", seed: 1, date: 1_800_000_000.5)
    private let second = TrustedKey(host: "[two.test]:2222", type: "ssh-rsa", seed: 2, date: 1_700_000_000)

    init() throws {
        session = engine.makeSession(transport: AppDouble())
        support = URL(filePath: NSTemporaryDirectory()).appending(path: "engine-kh-\(UUID().uuidString)")
            .path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: support, withIntermediateDirectories: false)
    }

    deinit {
        chmod(support, 0o700)
        try? FileManager.default.removeItem(atPath: support)
    }

    @Test func beforeHelloBothAreRefused() async {
        for request: Request in [.listKnownHosts, .forgetKnownHost(first.entry)] {
            guard case .failure(.protocolViolation) = await ask(request) else {
                Issue.record("\(request) was not refused")
                continue
            }
        }
        #expect(engine.knownHosts == nil)
    }

    @Test func noFileGivesAnEmptyList() async {
        await sayHello()

        #expect(await ask(.listKnownHosts) == .knownHosts([]))
        #expect(!FileManager.default.fileExists(atPath: knownHosts))
    }

    @Test func theEntriesComeWithTheirDates() async throws {
        try prepare([first, second])
        await sayHello()

        #expect(await ask(.listKnownHosts) == .knownHosts([first.entry, second.entry]))
    }

    @Test func forgetRemovesOnlyThatEntry() async throws {
        try prepare([first, second])
        await sayHello()

        #expect(await ask(.forgetKnownHost(first.entry)) == .done)

        #expect(await ask(.listKnownHosts) == .knownHosts([second.entry]))
        #expect(try content() == second.line)
        #expect(await ask(.forgetKnownHost(first.entry)) == .done)
        #expect(try content() == second.line)
    }

    @Test func aFileThatCannotBeReadIsAFailure() async throws {
        try prepare([first])
        try #require(chmod(knownHosts, 0) == 0)
        await sayHello()

        expectPermissionError(await ask(.listKnownHosts))
        expectPermissionError(await ask(.forgetKnownHost(first.entry)))
    }

    @Test func aFileThatCannotBeWrittenIsAFailure() async throws {
        try prepare([first])
        // The store writes a new file beside the old one.
        try #require(chmod(support, 0o500) == 0)
        await sayHello()

        expectPermissionError(await ask(.forgetKnownHost(first.entry)))
        #expect(try content() == first.line)
    }

    @Test func allSessionsUseOneStoreForTheFolderOfHello() async throws {
        await sayHello()
        let store = try #require(engine.knownHosts)
        #expect(store.path == knownHosts)

        let other = engine.makeSession(transport: AppDouble())
        await sayHello(on: other)
        #expect(engine.knownHosts === store)

        await sayHello(folder: "\(support)/other", on: other)
        #expect(engine.knownHosts !== store)
        #expect(engine.knownHosts?.path == "\(support)/other/known_hosts")
    }

    // MARK: helpers

    /// An entry of the app-owned file, as a line, as a date of the sidecar and as the engine lists it.
    private struct TrustedKey {
        let line: String
        let entry: KnownHost

        init(host: String, type: String, seed: UInt8, date: TimeInterval) {
            // A key begins with the name of its type.
            let key = Data([0, 0, 0, UInt8(type.utf8.count)] + type.utf8 + [UInt8](repeating: seed, count: 32))
            let digest = Data(SHA256.hash(data: key)).base64EncodedString()
            line = "\(host) \(type) \(key.base64EncodedString())\n"
            entry = KnownHost(
                hostPattern: host, keyType: type,
                fingerprint: "SHA256:" + digest.replacingOccurrences(of: "=", with: ""),
                trustedAt: Date(timeIntervalSince1970: date))
        }
    }

    private func prepare(_ keys: [TrustedKey]) throws {
        try Data(keys.map(\.line).joined().utf8).write(to: URL(filePath: knownHosts))
        let dates = keys.map { key in
            ("\(key.entry.hostPattern) \(key.entry.keyType) \(key.entry.fingerprint)", key.entry.trustedAt)
        }
        try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: dates))
            .write(to: URL(filePath: "\(support)/known_hosts.meta.json"))
    }

    private func content() throws -> String {
        try String(contentsOf: URL(filePath: knownHosts), encoding: .utf8)
    }

    private func expectPermissionError(_ reply: Reply, sourceLocation: SourceLocation = #_sourceLocation) {
        guard case .failure(.other("POSIX", Int(EACCES), _)) = reply else {
            Issue.record("Not a permission error: \(reply)", sourceLocation: sourceLocation)
            return
        }
    }

    private func sayHello(folder: String? = nil, on other: EngineSession? = nil) async {
        let hello = Hello(
            sshAuthSock: nil, supportDirectory: folder ?? support, cacheDirectory: "\(support)/cache",
            settings: EngineSettings())
        _ = await ask(.hello(hello), on: other)
    }

    private func ask(_ request: Request, on other: EngineSession? = nil) async -> Reply {
        await withCheckedContinuation { continuation in
            (other ?? session).receive(RequestMessage(id: RequestID(), request: request)) {
                continuation.resume(returning: $0)
            }
        }
    }
}
