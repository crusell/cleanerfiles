import AppCore
import SwiftUI

/// Save as Preset… of the preview. A name that is taken asks before it replaces.
struct SavePresetView: View {
    /// The name, and whether the user has agreed to replace the preset that has it.
    let save: (String, Bool) async throws(RemoteConnections.PresetRefusal) -> Void
    let close: () -> Void

    @State private var name: String
    @State private var asksToReplace = false
    @State private var isSaving = false
    @State private var refusal: RemoteConnections.PresetRefusal?

    init(
        name: String = "",
        save: @escaping (String, Bool) async throws(RemoteConnections.PresetRefusal) -> Void,
        close: @escaping () -> Void
    ) {
        self.save = save
        self.close = close
        _name = State(initialValue: name)
    }

    var body: some View {
        Group {
            if asksToReplace {
                SheetConfirmation(
                    title: SyncWindowTexts.replaceTitle(name), text: SyncWindowTexts.text("sync.preset.replace.text"),
                    backTitle: SyncWindowTexts.text("sync.cancel"),
                    confirmTitle: SyncWindowTexts.text("sync.preset.replace.button"),
                    back: { asksToReplace = false }, confirm: { confirm(replacing: true) })
            } else {
                question
            }
        }
        .disabled(isSaving)
        .padding(20)
        .frame(width: 380)
    }

    private var question: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(SyncWindowTexts.text("sync.preset.title"))
            SheetParagraph(SyncWindowTexts.text("sync.preset.text"))
            TextField(SyncWindowTexts.text("sync.preset.name"), text: $name)
                .onChange(of: name) { refusal = nil }
            if let text = refusal.flatMap(SyncWindowTexts.refusal) {
                Text(verbatim: text).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(SyncWindowTexts.text("sync.cancel"), role: .cancel, action: close)
                    .keyboardShortcut(.cancelAction)
                Button(SyncWindowTexts.text("sync.preset.save")) { confirm(replacing: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.allSatisfy(\.isWhitespace))
            }
        }
    }

    private func confirm(replacing: Bool) {
        isSaving = true
        Task {
            do throws(RemoteConnections.PresetRefusal) {
                try await save(name, replacing)
                close()
            } catch .nameIsTaken {
                asksToReplace = true
            } catch {
                refusal = error
                asksToReplace = false
            }
            isSaving = false
        }
    }
}
