import AppCore
import AppKit
import SwiftUI

public struct CleanerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    private let windows = MainWindows(
        arguments: CommandLine.arguments,
        // The first one is "None".
        tags: Array(NSWorkspace.shared.fileLabels.dropFirst())
    ) { url in
        // Tells the user itself when no app can open the file.
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
    }

    private let help = HelpModel(topics: HelpTopic.pages(bindings: .cleaner))

    public init() {}

    public var body: some Scene {
        WindowGroup(id: MainWindowView.sceneID, for: WindowID.self) { $id in
            MainWindowView(window: windows.window(id))
        } defaultValue: {
            WindowID()
        }
        .defaultSize(width: 1280, height: 780)
        .windowResizability(.contentMinSize)
        // Until M1-T18 stores what a window shows.
        .restorationBehavior(.disabled)
        .commands { AppCommands(help: help) }

        Window(Text("command.help.help", bundle: .module), id: HelpWindow.sceneID) {
            HelpWindow(model: help)
        }
        .defaultSize(width: 860, height: 620)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // It has its items in the Help menu.
        .commandsRemoved()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Panes have tabs of their own (ui.md section 16).
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.canBeMenuKey {
                // AppKit calls the monitor on the main thread.
                MainActor.assumeIsolated { NSApplication.shared.mainMenu?.refresh() }
            }
            return event
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

extension NSEvent {
    /// Whether an item of the menu bar can have this key. No item has a letter or an arrow key by itself, and those come
    /// often.
    var canBeMenuKey: Bool {
        if !modifierFlags.isDisjoint(with: [.command, .control, .option]) { return true }
        guard let specialKey else { return charactersIgnoringModifiers == " " }
        return ![.upArrow, .downArrow, .leftArrow, .rightArrow].contains(specialKey)
    }
}

extension NSMenu {
    /// Brings the items of the menus in line with the app. SwiftUI does so only when a menu opens, and AppKit compares
    /// a key with the items as they are: the key of a command that has just been enabled would do nothing, and ⇥ would
    /// still switch panes after the focus has left the file view.
    @MainActor func refresh() {
        for menu in items.compactMap(\.submenu) {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            menu.refresh()
        }
    }
}
