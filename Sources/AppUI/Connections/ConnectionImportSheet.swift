import AppCore
import ConnectionStore
import SwiftUI
import VFS

/// What an import found, with a check box for each connection, and what it skipped (ui.md section 7).
struct ConnectionImportSheet: View {
    @State private var choice: ConnectionImportChoice
    private let add: (ConnectionImportChoice) -> Void
    private let cancel: () -> Void

    init(
        choice: ConnectionImportChoice, add: @escaping (ConnectionImportChoice) -> Void, cancel: @escaping () -> Void
    ) {
        _choice = State(initialValue: choice)
        self.add = add
        self.cancel = cancel
    }

    private func text(_ key: String.LocalizationValue) -> String { ConnectionListTexts.text(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: text("connections.import.title")).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if choice.found.isEmpty && choice.skipped.isEmpty {
                        Text(verbatim: text("connections.import.nothing"))
                    }
                    ForEach(choice.found) { found($0) }
                    if !choice.skipped.isEmpty {
                        Text(verbatim: text("connections.import.skippedHeading")).font(.subheadline.bold())
                            .accessibilityAddTraits(.isHeader)
                        ForEach(choice.skipped, id: \.index) { skipped($0) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 280)
            HStack {
                Spacer()
                Button(text("connections.cancel"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(text("connections.import.confirm")) { add(choice) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice.chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func found(_ connection: ConnectionSpec) -> some View {
        let isChosen = Binding(
            get: { choice.chosen.contains(connection.id) },
            set: { if $0 { choice.chosen.insert(connection.id) } else { choice.chosen.remove(connection.id) } })
        return Toggle(isOn: isChosen) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: VisibleName.isolated(connection.name))
                Text(
                    verbatim: ConnectionListTexts.detail(
                        ConnectionListTexts.shortName(connection.protocol), VisibleName.isolated(connection.host))
                )
                .font(.caption).foregroundStyle(.secondary)
                // The star and the local folder come from the file, so the user sees them.
                if connection.isFavourite {
                    Label(text("connections.import.favourite"), systemImage: "star.fill").font(.caption)
                }
                if let folder = connection.localFolder {
                    Text(verbatim: text("connections.import.localFolder \(VisibleName.isolated(folder))"))
                        .font(.caption)
                }
            }
        }
        .toggleStyle(.checkbox)
    }

    private func skipped(_ record: ConnectionImport.Skipped) -> some View {
        let name =
            if let name = record.name, !name.isEmpty {
                VisibleName.isolated(name)
            } else {
                text("connections.import.record \(record.index + 1)")
            }
        return VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: name)
            Text(verbatim: ConnectionListTexts.reason(record.reason)).font(.caption).foregroundStyle(.secondary)
        }
    }
}
