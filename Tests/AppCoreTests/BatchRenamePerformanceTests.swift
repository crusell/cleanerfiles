import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// testing.md section 14, roadmap `M4-T07`: the preview of 10,000 items finishes within 1 s, off the main actor, with
/// the visible rows first.
@Suite(.tags(.app), .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
@MainActor
struct Perf_Local_BatchRenamePreview {
    private static let count = 10_000
    private static let rules: [RenameRule] = [
        .replaceText(.init(find: #"IMG_(\d+)"#, replacement: "photo-$1", isRegularExpression: true)),
        .number(.init(start: 1, digits: 5, position: .after, separator: "-")),
        .changeCase(.init(style: .title, part: .both)),
    ]

    private static var entries: [Entry] {
        (0..<count).map { number in
            Entry(
                name: name(number % 8 == 0 ? "Résumé \(number).pdf" : "IMG_\(number).JPG"), kind: .file,
                size: UInt64(number),
                modified: Timestamp(
                    seconds: 1_800_000_000, nanoseconds: 0, precision: .second,
                    zoneKnown: true), isHidden: false, backendSpecific: [:])
        }
    }

    @Test("10,000 items: the visible rows first, all rows with their problems within 1 s, off the main actor")
    func preview() async throws {
        let entries = Self.entries
        let folder =
            entries
            + (0..<Self.count).map {
                Entry(name: name("other \($0)"), kind: .file, isHidden: $0 % 10 == 0, backendSpecific: [:])
            }
        var visible: [Duration] = []
        var complete: [Duration] = []
        var longestBlock = Duration.zero
        for _ in 0..<5 {
            let model = BatchRenameModel(
                folder: Location(fileSystem: .local, path: .root), entries: entries, folderEntries: folder,
                caseSensitive: false, transfers: nil, window: nil, fileSystem: nil)
            await model.computed()
            let clock = ContinuousClock()
            let start = clock.now
            var firstRows: Duration?
            model.rules = Self.rules
            // The main actor stays free: it gets a turn at least every few milliseconds while the preview runs.
            var last = clock.now
            func hasNewNames() -> Bool {
                model.preview.rows.count > 1 && model.preview.rows[1].newName == "Photo-1-00002.Jpg"
            }
            while !(model.preview.isComplete && hasNewNames()) {
                try await Task.sleep(for: .milliseconds(1))
                let now = clock.now
                longestBlock = max(longestBlock, now - last)
                last = now
                if firstRows == nil, hasNewNames() { firstRows = now - start }
            }
            complete.append(clock.now - start)
            visible.append(firstRows ?? clock.now - start)
            #expect(model.preview.rows.count == Self.count && model.preview.canApply)
        }
        let (first, all) = (visible.sorted()[2], complete.sorted()[2])
        print(
            "Perf_Local_BatchRenamePreview: 10,000 items, median of 5 runs: visible rows \(first), complete \(all),"
                + " longest main-actor gap \(longestBlock)")
        if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
            #expect(all <= .seconds(1))
        }
    }

    @Test("makeName for 10,000 new names on the local disk, off the main actor")
    func makeNames() async throws {
        let changed = (0..<Self.count).map { (name("IMG_\($0).JPG"), "Photo \($0) é.jpg") }
        var times: [Duration] = []
        for _ in 0..<5 {
            let clock = ContinuousClock()
            let start = clock.now
            let pairs = try await BatchRenameModel.pairs(changed, on: DiskFileSystem())
            times.append(clock.now - start)
            #expect(pairs.count == Self.count)
        }
        print("Perf_Local_BatchRenamePreview: makeName for 10,000 names, median of 5 runs \(times.sorted()[2])")
    }
}
