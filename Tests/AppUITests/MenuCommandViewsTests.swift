import AppKit
import EngineProtocol
import Foundation
import InMemoryFS
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The sheet of Select by Pattern…, the inspector as a region, and the apps of this Mac.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_MenuCommandViews {
    private let window: WindowModel
    private var tab: TabModel { window.panes.first.currentTab }

    init() async throws {
        let root = Location(fileSystem: .local, path: .root)
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: root)), second: PaneModel(tab: TabModel(location: root)))
        let files = InMemoryFileSystem()
        for file in ["a.jpg", "b.jpg", "c.txt"] { try await files.writeFile(VFSPath.root.appending(file), Data()) }
        tab.listing.list(.root, on: files)
        try await wait("The folder is read") { tab.listing.state == .loaded }
    }

    @Test("The sheet counts the matches as the pattern is typed, and ↩ selects them")
    func sheet() async throws {
        window.perform(.selectByPattern)
        let model = try #require(window.patternSelection)
        AccessibleElement.startAssistiveApp()
        let panel = NSWindow.neverShown(SelectByPatternSheet(model: model))
        #expect(!panel.elements.texts.contains("0 items match"))
        model.pattern = "x"
        try await wait("Nothing matches") { panel.elements.texts.contains("0 items match") }
        panel.pressReturn()
        #expect(window.patternSelection != nil)
        model.pattern = "a*"
        try await wait("One matches") { panel.elements.texts.contains("1 item matches") }
        model.pattern = "*.jpg"
        try await wait("Two match") { panel.elements.texts.contains("2 items match") }
        #expect(!panel.elements.texts.contains { $0.contains("selectByPattern.") })
        panel.pressReturn()
        #expect(window.patternSelection == nil)
        #expect(Set(tab.selection.names.map(\.display)) == ["a.jpg", "b.jpg"])
    }

    @Test("Esc closes the sheet and leaves the selection")
    func escape() throws {
        window.perform(.selectByPattern)
        let model = try #require(window.patternSelection)
        model.pattern = "*.jpg"
        NSWindow.neverShown(SelectByPatternSheet(model: model)).pressEscape()
        #expect(window.patternSelection == nil && tab.selection.names.isEmpty)
    }

    @Test("The inspector takes the keyboard as a region, and says when it is gone")
    func inspectorFocus() async throws {
        window.inspectorVisible = true
        let panel = NSWindow.neverShown(
            Text(verbatim: "x").frame(width: 200, height: 200).modifier(InspectorFocus(window: window)))
        panel.layoutIfNeeded()
        let before = panel.firstResponder
        window.inspectorHasFocus = true
        try await wait("The inspector has the keyboard") { panel.firstResponder !== before }
        #expect(window.inspectorHasFocus)
        panel.makeFirstResponder(nil)
        try await wait("The window knows") { !window.inspectorHasFocus }
    }

    @Test(
        "The reasons have texts",
        arguments: [CommandState.DisabledReason.onlyOnMac, .onlyTab, .onePaneShows, .noAddress])
    func reasons(_ reason: CommandState.DisabledReason) {
        #expect(!reason.text.isEmpty && !reason.text.contains("."))
    }

    @Test("An app is named as in the Finder and the default one is first")
    func workspace() throws {
        let app = Application(at: URL(filePath: "/System/Applications/TextEdit.app"))
        #expect(app.name == "TextEdit")
        let name = FileName(raw: Data("c.txt".utf8))
        let apps = Applications.workspace().applications(for: [
            try #require(tab.listing.entries.first { $0.name == name })
        ])
        #expect(apps.first?.url == NSWorkspace.shared.urlForApplication(toOpen: .plainText))
        #expect(Set(apps.map(\.url)).count == apps.count && apps.allSatisfy { !$0.name.hasSuffix(".app") })
    }
}
