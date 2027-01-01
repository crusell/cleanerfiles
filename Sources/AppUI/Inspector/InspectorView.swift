import AppCore
import AppKit
import LocalFS
import PaneUI
import SwiftUI
import VFS

/// The details of the selection in the active pane (design-spec.md section 2.4).
struct InspectorView: View {
    let inspector: InspectorModel

    var body: some View {
        switch inspector.content {
        case .item(let item) where item.entry != nil || inspector.isConnected:
            Form {
                InspectorHeading(item: item)
                general(item)
                permissions(of: item.entry?.permissions)
                footnote
            }
            .formStyle(.grouped)
            .id(item.location)
        case .several(let summary):
            Form {
                Section {
                    Text("inspector.several \(summary.count)", bundle: .module).font(.headline)
                    SizeRow(inspector: inspector)
                    LockedRow(inspector: inspector)
                }
                permissions(of: nil)
                footnote
            }
            .formStyle(.grouped)
        case nil where inspector.isSummarising: Color.clear
        case .item, nil:
            ContentUnavailableView {
                Text("inspector.empty", bundle: .module).font(.title3).foregroundStyle(.secondary)
            }
        }
    }

    private func general(_ item: InspectorItem) -> some View {
        Section(String(localized: "inspector.general", bundle: .module)) {
            if let entry = item.entry {
                row("inspector.kind", InspectorTexts.kind(of: entry))
                SizeRow(inspector: inspector)
                row("inspector.where", InspectorTexts.place(of: item))
                row("inspector.created", InspectorTexts.list.text(for: .created, of: entry))
                row("inspector.modified", InspectorTexts.list.text(for: .modified, of: entry))
            } else if let error = inspector.detailsError {
                row("inspector.kind", InspectorTexts.missing).help(InspectorTexts.reason(error))
            } else {
                ProgressView().controlSize(.small)
            }
            TagsRow(inspector: inspector, isLocal: item.location.fileSystem == .local)
            LockedRow(inspector: inspector)
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent {
            Text(value).textSelection(.enabled)
        } label: {
            Text(label, bundle: .module)
        }
    }

    /// Nothing for a place that has none. `entry` has the names, which several items do not share.
    @ViewBuilder private func permissions(of entry: POSIXPermissions?) -> some View {
        if let mode = inspector.mode {
            Section(String(localized: "inspector.permissions", bundle: .module)) {
                ForEach(InspectorAccess.Who.allCases, id: \.self) { who in
                    Picker(
                        InspectorTexts.label(who, entry),
                        selection: Binding(
                            get: { InspectorAccess(mode, for: who) }, set: { inspector.setAccess($0, for: who) })
                    ) {
                        ForEach(InspectorAccess.allCases, id: \.self) { Text(InspectorTexts.text($0)) }
                    }
                }
                .disabled(!inspector.canChange(.permissions))
                row("inspector.octal", InspectorTexts.octal(mode))
                ChangeRow(inspector: inspector, field: .permissions)
            }
        } else if case .several(let summary) = inspector.content, summary.hasPermissions {
            Section(String(localized: "inspector.permissions", bundle: .module)) {
                Text("inspector.permissions.mixed", bundle: .module).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var footnote: some View {
        if !inspector.isConnected {
            Section {
                Text(InspectorTexts.offline(since: inspector.readAt)).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// The picture and the name.
private struct InspectorHeading: View {
    private static let size: CGFloat = 64

    let item: InspectorItem
    @State private var thumbnail: NSImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        Section {
            HStack(spacing: 10) {
                if let entry = item.entry {
                    Image(nsImage: thumbnail ?? InspectorTexts.icon(of: entry))
                        .resizable().scaledToFit().frame(width: Self.size, height: Self.size)
                        .accessibilityHidden(true)
                }
                Text(InspectorTexts.name(of: item)).font(.headline).lineLimit(3).textSelection(.enabled)
            }
        }
        .task(id: item.entry?.modified) {
            // For the picture of a file that is only in iCloud the system would download it.
            guard item.location.fileSystem == .local, let entry = item.entry, entry.kind == .file,
                entry.backendSpecific["isDataless"] != "1",
                let url = fileURL(item.location.path)
            else { return }
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let drawing = LocalIcons.Drawing(
                size: Self.size, scale: scale, appearance: NSApplication.shared.effectiveAppearance.name)
            let image = await LocalIcons.quickLookThumbnail(url, drawing)
            if !Task.isCancelled { thumbnail = image }
        }
    }
}

/// The size, and for folders the link that has it calculated.
private struct SizeRow: View {
    let inspector: InspectorModel

    var body: some View {
        // Once, because thousands of folders can be selected.
        let size = inspector.size
        LabeledContent {
            HStack(spacing: 6) {
                if let size, size.isCalculating { ProgressView().controlSize(.small) }
                if let text = size.flatMap(InspectorTexts.size) {
                    Text(text).textSelection(.enabled)
                } else if size?.canCalculate != true, size?.isCalculating != true {
                    Text(InspectorTexts.missing)
                }
                if let size, size.canCalculate {
                    Button(String(localized: "inspector.calculate", bundle: .module), action: inspector.calculateSize)
                        .buttonStyle(.link)
                        .help(size.error.map(InspectorTexts.reason) ?? "")
                }
            }
        } label: {
            Text("inspector.size", bundle: .module)
        }
        if let error = size?.error { InspectorProblem(text: InspectorTexts.reason(error)) }
    }
}

private struct TagsRow: View {
    let inspector: InspectorModel
    let isLocal: Bool
    @State private var text = ""
    @FocusState private var hasFocus: Bool

    var body: some View {
        if isLocal {
            if let tags = inspector.tags {
                TextField(String(localized: "inspector.tags", bundle: .module), text: $text)
                    .help(Text("inspector.tags.help", bundle: .module))
                    .focused($hasFocus)
                    .disabled(!inspector.canChange(.tags))
                    .onSubmit {
                        let new = InspectorTexts.tags(from: text)
                        if new != tags { inspector.setTags(new) }
                        text = InspectorTexts.text(tags: new)
                    }
                    .onChange(of: tags, initial: true) { if !hasFocus { text = InspectorTexts.text(tags: $1) } }
                    // What was typed without Return is dropped, so that it never goes to another item.
                    .onChange(of: hasFocus) { if !$1 { text = InspectorTexts.text(tags: inspector.tags ?? []) } }
            } else if let error = inspector.detailsError {
                LabeledContent(String(localized: "inspector.tags", bundle: .module), value: InspectorTexts.missing)
                    .help(InspectorTexts.reason(error))
            }
            ChangeRow(inspector: inspector, field: .tags)
        }
    }
}

private struct LockedRow: View {
    let inspector: InspectorModel

    var body: some View {
        if inspector.canLock {
            // Two that differ show the mixed state.
            let values = inspector.isLocked.map { [$0] } ?? [true, false]
            Toggle(
                String(localized: "inspector.locked", bundle: .module),
                sources: values.map { value in Binding(get: { value }, set: { inspector.setLocked($0) }) },
                isOn: \.self
            )
            .toggleStyle(.checkbox)
            .disabled(!inspector.canChange(.locked))
            ChangeRow(inspector: inspector, field: .locked)
        }
    }
}

/// The progress of a change, or why it failed, under the control.
private struct ChangeRow: View {
    let inspector: InspectorModel
    let field: InspectorField

    var body: some View {
        if inspector.isChanging(field) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("inspector.changing", bundle: .module).font(.footnote).foregroundStyle(.secondary)
            }
        } else if let failure = inspector.failure(field) {
            InspectorProblem(text: InspectorTexts.reason(failure.error))
        }
    }
}

private struct InspectorProblem: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.red)
    }
}

/// What the inspector says of its values.
@MainActor
enum InspectorTexts {
    static let list = ListText()
    private static let icons = TypeIcons()
    private static var kinds = KindText()

    static var missing: String { String(localized: "inspector.missing", bundle: .module) }

    static func kind(of entry: Entry) -> String { kinds.text(for: entry) }

    static func icon(of entry: Entry) -> NSImage { icons.icon(for: kinds.type(for: entry)) }

    static func name(of item: InspectorItem) -> String {
        VisibleName.isolated(item.location.path.components.last?.display ?? "/")
    }

    /// The folder that it is in.
    static func place(of item: InspectorItem) -> String {
        VisibleName.isolated((item.location.path.parent ?? .root).typed)
    }

    static func octal(_ mode: UInt16) -> String {
        let text = String(mode & 0o7777, radix: 8)
        return String(repeating: "0", count: max(0, 3 - text.count)) + text
    }

    static func text(_ access: InspectorAccess) -> String {
        switch access {
        case .readAndWrite: String(localized: "inspector.access.readAndWrite", bundle: .module)
        case .readOnly: String(localized: "inspector.access.readOnly", bundle: .module)
        case .writeOnly: String(localized: "inspector.access.writeOnly", bundle: .module)
        case .none: String(localized: "inspector.access.none", bundle: .module)
        }
    }

    static func label(_ who: InspectorAccess.Who, _ permissions: POSIXPermissions?) -> String {
        switch who {
        case .owner:
            permissions?.owner.map {
                String(localized: "inspector.owner \(VisibleName.isolated($0))", bundle: .module)
            } ?? String(localized: "inspector.owner", bundle: .module)
        case .group:
            permissions?.group.map {
                String(localized: "inspector.group \(VisibleName.isolated($0))", bundle: .module)
            } ?? String(localized: "inspector.group", bundle: .module)
        case .everyone: String(localized: "inspector.everyone", bundle: .module)
        }
    }

    /// nil when nothing is known yet.
    static func size(_ size: InspectorSize) -> String? {
        guard let bytes = size.bytes else { return nil }
        var text = Int64(clamping: bytes).formatted(.byteCount(style: .file))
        if let items = size.items { text = String(localized: "inspector.size.items \(text) \(items)", bundle: .module) }
        return size.isAtLeast ? String(localized: "inspector.size.atLeast \(text)", bundle: .module) : text
    }

    static func offline(since date: Date?) -> String {
        guard let date else { return String(localized: "inspector.offline", bundle: .module) }
        let time = date.formatted(date: .omitted, time: .shortened)
        return String(localized: "inspector.offline \(time)", bundle: .module)
    }

    static func reason(_ error: VFSError?) -> String {
        error?.transferReason ?? String(localized: "inspector.failed", bundle: .module)
    }

    /// The Finder has no tag with a comma in its name either.
    static func text(tags: [String]) -> String { tags.joined(separator: ", ") }

    static func tags(from text: String) -> [String] {
        var seen: Set<String> = []
        return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
