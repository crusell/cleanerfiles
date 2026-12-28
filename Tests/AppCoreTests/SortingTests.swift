import AppCore
import Foundation
import TestSupport
import Testing
import UniformTypeIdentifiers
import VFS

private func entry(
    _ text: String, _ kind: Entry.Kind = .file, size: UInt64? = nil, modified: Int64? = nil, nanoseconds: Int32 = 0,
    created: Int64? = nil, mode: UInt16? = nil, isHidden: Bool = false, isPackage: Bool = false, raw: [UInt8]? = nil
) -> Entry {
    func time(_ seconds: Int64?, _ nanoseconds: Int32) -> Timestamp? {
        seconds.map { Timestamp(seconds: $0, nanoseconds: nanoseconds, precision: .nanosecond, zoneKnown: true) }
    }
    return Entry(
        name: raw.map { FileName(raw: Data($0), display: text) } ?? name(text), kind: kind, size: size,
        modified: time(modified, nanoseconds), created: time(created, 0),
        permissions: mode.map { POSIXPermissions(mode: $0) }, isHidden: isHidden,
        backendSpecific: isPackage ? Entry.packageAttribute : [:])
}

private func arrangement(
    _ key: SortKey = .name, ascending: Bool = true, foldersFirst: Bool = true, hidden: Bool = false,
    filter: String? = nil
) -> ListingArrangement {
    ListingArrangement(
        sort: .init(key: key, ascending: ascending), foldersFirst: foldersFirst, showsHiddenFiles: hidden,
        filter: filter)
}

private func displayed(_ contents: ListingContents) -> [String] {
    contents.rows.names
}

private func sorted(_ entries: [Entry], _ how: ListingArrangement = arrangement()) async -> [String] {
    displayed(await ListingContents(arrangement: how).appending(entries).contents)
}

private func sortedNames(_ names: [String], _ how: ListingArrangement = arrangement()) async -> [String] {
    await sorted(names.map { entry($0) }, how)
}

// MARK: - Random listings

private let extensions = ["", ".txt", ".png", ".zzqq"]

/// Names that collide in case, diacritics and number value, with every attribute a sort key reads.
private func randomEntry(_ generator: inout SeededGenerator) -> Entry {
    let stems = ["a", "A", "å", "b", "file ", "File ", "img_", "img-", ".dot", "z"]
    let stem = stems.randomElement(using: &generator)!
    let number = Int.random(in: 0..<60, using: &generator)
    let text = stem + String(number) + extensions.randomElement(using: &generator)!
    return randomEntry(named: text, &generator)
}

private func randomEntry(named text: String, _ generator: inout SeededGenerator) -> Entry {
    let kinds: [Entry.Kind] = [.file, .file, .file, .directory, .symlink, .other]
    let kind = kinds.randomElement(using: &generator)!
    return entry(
        text, kind,
        size: Bool.random(using: &generator) ? UInt64.random(in: 0..<4, using: &generator) : nil,
        modified: Bool.random(using: &generator) ? Int64.random(in: -2..<3, using: &generator) : nil,
        created: Bool.random(using: &generator) ? Int64.random(in: 0..<3, using: &generator) : nil,
        isHidden: Int.random(in: 0..<8, using: &generator) == 0,
        isPackage: kind == .directory && Int.random(in: 0..<4, using: &generator) == 0)
}

private func randomArrangement(_ generator: inout SeededGenerator) -> ListingArrangement {
    let keys: [SortKey] = [.name, .modified, .created, .size, .kind]
    return arrangement(
        keys.randomElement(using: &generator)!, ascending: Bool.random(using: &generator),
        foldersFirst: Bool.random(using: &generator), hidden: Bool.random(using: &generator),
        filter: Int.random(in: 0..<4, using: &generator) == 0 ? "1" : nil)
}

private func isFolder(_ entry: Entry) -> Bool {
    entry.kind == .directory && entry.backendSpecific["isPackage"] != "1"
}

/// The folder group and the sort value of an entry, written out apart from the code under test.
private func position(of entry: Entry, in how: ListingArrangement) -> String {
    let group = how.foldersFirst && isFolder(entry) ? "folder" : "file"
    let value: String
    switch how.sort.key {
    case .name: value = ""
    case .size: value = String(describing: entry.kind == .directory ? nil : entry.size)
    case .modified: value = String(describing: entry.modified)
    case .created: value = String(describing: entry.created)
    case .kind:
        let type =
            isFolder(entry)
            ? .folder
            : entry.kind == .symlink
                ? .symbolicLink
                : UTType(
                    filenameExtension: (entry.name.display as NSString).pathExtension,
                    conformingTo: entry.kind == .directory ? .directory : .data)
        value = type?.localizedDescription ?? "unknown"
    }
    return group + " " + value
}

private func isShown(_ entry: Entry, in how: ListingArrangement) -> Bool {
    (how.showsHiddenFiles || !entry.isHidden) && (how.filter.map { entry.name.display.contains($0) } ?? true)
}

// MARK: - Sorting

@Suite(.tags(.unit, .app))
struct Unit_App_Sorting {
    @Test("Name order is natural: numbers by value, case and diacritics ignored first")
    func naturalOrder() async {
        let names = ["file 10", "File 9", "file 1", "éclair", "Eclair 2", "apple", "Banana", "v1.10", "v1.9"]
        #expect(
            await sortedNames(names)
                == ["apple", "Banana", "éclair", "Eclair 2", "file 1", "File 9", "file 10", "v1.9", "v1.10"])
        #expect(await sortedNames(["a100", "a099", "a0", "a", "a00012"]) == ["a", "a0", "a00012", "a099", "a100"])
    }

    @Test("The order is total and stable: names that compare equal are ordered by raw bytes, ascending")
    func tiesByRawBytes() async {
        let entries = [[0xFF], [0xFE, 0x01], [0xFE]].map { entry("x", raw: $0) }
        for ascending in [true, false] {
            for input in [entries, Array(entries.reversed())] {
                let contents = await ListingContents(arrangement: arrangement(ascending: ascending))
                    .appending(input).contents
                let raws = contents.rows.order.map { Array(contents.rows.entries[Int($0)].name.raw) }
                #expect(raws == [[0xFE], [0xFE, 0x01], [0xFF]])
            }
        }
    }

    @Test("Names that differ only in case or leading zeros keep one order whatever the arrival order")
    func nearlyEqualNames() async {
        let names = ["a7", "A7", "a007", "á7", "Á007"]
        let first = await sortedNames(names)
        #expect(await sortedNames(names.reversed()) == first)
        #expect(await sortedNames(names, arrangement(ascending: false)) == first.reversed())
    }

    @Test("The rank table: control characters, then punctuation, then digits, then letters, then the rest")
    func rankTable() async {
        let characters =
            ["\u{1}", "\u{7F}"] + " _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$".map(String.init) + ["0", "9", "a", "Z", "€"]
        let expected = characters.map { "x" + $0 }
        #expect(await sortedNames(expected.reversed()) == expected)
    }

    @Test("å folds to a")
    func diacriticsFold() async {
        #expect(await sortedNames(["z", "ad", "b", "åc", "ab"]) == ["ab", "åc", "ad", "b", "z"])
    }

    @Test("Latin letters that Unicode does not decompose sort as their base letters; others come after z")
    func undecomposedLetters() async {
        let names = [
            "adz", "æble", "af", "dy", "ðz", "đzz", "e", "ha", "ħb", "hc", "la", "łódź", "lz", "oa", "Øl", "om",
            "œuvre", "of", "p", "zebra", "þing", "жук",
        ]
        let expected = [
            "adz", "æble", "af", "dy", "ðz", "đzz", "e", "ha", "ħb", "hc", "la", "łódź", "lz", "oa", "œuvre", "of",
            "Øl", "om", "p", "zebra", "þing", "жук",
        ]
        #expect(await sortedNames(names) == expected)
        #expect(await sortedNames(names.reversed()) == expected)
    }

    @Test(
        "On ASCII and Latin names the key order never contradicts localizedStandardCompare",
        .enabled(if: Locale.current.language.languageCode == .english))
    func agreesWithLocalizedStandardCompare() async {
        var generator = SeededGenerator(seed: 1)
        // Without "ß" and "Ø": next to another accented letter the system orders them against its own rule.
        let alphabet = Array("aAbBdhlozZæœðđħłøåé 0019_-,;:!?.'\"()[]{}@*\\&#%`^+<=>|~$")
        var names = Set<String>()
        while names.count < 1_500 {
            let length = Int.random(in: 1...6, using: &generator)
            names.insert(String((0..<length).map { _ in alphabet.randomElement(using: &generator)! }))
        }
        let ordered = await sortedNames(names.sorted())
        var contradictions: [[String]] = []
        for (index, first) in ordered.enumerated() {
            for second in ordered[(index + 1)...] where first.localizedStandardCompare(second) == .orderedDescending {
                contradictions.append([first, second])
            }
        }
        #expect(contradictions.isEmpty, "\(contradictions.prefix(10))")
    }

    @Test("Folders come first in both directions; packages and symlinks count as files")
    func foldersFirst() async {
        let entries = [
            entry("e file"), entry("d link", .symlink), entry("c.app", .directory, isPackage: true),
            entry("b folder", .directory), entry("a file"), entry("f folder", .directory),
        ]
        #expect(await sorted(entries) == ["b folder", "f folder", "a file", "c.app", "d link", "e file"])
        #expect(
            await sorted(entries, arrangement(ascending: false))
                == ["f folder", "b folder", "e file", "d link", "c.app", "a file"])
        #expect(
            await sorted(entries, arrangement(foldersFirst: false))
                == ["a file", "b folder", "c.app", "d link", "e file", "f folder"])
    }

    @Test("Missing sizes and dates come last ascending and first descending", arguments: [SortKey.modified, .created])
    func missingDates(key: SortKey) async {
        let entries = [
            entry("none"), entry("late", modified: 20, created: 20), entry("early", modified: -5, created: -5),
        ]
        #expect(await sorted(entries, arrangement(key)) == ["early", "late", "none"])
        #expect(await sorted(entries, arrangement(key, ascending: false)) == ["none", "late", "early"])
    }

    @Test("Dates compare by seconds, then nanoseconds")
    func nanoseconds() async {
        let entries = [
            entry("a", modified: 2), entry("b", modified: 1, nanoseconds: 9),
            entry("c", modified: 1, nanoseconds: 3),
        ]
        #expect(await sorted(entries, arrangement(.modified)) == ["c", "b", "a"])
    }

    @Test("Size order: directories have no size, and unknown sizes come last ascending")
    func sizes() async {
        let entries = [
            entry("unknown"), entry("big", size: .max), entry("small", size: 1),
            entry("package", .directory, size: 0, isPackage: true), entry("folder", .directory, size: 7),
        ]
        #expect(
            await sorted(entries, arrangement(.size, foldersFirst: false))
                == ["small", "big", "folder", "package", "unknown"])
        #expect(
            await sorted(entries, arrangement(.size, ascending: false))
                == ["folder", "package", "unknown", "big", "small"])
    }

    @Test("The tie-break by name stays ascending under a descending sort", arguments: [SortKey.size, .modified, .kind])
    func nameTieBreak(key: SortKey) async {
        let entries = ["c.txt", "a.txt", "b.txt"].map { entry($0, size: 1, modified: 1) }
        #expect(await sorted(entries, arrangement(key, ascending: false)) == ["a.txt", "b.txt", "c.txt"])
    }

    @Test("Kind order is the order of the system's type descriptions, then the name")
    func kindOrder() async throws {
        let described: [(Entry, String?)] = [
            (entry("b.png"), UTType.png.localizedDescription),
            (entry("a.txt"), UTType.plainText.localizedDescription),
            (entry("c.PNG"), UTType.png.localizedDescription),
            (entry("folder.txt", .directory), UTType.folder.localizedDescription),
            (entry("link.png", .symlink), UTType.symbolicLink.localizedDescription),
            (entry("e.zzqq"), UTType.data.localizedDescription),
            (entry("noextension"), UTType.data.localizedDescription),
            (entry("d.rtfd", .directory, isPackage: true), UTType.rtfd.localizedDescription),
        ]
        let expected = try described.map { entry, text in (entry.name.display, try #require(text)) }
            .sorted { first, second in
                let order = first.1.localizedStandardCompare(second.1)
                return order == .orderedSame ? first.0 < second.0 : order == .orderedAscending
            }
            .map(\.0)
        let how = arrangement(.kind, foldersFirst: false)
        #expect(await sorted(described.map(\.0), how) == expected)
    }

    @Test("The Kind column's text: folder, package, symlink, an extension in any case, and data for the rest")
    func kindText() {
        var kinds = KindText()
        let described: [(Entry, UTType)] = [
            (entry("folder.txt", .directory), .folder),
            (entry("d.rtfd", .directory, isPackage: true), .rtfd),
            (entry("link.png", .symlink), .symbolicLink),
            (entry("c.PnG"), .png),
            (entry("noextension"), .data),
        ]
        for (entry, type) in described {
            #expect(kinds.type(for: entry) == type)
            #expect(kinds.text(for: entry) == type.localizedDescription)
        }
        #expect(kinds.text(for: entry("e.zzqq")) == UTType.data.localizedDescription)
    }

    @Test("Sorting by kind orders the rows by exactly the Kind column's text, then by name")
    func kindOrderFollowsText() async {
        let entries =
            [
                "a.zip", "b.pdf", "c.html", "d.JPEG", "e.swift", "f.mp3", "g.zzqq", "h", "i.txt", "j.PDF",
            ].map { entry($0) }
            + [
                entry("k", .directory), entry("l.pdf", .symlink),
                entry("m.app", .directory, isPackage: true),
            ]
        var kinds = KindText()
        let expected = entries.map { (name: $0.name.display, text: kinds.text(for: $0)) }
            .sorted { first, second in
                let order = first.text.localizedStandardCompare(second.text)
                return order == .orderedSame ? first.name < second.name : order == .orderedAscending
            }
            .map(\.name)
        #expect(await sorted(entries, arrangement(.kind, foldersFirst: false)) == expected)
    }

    @Test("Hidden entries and entries outside the filter stay in storage and leave the order")
    func hiddenAndFilter() async {
        let entries = [entry("Résumé.txt"), entry(".resume", isHidden: true), entry("other")]
        let plain = await ListingContents().appending(entries).contents
        #expect(displayed(plain) == ["other", "Résumé.txt"])
        #expect(plain.rows.entries == entries)
        #expect(plain.rows.indexByName == [name("Résumé.txt"): 0, name(".resume"): 1, name("other"): 2])

        let shown = await plain.arranged(by: arrangement(hidden: true))
        #expect(displayed(shown) == [".resume", "other", "Résumé.txt"])
        #expect(shown.arrangement == arrangement(hidden: true))

        let filtered = await shown.arranged(by: arrangement(hidden: true, filter: "resume"))
        #expect(displayed(filtered) == [".resume", "Résumé.txt"])
        #expect(filtered.rows.entries == entries)

        let cleared = await filtered.arranged(by: arrangement(filter: ""))
        #expect(displayed(cleared) == displayed(plain))
    }

    @MainActor @Test("Sorting leaves the main actor: it would trap at the precondition otherwise")
    func offTheMainActor() async {
        let appended = await ListingContents().appending([entry("b"), entry("a")])
        let arranged = await appended.contents.arranged(by: arrangement(ascending: false))
        let refreshed = await arranged.refreshed(with: [entry("c")])
        #expect(displayed(refreshed.contents) == ["c"])
        #expect(refreshed.change == .refreshed(removed: [0, 1], inserted: [0], updated: []))
    }

    @Test("Appending batch by batch equals sorting at once, and each inserted set rebuilds the rows", arguments: 0..<40)
    func appendingInBatches(seed: Int) async {
        var generator = SeededGenerator(seed: UInt64(seed))
        let how = randomArrangement(&generator)
        var contents = ListingContents(arrangement: how)
        var mirror = ListingMirror(contents.rows)
        var all: [Entry] = []
        for _ in 0..<6 {
            let batch = (0..<Int.random(in: 0..<40, using: &generator)).map { _ in randomEntry(&generator) }
            all += batch
            let step = await contents.appending(batch)
            contents = step.contents
            mirror.insert(step.inserted, from: contents.rows)
            #expect(mirror.matches(contents.rows))
        }
        let atOnce = await ListingContents(arrangement: how).appending(all).contents
        #expect(mirror.matches(atOnce.rows))
        #expect(contents.rows.entries == atOnce.rows.entries)
        #expect(contents.rows.indexByName == atOnce.rows.indexByName)
        // Arranging the same storage again gives the same rows as appending did.
        let again = await contents.arranged(by: how)
        #expect(mirror.matches(again.rows))
    }

    @Test("A refresh rebuilds the rows from removed, inserted and updated", arguments: 0..<60)
    func refreshing(seed: Int) async throws {
        var generator = SeededGenerator(seed: UInt64(seed))
        let how = randomArrangement(&generator)
        let old = (0..<80).map { _ in randomEntry(&generator) }
        let contents = await ListingContents(arrangement: how).appending(old).contents
        var new: [Entry] = []
        for index in contents.rows.entries.indices {
            let entry = contents.rows.entries[index]
            switch Int.random(in: 0..<6, using: &generator) {
            case 0: continue  // gone
            case 1: new.append(randomEntry(named: entry.name.display, &generator))
            case 2:  // changed, but not in any sort value
                new.append(
                    Entry(
                        name: entry.name, kind: entry.kind, size: entry.size, modified: entry.modified,
                        created: entry.created, permissions: POSIXPermissions(mode: 0o600), isHidden: entry.isHidden,
                        backendSpecific: entry.backendSpecific))
            default: new.append(entry)
            }
        }
        new += (0..<10).map { _ in randomEntry(&generator) }
        new.shuffle(using: &generator)

        var mirror = ListingMirror(contents.rows)
        let step = await contents.refreshed(with: new)
        guard case .refreshed(let removed, let inserted, let updated) = step.change else {
            Issue.record("\(step.change)")
            return
        }
        let isExact = mirror.refresh(
            removed: removed, inserted: inserted, updated: updated, from: step.contents.rows)
        #expect(isExact)
        #expect(mirror.matches(step.contents.rows))
        let atOnce = await ListingContents(arrangement: how).appending(new).contents
        #expect(mirror.matches(atOnce.rows))
        #expect(step.contents.rows.entries == atOnce.rows.entries)
        #expect(step.contents.rows.indexByName == atOnce.rows.indexByName)

        let before = Dictionary(
            uniqueKeysWithValues: ListingMirror(contents.rows).entries.map { ($0.name, $0) })
        let expected = atOnce.rows.entries.filter { entry in
            guard let previous = before[entry.name], isShown(entry, in: how) else { return false }
            return previous != entry && position(of: previous, in: how) == position(of: entry, in: how)
        }
        #expect(Set(updated.map { mirror.entries[$0].name }) == Set(expected.map(\.name)))
    }

    @Test(
        "Above 5,000 changed rows there are no row changes",
        arguments: [(1_000, 1_000, 3_000), (1_000, 1_000, 3_001), (0, 0, 5_000), (0, 0, 5_001)])
    func changeLimit(removed: Int, added: Int, updated: Int) async {
        let old = (0..<6_000).map { entry("f\($0)", size: 1) }
        let new =
            (removed..<6_000).map { entry("f\($0)", size: $0 - removed < updated ? 2 : 1) }
            + (0..<added).map { entry("g\($0)") }
        let contents = await ListingContents().appending(old).contents
        let step = await contents.refreshed(with: new)
        #expect(step.contents.rows.order.count == new.count)
        if case .refreshed(let removedRows, let inserted, let updatedRows) = step.change {
            #expect(removed + added + updated <= 5_000)
            #expect(removedRows.count == removed)
            #expect(inserted.count == added)
            #expect(updatedRows.count == updated)
        } else {
            #expect(removed + added + updated > 5_000)
            #expect(step.change == .reset)
        }
    }

    @Test("A repeated name keeps its first entry, in a batch, across batches and in a refresh")
    func duplicateNames() async {
        let first = await ListingContents().appending([entry("a", size: 1), entry("b"), entry("a", size: 2)])
        #expect(first.contents.rows.entries == [entry("a", size: 1), entry("b")])
        #expect(first.inserted == [0, 1])

        let second = await first.contents.appending([entry("b", size: 3), entry("c"), entry("c", size: 4)])
        #expect(second.contents.rows.entries == [entry("a", size: 1), entry("b"), entry("c")])
        #expect(second.contents.rows.indexByName == [name("a"): 0, name("b"): 1, name("c"): 2])
        #expect(second.inserted == [2])

        let third = await second.contents.refreshed(with: [entry("a", size: 9), entry("a", size: 1), entry("b")])
        #expect(third.contents.rows.entries == [entry("a", size: 9), entry("b")])
        #expect(third.change == .refreshed(removed: [2], inserted: [], updated: [0]))
    }
}
