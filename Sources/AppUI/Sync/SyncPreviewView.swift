import AppCore
import EngineProtocol
import SwiftUI
import VFS

/// The result of the comparison, which the user reviews before anything happens (design-spec.md section 13.2).
struct SyncPreviewView: View {
    let session: SyncSessionModel
    let context: SyncWindowContext

    var body: some View {
        if let preview = session.preview, let plan = session.plan, preview.isComplete {
            VStack(spacing: 0) {
                if session.mayHaveChanged { SyncChangedBanner(compare: session.compare) }
                // Nothing to do and nothing that needs a look.
                if preview.count(.changes) == 0 {
                    inSync(preview)
                } else {
                    SyncReview(session: session, preview: preview, spec: plan.spec, context: context)
                }
            }
        } else if let problem = session.problem {
            SyncFailureView(session: session, error: problem)
        } else {
            SyncStateView(title: SyncWindowTexts.text("sync.comparing.title")) {
                Button(SyncWindowTexts.text("sync.stop"), action: session.back).keyboardShortcut(.cancelAction)
            }
        }
    }

    private func inSync(_ preview: SyncPreview) -> some View {
        SyncStateView(
            title: SyncWindowTexts.text("sync.inSync.title"), symbol: "checkmark.circle.fill", tint: .green
        ) {
            Button(SyncWindowTexts.text("sync.done"), action: context.close).keyboardShortcut(.defaultAction)
        } detail: {
            Text("sync.inSync.text \(preview.counts.identical)", bundle: .module)
        }
    }
}

private struct SyncChangedBanner: View {
    let compare: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text("sync.changed.text", bundle: .module).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(SyncWindowTexts.text("sync.compareAgain"), action: compare)
        }
        .controlSize(.small)
        .padding(.horizontal, 20).padding(.vertical, 6)
        .background(.orange.opacity(0.12))
        .accessibilityElement(children: .contain)
    }
}

private struct SyncReview: View {
    private enum Sheet: Identifiable {
        case save
        case confirm(SyncRunConfirmation)

        var id: Int { if case .save = self { 0 } else { 1 } }
    }

    let session: SyncSessionModel
    @Bindable var preview: SyncPreview
    let spec: SyncSpec
    let context: SyncWindowContext

    @State private var sheet: Sheet?
    /// Return then belongs to the field, and does not run the sync.
    @FocusState private var isFiltering: Bool

    private func text(_ key: String.LocalizationValue) -> String { SyncWindowTexts.text(key) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                pair
                filters
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            SyncPreviewTable(preview: preview, spec: spec)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                SyncSummary(counts: preview.counts)
                if let problem = session.problem {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: SyncWindowTexts.reason(problem)).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(text("sync.compareAgain"), action: session.compare).controlSize(.small)
                    }
                }
                footer
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        // They belong to this window, and no main window hears of them.
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .save:
                SavePresetView(
                    name: session.presetID.flatMap { context.presets?.syncPreset($0)?.name } ?? "", save: save,
                    close: { self.sheet = nil })
            case .confirm(let confirmation):
                SyncRunConfirmationView(
                    confirmation: confirmation,
                    review: {
                        self.sheet = nil
                        preview.reviewDeletions()
                    }, cancel: { self.sheet = nil },
                    run: {
                        self.sheet = nil
                        session.run()
                    })
            }
        }
    }

    private var pair: some View {
        let arrow = SyncWindowTexts.arrow(spec.mode, spec.direction)
        return HStack(spacing: 6) {
            path(spec.left)
            Image(systemName: arrow.symbol).foregroundStyle(.secondary).accessibilityLabel(arrow.label)
            path(spec.right)
            Text(verbatim: SyncWindowTexts.name(spec.mode)).foregroundStyle(.secondary).fixedSize()
        }
    }

    private func path(_ folder: Location) -> some View {
        let path = SyncWindowTexts.path(
            folder, server: folder.fileSystem.connectionID.flatMap(context.serverName))
        return Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path)
    }

    private var filters: some View {
        HStack(spacing: 12) {
            Picker(text("sync.filter"), selection: $preview.filter) {
                ForEach(SyncPreview.Filter.allCases, id: \.self) {
                    Text(verbatim: SyncWindowTexts.filter($0, preview.count($0))).tag($0)
                }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            // It shows deletions whatever the filter says.
            .disabled(preview.onlyDeletions)
            if preview.counts.delete > 0 || preview.onlyDeletions {
                Toggle(text("sync.onlyDeletions"), isOn: $preview.onlyDeletions).toggleStyle(.button)
            }
            Spacer()
            TextField(text("sync.nameFilter"), text: $preview.nameFilter)
                .textFieldStyle(.roundedBorder).frame(width: 180).autocorrectionDisabled()
                .focused($isFiltering)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button(text("sync.back"), action: session.back)
            if context.presets != nil {
                Button(text("sync.preset.saveAs")) { sheet = .save }
            }
            Spacer()
            Button(SyncWindowTexts.runTitle(preview)) {
                if let confirmation = SyncRunConfirmation(session) {
                    sheet = .confirm(confirmation)
                } else {
                    session.run()
                }
            }
            .keyboardShortcut(isFiltering ? nil : .defaultAction)
            .disabled(!session.canRun)
        }
    }

    private func save(_ name: String, replacing: Bool) async throws(RemoteConnections.PresetRefusal) {
        guard let presets = context.presets else { throw .notStored }
        try await presets.savePreset(of: session, as: name, replacing: replacing)
    }
}

/// What Run would do now, in items.
private struct SyncSummary: View {
    let counts: SyncPlan.Counts
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 6) {
            chip("sync.chip.copy \(counts.copy)", .green)
            chip("sync.chip.update \(counts.update)", .blue)
            chip("sync.chip.delete \(counts.delete)", .red)
            chip("sync.chip.conflict \(counts.conflict)", .orange)
            if counts.error > 0 { chip("sync.chip.unreadable \(counts.error)", .orange) }
            if counts.bytesToCopy > 0 {
                let size = Int64(clamping: counts.bytesToCopy)
                    .formatted(ByteCountFormatStyle(style: .file, locale: locale))
                Text("sync.chip.size \(size)", bundle: .module).foregroundStyle(.secondary)
            }
            Text("sync.chip.identical \(counts.identical)", bundle: .module).foregroundStyle(.secondary)
        }
        .font(.callout).monospacedDigit().lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func chip(_ key: String.LocalizationValue, _ colour: Color) -> some View {
        Text(verbatim: SyncWindowTexts.text(key))
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(colour.opacity(0.15), in: .capsule)
    }
}
