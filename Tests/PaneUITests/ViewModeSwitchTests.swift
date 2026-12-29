import AppCore
import AppKit
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// Each view mode has a scroll view of its own, which goes as a whole. Replacing the document view of a filled table twice
/// hung and grew to 9.4 GB in spike S14, so this runs in a process of its own with limits on its memory and time.
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ViewModeSwitch {
    @Test("With 100,000 rows each view mode is switched to and back 20 times", arguments: [ViewMode.columns])
    func switching(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await Self.switchViewMode(to: mode)
            exit(finished)
        }
    }

    @MainActor private static func switchViewMode(to mode: ViewMode) async {
        let many = (0..<100_000).map {
            Entry(name: name("file \($0)"), kind: .file, size: 1, isHidden: false, backendSpecific: [:])
        }
        let files = ListingFileSystem(InMemoryFileSystem(id: .local), batches: [many])
        // Every column has the same rows, so that each switch also fills and empties others.
        for list in 1...200 { files.release(3, ofList: list) }
        let model = WindowModel(
            first: PaneModel(tab: TabModel(location: Location(fileSystem: .local, path: path("a")))),
            second: PaneModel(tab: TabModel(location: Location(fileSystem: .local, path: .root))))
        model.layout = .single
        let folder = PaneFolder(window: model, side: .first, services: quietServices(files))
        let pane = PaneViewController(folder: folder, chrome: NoChrome())
        let window = OffscreenWindow(showing: pane, deadline: .seconds(60), memoryLimit: 1_000_000_000)
        let tab = folder.tab

        func waitForRows() async {
            while pane.fileViewController?.tab.viewMode != tab.viewMode
                || pane.fileViewController?.table.numberOfRows != many.count
            {
                try? await Task.sleep(for: .milliseconds(1))
                window.update()
            }
        }
        await waitForRows()
        tab.selection.select(name("file 99999"))
        for _ in 0..<20 {
            for next in [mode, .list] {
                model.perform(.setViewMode(next))
                await updated()
                #expect(pane.fileViewController is ColumnViewController == (next == .columns))
                await waitForRows()
                pane.fileViewController?.table.scrollRowToVisible(many.count - 1)
                window.update()
                #expect(pane.fileViewController?.table.selectedRowIndexes.count == 1)
            }
        }
        window.close()
    }
}
