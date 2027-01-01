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
        now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> SCPFileSystem {
        let runner = CommandRunner(provider: provider)
        var output = Data()
        let ending = try await runner.stream(ShellCommand.probe(), path: .root) { bytes in
            output += bytes
            // `ServerProbe` refuses what is longer; more is not kept.
            if output.count > CommandRunner.outputLimit { output = Data(output.prefix(CommandRunner.outputLimit)) }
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
        guard name.isPathComponent, !name.raw.contains(where: { $0 < 0x20 || $0 == 0x7F }) else {
            throw VFSError.nameInvalid(display)
        }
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
        // Only BusyBox has a second pass, whose names must not repeat those of the first (`Entry.id`).
        var names = Set<FileName>()
        func add(_ entries: [Entry]) {
            for entry in entries {
                if variant == .busybox { names.insert(entry.name) }
                batch.append(entry)
                if batch.count == 1_000 {
                    yield(batch)
                    batch = []
                }
            }
        }
        let listing = try ShellCommand.list(directory, as: variant)
        let ending = try await runner.stream(listing, path: directory) { add(try parser.parse($0)) }
        try runner.check(ending, path: directory, name: "ls")
        let (entries, recovery) = try parser.finish()
        add(entries)
        var unsafeNames = parser.unsafeNames
        if var recovery {
            let again = try ShellCommand.recoverNames(in: directory)
            let ending = try await runner.stream(again, path: directory) { try recovery.parse($0) }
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
        return line.entry()
    }

    // MARK: - Files

    package func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        guard offset == 0 else { throw VFSError.unsupported(operation: "resume") }
        let command = try ShellCommand.download(path)
        let channel = try await runner.provider.openExec(Array(command.bytes))
        return try await SCPDownload.start(path, on: channel, startMarker: command.startMarker)
    }

    package func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        if case .resume = options.mode { throw VFSError.unsupported(operation: "resume") }
        let header = try SCPUploadHeader(options)
        let command = try ShellCommand.upload(
            to: path, overwrite: options.mode != .create, settingPermissions: options.permissions != nil)
        let channel = try await runner.provider.openExec(Array(command.bytes))
        let upload = try await SCPUpload.start(header, to: path, on: channel, startMarker: command.startMarker)
        return SCPFileSink(upload: upload, path: path, fileSystem: self)
    }

    // MARK: - Changes

    package func createDirectory(_ path: VFSPath) async throws {
        _ = try await runner.run(ShellCommand.createDirectory(path), path: path, name: "mkdir")
    }

    /// A missing path is no error, because of `rm -f`.
    package func remove(_ path: VFSPath) async throws {
        _ = try await runner.run(ShellCommand.remove(path), path: path, name: "rm")
    }

    package func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        // GNU `mv` refuses to move a file onto itself; there is nothing to do but to see that it exists.
        if from == to {
            _ = try await stat(from, followSymlinks: false)
            return
        }
        _ = try await runner.run(ShellCommand.rename(from, to: to, overwrite: overwrite), path: from, name: "mv")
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

    /// `df -Pk`: the fourth column of the second line, in KiB.
    package func freeSpace(at path: VFSPath) async throws -> UInt64 {
        guard probe.hasFreeSpace else { throw VFSError.unsupported(operation: "freeSpace") }
        let output = try await runner.run(ShellCommand.freeSpace(at: path), path: path, name: "df")
        let lines = output.split(separator: UInt8(ascii: "\n"))
        let fields = lines.dropFirst().first?.split(separator: UInt8(ascii: " ")) ?? []
        guard fields.count >= 4, let blocks = UInt64(String(decoding: fields[3], as: UTF8.self)),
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
        try? await fileSystem.remove(path)
    }
}
