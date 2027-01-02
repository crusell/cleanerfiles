import AppCore
import Diagnostics
import SwiftUI

/// Settings › Connections › Manage Known Hosts… (ui.md section 9.11).
struct KnownHostsSheet: View {
    @Bindable var model: KnownHostsModel
    @State private var asks = false
    @Environment(\.dismiss) private var dismiss

    private var isEmpty: Bool { model.rows?.isEmpty == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: SettingsTexts.text("knownHosts.title")).font(.headline)
            Table(model.rows ?? [], selection: $model.selection) {
                TableColumn(SettingsTexts.text("knownHosts.host")) { row in
                    Text(verbatim: VisibleName.isolated(ServerText.escaped(row.host.hostPattern)))
                }
                TableColumn(SettingsTexts.text("knownHosts.keyType")) { row in
                    Text(verbatim: ServerText.escaped(row.host.keyType))
                }
                .width(min: 80, ideal: 110)
                TableColumn(SettingsTexts.text("knownHosts.fingerprint")) { row in
                    Text(verbatim: ServerText.escaped(row.host.fingerprint)).monospaced().truncationMode(.middle)
                        .help(ServerText.escaped(row.host.fingerprint))
                }
                .width(min: 160, ideal: 260)
                TableColumn(SettingsTexts.text("knownHosts.trusted")) { row in
                    Text(verbatim: row.host.trustedAt?.formatted(date: .abbreviated, time: .omitted) ?? "–")
                }
                .width(min: 80, ideal: 100)
            }
            .onDeleteCommand(perform: ask)
            .overlay {
                if isEmpty {
                    ContentUnavailableView(
                        SettingsTexts.text("knownHosts.empty"), systemImage: "key",
                        description: Text(verbatim: SettingsTexts.text("knownHosts.empty.hint")))
                }
            }
            if model.hasFailed {
                Label(SettingsTexts.text("knownHosts.failed"), systemImage: "exclamationmark.triangle")
            }
            HStack {
                Button(SettingsTexts.text("knownHosts.forget"), action: ask).disabled(model.selection.isEmpty)
                Spacer()
                Button(SettingsTexts.text("knownHosts.done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680, height: 400)
        .task { await model.load() }
        .confirmationDialog(SettingsTexts.text("knownHosts.confirm \(model.selection.count)"), isPresented: $asks) {
            Button(SettingsTexts.text("knownHosts.forget"), role: .destructive) {
                Task { await model.forgetSelection() }
            }
        } message: {
            Text(verbatim: SettingsTexts.text("knownHosts.confirm.text"))
        }
    }

    private func ask() { asks = !model.selection.isEmpty }
}
