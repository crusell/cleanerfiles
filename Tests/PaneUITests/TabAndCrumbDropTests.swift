import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_TabAndCrumbDrop {
    // MARK: - Tabs

    /// A window whose first pane has a tab on /left, which is selected, and one on /right.
    private func twoTabs(
        mode: ViewMode = .list, search: [String] = [], clock: any Clock<Duration> = ContinuousClock()
    ) async throws -> FileCommandApp {
        let app = try await FileCommandApp(mode: mode, search: search, springClock: clock, isOneVolume: true)
        app.model.panes.first.addTab(TabModel(location: app.location("right")))
        app.model.panes.first.selectTab(at: 0)
        let strip = app.pane.tabStrip
        try await app.wait { !strip.isHidden && strip.tabButtons.count == 2 && strip.tabButtons[1].frame.width > 0 }
        return app
    }

    @Test("A tab dropped on the other pane moves there, outside the window into a new one, and elsewhere stays")
    func dragOfTab() async throws {
        let app = try await twoTabs()
        defer { app.close() }
        let (first, second) = (app.model.panes.first, app.model.panes.second)
        var moved: [TabModel] = []
        app.model.onTabForNewWindow = { moved.append($0) }

        func drag(to point: NSPoint) {
            let button = app.pane.tabStrip.tabButtons[0]
            let start = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            button.mouseDown(with: mouse(.leftMouseDown, at: start, in: app.window))
            button.mouseDragged(with: mouse(.leftMouseDragged, at: start, in: app.window))
            button.mouseUp(with: mouse(.leftMouseUp, at: point, in: app.window))
        }
        func middle(_ view: NSView) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        drag(to: middle(app.pane.view))
        #expect(first.tabs.count == 2 && second.tabs.count == 1 && moved.isEmpty)

        let tab = first.tabs[0]
        drag(to: middle(app.content.paneArea.panes[1].view))
        #expect(first.tabs.count == 1 && second.tabs.contains { $0 === tab } && moved.isEmpty)

        // A pane keeps its only tab.
        drag(to: NSPoint(x: -50, y: 100))
        #expect(first.tabs.count == 1 && moved.isEmpty)

        first.addTab(TabModel(location: app.location("right")))
        first.selectTab(at: 0)
        try await app.wait {
            app.pane.tabStrip.tabButtons.map { ObjectIdentifier($0.tab) } == first.tabs.map(ObjectIdentifier.init)
        }
        let other = first.tabs[0]
        drag(to: NSPoint(x: -50, y: 100))
        #expect(first.tabs.count == 1 && moved.map(ObjectIdentifier.init) == [ObjectIdentifier(other)])
    }

    private func move(_ info: FakeDraggingInfo, toTab index: Int, of strip: TabStripView) {
        let button = strip.tabButtons[index]
        info.draggingLocation = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
    }

    private func move(_ info: FakeDraggingInfo, toStripAt x: CGFloat, of strip: TabStripView) {
        info.draggingLocation = strip.convert(NSPoint(x: x, y: strip.bounds.midY), to: nil)
    }

    private func highlighted(_ strip: TabStripView) -> [Int] {
        strip.tabButtons.indices.filter { strip.tabButtons[$0].subviews.contains { $0 is DropHighlightView } }
    }

    @Test("A drop on a background tab goes into its folder and does not select it", arguments: fileViewModes + [.icons])
    func dropOnTab(_ mode: ViewMode) async throws {
        let app = try await twoTabs(mode: mode)
        defer { app.close() }
        let (strip, a) = (app.pane.tabStrip, app.location("left", "a"))
        #expect(strip.registeredDraggedTypes.contains(.cleanerLocation))
        let info = app.beganDrag([a])
        move(info, toTab: 1, of: strip)
        #expect(strip.draggingEntered(info) == .move)
        #expect(strip.performDragOperation(info))
        strip.draggingEnded(info)
        try await app.wait { !app.jobs.specs.isEmpty }
        try await app.settle()
        #expect(app.jobs.specs == [moveOf([a], to: app.location("right"))])
        #expect(app.model.panes.first.selectedTab == 0)
        #expect(highlighted(strip).isEmpty && app.pane.statusBar.drop == nil)
    }

    @Test("The folder of a tab is the one at the moment of the drop")
    func tabHasMoved() async throws {
        let app = try await twoTabs()
        defer { app.close() }
        let (strip, a) = (app.pane.tabStrip, app.location("left", "a"))
        let info = app.beganDrag([a])
        move(info, toTab: 1, of: strip)
        #expect(strip.draggingEntered(info) == .move)
        app.model.panes.first.tabs[1].navigate(to: app.location("left", "folder"))
        #expect(strip.performDragOperation(info))
        try await app.wait { !app.jobs.specs.isEmpty }
        #expect(app.jobs.specs == [moveOf([a], to: app.location("left", "folder"))])
    }

    @Test("A tab that is hovered over is selected, and stays selected after the drag", arguments: [true, false])
    func springTab(byDrop: Bool) async throws {
        let clock = ManualClock()
        let app = try await twoTabs(clock: clock)
        defer { app.close() }
        let strip = app.pane.tabStrip
        let info = app.beganDrag([app.location("left", "a")])
        move(info, toTab: 1, of: strip)
        #expect(strip.draggingEntered(info) == .move)
        await clock.waitForSleeper()
        clock.advance(by: SpringLoading.delay)
        try await app.wait { app.model.panes.first.selectedTab == 1 }
        if byDrop {
            #expect(strip.performDragOperation(info))
            strip.draggingEnded(info)
        } else {
            strip.draggingExited(info)
            app.pane.drops.sourceEnded(sequenceNumber: info.draggingSequenceNumber)
        }
        try await app.settle()
        #expect(app.model.panes.first.selectedTab == 1)
    }

    @Test("The highlight follows the drag, and the empty strip, the overflow menu and '+' take nothing")
    func highlight() async throws {
        let app = try await twoTabs()
        defer { app.close() }
        let strip = app.pane.tabStrip
        let info = app.beganDrag([app.location("left", "folder", "x")])
        move(info, toTab: 0, of: strip)
        #expect(strip.draggingEntered(info) == .move)
        #expect(highlighted(strip) == [0])
        move(info, toTab: 1, of: strip)
        #expect(strip.draggingUpdated(info) == .move)
        #expect(highlighted(strip) == [1])
        #expect(app.pane.statusBar.drop == .accepted(.move, count: 1, folder: "right"))

        // Beyond the last tab, and on "+".
        for x in [strip.tabButtons[1].frame.maxX + 20, strip.bounds.maxX - 10] {
            move(info, toStripAt: x, of: strip)
            #expect(strip.draggingUpdated(info) == [])
            #expect(highlighted(strip).isEmpty && app.pane.statusBar.drop == nil)
            #expect(!strip.performDragOperation(info))
        }

        move(info, toTab: 1, of: strip)
        #expect(strip.draggingUpdated(info) == .move)
        strip.draggingExited(info)
        #expect(highlighted(strip).isEmpty && app.pane.statusBar.drop == nil)
        #expect(app.jobs.specs.isEmpty)
    }

    @Test("A refused tab has no highlight")
    func refusedTab() async throws {
        let app = try await twoTabs()
        defer { app.close() }
        let strip = app.pane.tabStrip
        let info = app.beganDrag([app.location("left", "a")])
        move(info, toTab: 0, of: strip)
        #expect(strip.draggingEntered(info) == [])
        #expect(highlighted(strip).isEmpty)
        #expect(app.pane.statusBar.drop == .refused(.alreadyThere))
    }

    @Test("A tab that shows results takes nothing")
    func resultsTab() async throws {
        let app = try await twoTabs(search: ["left/a"])
        defer { app.close() }
        let (strip, tab) = (app.pane.tabStrip, app.model.panes.first.tabs[1])
        tab.search(for: "a")
        try await app.wait { tab.search?.showsResults == true }
        let info = app.beganDrag([app.location("left", "a")])
        move(info, toTab: 1, of: strip)
        #expect(strip.draggingEntered(info) == [])
        #expect(highlighted(strip).isEmpty && app.pane.statusBar.drop == nil)
        #expect(!strip.performDragOperation(info))
        #expect(app.jobs.specs.isEmpty)
    }

    @Test("When the hovered tab goes away, the drag is over no target")
    func tabCloses() async throws {
        let clock = ManualClock()
        let app = try await twoTabs(clock: clock)
        defer { app.close() }
        app.model.panes.first.addTab(TabModel(location: app.location("left", "folder")))
        app.model.panes.first.selectTab(at: 0)
        let strip = app.pane.tabStrip
        try await app.wait { strip.tabButtons.count == 3 }
        let info = app.beganDrag([app.location("left", "a")])
        move(info, toTab: 1, of: strip)
        #expect(strip.draggingEntered(info) == .move)
        await clock.waitForSleeper()
        app.model.closeTab(at: 1, in: .first)
        try await app.wait { strip.tabButtons.count == 2 && app.pane.statusBar.drop == nil }
        try await app.wait { clock.sleeperCount == 0 }
    }

    @Test("A strip that overflows scrolls while the drag is near an edge")
    func scrolls() async throws {
        let app = try await twoTabs()
        defer { app.close() }
        for _ in 0..<12 { app.model.panes.first.addTab(TabModel(location: app.location("right"))) }
        app.model.panes.first.selectTab(at: 0)
        let strip = app.pane.tabStrip
        try await app.wait { strip.tabButtons.count == 14 && !strip.overflowButton.isHidden }
        try await app.settle()
        let clip = try #require(strip.row.superview as? NSClipView)
        let info = app.beganDrag([app.location("left", "a")])
        func update(at x: CGFloat) {
            move(info, toStripAt: x, of: strip)
            _ = strip.draggingUpdated(info)
        }
        let start = clip.bounds.minX
        update(at: strip.overflowButton.frame.minX / 2)
        #expect(clip.bounds.minX == start)
        update(at: strip.overflowButton.frame.minX - 5)
        update(at: strip.overflowButton.frame.minX - 5)
        let right = clip.bounds.minX
        #expect(right > start)
        update(at: 5)
        #expect(clip.bounds.minX < right)
        for _ in 0..<500 { update(at: 5) }
        #expect(clip.bounds.minX == 0)
        for _ in 0..<500 { update(at: strip.overflowButton.frame.minX - 5) }
        #expect(clip.bounds.maxX == strip.row.frame.width)
    }

    // MARK: - Crumbs

    /// A window whose first pane shows /left/folder, which holds "x".
    private func crumbs(
        mode: ViewMode = .list, clock: any Clock<Duration> = ContinuousClock()
    ) async throws -> FileCommandApp {
        let app = try await FileCommandApp(mode: mode, springClock: clock, isOneVolume: true)
        try await app.files.writeFile(path("left", "folder", "x"), Data())
        app.left.navigate(to: app.location("left", "folder"))
        try await app.wait {
            app.pane.pathBar.pathControl.pathItems.count == 3 && app.left.capabilities != nil
        }
        return app
    }

    private func move(_ info: FakeDraggingInfo, toCrumb index: Int, of control: PathControl) throws {
        let cell = try #require(control.cell as? NSPathCell)
        let rect = cell.rect(of: cell.pathComponentCells[index], withFrame: control.bounds, in: control)
        info.draggingLocation = control.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    }

    private func highlight(_ control: PathControl) -> NSRect? {
        control.subviews.first { $0 is DropHighlightView }?.frame
    }

    @Test("A drop on a crumb goes into its folder", arguments: [0, 1, 2])
    func dropOnCrumb(_ index: Int) async throws {
        let app = try await crumbs()
        defer { app.close() }
        let (control, other) = (app.pane.pathBar.pathControl, app.location("right", "other"))
        #expect(control.registeredDraggedTypes.contains(.cleanerLocation))
        let info = app.beganDrag([other])
        try move(info, toCrumb: index, of: control)
        #expect(control.draggingEntered(info) == .move)
        #expect(highlight(control) != nil)
        #expect(control.prepareForDragOperation(info))
        #expect(control.performDragOperation(info))
        control.concludeDragOperation(info)
        control.draggingEnded(info)
        try await app.wait { !app.jobs.specs.isEmpty }
        let folder = [app.location(), app.location("left"), app.location("left", "folder")][index]
        #expect(app.jobs.specs == [moveOf([other], to: folder)])
        #expect(app.left.location == app.location("left", "folder"))
        #expect(highlight(control) == nil && app.pane.statusBar.drop == nil)
    }

    @Test(
        "A crumb that is hovered over opens, and the pane returns at the end of the drag",
        arguments: fileViewModes + [.icons], [true, false])
    func springCrumb(_ mode: ViewMode, byDrop: Bool) async throws {
        let clock = ManualClock()
        let app = try await crumbs(mode: mode, clock: clock)
        defer { app.close() }
        let (control, other) = (app.pane.pathBar.pathControl, app.location("right", "other"))
        let info = app.beganDrag([other])
        try move(info, toCrumb: 1, of: control)
        #expect(control.draggingEntered(info) == .move)
        await clock.waitForSleeper()
        clock.advance(by: SpringLoading.delay)
        try await app.wait { app.left.location == app.location("left") && control.pathItems.count == 2 }
        // Its items are new, and the pointer has not moved.
        #expect(control.draggingUpdated(info) == .move)
        #expect(highlight(control) != nil)
        try await app.settle()
        #expect(clock.sleeperCount == 0)
        if byDrop {
            #expect(control.performDragOperation(info))
            control.draggingEnded(info)
            try await app.wait { !app.jobs.specs.isEmpty }
            #expect(app.jobs.specs == [moveOf([other], to: app.location("left"))])
        } else {
            control.draggingExited(info)
            app.pane.drops.sourceEnded(sequenceNumber: info.draggingSequenceNumber)
            #expect(app.jobs.specs.isEmpty)
        }
        #expect(app.left.location == app.location("left", "folder"))
    }

    @Test("The last crumb refuses what is there already, and beside the crumbs is no target")
    func lastAndBeside() async throws {
        let app = try await crumbs()
        defer { app.close() }
        let control = app.pane.pathBar.pathControl
        let info = app.beganDrag([app.location("left", "folder", "x")])
        try move(info, toCrumb: 1, of: control)
        #expect(control.draggingEntered(info) == .move)
        let first = highlight(control)
        try move(info, toCrumb: 0, of: control)
        #expect(control.draggingUpdated(info) == .move)
        #expect(highlight(control) != first && highlight(control) != nil)

        try move(info, toCrumb: 2, of: control)
        #expect(control.draggingUpdated(info) == [])
        #expect(highlight(control) == nil)
        #expect(app.pane.statusBar.drop == .refused(.alreadyThere))
        #expect(!control.performDragOperation(info))

        info.draggingLocation = control.convert(
            NSPoint(x: control.bounds.maxX - 5, y: control.bounds.midY), to: nil)
        #expect(control.draggingUpdated(info) == [])
        #expect(highlight(control) == nil && app.pane.statusBar.drop == nil)

        try move(info, toCrumb: 0, of: control)
        #expect(control.draggingUpdated(info) == .move)
        control.draggingExited(info)
        #expect(highlight(control) == nil && app.pane.statusBar.drop == nil)
        #expect(app.jobs.specs.isEmpty)
    }

    @Test("While the field of Go to Folder is open no crumb takes a drop")
    func openField() async throws {
        let app = try await crumbs()
        defer { app.close() }
        let control = app.pane.pathBar.pathControl
        let info = app.beganDrag([app.location("right", "other")])
        try move(info, toCrumb: 1, of: control)
        app.pane.pathBar.beginGoToFolder()
        #expect(control.draggingEntered(info) == [])
        #expect(!control.performDragOperation(info))
        #expect(highlight(control) == nil && app.pane.statusBar.drop == nil)
        #expect(app.jobs.specs.isEmpty)
    }
}
