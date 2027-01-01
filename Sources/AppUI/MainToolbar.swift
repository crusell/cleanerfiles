import AppCore
import SwiftUI

/// The toolbar of a main window (design-spec.md section 2.1). Its items act on the active pane.
struct MainToolbar: CustomizableToolbarContent {
    let window: WindowModel
    let search: SearchFieldModel
    let coordinator: PromptCoordinator?

    var body: some CustomizableToolbarContent {
        // In a ControlGroup they would be to the right of the title.
        ToolbarItem(id: "back", placement: .navigation) { button(.back, "chevron.left") }
        ToolbarItem(id: "forward", placement: .navigation) { button(.forward, "chevron.right") }
        ToolbarItem(id: "view") {
            Picker(selection: viewMode) {
                ForEach(
                    [(ViewMode.icons, "square.grid.2x2"), (.list, "list.bullet"), (.columns, "rectangle.split.3x1")],
                    id: \.0
                ) {
                    mode, symbol in
                    let command = Command.setViewMode(mode)
                    Label(command.title, systemImage: symbol)
                        .help(command.title)
                        .disabled(!window.state(of: command).isEnabled)
                        .tag(mode)
                }
            } label: {
                Text("toolbar.view", bundle: .module)
            }
            .pickerStyle(.segmented)
        }
        ToolbarItem(id: "newFolder") { button(.newFolder, "folder.badge.plus") }
        ToolbarItem(id: "synchronise") { button(.synchroniseFolders, "arrow.triangle.2.circlepath") }
        ToolbarItem(id: "share") { button(.share, "square.and.arrow.up") }
        ToolbarItem(id: "more") {
            Menu {
                ForEach([Command.newFile, .batchRename, .editInExternalEditor, .getInfo], id: \.self) { command in
                    button(command, nil)
                }
            } label: {
                Label {
                    Text("toolbar.more", bundle: .module)
                } icon: {
                    Image(systemName: "ellipsis")
                }
            }
        }
        ToolbarItem(id: "connect") {
            button(.connectToServer, "network", title: String(localized: "toolbar.connect", bundle: .module))
                .labelStyle(.titleAndIcon)
        }
        ToolbarItem(id: "transfers") { TransfersToolbarItem(window: window, coordinator: coordinator) }
        ToolbarItem(id: "terminal") { button(.showTerminal, "apple.terminal") }
        ToolbarItem(id: "search") { ToolbarSearchField(model: search, window: window) }
        ToolbarItem(id: "inspector") { button(.showInspector, "sidebar.trailing") }
    }

    private var viewMode: Binding<ViewMode> {
        Binding {
            window.pane(window.activePane).currentTab.shownViewMode
        } set: {
            window.perform(.setViewMode($0))
        }
    }

    /// `title` stands in for that of the command.
    private func button(_ command: Command, _ symbol: String?, title: String? = nil) -> some View {
        Button {
            window.perform(command)
        } label: {
            if let symbol { Label(title ?? command.title, systemImage: symbol) } else { Text(command.title) }
        }
        .help(command.title)
        .disabled(!window.state(of: command).isEnabled)
    }
}
