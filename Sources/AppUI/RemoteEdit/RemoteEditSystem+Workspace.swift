import AppCore
import AppKit
import UniformTypeIdentifiers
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
    /// `.command` file is Terminal, which would run what comes from the server. Other terminals say that they edit such
    /// files, so what a shell can run goes to the editor of plain text.
    static func editor(for file: URL) -> URL? {
        let type = UTType(filenameExtension: file.pathExtension)
        let isRun = type.map { $0.conforms(to: .shellScript) || $0.conforms(to: .executable) } ?? false
        let app =
            isRun
            ? LSCopyDefaultApplicationURLForContentType(UTType.plainText.identifier as CFString, .editor, nil)
            : LSCopyDefaultApplicationURLForURL(file as CFURL, .editor, nil)
        if let app = app?.takeRetainedValue() as URL?, Bundle(url: app)?.bundleIdentifier != "com.apple.Terminal" {
            return app
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: textEdit)
    }
}
