import AppKit

/// Makes its label only when VoiceOver asks: the progress changes it ten times a second.
final class TransferRowView: NSTableRowView {
    var label: ((TransferRowView) -> String?)?

    override func accessibilityLabel() -> String? { label?(self) }
}

/// Looking it up costs much of what drawing a short text does.
@MainActor private let detailFont = NSFont.monospacedDigitSystemFont(
    ofSize: NSFont.smallSystemFontSize, weight: .regular)

/// The colour comes from the context, so that one line does for all colours.
@MainActor private func makeLine(_ text: String, _ font: NSFont) -> CTLine {
    CTLineCreateWithAttributedString(
        NSAttributedString(
            string: text,
            attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
            ]))
}

@MainActor private var ellipses: [NSFont: CTLine] = [:]

/// One line in the middle of `rect`, truncated in the middle. Drawn with Core Text, which was quicker here than the string
/// drawing of AppKit: a running transfer pays that ten times a second for every cell.
@MainActor private func drawLine(_ text: String, font: NSFont, color: NSColor, in rect: NSRect, isTrailing: Bool) {
    guard !text.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
    var shown = makeLine(text, font)
    var width = CTLineGetTypographicBounds(shown, nil, nil, nil)
    if width > rect.width {
        let ellipsis = ellipses[font] ?? makeLine("…", font)
        ellipses[font] = ellipsis
        if let cut = CTLineCreateTruncatedLine(shown, rect.width, .middle, ellipsis) {
            shown = cut
            width = CTLineGetTypographicBounds(cut, nil, nil, nil)
        }
    }
    context.setFillColor(color.cgColor)
    context.textMatrix = .identity
    context.textPosition = CGPoint(
        x: isTrailing ? rect.maxX - width : rect.minX, y: rect.midY - font.lineHeight / 2 - font.descender)
    CTLineDraw(shown, context)
}

/// One line of text that the cell draws itself, the variant of spike S14 that is fast enough (ADR 0003).
class TransferTextCell: NSTableCellView {
    struct Content: Equatable {
        var text = ""
        var tone = TransferRowContent.Tone.secondary
        var isName = false
        var isBold = false
        var isTrailing = false
    }

    private(set) var content = Content()

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if backgroundStyle != oldValue { needsDisplay = true }
        }
    }

    /// Redraws only when something differs.
    func show(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let size = NSFont.systemFontSize
        let font: NSFont =
            content.isName
            ? content.isBold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
            : detailFont
        let color: NSColor =
            if backgroundStyle == .emphasized {
                .alternateSelectedControlTextColor
            } else {
                switch content.tone {
                case .warning: .systemOrange
                case .failure: .systemRed
                case .secondary: content.isName ? .labelColor : .secondaryLabelColor
                }
            }
        drawLine(content.text, font: font, color: color, in: bounds, isTrailing: content.isTrailing)
    }

    override func isAccessibilityElement() -> Bool { !content.text.isEmpty }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { content.text }
}

/// The disclosure button of a job and the name; the name of an item stands further in.
final class TransferNameCell: NSTableCellView {
    private static let buttonWidth: CGFloat = 16
    private static let indent: CGFloat = 14

    let disclosure = NSButton()
    let name = TransferTextCell()
    var onToggle: (() -> Void)?
    private var isItem = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.bezelStyle = .disclosure
        disclosure.title = ""
        disclosure.target = self
        disclosure.action = #selector(toggle)
        disclosure.refusesFirstResponder = true
        addSubview(disclosure)
        addSubview(name)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { name.backgroundStyle = backgroundStyle }
    }

    /// `expanded` is nil for an item, which has nothing to disclose.
    func show(_ content: TransferTextCell.Content, expanded: Bool?, disclosureLabel: @autoclosure () -> String) {
        if content.text != name.content.text { disclosure.setAccessibilityLabel(disclosureLabel()) }
        name.show(content)
        disclosure.isHidden = expanded == nil
        disclosure.state = expanded == true ? .on : .off
        if isItem != (expanded == nil) {
            isItem = expanded == nil
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        disclosure.frame = NSRect(
            x: 0, y: (bounds.height - Self.buttonWidth) / 2, width: Self.buttonWidth, height: Self.buttonWidth)
        let start = Self.buttonWidth + 2 + (isItem ? Self.indent : 0)
        name.frame = NSRect(x: start, y: 0, width: max(0, bounds.width - start), height: bounds.height)
    }

    @objc private func toggle() { onToggle?() }
}

/// The symbol of the operation of a job, or of the kind of an item.
final class TransferIconCell: NSTableCellView {
    private let image = NSImageView()
    private var shown: (symbol: String, label: String)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        image.contentTintColor = .secondaryLabelColor
        image.frame = bounds
        image.autoresizingMask = [.width, .height]
        addSubview(image)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            image.contentTintColor =
                backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        }
    }

    func show(symbol: String, label: String) {
        if let shown, shown == (symbol, label) { return }
        shown = (symbol, label)
        image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    }
}

/// The bar and the percentage.
final class TransferProgressCell: NSTableCellView {
    private static let percentWidth: CGFloat = 40
    private static let barHeight: CGFloat = 4

    private(set) var bar = TransferRowContent.Bar.hidden
    private(set) var percent = ""
    private var spinner: NSProgressIndicator?
    var name = ""

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if backgroundStyle != oldValue { needsDisplay = true }
        }
    }

    /// `fades` cross-fades from what was drawn before.
    func show(_ bar: TransferRowContent.Bar, percent: String, animates: Bool, fades: Bool = false) {
        guard bar != self.bar || percent != self.percent else { return }
        if fades { layer?.add(CATransition(), forKey: "fade") }
        let before = look
        self.bar = bar
        self.percent = percent
        if bar == .indeterminate {
            let spinner = self.spinner ?? makeSpinner()
            spinner.isHidden = false
            if animates { spinner.startAnimation(nil) }
        } else if let spinner, !spinner.isHidden {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
        // Much of the progress of a large file moves the bar by less than a pixel.
        if look != before { needsDisplay = true }
    }

    private func makeSpinner() -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .bar
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        // Its own role and value are enough; the cell is not an element then.
        spinner.setAccessibilityLabel(String(localized: "transfer.column.progress", bundle: .module))
        spinner.frame = NSRect(x: 0, y: (bounds.height - 12) / 2, width: bounds.width - Self.percentWidth, height: 12)
        spinner.autoresizingMask = [.width, .minYMargin, .maxYMargin]
        addSubview(spinner)
        self.spinner = spinner
        return spinner
    }

    private var drawn: (color: NSColor, fraction: Double)? {
        switch bar {
        case .hidden, .indeterminate: nil
        case .accent(let fraction): (.controlAccentColor, fraction)
        case .grey(let fraction): (.systemGray, fraction)
        case .red(let fraction): (.systemRed, fraction)
        case .green: (.systemGreen, 1)
        }
    }

    /// What can be told apart on the screen.
    private struct Look: Equatable {
        let color: NSColor?
        let pixels: Int
        let percent: String
    }

    private var look: Look {
        let width = max(0, bounds.width - Self.percentWidth) * (window?.backingScaleFactor ?? 2)
        return Look(
            color: drawn?.color, pixels: Int((width * min(1, max(0, drawn?.fraction ?? 0))).rounded()), percent: percent
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        if let drawn {
            let track = NSRect(
                x: 0, y: (bounds.height - Self.barHeight) / 2, width: max(0, bounds.width - Self.percentWidth),
                height: Self.barHeight)
            let radius = Self.barHeight / 2
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
            var done = track
            done.size.width *= min(1, max(0, drawn.fraction))
            drawn.color.setFill()
            NSBezierPath(roundedRect: done, xRadius: radius, yRadius: radius).fill()
        }
        guard !percent.isEmpty else { return }
        let color: NSColor =
            backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
        var rect = bounds
        rect.origin.x = bounds.width - Self.percentWidth
        rect.size.width = Self.percentWidth
        drawLine(percent, font: detailFont, color: color, in: rect, isTrailing: true)
    }

    override func isAccessibilityElement() -> Bool { drawn != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .progressIndicator }
    override func accessibilityLabel() -> String? { name }
    override func accessibilityValue() -> Any? { drawn.map { NSNumber(value: $0.fraction) } }
    override func accessibilityValueDescription() -> String? { percent }
    override func accessibilityMinValue() -> Any? { NSNumber(value: 0) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: 1) }
}

/// The button of what can be done with a row.
final class TransferActionCell: NSTableCellView {
    let button = NSButton()
    private(set) var action: TransferRowContent.Action?
    var onPress: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.controlSize = .small
        button.target = self
        button.action = #selector(press)
        button.refusesFirstResponder = true
        button.isHidden = true
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ action: TransferRowContent.Action?, title: @autoclosure () -> String, label: String) {
        if action != self.action {
            self.action = action
            button.isHidden = action == nil
            let symbol: String? =
                switch action {
                case .cancel: "xmark.circle"
                case .pause: "pause.fill"
                case .resume: "play.fill"
                case .reveal: "magnifyingglass"
                case .retry, .resolve, nil: nil
                }
            button.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            let isText = action == .retry || action == .resolve
            button.title = isText ? title() : ""
            button.imagePosition = isText ? .noImage : .imageOnly
            button.bezelStyle = .push
            button.isBordered = isText
            needsLayout = true
        }
        if label != button.toolTip {
            button.setAccessibilityLabel(label)
            button.toolTip = label
        }
    }

    override func layout() {
        super.layout()
        button.sizeToFit()
        let width = min(bounds.width, max(button.frame.width, 24))
        button.frame = NSRect(
            x: bounds.width - width, y: (bounds.height - button.frame.height) / 2, width: width,
            height: button.frame.height)
    }

    @objc private func press() { onPress?() }
}
