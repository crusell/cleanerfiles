import Diagnostics
import Foundation
import SSHTransport
import VFS

/// Legacy SCP mode (protocols.md section 5): every operation is one shell command or one `scp` on an exec channel of
/// its own, and a session runs one at a time. Every command is made by `ShellCommand`, so a name never becomes part of
/// a command.
package final class SCPFileSystem: FileSystem {
    package let id: FileSystemID
    /// What the probe of this session found. Each session probes again, because the login shell can change.
    package let probe: ServerProbe
    private let runner: CommandRunner
    private let log: Log
    private let now: @Sendable () -> Date

    /// Runs the probe on `provider`. Throws `unsupported` for a server without a POSIX shell or without `scp`.
    package static func open(
        id: FileSystemID, on provider: any SSHChannelProvider, log: Log = Log(.scpBackend),
        limits: SCPTimeLimits = SCPTimeLimits(), now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> SCPFileSystem {
        let runner = CommandRunner(provider: provider, limits: limits)
        var output = Data()
        let ending = try await runner.stream(ShellCommand.probe(), path: .root) { bytes in
            // `ServerProbe` refuses what is longer; more is not kept.
            if output.count <= CommandRunner.outputLimit { output += bytes }
        }
        // A shell that did not run the script printed no marker: whatever its status says, it is not `sh`.
        if !ending.hasStarted, !(ending.status == 255 && ending.errorText.isEmpty) {
            throw VFSError.unsupported(operation: "POSIX shell")
        }
        try runner.check(ending, path: .root, name: "sh")
        let probe = try ServerProbe(output: output, fixedString: ShellCommand.probeString)
        return SCPFileSystem(id: id, probe: probe, runner: runner, log: log, now: now)
    }

    init(
        id: FileSystemID, probe: ServerProbe, runner: CommandRunner, log: Log,
        now: @escaping @Sendable () -> Date
    ) {
        self.id = id
        self.probe = probe
        self.runner = runner
        self.log = log
        self.now = now
    }

    /// protocols.md section 10, column Legacy SCP.
    package static func capabilities(hasFreeSpace: Bool) -> Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: false, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
            setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: true, trash: false,
            freeSpace: hasFreeSpace, maxConcurrentOperations: 1, readOnly: false, limited: true)
    }

    package func capabilities(at path: VFSPath) -> Capabilities {
        Self.capabilities(hasFreeSpace: probe.hasFreeSpace)
    }

    /// The UTF-8 bytes of the NFC form (protocols.md section 5.3). A control character could not get into a command.
    package func makeName(_ display: String) throws -> FileName {
        let name = FileName(raw: Data(display.precomposedStringWithCanonicalMapping.utf8))
        guard name.isPathComponent else { throw VFSError.nameInvalid(display) }
        try ShellOperand.check(name.raw, name: display)
        return name
    }

    // MARK: - Listing

    package func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await list(directory) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// In batches of 1,000 (protocols.md section 5.3).
    private func list(_ directory: VFSPath, yield: ([Entry]) -> Void) async throws {
        let variant = probe.listing
        var parser = ShellListingParser(variant, now: now())
        var batch: [Entry] = []
        // The names of the second pass (BusyBox) must not repeat those of the first (`Entry.id`).
        var names = Set<FileName>()
        func add(_ entries: [Entry]) {
            for entry in entries {
                names.insert(entry.name)
                batch.append(entry)
                if batch.count == 1_000 {
                    yield(batch)
                    batch = []
                }
            }
        }
        let listing = try ShellCommand.list(directory, as: variant)
        let ending = try await runner.stream(listing, path: directory, limit: runner.limits.dataStall) {
            add(try parser.parse($0))
        }
        // `ls` also ends with 1 after a good listing that lacks an entry which vanished or cannot be read. A folder that
        // it could not read at all has no line that parses, not even its own (protocols.md section 5.5).
        if ending.status == 1, ending.hasEnded, parser.parsedLines > 0 {
            log.warning("A listing may be incomplete: ls ended with status 1")
        } else {
            try runner.check(ending, path: directory, name: "ls")
        }
        let (entries, recovery) = try parser.finish()
        add(entries)
        var unsafeNames = parser.unsafeNames
        if var recovery {
            let again = try ShellCommand.recoverNames(in: directory)
            let ending = try await runner.stream(again, path: directory, limit: runner.limits.dataStall) {
                try recovery.parse($0)
            }
            let result = recovery.finish(succeeded: ending.status == 0 && ending.hasEnded)
            add(result.entries.filter { !names.contains($0.name) })
            unsafeNames += result.unsafeNames
            if result.isIncomplete { log.warning("A BusyBox listing may lack entries or show uncertain names") }
        }
        if unsafeNames > 0 {
            log.warning(
                "\(.public(String(unsafeNames))) entries were left out because their names could lead elsewhere")
        }
        if parser.skippedLines > 0 {
            log.info("\(.public(String(parser.skippedLines))) lines of a listing did not parse")
        }
        if !batch.isEmpty { yield(batch) }
    }

    package func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        let output = try await runner.run(
            ShellCommand.stat(path, as: probe.listing, followSymlinks: followSymlinks), path: path, name: "ls")
        let text = output.prefix { $0 != UInt8(ascii: "\n") }
        guard var line = ShellListingLine(ArraySlice(text), ShellListingLine.Format(probe.listing, now: now())) else {
            throw VFSError.protocolViolation(detail: "unknown format of a shell listing")
        }
        // BSD and macOS `ls -L` show a dangling link as a link.
        if followSymlinks, line.kind == .symlink { throw VFSError.notFound(path) }
        // `ls -d` shows the path as it was given.
        line.name = Array(path.components.last?.raw ?? Data("/".utf8))
        // BusyBox prints `?` for a byte outside printable ASCII. A wrong target would be copied, and a move would take
        // it for the right one; with none the engine says that the target is unknown.
        if probe.listing == .busybox, line.kind == .symlink, line.target.contains(UInt8(ascii: "?")) {
            line.target = await target(of: path)
        }
        return line.entry()
    }

    /// Empty if `readlink` fails.
    private func target(of link: VFSPath) async -> [UInt8] {
        guard let output = try? await runner.run(ShellCommand.readLink(link), path: link, name: "readlink"),
            output.last == UInt8(ascii: "\n")
        else {
            log.warning("The target of a link could not be read")
            return []
        }
        return Array(output.dropLast())
    }

    // MARK: - Files

    package func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        guard offset == 0 else { throw VFSError.unsupported(operation: "resume") }
        let command = try ShellCommand.download(path)
        let channel = try await runner.provider.openExec(Array(command.bytes))
        return try await SCPDownload.start(
            path, on: channel, startMarker: command.startMarker, limits: runner.limits)
    }

    package func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        if case .resume = options.mode { throw VFSError.unsupported(operation: "resume") }
        let header = try SCPUploadHeader(options)
        let command = try ShellCommand.upload(
            to: path, overwrite: options.mode != .create, settingPermissions: options.permissions != nil)
        let channel = try await runner.provider.openExec(Array(command.bytes))
        let upload = try await SCPUpload.start(
            header, to: path, on: channel, startMarker: command.startMarker, limits: runner.limits)
        return SCPFileSink(upload: upload, path: path, fileSystem: self)
    }

    // MARK: - Changes

    package func createDirectory(_ path: VFSPath) async throws {
        _ = try await runner.run(ShellCommand.createDirectory(path), path: path, name: "mkdir")
    }

    /// A missing path is `notFound`: the script checks before `rm -f`.
    package func remove(_ path: VFSPath) async throws {
        _ = try await runner.run(ShellCommand.remove(path), path: path, name: "rm")
    }

    /// Removes what an aborted upload left, in a task of its own, because the engine calls `abort()` in the task that it
    /// has cancelled. Waits for the end of it, but not for long once the caller is cancelled: then the removal goes on,
    /// until its own limits end it. After a failure the engine tries again, and must find it done.
    func removeLeftover(_ path: VFSPath) async {
        let removal = Task { try? await self.remove(path) }
        let (ends, end) = AsyncStream.makeStream(of: Never.self)
        Task {
            await removal.value
            end.finish()
        }
        await withTaskCancellationHandler {
            // In a task that is not cancelled, because there the loop would end at once.
            await Task { for await _ in ends {} }.value
        } onCancel: { [limit = runner.limits.abort] in
            Task {
                try? await SuspendingClock().sleep(for: limit)
                end.finish()
            }
        }
    }

    package func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        // GNU `mv` refuses to move a file onto itself; there is nothing to do but to see that it exists.
        if from == to {
            _ = try await stat(from, followSymlinks: false)
            return
        }
        do {
            _ = try await runner.run(
                ShellCommand.rename(from, to: to, overwrite: overwrite), path: from, name: "mv", isSlow: true)
        } catch VFSError.alreadyExists {
            // As SFTP and FTP say it: the target is in the way.
            throw VFSError.alreadyExists(to)
        }
    }

    package func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        if changes.created != nil { throw VFSError.unsupported(operation: "created") }
        if changes.owner != nil { throw VFSError.unsupported(operation: "owner") }
        if changes.group != nil { throw VFSError.unsupported(operation: "group") }
        if changes.locked != nil { throw VFSError.unsupported(operation: "locked") }
        if changes.tags != nil { throw VFSError.unsupported(operation: "tags") }
        if let mode = changes.permissions {
            _ = try await runner.run(ShellCommand.setPermissions(mode, of: path), path: path, name: "chmod")
        }
        if let modified = changes.modified {
            _ = try await runner.run(ShellCommand.setModified(modified.seconds, of: path), path: path, name: "touch")
        }
    }

    /// `df -Pk`, in KiB: the number before the first capacity (`40%`) that three numbers precede. A device name with a
    /// space (`//nas/My Files`) shifts the columns.
    package func freeSpace(at path: VFSPath) async throws -> UInt64 {
        guard probe.hasFreeSpace else { throw VFSError.unsupported(operation: "freeSpace") }
        let output = try await runner.run(ShellCommand.freeSpace(at: path), path: path, name: "df")
        let lines = output.split(separator: UInt8(ascii: "\n"))
        let fields = (lines.dropFirst().first?.split(separator: UInt8(ascii: " ")) ?? []).map {
            String(decoding: $0, as: UTF8.self)
        }
        let capacity = fields.indices.dropFirst(3).first { index in
            let field = fields[index]
            return field.count > 1 && field.hasSuffix("%") && UInt64(field.dropLast()) != nil
                && fields[(index - 3)..<index].allSatisfy { UInt64($0) != nil }
        }
        guard let capacity, let blocks = UInt64(fields[capacity - 1]),
            case (let bytes, false) = blocks.multipliedReportingOverflow(by: 1_024)
        else {
            throw VFSError.protocolViolation(detail: "unknown output of df")
        }
        return bytes
    }

    package func createSymlink(at path: VFSPath, target: String) async throws {
        _ = try await runner.run(ShellCommand.createSymlink(at: path, target: target), path: path, name: "ln")
    }
}

/// An upload that leaves nothing behind when it is given up: legacy SCP cannot continue a partial file, and one would
/// stop a new upload with `.create`. `scp -t` writes over a file in place, so after an abort nothing whole is left of
/// one that was there before.
private final class SCPFileSink: ByteSink {
    private let upload: SCPUpload
    private let path: VFSPath
    private let fileSystem: SCPFileSystem

    init(upload: SCPUpload, path: VFSPath, fileSystem: SCPFileSystem) {
        self.upload = upload
        self.path = path
        self.fileSystem = fileSystem
    }

    func write(_ data: Data) async throws { try await upload.write(data) }

    func finish() async throws { try await upload.finish() }

    var leavesGap: Bool { get async { await upload.leavesGap } }

    var uploadID: String? { get async { await upload.uploadID } }

    /// What is left after a lost connection stays.
    func abort() async {
        await upload.abort()
        await fileSystem.removeLeftover(path)
    }
}
