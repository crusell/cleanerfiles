import AppKit

/// Says in the path bar something that holds for the whole connection: that everything travels in clear text
/// (security.md section 7.4), or that legacy SCP limits it (protocols.md section 5). It does nothing when clicked, and
/// nothing closes it.
@MainActor
final class PathIndicatorView: NSStackView {
    enum Kind {
        case unencrypted, limited

        /// The symbol, the text and the help tag. The keys of the catalog are literals, so that it finds them.
        fileprivate var parts: (symbol: String, text: String, help: String) {
            switch self {
            case .unencrypted:
                (
                    "lock.open", String(localized: "pane.path.unencrypted", bundle: .module),
                    String(localized: "pane.path.unencrypted.help", bundle: .module)
                )
            case .limited:
                (
                    "info.circle", String(localized: "pane.path.limited", bundle: .module),
                    String(localized: "pane.path.limited.help", bundle: .module)
                )
            }
        }
    }

    let label: NSTextField
    let symbol = NSImageView()

    init(_ kind: Kind) {
        let (symbolName, text, help) = kind.parts
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        symbol.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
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
        setAccessibilityIdentifier("pane.path.\(kind)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}
