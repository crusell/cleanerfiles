import Foundation
import Synchronization
import Testing
import VFS

@testable import TestSupport

/// That the suite catches bad backends, and that every option of a subject works.
extension Unit_VFS_InMemoryConformance {
    @Test func ignoringOverwriteFailsExactlyC26() async throws {
        let subject = try await InMemorySubjects.fresh(name: "overwrites", capabilities: .inMemoryDefault)
        let broken = InMemorySubjects.wrapping(subject, Self.ignoringOverwrite)

        var failed: [String] = []
        for check in Conformance.checks {
            if case .failed = await check.run(broken) { failed.append(check.id) }
        }
        #expect(failed == ["C26"])
    }

    @Test(arguments: Lie.all)
    func claimingAMissingCapabilityFails(_ lie: Lie) async throws {
        var lacking = Capabilities.inMemoryDefault
        lie.set(&lacking, false)
        let subject = try await InMemorySubjects.fresh(name: "lying", capabilities: lacking)
        let check = try check(lie.checkID)

        let honest = await check.run(subject)
        #expect(!honest.isFailed, "\(honest)")

        let lying = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fileSystem.changeCapabilities = { lie.set(&$0, true) }
            if lie.capability == "atomicRename" { Self.renameInTwoSteps(&fileSystem) }
            return fileSystem
        }
        let outcome = await check.run(lying)
        #expect(outcome.isFailed, "\(outcome)")
    }

    @Test func acceptingAnUndeclaredOperationFailsC30() async throws {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.trash = false
        let subject = try await InMemorySubjects.fresh(name: "silent", capabilities: capabilities)
        let silent = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fileSystem.trashOverride = { _ in nil }
            return fileSystem
        }

        let outcome = await (try check("C30")).run(silent)
        #expect(outcome.isFailed, "\(outcome)")
    }

    // MARK: - Subject options

    @Test(arguments: [
        ConnectCase(unresolvable: .hostNotFound("nowhere.invalid"), closed: .connectionRefused, passes: true),
        ConnectCase(unresolvable: nil, closed: .connectionRefused, passes: false),
        ConnectCase(unresolvable: .hostNotFound("nowhere.invalid"), closed: nil, passes: false),
        ConnectCase(unresolvable: .connectionLost, closed: .connectionRefused, passes: false),
        ConnectCase(unresolvable: .hostNotFound("nowhere.invalid"), closed: .connectionLost, passes: false),
    ])
    func connectErrors(_ test: ConnectCase) async throws {
        var subject = try await InMemorySubjects.fresh(name: "connecting", capabilities: .inMemoryDefault)
        subject.connectErrors = ConformanceSubject.ConnectErrors(
            unresolvableHost: { if let error = test.unresolvable { throw error } },
            closedPort: { if let error = test.closed { throw error } })

        let outcome = await (try check("C46")).run(subject)
        if test.passes {
            #expect(outcome == .passed)
        } else {
            #expect(outcome.isFailed, "\(outcome)")
        }
    }

    @Test func normalisation() async throws {
        let nfc: @Sendable (FileName) -> FileName = {
            FileName(raw: Data($0.display.precomposedStringWithCanonicalMapping.utf8))
        }
        let subject = try await InMemorySubjects.fresh(name: "normalising", capabilities: .inMemoryDefault)
        var normalising = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fileSystem.mapName = nfc
            fileSystem.makeNameOverride = { base, text in nfc(try await base.makeName(text)) }
            return fileSystem
        }

        let undeclared = await (try check("C32")).run(normalising)
        #expect(undeclared.isFailed, "\(undeclared)")

        normalising.normalise = nfc
        for id in ["C32", "C41"] {
            let outcome = await (try check(id)).run(normalising)
            #expect(outcome == .passed, "\(id)")
        }
    }

    @Test func unrepresentableName() async throws {
        let text = "snowman \u{2603}"
        var subject = try await InMemorySubjects.fresh(name: "narrow", capabilities: .inMemoryDefault)
        subject.unrepresentableName = text
        let rejecting = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fileSystem.makeNameOverride = { base, display in
                if display == text { throw VFSError.nameInvalid(display) }
                return try await base.makeName(display)
            }
            return fileSystem
        }
        let c41 = try check("C41")

        let rejected = await c41.run(rejecting)
        #expect(rejected == .passed)
        let accepted = await c41.run(subject)
        #expect(accepted.isFailed, "\(accepted)")
    }

    // MARK: - The suite itself

    @Test func verifyRecordsAnIssueWithTheCheckID() async throws {
        let subject = try await InMemorySubjects.fresh(name: "overwrites", capabilities: .inMemoryDefault)
        let broken = InMemorySubjects.wrapping(subject, Self.ignoringOverwrite)
        let c26 = try check("C26")

        await withKnownIssue {
            await c26.verify(broken)
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("C26") }
        }
    }

    @Test func everyCheckAndSubjectIsListed() {
        #expect(Conformance.checks.map(\.id) == (1...46).map { String(format: "C%02d", $0) })
        for subject in InMemorySubjects.all {
            #expect(InMemorySubjects.expectedSkips[subject.name] != nil, "\(subject.name)")
        }
    }

    // MARK: - Helpers

    private func check(_ id: String) throws -> ConformanceCheck {
        try #require(Conformance.checks.first { $0.id == id })
    }

    private static let ignoringOverwrite: @Sendable (any FileSystem) -> any FileSystem = { base in
        var fileSystem = ForwardingFileSystem(base)
        fileSystem.renameOverride = { base, from, to, _ in try await base.rename(from, to: to, overwrite: true) }
        return fileSystem
    }

    /// A rename that replaces by removing the target first. In between it waits until a read of the target has been
    /// attempted, so that a concurrent reader is sure to find it missing.
    private static func renameInTwoSteps(_ fileSystem: inout ForwardingFileSystem) {
        let waiting = ReadSignal()
        fileSystem.openReadOverride = { base, path, offset in
            // Taken before the read: only a read that began after the removal counts.
            let signal = waiting.current(for: path)
            defer { signal?.yield() }
            return try await base.openRead(path, offset: offset)
        }
        fileSystem.renameOverride = { base, from, to, overwrite in
            guard overwrite else { return try await base.rename(from, to: to, overwrite: false) }
            try await base.remove(to)
            let (read, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            waiting.set(to, continuation)
            // The deadline is for a rename that nobody reads alongside.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { continuation.finish() }
            for await _ in read { break }
            waiting.set(to, nil)
            try await base.rename(from, to: to, overwrite: true)
        }
    }

    private final class ReadSignal: Sendable {
        private let signals = Mutex<[VFSPath: AsyncStream<Void>.Continuation]>([:])

        func current(for path: VFSPath) -> AsyncStream<Void>.Continuation? { signals.withLock { $0[path] } }
        func set(_ path: VFSPath, _ signal: AsyncStream<Void>.Continuation?) { signals.withLock { $0[path] = signal } }
    }
}

/// A capability that a wrapper claims although its base lacks it, and the check that must notice.
struct Lie: Sendable, CustomTestStringConvertible {
    let capability: String
    let checkID: String
    /// Gives or takes the capability.
    let set: @Sendable (inout Capabilities, Bool) -> Void

    var testDescription: String { "\(capability) -> \(checkID)" }

    private init(_ capability: String, _ checkID: String, _ set: @escaping @Sendable (inout Capabilities, Bool) -> Void)
    {
        self.capability = capability
        self.checkID = checkID
        self.set = set
    }

    static let all = [
        Lie("checksums", "C30") { $0.checksums = $1 ? [.sha256] : [] },
        Lie("copyWithinFileSystem", "C30") { $0.copyWithinFileSystem = $1 },
        Lie("freeSpace", "C30") { $0.freeSpace = $1 },
        Lie("trash", "C30") { $0.trash = $1 },
        Lie("symlinks", "C42") { $0.symlinks = $1 },
        Lie("bulkRemove", "C43") { $0.bulkRemove = $1 },
        Lie("resumeRead", "C12") { $0.resumeRead = $1 },
        Lie("resumeWrite", "C17") { $0.resumeWrite = $1 },
        Lie("setModified", "C29") { $0.setModified = $1 },
        Lie("setModifiedOnWrite", "C20") { $0.setModifiedOnWrite = $1 },
        Lie("posixPermissions", "C21") { $0.posixPermissions = $1 },
        Lie("sinkPublishesAtomically", "C45") { $0.sinkPublishesAtomically = $1 },
        Lie("caseSensitive", "C33") { $0.caseSensitive = $1 },
        Lie("readOnly", "C34") { $0.readOnly = $1 },
        Lie("atomicRename", "C27") { $0.atomicRename = $1 },
    ]
}

struct ConnectCase: Sendable {
    /// What connecting throws; `nil` when it returns normally.
    let unresolvable, closed: VFSError?
    let passes: Bool
}

extension ConformanceOutcome {
    fileprivate var isFailed: Bool { if case .failed = self { true } else { false } }
}
