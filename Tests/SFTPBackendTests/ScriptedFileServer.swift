import Foundation
import Synchronization
import TestSupport
import VFS

@testable import SFTPBackend

/// A small SFTP server with its files in memory, behind `ScriptedChannel`. Every session has a channel and handles of
/// its own, and all of them see the same files.
final class ScriptedFileServer: Sendable {
    enum Override: Sendable {
        /// The reply, and nothing else is done.
        case reply(SFTPReply)
        /// The work is done and the reply kept until `release`.
        case hold
        /// Nothing is done and no reply is ever sent.
        case drop
    }

    fileprivate struct File {
        var content = Data()
        var permissions: UInt32 = 0o644
        /// S_IFMT. The content of a link is its target.
        var type: UInt32 = 0o100000
        var times = SFTPAttributes.Times(accessed: 1_000, modified: 1_000)

        mutating func resize(to size: Int) {
            content = Data(content.prefix(size))
            content.append(Data(count: size - content.count))
        }
    }

    fileprivate struct Handle: Hashable {
        let connection: Int
        let number: UInt32

        var bytes: [UInt8] { withUnsafeBytes(of: number.bigEndian) { Array($0) } }
    }

    fileprivate struct State {
        /// By the number of the file, which a handle keeps when the path is removed.
        var files: [Int: File] = [:]
        var paths: [[UInt8]: Int] = [:]
        var lastFile = 0
        var lastConnection = 0
        var handles: [Handle: Int] = [:]
        /// What READDIR still has to give, by the handle of OPENDIR.
        var listings: [Handle: [SFTPName]] = [:]
        var namesPerReply = 100
        var held: [(request: SFTPRequest, reply: SFTPReply, channel: ScriptedChannel)] = []
        var violations: [String] = []
        var override: (@Sendable (SFTPRequest) -> Override?)?
    }

    private let state = Mutex(State())

    /// Asked before a request is served; nil serves it. It runs inside the channel, so it must not call the channel or
    /// `release`.
    var override: (@Sendable (SFTPRequest) -> Override?)? {
        get { state.withLock { $0.override } }
        set { state.withLock { $0.override = newValue } }
    }

    var violations: [String] { state.withLock { $0.violations } }
    var openHandles: Int { state.withLock { $0.handles.count } }
    /// The requests whose replies are held, in the order in which they arrived.
    var held: [SFTPRequest] { state.withLock { $0.held.map(\.request) } }

    func content(_ path: [UInt8]) -> Data? {
        state.withLock { state in state.paths[path].flatMap { state.files[$0]?.content } }
    }

    /// As FSTAT would give them.
    func attributes(_ path: [UInt8]) -> SFTPAttributes? {
        state.withLock { state in state.paths[path].flatMap { state.files[$0] }.map(Self.attributes) }
    }

    /// Makes or replaces a file.
    func put(_ path: [UInt8], _ content: Data, permissions: UInt32 = 0o644) {
        state.withLock { $0.create(path, File(content: content, permissions: permissions)) }
    }

    func putFolder(_ path: [UInt8]) {
        state.withLock { $0.create(path, File(permissions: 0o755, type: 0o040000)) }
    }

    /// `target` is followed only if it is absolute.
    func putLink(_ path: [UInt8], to target: String) {
        state.withLock { $0.create(path, File(content: Data(target.utf8), permissions: 0o777, type: 0o120000)) }
    }

    /// Every path but the root, sorted.
    var paths: [String] {
        state.withLock { $0.paths.keys.map { String(decoding: $0, as: UTF8.self) } }.sorted()
    }

    /// `.` and `..` count. 100 at the start.
    func setNamesPerReply(_ count: Int) {
        state.withLock { $0.namesPerReply = count }
    }

    /// Sends held replies in the order of `places`, which count in `held` as it is now.
    func release(in places: some Sequence<Int>) {
        let replies = state.withLock { state in
            let places = Array(places)
            let replies = places.map { state.held[$0] }
            for place in places.sorted(by: >) { state.held.remove(at: place) }
            return replies
        }
        // Outside the lock, which the channel takes within its own.
        for held in replies { held.channel.send(held.reply) }
    }

    func release(_ place: Int) {
        release(in: [place])
    }

    /// A session on a new channel. The lengths are what limits@openssh.com says, if it is one of `extensions`.
    func session(
        readLength: Int = 32 << 10, writeLength: Int = 32 << 10,
        extensions: Set<SFTPExtension> = [.limits, .fsync, .statvfs], clock: ManualClock = ManualClock()
    ) async throws -> (session: SFTPSession, channel: ScriptedChannel) {
        let channel = ScriptedChannel(answersHandshake: false)
        let connection = state.withLock { state in
            state.lastConnection += 1
            return state.lastConnection
        }
        let limits = SFTPLimits(
            packetLength: 0, readLength: UInt64(readLength), writeLength: UInt64(writeLength), openHandles: 0)
        channel.answer { [self, unowned channel] request in
            switch request {
            case .realpath(let id, _):
                .name(
                    id: id,
                    names: [SFTPName(filename: bytes("/home/user"), longname: [], attributes: SFTPAttributes())])
            case .extended(let id, let name, _) where name == bytes(SFTPExtension.limits.rawValue):
                .extendedReply(id: id, body: limits.body)
            default: answer(request, connection, channel)
            }
        }
        let task = Task { try await SFTPSession.open(on: channel, clock: clock) }
        try await channel.waitForRequests(1)
        let offered = extensions.map {
            SFTPExtensionPair(name: bytes($0.rawValue), value: bytes($0.version))
        }
        channel.send(.version(version: 3, extensions: offered))
        return (try await task.valueInTime, channel)
    }

    private func answer(_ request: SFTPRequest, _ connection: Int, _ channel: ScriptedChannel) -> SFTPReply? {
        let override = override?(request)
        switch override {
        case .reply(let reply): return reply
        case .drop: return nil
        case .hold, nil: break
        }
        return state.withLock { state in
            let reply = state.serve(request, connection)
            guard case .hold = override else { return reply }
            state.held.append((request, reply, channel))
            return nil
        }
    }

    private static func attributes(of file: File) -> SFTPAttributes {
        SFTPAttributes(size: UInt64(file.content.count), permissions: file.type | file.permissions, times: file.times)
    }
}

extension ScriptedFileServer.State {
    fileprivate mutating func create(_ path: [UInt8], _ file: ScriptedFileServer.File) {
        lastFile += 1
        files[lastFile] = file
        paths[path] = lastFile
    }

    fileprivate mutating func serve(_ request: SFTPRequest, _ connection: Int) -> SFTPReply {
        // INIT is not handed to the server.
        guard let id = request.id else { preconditionFailure("A request has an id") }
        let ok = SFTPReply.status(id: id, code: .ok, text: nil)
        func status(_ code: SFTPStatusCode) -> SFTPReply { .status(id: id, code: code, text: nil) }

        switch request {
        case .open(_, let path, let flags, let attributes):
            if let file = paths[path] {
                // As OpenSSH, which opens a folder for reading.
                let isFolder = files[file]?.type == 0o040000
                if flags.contains([.create, .exclusive]) || isFolder && flags.contains(.write) {
                    return status(.failure)
                }
                if flags.contains(.truncate) { write(to: file) { $0.content = Data() } }
            } else {
                guard flags.contains(.create) else { return status(.noSuchFile) }
                create(path, .init(permissions: (attributes.permissions ?? 0o644) & 0o7777))
            }
            return .handle(id: id, handle: open(paths[path], connection).bytes)
        case .close(_, let handle):
            guard let open = find(handle, connection), handles.removeValue(forKey: open) != nil else {
                violations.append("CLOSE of a handle that is not open")
                return status(.failure)
            }
            listings[open] = nil
            return ok
        case .read(_, let handle, let offset, let length):
            guard let file = file(handle, connection, "READ") else { return status(.failure) }
            let content = files[file, default: .init()].content
            guard offset < content.count else { return status(.endOfFile) }
            return .data(id: id, data: Data(content.dropFirst(Int(offset)).prefix(Int(length))))
        case .write(_, let handle, let offset, let data):
            guard let file = file(handle, connection, "WRITE") else { return status(.failure) }
            write(to: file) { file in
                let start = Int(offset)
                if start + data.count > file.content.count { file.resize(to: start + data.count) }
                file.content.replaceSubrange(start..<start + data.count, with: data)
            }
            return ok
        case .fstat(_, let handle):
            guard let file = file(handle, connection, "FSTAT") else { return status(.failure) }
            return .attributes(id: id, attributes: ScriptedFileServer.attributes(of: files[file, default: .init()]))
        case .fsetstat(_, let handle, let attributes):
            guard let file = file(handle, connection, "FSETSTAT") else { return status(.failure) }
            if let size = attributes.size { write(to: file) { $0.resize(to: Int(size)) } }
            if let permissions = attributes.permissions { files[file]?.permissions = permissions & 0o7777 }
            if let times = attributes.times { files[file]?.times = times }
            return ok
        case .remove(_, let path):
            guard let file = paths[path] else { return status(.noSuchFile) }
            if files[file]?.type == 0o040000 { return status(.failure) }
            paths[path] = nil
            return ok
        case .opendir(_, let path):
            guard let folder = follow(path), folder.type == 0o040000 else { return status(.noSuchFile) }
            let handle = open(paths[path] ?? 0, connection)
            let names = ([".", ".."].map { ($0, folder) } + children(of: path).map { ($0.name, $0.file) })
            listings[handle] = names.map { name, file in
                SFTPName(
                    filename: Array(name.utf8), longname: bytes("not to be read"),
                    attributes: ScriptedFileServer.attributes(of: file))
            }
            return .handle(id: id, handle: handle.bytes)
        case .readdir(_, let bytes):
            guard let handle = find(bytes, connection), let names = listings[handle] else {
                violations.append("READDIR with a handle that is not open")
                return status(.failure)
            }
            guard !names.isEmpty else { return status(.endOfFile) }
            listings[handle] = Array(names.dropFirst(namesPerReply))
            return .name(id: id, names: Array(names.prefix(namesPerReply)))
        case .lstat(_, let path):
            guard let file = item(path) else { return status(.noSuchFile) }
            return .attributes(id: id, attributes: ScriptedFileServer.attributes(of: file))
        case .stat(_, let path):
            guard let file = follow(path) else { return status(.noSuchFile) }
            return .attributes(id: id, attributes: ScriptedFileServer.attributes(of: file))
        case .setstat(_, let path, let attributes):
            guard let file = paths[path] else { return status(.noSuchFile) }
            if let permissions = attributes.permissions { files[file]?.permissions = permissions & 0o7777 }
            if let times = attributes.times { files[file]?.times = times }
            return ok
        case .mkdir(_, let path, _):
            guard item(path) == nil else { return status(.failure) }
            create(path, .init(permissions: 0o755, type: 0o040000))
            return ok
        case .rmdir(_, let path):
            guard let file = item(path), file.type == 0o040000 else { return status(.noSuchFile) }
            guard children(of: path).isEmpty else { return status(.failure) }
            paths[path] = nil
            return ok
        case .rename(_, let from, let to):
            guard paths[from] != nil else { return status(.noSuchFile) }
            guard item(to) == nil else { return status(.failure) }
            move(from, to)
            return ok
        case .readlink(_, let path):
            guard let file = item(path), file.type == 0o120000 else { return status(.badMessage) }
            let target = SFTPName(filename: Array(file.content), longname: [], attributes: SFTPAttributes())
            return .name(id: id, names: [target])
        case .symlink(_, let target, let link):
            // The order of OpenSSH.
            guard item(link) == nil else { return status(.failure) }
            create(link, .init(content: Data(target), permissions: 0o777, type: 0o120000))
            return ok
        case .extended(_, let name, let body):
            switch try? SFTPExtendedRequest(name: name, body: body) {
            case .fsync(let handle):
                return file(handle, connection, "fsync") == nil ? status(.failure) : ok
            case .posixRename(let from, let to):
                guard paths[from] != nil else { return status(.noSuchFile) }
                move(from, to)
                return ok
            case .copyData(let source, let offset, let length, let target, let targetOffset):
                guard let source = file(source, connection, "copy-data"),
                    let target = file(target, connection, "copy-data")
                else { return status(.failure) }
                let rest = Data(files[source, default: .init()].content.dropFirst(Int(offset)))
                let content = length == 0 ? rest : Data(rest.prefix(Int(length)))
                write(to: target) { file in
                    if file.content.count < Int(targetOffset) { file.resize(to: Int(targetOffset)) }
                    file.content = file.content.prefix(Int(targetOffset)) + content
                }
                return content.count < length ? status(.endOfFile) : ok
            case .statvfs:
                let statistics = SFTPFileSystemStatistics(
                    blockSize: 4096, fragmentSize: 4096, blocks: 1 << 20, freeBlocks: 1 << 19,
                    availableBlocks: 1 << 19, files: 1000, freeFiles: 500, availableFiles: 500, fileSystemID: 1,
                    flags: 0, maximumNameLength: 255)
                return .extendedReply(id: id, body: statistics.body)
            default: return status(.unsupported)
            }
        default: return status(.unsupported)
        }
    }

    private mutating func open(_ file: Int?, _ connection: Int) -> ScriptedFileServer.Handle {
        var handle = ScriptedFileServer.Handle(connection: connection, number: 0)
        while handles[handle] != nil { handle = .init(connection: connection, number: handle.number + 1) }
        handles[handle] = file
        return handle
    }

    /// The root is always there.
    private func item(_ path: [UInt8]) -> ScriptedFileServer.File? {
        path == bytes("/") ? .init(permissions: 0o755, type: 0o040000) : paths[path].flatMap { files[$0] }
    }

    private func follow(_ path: [UInt8]) -> ScriptedFileServer.File? {
        guard let file = item(path), file.type == 0o120000 else { return item(path) }
        return item(Array(file.content))
    }

    /// Sorted by name.
    private func children(of path: [UInt8]) -> [(name: String, file: ScriptedFileServer.File)] {
        let prefix = path == bytes("/") ? path : path + bytes("/")
        return paths.compactMap { child, file in
            let name = child.dropFirst(prefix.count)
            guard child.starts(with: prefix), !name.isEmpty, !name.contains(UInt8(ascii: "/")) else { return nil }
            return (String(decoding: name, as: UTF8.self), files[file, default: .init()])
        }.sorted { $0.0 < $1.0 }
    }

    /// With all that is in it. Replaces what is at `to`.
    private mutating func move(_ from: [UInt8], _ to: [UInt8]) {
        for (path, file) in paths where path == from || path.starts(with: from + bytes("/")) {
            paths[path] = nil
            paths[to + path.dropFirst(from.count)] = file
        }
    }

    /// A change of the content, which sets the modification time as a real file system does.
    private mutating func write(to file: Int, _ change: (inout ScriptedFileServer.File) -> Void) {
        var changed = files[file, default: .init()]
        change(&changed)
        changed.times.modified = 2_000
        files[file] = changed
    }

    /// The open handle with these bytes.
    private func find(_ bytes: [UInt8], _ connection: Int) -> ScriptedFileServer.Handle? {
        handles.keys.first { $0.connection == connection && $0.bytes == bytes }
    }

    private mutating func file(_ bytes: [UInt8], _ connection: Int, _ request: String) -> Int? {
        if let handle = find(bytes, connection) { return handles[handle] }
        violations.append("\(request) with a handle that is not open")
        return nil
    }
}
