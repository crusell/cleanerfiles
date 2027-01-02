import Diagnostics
import Foundation
import Synchronization
import VFS

/// The files of an FTP server through one session (protocols.md sections 6.4 and 6.5). A transfer keeps the session until
/// it ends, and every other call waits for it.
final class FTPFileSystem: FileSystem {
    private static let batchSize = 1000

    let id: FileSystemID
    let session: FTPSession
    private let encoding: String.Encoding
    private let options: FTPOptions
    private let timeZone: TimeZone
    private let hasMLST: Bool
    /// `MLSD` in place of `LIST`. `MLST` in the features stands for both (RFC 3659 section 7.8).
    private let hasMLSD: Bool
    private let isSFTPGo: Bool
    private let isWindows: Bool
    /// `LIST -a` in place of `LIST`.
    private let listsAll: Mutex<Bool>
    private let log: Log
    private let temporaryName: @Sendable () -> String

    /// `temporaryName` gives a new name for a file that is moved aside.
    init(
        id: FileSystemID, session: FTPSession, options: FTPOptions = FTPOptions(), log: Log = Log(.ftpBackend),
        temporaryName: @escaping @Sendable () -> String = { ".cfm-\(UUID().uuidString)" }
    ) {
        self.temporaryName = temporaryName
        self.id = id
        self.session = session
        self.options = options
        self.log = log
        encoding = options.encoding.encoding
        // `ConnectionSpec.validate` refuses an unknown one.
        timeZone = TimeZone(identifier: options.serverTimeZone) ?? .gmt
        hasMLST = session.features.supports("MLST")
        hasMLSD = hasMLST || session.features.supports("MLSD")
        isSFTPGo = session.greeting.lowercased().contains("sftpgo")
        isWindows = session.system?.lowercased().contains("windows_nt") == true
        listsAll = Mutex(options.listCommand != .list)
    }

    func disconnect() async { await session.disconnect() }

    func capabilities(at path: VFSPath) -> Capabilities {
        let hasMFMT = session.features.supports("MFMT")
        return Capabilities(
            caseSensitive: !isWindows, resumeRead: hasREST,
            resumeWrite: true, atomicRename: false, sinkPublishesAtomically: false, bulkRemove: false,
            copyWithinFileSystem: false, checksums: checksums, setModifiedOnWrite: hasMFMT,
            setModified: hasMFMT, posixPermissions: hasPermissions, symlinks: false, trash: false, freeSpace: false,
            maxConcurrentOperations: 1, readOnly: false, limited: false)
    }

    private var hasREST: Bool { session.features["REST"]?.contains { $0.uppercased().contains("STREAM") } == true }

    /// A server that lists facts says there whether it has permissions. SFTPGo calls itself UNIX and has none.
    private var hasPermissions: Bool {
        !session.features.mlstFacts.isEmpty
            ? session.features.mlstFacts.contains("unix.mode")
            : !isSFTPGo && session.system?.lowercased().contains("unix") == true
    }

    func makeName(_ display: String) throws -> FileName {
        guard let raw = display.precomposedStringWithCanonicalMapping.data(using: encoding) else {
            throw VFSError.nameInvalid(display)
        }
        let name = FileName(raw: raw, display: ListingParser.decoded(raw, encoding))
        guard name.isPathComponent, !isRefused(name) else { throw VFSError.nameInvalid(display) }
        return name
    }

    /// SFTPGo and Windows take a backslash for a slash, so `a\b` would be the file `b` in `a`. The byte alone does not tell,
    /// because it is also the second one of characters such as `表` in Shift_JIS.
    private func isRefused(_ name: FileName) -> Bool {
        name.raw.contains(UInt8(ascii: "\r")) || name.raw.contains(UInt8(ascii: "\n"))
            || (isSFTPGo || isWindows) && ListingParser.decoded(name.raw, encoding).contains("\\")
    }

    /// The path as the server gets it. Every argument with a path comes from here, so a name that is refused is never sent.
    /// The byte 0xFF goes out once: vsftpd and SFTPGo would take two of them for two, and ProFTPD takes one for one.
    private func bytes(_ path: VFSPath) throws -> [UInt8] {
        if let name = path.components.first(where: isRefused) {
            throw VFSError.nameInvalid(name.display)
        }
        guard path != .root else { return Array("/".utf8) }
        return path.components.flatMap { [UInt8(ascii: "/")] + $0.raw }
    }

    // MARK: - Commands

    /// The reply to one command about `path`. A refusal throws `Reply.refusal`.
    @discardableResult
    private func send(_ command: String, _ path: VFSPath) async throws -> Reply {
        let reply = try await session.send([FTPCommand(command, bytes(path))]).reply
        guard reply.code < 400 else { throw reply.refusal(of: command) }
        return reply
    }

    /// nil if the server refuses it with a `550`.
    private func ask(_ command: String, _ path: VFSPath) async throws -> Reply? {
        do { return try await send(command, path) } catch let error as VFSError where error.ftpRefusal != nil {
            return nil
        }
    }

    // MARK: - Looking

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await list(directory) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: await failure(error, .list, at: directory))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// True if names with a dot can be missing, because they come from plain `LIST`.
    @discardableResult
    private func list(_ directory: VFSPath, _ yield: ([Entry]) -> Void) async throws -> Bool {
        let path = try bytes(directory)
        if hasMLSD {
            try await list(.mlsd, yield) { try await session.download("MLSD", path) }
            return false
        }
        // A path with a space would not work as an argument of `LIST`.
        let folder = [FTPCommand("CWD", path)]
        if listsAll.withLock({ $0 }) {
            let isAutomatic = options.listCommand == .automatic
            // The server knows the option once it has sent a line.
            var hasLines = false
            var hasStarted = false
            do {
                try await list(
                    .list, yield, onLines: { hasLines = true },
                    from: {
                        let source = try await session.download("LIST -a", after: folder)
                        hasStarted = true
                        return source
                    })
                // Not even `.`: the server can have looked for a file named `-a`, or the folder is empty.
                guard isAutomatic, !hasLines else { return false }
            } catch let error as VFSError where isAutomatic && error.isPermanentRefusal && !hasLines {
                try await list(.list, yield) { try await session.download("LIST", after: folder) }
                // Not if the folder was the reason. An error after the start can have overtaken the lines.
                if !hasStarted { listsAll.withLock { $0 = false } }
                return true
            }
        }
        var hasLines = false
        try await list(
            .list, yield, onLines: { hasLines = true },
            from: { try await session.download("LIST", after: folder) })
        if hasLines { listsAll.withLock { $0 = false } }
        return true
    }

    private func list(
        _ command: ListingParser.Command, _ yield: ([Entry]) -> Void, onLines: () -> Void = {},
        isRepeat: Bool = false, from open: () async throws -> any ByteSource
    ) async throws {
        let source = try await open()
        var parser = ListingParser(command, encoding: encoding, timeZone: timeZone, now: Date())
        do {
            var batch: [Entry] = []
            while let piece = try await source.read(upTo: 64 << 10) {
                batch += try parser.parse(.init(bytes: piece))
                if parser.readLines > 0 { onLines() }
                while batch.count >= Self.batchSize {
                    yield(Array(batch.prefix(Self.batchSize)))
                    batch.removeFirst(Self.batchSize)
                }
            }
            batch += try parser.finish()
            if parser.readLines > 0 { onLines() }
            if !batch.isEmpty { yield(batch) }
        } catch {
            await source.close()
            throw error
        }
        // The listing can have gone into the connection that a refused transfer left.
        if parser.readLines == 0, !isRepeat, await session.hasLeftConnection {
            return try await list(command, yield, onLines: onLines, isRepeat: true, from: open)
        }
        if parser.unsafeNames + parser.skippedLines > 0 {
            log.warning(
                """
                Left \(.public(String(parser.unsafeNames))) names out of a listing that no path can hold, and \
                \(.public(String(parser.skippedLines))) lines that could not be read
                """)
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await reporting(.look, path) {
            guard let entry = try await entry(path) else { throw VFSError.notFound(path) }
            guard entry.kind == .symlink, followSymlinks else { return entry }
            // The server follows the link in these.
            if try await ask("CWD", path) != nil {
                return Entry(name: entry.name, kind: .directory, isHidden: entry.isHidden, backendSpecific: [:])
            }
            let size = try await size(path)
            guard size != nil || !session.features.supports("SIZE") else { throw VFSError.notFound(path) }
            return Entry(
                name: entry.name, kind: .file, size: size, modified: try await modified(path),
                isHidden: entry.isHidden, backendSpecific: [:])
        }
    }

    /// nil if there is nothing. Without `MLST` this lists the folder that `path` is in. `isExact` false leaves the size
    /// and the time as the listing has them, which saves two commands.
    private func entry(_ path: VFSPath, isExact: Bool = true) async throws -> Entry? {
        guard let name = path.components.last, let parent = path.parent else {
            try await send("CWD", .root)
            return Entry(
                name: FileName(raw: Data("/".utf8)), kind: .directory, isHidden: false, backendSpecific: [:])
        }
        if hasMLST {
            do {
                let reply = try await send("MLST", path)
                guard reply.lines.count > 1,
                    let entry = ListingParser.entry(mlst: reply.lines[1], named: name, encoding)
                else { throw VFSError.protocolViolation(detail: "no facts in the reply to MLST") }
                return entry
            } catch let error as VFSError {
                guard let refusal = error.ftpRefusal else { throw error }
                // ProFTPD says "cannot be listed" of what is not there.
                if meaning(refusal, path) == .permissionDenied { throw VFSError.permissionDenied(path) }
                return nil
            }
        }
        var found: Entry?
        let canLackHidden: Bool
        do {
            canLackHidden = try await list(parent) { batch in found = found ?? batch.first { $0.name == name } }
        } catch {
            switch await failure(error, .list, at: parent) {
            case .notFound, .notADirectory: return nil
            case .permissionDenied: throw VFSError.permissionDenied(path)
            case let error: throw error
            }
        }
        if found == nil, name.raw.first == UInt8(ascii: "."), canLackHidden {
            if try await ask("CWD", path) != nil {
                return Entry(name: name, kind: .directory, isHidden: true, backendSpecific: [:])
            }
            let size = try await size(path)
            if size == nil {
                // Without `SIZE`, only the first half of a rename tells whether a file is there.
                guard !session.features.supports("SIZE"), try await canRename(path) else { return nil }
            }
            return Entry(
                name: name, kind: .file, size: size, modified: try await modified(path), isHidden: true,
                backendSpecific: [:])
        }
        guard isExact, let entry = found, entry.kind == .file else { return found }
        let size = try await size(path)
        return Entry(
            name: entry.name, kind: .file, size: size ?? entry.size,
            modified: try await modified(path) ?? entry.modified,
            created: entry.created, permissions: entry.permissions, isHidden: entry.isHidden, backendSpecific: [:])
    }

    /// Changes nothing, because no `RNTO` follows.
    private func canRename(_ path: VFSPath) async throws -> Bool {
        do { return try await ask("RNFR", path) != nil } catch let error as VFSError where !error.endsSession {
            return false
        }
    }

    /// What there is, nil if there is nothing. Unlike `entry` it lists the folder only if there is no other way, and so
    /// takes a link that leads nowhere for nothing.
    private func kind(_ path: VFSPath) async throws -> Entry.Kind? {
        guard !hasMLST, session.features.supports("SIZE") else { return try await entry(path)?.kind }
        if try await size(path) != nil { return .file }
        return try await ask("CWD", path) == nil ? nil : .directory
    }

    /// Without a listing; nil if that does not tell. `CWD` goes first, because some servers tell the size of a folder. For
    /// the same reason `SIZE` proves no file where a folder is meant, which the user may not be allowed to open.
    private func quickKind(_ path: VFSPath, isMeantAsFolder: Bool) async throws -> Entry.Kind? {
        do {
            if try await ask("CWD", path) != nil { return .directory }
            if isMeantAsFolder { return nil }
            return try await size(path) == nil ? nil : .file
        } catch let error as VFSError where !error.endsSession { return nil }
    }

    /// nil also if the server does not know `SIZE`.
    private func size(_ path: VFSPath) async throws -> UInt64? {
        guard session.features.supports("SIZE"), let reply = try await ask("SIZE", path) else { return nil }
        guard let size = UInt64(reply.word(0)) else {
            throw VFSError.protocolViolation(detail: "no size in the reply to SIZE")
        }
        return size
    }

    private func modified(_ path: VFSPath) async throws -> Timestamp? {
        guard session.features.supports("MDTM"), let reply = try await ask("MDTM", path) else { return nil }
        return ListingLine.utc(Array(reply.word(0).utf8)[...])
    }

    // MARK: - Reading and writing

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        guard offset == 0 || hasREST else { throw VFSError.unsupported(operation: "resume") }
        return try await reporting(.read, path) {
            // `226` does not prove that all of the file has come: anyone on the way can have closed the data connection. With
            // TLS the end of the data does. Asked before, because a log can grow while it is read.
            let expected = session.isSecure || !tellsSize ? nil : try await remoteSize(path)
            do {
                let content = try await session.download(
                    "RETR", bytes(path), after: offset > 0 ? [Self.rest(offset)] : [])
                return FTPDownload(content, failure: { [self] in await failure($0, .read, at: path) }) {
                    [self] received in
                    var size = expected
                    // Without a byte it can have been another data connection.
                    if size == nil, received == 0 { size = try await remoteSize(path) }
                    if let size, size > offset + received { throw VFSError.connectionLost }
                }
            } catch VFSError.other("ftp", 554, _) where offset > 0 {
                // ProFTPD refuses to start at the end.
                guard let size = try await remoteSize(path), size <= offset else {
                    throw VFSError.unsupported(operation: "resume")
                }
                return NoBytes()
            }
        }
    }

    private static func rest(_ offset: UInt64) -> FTPCommand { FTPCommand("REST", Array(String(offset).utf8)) }

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await reporting(.write, path) {
            let target = try bytes(path)
            var start: UInt64 = 0
            var command = "STOR"
            var preparations: [FTPCommand] = []
            switch options.mode {
            case .create:
                switch try await kind(path) {
                case nil: break
                case .directory: throw VFSError.isADirectory(path)
                default: throw VFSError.alreadyExists(path)
                }
            case .truncate: break
            case .resume(let offset):
                guard try await remoteSize(path) == offset else { throw VFSError.unsupported(operation: "resume") }
                start = offset
                if hasREST { preparations = [Self.rest(offset)] } else { command = "APPE" }
            }
            if start == 0, let size = options.expectedSize {
                // Most servers do not need it and say so.
                preparations.insert(FTPCommand("ALLO", Array(String(size).utf8), canBeRefused: true), at: 0)
            }
            let content: any ByteSink
            do { content = try await session.upload(command, target, after: preparations) } catch let error as VFSError
            {
                // ProFTPD does this unless it is told otherwise.
                if case .resume = options.mode, error.isRefusalToResume {
                    throw VFSError.unsupported(operation: "resume")
                }
                throw error
            }
            return FTPUpload(content, failure: { [self] in await failure($0, .write, at: path) }) {
                [self, start] sent in
                // `226` does not prove that the file is complete.
                if let size = try await remoteSize(path), size != start + sent { throw VFSError.connectionLost }
                try await setAttributes(of: options, at: path)
            }
        }
    }

    /// Without a listing.
    private var tellsSize: Bool { hasMLST || session.features.supports("SIZE") }

    /// nil if the server does not tell it.
    private func remoteSize(_ path: VFSPath) async throws -> UInt64? {
        do {
            // The size of a link is that of its text.
            if hasMLST, let entry = try await entry(path), entry.kind == .file, let size = entry.size { return size }
            if tellsSize { return try await size(path) }
            guard let entry = try await entry(path), entry.kind == .file else { return nil }
            return entry.size
        } catch let error as VFSError where !error.endsSession { return nil }
    }

    /// The file is complete.
    private func setAttributes(of options: WriteOptions, at path: VFSPath) async throws {
        let capabilities = capabilities(at: path)
        let changes = AttributeChanges(
            modified: capabilities.setModifiedOnWrite ? options.modified : nil,
            permissions: capabilities.posixPermissions ? options.permissions : nil)
        do { try await change(path, changes) } catch let error as VFSError where !error.endsSession {
            throw VFSError.attributesNotSet
        }
    }

    // MARK: - Changing

    func createDirectory(_ path: VFSPath) async throws {
        try await reporting(.create, path) {
            // ProFTPD says that it has made a folder that was there.
            guard try await kind(path) == nil else { throw VFSError.alreadyExists(path) }
            try await send("MKD", path)
        }
    }

    func remove(_ path: VFSPath) async throws {
        guard path != .root else { throw VFSError.unsupported(operation: "remove the root folder") }
        try await reporting(.look, path) {
            let refusal: VFSError
            do {
                try await send("DELE", path)
                return
            } catch let error as VFSError where error.ftpRefusal != nil { refusal = error }
            do { try await send("RMD", path) } catch let error as VFSError where error.ftpRefusal != nil {
                guard let kind = try await entry(path)?.kind else { throw VFSError.notFound(path) }
                guard kind == .directory else { throw refusal }
                // vsftpd and SFTPGo do not say why.
                var isEmpty = true
                try await list(path) { _ in isEmpty = false }
                throw isEmpty ? error : VFSError.directoryNotEmpty(path)
            }
        }
    }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        let commands = [FTPCommand("RNFR", try bytes(from)), FTPCommand("RNTO", try bytes(to))]
        if from == to {
            _ = try await stat(from, followSymlinks: false)
            return
        }
        // vsftpd replaces a file without being asked to. On Windows a new spelling of the same name is no other file.
        let isSpelling = isSpelling(from, of: to)
        let target = isWindows && isSpelling ? nil : try await reporting(.look, to) { try await kind(to) }
        if target != nil, !overwrite || target == .directory {
            // The source counts first.
            guard try await reporting(.look, from, { try await kind(from) }) != nil else {
                throw VFSError.notFound(from)
            }
            throw overwrite ? VFSError.isADirectory(to) : .alreadyExists(to)
        }
        let (reply, index) = try await session.send(commands)
        guard reply.code >= 400 else { return }
        let refusal = reply.refusal(of: commands[index].name)
        guard index == 1 else { throw await failure(refusal, .look, at: from) }
        // The server may not replace a file. Two spellings can be one file on a server that does not say so.
        if target != nil, !isSpelling, let (code, text) = refusal.ftpRefusal,
            [nil, .alreadyExists].contains(meaning((code, text), to))
        {
            switch try await reporting(.look, from, { try await kind(from) }) {
            case nil: throw VFSError.notFound(from)
            case .directory: throw VFSError.notADirectory(to)
            default: break
            }
            if try await replace(to, commands) { return }
        }
        throw await failure(refusal, target == nil ? .create : .write, at: to)
    }

    /// Moves the file at `path` aside, sends the commands of a rename to its name, and removes it. If the rename is refused
    /// for another reason than the file, the file goes back. False if nothing has changed. All of this is a task of its
    /// own, which the cancellation of the caller does not reach: it would leave the file under the new name.
    private func replace(_ path: VFSPath, _ commands: [FTPCommand]) async throws -> Bool {
        guard let parent = path.parent else { return false }
        let aside = try parent.appending(FileName(raw: Data(temporaryName().utf8)))
        @Sendable func move(_ from: VFSPath, _ to: VFSPath) async throws -> Bool {
            try await session.send([FTPCommand("RNFR", bytes(from)), FTPCommand("RNTO", bytes(to))]).reply.code < 400
        }
        return try await Task {
            guard try await move(path, aside) else { return false }
            do {
                guard try await session.send(commands).reply.code < 400 else {
                    if try await !move(aside, path) {
                        log.error("A file that was to be replaced stays under a temporary name")
                    }
                    return false
                }
                if try await ask("DELE", aside) == nil {
                    log.warning("A replaced file stays under a temporary name")
                }
                return true
            } catch {
                log.error("The connection ended while a file was replaced. The old one can be under a temporary name")
                throw error
            }
        }.value
    }

    private func isSpelling(_ path: VFSPath, of other: VFSPath) -> Bool {
        path.components.map { $0.display.lowercased() } == other.components.map { $0.display.lowercased() }
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await reporting(.look, path) { try await change(path, changes, refusingLinks: true) }
    }

    /// `refusingLinks` false is for a file that has just been written: the server has written the content to the same
    /// place, link or not.
    private func change(_ path: VFSPath, _ changes: AttributeChanges, refusingLinks: Bool = false) async throws {
        let capabilities = capabilities(at: path)
        let time = changes.modified.flatMap { Self.time($0.seconds) }
        let names: [(String, Bool)] = [
            ("modified", changes.modified != nil && (time == nil || !capabilities.setModified)),
            ("created", changes.created != nil),
            ("permissions", changes.permissions != nil && !capabilities.posixPermissions),
            ("owner", changes.owner != nil), ("group", changes.group != nil), ("locked", changes.locked != nil),
            ("tags", changes.tags != nil),
        ]
        if let first = names.first(where: \.1) { throw VFSError.unsupported(operation: first.0) }
        if refusingLinks, time != nil || changes.permissions != nil {
            // A refused name is not even looked for.
            _ = try bytes(path)
            // Servers change the target of a link instead, which is another file.
            guard let entry = try await entry(path, isExact: false) else { throw VFSError.notFound(path) }
            guard entry.kind != .symlink else {
                throw VFSError.unsupported(operation: time != nil ? "modified" : "permissions")
            }
        }
        if let time { try await set("modified", "MFMT \(time)", path) }
        if let mode = changes.permissions {
            try await set("permissions", "SITE CHMOD \(String(mode & 0o7777, radix: 8))", path)
        }
    }

    private func set(_ field: String, _ command: String, _ path: VFSPath) async throws {
        do { try await send(command, path) } catch VFSError.unsupported {
            throw VFSError.unsupported(operation: field)
        }
    }

    /// `YYYYMMDDHHMMSS`, nil for a year that does not fit.
    private static func time(_ seconds: Int64) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = calendar.dateComponents(
            [.era, .year, .month, .day, .hour, .minute, .second],
            from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        guard date.era == 1, let year = date.year, year <= 9999, let month = date.month, let day = date.day,
            let hour = date.hour, let minute = date.minute, let second = date.second
        else { return nil }
        return String(format: "%04d%02d%02d%02d%02d%02d", year, month, day, hour, minute, second)
    }

    // MARK: - Checksums

    private static let sums: [ChecksumAlgorithm: (hash: String, command: String, length: Int)] = [
        .crc32: ("CRC32", "XCRC", 4), .md5: ("MD5", "XMD5", 16), .sha1: ("SHA-1", "XSHA1", 20),
        .sha256: ("SHA-256", "XSHA256", 32),
    ]

    /// With `HASH` the algorithms of that command, else those with a command of their own.
    private var checksums: Set<ChecksumAlgorithm> {
        let features = session.features
        guard let hash = features["HASH"] else {
            return Set(Self.sums.filter { features.supports($0.value.command) }.keys)
        }
        let offered = hash.flatMap { $0.uppercased().replacing("*", with: "").split(separator: ";") }.map(String.init)
        return Set(Self.sums.filter { offered.contains($0.value.hash) }.keys)
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        guard checksums.contains(algorithm), let sum = Self.sums[algorithm] else {
            throw VFSError.unsupported(operation: "checksum")
        }
        return try await reporting(.read, path) {
            // The server reads the file, at 10 MB/s at least.
            let size = try await remoteSize(path) ?? 0
            let limit = session.limits.reply + .seconds(size / 10_000_000)
            let hasHASH = session.features.supports("HASH")
            let commands =
                hasHASH
                ? [FTPCommand("OPTS HASH", Array(sum.hash.utf8)), FTPCommand("HASH", try bytes(path))]
                : [FTPCommand(sum.command, try bytes(path))]
            let (reply, index) = try await session.send(commands, within: limit)
            guard reply.code < 400 else { throw reply.refusal(of: commands[index].name) }
            // `213 SHA-256 0-49 <sum> <name>`, or without `HASH` `250 <sum>`.
            guard !hasHASH || reply.word(0).uppercased() == sum.hash,
                let value = Data(hex: reply.word(hasHASH ? 2 : 0), count: sum.length)
            else { throw VFSError.protocolViolation(detail: "no checksum in the reply to \(commands[index].name)") }
            return value
        }
    }

    // MARK: - Errors

    /// What was asked for, which decides what a refusal without a reason means.
    private enum Purpose {
        case list, look, read, write
        /// The path is new.
        case create
    }

    private func reporting<Result>(
        _ purpose: Purpose, _ path: VFSPath, _ body: () async throws -> Result
    ) async throws -> Result {
        do { return try await body() } catch { throw await failure(error, purpose, at: path) }
    }

    private func meaning(_ refusal: (code: Int, text: String), _ path: VFSPath) -> RefusalMeaning? {
        let text = (try? bytes(path)).map { ListingParser.decoded($0, encoding) } ?? ""
        return RefusalMeaning(code: refusal.code, text: refusal.text, path: text)
    }

    /// The last rows of the table in protocols.md section 6.5: by the text, and if that does not tell, by a look at what is
    /// there.
    private func failure(_ error: any Error, _ purpose: Purpose, at path: VFSPath) async -> VFSError {
        guard let error = error as? VFSError else { return .connectionLost }
        guard let refusal = error.ftpRefusal else { return error }
        let meaning = meaning(refusal, path)
        // SFTPGo and ProFTPD say of a file that it does not exist when they are to list it.
        if let meaning, purpose != .list || meaning == .permissionDenied { return meaning.error(at: path) }
        do {
            // Without a listing if possible: the data connection that the refusal left over can take the place of its own
            // (protocols.md section 6.8).
            var kind = try await hasMLST ? nil : quickKind(path, isMeantAsFolder: purpose == .list)
            if kind == nil { kind = try await entry(path)?.kind }
            switch kind {
            case .directory?:
                if purpose == .read || purpose == .write { return .isADirectory(path) }
                if purpose == .create { return .alreadyExists(path) }
                return meaning == .notFound
                    ? .permissionDenied(path) : meaning?.error(at: path) ?? .permissionDenied(path)
            case .some:
                if purpose == .list { return .notADirectory(path) }
                return purpose == .create ? .alreadyExists(path) : .permissionDenied(path)
            case nil:
                guard purpose == .create || purpose == .write, let parent = path.parent,
                    try await ask("CWD", parent) != nil
                else { return .notFound(path) }
                return .permissionDenied(path)
            }
        } catch {
            return error as? VFSError ?? .connectionLost
        }
    }
}

extension VFSError {
    /// Nothing more can be asked, or a listing could not be fetched for its data connection. Neither says anything about
    /// the path.
    fileprivate var endsSession: Bool {
        switch self {
        case .connectionLost, .connectionRefused, .timedOut, .cancelled, .certificateRejected: true
        case .other("tls", _, _), .other("ftp", 425, _), .other("ftp", 522, _): true
        default: false
        }
    }

    /// A `5xx` about the command. `522` is about the data connection.
    fileprivate var isPermanentRefusal: Bool {
        switch self {
        case .other("ftp", 522, _): false
        case .unsupported: true
        case .other("ftp", 500..., _): true
        default: false
        }
    }

    fileprivate var isRefusalToResume: Bool {
        switch self {
        case .unsupported("REST"), .unsupported("STOR"), .unsupported("APPE"): true
        case .other("ftp", 451, _), .other("ftp", 554, _): true
        default: false
        }
    }
}

extension Reply {
    /// Of the first line. Empty if there are not so many.
    fileprivate func word(_ index: Int) -> String {
        let words = (lines.first ?? []).split(separator: UInt8(ascii: " "))
        return index < words.count ? String(decoding: words[index], as: UTF8.self) : ""
    }
}

extension Data {
    /// nil if `hex` is no number that fits in `count` bytes. Some servers leave out the zeros at the start.
    fileprivate init?(hex: String, count: Int) {
        guard !hex.isEmpty, hex.utf8.count <= 2 * count,
            hex.utf8.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit })
        else { return nil }
        let digits = Array(String(repeating: "0", count: 2 * count - hex.utf8.count) + hex)
        self.init(
            stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...($0 + 1)]), radix: 16) })
    }
}
