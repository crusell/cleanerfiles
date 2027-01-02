import EngineProtocol
import Foundation
import TransferEngine
import VFS

/// Walks both trees together, breadth-first, and finds the difference of every item.
struct Walk: Sendable {
    /// How many directories, or pairs of them, are read at the same time.
    private static let width = 2

    private let left: ComparedSide
    private let right: ComparedSide
    /// What the mode does with an entry. Only here are the capabilities of both roots known.
    private let modeRules: ModeRules
    private let files: FileComparison
    private let exclusions: Exclusions
    /// Only for the comparison by checksum.
    private let checksum: ChecksumAlgorithm?
    private let counter: Counter

    /// Checks both roots.
    init(
        spec: SyncSpec, left: ComparedSide, right: ComparedSide, progress: @escaping TreeComparison.Progress
    ) async throws {
        var (left, right) = (left, right)
        let connections = [left.connection, right.connection]
        let (first, second) = try await Self.reconnecting(connections) {
            (try await left.checkRoot(), try await right.checkRoot())
        }
        if left.location.fileSystem == right.location.fileSystem,
            Self.overlap(left.location.path, right.location.path, ignoringCase: !first.caseSensitive)
        {
            throw VFSError.unsupported(operation: "syncIntoItself")
        }
        self.left = left
        self.right = right
        modeRules = ModeRules(spec: spec, left: first, right: second)
        files = FileComparison(spec: spec, left: first, right: second)
        exclusions = Exclusions(patterns: spec.exclude, includeHidden: spec.includeHidden)
        counter = Counter(report: progress)
        guard spec.compareBy == .checksum else {
            checksum = nil
            return
        }
        let common = first.checksums.intersection(second.checksums)
        guard let checksum = ChecksumAlgorithm.strongest(of: common) else {
            throw VFSError.unsupported(operation: "checksum")
        }
        self.checksum = checksum
    }

    /// Whether one is the other or lies in it: a sync would then copy or delete one of its own roots. Links are not
    /// followed.
    private static func overlap(_ first: VFSPath, _ second: VFSPath, ignoringCase: Bool) -> Bool {
        zip(first.components, second.components).allSatisfy {
            ignoringCase ? FoldedName($0) == FoldedName($1) : $0.isEquivalent(to: $1)
        }
    }

    /// Whether a connection was lost and is there again.
    var hasReconnected: Bool {
        get async {
            if await left.connection.reconnections > 0 { return true }
            return await right.connection.reconnections > 0
        }
    }

    /// With their actions.
    func entries() async throws -> [SyncPlanEntry] {
        var entries: [SyncPlanEntry] = []
        /// Why Mirror must not delete an item, by the index of its entry.
        var obstacles: [Int: PlanReason] = [:]
        var level = [Directory(names: Names(left: []), content: .both)]
        while !level.isEmpty {
            var next: [Directory] = []
            func add(_ items: [Item]) {
                for var item in items {
                    let index = entries.count
                    item.entry.index = index
                    if var directory = item.directory {
                        directory.entryIndex = index
                        next.append(directory)
                    }
                    obstacles[index] = item.obstacle
                    entries.append(item.entry)
                }
            }
            for (directory, reading) in zip(level, try await read(level)) {
                switch reading {
                case .items(let items):
                    add(items)
                case .contents(let contents, let digest, let kept):
                    guard let index = directory.entryIndex else { continue }
                    entries[index].contents = contents
                    entries[index].contentsDigest = digest
                    // One that may be the source's own is not touched, and nothing in it either.
                    guard let kept, obstacles[index] == nil else { continue }
                    obstacles[index] = .containsExcluded
                    if entries[index].difference != .typeMismatch {
                        // The directory stays, and what else is in it is deleted.
                        entries[index].contents = nil
                        entries[index].contentsDigest = nil
                        add(kept)
                    }
                case .unreadable(let error):
                    guard let index = directory.entryIndex else { throw error }
                    entries[index].markUnreadable(error)
                }
            }
            level = next
        }
        for index in entries.indices { modeRules.decide(&entries[index], obstacle: obstacles[index]) }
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
        enum Content {
            case both
            case only(ModeRules.Side)
        }

        var names: Names
        /// One that is a directory on one side only is summed up.
        var content: Content
        /// What has been read already, by the names on the side that has it.
        var listings: [[FileName]: [Entry]] = [:]
        /// Nil for the roots.
        var entryIndex: Int?
    }

    private struct Item: Sendable {
        var entry: SyncPlanEntry
        /// To be read with the next level.
        var directory: Directory?
        var obstacle: PlanReason?
    }

    private enum Reading: Sendable {
        case items([Item])
        /// `kept`: the items of a directory that Mirror could delete, if anything excluded is in it at any depth.
        case contents(SyncPlanEntry.Contents, digest: UInt64, kept: [Item]?)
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
        try await Self.reconnecting([left.connection, right.connection]) {
            do {
                switch directory.content {
                case .both: return .items(try await items(in: directory.names))
                case .only(let side): return try await contents(of: directory, on: side)
                }
            } catch {
                return .unreadable(try Self.itemError(error))
            }
        }
    }

    /// Does `body` again from its beginning after a connection that was lost in it has been restored. Each connection
    /// decides itself when it gives up, but one that is lost in every attempt is not restored for ever.
    private static func reconnecting<Value>(
        _ connections: [ComparedConnection], _ body: () async throws -> Value
    ) async throws -> Value {
        var attempts = 0
        while true {
            do {
                return try await body()
            } catch let error as VFSError where error.meansLostConnection {
                try Task.checkCancellation()
                attempts += 1
                guard attempts < RetryPolicy.maxAttempts else { throw error }
                for connection in connections { try await connection.restore(after: error) }
            }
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
        async let leftIgnoresCase = left.ignoresCase(in: directory.left)
        async let rightIgnoresCase = right.ignoresCase(in: directory.right)
        let ignoresCase = (try await leftIgnoresCase, try await rightIgnoresCase)
        let listings = (try await leftEntries, try await rightEntries)
        // Before anything is left out, so that an excluded item takes along what belongs to it on the other side.
        let matches = try matchNames(listings.0, listings.1, ignoringCase: ignoresCase.0 || ignoresCase.1)
        // Nil if nothing is deleted.
        let sourceHasOtherEncoding = modeRules.deletingSide.map {
            ($0 == .left ? listings.1 : listings.0).contains { !$0.name.isUTF8 }
        }
        var items: [Item] = []
        items.reserveCapacity(matches.count)
        for (count, match) in matches.enumerated() {
            if count.isMultiple(of: 1_000) { try Task.checkCancellation() }
            if isExcluded(match, in: directory) { continue }
            var item = try await item(for: match, in: directory)
            if let sourceHasOtherEncoding {
                item.obstacle = encodingObstacle(match, sourceHasOtherEncoding: sourceHasOtherEncoding)
            }
            items.append(item)
        }
        await counter.compared(items.count)
        return items
    }

    private func isExcluded(_ match: NameMatch, in directory: Names) -> Bool {
        let (first, second): (Entry?, Entry?) =
            switch match {
            case .left(let entry): (entry, nil)
            case .right(let entry): (nil, entry)
            case .pair(let first, let second): (first, second)
            case .collision(let first, let second): (first, second)
            }
        return first.map { exclusions.excludes($0, in: directory.left) } ?? false
            || second.map { exclusions.excludes($0, in: directory.right) } ?? false
    }

    /// The same name in UTF-8 and in another encoding does not match, so what only the destination has may be the
    /// source's own.
    private func encodingObstacle(_ match: NameMatch, sourceHasOtherEncoding: Bool) -> PlanReason? {
        let name: FileName
        switch (match, modeRules.deletingSide) {
        case (.left(let entry), .left), (.right(let entry), .right): name = entry.name
        default: return nil
        }
        let isDoubtful = sourceHasOtherEncoding ? name.raw.contains { $0 >= 0x80 } : !name.isUTF8
        return isDoubtful ? .nameEncoding : nil
    }

    /// Of everything in a directory that is not one on the other side, at every depth.
    private func contents(of directory: Directory, on side: ModeRules.Side) async throws -> Reading {
        let compared = side == .left ? left : right
        let root = side == .left ? directory.names.left : directory.names.right
        // A directory that is kept is looked at again with each one in it, which must not ask the server again.
        var listings = directory.listings
        var top: [Entry]?
        var digest = FolderDigest()
        let contents = try await folderContents(
            of: root, exclusions: exclusions,
            list: { names in
                if let known = listings[names] { return known }
                await counter.reading(names)
                let listed = try await compared.list(names)
                if side == modeRules.deletingSide { listings[names] = listed }
                return listed
            },
            visit: { names, entries in
                if top == nil { top = entries }
                digest.add(entries, in: names.dropFirst(root.count))
            })
        guard contents.excluded > 0, side == modeRules.deletingSide else {
            return .contents(contents, digest: digest.value, kept: nil)
        }
        let kept = (top ?? []).map { entry in
            let names = directory.names.appending(entry.name, entry.name)
            var item = side == .left ? item(names, entry, nil, .leftOnly) : item(names, nil, entry, .rightOnly)
            item.directory?.listings = listings
            return item
        }
        return .contents(contents, digest: digest.value, kept: kept)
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
                let (first, second, difference) = try await compared(first, second, at: names)
                return item(names, first, second, difference)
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
            case (true, false): .only(.left)
            case (false, true): .only(.right)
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

    /// The entries are those that were compared: with a more precise time or the target of a link, if the listing did not
    /// have them.
    private func compared(
        _ first: Entry, _ second: Entry, at names: Names
    ) async throws -> (Entry, Entry, SyncPlanEntry.Difference) {
        if first.kind == .symlink || second.kind == .symlink {
            async let leftEntry = left.withTarget(first, at: names.left)
            async let rightEntry = right.withTarget(second, at: names.right)
            let (first, second) = (try await leftEntry, try await rightEntry)
            let target = first.comparableTarget
            let isSame = first.kind == second.kind && target != nil && target == second.comparableTarget
            return (first, second, isSame ? .identical : .typeMismatch)
        }
        guard first.kind == second.kind else { return (first, second, .typeMismatch) }
        // What is in a directory has entries of its own. Devices and sockets have nothing that could be copied.
        guard first.kind == .file else { return (first, second, .identical) }
        if files.needsPreciseTimes(first, second) {
            async let leftEntry = left.withPreciseTime(first, at: names.left)
            async let rightEntry = right.withPreciseTime(second, at: names.right)
            let (first, second) = (try await leftEntry, try await rightEntry)
            return (first, second, files.difference(first, second, hasSameChecksum: nil))
        }
        let hasSameChecksum = try await hasSameChecksum(first, second, at: names)
        return (first, second, files.difference(first, second, hasSameChecksum: hasSameChecksum))
    }

    /// Nil when the comparison is not by checksum.
    private func hasSameChecksum(_ first: Entry, _ second: Entry, at names: Names) async throws -> Bool? {
        guard let checksum else { return nil }
        if let size = first.size, let other = second.size, size != other { return false }
        await counter.reading(names.left)
        async let leftSum = left.checksum(names.left, checksum)
        async let rightSum = right.checksum(names.right, checksum)
        let sums = (try await leftSum, try await rightSum)
        return sums.0 == sums.1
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

extension FileName {
    fileprivate var isUTF8: Bool {
        raw.allSatisfy { $0 < 0x80 } || String(validating: raw, as: UTF8.self) != nil
    }
}
