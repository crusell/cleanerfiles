import AppKit

/// What goes on with an item, in the cells of the list and the items of the icon view (ui.md section 2.5, design-spec.md
/// section 16.1).
package enum ItemAccessory: Equatable {
    case renaming
    /// Open in an editor.
    case editing
    /// The same, while the file is on its way to the Mac or to the server.
    case editTransfer
    /// The same, with changes that were not uploaded.
    case editProblem

    /// What VoiceOver reads for the item.
    func spoken(_ name: String) -> String {
        switch self {
        case .renaming: String(localized: "rename.busy", defaultValue: "\(name), Renaming", bundle: .module)
        case .editing: String(localized: "edit.editing", defaultValue: "\(name), Editing", bundle: .module)
        case .editTransfer:
            String(localized: "edit.transfer", defaultValue: "\(name), Editing, transferring", bundle: .module)
        case .editProblem:
            String(localized: "edit.problem", defaultValue: "\(name), Editing, changes not uploaded", bundle: .module)
        }
    }
}

/// The view that it is in speaks for it.
@MainActor
struct ShownAccessory {
    static let size: CGFloat = 16

    let accessory: ItemAccessory
    let view: NSView

    /// Makes or removes it when that has changed.
    static func update(
        _ shown: inout ShownAccessory?, to accessory: ItemAccessory?, reducesMotion: @autoclosure () -> Bool,
        in parent: NSView
    ) {
        guard accessory != shown?.accessory else { return }
        shown?.view.removeFromSuperview()
        shown = accessory.map { ShownAccessory($0, reducesMotion: reducesMotion()) }
        if let shown { parent.addSubview(shown.view) }
    }

    /// With Reduce Motion a still symbol instead of the spinner.
    private init(_ accessory: ItemAccessory, reducesMotion: Bool) {
        self.accessory = accessory
        view =
            switch accessory {
            case .editing: Self.symbol("pencil", .secondaryLabelColor)
            case .editProblem: Self.symbol("exclamationmark.triangle.fill", .systemRed)
            case .renaming, .editTransfer: reducesMotion ? Self.symbol("hourglass", nil) : Self.spinner()
            }
        view.setAccessibilityElement(false)
    }

    private static func symbol(_ name: String, _ colour: NSColor?) -> NSView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.contentTintColor = colour
        return view
    }

    private static func spinner() -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.startAnimation(nil)
        return spinner
    }
}
