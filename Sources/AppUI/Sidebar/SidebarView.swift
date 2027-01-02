import AppCore
import AppKit
import SwiftUI
import VFS

/// The sidebar of a main window (design-spec.md section 2.2, ui.md section 5).
struct SidebarView: View {
    let window: MainWindow

    /// Follows the active pane, except while the user moves it with the arrow keys.
    @State private var selection: SidebarItem.ID?
    @State private var collapsed: Set<SidebarSection.Kind> = []
    @State private var drops = SidebarDrops()
    @FocusState private var hasFocus: Bool

    private var sidebar: SidebarModel { window.sidebar }
    private var model: WindowModel { window.model }
    private var location: Location { model.pane(model.activePane).currentTab.location }
    private var shownItem: SidebarItem.ID? {
        Self.highlighted(in: sidebar, showing: model.pane(model.activePane).currentTab)
    }

    var body: some View {
        List(selection: $selection) {
            ForEach(sidebar.sections, id: \.kind) { section in
                Section(isExpanded: isExpanded(section.kind)) {
                    if section.kind == .favourites {
                        ForEach(section.items) { item in row(item) }
                            .onMove { move(section.items, $0, $1) }
                            // A folder from elsewhere, which is put last.
                            .dropDestination(for: URL.self) { urls, _ in drops.add(urls, to: sidebar) }
                    } else {
                        ForEach(section.items) { item in row(item) }
                    }
                } header: {
                    Text(section.kind.title)
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu { addButton }
        .focused($hasFocus)
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard let selection, isVisible(selection) else { return .ignored }
            open(selection, Self.target(press.modifiers.contains(.command), press.modifiers.contains(.option)))
            return .handled
        }
        .onChange(of: shownItem, initial: true) { selection = $1 }
        .onChange(of: model.sidebarHasFocus) { hasFocus = $1 }
        .onChange(of: hasFocus) {
            model.sidebarHasFocus = $1
            // The arrow keys do not start from an empty selection.
            if !$1 { selection = shownItem } else if !isVisible(selection) { selection = visibleItems.first?.id }
        }
    }

    /// The row of the tag while its items show, else that of the folder. A search by name is still in its folder.
    static func highlighted(in sidebar: SidebarModel, showing tab: TabModel) -> SidebarItem.ID? {
        if case .tag(let tag) = tab.search?.subject { return sidebar.item(taggedWith: tag) }
        return sidebar.item(at: tab.location)
    }

    /// The rows that the arrow keys reach.
    static func reachable(_ sections: [SidebarSection], collapsed: Set<SidebarSection.Kind>) -> [SidebarItem] {
        sections.filter { !collapsed.contains($0.kind) }.flatMap(\.items)
    }

    private var visibleItems: [SidebarItem] { Self.reachable(sidebar.sections, collapsed: collapsed) }

    private func isVisible(_ id: SidebarItem.ID?) -> Bool { visibleItems.contains { $0.id == id } }

    // MARK: - Rows

    @ViewBuilder private func row(_ item: SidebarItem) -> some View {
        switch item.id {
        case .favourite(let id):
            HStack {
                link(item, symbol: "folder")
                    .opacity(item.isMissing ? 0.5 : 1)
                if item.isMissing {
                    Text("sidebar.notFound", bundle: .module).font(.caption).foregroundStyle(.secondary)
                    Button {
                        remove(id)
                    } label: {
                        Label {
                            Text("sidebar.remove", bundle: .module)
                        } icon: {
                            Image(systemName: "minus.circle")
                        }
                        .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help(Text("sidebar.remove", bundle: .module))
                }
            }
            .background { if drops.target == item.id { dropHighlight } }
            .dropDestination(for: URL.self) { _, session in
                drops.perform(session: session.id, on: item, mask: session.fileOperations, in: window)
            }
            .dropConfiguration { session in
                let operation = drops.update(
                    session: session.id, over: item, mask: session.fileOperations, in: window)
                return DropConfiguration(operation: operation?.dropOperation ?? .forbidden)
            }
            .onDropSessionUpdated { session in
                switch session.phase {
                case .entering, .active:
                    _ = drops.update(session: session.id, over: item, mask: session.fileOperations, in: window)
                case .exiting: drops.leave(item.id, in: window)
                case .ended: drops.ended(in: window)
                default: break
                }
            }
            .contextMenu {
                moveButton(id, by: -1, Text("sidebar.moveUp", bundle: .module))
                moveButton(id, by: 1, Text("sidebar.moveDown", bundle: .module))
                Divider()
                Button {
                    remove(id)
                } label: {
                    Text("sidebar.remove", bundle: .module)
                }
                addButton
            }
        case .volume(let path):
            link(item, symbol: path == .root ? "internaldrive" : "externaldrive")
                .contextMenu {
                    if item.canEject {
                        Button {
                            window.eject.eject(path, name: item.name, from: model.id)
                        } label: {
                            Text("sidebar.eject", bundle: .module)
                        }
                    }
                    addButton
                }
        case .tag(let index):
            link(item) {
                Image(systemName: "circle.fill").foregroundStyle(Self.tagColor(index))
            }
        case .server(let id):
            serverRow(item, id)
        }
    }

    private func serverRow(_ item: SidebarItem, _ id: ConnectionID) -> some View {
        let status = ServerStatusMark.Status(window.remote?.state(of: id))
        return HStack {
            // A name can come from an imported file.
            link(item, title: VisibleName.isolated(item.name)) { Image(systemName: "server.rack") }
                .accessibilityValue(status.text)
            ServerStatusMark(status: status)
        }
        .contextMenu {
            if let remote = window.remote {
                if remote.isOpen(id) {
                    Button {
                        remote.disconnect(id, from: model.id)
                    } label: {
                        Text("sidebar.disconnect", bundle: .module)
                    }
                } else {
                    Button {
                        remote.reconnect(id, in: model.id)
                    } label: {
                        Text("sidebar.connect", bundle: .module)
                    }
                }
            }
            addButton
        }
    }

    private func link(_ item: SidebarItem, symbol: String) -> some View {
        link(item) { Image(systemName: symbol) }
    }

    private func link(_ item: SidebarItem, title: String? = nil, @ViewBuilder icon: () -> some View) -> some View {
        Label {
            Text(title ?? item.name)
        } icon: {
            icon()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // Beside the list, which still has to select and drag the row.
        .simultaneousGesture(
            TapGesture().onEnded {
                let modifiers = NSEvent.modifierFlags
                open(item.id, Self.target(modifiers.contains(.command), modifiers.contains(.option)))
            }
        )
        .accessibilityAddTraits(.isButton)
    }

    /// As the rows of a file view (design-spec.md section 8.3).
    private var dropHighlight: some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(Color.accentColor.opacity(0.14))
            .strokeBorder(Color.accentColor, lineWidth: 2)
    }

    private static func tagColor(_ index: Int) -> Color {
        let colors = NSWorkspace.shared.fileLabelColors.dropFirst()
        return colors.dropFirst(index).first.map(Color.init(nsColor:)) ?? .secondary
    }

    // MARK: - Actions

    static func target(_ command: Bool, _ option: Bool) -> MainWindow.Target {
        command ? .newTab : option ? .otherPane : .activePane
    }

    @discardableResult
    func open(_ item: SidebarItem.ID, _ target: MainWindow.Target) -> Task<Void, Never> {
        Task { await window.open(item, in: target) }
    }

    private func remove(_ id: UUID) {
        Task { await sidebar.removeFavourite(id) }
    }

    private func move(_ items: [SidebarItem], _ source: IndexSet, _ destination: Int) {
        guard let position = source.first, case .favourite(let id) = items[position].id else { return }
        // The list counts the row itself, which the model does not.
        Task { await sidebar.moveFavourite(id, to: destination > position ? destination - 1 : destination) }
    }

    /// The way to reorder without a drag.
    private func moveButton(_ id: UUID, by step: Int, _ title: Text) -> some View {
        let favourites = sidebar.sections.first { $0.kind == .favourites }?.items ?? []
        let target = favourites.firstIndex { $0.id == .favourite(id) }.map { $0 + step }
        return Button {
            if let target { Task { await sidebar.moveFavourite(id, to: target) } }
        } label: {
            title
        }
        .disabled(target.map { !favourites.indices.contains($0) } ?? true)
    }

    private var addButton: some View {
        Button {
            Task { await sidebar.addFavourite(location) }
        } label: {
            Text("sidebar.addFolder \(window.folder(model.activePane).title)", bundle: .module)
        }
        .disabled(!sidebar.canAddFavourite(location))
    }

    private func isExpanded(_ kind: SidebarSection.Kind) -> Binding<Bool> {
        Binding {
            !collapsed.contains(kind)
        } set: { isExpanded in
            if isExpanded { collapsed.remove(kind) } else { collapsed.insert(kind) }
        }
    }
}

extension DropSession {
    fileprivate var fileOperations: Set<FileOperation> {
        var operations: Set<FileOperation> = []
        if suggestedOperations.contains(.copy) { operations.insert(.copy) }
        if suggestedOperations.contains(.move) { operations.insert(.move) }
        if suggestedOperations.contains(.alias) { operations.insert(.link) }
        return operations
    }
}

extension FileOperation {
    fileprivate var dropOperation: DropOperation {
        switch self {
        case .copy: .copy
        case .move: .move
        case .link: .alias
        }
    }
}

extension SidebarSection.Kind {
    fileprivate var title: String {
        switch self {
        case .favourites: String(localized: "sidebar.favourites", bundle: .module)
        case .locations: String(localized: "sidebar.locations", bundle: .module)
        case .servers: String(localized: "sidebar.servers", bundle: .module)
        case .tags: String(localized: "sidebar.tags", bundle: .module)
        }
    }
}
