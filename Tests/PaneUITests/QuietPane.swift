import AppCore
import AppKit
import PaneUI
import VFS

/// Shows no state views, which would lie over the rows.
final class NoChrome: PaneChromeProvider {
    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { false }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? { nil }
}

/// The folders of `files`, which never change, and no volumes.
@MainActor func quietServices(_ files: any FileSystem) -> FolderServices {
    FolderServices(
        fileSystem: { _ in files },
        watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
        volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root)
}

extension FileView {
    /// Of a list or a column view.
    var table: FileTable { content as! FileTable }
}
