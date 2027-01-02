import AppCore
import AppKit
import UniformTypeIdentifiers
import VFS

extension RemoteEditSystem {
    private static let textEdit = "com.apple.TextEdit"

    static func workspace(_ settings: SettingsModel) -> RemoteEditSystem {
        RemoteEditSystem { file in
            guard let app = editor(for: file, chosen: settings.editor) else {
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
    /// default, or else TextEdit. Not simply the default app: that of a
    /// `.command` file is Terminal, which would run what comes from the server. Other terminals say that they edit such
    /// files, so what a shell can run goes to the editor of plain text.
    static func editor(for file: URL, chosen: EditorApp? = nil) -> URL? {
        if let app = chosen?.applicationURL { return app }
        let type = UTType(filenameExtension: file.pathExtension)
        let isRun = type.map { $0.conforms(to: .shellScript) || $0.conforms(to: .executable) } ?? false
        let app =
            isRun
            ? LSCopyDefaultApplicationURLForContentType(UTType.plainText.identifier as CFString, .editor, nil)
            : LSCopyDefaultApplicationURLForURL(file as CFURL, .editor, nil)
        if let app = app?.takeRetainedValue() as URL?, Bundle(url: app)?.bundleIdentifier != EditorApp.terminal {
            return app
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: textEdit)
    }
}

extension EditorApp {
    /// It would run a file instead of showing it.
    fileprivate static let terminal = "com.apple.Terminal"

    /// nil for an app that cannot be the editor: Terminal, or one without an identifier.
    init?(applicationAt url: URL) {
        guard let id = Bundle(url: url)?.bundleIdentifier, id != Self.terminal else { return nil }
        self.init(bundleID: id, name: url.deletingPathExtension().lastPathComponent)
    }

    /// nil when the app is no longer on the Mac.
    var applicationURL: URL? {
        bundleID == Self.terminal ? nil : NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }
}
