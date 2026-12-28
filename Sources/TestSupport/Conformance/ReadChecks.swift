import Foundation
import VFS

/// Checks that need no write access. They use the seed tree, so they also run on a read-only file system.
extension Conformance {
    static let readChecks: [ConformanceCheck] = [
        ConformanceCheck(id: "C01", behaviour: "id and capabilities are stable", runsReadOnly: true, body: c01),
        ConformanceCheck(id: "C02", behaviour: "list of an empty directory", runsReadOnly: true, body: c02),
        ConformanceCheck(id: "C03", behaviour: "list yields exactly the entries", runsReadOnly: true, body: c03),
        ConformanceCheck(id: "C04", behaviour: "list of 5,000 files in batches", runsReadOnly: true, body: c04),
        ConformanceCheck(id: "C05", behaviour: "list of a missing path or a file", runsReadOnly: true, body: c05),
        ConformanceCheck(id: "C06", behaviour: "cancelling list", runsReadOnly: true, body: c06),
        ConformanceCheck(id: "C07", behaviour: "stat agrees with list", runsReadOnly: true, body: c07),
        ConformanceCheck(id: "C08", behaviour: "stat of a missing path and of the root", runsReadOnly: true, body: c08),
        ConformanceCheck(id: "C09", behaviour: "stat of symlinks", runsReadOnly: true, body: c09),
        ConformanceCheck(id: "C10", behaviour: "openRead returns the exact bytes", runsReadOnly: true, body: c10),
        ConformanceCheck(id: "C11", behaviour: "read(upTo:) and its end", runsReadOnly: true, body: c11),
        ConformanceCheck(id: "C12", behaviour: "openRead at an offset", runsReadOnly: true, body: c12),
        ConformanceCheck(
            id: "C13", behaviour: "openRead of a missing path or a directory", runsReadOnly: true, body: c13),
        ConformanceCheck(id: "C14", behaviour: "close of a partly read source", runsReadOnly: true, body: c14),
        ConformanceCheck(id: "C31", behaviour: "timestamps and their precision", runsReadOnly: true, body: c31),
        ConformanceCheck(id: "C35", behaviour: "permission errors", runsReadOnly: true, body: c35),
        ConformanceCheck(id: "C38", behaviour: "typed errors and isRetryable", runsReadOnly: true, body: c38),
        ConformanceCheck(id: "C39", behaviour: "hidden files", runsReadOnly: true, body: c39),
        ConformanceCheck(id: "C46", behaviour: "connect-time errors", runsReadOnly: true, body: c46),
    ]

    @Sendable private static func c01(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        for _ in 0..<2 {
            try context.require(
                fileSystem.id == context.subject.id, "id is \(fileSystem.id), not \(context.subject.id)")
        }
        var paths = [context.subject.scratch]
        if context.subject.isRemote {
            paths += [.root, try context.subject.scratch.appending(SeedTree.missing)]
        }
        for path in paths {
            let answer = try await fileSystem.capabilities(at: path)
            try context.require(
                answer == context.capabilities, "capabilities(at: \(text(path))) changed to \(answer)")
        }
    }

    @Sendable private static func c02(_ context: ConformanceContext) async throws {
        let entries = try await list(context, context.seed(SeedTree.emptyDirectory)).joined()
        try context.require(entries.isEmpty, "the empty directory has \(entries.map(\.name.display))")
    }

    @Sendable private static func c03(_ context: ConformanceContext) async throws {
        let entries = try await list(context, context.subject.seed).flatMap { $0 }
        let nodes = SeedTree.nodes(symlinks: context.capabilities.symlinks)
        try requireNames(context, entries, nodes.map(\.name))
        for node in nodes {
            let expected: Entry.Kind =
                switch node.content {
                case .file: .file
                case .directory: .directory
                case .symlink: .symlink
                }
            let kind = entries.first { $0.name == node.name }?.kind
            try context.require(kind == expected, "\(node.name.display) is \(String(describing: kind))")
        }
    }

    /// That the first batch arrives before the last entry has been read from the server cannot be seen through
    /// `FileSystem`. More than one batch is what can be checked here.
    @Sendable private static func c04(_ context: ConformanceContext) async throws {
        let batches = try await list(context, context.seed(SeedTree.manyDirectory)).filter { !$0.isEmpty }
        try requireNames(context, batches.flatMap { $0 }, SeedTree.manyNames)
        try context.require(batches.count > 1, "all entries came in one batch")
    }

    @Sendable private static func c05(_ context: ConformanceContext) async throws {
        try await context.expect("list of a missing path", \.isNotFound) {
            _ = try await list(context, context.seed(SeedTree.missing))
        }
        try await context.expect("list of a file", \.isNotADirectory) {
            _ = try await list(context, context.seed(SeedTree.mediumFile.name))
        }
    }

    /// `AsyncThrowingStream` itself ends the iteration of a cancelled task, so a backend can only fail the last step.
    @Sendable private static func c06(_ context: ConformanceContext) async throws {
        let directory = try context.seed(SeedTree.manyDirectory)
        let elapsed = try await context.within(.seconds(60), "a cancelled list") {
            var batches = context.fileSystem.list(directory).makeAsyncIterator()
            try context.require(try await batches.next() != nil, "list ended before the first batch")
            withUnsafeCurrentTask { $0?.cancel() }
            let start = ContinuousClock.now
            do {
                while try await batches.next() != nil {}
            } catch is CancellationError {
            } catch VFSError.cancelled {
            }
            return start.duration(to: .now)
        }
        try context.require(elapsed < .seconds(1), "list ended \(elapsed) after it was cancelled")
        try await requireUsable(context)
    }

    @Sendable private static func c07(_ context: ConformanceContext) async throws {
        let files = try await list(context, context.subject.seed).joined().filter { $0.kind == .file }
        try context.require(!files.isEmpty, "the seed directory lists no files")
        for listed in files {
            let entry = try await context.fileSystem.stat(context.seed(listed.name), followSymlinks: false)
            try context.require(
                entry.name == listed.name && entry.kind == listed.kind && entry.size == listed.size
                    && entry.modified == listed.modified,
                "stat returned \(entry), list returned \(listed)")
        }
    }

    @Sendable private static func c08(_ context: ConformanceContext) async throws {
        for follow in [false, true] {
            try await context.expect("stat of a missing path, followSymlinks \(follow)", \.isNotFound) {
                _ = try await context.fileSystem.stat(context.seed(SeedTree.missing), followSymlinks: follow)
            }
            let kind = try await context.fileSystem.stat(.root, followSymlinks: follow).kind
            try context.require(kind == .directory, "the root is a \(kind)")
        }
    }

    @Sendable private static func c09(_ context: ConformanceContext) async throws {
        guard context.capabilities.symlinks else { try context.skip("no symlinks") }
        let fileSystem = context.fileSystem
        for link in [SeedTree.goodLink, SeedTree.danglingLink, SeedTree.loopingLink] {
            let entry = try await fileSystem.stat(context.seed(link.name), followSymlinks: false)
            try context.require(
                entry.kind == .symlink && entry.symlinkTarget == link.target,
                "\(link.name) is a \(entry.kind) to \(entry.symlinkTarget ?? "nothing")")
        }
        let target = try await fileSystem.stat(context.seed(SeedTree.goodLink.name), followSymlinks: true)
        try context.require(
            target.kind == .file && target.size == 1, "\(SeedTree.goodLink.name) was not followed: \(target)")
        try await context.expect("following a dangling link", \.isNotFound) {
            _ = try await fileSystem.stat(context.seed(SeedTree.danglingLink.name), followSymlinks: true)
        }
        let anyError: @Sendable (VFSError) -> Bool = { _ in true }
        try await context.expect("following a link loop", anyError) {
            let path = try context.seed(SeedTree.loopingLink.name)
            _ = try await context.within(.seconds(10), "following a link loop") {
                try await fileSystem.stat(path, followSymlinks: true)
            }
        }
    }

    @Sendable private static func c10(_ context: ConformanceContext) async throws {
        for file in SeedTree.sizedFiles {
            // Compares the bytes themselves, which says more than their SHA-256.
            let data = try await read(context, context.seed(file.name), limit: file.size)
            try context.require(data == file.content, "\(file.name.display) was read as \(data.count) other bytes")
        }
    }

    @Sendable private static func c11(_ context: ConformanceContext) async throws {
        for (file, count) in [
            (SeedTree.mediumFile, 10_000), (SeedTree.sizedFiles[1], 10), (SeedTree.sizedFiles[0], 10),
        ] {
            let path = try context.seed(file.name)
            try await withSource(context, path) { source in
                var total = 0
                while let data = try await source.read(upTo: count) {
                    try context.require(!data.isEmpty, "read returned empty Data after \(total) bytes")
                    try context.require(data.count <= count, "read(upTo: \(count)) returned \(data.count) bytes")
                    total += data.count
                    try context.require(total <= file.size, "read returned more than the file has")
                }
                try context.require(total == file.size, "read ended after \(total) of \(file.size) bytes")
                for _ in 0..<2 {
                    let after = try await source.read(upTo: count)
                    try context.require(after == nil, "read after the end returned \(after?.count ?? 0) bytes")
                }
            }
        }
    }

    @Sendable private static func c12(_ context: ConformanceContext) async throws {
        let file = SeedTree.mediumFile
        let path = try context.seed(file.name)
        guard context.capabilities.resumeRead else {
            return try await context.expectUnsupported("openRead at offset 1") {
                await (try context.fileSystem.openRead(path, offset: 1)).close()
            }
        }
        let content = file.content
        for offset in [1, file.size - 1, file.size] {
            let rest = try await read(context, path, offset: offset, limit: file.size)
            try context.require(
                rest == content.dropFirst(Int(offset)),
                "openRead at \(offset) returned \(rest.count) bytes that are not the rest of the file")
        }
    }

    @Sendable private static func c13(_ context: ConformanceContext) async throws {
        try await context.expect("openRead of a missing path", \.isNotFound) {
            await (try context.fileSystem.openRead(context.seed(SeedTree.missing), offset: 0)).close()
        }
        try await context.expect("openRead of a directory", \.isADirectory) {
            await (try context.fileSystem.openRead(context.seed(SeedTree.emptyDirectory), offset: 0)).close()
        }
    }

    @Sendable private static func c14(_ context: ConformanceContext) async throws {
        let source = try await context.fileSystem.openRead(context.seed(SeedTree.largeFile.name), offset: 0)
        do {
            try context.require(try await source.read(upTo: 1000) != nil, "the large file is empty")
        } catch {
            await source.close()
            throw error
        }
        try await context.within(.seconds(1), "close of a partly read source") { await source.close() }
        try await requireUsable(context)
    }

    @Sendable private static func c31(_ context: ConformanceContext) async throws {
        for entry in try await list(context, context.subject.seed).joined() where entry.kind == .file {
            _ = try modified(context, entry)
        }
        // A read-only file system has no file that was written now.
        if context.capabilities.readOnly { return }

        let path = try await context.directory().appending("now")
        try await context.fileSystem.writeFile(path, Data("now".utf8))
        let time = try modified(context, await context.fileSystem.stat(path, followSymlinks: false))
        let coarseness: Double =
            switch time.precision {
            case .nanosecond, .second: 0
            case .minute: 60
            case .day: 86_400
            }
        let difference = Double(time.seconds) - Date().timeIntervalSince1970
        try context.require(
            abs(difference) <= 120 + coarseness, "a file written now is \(difference) s from the test clock")
    }

    /// The time, which must not hold more than its precision says.
    private static func modified(_ context: ConformanceContext, _ entry: Entry) throws -> Timestamp {
        try context.require(entry.modified != nil, "\(entry.name.display) has no modification time")
        let time = entry.modified!
        let isPrecise =
            switch time.precision {
            case .nanosecond: true
            case .second: time.nanoseconds == 0
            // A day can begin at any whole minute of UTC, because the server's zone may be unknown.
            case .minute, .day: time.nanoseconds == 0 && time.seconds % 60 == 0
            }
        try context.require(isPrecise, "\(entry.name.display) has a time finer than its precision: \(time)")
        return time
    }

    @Sendable private static func c35(_ context: ConformanceContext) async throws {
        let subject = context.subject
        if subject.deniedFile == nil, subject.deniedDirectory == nil { try context.skip("no permissions") }
        if let file = subject.deniedFile {
            try await context.expect("reading a denied file", \.isPermissionDenied) {
                _ = try await read(context, file, limit: .max)
            }
        }
        if let directory = subject.deniedDirectory {
            try await context.expect("listing a denied directory", \.isPermissionDenied) {
                _ = try await list(context, directory)
            }
        }
    }

    /// `ConformanceContext.expect` refuses `.other` in every check. This one adds the table of `isRetryable` and the
    /// errors that can be provoked without writing.
    @Sendable private static func c38(_ context: ConformanceContext) async throws {
        let retryable: [VFSError] = [.connectionLost, .timedOut, .serverBusy]
        let final: [VFSError] = [
            .notFound(.root), .alreadyExists(.root), .permissionDenied(.root), .notADirectory(.root),
            .isADirectory(.root), .directoryNotEmpty(.root), .insufficientSpace, .quotaExceeded, .nameInvalid(""),
            .readOnly, .unsupported(operation: ""), .authenticationFailed(reason: ""), .hostKeyRejected,
            .certificateRejected(reason: ""), .hostNotFound(""), .connectionRefused, .cancelled,
            .protocolViolation(detail: ""), .other(domain: "", code: 0, message: ""),
        ]
        for error in retryable { try context.require(error.isRetryable, "\(error) is not retryable") }
        for error in final { try context.require(!error.isRetryable, "\(error) is retryable") }

        let isFinal: @Sendable (VFSError) -> Bool = { !$0.isRetryable }
        let fileSystem = context.fileSystem
        let missing = try context.seed(SeedTree.missing)
        let directory = try context.seed(SeedTree.emptyDirectory)
        let file = try context.seed(SeedTree.mediumFile.name)
        try await context.expect("stat of a missing path", isFinal) {
            _ = try await fileSystem.stat(missing, followSymlinks: true)
        }
        try await context.expect("list of a missing path", isFinal) { _ = try await list(context, missing) }
        try await context.expect("list of a file", isFinal) { _ = try await list(context, file) }
        for path in [missing, directory] {
            try await context.expect("openRead of \(text(path))", isFinal) {
                await (try fileSystem.openRead(path, offset: 0)).close()
            }
        }
    }

    @Sendable private static func c39(_ context: ConformanceContext) async throws {
        let name = SeedTree.hiddenFile.name
        let listed = try await list(context, context.subject.seed).joined().first { $0.name == name }
        try context.require(listed != nil, "\(name.display) is not listed")
        try context.require(listed?.isHidden == true, "\(name.display) is listed with isHidden false")
        let entry = try await context.fileSystem.stat(context.seed(name), followSymlinks: false)
        try context.require(entry.isHidden, "stat of \(name.display) has isHidden false")
    }

    @Sendable private static func c46(_ context: ConformanceContext) async throws {
        guard let errors = context.subject.connectErrors else { try context.skip("nothing to connect to") }
        try await context.expect(
            "connecting to an unresolvable host", { $0.isHostNotFound && !$0.isRetryable },
            from: errors.unresolvableHost)
        try await context.expect(
            "connecting to a closed port", { $0 == .connectionRefused && !$0.isRetryable }, from: errors.closedPort)
    }

    // MARK: - Helpers

    private static func list(_ context: ConformanceContext, _ directory: VFSPath) async throws -> [[Entry]] {
        var batches: [[Entry]] = []
        for try await batch in context.fileSystem.list(directory) { batches.append(batch) }
        return batches
    }

    /// Exactly these names, each once, in any order.
    private static func requireNames(_ context: ConformanceContext, _ entries: [Entry], _ names: [FileName]) throws {
        let listed = Set(entries.map(\.name))
        try context.require(listed.count == entries.count, "list has duplicates")
        let missing = Set(names).subtracting(listed)
        let extra = listed.subtracting(names)
        try context.require(
            missing.isEmpty && extra.isEmpty,
            "list lacks \(missing.count) entries \(missing.prefix(5).map(\.display)) and has \(extra.count) extra "
                + "entries \(extra.prefix(5).map(\.display))")
    }

    private static func withSource(
        _ context: ConformanceContext, _ path: VFSPath, offset: UInt64 = 0,
        _ body: (any ByteSource) async throws -> Void
    ) async throws {
        let source = try await context.fileSystem.openRead(path, offset: offset)
        do {
            try await body(source)
        } catch {
            await source.close()
            throw error
        }
        await source.close()
    }

    /// The bytes from the offset to the end. Unlike `readAll`, it also ends when the source never does.
    private static func read(_ context: ConformanceContext, _ path: VFSPath, offset: UInt64 = 0, limit: UInt64)
        async throws -> Data
    {
        var result = Data()
        try await withSource(context, path, offset: offset) { source in
            while let data = try await source.read(upTo: 1 << 20) {
                try context.require(!data.isEmpty, "read returned empty Data after \(result.count) bytes")
                result.append(data)
                try context.require(result.count <= limit, "read returned more than the \(limit) bytes of the file")
            }
        }
        return result
    }

    private static func requireUsable(_ context: ConformanceContext) async throws {
        let seed = context.subject.seed
        let kind = try await context.within(.seconds(10), "the next call on the session") {
            try await context.fileSystem.stat(seed, followSymlinks: true).kind
        }
        try context.require(kind == .directory, "the seed directory is a \(kind)")
    }

    private static func text(_ path: VFSPath) -> String {
        "/" + path.components.map(\.display).joined(separator: "/")
    }
}

extension ConformanceContext {
    func seed(_ name: String) throws -> VFSPath { try subject.seed.appending(name) }
    func seed(_ name: FileName) throws -> VFSPath { try subject.seed.appending(name) }
}
