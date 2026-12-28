import Foundation
import Testing
import VFS

public enum Conformance {
    /// Every check of the table in `testing.md` section 4.2, sorted by ID.
    public static let checks: [ConformanceCheck] = (readChecks + writeChecks + namespaceChecks).sorted { $0.id < $1.id }
}

public enum ConformanceOutcome: Sendable, Equatable {
    case passed
    case skipped(String)
    case failed(String)
}

public struct ConformanceCheck: Sendable, CustomTestStringConvertible {
    public let id: String  // "C26"
    public let behaviour: String
    /// When false, C34 replaces this check on a read-only file system.
    let runsReadOnly: Bool
    let body: @Sendable (ConformanceContext) async throws -> Void

    public var testDescription: String { id }

    public func run(_ subject: ConformanceSubject) async -> ConformanceOutcome {
        let context: ConformanceContext
        do {
            let fileSystem = try await subject.connect()
            context = ConformanceContext(
                subject: subject, fileSystem: fileSystem,
                capabilities: try await fileSystem.capabilities(at: subject.scratch))
        } catch {
            return failed(subject, error)
        }
        if context.capabilities.readOnly, !runsReadOnly {
            return .skipped("the file system is read-only, so C34 replaces this check")
        }
        let outcome: ConformanceOutcome
        do {
            try await body(context)
            outcome = .passed
        } catch let skip as ConformanceSkip {
            outcome = .skipped(skip.reason)
        } catch {
            outcome = failed(subject, error)
        }
        await context.removeDirectories()
        return outcome
    }

    /// Runs and records an Issue that starts with the check ID when it failed.
    @discardableResult
    public func verify(_ subject: ConformanceSubject, sourceLocation: SourceLocation = #_sourceLocation) async
        -> ConformanceOutcome
    {
        let outcome = await run(subject)
        if case .failed(let message) = outcome {
            Issue.record(Comment(rawValue: message), sourceLocation: sourceLocation)
        }
        return outcome
    }

    private func failed(_ subject: ConformanceSubject, _ error: any Error) -> ConformanceOutcome {
        .failed("\(id) on \(subject.name): \(error) [\(behaviour)]")
    }
}

private struct ConformanceSkip: Error {
    let reason: String
}

private struct ConformanceFailure: Error, CustomStringConvertible {
    let description: String
}

/// What a check works with.
struct ConformanceContext: Sendable {
    private actor Directories {
        private(set) var paths: [VFSPath] = []

        func add(_ path: VFSPath) { paths.append(path) }
    }

    let subject: ConformanceSubject
    let fileSystem: any FileSystem
    let capabilities: Capabilities  // of the scratch directory
    private let directories = Directories()

    init(subject: ConformanceSubject, fileSystem: any FileSystem, capabilities: Capabilities) {
        self.subject = subject
        self.fileSystem = fileSystem
        self.capabilities = capabilities
    }

    /// A new empty directory under scratch, removed after the check.
    func directory() async throws -> VFSPath {
        let path = try subject.scratch.appending("conformance-\(UUID().uuidString)")
        try await fileSystem.createDirectory(path)
        await directories.add(path)
        return path
    }

    /// Best effort: a backend that fails here fails the checks of `remove` and `list`, and must not fail all others.
    /// The limit is for a check that left a call hanging on the session.
    fileprivate func removeDirectories() async {
        let fileSystem = fileSystem
        for path in await directories.paths {
            try? await within(.seconds(60), "removing \(path)") { try await fileSystem.removeTree(path) }
        }
    }

    func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw ConformanceFailure(description: message()) }
    }

    func skip(_ reason: String) throws -> Never {
        throw ConformanceSkip(reason: reason)
    }

    /// The operation must throw a VFSError that matches; any other error, `.other` and success all fail the check.
    func expect(
        _ what: String, _ matches: @Sendable (VFSError) -> Bool, from operation: @Sendable () async throws -> Void
    ) async throws {
        do {
            try await operation()
        } catch let failure as ConformanceFailure {
            throw failure
        } catch let error as VFSError {
            if case .other = error { throw ConformanceFailure(description: "\(what) failed with the untyped \(error)") }
            try require(matches(error), "\(what) failed with the wrong error: \(error)")
            return
        } catch {
            throw ConformanceFailure(description: "\(what) failed with \(error), which is not a VFSError")
        }
        throw ConformanceFailure(description: "\(what) succeeded but must fail")
    }

    func expectUnsupported(_ what: String, from operation: @Sendable () async throws -> Void) async throws {
        try await expect(what, \.isUnsupported, from: operation)
    }

    /// Fails the check when the operation has not returned in time, also when it ignores cancellation (so not a task
    /// group, which would wait for it).
    func within<T: Sendable>(
        _ limit: Duration, _ what: String, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        // The first of the two tasks to finish the stream decides.
        let (results, continuation) = AsyncThrowingStream<T, any Error>.makeStream()
        let work = Task {
            do {
                continuation.yield(try await operation())
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task {
            try await Task.sleep(for: limit)
            continuation.finish(throwing: ConformanceFailure(description: "\(what) did not return within \(limit)"))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        for try await result in results { return result }
        throw CancellationError()  // the check itself was cancelled
    }
}

/// Matchers for `ConformanceContext.expect`.
extension VFSError {
    var isNotFound: Bool { if case .notFound = self { true } else { false } }
    var isAlreadyExists: Bool { if case .alreadyExists = self { true } else { false } }
    var isPermissionDenied: Bool { if case .permissionDenied = self { true } else { false } }
    var isNotADirectory: Bool { if case .notADirectory = self { true } else { false } }
    var isADirectory: Bool { if case .isADirectory = self { true } else { false } }
    var isDirectoryNotEmpty: Bool { if case .directoryNotEmpty = self { true } else { false } }
    var isNameInvalid: Bool { if case .nameInvalid = self { true } else { false } }
    var isUnsupported: Bool { if case .unsupported = self { true } else { false } }
    var isHostNotFound: Bool { if case .hostNotFound = self { true } else { false } }
}
