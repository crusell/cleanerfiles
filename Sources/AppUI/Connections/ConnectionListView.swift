import AppCore
import ConnectionStore
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers
import VFS

/// What the list of the Connections window asks for before it does it, and what it shows of the result. The dialogs of
/// `ConnectionListView` are bound to this.
@MainActor @Observable final class ConnectionListActions {
    enum Naming: Equatable {
        case newGroup
        case rename(UUID)
    }

    let model: ConnectionsModel
    /// The connections that the user is asked about.
    var deleting: Set<ConnectionID>?
    var naming: Naming?
    var name = ""
    var isChoosingFile = false
    var importing: ConnectionImportChoice?
    var exporting: ConnectionExportDocument?
    /// What went wrong, as the alert says it.
    var problem: String?

    private var list: ConnectionListModel { model.list }

    init(model: ConnectionsModel) {
        self.model = model
    }

    func requestDelete(_ ids: Set<ConnectionID>) {
        if !ids.isEmpty { deleting = ids }
    }

    /// `ids`: what the alert was shown for. It has cleared `deleting` by the time its button acts.
    func confirmDelete(_ ids: Set<ConnectionID>) async {
        deleting = nil
        await list.delete(ids)
    }

    func requestNewGroup() {
        name = ""
        naming = .newGroup
    }

    func requestRename(_ group: ConnectionGroup) {
        name = group.name
        naming = .rename(group.id)
    }

    func confirmName(_ naming: Naming) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.naming = nil
        guard !name.isEmpty else { return }
        switch naming {
        case .newGroup: _ = await list.addGroup(named: name)
        case .rename(let id): await list.renameGroup(id, to: name)
        }
    }

    /// A drop of dragged connections into a group, before the row at `offset` of those that are shown, or at the end.
    /// A text that names no connection is ignored.
    func drop(_ items: [String], into group: UUID?, before offset: Int?) async {
        let ids = items.compactMap(UUID.init(uuidString:)).filter { list.connection($0) != nil }
        let shown = list.sections.first { $0.id == group }?.connections.map(\.id) ?? []
        // The list can be filtered, so the place is that of a row, not a number.
        let next = offset.flatMap { shown.dropFirst($0).first { !ids.contains($0) } }
        for id in ids {
            let others = list.contents.connections(in: group).map(\.id).filter { $0 != id }
            await list.move(id, toGroup: group, at: next.flatMap(others.firstIndex) ?? others.count)
        }
    }

    // MARK: - Export and import

    /// No selection means all.
    func export(_ ids: Set<ConnectionID>) async {
        do {
            exporting = ConnectionExportDocument(data: try await list.exportData(of: ids.isEmpty ? nil : ids))
        } catch {
            problem = ConnectionListTexts.text("connections.problem.export")
        }
    }

    func importFile(_ file: URL) async {
        do throws(ConnectionImportChoice.Failure) {
            importing = try await ConnectionImportChoice.read(file)
        } catch {
            problem = ConnectionListTexts.failure(error)
        }
    }

    func importSSHHosts() async {
        do throws(ConnectionImportChoice.Failure) {
            importing = try await model.readSSHHosts()
        } catch {
            problem = ConnectionListTexts.failure(error)
        }
    }

    func add(_ choice: ConnectionImportChoice) async {
        importing = nil
        // A failure shows as `list.couldNotStore`.
        _ = await list.add(choice)
    }
}

/// The content of a `.cfmconnections` file, made before the panel opens. SwiftUI writes it.
struct ConnectionExportDocument: FileDocument {
    static let type = UTType(filenameExtension: ConnectionExport.fileExtension, conformingTo: .json) ?? .json
    static var readableContentTypes: [UTType] { [type] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// The left side of the Connections window: the search field, the connections by group and the footer.
struct ConnectionListView: View {
    @Bindable var actions: ConnectionListActions
    let connect: (ConnectionID) -> Void

    @State private var collapsed: Set<UUID> = []

    private var model: ConnectionsModel { actions.model }
    private var list: ConnectionListModel { model.list }

    private func text(_ key: String.LocalizationValue) -> String { ConnectionListTexts.text(key) }

    var body: some View {
        VStack(spacing: 0) {
            @Bindable var list = list
            TextField(text("connections.search"), text: $list.filter)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(text("connections.search"))
                .padding(8)
            content.frame(maxHeight: .infinity)
            Divider()
            footer
        }
        .modifier(ConnectionListDialogs(actions: actions))
    }

    @ViewBuilder private var content: some View {
        switch list.status {
        case .loading: ProgressView().controlSize(.small)
        case .unreadable:
            Label(text("connections.unreadable"), systemImage: "exclamationmark.triangle.fill")
                .fixedSize(horizontal: false, vertical: true)
                .padding()
        case .ready:
            if list.contents.connections.isEmpty && list.contents.groups.isEmpty {
                empty
            } else {
                connections
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Text(verbatim: text("connections.empty.title")).font(.headline)
            Text(verbatim: text("connections.empty.message"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(text("connections.empty.add")) { model.add(.sftp) }
            Button(text("connections.empty.import")) { actions.isChoosingFile = true }
        }
        .padding()
    }

    private var connections: some View {
        @Bindable var list = list
        return List(selection: $list.selection) {
            ForEach(list.sections) { section in
                if let group = section.group {
                    Section(isExpanded: isExpanded(group.id)) {
                        rows(section)
                    } header: {
                        header(group)
                    }
                } else {
                    Section { rows(section) }
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: ConnectionID.self) { ids in
            menu(for: ids)
        } primaryAction: { ids in
            connect(only: ids)
        }
        .onKeyPress(.return) {
            connect(only: list.selection)
            return .handled
        }
        .onDeleteCommand { actions.requestDelete(list.selection) }
    }

    private func connect(only ids: Set<ConnectionID>) {
        if ids.count == 1, let id = ids.first { connect(id) }
    }

    private func isExpanded(_ group: UUID) -> Binding<Bool> {
        Binding(
            get: { !collapsed.contains(group) },
            set: { if $0 { collapsed.remove(group) } else { collapsed.insert(group) } })
    }

    private func rows(_ section: ConnectionListModel.Section) -> some View {
        ForEach(section.connections) { connection in
            let id = connection.id
            let isBusy = model.connecting == id || (model.editor?.draft.id == id && model.test.state == .testing)
            ConnectionRow(
                connection: connection,
                status: ConnectionListTexts.status(model.states.states[id], isBusy: isBusy), isBusy: isBusy,
                toggleFavourite: { Task { await list.toggleFavourite(id) } }
            )
            .tag(id)
            .draggable(id.uuidString)
        }
        .dropDestination(for: String.self) { items, offset in
            Task { await actions.drop(items, into: section.id, before: offset) }
        }
    }

    /// A group is dragged by its header onto another one. A connection that is dropped on a header goes to the end of
    /// the group, which also serves an empty group.
    private func header(_ group: ConnectionGroup) -> some View {
        let order = list.contents.groups.sorted { $0.sortIndex < $1.sortIndex }.map(\.id)
        let index = order.firstIndex(of: group.id) ?? 0
        func move(to index: Int) { Task { await list.moveGroup(group.id, to: index) } }
        return Text(verbatim: VisibleName.isolated(group.name))
            .draggable("\(Self.groupPrefix)\(group.id.uuidString)")
            .dropDestination(for: String.self) { items, _ in
                if let dragged = items.first, dragged.hasPrefix(Self.groupPrefix),
                    let id = UUID(uuidString: String(dragged.dropFirst(Self.groupPrefix.count)))
                {
                    Task { await list.moveGroup(id, to: index) }
                } else {
                    Task { await actions.drop(items, into: group.id, before: nil) }
                }
                return true
            }
            .contextMenu {
                Button(text("connections.group.rename")) { actions.requestRename(group) }
                Button(text("connections.group.moveUp")) { move(to: index - 1) }.disabled(index == 0)
                Button(text("connections.group.moveDown")) { move(to: index + 1) }.disabled(index >= order.count - 1)
                Divider()
                Button(text("connections.group.delete"), role: .destructive) {
                    Task { await list.deleteGroup(group.id) }
                }
            }
    }

    private static let groupPrefix = "group:"

    @ViewBuilder private func menu(for ids: Set<ConnectionID>) -> some View {
        if !ids.isEmpty {
            if ids.count == 1, let id = ids.first, let connection = list.connection(id) {
                Button(text("connections.connect")) { connect(id) }.disabled(model.target == nil)
                Button(text(connection.isFavourite ? "connections.favourite.remove" : "connections.favourite.add")) {
                    Task { await list.toggleFavourite(id) }
                }
                Button(text("connections.duplicate")) { Task { _ = await list.duplicate(id) } }
                Divider()
            }
            Button(text("connections.export")) { Task { await actions.export(ids) } }
            Button(text("connections.delete"), role: .destructive) { actions.requestDelete(ids) }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach([ConnectionProtocol.sftp, .scp], id: \.self) { kind in
                    Button(ConnectionEditorTexts.name(kind)) { model.add(kind) }
                }
                Divider()
                Button(text("connections.newGroup")) { actions.requestNewGroup() }
            } label: {
                Image(systemName: "plus").accessibilityLabel(text("connections.add"))
            }
            .accessibilityLabel(text("connections.add"))
            Menu {
                Button(text("connections.duplicate")) {
                    if let id = list.selection.first { Task { _ = await list.duplicate(id) } }
                }
                .disabled(list.selection.count != 1)
                Button(text("connections.delete")) { actions.requestDelete(list.selection) }
                    .disabled(list.selection.isEmpty)
                Divider()
                Button(text("connections.export")) { Task { await actions.export(list.selection) } }
                    .disabled(list.contents.connections.isEmpty)
                Button(text("connections.import")) { actions.isChoosingFile = true }
                Button(text("connections.importSSH")) { Task { await actions.importSSHHosts() } }
            } label: {
                Image(systemName: "ellipsis.circle").accessibilityLabel(text("connections.more"))
            }
            .accessibilityLabel(text("connections.more"))
            Spacer()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(list.status != .ready)
        .padding(8)
    }
}

/// The alerts, the file panels and the import sheet of the list.
private struct ConnectionListDialogs: ViewModifier {
    @Bindable var actions: ConnectionListActions

    private var list: ConnectionListModel { actions.model.list }

    private func text(_ key: String.LocalizationValue) -> String { ConnectionListTexts.text(key) }

    private func isSet<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert(
                ConnectionListTexts.deleteTitle(actions.deleting ?? [], in: list),
                isPresented: isSet($actions.deleting), presenting: actions.deleting
            ) { ids in
                Button(text("connections.delete.confirm"), role: .destructive) {
                    Task { await actions.confirmDelete(ids) }
                }
                Button(text("connections.cancel"), role: .cancel) {}
            } message: { ids in
                Text(verbatim: ConnectionListTexts.deleteMessage(ids.count))
            }
            .alert(
                text(actions.naming == .newGroup ? "connections.group.newTitle" : "connections.group.renameTitle"),
                isPresented: isSet($actions.naming), presenting: actions.naming
            ) { naming in
                TextField(text("connections.group.name"), text: $actions.name)
                Button(
                    text(naming == .newGroup ? "connections.group.create" : "connections.group.renameConfirm")
                ) {
                    Task { await actions.confirmName(naming) }
                }
                Button(text("connections.cancel"), role: .cancel) {}
            }
            .alert(actions.problem ?? "", isPresented: isSet($actions.problem)) {
                Button(text("connections.ok"), role: .cancel) {}
            }
            .alert(
                text("connections.problem.notStored"),
                isPresented: Binding(get: { list.couldNotStore }, set: { if !$0 { list.dismissProblem() } })
            ) {
                Button(text("connections.ok"), role: .cancel) {}
            }
            .fileImporter(
                isPresented: $actions.isChoosingFile, allowedContentTypes: [ConnectionExportDocument.type, .json]
            ) { result in
                if case .success(let file) = result { Task { await actions.importFile(file) } }
            }
            .fileExporter(
                isPresented: isSet($actions.exporting), document: actions.exporting,
                contentType: ConnectionExportDocument.type,
                defaultFilename: "\(text("connections.export.filename")).\(ConnectionExport.fileExtension)"
            ) { result in
                if case .failure = result { actions.problem = text("connections.problem.export") }
            }
            .sheet(item: $actions.importing) { choice in
                ConnectionImportSheet(
                    choice: choice, add: { chosen in Task { await actions.add(chosen) } },
                    cancel: { actions.importing = nil })
            }
    }
}
