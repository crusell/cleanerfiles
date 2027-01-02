import AppCore
import AppKit
import VFS

extension RemoteEditSystem {
    private static let textEdit = "com.apple.TextEdit"

    static var workspace: RemoteEditSystem {
        RemoteEditSystem { file in
            guard let app = editor(for: file) else { throw VFSError.unsupported(operation: "edit") }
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

    /// The app that edits files of this kind by default, or else TextEdit. Not simply the default app: that of a
    /// `.command` file is Terminal, which would run what comes from the server.
    static func editor(for file: URL) -> URL? {
        let app = LSCopyDefaultApplicationURLForURL(file as CFURL, .editor, nil)?.takeRetainedValue() as URL?
        if let app, Bundle(url: app)?.bundleIdentifier != "com.apple.Terminal" { return app }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: textEdit)
    }
}
