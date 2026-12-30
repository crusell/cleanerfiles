import Foundation
import VFS

/// The tree behind `InMemoryFileSystem` and its views. Capabilities come with each call, because the views differ.
actor InMemoryStore {
    private static let maxSymlinkHops = 40

    private final class Node {
        var name: FileName
        let kind: Entry.Kind
        var data = Data()
        var target = ""
        var modified: Timestamp
        var created: Timestamp
        var mode: UInt16
        private(set) var children: [Data: Node] = [:]
        /// Case-folded name to the names that fold to it, for lookups that ignore case.
        private var folded: [Data: [Data]] = [:]

        init(_ name: FileName, _ kind: Entry.Kind, time: Timestamp) {
            self.name = name
            self.kind = kind
            modified = time
            created = time
            mode =
                switch kind {
                case .directory: 0o755
                case .symlink: 0o777
                case .file, .other: 0o644
                }
        }

        func child(_ name: FileName, caseSensitive: Bool) -> Node? {
            if let exact = children[name.raw] { return exact }
            if caseSensitive { return nil }
            return folded[Self.fold(name.raw)]?.first.flatMap { children[$0] }
        }

        func add(_ node: Node) {
            children[node.name.raw] = node
            folded[Self.fold(node.name.raw), default: []].append(node.name.raw)
        }

        func remove(_ node: Node) {
            children[node.name.raw] = nil
            let key = Self.fold(node.name.raw)
            folded[key]?.removeAll { $0 == node.name.raw }
            if folded[key]?.isEmpty == true { folded[key] = nil }
        }

        private static func fold(_ raw: Data) -> Data {
            String(validating: raw, as: UTF8.self).map { Data($0.lowercased().utf8) } ?? raw
        }
    }

    /// Where a path leads once its symlinks are followed.
    private struct Resolved {
        var parent: Node?  // nil for the root
        var node: Node?  // nil when only the last component is missing
        var name: FileName
        var path: VFSPath  // the stored spelling, with no symlinks in the parents
    }

    /// Whole parts of an interrupted write, for sinks that publish atomically.
    private struct Upload {
        var path: VFSPath
        var data: Data
    }

    private struct SinkState {
        var path: VFSPath
        var options: WriteOptions
        var capabilities: Capabilities
        /// The visible file that the bytes go to, or nil when they are held in `buffer` until `finish`.
        var node: Node?
        var buffer = Data()
    }

    private let precision: Timestamp.Precision
    private let partSize: Int
    private let root: Node
    private var denied: Set<VFSPath> = []
    private var sinks: [Int: SinkState] = [:]
    private var nextSink = 0
    /// By the number that is their id. A higher number is a newer upload.
    private var uploads: [Int: Upload] = [:]
    private var nextUpload = 0
    /// The upload of each sink that has one, also after `abort` while its parts are kept.
    private var sinkUploads: [Int: Int] = [:]

    init(precision: Timestamp.Precision, partSize: Int) {
        self.precision = precision
        self.partSize = partSize
        root = Node(FileName(raw: Data("/".utf8)), .directory, time: Self.now(precision))
    }

    // MARK: - Times

    private static func truncated(_ time: Timestamp, to precision: Timestamp.Precision) -> Timestamp {
        let unit = precision.seconds
        let remainder = ((time.seconds % unit) + unit) % unit
        return Timestamp(
            seconds: time.seconds - remainder, nanoseconds: precision == .nanosecond ? time.nanoseconds : 0,
            precision: precision, zoneKnown: true)
    }

    private static func now(_ precision: Timestamp.Precision) -> Timestamp {
        let interval = Date().timeIntervalSince1970
        let seconds = interval.rounded(.down)
        let time = Timestamp(
            seconds: Int64(seconds), nanoseconds: Int32((interval - seconds) * 1e9), precision: .nanosecond,
            zoneKnown: true)
        return truncated(time, to: precision)
    }

    private func newNode(_ name: FileName, _ kind: Entry.Kind) -> Node {
        Node(name, kind, time: Self.now(precision))
    }

    // MARK: - Paths

    /// Follows symlinks in the parents, and in the last component when `followLast` is true.
    /// Errors name `path` as the caller gave it.
    private func resolve(_ path: VFSPath, followLast: Bool, _ capabilities: Capabilities) throws -> Resolved {
        var pending = Array(path.components.reversed())
        var trail: [Node] = [root]  // the directories from the root to the one being searched
        var hops = 0
        while let name = pending.popLast() {
            let directory = trail[trail.count - 1]
            if name.raw == Data(".".utf8) { continue }
            if name.raw == Data("..".utf8) {
                if trail.count > 1 { trail.removeLast() }
                continue
            }
            let node = directory.child(name, caseSensitive: capabilities.caseSensitive)
            if let node, node.kind == .symlink, followLast || !pending.isEmpty {
                hops += 1
                guard hops <= Self.maxSymlinkHops else { throw VFSError.notFound(path) }
                if node.target.hasPrefix("/") { trail = [root] }
                pending += node.target.split(separator: "/").reversed().map { FileName(raw: Data($0.utf8)) }
                continue
            }
            if pending.isEmpty {
                return Resolved(
                    parent: directory, node: node, name: node?.name ?? name,
                    path: try self.path(trail, node?.name ?? name))
            }
            guard let node else { throw VFSError.notFound(path) }
            guard node.kind == .directory else { throw VFSError.notADirectory(path) }
            trail.append(node)
        }
        // The root, or a symlink target that ends in `.`, `..` or `/`.
        let node = trail.removeLast()
        guard let parent = trail.last else { return Resolved(node: node, name: node.name, path: .root) }
        return Resolved(parent: parent, node: node, name: node.name, path: try self.path(trail, node.name))
    }

    private func path(_ trail: [Node], _ name: FileName) throws -> VFSPath {
        try VFSPath(components: trail.dropFirst().map(\.name) + [name])
    }

    /// As `resolve`, for an operation that needs the entry to exist and to be permitted.
    private func existing(_ path: VFSPath, followLast: Bool, _ capabilities: Capabilities) throws -> (Node, Resolved) {
        let resolved = try resolve(path, followLast: followLast, capabilities)
        try permit(resolved, path)
        guard let node = resolved.node else { throw VFSError.notFound(path) }
        return (node, resolved)
    }

    /// The place for a new entry.
    private func vacant(_ path: VFSPath, _ capabilities: Capabilities) throws -> (parent: Node, resolved: Resolved) {
        let resolved = try resolve(path, followLast: false, capabilities)
        try permit(resolved, path)
        guard resolved.node == nil, let parent = resolved.parent else { throw VFSError.alreadyExists(path) }
        return (parent, resolved)
    }

    private func permit(_ resolved: Resolved, _ path: VFSPath) throws {
        if denied.contains(resolved.path) { throw VFSError.permissionDenied(path) }
    }

    private func checkWritable(_ capabilities: Capabilities...) throws {
        if capabilities.contains(where: \.readOnly) { throw VFSError.readOnly }
    }

    func deny(_ path: VFSPath, _ capabilities: Capabilities) {
        denied.insert((try? resolve(path, followLast: false, capabilities))?.path ?? path)
    }

    // MARK: - Reading

    private func entry(_ node: Node, name: FileName, _ capabilities: Capabilities) -> Entry {
        let size: UInt64? =
            switch node.kind {
            case .file: UInt64(node.data.count)
            case .symlink: UInt64(node.target.utf8.count)
            case .directory, .other: nil
            }
        return Entry(
            name: name, kind: node.kind, size: size, modified: node.modified, created: node.created,
            permissions: capabilities.posixPermissions ? POSIXPermissions(mode: node.mode) : nil,
            symlinkTarget: node.kind == .symlink ? node.target : nil,
            isHidden: name.raw.first == UInt8(ascii: "."), backendSpecific: [:])
    }

    func list(_ path: VFSPath, _ capabilities: Capabilities) throws -> [Entry] {
        let (node, _) = try existing(path, followLast: true, capabilities)
        guard node.kind == .directory else { throw VFSError.notADirectory(path) }
        return node.children.values
            .sorted { $0.name.raw.lexicographicallyPrecedes($1.name.raw) }
            .map { entry($0, name: $0.name, capabilities) }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool, _ capabilities: Capabilities) throws -> Entry {
        let resolved = try resolve(path, followLast: followSymlinks, capabilities)
        guard let node = resolved.node else { throw VFSError.notFound(path) }
        // A followed link keeps its own name.
        var name = resolved.name
        if followSymlinks, !path.components.isEmpty {
            name = try resolve(path, followLast: false, capabilities).name
        }
        return entry(node, name: name, capabilities)
    }

    private func file(_ path: VFSPath, _ capabilities: Capabilities) throws -> Node {
        let (node, _) = try existing(path, followLast: true, capabilities)
        // Also a denied link to a permitted file.
        try permit(resolve(path, followLast: false, capabilities), path)
        guard node.kind != .directory else { throw VFSError.isADirectory(path) }
        return node
    }

    func read(_ path: VFSPath, offset: UInt64, _ capabilities: Capabilities) throws -> Data {
        if offset > 0, !capabilities.resumeRead { throw VFSError.unsupported(operation: "resume") }
        return try file(path, capabilities).data
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm, _ capabilities: Capabilities) throws -> Data {
        guard capabilities.checksums.contains(algorithm) else { throw VFSError.unsupported(operation: "checksum") }
        return Digest.of(try file(path, capabilities).data, algorithm)
    }

    // MARK: - Writing

    func openSink(_ path: VFSPath, _ options: WriteOptions, _ capabilities: Capabilities) throws -> Int {
        try checkWritable(capabilities)
        if case .resume = options.mode, !capabilities.resumeWrite {
            throw VFSError.unsupported(operation: "resume")
        }
        var resolved = try resolve(path, followLast: false, capabilities)
        if options.mode != .create, resolved.node?.kind == .symlink {
            try permit(resolved, path)
            resolved = try resolve(path, followLast: true, capabilities)
        }
        try permit(resolved, path)
        // First, as on S3: the upload goes also if a directory has taken the name.
        if options.mode == .truncate, let number = options.uploadID.flatMap({ upload($0, of: resolved.path) }) {
            uploads[number] = nil
        }
        if resolved.node?.kind == .directory { throw VFSError.isADirectory(path) }
        guard let parent = resolved.parent else { throw VFSError.isADirectory(path) }

        var state = SinkState(path: resolved.path, options: options, capabilities: capabilities)
        var continued: Int?
        switch options.mode {
        case .create:
            if resolved.node != nil { throw VFSError.alreadyExists(path) }
            // Every upload is left alone, except by a view that cannot resume writes: such a server keeps none.
            if !capabilities.resumeWrite { uploads = uploads.filter { $0.value.path != resolved.path } }
        case .truncate: break
        case .resume(let offset):
            let current: Data
            if capabilities.sinkPublishesAtomically {
                // As on S3 (`protocols.md` section 7.4): a finished file cannot be continued, nor an upload without its id.
                continued = options.uploadID.flatMap { upload($0, of: resolved.path) }
                guard let kept = continued.flatMap({ uploads[$0] })?.data else {
                    throw VFSError.unsupported(operation: "resume")
                }
                current = kept
            } else {
                guard let node = resolved.node else { throw VFSError.notFound(path) }
                current = node.data
            }
            // No other case says "wrong offset".
            guard UInt64(current.count) == offset else {
                throw VFSError.unsupported(operation: "resume at an offset that is not the current length")
            }
            if capabilities.sinkPublishesAtomically { state.buffer = current }
        }
        if !capabilities.sinkPublishesAtomically {
            let node = resolved.node ?? newNode(resolved.name, .file)
            if resolved.node == nil { parent.add(node) }
            if options.mode == .truncate || options.mode == .create { node.data = Data() }
            node.modified = Self.now(precision)
            state.node = node
        }
        nextSink += 1
        sinks[nextSink] = state
        if let continued {
            sinkUploads[nextSink] = continued
        } else if let size = options.expectedSize, size > partSize {
            nameUpload(of: nextSink)
        }
        return nextSink
    }

    /// Gives the sink an upload, if it is one that keeps parts.
    private func nameUpload(of handle: Int) {
        guard let capabilities = sinks[handle]?.capabilities, capabilities.sinkPublishesAtomically,
            capabilities.resumeWrite
        else { return }
        nextUpload += 1
        sinkUploads[handle] = nextUpload
    }

    /// The number of the kept upload `id`, if it is one of `path`.
    private func upload(_ id: String, of path: VFSPath) -> Int? {
        Int(id).flatMap { uploads[$0]?.path == path ? $0 : nil }
    }

    private func newestUpload(of path: VFSPath) -> Int? {
        uploads.filter { $0.value.path == path }.keys.max()
    }

    func uploadID(_ handle: Int) -> String? {
        sinkUploads[handle].map(String.init)
    }

    func write(_ handle: Int, _ data: Data) throws {
        // The state is changed in place: a copy of it would make every append copy the whole buffer.
        guard sinks[handle] != nil else { throw VFSError.unsupported(operation: "write") }
        if let node = sinks[handle]?.node {
            node.data.append(data)
        } else {
            sinks[handle]?.buffer.append(data)
            if sinkUploads[handle] == nil, (sinks[handle]?.buffer.count ?? 0) >= partSize { nameUpload(of: handle) }
        }
    }

    func finish(_ handle: Int) throws {
        guard let state = sinks.removeValue(forKey: handle) else { throw VFSError.unsupported(operation: "finish") }
        let node: Node
        if let visible = state.node {
            node = visible
        } else {
            let resolved = try resolve(state.path, followLast: false, state.capabilities)
            if state.options.mode == .create, resolved.node != nil { throw VFSError.alreadyExists(state.path) }
            if resolved.node?.kind == .directory { throw VFSError.isADirectory(state.path) }
            node = resolved.node ?? newNode(resolved.name, .file)
            if resolved.node == nil { resolved.parent?.add(node) }
            node.data = state.buffer
            if let number = sinkUploads.removeValue(forKey: handle) { uploads[number] = nil }
        }
        node.modified = Self.now(precision)
        if state.capabilities.setModifiedOnWrite, let modified = state.options.modified {
            node.modified = Self.truncated(modified, to: precision)
        }
        if state.capabilities.posixPermissions, let mode = state.options.permissions {
            node.mode = mode
        }
    }

    func abort(_ handle: Int) {
        guard let state = sinks.removeValue(forKey: handle) else { return }
        if let node = state.node {
            if !state.capabilities.resumeWrite,
                let resolved = try? resolve(state.path, followLast: false, state.capabilities), resolved.node === node
            {
                resolved.parent?.remove(node)
            }
        } else if let number = sinkUploads[handle] {
            let whole = state.buffer.count / partSize * partSize
            if whole > 0 {
                uploads[number] = Upload(path: state.path, data: state.buffer.prefix(whole))
            } else {
                sinkUploads[handle] = nil
            }
        }
    }

    /// Of the upload `uploadID`, or of the newest one of the path.
    func resumableOffset(_ path: VFSPath, uploadID: String? = nil, _ capabilities: Capabilities) -> UInt64? {
        guard capabilities.sinkPublishesAtomically, capabilities.resumeWrite,
            let resolved = try? resolve(path, followLast: false, capabilities)
        else { return nil }
        let number =
            if let uploadID { upload(uploadID, of: resolved.path) } else { newestUpload(of: resolved.path) }
        return number.flatMap { uploads[$0] }.map { UInt64($0.data.count) }
    }

    // MARK: - Changing the tree

    func createDirectory(_ path: VFSPath, _ capabilities: Capabilities) throws {
        try checkWritable(capabilities)
        let (parent, resolved) = try vacant(path, capabilities)
        parent.add(newNode(resolved.name, .directory))
    }

    func createSymlink(_ path: VFSPath, target: String, _ capabilities: Capabilities) throws {
        try checkWritable(capabilities)
        guard capabilities.symlinks else { throw VFSError.unsupported(operation: "createSymlink") }
        let (parent, resolved) = try vacant(path, capabilities)
        let node = newNode(resolved.name, .symlink)
        node.target = target
        parent.add(node)
    }

    /// With `isDirectory`, only an entry of that kind is removed.
    func remove(_ path: VFSPath, isDirectory: Bool? = nil, _ capabilities: Capabilities) throws {
        try checkWritable(capabilities)
        let (node, resolved) = try existing(path, followLast: false, capabilities)
        guard let parent = resolved.parent else { throw VFSError.permissionDenied(path) }
        if let isDirectory, isDirectory != (node.kind == .directory) {
            throw isDirectory ? VFSError.notADirectory(path) : VFSError.isADirectory(path)
        }
        guard node.children.isEmpty else { throw VFSError.directoryNotEmpty(path) }
        parent.remove(node)
        uploads = uploads.filter { !$0.value.path.components.starts(with: resolved.path.components) }
    }

    func rename(
        _ from: VFSPath, to: VFSPath, overwrite: Bool, _ fromCapabilities: Capabilities,
        _ toCapabilities: Capabilities
    ) throws {
        try checkWritable(fromCapabilities, toCapabilities)
        let (node, source) = try existing(from, followLast: false, fromCapabilities)
        guard let sourceParent = source.parent else { throw VFSError.permissionDenied(from) }
        let target = try resolve(to, followLast: false, toCapabilities)
        try permit(target, to)
        guard let targetParent = target.parent, let name = to.components.last else {
            throw VFSError.alreadyExists(to)
        }
        if target.path.components.count > source.path.components.count,
            target.path.components.starts(with: source.path.components)
        {
            throw VFSError.unsupported(operation: "rename")
        }
        if let replaced = target.node, replaced !== node {
            guard overwrite else { throw VFSError.alreadyExists(to) }
            if replaced.kind == .directory, node.kind != .directory { throw VFSError.isADirectory(to) }
            if replaced.kind != .directory, node.kind == .directory { throw VFSError.notADirectory(to) }
            guard replaced.children.isEmpty else { throw VFSError.directoryNotEmpty(to) }
            targetParent.remove(replaced)
        }
        sourceParent.remove(node)
        node.name = name
        targetParent.add(node)
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges, _ capabilities: Capabilities) throws {
        try checkWritable(capabilities)
        // In the order of `AttributeChanges`.
        let refused = [
            ("modified", changes.modified != nil && !capabilities.setModified),
            ("created", changes.created != nil),
            ("permissions", changes.permissions != nil && !capabilities.posixPermissions),
            ("owner", changes.owner != nil),
            ("group", changes.group != nil),
            ("locked", changes.locked != nil),
            ("tags", changes.tags != nil),
        ].first { $0.1 }
        if let refused { throw VFSError.unsupported(operation: refused.0) }
        let (node, _) = try existing(path, followLast: true, capabilities)
        if let modified = changes.modified { node.modified = Self.truncated(modified, to: precision) }
        if let mode = changes.permissions { node.mode = mode }
    }

    func copy(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (UInt64) -> Void)?, _ fromCapabilities: Capabilities,
        _ toCapabilities: Capabilities
    ) throws {
        try checkWritable(toCapabilities)
        guard fromCapabilities.copyWithinFileSystem, toCapabilities.copyWithinFileSystem else {
            throw VFSError.unsupported(operation: "copyWithinFileSystem")
        }
        let source = try file(from, fromCapabilities)
        let (parent, resolved) = try vacant(to, toCapabilities)
        let copy = newNode(resolved.name, .file)
        copy.data = source.data
        copy.modified = source.modified
        copy.mode = source.mode
        parent.add(copy)
        var done = 0
        while done < source.data.count {
            done = min(done + partSize, source.data.count)
            progress?(UInt64(done))
        }
    }

    func trash(_ path: VFSPath, _ capabilities: Capabilities) throws -> VFSPath {
        try checkWritable(capabilities)
        guard capabilities.trash else { throw VFSError.unsupported(operation: "trash") }
        let (node, source) = try existing(path, followLast: false, capabilities)
        guard let parent = source.parent else { throw VFSError.permissionDenied(path) }
        let trashName = FileName(raw: Data(".Trash".utf8))
        let trash = root.child(trashName, caseSensitive: true) ?? newNode(trashName, .directory)
        guard trash.kind == .directory else { throw VFSError.notADirectory(path) }
        guard node !== trash else { throw VFSError.unsupported(operation: "trash") }
        if root.child(trashName, caseSensitive: true) == nil { root.add(trash) }
        var name = node.name
        var number = 1
        while trash.child(name, caseSensitive: capabilities.caseSensitive) != nil {
            number += 1
            name = FileName(raw: node.name.raw + Data(" \(number)".utf8))
        }
        parent.remove(node)
        node.name = name
        trash.add(node)
        return try VFSPath(components: [trashName, name])
    }
}
