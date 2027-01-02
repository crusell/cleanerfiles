import AppCore
import AppKit
import Observation
import VFS

/// The tabs of one pane (design-spec.md section 6.2). It hides itself while the pane has one tab and the window does not
/// show the tab bar.
@MainActor
final class TabStripView: OpaqueBarView {
    private static let height: CGFloat = 28
    private static let tabWidths: ClosedRange<CGFloat> = 90...200
    /// Of "+" and of the overflow menu.
    private static let endWidth: CGFloat = 28
    /// A drag this near to an end of the tabs scrolls them, by this much for each of its updates.
    private static let scrollZone: CGFloat = 24
    private static let scrollStep: CGFloat = 12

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
    /// The end of a drag of a tab, at a point of the window.
    var onDrop: ((TabModel, PaneSide, NSPoint) -> Void)?
    /// Set by the pane.
    var drops: DropController?
    /// The tab that a drag is over.
    private weak var draggedOver: TabModel?
    private let dropHighlight = DropHighlightView()

    init(window: WindowModel, side: PaneSide) {
        model = window
        self.side = side
        super.init(frame: .zero)

        registerForDraggedTypes(DropController.types)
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
            // No update of the drag need follow.
            if button.tab === draggedOver { draggingExited(nil) }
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
        button.onDrop = { [weak self] tab, event in
            guard let self else { return }
            onDrop?(tab, side, event.locationInWindow)
        }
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

    // MARK: - Drops

    override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(info) }

    override func draggingUpdated(_ info: any NSDraggingInfo) -> NSDragOperation {
        scroll(for: info)
        let button = tabButton(under: info)
        draggedOver = button?.tab
        let operation = drops?.update(info, over: button.flatMap { target($0.tab) }) ?? []
        highlight(operation.isEmpty ? nil : button)
        return operation
    }

    override func draggingExited(_ info: (any NSDraggingInfo)?) {
        endHover()
        drops?.exited()
    }

    override func performDragOperation(_ info: any NSDraggingInfo) -> Bool {
        let target = tabButton(under: info).flatMap { target($0.tab) }
        endHover()
        return drops?.perform(info, on: target) ?? false
    }

    override func draggingEnded(_ info: any NSDraggingInfo) {
        endHover()
        drops?.ended()
    }

    /// nil beside the tabs: on their empty part, on the overflow menu and on "+".
    private func tabButton(under info: any NSDraggingInfo) -> TabButton? {
        guard scrollView.frame.contains(convert(info.draggingLocation, from: nil)) else { return nil }
        let x = row.convert(info.draggingLocation, from: nil).x
        return tabButtons.first { $0.frame.minX <= x && x < $0.frame.maxX }
    }

    /// A tab that opens stays selected.
    private func target(_ tab: TabModel) -> DropTarget? {
        tab.dropFolder.map { folder in
            DropTarget(folder: folder, id: ObjectIdentifier(tab)) { [weak self, weak tab] in
                if let self, let tab, let index = index(of: tab) { pane.selectTab(at: index) }
            }
        }
    }

    /// AppKit updates a drag that rests too, so there is no timer.
    private func scroll(for info: any NSDraggingInfo) {
        let point = convert(info.draggingLocation, from: nil)
        guard scrollView.frame.contains(point) else { return }
        let step: CGFloat
        if point.x < scrollView.frame.minX + Self.scrollZone {
            step = -Self.scrollStep
        } else if point.x > scrollView.frame.maxX - Self.scrollZone {
            step = Self.scrollStep
        } else {
            return
        }
        let clip = scrollView.contentView
        let x = min(max(clip.bounds.minX + step, 0), max(row.frame.width - clip.bounds.width, 0))
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
    }

    private func highlight(_ button: TabButton?) {
        guard let button else { return dropHighlight.removeFromSuperview() }
        guard dropHighlight.superview !== button else { return }
        dropHighlight.frame = button.bounds
        dropHighlight.autoresizingMask = [.width, .height]
        button.addSubview(dropHighlight)
    }

    private func endHover() {
        draggedOver = nil
        highlight(nil)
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
    /// The button goes up after a drag.
    var onDrop: ((TabModel, NSEvent) -> Void)?
    var onClose: ((TabModel) -> Void)?
    private var isDragged = false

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
        isDragged = false
        press()
    }

    override func mouseDragged(with event: NSEvent) {
        isDragged = true
        onDrag?(tab, event)
    }

    override func mouseUp(with event: NSEvent) {
        if isDragged { onDrop?(tab, event) }
        isDragged = false
    }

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

/// On a tab or a crumb that a drop would go into (design-spec.md section 8.3). It comes and goes without animation.
final class DropHighlightView: NSView {
    private static let ring: CGFloat = 2

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        Self.draw(in: bounds.insetBy(dx: Self.ring / 2, dy: Self.ring / 2), radius: 6)
    }

    /// The fill, and the ring along the middle of its edge. Also for a view that draws itself.
    static func draw(in rect: NSRect, radius: CGFloat) {
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
        shape.fill()
        NSColor.controlAccentColor.setStroke()
        shape.lineWidth = ring
        shape.stroke()
    }
}
