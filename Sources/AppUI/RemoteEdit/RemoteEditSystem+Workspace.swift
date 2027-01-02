import AppCore
import AppKit
import UniformTypeIdentifiers
import VFS

extension RemoteEditSystem {
    private static let textEdit = "com.apple.TextEdit"

    static func workspace(_ settings: SettingsModel) -> RemoteEditSystem {
        RemoteEditSystem { file, openIn in
            guard let app = editor(for: file, chosen: openIn ?? settings.editor) else {
                throw VFSError.unsupported(operation: "edit")
            }
            let running = try await NSWorkspace.shared.open(
                [file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            return EditorApp(
                bundleID: running.bundleIdentifier ?? Bundle(url: app)?.bundleIdentifier ?? "",
                name: running.localizedName ?? app.deletingPathExtension().lastPathComponent)
        } isRunning: { editor in
            !NSRunningApplication.runningApplications(withBundleIdentifier: editor.bundleID).isEmpty
        } reveal: {
            NSWorkspace.shared.activateFileViewerSelecting([$0])
        }
    }

    /// The app that the user has chosen, while it is on the Mac. Otherwise the one that edits files of this kind by
    /// default, or else TextEdit. Not simply the default app: that of a `.command` file is Terminal, which would run what
    /// comes from the server. Other terminals say that they edit such files, so what a shell can run goes to the editor
    /// of plain text.
    static func editor(for file: URL, chosen: EditorApp? = nil) -> URL? {
        if let app = chosen?.applicationURL { return app }
        let type = UTType(filenameExtension: file.pathExtension)
        let isRun = type.map { $0.conforms(to: .shellScript) || $0.conforms(to: .executable) } ?? false
        let app =
            isRun
            ? LSCopyDefaultApplicationURLForContentType(UTType.plainText.identifier as CFString, .editor, nil)
            : LSCopyDefaultApplicationURLForURL(file as CFURL, .editor, nil)
        if let app = app?.takeRetainedValue() as URL?, !EditorApp.isTerminal(app) {
            return app
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: textEdit)
    }
}

extension EditorApp {
    /// Whether the app runs files instead of showing them: Terminal and its like have the role Shell for some type.
    fileprivate static func isTerminal(_ url: URL) -> Bool {
        let types = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        return types?.contains { $0["CFBundleTypeRole"] as? String == "Shell" } == true
    }

    /// nil for an app that cannot be the editor: a terminal, or one without an identifier.
    init?(applicationAt url: URL) {
        guard let id = Bundle(url: url)?.bundleIdentifier, !Self.isTerminal(url) else { return nil }
        self.init(bundleID: id, name: url.deletingPathExtension().lastPathComponent)
    }

    /// nil when the app is no longer on the Mac, or is a terminal.
    var applicationURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).flatMap { Self.isTerminal($0) ? nil : $0 }
    }
}
