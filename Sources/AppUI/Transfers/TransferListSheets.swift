import AppCore
import ConnectionStore
import SwiftUI

/// Save as List… and Manage Lists… (design-spec.md section 12.2). Apart from the window, as `WindowTitle` is.
struct TransferListSheets: ViewModifier {
    @Bindable var window: WindowModel

    func body(content: Content) -> some View {
        content.sheet(item: $window.transferListSheet) { sheet in
            if let prepared = window.prepared {
                let close = { window.transferListSheet = nil }
                Group {
                    switch sheet {
                    case .save: SaveListView(prepared: prepared, save: window.saveTransferList, close: close)
                    case .manage: ManageListsView(prepared: prepared, close: close)
                    }
                }
                .onAppear { window.transferListSheetIsShown = true }
                .onDisappear { window.transferListSheetIsShown = false }
            }
        }
    }
}

/// The same items as Server › Transfer Lists.
struct TransferListsMenu: View {
    let window: WindowModel

    var body: some View {
        Menu(TransferListTexts.menu) {
            let fixed = MenuBar.transferLists
            ForEach(window.commands(inSubmenu: "server.transferLists", or: fixed), id: \.self) { command in
                if command == .manageTransferLists { Divider() }
                let state = window.state(of: command)
                Button(command.title) { window.perform(command) }.disabled(!state.isEnabled)
                    .help(state.disabledReason.flatMap(TransferListTexts.reason) ?? "")
                if command == .saveTransferList { Divider() }
            }
        }
        .fixedSize()
    }
}

struct SaveListView: View {
    let prepared: PreparedTransfersModel
    /// The name, and whether the user has agreed to replace the list that has it.
    let save: (String, Bool) throws(PreparedTransfersModel.ListRefusal) -> Void
    let close: () -> Void

    @State private var name = ""
    @State private var asksToReplace = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(String(localized: "lists.save.title", bundle: .module))
            Text("lists.save.text \(prepared.entries.count)", bundle: .module).foregroundStyle(.secondary)
            TextField(TransferListTexts.name, text: $name)
            if let text = prepared.refusalToSave.flatMap(TransferListTexts.reason) {
                Text(text).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(TransferListTexts.cancel, role: .cancel, action: close).keyboardShortcut(.cancelAction)
                Button(String(localized: "lists.save.confirm", bundle: .module)) { confirm(replacing: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.allSatisfy(\.isWhitespace) || prepared.refusalToSave != nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .alert(TransferListTexts.replaceTitle(name), isPresented: $asksToReplace) {
            Button(String(localized: "lists.replace.confirm", bundle: .module), role: .destructive) {
                confirm(replacing: true)
            }
            Button(TransferListTexts.cancel, role: .cancel) {}
        } message: {
            Text("lists.replace.text", bundle: .module)
        }
    }

    private func confirm(replacing: Bool) {
        do {
            try save(name, replacing)
            close()
        } catch .nameIsTaken {
            asksToReplace = true
        } catch {
            // The sheet says why already.
        }
    }
}

struct ManageListsView: View {
    let prepared: PreparedTransfersModel
    let close: () -> Void

    @State private var selected: String?
    @State private var name = ""
    /// The list that the question is about, also while that closes.
    @State private var toDelete = ""
    @State private var asksToDelete = false
    @State private var refusal: PreparedTransfersModel.ListRefusal?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(String(localized: "lists.manage.title", bundle: .module))
            List(prepared.savedLists, id: \.name, selection: $selected) { list in
                HStack {
                    Text(VisibleName.isolated(list.name)).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(TransferListTexts.summary(of: list)).foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            .frame(height: 160)
            .onChange(of: selected) { name = selected ?? "" }
            .onChange(of: name) { refusal = nil }
            // Another window can have renamed or deleted it.
            .onChange(of: prepared.savedLists.map(\.name)) { _, names in
                if let selected, !names.contains(selected) { self.selected = nil }
            }
            HStack {
                TextField(TransferListTexts.name, text: $name).onSubmit(rename)
                Button(String(localized: "lists.rename", bundle: .module), action: rename)
                    .disabled(name == selected || name.allSatisfy(\.isWhitespace))
                Button(String(localized: "lists.delete", bundle: .module)) {
                    toDelete = selected ?? ""
                    asksToDelete = true
                }
            }
            .disabled(selected == nil)
            if let text = refusal.flatMap(TransferListTexts.text) { Text(text).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(String(localized: "lists.done", bundle: .module), action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .alert(TransferListTexts.deleteTitle(toDelete), isPresented: $asksToDelete) {
            Button(String(localized: "lists.delete", bundle: .module), role: .destructive) {
                prepared.deleteList(named: toDelete)
            }
            Button(TransferListTexts.cancel, role: .cancel) {}
        } message: {
            Text("lists.delete.text", bundle: .module)
        }
    }

    private func rename() {
        guard let selected else { return }
        do {
            try prepared.renameList(named: selected, to: name)
            self.selected = prepared.savedList(named: name)?.name
            refusal = nil
        } catch {
            refusal = error
        }
    }
}

@MainActor enum TransferListTexts {
    static var menu: String { String(localized: "lists.menu", bundle: .module) }
    static var name: String { String(localized: "lists.name", bundle: .module) }
    static var cancel: String { String(localized: "lists.cancel", bundle: .module) }

    static func replaceTitle(_ name: String) -> String {
        String(localized: "lists.replace.title \(VisibleName.isolated(name))", bundle: .module)
    }

    static func deleteTitle(_ name: String) -> String {
        String(localized: "lists.delete.title \(VisibleName.isolated(name))", bundle: .module)
    }

    static func summary(of list: SavedTransferList) -> String {
        let (count, policy) = (list.transfers.entries.count, PreparedSection.title(of: list.transfers.policy))
        return String(localized: "lists.summary \(count) \(policy)", bundle: .module)
    }

    /// nil when the sheet shows it without words.
    static func text(of refusal: PreparedTransfersModel.ListRefusal) -> String? {
        switch refusal {
        case .cannotSave(let why): reason(why)
        case .nameIsTaken: String(localized: "lists.reason.taken", bundle: .module)
        case .nameIsEmpty: nil
        }
    }

    /// Why an item of the Lists menu is disabled.
    static func reason(_ reason: CommandState.DisabledReason) -> String? {
        switch reason {
        case .nothingPrepared: String(localized: "lists.reason.nothing", bundle: .module)
        case .moveIsPrepared: String(localized: "lists.reason.move", bundle: .module)
        case .listsAreNotRead: String(localized: "lists.reason.notRead", bundle: .module)
        case .noTransferLists: String(localized: "lists.reason.none", bundle: .module)
        default: nil
        }
    }
}
