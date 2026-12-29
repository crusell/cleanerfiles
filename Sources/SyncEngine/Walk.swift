import EngineProtocol
import Foundation
import TransferEngine
import VFS

/// One of the two trees. Paths are given by their names below its root.
struct ComparedSide: Sendable {
    let fileSystem: any FileSystem
    let root: VFSPath

    func path(_ names: [FileName]) throws -> VFSPath {
        try VFSPath(components: root.components + names)
    }

    func checkRoot() async throws -> Capabilities {
        guard try await fileSystem.stat(root, followSymlinks: true).kind == .directory else {
            throw VFSError.notADirectory(root)
        }
        return try await fileSystem.capabilities(at: root)
    }

    /// Fails for a name that would lead out of the directory.
    func list(_ directory: [FileName]) async throws -> [Entry] {
        var entries: [Entry] = []
        for try await batch in fileSystem.list(try path(directory)) {
            for entry in batch where !entry.name.isPathComponent { throw VFSError.nameInvalid(entry.name.display) }
            entries += batch
        }
        // A stream that is cancelled ends without an error.
        try Task.checkCancellation()
        return entries
    }

    /// Not every listing has the targets of its links.
    func target(of link: Entry, at names: [FileName]) async throws -> [UInt8]? {
        let target =
            if let known = link.symlinkTarget {
                known
            } else {
                try await fileSystem.stat(path(names), followSymlinks: false).symlinkTarget
            }
        // Two texts that only look the same are different targets.
        return target.map { Array($0.utf8) }
    }

    func checksum(_ names: [FileName], _ algorithm: ChecksumAlgorithm) async throws -> Data {
        try await fileSystem.checksum(path(names), algorithm: algorithm)
    }
}

/// Walks both trees together, breadth-first, and finds the difference of every item.
struct Walk: Sendable {
    /// How many directories, or pairs of them, are read at the same time.
    private static let width = 2

    private let left: ComparedSide
    private let right: ComparedSide
    private let compareBy: SyncSpec.Comparison
    private let ignoresCase: Bool
    /// Only for the comparison by checksum.
    private let checksum: ChecksumAlgorithm?
    private let counter: Counter

    /// Checks both roots.
    init(
        compareBy: SyncSpec.Comparison, left: ComparedSide, right: ComparedSide,
        progress: @escaping TreeComparison.Progress
    ) async throws {
        async let leftCapabilities = left.checkRoot()
        async let rightCapabilities = right.checkRoot()
        let (first, second) = (try await leftCapabilities, try await rightCapabilities)
        self.left = left
        self.right = right
        self.compareBy = compareBy
        ignoresCase = !first.caseSensitive || !second.caseSensitive
        counter = Counter(report: progress)
        guard compareBy == .checksum else {
            checksum = nil
            return
        }
        let common = first.checksums.intersection(second.checksums)
        let strongestFirst: [ChecksumAlgorithm] = [.sha256, .sha1, .md5, .crc32c, .crc32]
        guard let checksum = strongestFirst.first(where: common.contains) else {
            throw VFSError.unsupported(operation: "checksum")
        }
        self.checksum = checksum
    }

    func entries() async throws -> [SyncPlanEntry] {
        var entries: [SyncPlanEntry] = []
        var level = [Directory(names: Names(left: []), content: .both)]
        while !level.isEmpty {
            var next: [Directory] = []
            for (directory, reading) in zip(level, try await read(level)) {
                switch reading {
                case .items(let items):
                    for var item in items {
                        item.entry.index = entries.count
                        if var directory = item.directory {
                            directory.entryIndex = entries.count
                            next.append(directory)
                        }
                        entries.append(item.entry)
                    }
                case .contents(let contents):
                    if let index = directory.entryIndex { entries[index].contents = contents }
                case .unreadable(let error):
                    guard let index = directory.entryIndex else { throw error }
                    entries[index].markUnreadable(error)
                }
            }
            level = next
        }
        return entries
    }

    // MARK: - Directories

    /// Where an item is, or would be, below both roots.
    private struct Names: Sendable {
        var left: [FileName]
        /// Nil while it is the same.
        var other: [FileName]?
        var right: [FileName] { other ?? left }

        func appending(_ leftName: FileName, _ rightName: FileName) -> Names {
            let isSame = other == nil && leftName == rightName
            return Names(left: left + [leftName], other: isSame ? nil : right + [rightName])
        }
    }

    private struct Directory: Sendable {
        enum Content { case both, onlyLeft, onlyRight }

        var names: Names
        /// One that is a directory on one side only is summed up.
        var content: Content
        /// Nil for the roots.
        var entryIndex: Int?
    }

    private struct Item: Sendable {
        var entry: SyncPlanEntry
        /// To be read with the next level.
        var directory: Directory?
    }

    private enum Reading: Sendable {
        case items([Item])
        case contents(SyncPlanEntry.Contents)
        case unreadable(VFSError)
    }

    /// In the order of `directories`, so that a plan does not depend on which one was faster.
    private func read(_ directories: [Directory]) async throws -> [Reading] {
        try await withThrowingTaskGroup(of: (Int, Reading).self) { group in
            var readings: [(Int, Reading)] = []
            for (index, directory) in directories.enumerated() {
                if index >= Self.width, let done = try await group.next() { readings.append(done) }
                group.addTask { (index, try await read(directory)) }
            }
            for try await done in group { readings.append(done) }
            return readings.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func read(_ directory: Directory) async throws -> Reading {
        do {
            switch directory.content {
            case .both: return .items(try await items(in: directory.names))
            case .onlyLeft: return .contents(try await contents(of: directory.names.left, on: left))
            case .onlyRight: return .contents(try await contents(of: directory.names.right, on: right))
            }
        } catch {
            return .unreadable(try Self.itemError(error))
        }
    }

    /// Rethrows an error that says nothing about the item.
    private static func itemError(_ error: any Error) throws -> VFSError {
        guard let error = error as? VFSError, !error.isRetryable, !error.concernsConnection else { throw error }
        return error
    }

    private func items(in directory: Names) async throws -> [Item] {
        await counter.reading(directory.left)
        async let leftEntries = left.list(directory.left)
        async let rightEntries = right.list(directory.right)
        let matches = try matchNames(try await leftEntries, try await rightEntries, ignoringCase: ignoresCase)
        var items: [Item] = []
        items.reserveCapacity(matches.count)
        for (count, match) in matches.enumerated() {
            if count.isMultiple(of: 1_000) { try Task.checkCancellation() }
            items.append(try await item(for: match, in: directory))
        }
        await counter.compared(items.count)
        return items
    }

    /// Of everything in a directory, at every depth.
    private func contents(of directory: [FileName], on side: ComparedSide) async throws -> SyncPlanEntry.Contents {
        var contents = SyncPlanEntry.Contents()
        var waiting = [directory]
        while let names = waiting.popLast() {
            await counter.reading(names)
            for entry in try await side.list(names) {
                contents.items += 1
                if entry.kind == .file, let size = entry.size {
                    // A server can send any size.
                    let (sum, isTooMuch) = contents.bytes.addingReportingOverflow(size)
                    contents.bytes = isTooMuch ? .max : sum
                }
                if entry.kind == .directory { waiting.append(names + [entry.name]) }
            }
        }
        return contents
    }

    // MARK: - Items

    private func item(for match: NameMatch, in directory: Names) async throws -> Item {
        switch match {
        case .left(let entry):
            let names = directory.appending(entry.name, entry.name)
            return item(names, entry, nil, .leftOnly)
        case .right(let entry):
            let names = directory.appending(entry.name, entry.name)
            return item(names, nil, entry, .rightOnly)
        case .collision(let first, let second):
            // At least one of them is there.
            guard let name = (first ?? second)?.name else { preconditionFailure("a collision without a name") }
            var collision = item(
                directory.appending(first?.name ?? name, second?.name ?? name), first, second, .caseCollision)
            // It is skipped in every mode.
            collision.directory = nil
            return collision
        case .pair(let first, let second):
            let names = directory.appending(first.name, second.name)
            do {
                return item(names, first, second, try await difference(first, second, at: names))
            } catch {
                var unreadable = item(names, first, second, .unreadable)
                unreadable.entry.markUnreadable(try Self.itemError(error))
                return unreadable
            }
        }
    }

    private func item(
        _ names: Names, _ first: Entry?, _ second: Entry?, _ difference: SyncPlanEntry.Difference
    ) -> Item {
        let content: Directory.Content? =
            switch (first?.kind == .directory, second?.kind == .directory) {
            case (true, true): .both
            case (true, false): .onlyLeft
            case (false, true): .onlyRight
            case (false, false): nil
            }
        return Item(
            entry: SyncPlanEntry(
                index: 0, relativePath: names.left, rightPath: names.other,
                kind: first?.kind ?? second?.kind ?? .other, left: first, right: second, difference: difference,
                action: .skip, isConflict: false),
            directory: content.map { Directory(names: names, content: $0) })
    }

    // MARK: - Files and links

    private func difference(_ first: Entry, _ second: Entry, at names: Names) async throws -> SyncPlanEntry.Difference {
        guard first.kind == second.kind else { return .typeMismatch }
        switch first.kind {
        case .symlink:
            async let leftTarget = left.target(of: first, at: names.left)
            async let rightTarget = right.target(of: second, at: names.right)
            let targets = (try await leftTarget, try await rightTarget)
            return targets.0 != nil && targets.0 == targets.1 ? .identical : .typeMismatch
        case .file:
            let order = TimeOrder(of: first.modified, comparedTo: second.modified)
            if try await hasSameContent(first, second, order, at: names) { return .identical }
            return switch order {
            case .newer: .leftNewer
            case .older: .rightNewer
            case .equal, .undetermined: .differentUndetermined
            }
        case .directory, .other:
            // What is in a directory has entries of its own. Devices and sockets have nothing that could be copied.
            return .identical
        }
    }

    private func hasSameContent(
        _ first: Entry, _ second: Entry, _ order: TimeOrder, at names: Names
    ) async throws -> Bool {
        if let checksum {
            if let size = first.size, let other = second.size, size != other { return false }
            await counter.reading(names.left)
            async let leftSum = left.checksum(names.left, checksum)
            async let rightSum = right.checksum(names.right, checksum)
            let sums = (try await leftSum, try await rightSum)
            return sums.0 == sums.1
        }
        // An unknown size is not equal to any other.
        guard let size = first.size, size == second.size else { return false }
        return compareBy == .sizeOnly || order == .equal
    }
}

/// Counts for all directories that are read at a time.
private actor Counter {
    private let report: TreeComparison.Progress
    private var items = 0

    init(report: @escaping TreeComparison.Progress) {
        self.report = report
    }

    func compared(_ count: Int) { items += count }

    func reading(_ names: [FileName]) async {
        // The names come from listings that have been checked.
        if let path = try? VFSPath(components: names) { await report(items, path) }
    }
}

extension SyncPlanEntry {
    fileprivate mutating func markUnreadable(_ error: VFSError) {
        difference = .unreadable
        self.error = error
    }
}
