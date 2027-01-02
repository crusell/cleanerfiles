import AppKit
import ConnectionStore
import EngineProtocol
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_SyncWindow {
    private func shows(_ text: String, in panel: NSPanel) -> Bool {
        panel.elements.texts.contains { $0.contains(text) }
    }

    /// SwiftUI takes in a change in a later turn of the main actor.
    private func wait(for text: String, in panel: NSPanel) async throws {
        try await wait("\(text)") { shows(text, in: panel) }
    }

    private func wait(_ what: Comment, until condition: () -> Bool) async throws {
        try await AppUITests.wait(what, until: condition)
    }

    // MARK: - Setup

    @Test("Each mode says what it does in the chosen direction, and whether something is deleted")
    func modes() {
        func text(_ mode: SyncSpec.Mode, _ direction: SyncSpec.Direction = .leftToRight) -> String {
            SyncWindowTexts.explanation(mode, direction)
        }
        for mode in [SyncSpec.Mode.oneWay, .twoWay] {
            #expect(text(mode).hasSuffix("Nothing is deleted on either side."))
            #expect(text(mode, .rightToLeft).hasSuffix("Nothing is deleted on either side."))
        }
        #expect(
            text(.oneWay).contains("from left to right") && text(.oneWay, .rightToLeft).contains("from right to left"))
        #expect(text(.twoWay).contains("the newer one replaces the older one without a question"))
        #expect(text(.mirror).contains("The left side always wins"))
        #expect(text(.mirror).hasSuffix("Everything that is only on the right is deleted."))
        #expect(text(.mirror, .rightToLeft).contains("The right side always wins"))
        #expect(text(.mirror, .rightToLeft).hasSuffix("Everything that is only on the left is deleted."))
        #expect(SyncWindowTexts.clockNote(.twoWay)?.contains("never makes the sync delete") == true)
        #expect(SyncWindowTexts.clockNote(.mirror) == nil)
    }

    @Test("The setup has both folders, the options and the two buttons, and the text follows the mode")
    func setup() async throws {
        let fixture = try await SyncFixture(server: true)
        let panel = fixture.panel()
        for text in [
            "/Users/a/Site", "\u{2068}web01\u{2069}:\u{2068}/srv/Backup\u{2069}", "Nothing changes until you review",
            "Include hidden items", "Move deleted items to Trash where possible", "Preserve modification dates",
            SyncWindowTexts.explanation(.oneWay, .leftToRight), "Direction",
        ] {
            #expect(shows(text, in: panel), "\(text)")
        }
        #expect(!panel.elements.hasButton("Delete Preset…"))

        fixture.session.setup.mode = .twoWay
        try await wait(for: SyncWindowTexts.explanation(.twoWay, .leftToRight), in: panel)
        #expect(!shows("Direction", in: panel), "Two-Way has none")

        panel.pressEscape()
        #expect(fixture.calls == [.close])
        #expect(fixture.session.phase == .setup)
        panel.pressReturn()
        try await wait("The comparison") { fixture.engine.comparisons == 1 }
    }

    @Test("Checksum can be chosen only when both sides have one in common, and else there is a reason")
    func checksum() async throws {
        func item(_ canCompare: Bool) throws -> NSMenuItem {
            let menu = NSHostingMenu(
                rootView: SyncComparisonItems(selection: .constant(.sizeAndModified), canCompareByChecksum: canCompare))
            menu.update()
            #expect(menu.items.map(\.title) == ["Size and modification date", "Size only", "Checksum (slower)"])
            #expect(menu.items.prefix(2).map(\.isEnabled) == [true, true])
            return try #require(menu.items.last)
        }
        #expect(try !item(false).isEnabled)
        #expect(try item(true).isEnabled)

        let reason = "Checksum needs two folders"
        let without = try await SyncFixture()
        #expect(shows(reason, in: without.panel()))
        let both = SyncSamples.capabilities(checksums: [.sha256])
        let with = try await SyncFixture(left: both, right: both)
        #expect(!shows(reason, in: with.panel()))
    }

    @Test("A side that keeps no dates is named")
    func dates() async throws {
        let fixture = try await SyncFixture(right: SyncSamples.capabilities(times: false))
        #expect(shows("The right side keeps no modification dates", in: fixture.panel()))
        #expect(SyncWindowTexts.datesNote([]) == nil)
        #expect(SyncWindowTexts.datesNote([.left])?.contains("left") == true)
        #expect(SyncWindowTexts.datesNote([.left, .right])?.contains("Neither") == true)
    }

    @Test("Why a folder cannot be read is under its card, and an archive cannot be compared at all")
    func folderErrors() async throws {
        let fixture = try await SyncFixture()
        let panel = fixture.panel()
        try await fixture.compare()
        fixture.engine.endComparison(.permissionDenied(fixture.session.setup.right.path))
        try await wait(for: "Can’t read \u{2068}/srv/Backup\u{2069}: permission denied.", in: panel)
        #expect(fixture.session.phase == .setup)

        let file = TransferSamples.location("a.zip")
        fixture.session.setup.left = Location(fileSystem: .archive(container: file), path: .root)
        try await wait(for: "A folder in an archive can’t be synchronised.", in: panel)
        panel.pressReturn()
        #expect(fixture.session.phase == .setup, "Compare is disabled")

        let folder = fixture.session.setup.right
        #expect(SyncWindowTexts.problem(.notFound(folder.path), with: folder).contains("doesn’t exist"))
        #expect(SyncWindowTexts.problem(.notADirectory(folder.path), with: folder).contains("is not a folder"))
        #expect(SyncWindowTexts.problem(SyncSessionModel.unknownServer, with: folder).contains("no longer"))
    }

    @Test("A card takes one item of this Mac or of a known server")
    func drops() async throws {
        let (local, known) = (
            TransferSamples.location("a"), TransferSamples.location("b", on: .connection(SyncSamples.server))
        )
        func dropped(_ locations: [Location]) async -> Location? {
            await SyncFolderDrop.location(of: locations.map { .location($0) }) { $0 == SyncSamples.server }
        }
        #expect(await dropped([local]) == local)
        #expect(await dropped([known]) == known)
        #expect(await dropped([TransferSamples.location("b", on: .connection(ConnectionID()))]) == nil)
        #expect(await dropped([Location(fileSystem: .archive(container: local), path: .root)]) == nil)
        #expect(await dropped([local, known]) == nil)
        #expect(await dropped([]) == nil)
        let url = URL(filePath: "/srv/www", directoryHint: .isDirectory)
        #expect(await SyncFolderDrop.location(of: url) == TransferSamples.location("srv/www"))
    }

    // MARK: - Compare

    @Test("While it compares, the count and the path show, and Stop goes back to the setup")
    func comparing() async throws {
        let fixture = try await SyncFixture()
        let panel = fixture.panel()
        try await fixture.compare()
        fixture.engine.send(
            .progress(
                .init(
                    requestID: RequestID(), itemsCompared: 42, currentPath: TransferSamples.location("assets").path)))
        try await wait(for: "42 items checked", in: panel)
        #expect(shows("Comparing Folders…", in: panel) && shows("/assets", in: panel))
        #expect(!panel.elements.hasButton("Synchronise 1 Item"))
        try panel.elements.press(button: "Stop")
        #expect(fixture.session.phase == .setup)
    }

    @Test("While a server reconnects, the comparison is paused and Retry Now connects at once")
    func paused() async throws {
        let fixture = try await SyncFixture(server: true)
        let panel = fixture.panel()
        try await fixture.compare()
        #expect(fixture.connections.change(SyncSamples.server, to: .reconnecting(attempt: 2)))
        try await wait(for: "Comparison Paused", in: panel)
        #expect(shows("Lost connection to \u{2068}web01\u{2069} after 0 items.", in: panel))
        #expect(shows("Reconnecting, attempt 2…", in: panel))
        #expect(panel.elements.hasButton("Stop"))
        try panel.elements.press(button: "Retry Now")
        #expect(fixture.calls == [.reconnect(SyncSamples.server)])
        #expect(fixture.connections.change(SyncSamples.server, to: .connected))
        try await wait(for: "Comparing Folders…", in: panel)
    }

    @Test("A failure says why, with Back and Try Again")
    func failed() async throws {
        let fixture = try await SyncFixture()
        let panel = fixture.panel()
        try await fixture.compare()
        fixture.engine.endComparison(.timedOut)
        try await wait(for: "The Folders Couldn’t Be Compared", in: panel)
        #expect(shows("The server did not answer in time.", in: panel))
        try panel.elements.press(button: "Try Again")
        try await wait("Another comparison") { fixture.engine.comparisons == 2 }
        fixture.engine.endComparison(.unsupported(operation: "syncIntoItself"))
        // Under a card of the setup.
        try await wait(for: "one of them is in the other", in: panel)
        #expect(fixture.session.phase == .setup)
        try await fixture.compare()
        fixture.engine.endComparison(.timedOut)
        try await wait(for: "The Folders Couldn’t Be Compared", in: panel)
        try panel.elements.press(button: "Back")
        #expect(fixture.session.phase == .setup)
        #expect(SyncWindowTexts.reason(.cancelled) == "The comparison was cancelled.")
    }

    @Test("To connect a server the main window comes to the front, and then the sync window again")
    func connecting() async throws {
        let fixture = try await SyncFixture(server: true)
        fixture.disconnect()
        let panel = fixture.panel()
        fixture.session.compare()
        try await wait(for: "Connecting to \u{2068}web01\u{2069}…", in: panel)
        #expect(fixture.calls.isEmpty, "The sync window would still open in front of it")
        for _ in 1...2 { NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel) }
        try await wait("The main window") { fixture.calls == [.main] }
        try await fixture.endLogin(.authenticationFailed(reason: "x"))
        try await wait("The sync window") { fixture.calls == [.main, .sync] }
        #expect(shows("The credentials were not accepted.", in: panel))

        fixture.session.compare()
        try await wait("The main window again") { fixture.calls == [.main, .sync, .main] }
        try await fixture.endLogin()
        try await wait("The sync window again") { fixture.calls == [.main, .sync, .main, .sync] }
        try await wait(for: "Comparing Folders…", in: panel)
    }

    // MARK: - Preview

    @Test("The preview has the filters with their counts, the summary and the button that says what happens")
    func preview() async throws {
        let fixture = try await SyncFixture()
        try await fixture.showPreview([
            SyncSamples.newFile(0), SyncSamples.same(1),
            SyncSamples.entry(2, "odd", .differentUndetermined, left: .file, right: .file, isConflict: true),
        ])
        let panel = fixture.panel()
        for text in [
            "All 3", "Changes 2", "Conflicts 1", "1 to copy", "0 to update", "0 to delete", "1 conflict",
            "1 identical", "One-Way",
        ] {
            #expect(shows(text, in: panel), "\(text)")
        }
        #expect(!shows("may have changed", in: panel))
        #expect(!panel.elements.hasButton("Save as Preset…"), "There is no place for presets here")
        #expect(SyncRunConfirmation(fixture.session) == nil)
        try panel.elements.press(button: "Synchronise 1 Item")
        try await wait("The job") { fixture.engine.submits.count == 1 }
    }

    @Test("Return in the name filter runs nothing, and outside it runs the sync")
    func returnInTheFilter() async throws {
        let fixture = try await SyncFixture()
        try await fixture.showPreview([SyncSamples.newFile(0), SyncSamples.newFile(1)])
        let panel = fixture.panel()
        panel.layoutIfNeeded()
        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(field).first
        }
        let filter = try #require(panel.contentView.flatMap(field))
        #expect(panel.makeFirstResponder(filter))
        // SwiftUI moves the shortcut in a later turn.
        for _ in 0..<50 { await Task {}.value }
        panel.pressReturn()
        for _ in 0..<50 { await Task {}.value }
        #expect(fixture.engine.submits.isEmpty)

        panel.makeFirstResponder(nil)
        for _ in 0..<50 { await Task {}.value }
        panel.pressReturn()
        try await wait("The job") { fixture.engine.submits.count == 1 }
    }

    @Test("Folders without a difference are in sync, and there is only Done")
    func inSync() async throws {
        let fixture = try await SyncFixture()
        try await fixture.showPreview([SyncSamples.same(0), SyncSamples.same(1)])
        let panel = fixture.panel()
        #expect(shows("Folders Are in Sync", in: panel))
        #expect(shows("2 items are identical. Nothing to copy or delete.", in: panel))
        try panel.elements.press(button: "Done")
        #expect(fixture.calls == [.close])
    }

    @Test("When the folders may have changed a banner offers Compare Again, and Run stays enabled")
    func banner() async throws {
        let fixture = try await SyncFixture()
        try await fixture.showPreview([SyncSamples.newFile(0)], reconnected: true)
        let panel = fixture.panel()
        #expect(shows("The folders may have changed since this comparison.", in: panel))
        #expect(fixture.session.canRun)
        try panel.elements.press(button: "Compare Again")
        try await wait("Another comparison") { fixture.engine.comparisons == 2 }
        #expect(fixture.engine.submits.isEmpty)
    }

    @Test("The button counts items, one and many")
    func runTitles() async throws {
        func title(_ entries: [SyncPlanEntry]) async throws -> String {
            let fixture = try await SyncFixture(.mirror)
            try await fixture.showPreview(entries)
            return SyncWindowTexts.runTitle(try #require(fixture.session.preview))
        }
        let file = SyncSamples.entry(0, "a", .rightOnly, right: .file, .deleteRight)
        #expect(try await title([SyncSamples.newFile(0)]) == "Synchronise 1 Item")
        #expect(try await title([SyncSamples.newFile(0), SyncSamples.newFile(1)]) == "Synchronise 2 Items")
        #expect(try await title([file]) == "Synchronise and Delete 1 Item")
        // The folder with everything in it, and not the copy beside it.
        #expect(try await title([SyncSamples.oldFolder(), SyncSamples.newFile()]) == "Synchronise and Delete 5 Items")
    }

    // MARK: - Confirmation

    @Test("A Mirror run with deletions always asks, and says what goes to the Trash and what is gone for good")
    func mirrorConfirmation() async throws {
        let entries = [SyncSamples.oldFolder(), SyncSamples.newFile(), SyncSamples.same()]
        let title = "Mirror will delete 5 items on the right"
        let trash = "5 items on the right will move to the Trash."
        let forGood = "5 items on the right will be deleted for good. You can’t bring them back."
        for (server, hasTrash, text) in [(false, true, trash), (false, false, forGood), (true, true, forGood)] {
            let fixture = try await SyncFixture(.mirror, server: server, trash: hasTrash)
            try await fixture.showPreview(entries)
            let confirmation = try #require(SyncRunConfirmation(fixture.session))
            #expect(confirmation.title == title)
            #expect(confirmation.paragraphs == [text])
            #expect(confirmation.confirmTitle == "Mirror and Delete 5 Items")
            #expect(!confirmation.isSourceEmpty)
        }
        // With the option off nothing goes to the Trash.
        let fixture = try await SyncFixture(.mirror)
        fixture.session.setup.trashLocalDeletions = false
        try await fixture.showPreview(entries)
        #expect(SyncRunConfirmation(fixture.session)?.paragraphs == [forGood])
        fixture.session.preview?.setIncluded(false, for: [0])
        #expect(SyncRunConfirmation(fixture.session) == nil, "Nothing is deleted any more")
    }

    @Test("Another run asks only when something is deleted for good")
    func otherConfirmations() async throws {
        let entries = [SyncSamples.entry(0, "extra", .rightOnly, right: .file), SyncSamples.newFile()]
        for (server, asks) in [(false, false), (true, true)] {
            let fixture = try await SyncFixture(server: server)
            try await fixture.showPreview(entries)
            #expect(SyncRunConfirmation(fixture.session) == nil)
            fixture.session.preview?.setAction(.deleteRight, for: [0])
            let confirmation = SyncRunConfirmation(fixture.session)
            #expect((confirmation != nil) == asks)
            guard let confirmation else { continue }
            #expect(confirmation.title == "This will delete 1 item on the right")
            #expect(confirmation.confirmTitle == "Synchronise and Delete 1 Item")
        }
    }

    @Test("Deletions on both sides are added up in the title and told apart below it")
    func bothSides() async throws {
        let fixture = try await SyncFixture(.twoWay, server: true)
        try await fixture.showPreview([
            SyncSamples.oldFolder(0, on: .left), SyncSamples.entry(1, "b", .rightOnly, right: .file, .deleteRight),
        ])
        let confirmation = try #require(SyncRunConfirmation(fixture.session))
        #expect(confirmation.title == "This will delete 6 items")
        #expect(
            confirmation.paragraphs == [
                "5 items on the left will move to the Trash.",
                "1 item on the right will be deleted for good. You can’t bring it back.",
            ])
        #expect(confirmation.confirmTitle == "Synchronise and Delete 6 Items")
    }

    @Test(
        "Mirror from an empty folder says that it deletes everything in the other one, with the number of items",
        arguments: [SyncSpec.Direction.leftToRight, .rightToLeft])
    func emptySource(direction: SyncSpec.Direction) async throws {
        let toRight = direction == .leftToRight
        let (source, other) = toRight ? ("left", "right") : ("right", "left")
        let fixture = try await SyncFixture(.mirror, direction)
        try await fixture.showPreview([SyncSamples.oldFolder(on: toRight ? .right : .left)])
        let confirmation = try #require(SyncRunConfirmation(fixture.session))
        #expect(confirmation.isSourceEmpty && confirmation.items == 5)
        #expect(
            confirmation.paragraphs.first
                == "The source folder, on the \(source), is empty. Mirror will therefore delete everything on the "
                + "\(other) that isn’t skipped: 5 items.")
        #expect(confirmation.confirmTitle == "Mirror and Delete 5 Items")
    }

    @Test("The button asks before anything runs, and in the question Return and Esc cancel")
    func confirming() async throws {
        let fixture = try await SyncFixture(.mirror)
        try await fixture.showPreview([SyncSamples.oldFolder()])
        let window = fixture.panel()
        try window.elements.press(button: "Synchronise and Delete 5 Items")
        #expect(fixture.session.phase == .preview && fixture.engine.submits.isEmpty)

        var chosen: [String] = []
        let panel = NSWindow.neverShown(
            SyncRunConfirmationView(
                confirmation: try #require(SyncRunConfirmation(fixture.session)),
                review: { chosen.append("review") }, cancel: { chosen.append("cancel") },
                run: { chosen.append("run") }))
        #expect(shows("Mirror will delete 5 items on the right", in: panel))
        panel.pressReturn()
        panel.pressEscape()
        #expect(chosen == ["cancel", "cancel"])
        try panel.elements.press(button: "Review Deletions")
        try panel.elements.press(button: "Mirror and Delete 5 Items")
        #expect(chosen == ["cancel", "cancel", "review", "run"])
    }

    // MARK: - After Run

    @Test("After Run the progress shows, with the way to the Transfers panel, and the window can close")
    func running() async throws {
        let fixture = try await SyncFixture()
        try await fixture.showPreview([SyncSamples.newFile(0)])
        let panel = fixture.panel()
        fixture.session.run()
        try await wait(for: "You can close this window. The synchronisation goes on.", in: panel)
        #expect(shows("Synchronising Folders…", in: panel))
        try panel.elements.press(button: "Show in Transfers")
        try panel.elements.press(button: "Close")
        #expect(fixture.calls == [.transfers, .close])
        let states: [JobState] = [.completed, .completedWithErrors, .failed, .cancelled, .running]
        #expect(Set(states.map(SyncWindowTexts.title)).count == states.count)
    }

    @Test("A run that is refused says why and leaves the preview as it was")
    func refusedRun() async throws {
        let fixture = try await SyncFixture()
        try await fixture.showPreview([SyncSamples.newFile(0)])
        fixture.engine.submitError = .other(domain: "EngineService", code: 3, message: "")
        let panel = fixture.panel()
        fixture.session.run()
        try await wait(for: "The comparison is no longer there.", in: panel)
        #expect(panel.elements.hasButton("Synchronise 1 Item") && panel.elements.hasButton("Compare Again"))
    }

    @Test("Show in Transfers opens the panel of the main window, and not the other way round")
    func showInTransfers() throws {
        let fixture = try SyncWindowsFixture()
        for _ in 1...2 {
            let window = SyncWindow.showTransfers(in: fixture.window.model.id, of: fixture.windows)
            #expect(window === fixture.window)
            #expect(window.model.bottomPanel.tab == .transfers && window.model.bottomPanelHasFocus)
        }
    }

    // MARK: - Presets

    @Test("A name that is taken asks before the preset is replaced")
    func takenName() async throws {
        let fixture = try SyncWindowsFixture()
        _ = try await fixture.savePreset("Backup")
        let spec = SyncSetup(left: TransferSamples.location("a"), right: TransferSamples.location("b")).spec
        var closed = 0
        let panel = NSWindow.neverShown(
            SavePresetView(
                name: "backup",
                save: { (name, replacing) async throws(RemoteConnections.PresetRefusal) in
                    _ = try await fixture.remote.saveSyncPreset(spec, as: name, replacing: replacing)
                }, close: { closed += 1 }))
        panel.pressReturn()
        try await wait(for: "Replace the preset “\u{2068}backup\u{2069}”?", in: panel)
        #expect(closed == 0 && fixture.remote.syncPresets.map(\.name) == ["Backup"])
        // Return goes back.
        panel.pressReturn()
        try await wait(for: "Save as Preset", in: panel)
        panel.pressReturn()
        try await wait(for: "Replace the preset", in: panel)
        try panel.elements.press(button: "Replace")
        try await wait("The new preset") { closed == 1 && fixture.remote.syncPresets.map(\.name) == ["backup"] }
        #expect(fixture.remote.syncPresets.first.map { SyncSpec($0.spec) } == spec)
    }

    @Test("A preset that could not be stored says so, and an empty name cannot be saved")
    func notStored() async throws {
        var closed = false
        var names: [String] = []
        func panel(_ name: String) -> NSPanel {
            NSWindow.neverShown(
                SavePresetView(
                    name: name,
                    save: { (name, _) async throws(RemoteConnections.PresetRefusal) in
                        names.append(name)
                        throw .notStored
                    }, close: { closed = true }))
        }
        panel(" ").pressReturn()
        let sheet = panel("Backup")
        sheet.pressReturn()
        try await wait(for: "The file with the presets can’t be read or written.", in: sheet)
        #expect(names == ["Backup"] && !closed)
    }

    @Test("The menu has each preset under its name, which cannot reorder it")
    func menu() async throws {
        let fixture = try SyncWindowsFixture()
        _ = try await fixture.savePreset("Back\u{202E}up")
        let window = fixture.window.model
        let menu = NSHostingMenu(
            rootView: MenuItems(menu: .server, window: window, settings: window.settings) { _ in })
        menu.update()
        let presets = try #require(menu.items.first { $0.title == "Sync Presets" }?.submenu)
        #expect(presets.items.map(\.title) == [VisibleName.isolated("Back\u{202E}up")])
        #expect(presets.items.allSatisfy { !$0.title.contains("\u{202E}") })
    }

    @Test("A window that has saved a preset is one of that preset")
    func savedPreset() async throws {
        let fixture = try SyncWindowsFixture()
        let session = try #require(fixture.sessions.session(fixture.open()))
        #expect(session.presetID == nil)
        try await fixture.remote.savePreset(of: session, as: "Backup", replacing: false)
        let id = try #require(session.presetID)
        try await wait("The preset") { fixture.remote.syncPreset(id) != nil }
        let preset = try #require(fixture.remote.syncPreset(id))
        #expect(preset.name == "Backup" && SyncSpec(preset.spec) == session.setup.spec)
        await #expect(throws: RemoteConnections.PresetRefusal.nameIsTaken) {
            try await fixture.remote.savePreset(of: session, as: "backup", replacing: false)
        }
        #expect(session.presetID == id)
    }

    @Test("Only a session from a preset offers to delete it")
    func deletePreset() async throws {
        let fixture = try SyncWindowsFixture()
        let preset = try await fixture.savePreset("Backup")
        fixture.window.model.perform(.runSyncPreset(preset))
        let session = try #require(fixture.opened.last.flatMap(fixture.sessions.session))
        session.back()
        var context = SyncWindowContext()
        context.presets = fixture.remote
        let panel = NSWindow.neverShown(SyncContent(session: session, context: context).frame(width: 980, height: 700))
        #expect(panel.elements.hasButton("Delete Preset…"))
        #expect(SyncWindowTexts.deleteTitle("Backup") == "Delete the preset “\u{2068}Backup\u{2069}”?")
        try await fixture.remote.deleteSyncPreset(preset)
        try await wait("The button gone") { !panel.elements.hasButton("Delete Preset…") }
    }

    // MARK: - The window

    @Test("The scene has its identifier and a title from the String Catalog")
    func scene() {
        #expect(SyncWindow.sceneID == "sync")
        #expect(SyncWindowTexts.text("sync.title") == "Synchronise Folders")
    }

    @Test("Closing the window ends its session once, also when the view stays")
    func closing() async throws {
        let fixture = try await SyncFixture()
        let content = fixture.panel()
        for _ in 1...2 { NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: content) }
        #expect(fixture.calls == [.closed])

        let app = try SyncWindowsFixture()
        let id = try app.open()
        let session = try #require(app.sessions.session(id))
        app.engine.entries = [SyncSamples.newFile(0)]
        session.compare()
        try await wait("The comparison") { app.engine.comparisons == 1 }
        app.engine.send(
            .plan(
                SyncPlan(
                    id: SyncPlanID(), spec: session.setup.spec, createdAt: Date(timeIntervalSince1970: 0),
                    reconnectedDuringCompare: false, counts: .init(copy: 1))))
        app.engine.endComparison()
        try await wait("The preview") { session.preview?.isComplete == true }
        let panel = NSWindow.neverShown(SyncWindow(windows: app.windows, id: id))
        try await wait(for: "Synchronise 1 Item", in: panel)
        #expect(panel.elements.hasButton("Save as Preset…"))
        panel.close()
        #expect(app.sessions.session(id) == nil)
        try await wait("The plan discarded") { app.engine.discards == 1 }
    }

    @Test("A value without a session shows nothing")
    func noSession() throws {
        let fixture = try SyncWindowsFixture()
        for id in [nil, SyncSessionID()] {
            let panel = NSWindow.neverShown(SyncWindow(windows: fixture.windows, id: id).frame(width: 300, height: 200))
            #expect(panel.elements.texts.filter { !$0.isEmpty }.isEmpty)
        }
    }

    @Test("Every key that the window uses is in the String Catalog, and the other way round")
    func keys() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/AppUI").standardizedFileURL
        let catalog = try #require(
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: root.appending(path: "Resources/Localizable.xcstrings"))) as? [String: Any])
        let keys = try #require(catalog["strings"] as? [String: Any]).keys.map { String($0.prefix { $0 != " " }) }
        var used: Set<String> = []
        let folder = root.appending(path: "Sync")
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let source = try String(contentsOf: file, encoding: .utf8)
            for match in source.matches(of: /"(sync\.[A-Za-z][A-Za-z.]*)["\ ]/) { used.insert(String(match.1)) }
        }
        #expect(used == Set(keys.filter { $0.hasPrefix("sync.") }))
    }
}
