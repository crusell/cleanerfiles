import Foundation
import LocalFS
import VFS

/// The app in which a file is edited.
public struct EditorApp: Codable, Hashable, Sendable {
    public var bundleID: String
    public var name: String

    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

/// Size and date of a file on the Mac. A save changes them.
package struct LocalStamp: Codable, Equatable, Sendable {
    package var size: UInt64
    package var modified: Date

    /// Nil if no file is there.
    package init?(_ file: URL) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
        guard let attributes, attributes[.type] as? FileAttributeType == .typeRegular,
            let size = attributes[.size] as? UInt64, let modified = attributes[.modificationDate] as? Date
        else { return nil }
        self.size = size
        self.modified = modified
    }
}

/// What editing needs of the Mac. AppCore does not import AppKit.
public struct RemoteEditSystem {
    /// Opens the file in its editor, or in the app that has it open already.
    var open: @MainActor (URL, _ openIn: EditorApp?) async throws -> EditorApp
    var isRunning: @MainActor (EditorApp) -> Bool
    /// Shows the file in Finder.
    var reveal: @MainActor (URL) -> Void
    /// The changes in a folder, for as long as somebody reads them.
    var watch: @Sendable (_ folder: URL) async throws -> AsyncStream<DirectoryChange>

    public init(
        open: @escaping @MainActor (URL, EditorApp?) async throws -> EditorApp,
        isRunning: @escaping @MainActor (EditorApp) -> Bool, reveal: @escaping @MainActor (URL) -> Void
    ) {
        self.init(open: open, isRunning: isRunning, reveal: reveal) { folder in
            try await DirectoryWatcher(vfsPath(folder.path(percentEncoded: false).utf8)).changes
        }
    }

    package init(
        open: @escaping @MainActor (URL, EditorApp?) async throws -> EditorApp,
        isRunning: @escaping @MainActor (EditorApp) -> Bool, reveal: @escaping @MainActor (URL) -> Void,
        watch: @escaping @Sendable (_ folder: URL) async throws -> AsyncStream<DirectoryChange>
    ) {
        self.open = open
        self.isRunning = isRunning
        self.reveal = reveal
        self.watch = watch
    }
}
