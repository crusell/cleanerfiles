import AppCore
import SwiftUI
import VFS

/// The editor of one connection: the grouped form, its banners and the footer (ui.md section 7). Its state belongs to one
/// editor: another one needs a new identity.
struct ConnectionEditorView: View {
    private let model: ConnectionsModel
    private let editor: ConnectionEditorModel
    private let connect: () -> Void

    @State private var showsOptions: Bool
    @FocusState private var focused: ConnectionEditorField?
    @Environment(\.undoManager) private var undoManager

    init(
        model: ConnectionsModel, editor: ConnectionEditorModel, showsOptions: Bool = false,
        connect: @escaping () -> Void
    ) {
        self.model = model
        self.editor = editor
        self.connect = connect
        _showsOptions = State(initialValue: showsOptions)
    }

    var body: some View {
        VStack(spacing: 0) {
            form
            Divider()
            ConnectionEditorFooter(
                model: model, editor: editor, isEditing: focused != nil, endEditing: { focused = nil },
                connect: connect)
        }
        .onChange(of: focused) { old, _ in
            if let old { editor.commit(old) }
        }
        .onChange(of: undoManager, initial: true) { editor.undoManager = undoManager }
        // A test or a connect can have added a host key or a secret.
        .onChange(of: model.test.state) { old, new in
            // A cancel of a running test ends it too, but not the removal of a result.
            if old == .testing || new != .idle { refreshAfter() }
        }
        .onChange(of: model.connecting) { refreshAfter() }
        .task { await editor.refresh() }
        .onDisappear { model.dismissConnectFailure(of: editor.draft.id) }
    }

    private func refreshAfter() {
        guard model.test.state != .testing, model.connecting == nil else { return }
        Task { await editor.refresh() }
    }

    private var form: some View {
        Form {
            unencryptedWarning
            banners
            section(.identity, "connections.editor.section.identity")
            Section(ConnectionEditorTexts.text("connections.editor.section.server")) {
                fields(.server)
                if editor.draft.options.ssh != nil {
                    HostKeyLine(keys: editor.hostKeys, forget: editor.forget)
                }
            }
            section(.authentication, "connections.editor.section.authentication")
            section(.folders, "connections.editor.section.folders")
            Section {
                DisclosureGroup(
                    ConnectionEditorTexts.text("connections.editor.section.options"), isExpanded: $showsOptions
                ) {
                    fields(.options)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// First in the form, and nothing closes it (design-spec.md section 10.2).
    @ViewBuilder private var unencryptedWarning: some View {
        if editor.draft.isUnencrypted {
            Section {
                Label {
                    Text(verbatim: Self.unencryptedText(editor.draft.protocol))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.18))
                .clipShape(.rect(cornerRadius: 6))
            }
        }
    }

    /// FTP sends the password; WebDAV over http does too, and S3 only signs with its key.
    static func unencryptedText(_ protocol: ConnectionProtocol) -> String {
        switch `protocol` {
        case .s3: ConnectionEditorTexts.text("connections.editor.banner.unencryptedEndpoint")
        case .webdav: ConnectionEditorTexts.text("connections.editor.banner.unencryptedWebDAV")
        default: ConnectionEditorTexts.text("connections.editor.banner.unencrypted")
        }
    }

    @ViewBuilder private var banners: some View {
        let isMounted = editor.draft.protocol.isMountedBySystem
        if editor.draft.protocol == .scp || isMounted || editor.couldNotStore {
            Section {
                if editor.draft.protocol == .scp {
                    banner("connections.editor.banner.scp", symbol: "info.circle")
                }
                // No password field, and no encryption symbol: the app cannot tell (DS 10.2).
                if isMounted {
                    banner("connections.editor.banner.smb", symbol: "info.circle")
                }
                if editor.couldNotStore {
                    banner("connections.editor.banner.notStored", symbol: "exclamationmark.triangle.fill")
                }
            }
        }
    }

    private func banner(_ key: String.LocalizationValue, symbol: String) -> some View {
        Label(ConnectionEditorTexts.text(key), systemImage: symbol).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func section(_ section: ConnectionEditorField.Section, _ title: String.LocalizationValue)
        -> some View
    {
        // A protocol without a form has no authentication.
        if editor.fields.contains(where: { $0.section == section }) {
            Section(ConnectionEditorTexts.text(title)) { fields(section) }
        }
    }

    private func fields(_ section: ConnectionEditorField.Section) -> some View {
        let error: VFSError? =
            if case .failed(let error) = model.test.state { error } else { model.connectFailure(of: editor.draft.id) }
        let mark = error.flatMap(ConnectionEditorTexts.field(markedBy:))
        return ForEach(editor.fields.filter { $0.section == section }) { field in
            ConnectionFieldView(
                model: model, editor: editor, field: field, focus: $focused,
                failure: mark?.field == field ? mark?.message : nil)
        }
    }
}
