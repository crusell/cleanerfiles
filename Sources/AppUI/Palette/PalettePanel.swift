import AppCore
import AppKit
import PaneUI
import SwiftUI

/// The window of the command palette. It takes the keyboard without being the main window, so the window under it stays
/// in front.
final class PalettePanel: NSPanel {
    static let width: CGFloat = 600

    /// Gets each key before the field does. Returns whether it has used it.
    var onKey: ((NSEvent) -> Bool)?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100), styleMask: .borderless,
            backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isRestorable = false
        animationBehavior = .utilityWindow
        setAccessibilityLabel(String(localized: "palette.label", bundle: .module))
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Keys with ⌘ come here before they come to the menu bar.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        onKey?(event) == true || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKey?(event) == true { return }
        super.sendEvent(event)
    }
}

/// Opens the command palette over its window, and closes it (ui.md section 9.10).
@MainActor final class PalettePresenter: NSObject {
    private let window: MainWindow
    private let parent: @MainActor () -> NSWindow?
    /// Puts the panel on the screen. Tests do not.
    private let show: @MainActor (_ panel: NSPanel, _ parent: NSWindow) -> Void
    private(set) var open: (panel: PalettePanel, model: PaletteModel)?

    init(
        window: MainWindow, parent: @escaping @MainActor () -> NSWindow?,
        show: @escaping @MainActor (NSPanel, NSWindow) -> Void = { panel, parent in
            parent.addChildWindow(panel, ordered: .above)
            panel.makeKeyAndOrderFront(nil)
        }
    ) {
        self.window = window
        self.parent = parent
        self.show = show
        super.init()
        window.model.onCommandPalette = { [weak self] in self?.toggle() }
    }

    func toggle() {
        if open != nil { return close() }
        guard let parent = parent() else { return }
        let model = PaletteModel(window: window) { [weak window] in $0.title(in: window?.model, submenu: $1) }
        let panel = PalettePanel()
        model.onClose = { [weak self] in self?.close() }
        panel.onKey = { [weak self, weak model] event in
            guard let self, let model else { return false }
            return take(event, model)
        }
        let view = PaletteView(model: model) { [weak self] in self?.fit(height: $0) }
        panel.contentView = PaletteBackground(NSHostingView(rootView: view))
        open = (panel, model)
        window.model.hasPalette = true
        place(panel, height: panel.frame.height, over: parent)
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(panelDidResignKey), name: NSWindow.didResignKeyNotification, object: panel)
        show(panel, parent)
    }

    /// Gives the keyboard back to the window under it, whose first responder is as it was.
    func close() {
        guard let panel = open?.panel else { return }
        open = nil
        NotificationCenter.default.removeObserver(self)
        window.model.hasPalette = false
        let (parent, wasKey) = (panel.parent, panel.isKeyWindow)
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if wasKey { parent?.makeKey() }
    }

    /// A click outside, or another app.
    @objc private func panelDidResignKey() { close() }

    private func fit(height: CGFloat) {
        guard let panel = open?.panel, let parent = panel.parent ?? parent() else { return }
        place(panel, height: height, over: parent)
    }

    /// The top edge stays 110 points below that of the window, unless the screen ends before the panel does.
    private func place(_ panel: NSPanel, height: CGFloat, over parent: NSWindow) {
        let bottom = parent.screen?.visibleFrame.minY ?? -.infinity
        let y = max(parent.frame.maxY - 110 - height, bottom)
        panel.setFrame(
            NSRect(x: parent.frame.midX - PalettePanel.width / 2, y: y, width: PalettePanel.width, height: height),
            display: true)
    }

    // MARK: - Keys

    private func take(_ event: NSEvent, _ model: PaletteModel) -> Bool {
        // An input method is choosing characters, and its keys are ↑, ↓, ↩ and Esc too.
        if (open?.panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        if window.model.settings.shortcuts.command(for: event) == .commandPalette {
            close()
            return true
        }
        guard let chord = KeyChord(event) else { return false }
        switch (chord.key, chord.modifiers) {
        case (.escape, []): close()
        case (.up, []): move(model, by: -1)
        case (.down, []): move(model, by: 1)
        case (.return, []): model.run()
        case (.return, .command): model.run(inOtherPane: true)
        case (.tab, []): model.acceptCompletion()
        case (.character(let digit), .command):
            guard let place = Int(String(digit)), (1...9).contains(place) else { return false }
            model.run(at: place - 1)
        default: return false
        }
        return true
    }

    /// The focus stays in the field, so VoiceOver is told of the new row.
    private func move(_ model: PaletteModel, by step: Int) {
        model.moveSelection(by: step)
        guard let item = model.selected, let panel = open?.panel else { return }
        NSAccessibility.post(
            element: panel, notification: .announcementRequested,
            userInfo: [
                .announcement: PaletteRow.label(of: item), .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }
}

/// Glass, or an opaque surface with a border while the user wants less transparency.
final class PaletteBackground: NSView {
    private let content: NSView
    private let isReduced: @MainActor () -> Bool

    init(
        _ content: NSView,
        isReduced: @escaping @MainActor () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        }
    ) {
        self.content = content
        self.isReduced = isReduced
        super.init(frame: .zero)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(update), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil)
        update()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func update() {
        let surface: NSView
        if isReduced() {
            let box = NSBox()
            box.boxType = .custom
            box.titlePosition = .noTitle
            box.cornerRadius = 20
            box.borderWidth = 1
            box.borderColor = .separatorColor
            box.fillColor = .windowBackgroundColor
            box.contentViewMargins = .zero
            box.contentView = content
            surface = box
        } else {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 20
            glass.contentView = content
            surface = glass
        }
        surface.frame = bounds
        surface.autoresizingMask = [.width, .height]
        subviews = [surface]
    }
}
