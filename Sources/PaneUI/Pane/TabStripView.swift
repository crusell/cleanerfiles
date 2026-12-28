import AppCore
import AppKit
import Observation
import VFS

/// The tabs of one pane (design-spec.md section 6.2). It hides itself while the pane has one tab and the window does not
/// show the tab bar.
@MainActor
final class TabStripView: NSView {
    private static let height: CGFloat = 28
    private static let tabWidths: ClosedRange<CGFloat> = 90...200
    /// Of "+" and of the overflow menu.
    private static let endWidth: CGFloat = 28

    private let model: WindowModel
    private let side: PaneSide
    private var pane: PaneModel { model.pane(side) }

    /// Holds the tab buttons, and scrolls when they do not fit.
    let row = TabRow()
    private let scrollView = NSScrollView()
    /// In the order of the pane's tabs, one for each, and kept with its tab so that a drag survives a reorder.
    private(set) var tabButtons: [TabButton] = []
    let newTabButton = NSButton()
    let overflowButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private weak var shownTab: TabModel?

    init(window: WindowModel, side: PaneSide) {
        model = window
        self.side = side
        super.init(frame: .zero)

        row.onMouseDown = { [weak self] in self?.clickedEmptySpace($0) }
        scrollView.documentView = row
        scrollView.drawsBackground = false
        addSubview(scrollView)

        newTabButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        newTabButton.isBordered = false
        newTabButton.target = self
        newTabButton.action = #selector(newTab)
        label(newTabButton, String(localized: "pane.tab.new", bundle: .module), identifier: "pane.tab.new")
        addSubview(newTabButton)

        overflowButton.isBordered = false
        (overflowButton.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        label(overflowButton, String(localized: "pane.tab.overflow", bundle: .module), identifier: "pane.tab.overflow")
        addSubview(overflowButton)

        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel(String(localized: "pane.tab.group", bundle: .module))
        setAccessibilityIdentifier("pane.tabs")
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func label(_ button: NSButton, _ text: String, identifier: String) {
        button.toolTip = text
        button.setAccessibilityLabel(text)
        button.setAccessibilityIdentifier(identifier)
    }

    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        // Not the dirty rectangle: it can reach beyond the view, over its neighbours.
        bounds.fill()
    }

    override func accessibilityChildren() -> [Any]? {
        tabButtons + [overflowButton, newTabButton].filter { !$0.isHidden }
    }

    // MARK: - Following the model

    private func update() {
        let (tabs, current, titles, isShown) = withObservationTracking {
            (
                pane.tabs, pane.currentTab, pane.tabs.map { $0.location.path.components.last?.display ?? "/" },
                pane.tabs.count > 1 || model.showsTabBar
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.update() }
        }
        isHidden = !isShown

        var unused = Dictionary(uniqueKeysWithValues: tabButtons.map { (ObjectIdentifier($0.tab), $0) })
        tabButtons = tabs.map { unused.removeValue(forKey: ObjectIdentifier($0)) ?? makeButton(for: $0) }
        for button in unused.values {
            button.removeFromSuperview()
        }
        for (index, button) in tabButtons.enumerated() {
            button.title = titles[index]
            button.isCurrent = button.tab === current
            button.setAccessibilityLabel(
                String(
                    localized: "pane.tab.position",
                    defaultValue: "\(titles[index]), tab \(index + 1) of \(tabs.count)", bundle: .module))
        }
        showOverflowMenu()
        layoutTabs()
        // Only when the selection changes, so that the user's scrolling is left alone.
        if shownTab !== current {
            shownTab = current
            if let button = tabButtons.first(where: \.isCurrent) {
                row.scrollToVisible(button.frame)
            }
        }
    }

    private func makeButton(for tab: TabModel) -> TabButton {
        let button = TabButton(tab: tab)
        button.onPress = { [weak self] in self?.select($0) }
        button.onDrag = { [weak self] in self?.drag($0, with: $1) }
        button.onClose = { [weak self] in self?.close($0) }
        row.addSubview(button)
        return button
    }

    private func showOverflowMenu() {
        let menu = NSMenu()
        menu.delegate = self
        // A pull-down button shows its first item as its face.
        let face = NSMenuItem()
        face.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        menu.addItem(face)
        for button in tabButtons {
            let item = NSMenuItem(title: button.title, action: #selector(chooseTab), keyEquivalent: "")
            item.target = self
            item.representedObject = button.tab
            item.state = button.isCurrent ? .on : .off
            menu.addItem(item)
        }
        overflowButton.menu = menu
    }

    override func layout() {
        super.layout()
        layoutTabs()
    }

    private func layoutTabs() {
        let count = CGFloat(tabButtons.count)
        var available = max(bounds.width - Self.endWidth, 0)
        let overflows = count * Self.tabWidths.lowerBound > available
        if overflows {
            available = max(available - Self.endWidth, 0)
        }
        let width = min(max((available / count).rounded(.down), Self.tabWidths.lowerBound), Self.tabWidths.upperBound)
        scrollView.frame = NSRect(x: 0, y: 0, width: available, height: Self.height)
        overflowButton.isHidden = !overflows
        overflowButton.frame = NSRect(x: available, y: 0, width: Self.endWidth, height: Self.height)
        newTabButton.frame = NSRect(x: bounds.width - Self.endWidth, y: 0, width: Self.endWidth, height: Self.height)
        row.frame = NSRect(x: 0, y: 0, width: max(available, count * width), height: Self.height)
        for (index, button) in tabButtons.enumerated() {
            button.frame = NSRect(x: CGFloat(index) * width, y: 2, width: width, height: Self.height - 4)
        }
    }

    // MARK: - Actions

    private func activate() {
        model.activePane = side
    }

    private func index(of tab: TabModel) -> Int? {
        pane.tabs.firstIndex { $0 === tab }
    }

    private func select(_ tab: TabModel) {
        activate()
        if let index = index(of: tab) {
            pane.selectTab(at: index)
        }
    }

    private func close(_ tab: TabModel) {
        activate()
        if let index = index(of: tab) {
            model.closeTab(at: index, in: side)
        }
    }

    private func drag(_ tab: TabModel, with event: NSEvent) {
        guard let source = index(of: tab), let width = tabButtons.first?.frame.width, width > 0 else { return }
        row.autoscroll(with: event)
        let x = row.convert(event.locationInWindow, from: nil).x
        let destination = min(max(Int(x / width), 0), pane.tabs.count - 1)
        if destination != source {
            pane.moveTab(from: source, to: destination)
        }
    }

    @objc private func newTab() {
        activate()
        model.perform(.newTab)
    }

    @objc private func chooseTab(_ item: NSMenuItem) {
        if let tab = item.representedObject as? TabModel {
            select(tab)
        }
    }

    private func clickedEmptySpace(_ event: NSEvent) {
        activate()
        if event.clickCount == 2 {
            newTab()
        }
    }

    override func mouseDown(with event: NSEvent) {
        clickedEmptySpace(event)
    }
}

extension TabStripView: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        activate()
    }
}

/// The document view of the strip.
final class TabRow: NSView {
    var onMouseDown: ((NSEvent) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
    }
}

/// One tab: a radio button that draws itself, with a close button that shows on hover.
final class TabButton: NSButton {
    let tab: TabModel
    let closeButton = NSButton()
    var onPress: ((TabModel) -> Void)?
    var onDrag: ((TabModel, NSEvent) -> Void)?
    var onClose: ((TabModel) -> Void)?

    var isCurrent = false {
        didSet { needsDisplay = true }
    }

    override var title: String {
        didSet { needsDisplay = true }
    }

    init(tab: TabModel) {
        self.tab = tab
        super.init(frame: .zero)
        isBordered = false
        target = self
        action = #selector(press)
        setAccessibilityIdentifier("pane.tab")

        let close = String(localized: "pane.tab.close", bundle: .module)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        closeButton.isBordered = false
        closeButton.isHidden = true
        closeButton.target = self
        closeButton.action = #selector(closeTab)
        closeButton.toolTip = close
        closeButton.setAccessibilityLabel(close)
        closeButton.setAccessibilityIdentifier("pane.tab.close")
        closeButton.frame = NSRect(x: 4, y: 4, width: 16, height: 16)
        addSubview(closeButton)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }

    override func accessibilityValue() -> Any? { isCurrent ? 1 : 0 }

    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }

    @objc private func press() {
        onPress?(tab)
    }

    @objc private func closeTab() {
        onClose?(tab)
    }

    // The button's own tracking loop would keep the drags to itself.
    override func mouseDown(with event: NSEvent) {
        press()
    }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(tab, event)
    }

    override func mouseUp(with event: NSEvent) {}

    override func otherMouseDown(with event: NSEvent) {}

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 {
            closeTab()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        closeButton.isHidden = false
    }

    override func mouseExited(with event: NSEvent) {
        closeButton.isHidden = true
    }

    override func drawFocusRingMask() {
        bounds.fill()
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func draw(_ dirtyRect: NSRect) {
        if isCurrent {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSColor.controlBackgroundColor.setFill()
            shape.fill()
            NSColor.separatorColor.setStroke()
            shape.stroke()
        }
        let colour: NSColor = isCurrent ? .labelColor : .secondaryLabelColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let text = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: colour, .paragraphStyle: paragraph])
        let symbol = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [colour]))
        let icon = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?.withSymbolConfiguration(symbol)
        let iconSize = icon?.size ?? .zero
        let textSize = text.size()
        // The margins leave room for the close button.
        let width = min(iconSize.width + 4 + textSize.width.rounded(.up), bounds.width - 40)
        let start = bounds.midX - width / 2
        icon?.draw(
            in: NSRect(
                x: start, y: bounds.midY - iconSize.height / 2, width: iconSize.width, height: iconSize.height))
        text.draw(
            with: NSRect(
                x: start + iconSize.width + 4, y: bounds.midY - textSize.height / 2,
                width: width - iconSize.width - 4, height: textSize.height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}
