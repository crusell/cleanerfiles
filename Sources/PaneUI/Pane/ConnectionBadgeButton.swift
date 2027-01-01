import AppCore
import AppKit
import EngineProtocol
import VFS

/// What the badge shows of a connection (design-spec.md sections 2.3 and 4.3). The colour is never the only signal.
struct ConnectionBadge: Equatable {
    let symbol: String
    let colour: NSColor
    let text: String
    let pulses: Bool

    /// `state` is nil when there is no session.
    init(_ state: ConnectionState?, differentiatesWithoutColour: Bool, reducesMotion: Bool) {
        let dot = "circle.fill"
        let (symbol, colour, text, pulses): (String, NSColor, String, Bool) =
            if let state {
                switch state.paneState {
                case nil: (dot, .systemGreen, String(localized: "pane.connection.connected", bundle: .module), false)
                case .connecting:
                    (dot, .systemOrange, String(localized: "pane.status.connecting", bundle: .module), true)
                case .reconnecting:
                    (dot, .systemOrange, String(localized: "pane.status.reconnecting", bundle: .module), true)
                case .offline, .error:
                    (
                        differentiatesWithoutColour ? "exclamationmark.circle.fill" : dot, .systemRed,
                        String(localized: "pane.status.offline", bundle: .module), false
                    )
                default:
                    (
                        "circle", .secondaryLabelColor,
                        String(localized: "pane.status.disconnected", bundle: .module), false
                    )
                }
            } else {
                (
                    "circle", .secondaryLabelColor, String(localized: "pane.status.notConnected", bundle: .module),
                    false
                )
            }
        self.symbol = symbol
        self.colour = colour
        self.text = text
        self.pulses = pulses && !reducesMotion
    }
}

/// The mark and the text of the connection at the end of the path bar. A button, for its menu.
final class ConnectionBadgeButton: NSButton {
    private static let markWidth: CGFloat = 14
    /// An image view, because only that has symbol effects.
    private let mark = Mark()
    private var shown: ConnectionBadge?

    init() {
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        font = .systemFont(ofSize: 11)
        // The title is drawn at the end, and leaves the start to the mark.
        alignment = .right
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.setAccessibilityElement(false)
        addSubview(mark)
        NSLayoutConstraint.activate([
            mark.leadingAnchor.constraint(equalTo: leadingAnchor),
            mark.widthAnchor.constraint(equalToConstant: 10),
            mark.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityIdentifier("pane.connection")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        size.width += Self.markWidth
        return size
    }

    /// `server` is the name of the connection, nil for one that is not known.
    func show(_ badge: ConnectionBadge, server: String?) {
        setAccessibilityLabel(
            server.map {
                String(
                    localized: "pane.connection.accessibility", defaultValue: "\($0), \(badge.text)", bundle: .module)
            } ?? badge.text)
        // Nothing else restarts the pulse.
        guard badge != shown else { return }
        shown = badge
        title = badge.text
        attributedTitle = NSAttributedString(
            string: badge.text,
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        alignment = .right
        mark.image = NSImage(systemSymbolName: badge.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .regular))
        mark.contentTintColor = badge.colour
        mark.removeAllSymbolEffects()
        if badge.pulses { mark.addSymbolEffect(.pulse, options: .repeating) }
        invalidateIntrinsicContentSize()
    }

    /// Takes no click, which is the button's.
    private final class Mark: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
