import AppCore
import AppKit
import PaneUI
import SwiftUI

/// The search field of the toolbar (design-spec.md section 2.1). In a narrow window it is a button until it is used.
struct ToolbarSearchField: View {
    let model: SearchFieldModel
    let window: WindowModel

    @State private var hasFocus = false

    var body: some View {
        // Without room for the sidebar there is none for the field either.
        let isCollapsed = Self.isCollapsed(
            hasRoom: window.hasRoomForSidebar, hasFocus: hasFocus, text: model.text)
        let state = model.state
        HStack(spacing: 0) {
            // Always there, or ⌘F would have nothing to give the focus to.
            Field(model: model, window: window, text: model.text, state: state) { hasFocus = $0 }
                .frame(width: isCollapsed ? 0 : 200)
                .opacity(isCollapsed ? 0 : 1)
                .accessibilityHidden(isCollapsed)
            if isCollapsed {
                Button {
                    window.perform(.find)
                } label: {
                    Label(String(localized: "toolbar.search", bundle: .module), systemImage: "magnifyingglass")
                }
                .help(Self.help(for: state))
                .disabled(!state.isEnabled)
                .accessibilityIdentifier("toolbar.search.button")
            }
        }
    }

    static func isCollapsed(hasRoom: Bool, hasFocus: Bool, text: String) -> Bool {
        !hasRoom && !hasFocus && text.isEmpty
    }

    static func help(for state: CommandState) -> String {
        state.disabledReason == .searchIsLocalOnly
            ? String(localized: "search.help.localOnly", bundle: .module) : Command.find.title
    }

    struct Field: NSViewRepresentable {
        let model: SearchFieldModel
        let window: WindowModel
        /// Read by the view around this one, so that a change of them updates the field.
        var text = ""
        var state = CommandState.enabled
        var onFocus: (Bool) -> Void = { _ in }

        func makeCoordinator() -> FocusObserver { FocusObserver() }

        func makeNSView(context: Context) -> SearchField {
            let field = makeField()
            context.coordinator.follow(field)
            return field
        }

        func updateNSView(_ field: SearchField, context: Context) {
            context.coordinator.onFocus = onFocus
            update(field)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: SearchField, context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: nsView.intrinsicContentSize.height)
        }

        @MainActor func makeField() -> SearchField {
            let field = SearchField(
                placeholder: String(localized: "toolbar.search", bundle: .module), identifier: "toolbar.search")
            field.onText = { [model] in model.type($0) }
            field.onSubmit = { [model] in model.submit() }
            field.onCancel = { [model] in model.cancel() }
            field.onMoveDown = { [model] in model.moveDown() }
            model.views.add(field)
            window.onFind = { [weak model] in
                // Not the field of the customisation sheet, nor one that has been taken out of the toolbar.
                let fields = model?.views.allObjects.compactMap { $0 as? SearchField } ?? []
                guard let field = fields.first(where: { $0.window?.isSheet == false }) else { return false }
                // Also selects the text.
                field.selectText(nil)
                return true
            }
            return field
        }

        @MainActor func update(_ field: SearchField) {
            // The values of the model, not those of the view, which a test leaves at their defaults.
            let state = model.state
            field.show(model.text)
            field.isEnabled = state.isEnabled
            field.toolTip = ToolbarSearchField.help(for: state)
        }
    }

    /// Says when the field gets and loses the focus. Its delegate is the field itself, and editing does not begin
    /// before the first key.
    @MainActor final class FocusObserver: NSObject {
        var onFocus: (Bool) -> Void = { _ in }
        private weak var field: NSSearchField?
        private var hadFocus = false

        func follow(_ field: NSSearchField) {
            self.field = field
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidUpdate), name: NSWindow.didUpdateNotification, object: nil)
        }

        @objc private func windowDidUpdate(_ notification: Notification) {
            guard let field, notification.object as? NSWindow === field.window else { return }
            let hasFocus = field.currentEditor() != nil
            guard hasFocus != hadFocus else { return }
            hadFocus = hasFocus
            onFocus(hasFocus)
        }
    }
}
