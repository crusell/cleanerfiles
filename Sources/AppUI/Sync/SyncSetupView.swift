import AppCore
import AppKit
import EngineProtocol
import PaneUI
import SwiftUI
import VFS

/// The first step: the two folders and what to do with them (design-spec.md section 13.1).
struct SyncSetupView: View {
    @Bindable var session: SyncSessionModel
    let context: SyncWindowContext

    @State private var asksToDelete = false
    /// The name in that question, also while it closes.
    @State private var toDelete = ""
    @State private var couldNotDelete = false

    private func text(_ key: String.LocalizationValue) -> String { SyncWindowTexts.text(key) }

    private var canCompare: Bool {
        SyncWindowTexts.refusal(session.setup.left) == nil && SyncWindowTexts.refusal(session.setup.right) == nil
    }

    private var preset: (id: UUID, name: String)? {
        session.presetID.flatMap { context.presets?.syncPreset($0) }.map { ($0.id, $0.name) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    folders
                    options
                }
                .padding(20)
            }
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .alert(SyncWindowTexts.deleteTitle(toDelete), isPresented: $asksToDelete) {
            Button(text("sync.preset.delete.button"), role: .destructive, action: deletePreset)
            Button(text("sync.cancel"), role: .cancel) {}
        } message: {
            Text("sync.preset.delete.text", bundle: .module)
        }
        .alert(text("sync.preset.notDeleted"), isPresented: $couldNotDelete) {
        } message: {
            Text("sync.preset.notStored", bundle: .module)
        }
    }

    private var folders: some View {
        let arrow = SyncWindowTexts.arrow(session.setup.mode, session.setup.direction)
        return HStack(alignment: .top, spacing: 12) {
            card(.left, $session.setup.left)
            Image(systemName: arrow.symbol).font(.title2).foregroundStyle(.secondary)
                .accessibilityLabel(arrow.label)
                .frame(height: SyncFolderCard.height)
            card(.right, $session.setup.right)
        }
    }

    private func card(_ side: SyncSide, _ folder: Binding<Location>) -> some View {
        let location = folder.wrappedValue
        let error = session.setupErrors[side].map { SyncWindowTexts.problem($0, with: location) }
        return SyncFolderCard(
            side: side, folder: location, server: location.fileSystem.connectionID.flatMap(context.serverName),
            problem: SyncWindowTexts.refusal(location) ?? error,
            knowsServer: { context.serverName($0) != nil }, choose: { folder.wrappedValue = $0 })
    }

    private var options: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
            row("sync.mode") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker(text("sync.mode"), selection: $session.setup.mode) {
                        ForEach([SyncSpec.Mode.oneWay, .twoWay, .mirror], id: \.self) {
                            Text(verbatim: SyncWindowTexts.name($0)).tag($0)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    paragraph(SyncWindowTexts.explanation(session.setup.mode, session.setup.direction))
                    if let note = SyncWindowTexts.clockNote(session.setup.mode) {
                        paragraph(note).foregroundStyle(.secondary)
                    }
                }
            }
            if session.setup.mode != .twoWay {
                row("sync.direction") {
                    Picker(text("sync.direction"), selection: $session.setup.direction) {
                        ForEach([SyncSpec.Direction.leftToRight, .rightToLeft], id: \.self) {
                            Text(verbatim: SyncWindowTexts.name($0)).tag($0)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            row("sync.compareBy") {
                VStack(alignment: .leading, spacing: 6) {
                    SyncComparisonMenu(
                        selection: $session.setup.compareBy, canCompareByChecksum: session.canCompareByChecksum)
                    if !session.canCompareByChecksum {
                        paragraph(text("sync.note.checksum")).foregroundStyle(.secondary)
                    }
                    if let note = SyncWindowTexts.datesNote(session.sidesWithoutTimes) { paragraph(note) }
                }
            }
            row("sync.skip") {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(text("sync.skip"), text: $session.setup.exclude).labelsHidden()
                        .autocorrectionDisabled()
                        .accessibilityLabel(text("sync.skip")).accessibilityHint(text("sync.skip.hint"))
                    paragraph(text("sync.skip.hint")).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(text("sync.includeHidden"), isOn: $session.setup.includeHidden)
                    Toggle(text("sync.trash"), isOn: $session.setup.trashLocalDeletions)
                    Toggle(text("sync.preserveDates"), isOn: $session.setup.preserveModified)
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private func row(_ label: String.LocalizationValue, @ViewBuilder content: () -> some View) -> some View {
        GridRow {
            // The control has the same label.
            Text(verbatim: text(label)).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                .accessibilityHidden(true)
            content()
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let preset {
                Button(text("sync.preset.delete")) {
                    toDelete = preset.name
                    asksToDelete = true
                }
            }
            Text("sync.setup.reassurance", bundle: .module).foregroundStyle(.secondary)
            Spacer()
            Button(text("sync.cancel"), role: .cancel, action: context.close).keyboardShortcut(.cancelAction)
            Button(text("sync.compare"), action: session.compare).keyboardShortcut(.defaultAction)
                .disabled(!canCompare)
        }
    }

    private func deletePreset() {
        guard let preset, let presets = context.presets else { return }
        Task {
            do {
                try await presets.deleteSyncPreset(preset.id)
            } catch {
                couldNotDelete = true
            }
        }
    }
}

/// A menu and not a `Picker`, which cannot disable one of its choices.
struct SyncComparisonMenu: View {
    @Binding var selection: SyncSpec.Comparison
    let canCompareByChecksum: Bool

    var body: some View {
        Menu(SyncWindowTexts.name(selection)) {
            SyncComparisonItems(selection: $selection, canCompareByChecksum: canCompareByChecksum)
        }
        .fixedSize()
        .accessibilityLabel(SyncWindowTexts.text("sync.compareBy"))
        .accessibilityValue(SyncWindowTexts.name(selection))
    }
}

struct SyncComparisonItems: View {
    @Binding var selection: SyncSpec.Comparison
    let canCompareByChecksum: Bool

    var body: some View {
        ForEach([SyncSpec.Comparison.sizeAndModified, .sizeOnly, .checksum], id: \.self) { comparison in
            Toggle(
                SyncWindowTexts.name(comparison),
                isOn: Binding(get: { selection == comparison }, set: { _ in selection = comparison })
            )
            .disabled(comparison == .checksum && !canCompareByChecksum)
        }
    }
}

// MARK: - The folders

/// One of the two folders. A click chooses another one on this Mac, and a folder can be dropped on it.
private struct SyncFolderCard: View {
    static let height: CGFloat = 72

    let side: SyncSide
    let folder: Location
    let server: String?
    let problem: String?
    let knowsServer: (ConnectionID) -> Bool
    let choose: (Location) -> Void

    @State private var isChoosing = false
    @State private var isTargeted = false

    var body: some View {
        let name = VisibleName.isolated(folder.path.name)
        let path = SyncWindowTexts.path(folder, server: server)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isChoosing = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: folder.fileSystem.connectionID == nil ? "folder" : "server.rack")
                        .font(.title2).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: SyncWindowTexts.name(side)).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: name).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: path).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: Self.height, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            isTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: isTargeted ? 2 : 1
                        )
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .background { SyncFolderDropArea(isTargeted: $isTargeted, drop: drop) }
            .help(path)
            .accessibilityLabel(SyncWindowTexts.name(side))
            .accessibilityValue(path)
            .accessibilityHint(SyncWindowTexts.text("sync.folder.hint"))
            .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.folder]) { result in
                guard case .success(let url) = result else { return }
                Task { if let location = await SyncFolderDrop.location(of: url) { choose(location) } }
            }
            if let problem {
                Text(verbatim: problem).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func drop(_ sources: [DropSource]) {
        Task {
            if let location = await SyncFolderDrop.location(of: sources, knowsServer: knowsServer) { choose(location) }
        }
    }
}

/// What a drop on a card means. Whether it is a folder is for the comparison to say, which looks at it anyway.
@MainActor enum SyncFolderDrop {
    /// nil unless it is one item that a sync can use.
    static func location(
        of sources: [DropSource], knowsServer: (ConnectionID) -> Bool
    ) async -> Location? {
        guard sources.count == 1, let source = sources.first else { return nil }
        switch source {
        case .location(let location):
            switch location.fileSystem {
            case .local: return location
            case .connection(let id): return knowsServer(id) ? location : nil
            case .archive: return nil
            }
        case .fileReference(let url):
            // `DropSource` escapes the equals sign, so that nobody looks on the disk too early.
            guard let url = URL(string: url.absoluteString.replacing("%3D", with: "=")) else { return nil }
            return await location(of: url)
        }
    }

    /// Off the main actor, because the path of a file reference is looked up on the disk.
    @concurrent nonisolated static func location(of url: URL) async -> Location? {
        guard url.isFileURL, let path = VFSPath(url) else { return nil }
        return Location(fileSystem: .local, path: path)
    }
}

/// Takes the drags behind a card. SwiftUI's drops know only public types, and an item of a server has none.
private struct SyncFolderDropArea: NSViewRepresentable {
    @Binding var isTargeted: Bool
    let drop: ([DropSource]) -> Void

    func makeNSView(context: Context) -> DropView {
        let view = DropView()
        view.registerForDraggedTypes([.init(DraggedLocation.pasteboardType), .fileURL])
        return view
    }

    func updateNSView(_ view: DropView, context: Context) {
        view.onTarget = { isTargeted = $0 }
        view.onDrop = drop
    }

    final class DropView: NSView {
        var onTarget: ((Bool) -> Void)?
        var onDrop: (([DropSource]) -> Void)?

        /// The card only takes the place of the folder, so nothing is moved or copied.
        private func operation(_ info: any NSDraggingInfo) -> NSDragOperation {
            let allowed = info.draggingSourceOperationMask
            return [NSDragOperation.link, .generic, .copy].first { allowed.contains($0) } ?? []
        }

        override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation {
            let operation = operation(info)
            onTarget?(!operation.isEmpty)
            return operation
        }

        override func draggingUpdated(_ info: any NSDraggingInfo) -> NSDragOperation { operation(info) }
        override func draggingExited(_ info: (any NSDraggingInfo)?) { onTarget?(false) }
        override func draggingEnded(_ info: any NSDraggingInfo) { onTarget?(false) }

        override func performDragOperation(_ info: any NSDraggingInfo) -> Bool {
            let sources = SystemPasteboard(info.draggingPasteboard).sources()
            guard sources.count == 1 else { return false }
            onDrop?(sources)
            return true
        }
    }
}
