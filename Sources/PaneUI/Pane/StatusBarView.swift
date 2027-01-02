import AppCore
import AppKit

/// The line below the file view (design-spec.md section 2.3).
@MainActor
final class StatusBarView: NSView {
    private let locale: Locale
    let label = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()

    var summary = PaneSummary() {
        didSet {
            if summary != oldValue { show() }
        }
    }

    var edits = PaneEdits() {
        didSet {
            if edits != oldValue { show() }
        }
    }

    /// In place of the summary while a drag is over the pane.
    var drop: DropFeedback? {
        didSet {
            if drop != oldValue { show() }
        }
    }

    init(locale: Locale = .current) {
        self.locale = locale
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        // A long line must not widen the pane.
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityIdentifier("pane.status")
        label.setAccessibilityLabel(String(localized: "pane.status.label", bundle: .module))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.setAccessibilityIdentifier("pane.status.spinner")
        spinner.setAccessibilityLabel(String(localized: "pane.status.busy", bundle: .module))

        let line = NSStackView(views: [spinner, label])
        line.spacing = 4
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            line.centerXAnchor.constraint(equalTo: centerXAnchor),
            line.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            line.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
        ])
        show()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func show() {
        label.stringValue = drop?.text(locale: locale) ?? statusText(summary, edits: edits, locale: locale)
        let isBusy =
            switch summary.state {
            case .loading, .loadingMore, .refreshing, .waitingForService: true
            default: false
            }
        spinner.isHidden = !isBusy
        if isBusy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }
}
