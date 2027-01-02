import AppCore
import AppKit
import PaneUI
import SwiftUI
import TerminalUI

public struct CleanerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    public init() {}

    public var body: some Scene {
        WindowGroup(id: MainWindowView.sceneID, for: WindowID.self) { $id in
            MainWindowView(window: delegate.windows.window(id), others: delegate.windows.otherWindows)
        } defaultValue: {
            delegate.windows.nextWindow()
        }
        .defaultSize(width: 1280, height: 780)
        .windowResizability(.contentMinSize)
        // SwiftUI brings windows back without their identifiers, so `MainWindows` opens them again itself.
        .restorationBehavior(.disabled)
        .commands { AppCommands(help: delegate.help, windows: delegate.windows) }

        Window(Text("command.help.help", bundle: .module), id: HelpWindow.sceneID) {
            HelpWindow(model: delegate.help)
        }
        .defaultSize(width: 860, height: 620)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // It has its items in the Help menu.
        .commandsRemoved()

        Window(Text("connections.title", bundle: .module), id: ConnectionsWindow.sceneID) {
            ConnectionsWindow(windows: delegate.windows)
        }
        .defaultSize(width: 900, height: 640)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // It has its item in the Server menu.
        .commandsRemoved()

        WindowGroup(SyncWindow.title, id: SyncWindow.sceneID, for: SyncSessionID.self) { $id in
            SyncWindow(windows: delegate.windows, id: id)
        }
        .defaultSize(width: 1200, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // It has its items in the Server menu.
        .commandsRemoved()

        Settings { SettingsWindow(windows: delegate.windows) }
            // `AppCommands` has its item. SwiftUI adds its own one even when that group is replaced.
            .commandsRemoved()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The engine and the windows need each other, so each gets the other when it is first asked for. Nothing is launched
    /// before `start`.
    let settings = SettingsModel(.standard)
    private(set) lazy var help = HelpModel(load: HelpTopic.pages) { [settings] in
        HelpTopic.adding(settings.shortcuts, to: $0)
    }
    private(set) lazy var engine: AppEngine = AppEngine(
        settings: settings,
        listings: { [weak self] in self?.windows.openListings ?? [] },
        directoriesChanged: { [weak self] in self?.windows.directoriesChanged($0) }, editing: .workspace(settings))
    private(set) lazy var windows: MainWindows = MainWindows(
        arguments: CommandLine.arguments,
        services: .system.reaching { [engine] in engine.fileSystem(of: $0) },
        // The first one is "None".
        tags: Array(NSWorkspace.shared.fileLabels.dropFirst()),
        defaults: .standard, settings: settings, transfers: engine.transfers, prompts: engine.prompts,
        conflicts: engine.conflicts, coordinator: engine.coordinator, previews: engine.previews,
        remoteEdits: engine.remoteEdits, pasteboard: pasteboard, staging: .system,
        applications: .workspace(), makeTerminal: makeTerminal
    ) { url in
        // Tells the user itself when no app can open the file.
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
    }
    /// Lazy, so that a test that only names this class does not look at the pasteboard of the user.
    private lazy var pasteboard = PasteboardModel(SystemPasteboard(.general))
    private lazy var quitGate: QuitGate = QuitGate(
        transfers: engine.transfers, engine: engine.jobs, edits: engine.remoteEdits)
    private lazy var makeTerminal: @MainActor () -> any TerminalScreen = { [settings] in
        TerminalEmulator(settings: settings, pasteboard: .general, confirmPaste: PastePrompt.ask)
    }
    private var quitPrompt: QuitPrompt?
    private var remoteEditPrompt: RemoteEditPrompt?
    private var dockProgress: DockProgress?
    private var promptAttention: PromptAttention?
    /// Ordered out while the app waits to quit, front to back.
    private var hiddenWindows: [NSWindow] = []
    private var keyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Panes have tabs of their own (ui.md section 16).
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [pasteboard] event in
            if event.canBeMenuKey {
                // AppKit calls the monitor on the main thread.
                MainActor.assumeIsolated {
                    // Before the menus, whose Paste depends on it.
                    pasteboard.refresh()
                    NSApplication.shared.mainMenu?.refresh()
                }
            }
            return event
        }
        quitGate.onReply = { NSApplication.shared.reply(toApplicationShouldTerminate: $0) }
        // Not from a task of the main actor: `terminate` waits for the reply, and no other such task could run. The run
        // loop calls this.
        quitGate.onTerminate = {
            NSApplication.shared.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        }
        quitGate.onHideWindows = { [weak self] in self?.hideWindows() }
        quitGate.onBringForward = { [weak self] in self?.showWindows() }
        quitGate.beforeShutdown = { [previews = engine.previews, edits = engine.remoteEdits] in
            async let previewsEnd: Void = previews.end()
            await edits?.end()
            await previewsEnd
        }
        quitGate.onEnding = { [prompts = engine.prompts] in prompts.cancelAll() }
        NSApplication.shared.servicesProvider = self
        promptAttention = PromptAttention(conflicts: engine.conflicts)
        quitPrompt = QuitPrompt(gate: quitGate)
        if let edits = engine.remoteEdits { remoteEditPrompt = RemoteEditPrompt(edits: edits) }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appDidQuit), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        dockProgress = DockProgress(transfers: engine.transfers)
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuDidBeginTracking), name: NSMenu.didBeginTrackingNotification, object: nil)
        engine.start()
        Task { await DropStaging.system.removeAbandoned() }
        Task { [engine, windows] in
            await engine.prepareCredentials(defaults: .standard) { try await windows.savedConnections() }
        }
    }

    /// The system tells nobody of a change to the pasteboard, so it is looked at when it can matter. An app can have been
    /// installed meanwhile.
    func applicationDidBecomeActive(_ notification: Notification) {
        pasteboard.refresh()
        windows.applications.forget()
    }

    /// Another app, which can be an editor.
    @objc private func appDidQuit(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let bundleID = app?.bundleIdentifier { engine.remoteEdits?.editorQuit(bundleID) }
    }

    @objc private func menuDidBeginTracking(_ notification: Notification) { pasteboard.refresh() }

    /// "Open in CleanerFiles" in the Services menu, which Finder has in its context menu too. `NSServices` in
    /// `scripts/Info.plist` has the name of this method.
    @objc func openInCleanerFiles(
        _ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        let items = Self.files(on: pasteboard)
        showWindows()
        NSApplication.shared.activate()
        Task { await windows.open(items) }
    }

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// After `.terminateLater` AppKit runs the run loop in the mode of a modal panel. That mode is one of the common
    /// modes, so the main queue is served: the alert, the events of the engine and the reply to `prepareShutdown`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitGate.shouldTerminate() == .now ? .terminateNow : .terminateLater
    }

    /// The windows close after this.
    func applicationWillTerminate(_ notification: Notification) { windows.appWillQuit() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A click on the Dock icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hiddenWindows.isEmpty else { return true }
        showWindows()
        return false
    }

    /// Ordered out, not closed: a window that is closed is not restored.
    private func hideWindows() {
        let application = NSApplication.shared
        // Front to back. A miniaturised window is not among the ordered ones.
        let shown = application.orderedWindows.filter(\.isVisible) + application.windows.filter(\.isMiniaturized)
        let hiding = shown.filter(\.canBecomeMain)
        hiddenWindows = Self.hidden(hiding, before: hiddenWindows)
        for window in hiding { window.orderOut(nil) }
    }

    /// The user can choose to wait again while windows are hidden, which then have to come back too.
    static func hidden(_ windows: [NSWindow], before earlier: [NSWindow]) -> [NSWindow] {
        windows + earlier.filter { !windows.contains($0) }
    }

    private func showWindows() {
        guard !hiddenWindows.isEmpty else { return }
        // The front one last.
        for window in hiddenWindows.reversed() { window.makeKeyAndOrderFront(nil) }
        hiddenWindows = []
        NSApplication.shared.activate()
    }
}

extension NSEvent {
    /// Whether an item of the menu bar can have this key. No item has a letter or an arrow key by itself, and those come
    /// often.
    var canBeMenuKey: Bool {
        if !modifierFlags.isDisjoint(with: [.command, .control, .option]) { return true }
        guard let specialKey else { return [" ", "\u{1B}"].contains(charactersIgnoringModifiers) }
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
