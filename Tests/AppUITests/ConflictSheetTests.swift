import AppKit
import EngineProtocol
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppUI

private let british = Locale(identifier: "en_GB")

private func location(_ path: String, on fileSystem: FileSystemID = .local) -> Location {
    var result = VFSPath.root
    for part in path.split(separator: "/") {
        result = try! result.appending(String(part))
    }
    return Location(fileSystem: fileSystem, path: result)
}

private func time(_ seconds: Int64, _ precision: Timestamp.Precision = .second, zone: Bool = true) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: precision, zoneKnown: zone)
}

private func entry(
    _ name: String, _ kind: Entry.Kind = .file, size: UInt64? = 10, modified: Timestamp? = time(1_000_000)
)
    -> Entry
{
    Entry(
        name: FileName(raw: Data(name.utf8)), kind: kind, size: kind == .directory ? nil : size, modified: modified,
        isHidden: false, backendSpecific: [:])
}

private func conflict(
    _ kind: ConflictKind, name: String = "a.txt", source: Entry? = nil, destination: Entry? = nil,
    missingDestination: Bool = false, canResume: Bool = false, old: Bool = false, folder: String = "srv/upload"
) -> Conflict {
    let entryKind: Entry.Kind = kind == .directoryExists ? .directory : .file
    let defaultDestination = entry(
        name, kind == .typeMismatch ? .directory : entryKind, modified: time(2_000_000))
    return Conflict(
        jobID: JobID(), itemID: JobItemID(), kind: kind, source: source ?? entry(name, entryKind),
        destination: missingDestination ? nil : destination ?? defaultDestination, remaining: 0, canResume: canResume,
        sourceLocation: location("Users/a/\(name)"), destinationLocation: location("\(folder)/\(name)"),
        isAboutOldFile: old)
}

private func job(items: Int = 1, expanded: Bool = true) -> Job {
    let counters = JobCounters(
        expansionComplete: expanded, itemsTotal: items, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 10,
        bytesDone: 0, pendingDecisions: 1)
    let spec = JobSpec(
        operation: .copy(
            sources: [SourceRef(location: location("Users/a/a.txt"))], destinationDirectory: location("srv/job-folder"))
    )
    return Job(
        id: JobID(), spec: spec, priorityClass: .user, queuePosition: 0, groupID: nil, state: .running,
        pauseReason: nil, counters: counters, createdAt: Date(timeIntervalSince1970: 0), startedAt: nil,
        finishedAt: nil, summary: nil)
}

private func content(_ conflict: Conflict, job theJob: Job? = job(), remaining: Int = 0) -> ConflictSheetContent {
    ConflictSheetContent(conflict, job: theJob, remaining: remaining, locale: british)
}

/// The text without the isolates around names.
private func plain(_ text: String?) -> String {
    (text ?? "").replacingOccurrences(of: "\u{2068}", with: "").replacingOccurrences(of: "\u{2069}", with: "")
}

/// One question of each sort.
private let questions: [Conflict] = [
    conflict(.fileExists), conflict(.directoryExists), conflict(.typeMismatch), conflict(.caseCollision),
    conflict(.partialExists, canResume: true), conflict(.partialExists), conflict(.partialExists, old: true),
    conflict(.remoteChanged), conflict(.remoteChanged, missingDestination: true),
    conflict(.fileExists, destination: entry("a.txt")),
]

@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ConflictSheet {
    private func decisions(_ content: ConflictSheetContent) -> [ConflictDecision] {
        content.choices.map(\.decision)
    }

    @Test("The choices, their order and the default of each kind")
    func choices() {
        let file = content(conflict(.fileExists))
        #expect(decisions(file) == [.stop, .skip, .keepBoth, .replace])
        #expect(file.choices.map(\.title) == ["Stop", "Skip", "Keep Both", "Replace"])
        #expect(file.defaultDecision == .keepBoth)
        #expect(file.choices.allSatisfy { $0.isEnabled && !$0.needsConfirmationForAll })

        let folder = content(conflict(.directoryExists))
        #expect(decisions(folder) == [.stop, .skip, .keepBoth, .merge, .replaceFolder])
        #expect(folder.choices.last?.title == "Replace Folder…")
        #expect(folder.choices.filter(\.needsConfirmation).map(\.decision) == [.replaceFolder])
        #expect(folder.defaultDecision == .merge)

        let mismatch = content(conflict(.typeMismatch))
        #expect(decisions(mismatch) == [.stop, .skip, .keepBoth, .replace])
        #expect(mismatch.defaultDecision == .keepBoth)
        // Onto a folder it asks once more, onto a file it does not.
        #expect(mismatch.choices.filter(\.needsConfirmation).map(\.decision) == [.replace])
        let ontoFile = content(
            conflict(.typeMismatch, source: entry("a.txt", .directory), destination: entry("a.txt")))
        #expect(ontoFile.choices.allSatisfy { !$0.needsConfirmation })
        // For all, a later one can replace a folder.
        #expect(ontoFile.choices.filter(\.needsConfirmationForAll).map(\.decision) == [.replace])
        #expect(ontoFile.confirmation?.text.contains("replaces that folder too") == true)
        #expect(mismatch.choices.filter(\.needsConfirmationForAll).map(\.decision) == [.replace])

        let cased = content(conflict(.caseCollision))
        #expect(decisions(cased) == [.stop, .skip, .keepBoth])
        #expect(cased.defaultDecision == .keepBoth)

        let partial = content(conflict(.partialExists, canResume: true))
        #expect(decisions(partial) == [.skip, .startOver, .resume])
        #expect(partial.choices.map(\.title) == ["Skip", "Start Over", "Resume"])
        #expect(partial.defaultDecision == .resume)
        #expect(partial.choices.allSatisfy { $0.isEnabled })

        let remote = content(conflict(.remoteChanged))
        #expect(remote.choices.map(\.title) == ["Overwrite", "Discard Mine"])
        #expect(decisions(remote) == [.replace, .skip])
        #expect(remote.defaultDecision == nil)
        #expect(remote.applyToAllTitle == nil)
    }

    @Test("Nothing that destroys data is the default")
    func harmlessDefaults() {
        for question in questions {
            let value = content(question, remaining: 3).defaultDecision
            #expect(value != .replace && value != .replaceFolder && value != .startOver)
        }
    }

    @Test("Without canResume, Resume is disabled, the reason is stated and Skip is the default")
    func cannotResume() {
        let value = content(conflict(.partialExists))
        #expect(value.choices.filter { !$0.isEnabled }.map(\.decision) == [.resume])
        #expect(value.defaultDecision == .skip)
        #expect(value.notes.contains { $0.contains("cannot go on from the partial copy") })
    }

    @Test("A file in the way under the name of a replaced file")
    func oldFile() {
        let old = entry(".a.txt.cfmold")
        let value = content(conflict(.partialExists, destination: old, old: true), job: job(items: 9), remaining: 4)
        #expect(decisions(value) == [.skip, .startOver])
        #expect(value.choices.last?.title == "Delete That File…")
        #expect(value.choices.last?.needsConfirmation == true)
        #expect(value.defaultDecision == .skip)
        #expect(value.applyToAllTitle == nil)
        #expect(plain(value.title) == "A file is in the way of “a.txt”")
        #expect(value.notes.contains { plain($0).contains("may be an older version of your file") })
        #expect(value.destinationCard.name == ".a.txt.cfmold")
        #expect(value.confirmation?.decision == .startOver)
        #expect(value.confirmation?.text.contains("Trash") == true)
    }

    @Test("A confirmation exists only where one is needed, and says what happens to a folder")
    func confirmations() {
        let folder = content(conflict(.directoryExists))
        #expect(folder.confirmation?.decision == .replaceFolder)
        #expect(folder.confirmation?.text.contains("Everything in it goes to the Trash") == true)
        #expect(folder.confirmation?.text.contains("deleted for good") == true)
        #expect(content(conflict(.typeMismatch)).confirmation?.decision == .replace)
        for kind in [ConflictKind.fileExists, .caseCollision, .remoteChanged] {
            #expect(content(conflict(kind)).confirmation == nil)
        }
        #expect(content(conflict(.partialExists, canResume: true)).confirmation == nil)
    }

    @Test("A remote file that is gone")
    func remoteGone() {
        let value = content(conflict(.remoteChanged, missingDestination: true))
        #expect(value.choices.first { $0.decision == .replace }?.isEnabled == true)
        #expect(value.destinationCard.missing == "This file is no longer on the server.")
        #expect(value.destinationCard.size == nil)
    }

    @Test("An entry that is missing elsewhere says that its details are not known")
    func missing() {
        let value = content(conflict(.fileExists, missingDestination: true))
        #expect(value.destinationCard.missing == "The details are not known.")
        #expect(plain(value.destinationCard.name) == "a.txt")
    }

    @Test("Identical files default to Skip")
    func identical() {
        let value = content(conflict(.fileExists, destination: entry("a.txt")))
        #expect(value.defaultDecision == .skip)
        #expect(value.notes == ["The files appear identical"])
        // Two unknown sizes are not equal ones, and dates that cannot be ordered are not equal ones.
        let unknown = content(
            conflict(.fileExists, source: entry("a.txt", size: nil), destination: entry("a.txt", size: nil)))
        #expect(unknown.defaultDecision == .keepBoth)
        let other = content(conflict(.fileExists, destination: entry("a.txt", size: 11)))
        #expect(other.defaultDecision == .keepBoth && other.notes.isEmpty)
        let folders = content(conflict(.directoryExists, destination: entry("a.txt", .directory)))
        #expect(folders.notes.isEmpty)
    }

    @Test("Newer only outside the tolerance and with known zones")
    func newer() {
        func labels(_ source: Timestamp, _ destination: Timestamp) -> [[String]] {
            let value = content(
                conflict(
                    .fileExists, source: entry("a.txt", modified: source),
                    destination: entry("a.txt", modified: destination)))
            return [value.sourceCard.labels, value.destinationCard.labels]
        }
        #expect(labels(time(10_000), time(9_000)) == [["newer"], []])
        #expect(labels(time(9_000), time(10_000)) == [[], ["newer"]])
        #expect(labels(time(10_002), time(10_000)) == [[], []])
        #expect(labels(time(10_059), time(10_000, .minute)) == [[], []])
        #expect(labels(time(13_600, zone: false), time(10_000)) == [[], []])
        #expect(labels(time(90_000, zone: false), time(10_000)) == [["newer"], []])
    }

    @Test("Larger, and sizes in exact bytes")
    func larger() {
        let value = content(
            conflict(.fileExists, source: entry("a.txt", size: 38_112), destination: entry("a.txt", size: 37_480)))
        #expect(value.sourceCard.size == "38,112 bytes")
        #expect(value.sourceCard.labels.contains("larger"))
        #expect(!value.destinationCard.labels.contains("larger"))
        let one = content(conflict(.fileExists, source: entry("a.txt", size: 1)))
        #expect(one.sourceCard.size == "1 byte")
        #expect(content(conflict(.directoryExists)).sourceCard.size == "Folder")
    }

    @Test("A date is no more precise than its timestamp")
    func dates() {
        func date(_ precision: Timestamp.Precision) -> String {
            content(conflict(.fileExists, source: entry("a.txt", modified: time(1_000_000_000, precision))))
                .sourceCard.date ?? ""
        }
        #expect(date(.day).contains("2001") && !date(.day).contains(":"))
        // The day of the server, whatever the zone of the user makes of its midnight.
        let west = ConflictSheetContent(
            conflict(.fileExists, source: entry("a.txt", modified: time(1_000_080_000, .day))), job: nil, remaining: 0,
            locale: Locale(identifier: "en_GB"), timeZone: .init(secondsFromGMT: -8 * 3_600)!)
        #expect(west.sourceCard.date?.contains("10 Sep") == true)
        #expect(date(.minute).filter { $0 == ":" }.count == 1)
        #expect(date(.second).filter { $0 == ":" }.count == 2)
    }

    @Test("The checkbox speaks of all further conflicts, not only of those that wait now")
    func checkbox() {
        #expect(
            content(conflict(.fileExists), job: job(items: 9), remaining: 1).applyToAllTitle
                == "Apply to all further conflicts of this kind (1 waiting now)")
        #expect(
            content(conflict(.fileExists), job: job(items: 9), remaining: 4).applyToAllTitle
                == "Apply to all further conflicts of this kind (4 waiting now)")
        #expect(
            content(conflict(.fileExists), job: job(items: 9)).applyToAllTitle
                == "Apply to all further conflicts of this kind")
        #expect(content(conflict(.fileExists), job: job(expanded: false)).applyToAllTitle != nil)
        #expect(content(conflict(.fileExists), job: nil).applyToAllTitle != nil)
        #expect(content(conflict(.fileExists), job: job()).applyToAllTitle == nil)
    }

    @Test("The title names the folder of the item, also a nested one")
    func folders() {
        let nested = content(conflict(.fileExists, folder: "srv/upload/deep/er"))
        #expect(plain(nested.title) == "“a.txt” already exists in “er”")
        #expect(plain(nested.subtitle) == "Copying to /srv/upload/deep/er")
        var question = conflict(.fileExists)
        question.destinationLocation = nil
        #expect(plain(content(question).title) == "“a.txt” already exists in “job-folder”")
        #expect(plain(content(question, job: nil).title) == "“a.txt” already exists")
    }

    @Test("Partial data is named after the file, never after the temporary name")
    func partialName() {
        let value = content(
            conflict(.partialExists, destination: entry(".a.txt.cfmpart", size: 4), canResume: true))
        #expect(plain(value.title) == "Resume “a.txt”?")
        #expect(value.destinationCard.name == "a.txt")
        #expect(value.sourceCard.name == "a.txt")
        #expect(value.notes.contains { plain($0).contains("4 bytes of 10 bytes") })
        var question = conflict(.partialExists, destination: entry(".a.txt.cfmpart", size: 4))
        question.destinationLocation = nil
        #expect(content(question).destinationCard.name == "a.txt")
    }

    @Test("Two entries with one name state no difference of spelling")
    func spelling() {
        let value = content(conflict(.fileExists))
        let words = ([value.title, value.subtitle ?? ""] + value.notes).joined(separator: " ").lowercased()
        for word in ["case", "spell", "differ", "same name", "identical"] {
            #expect(!words.contains(word))
        }
        #expect(content(conflict(.caseCollision)).title.contains("only in case"))
    }

    @Test(
        "Every character of a name is visible or escaped",
        arguments: [
            ("one\ntwo.txt", "one\\u{0A}two.txt"),
            ("invoice\u{202E}fdp.exe", "invoice\\u{202E}fdp.exe"),
            ("a\u{2066}b\u{2069}c", "a\\u{2066}b\\u{2069}c"),
            ("tab\there\u{7F}\u{200F}\u{061C}", "tab\\u{09}here\\u{7F}\\u{200F}\\u{61C}"),
            ("line\u{2028}break", "line\\u{2028}break"),
            (String(repeating: "x", count: 251) + ".txt", String(repeating: "x", count: 251) + ".txt"),
            ("שלום.txt", "שלום.txt"),
        ])
    func names(raw: String, shown: String) {
        let value = content(conflict(.fileExists, name: raw))
        #expect(value.sourceCard.name == shown)
        #expect(value.destinationCard.name == shown)
        #expect(value.title.contains("\u{2068}\(shown)\u{2069}"))
        #expect(!value.title.unicodeScalars.contains("\n") && !value.title.unicodeScalars.contains("\u{202E}"))
    }

    @Test("No text is a key of the catalogue")
    func strings() {
        for question in questions {
            let value = content(question, job: job(items: 9), remaining: 2)
            var texts = [value.title, value.subtitle ?? "", value.applyToAllTitle ?? ""]
            texts += value.notes + value.choices.map(\.title) + [ConflictSheetContent.laterTitle(british)]
            texts.append(ConflictSheetContent.optionsTitle(british))
            for card in [value.sourceCard, value.destinationCard] {
                texts += [card.heading, card.size ?? "", card.date ?? "", card.missing ?? ""] + card.labels
            }
            if let step = value.confirmation {
                texts += [step.title, step.text, step.confirmTitle, step.backTitle, step.applyToAllText ?? ""]
            }
            #expect(texts.allSatisfy { !$0.hasPrefix("conflict.") })
        }
    }
}

// MARK: - The view

/// What the view reports.
@MainActor private final class Answers {
    var decisions: [ConflictDecision] = []
    var applyToAll: [Bool] = []
    var later = 0
}

/// A view in a window that is never shown.
@MainActor private struct Hosted {
    let window: NSWindow
    let answers = Answers()

    init(_ question: Conflict, confirming: Bool = false) {
        let answers = answers
        let view = ConflictSheet(
            conflict: question, job: job(items: 9), remaining: 2, confirming: confirming,
            answer: {
                answers.decisions.append($0)
                answers.applyToAll.append($1)
            }, later: { answers.later += 1 })
        window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        window.layoutIfNeeded()
    }

    func press(_ characters: String, keyCode: UInt16) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: keyCode)!
        _ = window.performKeyEquivalent(with: event)
    }

    func pressReturn() { press("\r", keyCode: 36) }
    func pressEscape() { press("\u{1b}", keyCode: 53) }

    /// Presses the button with this title through accessibility. SwiftUI makes its elements only when an assistive
    /// app asks for them, so the test process asks itself. The elements are objects of SwiftUI's own, which do not
    /// conform to `NSAccessibilityProtocol` for Swift.
    func press(button title: String) throws {
        _ = NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let button = try #require(Self.button(title, in: window.contentView), "No button \(title)")
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    private static func button(_ title: String, in object: Any?) -> NSObject? {
        guard let element = object as? NSObject else { return nil }
        func value(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        if value("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue,
            value("accessibilityLabel") as? String == title || value("accessibilityTitle") as? String == title
        {
            return element
        }
        for child in value("accessibilityChildren") as? [Any] ?? [] {
            if let found = Self.button(title, in: child) { return found }
        }
        return nil
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ConflictSheetKeys {
    @Test("Return answers with the default and with nothing else, Escape only postpones", arguments: questions.indices)
    func keys(index: Int) {
        let question = questions[index]
        let expected = content(question, job: job(items: 9), remaining: 2).defaultDecision
        var sheet = Hosted(question)
        sheet.pressReturn()
        #expect(sheet.answers.decisions == (expected.map { [$0] } ?? []))
        #expect(sheet.answers.later == 0)
        // A second answer does nothing.
        sheet.pressReturn()
        #expect(sheet.answers.decisions.count == (expected == nil ? 0 : 1))

        sheet = Hosted(question)
        sheet.pressEscape()
        #expect(sheet.answers.decisions == [])
        #expect(sheet.answers.later == 1)
        #expect(!sheet.window.isVisible)
    }

    @Test("The buttons fit in the sheet with their whole titles", arguments: questions.indices)
    func width(index: Int) {
        let content = ConflictSheetContent(questions[index], job: job(items: 9), remaining: 2)
        let row = NSHostingController(rootView: ConflictButtons(content: content, later: {}, choose: { _ in }))
        let width = row.view.fittingSize.width
        #expect(width > 100 && width <= ConflictSheet.contentWidth)
    }

    @Test("In the confirmation step only its second button answers", arguments: [1, 2, 6])
    func confirmation(index: Int) throws {
        let question = questions[index]
        let step = try #require(content(question).confirmation)
        // Each goes back without an answer. Pressed again, it does what it does in the sheet itself.
        let byReturn = Hosted(question, confirming: true)
        let byEscape = Hosted(question, confirming: true)
        for (sheet, key) in [(byReturn, Hosted.pressReturn), (byEscape, Hosted.pressEscape)] {
            key(sheet)()
            #expect(sheet.answers.decisions == [] && sheet.answers.later == 0)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            sheet.window.layoutIfNeeded()
            key(sheet)()
        }
        let expected = content(question, job: job(items: 9), remaining: 2).defaultDecision
        #expect(byReturn.answers.decisions == (expected.map { [$0] } ?? []) && byReturn.answers.later == 0)
        #expect(byEscape.answers.decisions == [] && byEscape.answers.later == 1)

        let sheet = Hosted(question, confirming: true)
        try sheet.press(button: step.confirmTitle)
        #expect(!sheet.window.isVisible)
        #expect(sheet.answers.decisions == [step.decision])
        #expect(sheet.answers.later == 0)
    }
}
