import Foundation
import Synchronization
import Testing
import VFS

@testable import TestSupport

/// In the serialised suite, because it also runs the checks that measure time (C06, C14 and C37).
extension Unit_VFS_InMemoryConformance {
    @Test func ignoringOverwriteFailsExactlyC26() async throws {
        let subject = try await InMemorySubjects.fresh(
            name: "overwrites", capabilities: .inMemoryDefault, nodes: SeedTree.nodes(symlinks: true))
        let broken = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fileSystem.renameOverride = { base, from, to, _ in try await base.rename(from, to: to, overwrite: true) }
            return fileSystem
        }

        var failed: [String] = []
        for check in Conformance.checks {
            if case .failed = await check.run(broken) { failed.append(check.id) }
        }
        #expect(failed == ["C26"])
    }

    /// The limit of C37 for a call that ignores cancellation is 2 s and does not cover the first call.
    @Test func aSlowFirstReadPassesC37() async throws {
        let subject = try await InMemorySubjects.fresh(
            name: "slow", capabilities: .inMemoryDefault,
            nodes: SeedTree.nodes(symlinks: false).filter { $0.name == SeedTree.largeFile.name })
        let opened = Recorder<VFSPath>()
        let slow = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fileSystem.openReadOverride = { base, path, offset in
                if opened.values.isEmpty {
                    opened.append(path)
                    try await Task.sleep(for: .milliseconds(2200))
                }
                return try await base.openRead(path, offset: offset)
            }
            return fileSystem
        }
        let check = try #require(Conformance.checks.first { $0.id == "C37" })
        #expect(await check.run(slow) == .passed)
    }
}

/// That the suite catches bad backends, and that every option of a subject works. Each test has a tree of its own.
@Suite(.tags(.unit, .vfs))
struct Unit_VFS_ConformanceProof {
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

    /// `stat` may be finer than the listing, but not beside what the listing says, and not coarser.
    @Test(arguments: [
        (Timestamp.Precision.minute, Int64(0), true), (.minute, 60, false), (.minute, -60, false), (.second, 0, true),
        (.second, 1, false), (.day, 0, true),
    ])
    func aCoarserTimeInTheListing(_ precision: Timestamp.Precision, _ offset: Int64, passes: Bool) async throws {
        let subject = try await InMemorySubjects.fresh(name: "coarse", capabilities: .inMemoryDefault)
        let coarse = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fileSystem.listOverride = { base, path in
                AsyncThrowingStream { continuation in
                    Task {
                        do {
                            for try await batch in base.list(path) {
                                continuation.yield(batch.map { Self.rounded($0, precision, offset) })
                            }
                            continuation.finish()
                        } catch { continuation.finish(throwing: error) }
                    }
                }
            }
            return fileSystem
        }
        let outcome = await (try check("C07")).run(coarse)
        #expect(outcome.isFailed == !passes, "\(outcome)")
    }

    private static func rounded(_ entry: Entry, _ precision: Timestamp.Precision, _ offset: Int64) -> Entry {
        let time = entry.modified.map {
            Timestamp(
                seconds: $0.seconds / precision.seconds * precision.seconds + offset, nanoseconds: 0,
                precision: precision, zoneKnown: $0.zoneKnown)
        }
        return Entry(
            name: entry.name, kind: entry.kind, size: entry.size, modified: time, isHidden: entry.isHidden,
            backendSpecific: entry.backendSpecific)
    }

    /// The root of S3 takes no entries, but the folders in it do. Any other difference is a mistake of the backend.
    @Test func onlyReadOnlyMayDifferAtTheRootInC01() async throws {
        let subject = try await InMemorySubjects.fresh(name: "root", capabilities: .inMemoryDefault)
        let check = try check("C01")
        func outcome(_ changeRoot: @escaping @Sendable (inout Capabilities) -> Void) async -> ConformanceOutcome {
            await check.run(
                InMemorySubjects.wrapping(subject) { base in
                    var fileSystem = ForwardingFileSystem(base)
                    fileSystem.changeRootCapabilities = changeRoot
                    return fileSystem
                })
        }

        #expect(await outcome { $0.readOnly = true } == .passed)
        #expect(await outcome { $0.resumeWrite = false }.isFailed)
    }

    /// The in-memory file system has real folders, so it may not call them implied.
    @Test(arguments: ["C22", "C23", "C26"])
    func impliedFoldersAreCheckedAndNotTakenOnTrust(_ id: String) async throws {
        var subject = try await InMemorySubjects.fresh(name: "folders", capabilities: .inMemoryDefault)
        #expect(await (try check(id)).run(subject) == .passed)
        subject.hasImpliedFolders = true
        #expect(await (try check(id)).run(subject).isFailed)
    }

    /// As SFTPGo: it shows links with another text for the target, and makes none.
    @Test func linksThatTheServerShowsButDoesNotMake() async throws {
        let subject = try await InMemorySubjects.fresh(name: "links", capabilities: .inMemoryDefault)
        func refusing(_ body: @escaping @Sendable (any FileSystem, VFSPath) async throws -> Void = { _, _ in })
            -> ConformanceSubject
        {
            InMemorySubjects.wrapping(subject) { base in
                var fileSystem = ForwardingFileSystem(base)
                fileSystem.mapLinkTarget = { "/seed/\($0)" }
                fileSystem.createSymlinkOverride = { base, path in
                    if (try? await base.stat(path, followSymlinks: false)) != nil { throw VFSError.alreadyExists(path) }
                    try await body(base, path)
                    throw VFSError.unsupported(operation: "SYMLINK")
                }
                return fileSystem
            }
        }
        func declared(_ subject: ConformanceSubject) -> ConformanceSubject {
            var subject = subject
            subject.refusesToMakeLinks = true
            subject.seedLinkTarget = { "/seed/\($0)" }
            return subject
        }

        for id in ["C09", "C25", "C42"] {
            let check = try check(id)
            #expect(await check.run(subject) == .passed, "\(id)")
            #expect(await check.run(refusing()).isFailed, "\(id) without the declaration")
            #expect(await check.run(declared(refusing())) == .passed, "\(id)")
            #expect(await check.run(declared(subject)).isFailed, "\(id) of a server that makes links")
        }
        let leaving = refusing { base, path in try await base.writeFile(path, Data()) }
        for id in ["C25", "C42"] {
            #expect(await (try check(id)).run(declared(leaving)).isFailed, "\(id)")
        }
    }

    // MARK: - Interrupted writes

    /// The in-memory file system as it stands passes these checks too, as the s3 subject.
    @Test(arguments: UploadFault.allCases)
    func aBackendThatMistakesOneUploadForAnotherFails(_ fault: UploadFault) async throws {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.sinkPublishesAtomically = true
        let subject = try await InMemorySubjects.fresh(name: "uploads", capabilities: capabilities)
        let broken = InMemorySubjects.wrapping(subject) { base in
            var fileSystem = ForwardingFileSystem(base)
            fault.apply(to: &fileSystem)
            return fileSystem
        }

        for id in fault.checkIDs {
            let honest = await (try check(id)).run(subject)
            #expect(honest == .passed, "\(id)")
            let outcome = await (try check(id)).run(broken)
            #expect(outcome.isFailed, "\(id): \(outcome)")
        }
    }

    // MARK: - Subject options

    /// The in-memory subjects have nothing to connect to, so C46 would otherwise never run.
    @Test(arguments: [
        ConnectCase(unresolvable: .hostNotFound("nowhere.invalid"), closed: .connectionRefused, passes: true),
        ConnectCase(unresolvable: nil, closed: .connectionRefused, passes: false),
        ConnectCase(unresolvable: .hostNotFound("nowhere.invalid"), closed: nil, passes: false),
        ConnectCase(unresolvable: .connectionLost, closed: .connectionRefused, passes: false),
        ConnectCase(unresolvable: .connectionRefused, closed: .connectionRefused, passes: false),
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

    @Test func companionFiles() async throws {
        let companion = TreeNode("._size-1", .file(size: 1, seed: 0))
        var subject = try await InMemorySubjects.fresh(
            name: "companions", capabilities: .inMemoryDefault,
            nodes: SeedTree.nodes(symlinks: true) + [companion])
        let c03 = try check("C03")

        let undeclared = await c03.run(subject)
        #expect(undeclared.isFailed, "\(undeclared)")

        subject.isCompanion = { $0.name.display.hasPrefix("._") }
        let declared = await c03.run(subject)
        #expect(declared == .passed)

        subject.isCompanion = { $0.name.display.hasPrefix("._other") }
        let other = await c03.run(subject)
        #expect(other.isFailed, "\(other)")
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

    /// A rename that replaces by removing the target first. In between it waits until a read of the target has been
    /// attempted, so that a concurrent reader is sure to find it missing. A target that was
    /// never read has no such reader.
    private static func renameInTwoSteps(_ fileSystem: inout ForwardingFileSystem) {
        let waiting = ReadSignal()
        fileSystem.openReadOverride = { base, path, offset in
            // Taken before the read: only a read that began after the removal counts.
            let signal = waiting.opened(path)
            defer { signal?.yield() }
            return try await base.openRead(path, offset: offset)
        }
        fileSystem.renameOverride = { base, from, to, overwrite in
            guard overwrite else { return try await base.rename(from, to: to, overwrite: false) }
            try await base.remove(to)
            guard waiting.wasOpened(to) else { return try await base.rename(from, to: to, overwrite: true) }
            let (read, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            waiting.set(to, continuation)
            // The deadline is for a rename that nobody reads alongside any more.
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { continuation.finish() }
            for await _ in read { break }
            waiting.set(to, nil)
            try await base.rename(from, to: to, overwrite: true)
        }
    }

    private final class ReadSignal: Sendable {
        private struct State {
            var opened: Set<VFSPath> = []
            var signals: [VFSPath: AsyncStream<Void>.Continuation] = [:]
        }

        private let state = Mutex(State())

        /// Notes the read, and returns the signal of a rename that waits for one.
        func opened(_ path: VFSPath) -> AsyncStream<Void>.Continuation? {
            state.withLock {
                $0.opened.insert(path)
                return $0.signals[path]
            }
        }
        func wasOpened(_ path: VFSPath) -> Bool { state.withLock { $0.opened.contains(path) } }
        func set(_ path: VFSPath, _ signal: AsyncStream<Void>.Continuation?) {
            state.withLock { $0.signals[path] = signal }
        }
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

/// A wrong way to handle the upload ids of interrupted writes.
enum UploadFault: CaseIterable, Sendable {
    /// Continues another upload than the one that is asked for, and reports the one that was asked for.
    case mixesUpTwoUploads
    case ignoresTheIDWhenWriting
    case ignoresTheIDWhenAsked
    case namesNoUpload
    case acceptsAWrongOffset
    /// `.truncate` without an id drops every upload of the path.
    case dropsEveryUploadWithoutAnID

    /// The checks that must notice.
    var checkIDs: [String] {
        switch self {
        case .mixesUpTwoUploads, .ignoresTheIDWhenWriting, .ignoresTheIDWhenAsked, .dropsEveryUploadWithoutAnID: ["C44"]
        case .namesNoUpload: ["C17", "C44"]
        case .acceptsAWrongOffset: ["C17"]
        }
    }

    func apply(to fileSystem: inout ForwardingFileSystem) {
        switch self {
        case .mixesUpTwoUploads:
            let made = Recorder<String>()
            fileSystem.openWriteOverride = { base, path, options in
                var options = options
                let asked = options.uploadID
                // Only for a named upload, so that the check notices the mix-up itself.
                if case .resume = options.mode, asked != nil, let other = made.values.first(where: { $0 != asked }) {
                    options.uploadID = other
                }
                return NamedSink(base: try await base.openWrite(path, options: options)) { id in
                    if asked == nil, let id { made.append(id) }
                    return asked ?? id
                }
            }
        case .ignoresTheIDWhenWriting:
            fileSystem.openWriteOverride = { base, path, options in
                var options = options
                options.uploadID = nil
                return try await base.openWrite(path, options: options)
            }
        case .ignoresTheIDWhenAsked:
            // Answers about the newest upload that there is.
            let made = Recorder<String>()
            fileSystem.openWriteOverride = { base, path, options in
                NamedSink(base: try await base.openWrite(path, options: options)) { id in
                    if let id { made.append(id) }
                    return id
                }
            }
            fileSystem.uploadOffsetOverride = { base, path, _ in
                for id in made.values.reversed() {
                    if let held = try await base.resumableWriteOffset(path, uploadID: id) { return held }
                }
                return nil
            }
        case .namesNoUpload:
            fileSystem.openWriteOverride = { base, path, options in
                NamedSink(base: try await base.openWrite(path, options: options)) { _ in nil }
            }
        case .acceptsAWrongOffset:
            fileSystem.openWriteOverride = { base, path, options in
                var options = options
                if case .resume = options.mode, let id = options.uploadID,
                    let held = try await base.resumableWriteOffset(path, uploadID: id)
                {
                    options.mode = .resume(at: held)
                }
                return try await base.openWrite(path, options: options)
            }
        case .dropsEveryUploadWithoutAnID:
            let made = Recorder<String>()
            fileSystem.openWriteOverride = { base, path, options in
                if options.mode == .truncate, options.uploadID == nil {
                    // The base drops an upload only by its id, and leaves the ids of other paths alone.
                    for id in made.values {
                        let named = WriteOptions(mode: .truncate, uploadID: id)
                        await (try await base.openWrite(path, options: named)).abort()
                    }
                }
                return NamedSink(base: try await base.openWrite(path, options: options)) { id in
                    if let id { made.append(id) }
                    return id
                }
            }
        }
    }
}

/// Passes everything on, but the upload id is what `name` makes of the one of `base`.
private struct NamedSink: ByteSink {
    let base: any ByteSink
    let name: @Sendable (String?) -> String?

    func write(_ data: Data) async throws { try await base.write(data) }
    func finish() async throws { try await base.finish() }
    func abort() async { await base.abort() }
    var leavesGap: Bool { get async { await base.leavesGap } }
    var uploadID: String? { get async { name(await base.uploadID) } }
}

struct ConnectCase: Sendable {
    /// What connecting throws; `nil` when it returns normally.
    let unresolvable, closed: VFSError?
    let passes: Bool
}

extension ConformanceOutcome {
    fileprivate var isFailed: Bool { if case .failed = self { true } else { false } }
}
