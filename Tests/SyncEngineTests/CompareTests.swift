import EngineProtocol
import Foundation
import InMemoryFS
import SyncEngine
import Synchronization
import TestSupport
import Testing
import VFS

@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Sync_Compare {
    // MARK: - Identical trees

    /// Those that the comparison could look at.
    private static let capabilities: [Capabilities] = [true, false].flatMap { caseSensitive in
        [true, false].flatMap { hasTimes in
            [true, false].map { hasLinks in
                var capabilities = Capabilities.inMemoryDefault
                capabilities.caseSensitive = caseSensitive
                capabilities.setModified = hasTimes
                capabilities.setModifiedOnWrite = hasTimes
                capabilities.symlinks = hasLinks
                capabilities.posixPermissions = hasLinks
                capabilities.checksums = [.md5]
                return capabilities
            }
        }
    }

    @Test(
        "Identical trees differ in nothing, for every combination of capabilities",
        arguments: [SyncSpec.Comparison.sizeAndModified, .sizeOnly, .checksum])
    func identicalTrees(comparison: SyncSpec.Comparison) async throws {
        let special = [
            folder("empty"), folder("é", [file("ü"), link("link", to: "../é")]), file("caf\u{E9}"),
            file("zero", size: 0),
        ]
        for tree in [special, TreeBuilder.random(seed: 1), TreeBuilder.random(seed: 2), []] {
            var left = try await Side(tree)
            var right = try await Side(tree)
            for leftCapabilities in Self.capabilities {
                for rightCapabilities in Self.capabilities {
                    left.capabilities = leftCapabilities
                    right.capabilities = rightCapabilities
                    let result = try await compare(left, right, by: comparison)
                    #expect(result.differences == [])
                    #expect(result.plan.counts == SyncPlan.Counts(identical: result.entries.count))
                    #expect(result.entries.allSatisfy { $0.action == .skip && !$0.isConflict })
                }
            }
        }
    }

    // MARK: - Kinds of difference

    @Test("Each kind of difference")
    func differences() async throws {
        let left = try await Side([
            file("left"), file("newer", time(noon + 60)), file("older"), file("unclear", size: 1),
            file("type"), folder("mixed"), link("link", to: "a"), folder("denied"), file("same"),
        ])
        let right = try await Side([
            file("right"), file("newer"), file("older", time(noon + 60)), file("unclear", size: 2),
            folder("type"), link("mixed", to: "a"), link("link", to: "b"), folder("denied"), file("same"),
        ])
        await right.tree.deny(path("denied"))
        let result = try await compare(left, right)
        #expect(
            Set(result.differences) == [
                "left: leftOnly", "right: rightOnly", "newer: leftNewer", "older: rightNewer",
                "unclear: differentUndetermined", "type: typeMismatch", "mixed: typeMismatch", "link: typeMismatch",
                "denied: unreadable",
            ])
        #expect(result.entries.map(\.index) == Array(result.entries.indices))
        let denied = try #require(result.entries.first { $0.difference == .unreadable })
        #expect(denied.error == .permissionDenied(path("denied")))
        #expect(denied.isConflict)
        // One-way: "left" and "newer" are copied; "unclear" and the three of another type are conflicts.
        #expect(
            result.plan.counts
                == SyncPlan.Counts(copy: 1, update: 1, conflict: 4, identical: 1, error: 1, bytesToCopy: 2))
    }

    @Test("A file that differs in size only has the direction of its times")
    func sizes() async throws {
        let left = try await Side([file("a", size: 2, time(noon + 60)), file("b", size: 2)])
        let right = try await Side([file("a", size: 1), file("b", size: 1, time(noon + 60))])
        for comparison in [SyncSpec.Comparison.sizeAndModified, .sizeOnly, .checksum] {
            #expect(try await compare(left, right, by: comparison).differences == ["a: leftNewer", "b: rightNewer"])
        }
        #expect(left.hashed.values.isEmpty)
    }

    @Test("By size only, the times do not matter")
    func sizeOnly() async throws {
        let left = try await Side([file("a", time(noon + 9_999))])
        let right = try await Side([file("a")])
        #expect(try await compare(left, right, by: .sizeOnly).differences == [])
    }

    @Test("An unknown size is not taken for an equal one")
    func unknownSize() async throws {
        var left = try await Side([file("a")])
        left.listed = { _, entries in
            entries.map { $0.with(modified: $0.modified) }
        }
        let right = try await Side([file("a")])
        for (first, second) in [(left, left), (left, right), (right, left)] {
            #expect(try await compare(first, second).differences == ["a: differentUndetermined"])
            #expect(try await compare(first, second, by: .sizeOnly).differences == ["a: differentUndetermined"])
            #expect(try await compare(first, second, by: .checksum).differences == [])
        }
    }

    @Test("Checksums find a file that differs in nothing else, and are made only for equal sizes")
    func checksums() async throws {
        let left = try await Side([
            file("a", size: 64, seed: 1), file("b", size: 9), file("c", size: 64, seed: 1, time(noon + 60)),
        ])
        let right = try await Side([file("a", size: 64, seed: 2), file("b", size: 8), file("c", size: 64, seed: 2)])
        let result = try await compare(left, right, by: .checksum)
        #expect(
            result.differences == ["a: differentUndetermined", "b: differentUndetermined", "c: leftNewer"])
        #expect(left.hashed.values == [path("a"), path("c")])
        #expect(right.hashed.values == [path("a"), path("c")])
    }

    @Test("Without a common algorithm there is no comparison by checksum")
    func noCommonChecksum() async throws {
        var left = try await Side()
        var right = try await Side()
        left.capabilities.checksums = [.md5]
        right.capabilities.checksums = [.sha256]
        await #expect(throws: VFSError.unsupported(operation: "checksum")) {
            try await compare(left, right, by: .checksum)
        }
    }

    @Test("A link without a target in the listing is asked for it")
    func linkTargets() async throws {
        var left = try await Side([link("same", to: "a"), link("other", to: "a")])
        left.listed = { _, entries in
            entries.map { $0.with() }
        }
        let right = try await Side([link("same", to: "a"), link("other", to: "b")])
        #expect(try await compare(left, right).differences == ["other: typeMismatch"])
    }

    @Test("Link targets that cannot be decoded are not taken for equal ones")
    func undecodableTargets() async throws {
        let tree = [link("a", to: "x\u{FFFD}")]
        #expect(try await compare(try await Side(tree), try await Side(tree)).differences == ["a: typeMismatch"])
    }

    // MARK: - Directories

    @Test("Of a name that is listed twice, the later entry counts")
    func listedTwice() async throws {
        var left = try await Side([file("a", size: 2), folder("b", [file("x", size: 2)])])
        left.listed = { _, entries in entries.map { $0.with(size: 9) } + entries }
        let right = try await Side([file("a", size: 2)])
        let result = try await compare(left, right, by: .sizeOnly)
        #expect(result.differences == ["b: leftOnly"])
        #expect(
            result.entries.last?.contents
                == SyncPlanEntry.Contents(items: 1, bytes: 2, newest: time(noon, .nanosecond)))
    }

    @Test("Roots of which one is the other or lies in it are refused", arguments: [true, false])
    func overlappingRoots(ignoringCase: Bool) async throws {
        var side = try await Side([folder("a", [folder("b")]), folder("A"), folder("ab")])
        side.capabilities.caseSensitive = !ignoringCase
        func compareRoots(_ left: VFSPath, _ right: VFSPath) async throws {
            let spec = SyncSpec(
                left: Location(fileSystem: .local, path: left), right: Location(fileSystem: .local, path: right))
            _ = try await compare(spec, side, side)
        }
        for (left, right) in [(path("a"), path("a", "b")), (path("a", "b"), .root), (path("a"), path("a"))] {
            await #expect(throws: VFSError.unsupported(operation: "syncIntoItself")) {
                try await compareRoots(left, right)
            }
        }
        try await compareRoots(path("a"), path("ab"))
        if ignoringCase {
            await #expect(throws: VFSError.unsupported(operation: "syncIntoItself")) {
                try await compareRoots(path("A"), path("a", "b"))
            }
        } else {
            try await compareRoots(path("A"), path("a", "b"))
        }
    }

    @Test("A connection gets no more operations at a time than it allows", arguments: [1, 2])
    func operationLimit(limit: Int) async throws {
        let folders = (0..<4).map { folder("\($0)", [file("x"), folder("only \($0)")]) }
        var side = try await Side([folder("left", folders + [folder("more", folders)]), folder("right", folders)])
        side.capabilities.maxConcurrentOperations = limit
        let running = Mutex((now: 0, most: 0))
        side.listed = { _, entries in
            running.withLock {
                $0.now += 1
                $0.most = max($0.most, $0.now)
            }
            try await Task.sleep(for: .milliseconds(2))
            running.withLock { $0.now -= 1 }
            return entries
        }
        let id = FileSystemID.connection(UUID())
        let spec = SyncSpec(
            left: Location(fileSystem: id, path: path("left")), right: Location(fileSystem: id, path: path("right")))
        #expect(try await compare(spec, side, side).differences == ["more: leftOnly"])
        #expect(running.withLock { $0.most } == limit)
    }

    @Test("What is inside a directory is compared, and one that is on one side only is one entry with its contents")
    func directories() async throws {
        let left = try await Side([
            folder("both", [file("x", size: 3), folder("deep", [file("y")])]),
            folder("only", [file("x", size: 3), folder("deep", [file("y", size: 4), link("z", to: "x")])]),
        ])
        let right = try await Side([folder("both", [folder("deep")])])
        let result = try await compare(left, right)
        #expect(result.differences == ["only: leftOnly", "both/x: leftOnly", "both/deep/y: leftOnly"])
        let only = try #require(result.entries.first { $0.relativePath == path("only").components })
        #expect(only.contents == SyncPlanEntry.Contents(items: 4, bytes: 7, newest: time(noon, .nanosecond)))
        #expect(only.right == nil)
        let opposite = try await compare(right, left)
        #expect(opposite.differences == ["only: rightOnly", "both/x: rightOnly", "both/deep/y: rightOnly"])
        #expect(opposite.entries.first { $0.kind == .directory && $0.contents != nil }?.contents == only.contents)
    }

    @Test("Sizes that cannot be added up do no harm")
    func hugeSizes() async throws {
        var left = try await Side([folder("a", [file("x"), file("y")])])
        left.listed = { directory, entries in
            directory == .root ? entries : entries.map { $0.with(size: .max) }
        }
        let result = try await compare(left, try await Side())
        #expect(result.entries.map(\.contents) == [SyncPlanEntry.Contents(items: 2, bytes: .max)])
    }

    @Test("A directory opposite a file has its contents too")
    func directoryOppositeFile() async throws {
        let left = try await Side([folder("a", [file("x", size: 3)])])
        let right = try await Side([file("a")])
        for (first, second) in [(left, right), (right, left)] {
            let result = try await compare(first, second)
            #expect(result.differences == ["a: typeMismatch"])
            #expect(
                result.entries[0].contents
                    == SyncPlanEntry.Contents(items: 1, bytes: 3, newest: time(noon, .nanosecond)))
        }
    }

    @Test("A directory on one side only of which a part cannot be read is not copied by default")
    func unreadableInside() async throws {
        let left = try await Side([folder("only", [folder("denied")]), file("a")])
        await left.tree.deny(path("only", "denied"))
        let result = try await compare(left, try await Side())
        #expect(result.differences == ["a: leftOnly", "only: unreadable"])
    }

    @Test("Below other roots, paths are relative to them")
    func roots() async throws {
        let left = try await Side([folder("root", [folder("a", [file("x")])]), file("outside")])
        let right = try await Side([folder("root", [folder("a")])])
        #expect(try await compare(left, right, at: path("root")).differences == ["a/x: leftOnly"])
    }

    @Test("A root that is missing, not a directory or not readable is an error")
    func rootErrors() async throws {
        let left = try await Side([folder("a"), folder("b"), folder("c")])
        let right = try await Side([file("b"), folder("c")])
        await right.tree.deny(path("c"))
        await #expect(throws: VFSError.notFound(path("a"))) { try await compare(left, right, at: path("a")) }
        await #expect(throws: VFSError.notADirectory(path("b"))) { try await compare(left, right, at: path("b")) }
        await #expect(throws: VFSError.permissionDenied(path("c"))) { try await compare(left, right, at: path("c")) }
    }

    @Test("A name that leads out of its directory makes the directory unreadable", arguments: ["..", "a/b", ""])
    func hostileNames(name: String) async throws {
        let left = try await Side([folder("a", [file("x")])])
        var right = try await Side([folder("a", [file("x")])])
        right.listed = { directory, entries in
            guard directory == path("a") else { return entries }
            return [Entry(name: FileName(raw: Data(name.utf8)), kind: .file, isHidden: false, backendSpecific: [:])]
        }
        let result = try await compare(left, right)
        #expect(result.differences == ["a: unreadable"])
        #expect(result.entries.count == 1)
    }

    @Test("An error of the connection ends the comparison", arguments: [VFSError.connectionLost, .hostKeyRejected])
    func connectionErrors(error: VFSError) async throws {
        let left = try await Side([folder("a")])
        var right = left
        right.listed = { _, _ in throw error }
        await #expect(throws: error) { try await compare(left, right) }
    }

    // MARK: - Times

    @Test(
        "Files of equal size are unchanged when their times are equal within the coarser precision",
        arguments: [
            // Seconds against minutes and days, as FTP listings have them.
            (time(noon + 39), time(noon - 20, .minute)),
            (time(noon + 39), time(noon - 20, .minute, zoneKnown: false)),
            (time(noon), time(noon - 80_000, .day)),
            // The steps of FAT.
            (time(noon + 1), time(noon + 2)), (time(noon), time(noon + 2)),
            // A listing without a year, and one from six months ago, which has the day only or the minute.
            (time(noon + 59), time(noon, .minute, zoneKnown: false)),
            (time(noon - 182 * 86_400), time(noon - 182 * 86_400 - 86_000, .day, zoneKnown: false)),
            (time(noon - 182 * 86_400), time(noon - 182 * 86_400 - 50, .minute, zoneKnown: false)),
        ])
    func equalTimes(first: Timestamp, second: Timestamp) async throws {
        let left = try await side(modified: first)
        let right = try await side(modified: second)
        #expect(try await compare(left, right).differences == [])
        #expect(try await compare(right, left).differences == [])
    }

    @Test("Beyond the tolerance the later one is newer, unless an unknown zone could explain it")
    func otherTimes() async throws {
        let base = try await side(modified: time(noon))
        func difference(_ modified: Timestamp) async throws -> [String] {
            try await compare(base, side(modified: modified)).differences
        }
        #expect(try await difference(time(noon + 3)) == ["a: rightNewer"])
        #expect(try await difference(time(noon - 3)) == ["a: leftNewer"])
        #expect(try await difference(time(noon + 61, .minute)) == ["a: rightNewer"])
        #expect(try await difference(time(noon + 86_401, .day)) == ["a: rightNewer"])
        #expect(try await difference(time(noon + 3_600, zoneKnown: false)) == [])
        #expect(try await difference(time(noon + 3_700, zoneKnown: false)) == ["a: differentUndetermined"])
        #expect(try await difference(time(noon + 60_000, zoneKnown: false)) == ["a: rightNewer"])
    }

    private func side(modified: Timestamp) async throws -> Side {
        var side = try await Side([file("a")])
        side.listed = { _, entries in
            entries.map { $0.with(size: $0.size, modified: modified) }
        }
        // Nor does `stat` know more.
        side.described = { _, entry in entry.with(size: entry.size, modified: modified) }
        return side
    }

    // MARK: - Names

    private static let nfc = "\u{E9}"
    private static let nfd = "e\u{301}"

    private func matched(_ left: [String], _ right: [String], ignoringCase: Bool) async throws -> [SyncPlanEntry] {
        var leftSide = try await Side(left.map { file($0) })
        let rightSide = try await Side(right.map { file($0) })
        leftSide.capabilities.caseSensitive = !ignoringCase
        let entries = try await compare(leftSide, rightSide).entries
        // The same from the other direction.
        let opposite = try await compare(rightSide, leftSide).entries
        #expect(opposite.count == entries.count)
        #expect(Set(opposite.map(\.isConflict)) == Set(entries.map(\.isConflict)))
        return entries
    }

    @Test("A pair that differs only by case is one conflict when a side ignores case, and two files otherwise")
    func caseOnly() async throws {
        let conflict = try await matched(["README"], ["ReadMe"], ignoringCase: true)
        #expect(conflict.map(\.difference) == [.caseCollision])
        #expect(conflict[0].isConflict && conflict[0].action == .skip)
        #expect(conflict[0].left?.name.display == "README" && conflict[0].right?.name.display == "ReadMe")
        #expect(conflict[0].rightPath == path("ReadMe").components)
        #expect(
            try await matched(["README"], ["ReadMe"], ignoringCase: false).map(\.difference)
                == [.leftOnly, .rightOnly])
    }

    @Test("A local folder on another volume has the case rule of that volume")
    func caseOfOtherVolume() async throws {
        let names = { (name: String) in [folder("disk", [file(name)]), file(name)] }
        var left = try await Side(names("README"))
        left.capabilitiesAt = { path in
            var capabilities = Capabilities.inMemoryDefault
            capabilities.caseSensitive = path == .root
            return capabilities
        }
        let right = try await Side(names("ReadMe"))
        #expect(
            Set(try await compare(left, right).differences)
                == ["README: leftOnly", "ReadMe: rightOnly", "disk/README: caseCollision"])
    }

    @Test("Names in another normalisation are the same file", arguments: [true, false])
    func normalisation(ignoringCase: Bool) async throws {
        let entries = try await matched([Self.nfc], [Self.nfd], ignoringCase: ignoringCase)
        #expect(entries.map(\.difference) == [.identical])
        #expect(entries[0].relativePath == path(Self.nfc).components)
        #expect(entries[0].rightPath == path(Self.nfd).components)
        // Both at once: another case and another normalisation.
        #expect(
            try await matched([Self.nfc.uppercased()], [Self.nfd], ignoringCase: ignoringCase).map(\.difference)
                == (ignoringCase ? [.caseCollision] : [.leftOnly, .rightOnly]))
    }

    @Test("Below a directory whose name has another normalisation, each side keeps its own path")
    func normalisedDirectory() async throws {
        let left = try await Side([folder(Self.nfc, [file("both"), file("left")])])
        let right = try await Side([folder(Self.nfd, [file("both"), file("right")])])
        let entries = try await compare(left, right).entries
        #expect(entries.map(\.difference) == [.identical, .identical, .leftOnly, .rightOnly])
        #expect(entries[1].relativePath == path(Self.nfc, "both").components)
        #expect(entries[1].rightPath == path(Self.nfd, "both").components)
        // Where they would go on the other side.
        #expect(entries[2].rightPath == path(Self.nfd, "left").components)
        #expect(entries[3].relativePath == path(Self.nfc, "right").components)
        #expect(entries[3].rightPath == path(Self.nfd, "right").components)
    }

    @Test("Several names of one side that are the same on the other are all conflicts")
    func ambiguous() async throws {
        let three = try await matched(["A", "a", "b"], ["a", "b"], ignoringCase: true)
        #expect(Set(three.map(\.difference)) == [.caseCollision, .identical])
        #expect(three.filter(\.isConflict).count == 2)
        // Copying both would overwrite one with the other.
        #expect(try await matched(["A", "a"], [], ignoringCase: true).allSatisfy(\.isConflict))
        #expect(
            try await matched([Self.nfc, Self.nfd], [Self.nfc], ignoringCase: false).allSatisfy(\.isConflict))
        // Of these, a Mac could hold only one.
        #expect(try await matched([Self.nfc, Self.nfd], [], ignoringCase: false).allSatisfy(\.isConflict))
        // Both sides have both.
        #expect(
            try await matched(
                ["A", "a", Self.nfc, Self.nfd], ["A", "a", Self.nfc, Self.nfd], ignoringCase: true
            )
            .allSatisfy { $0.difference == .identical })
    }

    @Test("Names that are not UTF-8 match by their bytes only")
    func otherBytes() async throws {
        func side(_ bytes: UInt8) async throws -> Side {
            try await Side([
                TreeNode(
                    name: FileName(raw: Data([0x61, bytes])), content: .file(size: 1, seed: 1), modified: time(noon))
            ])
        }
        #expect(try await compare(side(0xFF), side(0xFF)).differences == [])
        #expect(try await compare(side(0xFF), side(0xFE)).entries.map(\.difference) == [.leftOnly, .rightOnly])
    }

    // MARK: - Progress and cancellation

    @Test("The progress has the paths below the roots, and the number of items grows")
    func progress() async throws {
        let tree = [folder("root", [folder("a", [file("x"), folder("b")])])]
        let reports = Recorder<String>()
        _ = try await compare(try await Side(tree), try await Side(tree), at: path("root")) { count, path in
            reports.append("\(count) " + path.components.map(\.display).joined(separator: "/"))
        }
        #expect(reports.values == ["0 ", "1 a", "3 a/b"])
    }

    /// 100,000 entries in one directory, and in 1,000 of them.
    @Test("A cancelled comparison of two trees of 100,000 entries returns within 1 s", arguments: [1, 1_000])
    func cancellation(directories: Int) async throws {
        let tree = try await manyFiles(directories: directories, files: 100_000 / directories)
        for delay in [Duration.zero, .milliseconds(20), .milliseconds(200)] {
            let started = Recorder<Bool>()
            let task = Task { try await compare(tree, tree) { _, _ in started.append(true) } }
            while started.values.isEmpty { await Task.yield() }
            try await Task.sleep(for: delay)
            let start = ContinuousClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(ContinuousClock.now - start < .seconds(1))
        }
    }
}
