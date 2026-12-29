import EngineProtocol
import Foundation
import TransferEngine
import VFS

/// Compares two directory trees (transfers.md section 18.3). It changes nothing on either side.
///
/// Every entry has the action `skip`: the action follows from the mode.
package struct TreeComparison: Sendable {
    package struct Result: Sendable {
        package var plan: SyncPlan
        package var entries: [SyncPlanEntry]
    }

    /// Items compared so far, and the path that is being read, below both roots.
    package typealias Progress = @Sendable (_ itemsCompared: Int, _ currentPath: VFSPath) async -> Void

    /// How many pairs of directories are read at the same time.
    private static let width = 2

    private let spec: SyncSpec
    private let left: any FileSystem
    private let right: any FileSystem

    package init(spec: SyncSpec, left: any FileSystem, right: any FileSystem) {
        self.spec = spec
        self.left = left
        self.right = right
    }

    /// Throws for a root that is missing, not a directory or not readable, and for a connection that fails.
    /// An item that cannot be read is an entry of its own.
    package func run(id: SyncPlanID, createdAt: Date, progress: @escaping Progress = { _, _ in }) async throws
        -> Result
    {
        let rules = try await checkRoots()
        let counter = Counter(report: progress)
        var entries: [SyncPlanEntry] = []
        var level = [DirectoryPair(left: spec.left.path, right: spec.right.path)]
        while !level.isEmpty {
            var next: [DirectoryPair] = []
            for (pair, listing) in zip(level, try await compare(level, rules, counter)) {
                switch listing {
                case .compared(let items):
                    for var item in items {
                        item.entry.index = entries.count
                        if var directory = item.directory {
                            directory.entryIndex = entries.count
                            next.append(directory)
                        }
                        entries.append(item.entry)
                    }
                case .unreadable(let error):
                    guard let index = pair.entryIndex else { throw error }
                    entries[index].markUnreadable(error)
                }
            }
            level = next
        }
        let plan = SyncPlan(
            id: id, spec: spec, createdAt: createdAt, reconnectedDuringCompare: false,
            counts: SyncPlan.Counts(of: entries))
        return Result(plan: plan, entries: entries)
    }

    // MARK: - Roots

    /// What follows from the capabilities of both sides.
    private struct Rules: Sendable {
        var ignoresCase: Bool
        /// Only for the comparison by checksum.
        var checksum: ChecksumAlgorithm?
    }

    private func checkRoots() async throws -> Rules {
        async let leftCapabilities = checkRoot(spec.left.path, on: left)
        async let rightCapabilities = checkRoot(spec.right.path, on: right)
        let (first, second) = (try await leftCapabilities, try await rightCapabilities)
        var rules = Rules(ignoresCase: !first.caseSensitive || !second.caseSensitive)
        if spec.compareBy == .checksum {
            let common = first.checksums.intersection(second.checksums)
            let strongestFirst: [ChecksumAlgorithm] = [.sha256, .sha1, .md5, .crc32c, .crc32]
            guard let checksum = strongestFirst.first(where: common.contains) else {
                throw VFSError.unsupported(operation: "checksum")
            }
            rules.checksum = checksum
        }
        return rules
    }

    private func checkRoot(_ path: VFSPath, on fileSystem: any FileSystem) async throws -> Capabilities {
        guard try await fileSystem.stat(path, followSymlinks: true).kind == .directory else {
            throw VFSError.notADirectory(path)
        }
        return try await fileSystem.capabilities(at: path)
    }

    // MARK: - Directories

    private struct DirectoryPair: Sendable {
        var left: VFSPath
        var right: VFSPath
        /// Below the roots.
        var leftNames: [FileName] = []
        var rightNames: [FileName] = []
        /// Nil for the roots.
        var entryIndex: Int?
    }

    private struct Item: Sendable {
        var entry: SyncPlanEntry
        /// To be compared in the next level.
        var directory: DirectoryPair?
    }

    private enum Listing: Sendable {
        case compared([Item])
        case unreadable(VFSError)
    }

    /// In the order of `pairs`, so that a plan does not depend on which directory was faster.
    private func compare(_ pairs: [DirectoryPair], _ rules: Rules, _ counter: Counter) async throws -> [Listing] {
        try await withThrowingTaskGroup(of: (Int, Listing).self) { group in
            var listings: [Listing?] = Array(repeating: nil, count: pairs.count)
            var waiting = pairs.enumerated().makeIterator()
            func startNext() {
                guard let (index, pair) = waiting.next() else { return }
                group.addTask { (index, try await compare(pair, rules, counter)) }
            }
            for _ in 0..<Self.width { startNext() }
            while let (index, listing) = try await group.next() {
                listings[index] = listing
                startNext()
            }
            return listings.compactMap(\.self)
        }
    }

    private func compare(_ pair: DirectoryPair, _ rules: Rules, _ counter: Counter) async throws -> Listing {
        await counter.reading(pair.leftNames)
        async let leftEntries = Self.list(pair.left, on: left)
        async let rightEntries = Self.list(pair.right, on: right)
        let entries: ([Entry], [Entry])
        do {
            entries = (try await leftEntries, try await rightEntries)
        } catch {
            return .unreadable(try Self.itemError(error))
        }
        var items: [Item] = []
        items.reserveCapacity(max(entries.0.count, entries.1.count))
        for (count, match) in try matchNames(entries.0, entries.1, ignoringCase: rules.ignoresCase).enumerated() {
            if count.isMultiple(of: 1_000) { try Task.checkCancellation() }
            items.append(try await item(for: match, in: pair, rules, counter))
        }
        await counter.compared(items.count)
        return .compared(items)
    }

    /// Fails for a name that would lead out of the directory.
    private static func list(_ directory: VFSPath, on fileSystem: any FileSystem) async throws -> [Entry] {
        var entries: [Entry] = []
        for try await batch in fileSystem.list(directory) {
            for entry in batch where !entry.name.isPathComponent { throw VFSError.nameInvalid(entry.name.display) }
            entries += batch
        }
        // A stream that is cancelled ends without an error.
        try Task.checkCancellation()
        return entries
    }

    /// Rethrows an error that says nothing about the item.
    private static func itemError(_ error: any Error) throws -> VFSError {
        guard let error = error as? VFSError, !error.isRetryable, !error.concernsConnection else { throw error }
        return error
    }

    // MARK: - Items

    private func item(
        for match: NameMatch, in pair: DirectoryPair, _ rules: Rules, _ counter: Counter
    ) async throws -> Item {
        switch match {
        case .left(let entry):
            return Item(entry: try await oneSided(entry, .leftOnly, in: pair, counter))
        case .right(let entry):
            return Item(entry: try await oneSided(entry, .rightOnly, in: pair, counter))
        case .collision(let first, let second):
            var item = Self.entry(first, second, .caseCollision, in: pair)
            item.isConflict = true
            return Item(entry: item)
        case .pair(let first, let second):
            var item = Item(entry: Self.entry(first, second, .identical, in: pair))
            if first.kind == .directory, second.kind == .directory {
                item.directory = DirectoryPair(
                    left: try pair.left.appending(first.name), right: try pair.right.appending(second.name),
                    leftNames: pair.leftNames + [first.name], rightNames: pair.rightNames + [second.name])
                return item
            }
            do {
                item.entry.difference = try await difference(first, second, in: pair, rules, counter)
            } catch {
                item.entry.markUnreadable(try Self.itemError(error))
            }
            return item
        }
    }

    /// The caller has at least one of the two.
    private static func entry(
        _ left: Entry?, _ right: Entry?, _ difference: SyncPlanEntry.Difference, in pair: DirectoryPair
    ) -> SyncPlanEntry {
        let leftPath = left.map { pair.leftNames + [$0.name] }
        let rightPath = right.map { pair.rightNames + [$0.name] }
        return SyncPlanEntry(
            index: 0, relativePath: leftPath ?? rightPath ?? [], rightPath: leftPath == rightPath ? nil : rightPath,
            kind: (left ?? right)?.kind ?? .other, left: left, right: right, difference: difference, action: .skip,
            isConflict: false)
    }

    private func oneSided(
        _ entry: Entry, _ difference: SyncPlanEntry.Difference, in pair: DirectoryPair, _ counter: Counter
    ) async throws -> SyncPlanEntry {
        let isLeft = difference == .leftOnly
        var item = Self.entry(isLeft ? entry : nil, isLeft ? nil : entry, difference, in: pair)
        guard entry.kind == .directory else { return item }
        do {
            item.contents = try await Self.contents(
                of: (isLeft ? pair.left : pair.right).appending(entry.name), on: isLeft ? left : right,
                names: item.relativePath, counter)
        } catch {
            item.markUnreadable(try Self.itemError(error))
        }
        return item
    }

    private static func contents(
        of directory: VFSPath, on fileSystem: any FileSystem, names: [FileName], _ counter: Counter
    ) async throws -> SyncPlanEntry.Contents {
        var contents = SyncPlanEntry.Contents()
        var waiting = [(path: directory, names: names)]
        while let (path, names) = waiting.popLast() {
            await counter.reading(names)
            for entry in try await list(path, on: fileSystem) {
                contents.items += 1
                contents.bytes += entry.kind == .file ? entry.size ?? 0 : 0
                if entry.kind == .directory {
                    waiting.append((try path.appending(entry.name), names + [entry.name]))
                }
            }
        }
        return contents
    }

    // MARK: - Files and links

    private func difference(
        _ first: Entry, _ second: Entry, in pair: DirectoryPair, _ rules: Rules, _ counter: Counter
    ) async throws -> SyncPlanEntry.Difference {
        guard first.kind == second.kind else { return .typeMismatch }
        switch first.kind {
        case .symlink:
            async let leftTarget = Self.target(of: first, in: pair.left, on: left)
            async let rightTarget = Self.target(of: second, in: pair.right, on: right)
            let targets = (try await leftTarget, try await rightTarget)
            return targets.0 != nil && targets.0 == targets.1 ? .identical : .typeMismatch
        case .file:
            return try await hasSameContent(first, second, in: pair, rules, counter)
                ? .identical : Self.newer(first, second)
        case .directory, .other:
            // Devices and sockets have nothing that could be compared or copied.
            return .identical
        }
    }

    /// Not every listing has the targets of its links.
    private static func target(
        of link: Entry, in directory: VFSPath, on fileSystem: any FileSystem
    ) async throws -> [UInt8]? {
        let target =
            if let known = link.symlinkTarget {
                known
            } else {
                try await fileSystem.stat(directory.appending(link.name), followSymlinks: false).symlinkTarget
            }
        // Two texts that only look the same are different targets.
        return target.map { Array($0.utf8) }
    }

    /// An unknown size is not equal to any other.
    private func hasSameContent(
        _ first: Entry, _ second: Entry, in pair: DirectoryPair, _ rules: Rules, _ counter: Counter
    ) async throws -> Bool {
        switch spec.compareBy {
        case .sizeAndModified:
            return first.size != nil && first.size == second.size
                && TimeOrder(of: first.modified, comparedTo: second.modified) == .equal
        case .sizeOnly:
            return first.size != nil && first.size == second.size
        case .checksum:
            guard let algorithm = rules.checksum else { return false }
            if let size = first.size, let other = second.size, size != other { return false }
            await counter.reading(pair.leftNames + [first.name])
            async let leftSum = left.checksum(pair.left.appending(first.name), algorithm: algorithm)
            async let rightSum = right.checksum(pair.right.appending(second.name), algorithm: algorithm)
            let sums = (try await leftSum, try await rightSum)
            return sums.0 == sums.1
        }
    }

    /// Of two files that differ.
    private static func newer(_ first: Entry, _ second: Entry) -> SyncPlanEntry.Difference {
        switch TimeOrder(of: first.modified, comparedTo: second.modified) {
        case .newer: .leftNewer
        case .older: .rightNewer
        case .equal, .undetermined: .differentUndetermined
        }
    }
}

/// Counts for both directories that are read at a time.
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
        isConflict = true
    }
}

extension SyncPlan.Counts {
    /// What does not depend on the mode.
    fileprivate init(of entries: [SyncPlanEntry]) {
        self.init()
        for entry in entries {
            switch entry.difference {
            case .identical: identical += 1
            case .unreadable: error += 1
            default: conflict += entry.isConflict ? 1 : 0
            }
        }
    }
}
