import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

private let british = Locale(identifier: "en_GB")

private func path(_ components: String...) -> VFSPath {
    try! VFSPath(components: components.map(name))
}

@MainActor
private func tab(_ components: String...) -> TabModel {
    TabModel(location: Location(fileSystem: .local, path: try! VFSPath(components: components.map(name))))
}

@MainActor
private func windowModel(_ first: TabModel) -> WindowModel {
    WindowModel(first: PaneModel(tab: first), second: PaneModel(tab: tab("other")))
}

/// Time for the updates that a change of a model has started, which are queued before this task.
@MainActor
private func updated() async {
    await Task {}.value
}

/// A view across the top of an off-screen window.
@MainActor
private func host(_ view: NSView, width: CGFloat = 700) -> OffscreenWindow {
    let controller = NSViewController()
    controller.view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
    controller.view.addSubview(view)
    NSLayoutConstraint.activate([
        view.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
        view.topAnchor.constraint(equalTo: controller.view.topAnchor),
    ])
    return OffscreenWindow(showing: controller, size: NSSize(width: width, height: 100))
}

@MainActor
func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow, clicks: Int = 1) -> NSEvent {
    NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
}

/// A middle click, which `NSEvent.mouseEvent` cannot make.
private func middleClick(_ type: CGEventType) -> NSEvent {
    let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center)!
    return NSEvent(cgEvent: event)!
}

/// Sends the control's action. `performClick` would start AppKit's pulling of events, and the next event stops the run
/// loop of the test runner: the process then ends with exit code 0 and cut-off output.
@MainActor
private func press(_ button: NSButton) {
    button.sendAction(button.action, to: button.target)
}

/// Answers Go to Folder when the test says so.
@MainActor
private final class Resolver {
    private let asked = Recorder<String>()
    private var answered = 0
    private var waiting: CheckedContinuation<VFSPath, any Error>?

    var texts: [String] { asked.values }

    func resolve(_ text: String) async throws -> VFSPath {
        asked.append(text)
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }

    /// Returns once there is a text without an answer, at once when there is one already.
    func waitUntilAsked() async throws {
        if waiting == nil {
            try await waitUntil { [asked, answered] in asked.values.count > answered }
        }
    }

    func answer(_ result: Result<VFSPath, any Error>) async throws {
        try await waitUntilAsked()
        try #require(waiting).resume(with: result)
        waiting = nil
        answered += 1
    }
}

/// The path bar of the first pane, which is at /a/b, in an off-screen window.
@MainActor
private final class Bar {
    let tab: TabModel
    let model: WindowModel
    let resolver = Resolver()
    let controller: PathBarViewController
    let window: OffscreenWindow
    private(set) var ended = 0
    private(set) var beeps = 0

    init() {
        tab = PaneUITests.tab("a", "b")
        model = windowModel(tab)
        let resolver = resolver
        controller = PathBarViewController(window: model, side: .first) { try await resolver.resolve($0) }
        window = OffscreenWindow(showing: controller, size: NSSize(width: 700, height: 30))
        controller.onEndEditing = { [unowned self] in ended += 1 }
        controller.beep = { [unowned self] in beeps += 1 }
    }

    var crumbs: [String] { controller.pathControl.pathItems.map(\.title) }
    var isEditing: Bool { !controller.field.isHidden }

    /// Sends what the field editor sends for a key.
    func key(_ selector: Selector) throws {
        let editor = try #require(controller.field.currentEditor() as? NSTextView)
        editor.doCommand(by: selector)
    }

    func type(_ text: String) throws {
        try #require(controller.field.currentEditor()).string = text
    }

    func pressReturn() throws {
        try key(#selector(NSResponder.insertNewline))
    }

    func pressEscape() throws {
        try key(#selector(NSResponder.cancelOperation))
    }

    /// Sends a click to the path control, as the window would. Only in an exit test, as for table rows.
    func click(atX x: CGFloat) {
        let control = controller.pathControl
        window.update()
        let point = control.convert(NSPoint(x: x, y: control.bounds.midY), to: nil)
        let down = mouse(.leftMouseDown, at: point, in: window)
        let up = mouse(.leftMouseUp, at: point, in: window)
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
            MainActor.assumeIsolated {
                // Ends a tracking loop that never sees its mouse up.
                let empty = NSViewController()
                empty.view = NSView()
                let watched = OffscreenWindow(showing: empty, deadline: .seconds(30))
                defer { watched.close() }
                NSApplication.shared.postEvent(up, atStart: false)
                control.mouseDown(with: down)
            }
        }
        while CFRunLoopRunInMode(.defaultMode, 0.05, false) == .stopped {}
    }

    func click(crumb index: Int) throws {
        let control = controller.pathControl
        window.update()
        let cell = try #require(control.cell as? NSPathCell)
        let rect = cell.rect(of: cell.pathComponentCells[index], withFrame: control.bounds, in: control)
        click(atX: rect.midX)
    }
}

/// Not 0, which a stopped run loop gives, nor the watchdog's 3.
private let finished: Int32 = 42

@MainActor
private func clickingCrumbs() async -> Never {
    let bar = Bar()
    bar.model.activePane = .second
    do {
        // Beside the crumbs, which end long before the right edge.
        bar.click(atX: bar.controller.pathControl.bounds.maxX - 5)
        #expect(bar.model.activePane == .first)
        #expect(bar.tab.location.path == path("a", "b"))

        // The current folder does not navigate.
        bar.model.activePane = .second
        try bar.click(crumb: 2)
        #expect(bar.model.activePane == .first)
        #expect(bar.tab.history.back.isEmpty)

        bar.model.activePane = .second
        try bar.click(crumb: 1)
        #expect(bar.model.activePane == .first)
        #expect(bar.tab.location.path == path("a"))
        await updated()
        #expect(bar.crumbs == ["/", "a"])

        try bar.click(crumb: 0)
        #expect(bar.tab.location.path == .root)
        #expect(bar.tab.history.back.count == 2)
    } catch {
        Issue.record(error)
    }
    bar.window.close()
    exit(finished)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PaneChrome {
    // MARK: Tab strip

    @Test("The tab strip is hidden with one tab unless Show Tab Bar is on")
    func tabStripHidden() async {
        let model = windowModel(tab("a"))
        let strip = TabStripView(window: model, side: .first)
        let window = host(strip)
        defer { window.close() }
        #expect(strip.isHidden)

        model.showsTabBar = true
        await updated()
        #expect(!strip.isHidden)
        #expect(strip.tabButtons.map(\.title) == ["a"])
        model.showsTabBar = false
        await updated()
        #expect(strip.isHidden)

        model.pane(.first).addTab(tab("b"))
        await updated()
        #expect(!strip.isHidden)
        model.showsTabBar = true
        await updated()
        #expect(!strip.isHidden)
        model.showsTabBar = false
        model.closeTab(at: 1, in: .first)
        await updated()
        #expect(strip.isHidden)
    }

    @Test("A tab is selected by its action and closed by its close button or a middle click")
    func selectingAndClosing() async {
        let model = windowModel(tab("a"))
        let pane = model.pane(.first)
        pane.addTab(tab("b"))
        pane.addTab(tab())
        let strip = TabStripView(window: model, side: .first)
        let window = host(strip)
        defer { window.close() }
        #expect(strip.tabButtons.map(\.title) == ["a", "b", "/"])
        #expect(strip.tabButtons.map(\.isCurrent) == [false, false, true])

        model.activePane = .second
        press(strip.tabButtons[0])
        #expect(pane.selectedTab == 0)
        #expect(model.activePane == .first)
        await updated()
        #expect(strip.tabButtons.map(\.isCurrent) == [true, false, false])

        model.activePane = .second
        press(strip.tabButtons[1].closeButton)
        #expect(model.activePane == .first)
        await updated()
        #expect(strip.tabButtons.map(\.title) == ["a", "/"])

        model.activePane = .second
        strip.tabButtons[1].otherMouseUp(with: middleClick(.otherMouseUp))
        #expect(model.activePane == .first)
        await updated()
        #expect(pane.tabs.count == 1)
        #expect(strip.tabButtons.map(\.title) == ["a"])
    }

    @Test("+ and a double click on empty space open a tab in this pane; a single click only makes it active")
    func adding() async {
        let model = windowModel(tab("a"))
        model.showsTabBar = true
        let strip = TabStripView(window: model, side: .first)
        let window = host(strip)
        defer { window.close() }

        model.activePane = .second
        press(strip.newTabButton)
        #expect(model.activePane == .first)
        #expect(model.pane(.first).tabs.count == 2)
        #expect(model.pane(.second).tabs.count == 1)

        model.activePane = .second
        strip.row.mouseDown(with: mouse(.leftMouseDown, at: NSPoint(x: 600, y: 90), in: window))
        #expect(model.activePane == .first)
        #expect(model.pane(.first).tabs.count == 2)

        model.activePane = .second
        strip.row.mouseDown(with: mouse(.leftMouseDown, at: NSPoint(x: 600, y: 90), in: window, clicks: 2))
        #expect(model.pane(.first).tabs.count == 3)
        #expect(model.activePane == .first)
        #expect(model.pane(.first).currentTab.location.path == path("a"))
        await updated()
        #expect(strip.tabButtons.count == 3)
    }

    @Test("Dragging a tab inside the strip reorders, and the same tab stays selected")
    func reordering() async {
        let model = windowModel(tab("a"))
        let pane = model.pane(.first)
        pane.addTab(tab("b"))
        pane.addTab(tab("c"))
        let strip = TabStripView(window: model, side: .first)
        let window = host(strip)
        defer { window.close() }
        window.update()
        let button = strip.tabButtons[0]

        func drag(to index: Int) {
            let point = strip.row.convert(NSPoint(x: strip.tabButtons[index].frame.midX, y: 10), to: nil)
            button.mouseDragged(with: mouse(.leftMouseDragged, at: point, in: window))
        }
        drag(to: 2)
        await updated()
        #expect(strip.tabButtons.map(\.title) == ["b", "c", "a"])
        #expect(strip.tabButtons[2] === button)
        #expect(pane.selectedTab == 1)
        drag(to: 0)
        await updated()
        #expect(strip.tabButtons.map(\.title) == ["a", "b", "c"])
    }

    @Test("Closing the only tab asks the window and keeps the tab")
    func closingTheOnlyTab() {
        let model = windowModel(tab("a"))
        model.showsTabBar = true
        var requests = 0
        model.onCloseRequest = { requests += 1 }
        let strip = TabStripView(window: model, side: .first)
        let window = host(strip)
        defer { window.close() }

        press(strip.tabButtons[0].closeButton)
        #expect(requests == 1)
        #expect(model.pane(.first).tabs.count == 1)
    }

    @Test("Tabs share the width, from 90 to 200 pt, and then scroll behind an overflow menu")
    func tabWidths() async {
        let model = windowModel(tab("a"))
        let pane = model.pane(.first)
        pane.addTab(tab("b"))
        let strip = TabStripView(window: model, side: .first)
        let window = host(strip)
        defer { window.close() }
        window.update()
        #expect(strip.frame.height == 28)
        #expect(strip.tabButtons.map(\.frame.width) == [200, 200])
        #expect(strip.overflowButton.isHidden)

        for index in 0..<10 {
            pane.addTab(tab("t\(index)"))
        }
        await updated()
        window.update()
        #expect(strip.tabButtons.allSatisfy { $0.frame.width == 90 })
        #expect(!strip.overflowButton.isHidden)
        // The selected tab is scrolled into view.
        #expect(strip.row.visibleRect.contains(strip.tabButtons[11].frame))

        model.activePane = .second
        // The first item is the face of the button.
        strip.overflowButton.menu?.performActionForItem(at: 1)
        #expect(pane.selectedTab == 0)
        #expect(model.activePane == .first)
        await updated()
        #expect(strip.row.visibleRect.contains(strip.tabButtons[0].frame))
    }

    @Test("The strip is a tab group of radio buttons with their positions")
    func tabAccessibility() {
        let model = windowModel(tab("a"))
        model.pane(.first).addTab(tab("b"))
        let strip = TabStripView(window: model, side: .first)
        #expect(strip.accessibilityRole() == .tabGroup)
        #expect(strip.accessibilityIdentifier() == "pane.tabs")
        #expect(strip.accessibilityLabel() != nil)
        #expect(strip.tabButtons.map { $0.accessibilityRole() } == [.radioButton, .radioButton])
        #expect(strip.tabButtons.map { $0.accessibilityValue() as? Int } == [0, 1])
        #expect(strip.tabButtons[1].accessibilityLabel()?.contains("2") == true)
        #expect(strip.tabButtons[1].accessibilityLabel()?.hasPrefix("b") == true)
        #expect(strip.tabButtons[1].accessibilityPerformPress())
    }

    // MARK: Path bar

    @Test("The path bar shows one crumb per path component, after the root")
    func crumbs() async {
        let bar = Bar()
        defer { bar.window.close() }
        #expect(bar.crumbs == ["/", "a", "b"])
        #expect(bar.window.contentView?.frame.height == 30)

        bar.controller.rootName = "Macintosh HD"
        #expect(bar.crumbs == ["Macintosh HD", "a", "b"])

        bar.tab.navigate(to: Location(fileSystem: .local, path: path("c")))
        await updated()
        #expect(bar.crumbs == ["Macintosh HD", "c"])

        bar.model.pane(.first).addTab(tab("d", "e"))
        await updated()
        #expect(bar.crumbs == ["Macintosh HD", "d", "e"])
    }

    @Test("A crumb navigates to its folder; every click in the bar makes the pane active")
    func crumbClicks() async {
        await #expect(processExitsWith: .exitCode(finished)) {
            await clickingCrumbs()
        }
    }

    @Test("The current crumb is semibold in the active pane and secondary in the other")
    func crumbWeight() async throws {
        let bar = Bar()
        defer { bar.window.close() }

        func current() throws -> (weight: NSFontTraitMask, colour: NSColor) {
            let title = try #require(bar.controller.pathControl.pathItems.last?.attributedTitle)
            let font = try #require(title.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
            let colour = try #require(title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            return (NSFontManager.shared.traits(of: font).intersection(.boldFontMask), colour)
        }
        #expect(try current() == (.boldFontMask, .labelColor))
        bar.model.activePane = .second
        await updated()
        #expect(try current() == ([], .secondaryLabelColor))
        bar.model.activePane = .first
        await updated()
        #expect(try current() == (.boldFontMask, .labelColor))
    }

    @Test("With Increase Contrast the active pane has an accent rule")
    func accentRule() {
        let bar = Bar()
        defer { bar.window.close() }
        bar.controller.increasesContrast = { true }
        #expect(bar.controller.showsActiveRule)
        bar.model.activePane = .second
        #expect(!bar.controller.showsActiveRule)
        bar.model.activePane = .first
        bar.controller.increasesContrast = { false }
        #expect(!bar.controller.showsActiveRule)
    }

    // MARK: Go to Folder

    @Test("Go to Folder replaces the breadcrumb with the selected path, in the active pane")
    func goToFolderOpens() throws {
        let bar = Bar()
        defer { bar.window.close() }
        bar.model.activePane = .second
        #expect(!bar.isEditing)
        bar.controller.beginGoToFolder()
        #expect(bar.model.activePane == .first)
        #expect(bar.isEditing)
        #expect(bar.controller.pathControl.isHidden)
        #expect(bar.controller.field.stringValue == "/a/b")
        let editor = try #require(bar.controller.field.currentEditor())
        #expect(bar.window.firstResponder === editor)
        #expect(editor.selectedRange == NSRange(location: 0, length: 4))
    }

    @Test("Return navigates once resolve has answered; a second Return does nothing")
    func goToFolderReturn() async throws {
        let bar = Bar()
        defer { bar.window.close() }
        bar.controller.beginGoToFolder()
        try bar.type("../c")
        try bar.pressReturn()
        let resolving = try #require(bar.controller.resolving)
        #expect(bar.isEditing)
        try bar.pressReturn()
        try await bar.resolver.answer(.success(path("a", "c")))
        await resolving.value
        #expect(bar.resolver.texts == ["../c"])
        #expect(bar.tab.location.path == path("a", "c"))
        #expect(!bar.isEditing)
        #expect(!bar.controller.pathControl.isHidden)
        #expect(bar.ended == 1)
    }

    @Test("Return with the text unchanged only closes the field")
    func goToFolderUnchanged() throws {
        let bar = Bar()
        defer { bar.window.close() }
        bar.controller.beginGoToFolder()
        try bar.pressReturn()
        #expect(bar.controller.resolving == nil)
        #expect(bar.resolver.texts.isEmpty)
        #expect(bar.tab.history.back.isEmpty)
        #expect(!bar.isEditing)
        #expect(bar.ended == 1)
    }

    @Test("An error of resolve beeps and leaves the text in the field")
    func goToFolderError() async throws {
        let bar = Bar()
        defer { bar.window.close() }
        bar.controller.beginGoToFolder()
        try bar.type("/nowhere")
        try bar.pressReturn()
        let resolving = try #require(bar.controller.resolving)
        try await bar.resolver.answer(.failure(VFSError.notFound(path("nowhere"))))
        await resolving.value
        #expect(bar.beeps == 1)
        #expect(bar.isEditing)
        #expect(bar.controller.field.stringValue == "/nowhere")
        #expect(bar.tab.history.back.isEmpty)
        #expect(bar.ended == 0)

        // And Return asks again.
        try bar.pressReturn()
        let again = try #require(bar.controller.resolving)
        try await bar.resolver.answer(.success(path("nowhere")))
        await again.value
        #expect(bar.tab.location.path == path("nowhere"))
    }

    @Test("Esc cancels, also a running resolve, and its result is dropped")
    func goToFolderEscape() async throws {
        let bar = Bar()
        defer { bar.window.close() }
        bar.controller.beginGoToFolder()
        try bar.type("/c")
        try bar.pressReturn()
        let resolving = try #require(bar.controller.resolving)
        try bar.pressEscape()
        #expect(!bar.isEditing)
        #expect(bar.ended == 1)
        #expect(resolving.isCancelled)
        try await bar.resolver.answer(.success(path("c")))
        await resolving.value
        #expect(bar.tab.location.path == path("a", "b"))
        #expect(bar.tab.history.back.isEmpty)
        #expect(bar.ended == 1)
        #expect(bar.beeps == 0)
    }

    /// Changes of the models that are not from the field.
    enum Change: CaseIterable {
        case tab, navigation, sameFolder
    }

    @Test(
        "A tab change or a navigation from elsewhere closes the field, and a result that comes later is dropped",
        arguments: Change.allCases, [false, true])
    func goToFolderChange(_ change: Change, answersAtOnce: Bool) async throws {
        let bar = Bar()
        defer { bar.window.close() }
        bar.controller.beginGoToFolder()
        try bar.type("/c")
        try bar.pressReturn()
        let resolving = try #require(bar.controller.resolving)
        // The resolver may already hold the answer back; the answer then comes before the bar has seen the change.
        try await bar.resolver.waitUntilAsked()
        let pane = bar.model.pane(.first)
        switch change {
        case .tab: pane.addTab(PaneUITests.tab("d"))
        case .navigation: bar.tab.navigate(to: Location(fileSystem: .local, path: path("d")))
        case .sameFolder: bar.tab.navigate(to: bar.tab.location)
        }
        let location = pane.currentTab.location
        if !answersAtOnce {
            await updated()
            #expect(!bar.isEditing)
        }
        try await bar.resolver.answer(.success(path("c")))
        await resolving.value
        await updated()
        #expect(!bar.isEditing)
        #expect(pane.currentTab.location == location)
        #expect(bar.tab.location.path != path("c"))
        #expect(bar.ended == 0)
        #expect(bar.beeps == 0)
    }

    // MARK: Status bar

    private func text(_ summary: PaneSummary) -> String {
        statusText(summary, locale: british)
    }

    @Test("The status bar shows \"Loading… N items so far\" while a folder is being read")
    func loadingMore() {
        let status = StatusBarView(locale: british)
        let window = host(status)
        defer { window.close() }
        window.update()
        #expect(status.frame.height == 22)
        #expect(status.label.stringValue == "Loading…")
        #expect(!status.spinner.isHidden)

        status.summary = PaneSummary(state: .loadingMore(count: 1_240))
        #expect(status.label.stringValue == "Loading… 1,240 items so far")
        #expect(!status.spinner.isHidden)
        status.summary = PaneSummary(state: .loadingMore(count: 1))
        #expect(status.label.stringValue == "Loading… 1 item so far")
        status.summary = PaneSummary(state: .refreshing)
        #expect(status.label.stringValue == "Updating…")
        #expect(!status.spinner.isHidden)
        status.summary = PaneSummary(state: .content, itemCount: 2)
        #expect(status.label.stringValue == "2 items")
        #expect(status.spinner.isHidden)
        #expect(status.label.accessibilityIdentifier() == "pane.status")
        #expect(status.label.accessibilityLabel() != nil)
    }

    @Test("Items, selection, size and free space")
    func counts() {
        #expect(text(PaneSummary(state: .content, itemCount: 0)) == "0 items")
        #expect(text(PaneSummary(state: .content, itemCount: 1)) == "1 item")
        #expect(text(PaneSummary(state: .content, itemCount: 2)) == "2 items")
        #expect(text(PaneSummary(state: .content, itemCount: 12_345)) == "12,345 items")
        #expect(
            text(PaneSummary(state: .content, itemCount: 1_500, selectedCount: 1_200))
                == "1,500 items, 1,200 selected")
        let size = Int64(3_200_000).formatted(ByteCountFormatStyle(style: .file, locale: british))
        #expect(
            text(PaneSummary(state: .content, itemCount: 5, selectedCount: 2, selectedSize: 3_200_000))
                == "5 items, 2 selected (\(size))")
        #expect(
            text(PaneSummary(state: .content, itemCount: 2, freeSpace: 412_600_000_000))
                == "2 items · 412.6 GB available")
        #expect(
            text(
                PaneSummary(
                    state: .content, itemCount: 1, selectedCount: 1, selectedSize: 3_200_000,
                    freeSpace: 412_600_000_000)) == "1 item, 1 selected (\(size)) · 412.6 GB available")
        #expect(
            text(PaneSummary(state: .emptyFolder, freeSpace: 412_600_000_000)) == "0 items · 412.6 GB available")
        #expect(text(PaneSummary(state: .noResults, freeSpace: 1)) == "0 results")
        #expect(text(PaneSummary(state: .accessNeeded)) == "Access not granted")
    }

    @Test("A note says what is gone and where the pane is now")
    func notes() {
        let folder = PaneSummary(state: .content, itemCount: 2, note: .folderGone(name: "Old"))
        #expect(text(folder) == "“Old” is gone, showing the nearest folder that still exists · 2 items")
        let volume = PaneSummary(
            state: .emptyFolder, freeSpace: 412_600_000_000, note: .volumeGone(name: "Backup"))
        #expect(
            text(volume)
                == "The volume “Backup” is gone, showing your home folder · 0 items · 412.6 GB available")
        #expect(text(PaneSummary(state: .loading, note: .folderGone(name: "Old"))) == "Loading…")
    }

    @Test("Every state has its own text")
    func states() {
        let states: [(PaneState, String)] = [
            (.notConnected, "Not connected"), (.connecting, "Connecting"), (.loading, "Loading…"),
            (.loadingMore(count: 2), "Loading… 2 items so far"), (.content, "0 items"), (.refreshing, "Updating…"),
            (.emptyFolder, "0 items"), (.noResults, "0 results"), (.accessNeeded, "Access not granted"),
            (.error(.timedOut), "Timed out"), (.reconnecting(attempt: 2), "Reconnecting"),
            (.reconnecting(attempt: nil), "Reconnecting"),
            (.waitingForService, "Waiting for the background service"), (.offline, "Offline"),
            (.disconnected, "Disconnected"),
        ]
        for (state, expected) in states {
            #expect(text(PaneSummary(state: state)) == expected)
        }
    }

    @Test("Every error has a phrase of its own that names no server text")
    func errors() {
        let secret = "secret server text"
        let place = path("secretfolder")
        let errors: [VFSError] = [
            .notFound(place), .alreadyExists(place), .permissionDenied(place), .notADirectory(place),
            .isADirectory(place), .directoryNotEmpty(place), .insufficientSpace, .quotaExceeded,
            .nameInvalid(secret), .readOnly, .unsupported(operation: secret), .authenticationFailed(reason: secret),
            .hostKeyRejected, .certificateRejected(reason: secret), .connectionLost, .timedOut, .serverBusy,
            .hostNotFound(secret), .connectionRefused, .cancelled, .protocolViolation(detail: secret),
            .other(domain: "POSIX", code: 16, message: secret),
        ]
        let texts = errors.map { text(PaneSummary(state: .error($0))) }
        #expect(Set(texts).count == errors.count)
        for phrase in texts {
            #expect(!phrase.isEmpty && !phrase.contains("pane.") && !phrase.contains("secret"), "\(phrase)")
        }
        #expect(texts[2] == "Permission denied")
        #expect(texts.last == "Unexpected error (POSIX 16)")
        #expect(
            text(PaneSummary(state: .error(.other(domain: "HTTP", code: 1_234, message: secret))))
                == "Unexpected error (HTTP 1234)")
    }
}
