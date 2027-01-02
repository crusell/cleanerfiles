import Foundation
import VFS

/// What a file command has to ask or to say (ui.md section 11.3). The text for the user belongs to whoever shows it.
public struct FileCommandPrompt: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        /// Deletes for good when it is confirmed.
        case confirmDelete(names: [String], reason: DeleteReason)
        case failed(FileCommandFailure, VFSError)
        /// A move that the user asked for, between two volumes, which would lose the metadata of folders. Nothing was submitted.
        case moveNeedsOneVolume
        /// Another app has not written the files that it promised: none of them, or the rest of them is being moved.
        case promisedFilesMissing(all: Bool)
        /// Nothing was submitted.
        case cannotUndo(UndoDirection, UndoObstacle)
        /// An undo or redo that did not do everything. The names of the items that failed, if it got to them.
        case undoFailed(UndoDirection, names: [String], VFSError)
    }

    public enum DeleteReason: Hashable, Sendable {
        /// The command Delete Immediately.
        case immediately
        /// This file system has no Trash.
        case permanent
        /// A trash job has failed for these items because their volume has no Trash.
        case notTrashed
    }

    public let id: UUID
    public let kind: Kind
    /// What a confirmation deletes.
    let targets: [Location]
}

/// Which command has failed.
public enum FileCommandFailure: Hashable, Sendable {
    case copy, move, trash, delete, rename, newFolder, newFile, duplicate, link
}
