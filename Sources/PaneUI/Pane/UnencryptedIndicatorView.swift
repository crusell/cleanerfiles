import AppKit

/// Says in the path bar that everything on this connection travels in clear text (security.md section 7.4). It does
/// nothing when clicked, and nothing closes it.
@MainActor
final class UnencryptedIndicatorView: NSStackView {
    let label: NSTextField
    let symbol = NSImageView()

    init() {
        let text = String(localized: "pane.path.unencrypted", bundle: .module)
        let help = String(localized: "pane.path.unencrypted.help", bundle: .module)
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        symbol.image = NSImage(systemSymbolName: "lock.open", accessibilityDescription: nil)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        symbol.contentTintColor = .labelColor
        label.font = .systemFont(ofSize: 11)
        label.textColor = .labelColor
        spacing = 4
        for view in [symbol, label] {
            // A long path gives way, not this.
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            view.cell?.setAccessibilityElement(false)
            addArrangedSubview(view)
        }
        setHuggingPriority(.required, for: .horizontal)
        setClippingResistancePriority(.required, for: .horizontal)
        toolTip = help
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(text)
        setAccessibilityHelp(help)
        setAccessibilityIdentifier("pane.path.unencrypted")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}
