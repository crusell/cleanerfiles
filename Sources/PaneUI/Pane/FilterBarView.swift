import AppKit

/// The field of Filter in Pane, between the path bar and the file view (ui.md sections 3.4 and 5).
final class FilterBarView: NSView {
    let field = SearchField(
        placeholder: String(localized: "pane.filter.placeholder", bundle: .module), identifier: "pane.filter")

    init() {
        super.init(frame: .zero)
        field.translatesAutoresizingMaskIntoConstraints = false
        // The bar is taken out of the stack while it is hidden, so it has no width of its own to widen the pane with.
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        field.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        addSubview(field)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}
