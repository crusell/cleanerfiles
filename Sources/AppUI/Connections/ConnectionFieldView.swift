import AppCore
import SwiftUI
import UniformTypeIdentifiers
import VFS

/// One field of the editor, with the control of its type (ui.md section 7). A text is committed when the focus leaves
/// the field or on Return, never while typing.
struct ConnectionFieldView: View {
    let model: ConnectionsModel
    let editor: ConnectionEditorModel
    let field: ConnectionEditorField
    let focus: FocusState<ConnectionEditorField?>.Binding
    /// A failure of Test Connection or Connect that points at this field.
    let failure: String?

    @State private var isChoosing = false

    private var label: String { ConnectionEditorTexts.label(field, of: editor.draft.protocol) }

    private var message: String? {
        editor.invalid.contains(field) ? ConnectionEditorTexts.invalid(field) : failure
    }

    var body: some View {
        switch field.control {
        case .secret:
            ConnectionSecretField(editor: editor, field: field, focus: focus)
        default:
            VStack(alignment: .leading, spacing: 4) {
                control
                    .overlay(alignment: .bottom) {
                        if message != nil {
                            Rectangle().fill(.red).frame(height: 1).offset(y: 2)
                        }
                    }
                if let message {
                    Text(verbatim: message).font(.system(size: 11)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var control: some View {
        switch field.control {
        case .text:
            if field == .host {
                textField.textInputSuggestions {
                    ForEach(suggestions, id: \.self) { alias in
                        Text(verbatim: alias).textInputCompletion(alias)
                    }
                }
            } else {
                textField
            }
        case .integer(let range):
            textField.help(
                ConnectionEditorTexts.text(
                    "connections.editor.range \(String(range.lowerBound)) \(String(range.upperBound))"))
        case .remotePath:
            textField.monospaced()
        case .file, .folder:
            HStack {
                textField.monospaced()
                Button(ConnectionEditorTexts.text("connections.editor.choose")) { isChoosing = true }
                    .accessibilityLabel(ConnectionEditorTexts.text("connections.editor.chooseFor \(label)"))
                    .fileImporter(
                        isPresented: $isChoosing, allowedContentTypes: field.control == .folder ? [.folder] : [.item]
                    ) { result in
                        guard case .success(let url) = result else { return }
                        editor.type(url.path(percentEncoded: false), in: field)
                        editor.commit(field)
                    }
                    // The usual place of a key is a hidden folder.
                    .fileDialogBrowserOptions(.includeHiddenFiles)
            }
        case .toggle:
            Toggle(label, isOn: Binding(get: { editor.isOn(field) }, set: { editor.set(field, to: $0) }))
                .toggleStyle(.switch)
                .accessibilityLabel(label)
                .accessibilityHint(message ?? "")
        case .popUp:
            popUp
        case .secret:
            EmptyView()
        }
    }

    private var textField: some View {
        TextField(
            label, text: Binding(get: { editor.text(of: field) }, set: { editor.type($0, in: field) }),
            prompt: ConnectionEditorTexts.placeholder(field, of: editor.draft).map { Text(verbatim: $0) }
        )
        .disabled(field.isReadOnly(in: editor.draft))
        .focused(focus, equals: field)
        .onSubmit { editor.commit(field) }
        .autocorrectionDisabled()
        .accessibilityLabel(label)
        .accessibilityHint(message ?? "")
    }

    /// The aliases of the SSH configuration that begin with what is typed.
    private var suggestions: [String] {
        let typed = editor.text(of: field)
        return model.sshAliases.filter {
            $0 != typed && (typed.isEmpty || $0.lowercased().hasPrefix(typed.lowercased()))
        }
    }

    @ViewBuilder private var popUp: some View {
        switch field {
        case .protocol:
            LabeledContent(label) {
                HStack(spacing: 8) {
                    Picker(label, selection: Binding(get: { editor.draft.protocol }, set: { editor.choose($0) })) {
                        ForEach(Self.protocols(with: editor.draft.protocol), id: \.self) {
                            Text(verbatim: ConnectionEditorTexts.name($0)).tag($0)
                        }
                    }
                    .labelsHidden().fixedSize()
                    .accessibilityHint(message ?? "")
                    if editor.draft.isUnencrypted {
                        Label(ConnectionEditorTexts.text("connections.editor.unencrypted"), systemImage: "lock.open")
                    } else if editor.draft.options.ssh != nil || editor.draft.options.ftp != nil
                        || editor.draft.addressURL != nil
                    {
                        Label(ConnectionEditorTexts.text("connections.editor.encrypted"), systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case .group:
            Picker(label, selection: Binding(get: { editor.draft.groupID }, set: { editor.choose(group: $0) })) {
                Text(verbatim: ConnectionEditorTexts.text("connections.editor.group.none")).tag(UUID?.none)
                ForEach(model.list.contents.sortedGroups) { group in
                    Text(verbatim: VisibleName.isolated(group.name)).tag(UUID?.some(group.id))
                }
            }
            .accessibilityLabel(label)
            .accessibilityHint(message ?? "")
        case .authentication:
            Picker(
                label,
                selection: Binding(
                    get: { editor.draft.options.ssh?.authentication ?? .agent }, set: { editor.choose($0) })
            ) {
                ForEach(Self.authentications(of: editor.draft.protocol), id: \.self) {
                    Text(verbatim: ConnectionEditorTexts.name($0)).tag($0)
                }
            }
            .accessibilityLabel(label)
            .accessibilityHint(message ?? "")
        case .mode:
            optionPicker(\.mode) { ConnectionEditorTexts.name($0) }
        case .encoding:
            optionPicker(\.encoding) { ConnectionEditorTexts.name($0) }
        case .listCommand:
            optionPicker(\.listCommand) { ConnectionEditorTexts.name($0) }
        case .provider:
            Picker(
                label,
                selection: Binding(
                    get: { editor.draft.options.s3?.provider ?? .aws }, set: { editor.choose($0) })
            ) {
                ForEach(S3Options.Provider.allCases, id: \.self) {
                    Text(verbatim: ConnectionEditorTexts.name($0)).tag($0)
                }
            }
            .accessibilityLabel(label)
            .accessibilityHint(message ?? "")
        case .httpAuthentication:
            webDAVPicker(\.authentication) { ConnectionEditorTexts.name($0) }
        case .profile:
            webDAVPicker(\.profile) { ConnectionEditorTexts.name($0) }
        default:
            EmptyView()
        }
    }

    private func optionPicker<Value: Hashable & CaseIterable>(
        _ option: WritableKeyPath<FTPOptions, Value>, name: @escaping (Value) -> String
    ) -> some View where Value.AllCases: RandomAccessCollection {
        let selection = Binding(
            get: { (editor.draft.options.ftp ?? FTPOptions())[keyPath: option] },
            set: { editor.set(option, to: $0) })
        return Picker(label, selection: selection) {
            ForEach(Value.allCases, id: \.self) { Text(verbatim: name($0)).tag($0) }
        }
        .accessibilityLabel(label)
        .accessibilityHint(message ?? "")
    }

    private func webDAVPicker<Value: Hashable & CaseIterable>(
        _ option: WritableKeyPath<WebDAVOptions, Value>, name: @escaping (Value) -> String
    ) -> some View where Value.AllCases: RandomAccessCollection {
        let selection = Binding(
            get: { (editor.draft.options.webdav ?? WebDAVOptions())[keyPath: option] },
            set: { editor.set(option, to: $0) })
        return Picker(label, selection: selection) {
            ForEach(Value.allCases, id: \.self) { Text(verbatim: name($0)).tag($0) }
        }
        .accessibilityLabel(label)
        .accessibilityHint(message ?? "")
    }

    /// The protocols that have a form, and the one of an imported record of another kind.
    static func protocols(with current: ConnectionProtocol) -> [ConnectionProtocol] {
        let editable = ConnectionProtocol.withForm
        return editable.contains(current) ? editable : editable + [current]
    }

    static func authentications(of protocol: ConnectionProtocol) -> [SSHAuthentication] {
        [.password, .key, .agent, .askEachTime].filter(`protocol`.allows)
    }
}
