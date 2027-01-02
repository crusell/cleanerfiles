import AppCore
import ConnectionStore
import PaneUI
import SwiftUI
import UniformTypeIdentifiers
import VFS

/// What the user has collected and not started, above the queue (design-spec.md section 12.2). Hidden while it is empty.
struct PreparedSection: View {
    typealias Group = PreparedTransfersModel.Group

    @Bindable var prepared: PreparedTransfersModel
    let start: () -> Void
    /// The one that it is in, for the Lists menu.
    var window: WindowModel?
    var onFocusChange: (Bool) -> Void = { _ in }

    @FocusState private var listHasFocus
    @State private var selection: Set<PreparedTransfer> = []
    /// The group that gets another destination. Set while the user chooses one.
    @State private var changing: Group.ID?

    var body: some View {
        if !prepared.entries.isEmpty {
            let groups = prepared.groups
            VStack(spacing: 0) {
                header
                Divider()
                List(selection: $selection) {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.entries, id: \.self) { entry in
                                PreparedRow(
                                    entry: entry, server: server(of: entry.source), reason: prepared.reasons[entry])
                            }
                        } header: {
                            title(of: group)
                        }
                    }
                }
                .listStyle(.inset)
                .focused($listHasFocus)
                .onChange(of: listHasFocus) { onFocusChange(listHasFocus) }
                .onDisappear { onFocusChange(false) }
                // No file is touched, so there is no question.
                .onDeleteCommand { prepared.remove(selection) }
                .frame(maxHeight: Self.listHeight(groups))
                Divider()
            }
            .layoutPriority(1)
            .fileImporter(
                isPresented: Binding(get: { changing != nil }, set: { if !$0 { changing = nil } }),
                allowedContentTypes: [.folder]
            ) { [changing] result in
                guard let changing, let url = try? result.get(), let path = VFSPath(url) else { return }
                prepared.setDestination(Location(fileSystem: .local, path: path), of: changing)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("prepared.title", bundle: .module).font(.headline)
            Text(prepared.entries.count, format: .number).foregroundStyle(.secondary).monospacedDigit()
            Spacer(minLength: 0)
            Picker(selection: $prepared.policy) {
                ForEach(PreparedTransfers.Policy.allCases, id: \.self) { Text(Self.title(of: $0)).tag($0) }
            } label: {
                Text("prepared.policy", bundle: .module)
            }
            .fixedSize()
            .disabled(prepared.isStarting)
            if let window { TransferListsMenu(window: window) }
            // Return belongs to the panes and to the table below, so it is not the key of this button.
            Button(Self.go, action: start).buttonStyle(.borderedProminent).disabled(prepared.isStarting)
        }
        .controlSize(.small)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    private func title(of group: Group) -> some View {
        HStack(spacing: 6) {
            Picker(
                selection: Binding(
                    get: { group.id.operation }, set: { prepared.setOperation($0, of: group.id) })
            ) {
                ForEach(PreparedTransfer.Operation.allCases, id: \.self) { Text(Self.title(of: $0)).tag($0) }
            } label: {
                Text("prepared.operation", bundle: .module)
            }
            .labelsHidden()
            .fixedSize()
            Text(Self.destination(of: group.id, server: server(of: group.id.destination))).truncationMode(.middle)
            Spacer(minLength: 0)
            Button(String(localized: "prepared.changeDestination", bundle: .module)) { changing = group.id }
        }
        .controlSize(.small)
        .lineLimit(1)
        .disabled(prepared.isStarting)
    }

    /// Everything, if that leaves room for the queue in a panel of the default height.
    static func listHeight(_ groups: [Group]) -> CGFloat {
        min(CGFloat(groups.count) * 32 + CGFloat(groups.reduce(0) { $0 + $1.entries.count }) * 24 + 12, 120)
    }

    // MARK: - Texts

    static var go: String { String(localized: "prepared.go", bundle: .module) }

    static func count(_ count: Int) -> String { String(localized: "prepared.count \(count)", bundle: .module) }

    static func destination(of group: Group.ID, server: String?) -> String {
        String(localized: "prepared.to \(place(group.destination.path, server: server))", bundle: .module)
    }

    /// nil for a folder on this Mac, and for a connection that was deleted.
    private func server(of location: Location) -> String? {
        location.fileSystem.connectionID.flatMap { window?.remote?.connection($0)?.name }
    }

    static func place(_ path: VFSPath, server: String?) -> String {
        let path = VisibleName.isolated(path.typed)
        guard let server else { return path }
        return String(localized: "prepared.place \(path) \(VisibleName.isolated(server))", bundle: .module)
    }

    static func title(of operation: PreparedTransfer.Operation) -> String {
        switch operation {
        case .copy: String(localized: "prepared.operation.copy", bundle: .module)
        case .move: String(localized: "prepared.operation.move", bundle: .module)
        }
    }

    static func title(of policy: PreparedTransfers.Policy) -> String {
        switch policy {
        case .ask: String(localized: "prepared.policy.ask", bundle: .module)
        case .skip: String(localized: "prepared.policy.skip", bundle: .module)
        case .overwrite: String(localized: "prepared.policy.replace", bundle: .module)
        case .overwriteIfNewer: String(localized: "prepared.policy.replaceIfNewer", bundle: .module)
        case .keepBoth: String(localized: "prepared.policy.keepBoth", bundle: .module)
        }
    }

    static func text(of reason: PreparedTransfersModel.Reason) -> String {
        switch reason {
        case .sourceIsMissing: String(localized: "prepared.reason.source", bundle: .module)
        case .destinationIsMissing: String(localized: "prepared.reason.destination", bundle: .module)
        case .connectionWasDeleted: String(localized: "prepared.reason.connection", bundle: .module)
        case .notConnected: CommandState.DisabledReason.notConnected.text
        case .needsOneVolume: String(localized: "fileCommand.move.title", bundle: .module)
        case .nameIsTaken: String(localized: "prepared.reason.name", bundle: .module)
        case .waitsForAnother: String(localized: "prepared.reason.waits", bundle: .module)
        case .notAccepted(let error):
            error.transferReason ?? String(localized: "prepared.reason.notAccepted", bundle: .module)
        }
    }
}

private struct PreparedRow: View {
    let entry: PreparedTransfer
    /// Where the item is, if not on this Mac.
    let server: String?
    let reason: PreparedTransfersModel.Reason?

    var body: some View {
        HStack(spacing: 8) {
            Text(VisibleName.isolated(entry.source.path.name)).truncationMode(.middle)
            Text(PreparedSection.place(entry.source.path.parent ?? .root, server: server)).foregroundStyle(.secondary)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let reason {
                Label(PreparedSection.text(of: reason), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .layoutPriority(1)
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// In the popover of the toolbar item.
struct PreparedSummary: View {
    let prepared: PreparedTransfersModel
    let start: () -> Void

    var body: some View {
        if !prepared.entries.isEmpty {
            HStack {
                Text(PreparedSection.count(prepared.entries.count))
                Spacer(minLength: 8)
                Button(PreparedSection.go, action: start).disabled(prepared.isStarting)
            }
            Divider()
        }
    }
}

extension TransfersBanner {
    init(_ problem: PreparedTransfersModel.Problem) {
        switch problem {
        case .damaged(let name):
            title = String(localized: "prepared.problem.damaged.title", bundle: .module)
            text = String(localized: "prepared.problem.damaged.text", bundle: .module)
            detail = String(localized: "prepared.problem.damaged.detail \(name)", bundle: .module)
        case .newerVersion:
            title = String(localized: "prepared.problem.notRead.title", bundle: .module)
            text = String(localized: "prepared.problem.newer.text", bundle: .module)
            detail = Self.file
        case .notRead:
            title = String(localized: "prepared.problem.notRead.title", bundle: .module)
            text = String(localized: "prepared.problem.notRead.text", bundle: .module)
            detail = Self.file
        case .notSaved:
            title = String(localized: "prepared.problem.notSaved.title", bundle: .module)
            text = String(localized: "prepared.problem.notSaved.text", bundle: .module)
            detail = Self.file
        }
        actions = [.dismiss]
    }

    private static var file: String { String(localized: "prepared.problem.file", bundle: .module) }
}
