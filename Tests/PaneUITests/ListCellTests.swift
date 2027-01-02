import AppCore
import AppKit
import Foundation
import Synchronization
import TestSupport
import Testing
import UniformTypeIdentifiers
import VFS

@testable import PaneUI

private let london = Locale(identifier: "en_GB")
private let stockholm = TimeZone(identifier: "Europe/Stockholm")!

private func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = stockholm
    return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private func stamp(_ date: Date, _ precision: Timestamp.Precision = .second) -> Timestamp {
    Timestamp(seconds: Int64(date.timeIntervalSince1970), nanoseconds: 0, precision: precision, zoneKnown: true)
}

private func entry(
    _ name: String = "a", kind: Entry.Kind = .file, size: UInt64? = nil, modified: Timestamp? = nil,
    permissions: POSIXPermissions? = nil, backend: [String: String] = [:]
) -> Entry {
    Entry(
        name: FileName(raw: Data(name.utf8)), kind: kind, size: size, modified: modified, permissions: permissions,
        isHidden: false, backendSpecific: backend)
}

/// ICU separates numbers from units with no-break spaces.
private func plain(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{a0}", with: " ").replacingOccurrences(of: "\u{202f}", with: " ")
}

@MainActor
private final class Clock {
    var now = date(28, 12, 0)
}

@MainActor
private func listText(_ clock: Clock = Clock(), timeZone: TimeZone = stockholm) -> ListText {
    ListText(locale: london, timeZone: timeZone, now: { clock.now })
}

@MainActor
private let metrics = ListMetrics(
    nameFont: .systemFont(ofSize: 13), detailFont: .systemFont(ofSize: 12), rowHeight: 24, iconSize: 16)

@MainActor
private let drawing = LocalIcons.Drawing(size: 16, scale: 1, appearance: .aqua)

private func content(
    _ text: String = "Name", icon: NSImage? = nil, isName: Bool = false, isDimmed: Bool = false
) -> ListCellView.Content {
    ListCellView.Content(text: text, icon: icon, isName: isName, isDimmed: isDimmed, alignment: .natural)
}

/// The rows of pixels, from the top, that the cell draws something in, and the strongest alpha it draws.
@MainActor
private func ink(of cell: ListCellView) throws -> (rows: ClosedRange<Int>, height: Int, alpha: CGFloat) {
    let image = try #require(cell.bitmapImageRepForCachingDisplay(in: cell.bounds))
    cell.cacheDisplay(in: cell.bounds, to: image)
    var rows: [Int] = []
    var alpha: CGFloat = 0
    for y in 0..<image.pixelsHigh {
        for x in 0..<image.pixelsWide {
            let value = image.colorAt(x: x, y: y)?.alphaComponent ?? 0
            alpha = max(alpha, value)
            if value > 0.1, rows.last != y { rows.append(y) }
        }
    }
    return (try #require(rows.first)...(try #require(rows.last)), image.pixelsHigh, alpha)
}

/// The URLs a loader was asked for, and whether any call was on the main thread.
private final class Calls: Sendable {
    private let state = Mutex<(paths: [Data], onMain: Bool)>(([], false))

    var paths: [Data] { state.withLock { $0.paths } }
    var onMain: Bool { state.withLock { $0.onMain } }

    func record(_ url: URL) {
        let path = url.withUnsafeFileSystemRepresentation { Data(bytes: $0!, count: strlen($0!)) }
        let onMain = pthread_main_np() != 0
        state.withLock {
            $0.paths.append(path)
            $0.onMain = $0.onMain || onMain
        }
    }
}

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_ListCells {
    @Test("Every column title comes from the catalogue")
    func titles() {
        let titles: [ColumnSpec.Field: String] = [
            .name: "Name", .modified: "Date Modified", .created: "Date Created", .size: "Size", .kind: "Kind",
            .permissions: "Permissions", .owner: "Owner", .tags: "Tags", .backendSpecific("ETag"): "ETag",
        ]
        for (field, title) in titles {
            #expect(field.title == title)
        }
        #expect(Set(titles.keys.map(\.identifier)).count == titles.count)
        #expect(titles.keys.allSatisfy { $0.defaultWidth > 0 })
    }

    @Test("Sort keys and alignment")
    func columns() {
        #expect(ColumnSpec.Field.name.sortKey == .name)
        #expect(ColumnSpec.Field.modified.sortKey == .modified)
        #expect(ColumnSpec.Field.created.sortKey == .created)
        #expect(ColumnSpec.Field.size.sortKey == .size)
        #expect(ColumnSpec.Field.kind.sortKey == .kind)
        for field in [ColumnSpec.Field.permissions, .owner, .tags, .backendSpecific("ETag")] {
            #expect(field.sortKey == nil)
        }
        #expect(ColumnSpec.Field.size.alignment == .right)
        #expect(ColumnSpec.Field.name.alignment == .natural)
    }

    @Test("Size is in file style, with a dash for a directory, a package and an unknown size")
    func sizes() {
        let text = listText()
        #expect(plain(text.text(for: .size, of: entry(size: 1_500_000))) == "1.5 MB")
        #expect(plain(text.text(for: .size, of: entry(size: 500))) == "500 bytes")
        #expect(text.text(for: .size, of: entry(kind: .directory, size: 96)) == "—")
        let package = entry("a.app", kind: .directory, size: 96, backend: Entry.packageAttribute)
        #expect(text.text(for: .size, of: package) == "—")
        #expect(text.text(for: .size, of: entry()) == "—")
    }

    @Test(
        "Today and yesterday are named, seen from now in the time zone",
        arguments: [
            (date(28, 14, 5), "Today at 14:05"),
            (date(28, 0, 1), "Today at 0:01"),
            (date(27, 23, 59), "Yesterday at 23:59"),
            (date(27, 0, 1), "Yesterday at 0:01"),
            (date(26, 23, 59), "26 Dec 2026 at 23:59"),
            (date(29, 0, 1), "29 Dec 2026 at 0:01"),
        ])
    func dates(modified: Date, expected: String) {
        #expect(plain(listText().text(for: .modified, of: entry(modified: stamp(modified)))) == expected)
    }

    @Test("A day precision shows no time, a missing date a dash, and now is asked each time")
    func datePrecision() {
        let clock = Clock()
        let text = listText(clock)
        func shown(_ value: Timestamp?) -> String {
            plain(text.text(for: .modified, of: entry(modified: value)))
        }
        #expect(shown(stamp(date(28, 1, 0), .day)) == "Today")
        #expect(shown(stamp(date(27, 1, 0), .day)) == "Yesterday")
        #expect(shown(stamp(date(20, 1, 0), .day)) == "20 Dec 2026")
        #expect(shown(nil) == "—")
        #expect(text.text(for: .created, of: entry()) == "—")

        clock.now = date(29, 0, 1)
        #expect(shown(stamp(date(28, 14, 5))) == "Yesterday at 14:05")
    }

    @Test(
        "A date known only to the day is the server's day, wherever the server and the user are",
        arguments: ["Pacific/Honolulu", "America/New_York", "GMT", "Europe/Stockholm", "Pacific/Auckland"],
        ["Pacific/Honolulu", "GMT", "Pacific/Kiritimati"])
    func dayOfTheServer(server: String, user: String) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: server))
        let midnight = try #require(calendar.date(from: DateComponents(year: 2024, month: 1, day: 5)))
        let text = listText(timeZone: try #require(TimeZone(identifier: user)))
        #expect(plain(text.text(for: .modified, of: entry(modified: stamp(midnight, .day)))) == "5 Jan 2024")
    }

    @Test("Permissions, owner, backend keys and the columns without text")
    func otherColumns() {
        let text = listText()
        let owned = entry(permissions: POSIXPermissions(mode: 0o100755, owner: "crc"), backend: ["ETag": "x1"])
        #expect(text.text(for: .permissions, of: owned) == "rwxr-xr-x")
        #expect(
            text.text(for: .permissions, of: entry(permissions: POSIXPermissions(mode: 0o640))) == "rw-r-----")
        #expect(text.text(for: .owner, of: owned) == "crc")
        #expect(text.text(for: .backendSpecific("ETag"), of: owned) == "x1")
        #expect(text.text(for: .name, of: owned) == "a")
        #expect(text.text(for: .kind, of: owned) == "")
        #expect(text.text(for: .tags, of: owned) == "")
        for field in [ColumnSpec.Field.permissions, .owner, .backendSpecific("ETag")] {
            #expect(text.text(for: field, of: entry()) == "—")
        }
    }

    @Test("A cell redraws only when something differs")
    func redraw() {
        let cell = ListCellView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        // Without a window `needsDisplay` is never set on the view; a layer records it, and no window is needed.
        cell.wantsLayer = true
        func redraws(_ change: () -> Void) -> Bool {
            cell.layer?.displayIfNeeded()
            change()
            return cell.layer?.needsDisplay() == true
        }
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        cell.show(content(), metrics: metrics)
        #expect(cell.content == content())
        #expect(!redraws { cell.show(content(), metrics: metrics) })
        #expect(redraws { cell.show(content("Other"), metrics: metrics) })
        #expect(redraws { cell.show(content("Other", icon: icon), metrics: metrics) })
        #expect(!redraws { cell.show(content("Other", icon: icon), metrics: metrics) })
        var larger = metrics
        larger.rowHeight = 28
        #expect(redraws { cell.show(content("Other", icon: icon), metrics: larger) })
        #expect(redraws { cell.backgroundStyle = .emphasized })
        #expect(!redraws { cell.backgroundStyle = .emphasized })
    }

    @Test("A cell has no subviews and is one text element for accessibility")
    func accessibility() {
        let cell = ListCellView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        cell.show(content("Read me", icon: TypeIcons().icon(for: .folder), isName: true), metrics: metrics)
        #expect(cell.subviews.isEmpty)
        #expect(cell.isAccessibilityElement())
        #expect(cell.accessibilityRole() == .staticText)
        #expect(cell.accessibilityValue() as? String == "Read me")
    }

    @Test("A busy cell has a spinner and says so; a reused cell has neither")
    func busy() throws {
        let cell = ListCellView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        cell.reducesMotion = { false }
        var busy = content("a.txt", isName: true)
        busy.hasChevron = true
        busy.accessory = .renaming
        cell.show(busy, metrics: metrics)
        let spinner = try #require(cell.subviews.first as? NSProgressIndicator)
        #expect(cell.subviews.count == 1)
        #expect(spinner.isIndeterminate && spinner.style == .spinning && spinner.controlSize == .small)
        #expect(cell.bounds.contains(spinner.frame))
        // Before the chevron, and it stays there when the column is resized.
        #expect(spinner.frame.maxX <= cell.bounds.maxX - 10)
        cell.setFrameSize(NSSize(width: 300, height: 24))
        #expect(spinner.frame.minX > 200 && spinner.frame.maxX <= 290)
        #expect(cell.accessibilityValue() as? String == "a.txt, Renaming")

        cell.show(content("b.txt", isName: true), metrics: metrics)
        #expect(cell.subviews.isEmpty)
        #expect(cell.accessibilityValue() as? String == "b.txt")
    }

    @Test("With Reduce Motion a busy cell and item show a still symbol")
    func busyWithoutMotion() {
        let cell = ListCellView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        cell.reducesMotion = { true }
        var busy = content("a.txt", isName: true)
        busy.accessory = .renaming
        cell.show(busy, metrics: metrics)
        #expect(cell.subviews.count == 1)
        #expect((cell.subviews.first as? NSImageView)?.image != nil)

        let item = IconItemView(frame: NSRect(x: 0, y: 0, width: 112, height: 112))
        item.reducesMotion = { true }
        item.show(
            IconItemView.Content(name: "a.txt", icon: NSImage(), isDimmed: false, accessory: .renaming),
            metrics: IconMetrics(iconSize: 64, textSize: 13))
        #expect(item.subviews.count == 1)
        #expect((item.subviews.first as? NSImageView)?.image != nil)
    }

    @Test("A busy item of the icon view has a spinner at the corner of its icon")
    func busyIcon() throws {
        let item = IconItemView(frame: NSRect(x: 0, y: 0, width: 112, height: 112))
        item.reducesMotion = { false }
        let sizes = IconMetrics(iconSize: 64, textSize: 13)
        var content = IconItemView.Content(name: "a.txt", icon: NSImage(), isDimmed: false)
        item.show(content, metrics: sizes)
        #expect(item.subviews.isEmpty)
        content.accessory = .renaming
        item.show(content, metrics: sizes)
        let spinner = try #require(item.subviews.first as? NSProgressIndicator)
        #expect(item.bounds.contains(spinner.frame))
        #expect(spinner.frame.midX > item.bounds.midX && spinner.frame.maxY <= IconMetrics.padding + sizes.plateSize)
        #expect(item.accessibilityLabel() == "a.txt, Renaming")
        content.accessory = nil
        item.show(content, metrics: sizes)
        #expect(item.subviews.isEmpty)
        #expect(item.accessibilityLabel() == "a.txt")
    }

    @Test("Text is centred for every list text size", arguments: 10...18)
    func centred(size: Int) throws {
        let font = NSFont.systemFont(ofSize: CGFloat(size))
        let height = ceil(font.ascender - font.descender) + 8
        let cell = ListCellView(frame: NSRect(x: 0, y: 0, width: 100, height: height))
        cell.show(
            content("HH", isName: true),
            metrics: ListMetrics(nameFont: font, detailFont: font, rowHeight: height, iconSize: 16))
        let drawn = try ink(of: cell)
        let above = drawn.rows.lowerBound
        let below = drawn.height - 1 - drawn.rows.upperBound
        #expect(above > 0 && below > 0)
        // The line box is centred, as in an AppKit label, which puts capitals in the middle. The rows are pixels, of
        // which a Retina display has two for each point.
        let scale = Double(drawn.height) / height
        #expect(Double(abs(above - below)) <= 2 * scale)
    }

    @Test("A dimmed cell is drawn at half strength")
    func dimmed() throws {
        let cell = ListCellView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        cell.show(content("HHHH", isName: true), metrics: metrics)
        let full = try ink(of: cell).alpha
        cell.show(content("HHHH", isName: true, isDimmed: true), metrics: metrics)
        let half = try ink(of: cell).alpha
        #expect(abs(half - full / 2) < 0.1)
    }

    @Test("A type is looked up once")
    func typeIcons() {
        let icons = TypeIcons()
        #expect(icons.icon(for: .pdf) === icons.icon(for: .pdf))
    }

    @Test("An icon is loaded off the main thread, reported once and then cached")
    func localIcons() async throws {
        let calls = Calls()
        let icons = LocalIcons { url in
            calls.record(url)
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        let folder = try VFSPath(components: [FileName(raw: Data("tmp".utf8))])
        let a = entry("a", modified: stamp(date(1, 0, 0)))
        let b = entry("b")
        #expect(icons.cached(for: a) == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(calls.paths.isEmpty)

        let (loaded, report) = AsyncStream<FileName>.makeStream()
        icons.load([a, b], in: folder, for: drawing) { report.yield($0) }
        var names = loaded.makeAsyncIterator()
        #expect(await names.next() == a.name)
        #expect(await names.next() == b.name)
        #expect(icons.cached(for: a) != nil)
        #expect(calls.paths == [Data("/tmp/a".utf8), Data("/tmp/b".utf8)])
        #expect(!calls.onMain)

        // Cached ones are skipped, and a new modification time is another icon.
        let changed = entry("a", modified: stamp(date(2, 0, 0)))
        #expect(icons.cached(for: changed) == nil)
        icons.load([a, b, changed], in: folder, for: drawing) { report.yield($0) }
        #expect(await names.next() == a.name)
        #expect(calls.paths.count == 3)

        icons.removeAll()
        #expect(icons.cached(for: a) == nil)
    }

    @Test("An icon is drawn once off the main thread, as the list will draw it, before it is reported")
    func iconsAreDecoded() async {
        let draws = Mutex<[(onMain: Bool, appearance: NSAppearance.Name)]>([])
        let icons = LocalIcons { _ in
            NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
                let draw = (pthread_main_np() != 0, NSAppearance.currentDrawing().name)
                draws.withLock { $0.append(draw) }
                return true
            }
        }
        let dark = LocalIcons.Drawing(size: 16, scale: 2, appearance: .darkAqua)
        let (loaded, report) = AsyncStream<FileName>.makeStream()
        icons.load([entry("a")], in: .root, for: dark) { report.yield($0) }
        var names = loaded.makeAsyncIterator()
        #expect(await names.next() == entry("a").name)
        let made = draws.withLock { $0 }
        #expect(!made.isEmpty)
        #expect(made.allSatisfy { !$0.onMain && $0.appearance == .darkAqua })
    }

    @Test("The results of a replaced request are dropped")
    func replacedRequest() async throws {
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (returned, finish) = AsyncStream<Void>.makeStream()
        let icons = LocalIcons { url in
            if url.lastPathComponent == "a" {
                enter.yield()
                // Not `for await` on the calling task: that one is cancelled by the replacement.
                await Task.detached { for await _ in gate { break } }.value
                finish.yield()
            }
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        let (loaded, report) = AsyncStream<FileName>.makeStream()
        icons.load([entry("a")], in: .root, for: drawing) { report.yield($0) }
        for await _ in entered { break }
        icons.load([entry("b")], in: .root, for: drawing) { report.yield($0) }
        var names = loaded.makeAsyncIterator()
        #expect(await names.next() == entry("b").name)

        open.yield()
        for await _ in returned { break }
        try await Task.sleep(for: .milliseconds(50))
        report.finish()
        #expect(await names.next() == nil)
        #expect(icons.cached(for: entry("a")) == nil)
    }

    @Test("The cache is bounded")
    func boundedCache() async {
        let icons = LocalIcons { _ in NSImage(size: NSSize(width: 16, height: 16)) }
        let entries = (0...LocalIcons.limit).map { entry("\($0)") }
        let (loaded, report) = AsyncStream<FileName>.makeStream()
        icons.load(entries, in: .root, for: drawing) { report.yield($0) }
        var names = loaded.makeAsyncIterator()
        for _ in entries {
            _ = await names.next()
        }
        #expect(entries.filter { icons.cached(for: $0) != nil }.count == LocalIcons.limit)
    }

    @Test("A name that is not UTF-8 keeps its bytes in the URL")
    func rawNames() async throws {
        let calls = Calls()
        let icons = LocalIcons { url in
            calls.record(url)
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        let name = FileName(raw: Data([0x62, 0xff, 0xfe]))
        let file = Entry(name: name, kind: .file, isHidden: false, backendSpecific: [:])
        let (loaded, report) = AsyncStream<FileName>.makeStream()
        icons.load([file], in: .root, for: drawing) { report.yield($0) }
        var names = loaded.makeAsyncIterator()
        #expect(await names.next() == name)
        #expect(calls.paths == [Data([0x2f, 0x62, 0xff, 0xfe])])
    }

    @Test("The default loader reads the icon of a file")
    func effectiveIcon() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cfm-icon-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await LocalIcons.effectiveIcon(file) != nil)
    }
}

/// Found by measurement 4 of `Perf_App_PaneLoad`: the first draw of each icon takes milliseconds, and unknown types all
/// look the same.
@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_TypeIcons {
    @Test("Types that the system does not know share the icon of plain data; unknown packages keep theirs")
    func unknownTypes() throws {
        let icons = TypeIcons()
        let data = icons.icon(for: .data)
        let file = try #require(UTType(filenameExtension: "cfmunknown", conformingTo: .data))
        let package = try #require(UTType(filenameExtension: "cfmunknown", conformingTo: .directory))
        #expect(file.isDynamic)
        #expect(icons.icon(for: file) === data)
        #expect(icons.icon(for: package) !== data)
    }
}
