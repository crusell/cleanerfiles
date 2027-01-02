import AppCore
import SwiftUI

/// The field and the results of the command palette (design-spec.md section 19.2).
struct PaletteView: View {
    @Bindable var model: PaletteModel
    let onHeight: (CGFloat) -> Void
    @FocusState private var hasFocus: Bool

    var body: some View {
        VStack(spacing: 0) {
            field
            Divider()
            results.padding(8)
            Divider()
            footer
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .onAppear { hasFocus = true }
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(String(localized: "palette.prompt", bundle: .module), text: $model.text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($hasFocus)
                .overlay(alignment: .leading) { completion }
            if model.pathState == .loading {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(String(localized: "palette.loading", bundle: .module))
            }
        }
        .font(.title2)
        .padding(.horizontal, 18)
        .frame(height: 52)
    }

    @ViewBuilder private var completion: some View {
        if let completion = model.completion, !completion.isEmpty {
            HStack(spacing: 0) {
                Text(verbatim: model.text).hidden()
                Text(verbatim: VisibleName.isolated(completion)).foregroundStyle(.tertiary)
            }
            .lineLimit(1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var results: some View {
        let groups = model.groups
        if let message {
            PaletteMessage(title: message.title, hint: message.hint)
        } else if !groups.isEmpty {
            let selected = model.selected?.id
            VStack(alignment: .leading, spacing: 0) {
                ForEach(groups) { group in
                    Text(Self.title(of: group.id))
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.items) { item in
                        PaletteRow(item: item, isSelected: item.id == selected) { model.run(item) }
                    }
                }
            }
        }
    }

    /// What stands where the results would be.
    private var message: (title: String, hint: String?)? {
        switch model.pathState {
        case .offline(let server):
            return (String(localized: "palette.offline \(VisibleName.isolated(server))", bundle: .module), nil)
        case .failed: return (String(localized: "palette.failed", bundle: .module), nil)
        case .loading: return nil
        case .ready:
            guard model.groups.isEmpty, !model.text.isEmpty else { return nil }
            return (
                String(localized: "palette.noMatches", bundle: .module),
                model.isPath ? nil : String(localized: "palette.noMatches.hint", bundle: .module)
            )
        }
    }

    private var footer: some View {
        HStack(spacing: 16) {
            Text("palette.footer.run", bundle: .module)
            Text("palette.footer.runInOtherPane", bundle: .module)
            Text("palette.footer.close", bundle: .module)
            Spacer()
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 18).padding(.vertical, 8)
    }

    static func title(of kind: PaletteModel.Group.Kind) -> String {
        switch kind {
        case .recentCommands: String(localized: "palette.group.recentCommands", bundle: .module)
        case .commands: String(localized: "palette.group.commands", bundle: .module)
        case .servers: String(localized: "palette.group.servers", bundle: .module)
        case .recentFolders: String(localized: "palette.group.recentFolders", bundle: .module)
        case .folders, .paths: String(localized: "palette.group.folders", bundle: .module)
        }
    }
}

private struct PaletteMessage: View {
    let title: String
    let hint: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(.secondary)
            if let hint { Text(hint).font(.callout).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PaletteRow: View {
    let item: PaletteModel.Item
    let isSelected: Bool
    let run: () -> Void

    var body: some View {
        Button(action: run) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 18)
                Text(verbatim: Self.title(of: item)).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 12)
                if let trailing = Self.trailing(of: item) {
                    Text(verbatim: trailing).font(.callout).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                }
            }
            .opacity(item.state.isEnabled ? 1 : 0.5)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .contentShape(.rect)
            .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(isSelected ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.label(of: item))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var symbol: String {
        switch item.id {
        case .favourite, .command(.go): "folder"
        case .command(.connect): "server.rack"
        case .command: item.state.isChecked ? "checkmark" : "command"
        }
    }

    static func title(of item: PaletteModel.Item) -> String {
        switch item.id {
        // A name of a disk or a server can hold characters that reorder the row.
        case .favourite, .command(.go), .command(.connect): VisibleName.isolated(item.title)
        case .command: item.title
        }
    }

    /// The reason comes before the shortcut, which does nothing now.
    static func trailing(of item: PaletteModel.Item) -> String? {
        item.state.disabledReason?.text ?? item.chord?.symbols ?? item.detail.map { VisibleName.isolated($0) }
    }

    static func label(of item: PaletteModel.Item) -> String {
        [title(of: item), trailing(of: item)].compactMap(\.self).joined(separator: ", ")
    }
}
