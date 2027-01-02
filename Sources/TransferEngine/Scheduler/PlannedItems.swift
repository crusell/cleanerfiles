import EngineProtocol
import VFS

/// An item of an operation that is not expanded, as its submitter knows it.
package struct PlannedItem: Sendable, Equatable {
    package var kind: JobItem.Kind
    package var action: JobItem.Action
    package var source: Location?
    package var destination: Location?
    package var size: UInt64
    /// Only for a job with a `SyncSpec`. A folder that has it is not expanded before its performer asks for that.
    package var expectation: SyncExpectation?
    /// The item is not performed, and is skipped from the start with this code in its warnings.
    package var skipReason: String?

    package init(
        kind: JobItem.Kind, action: JobItem.Action, source: Location? = nil, destination: Location? = nil,
        size: UInt64 = 0, expectation: SyncExpectation? = nil, skipReason: String? = nil
    ) {
        self.kind = kind
        self.action = action
        self.source = source
        self.destination = destination
        self.size = size
        self.expectation = expectation
        self.skipReason = skipReason
    }
}

extension JobSpec.Operation {
    /// The items of an operation on single entries (transfers.md section 6.7), which the spec alone determines. Nil
    /// for all others. Throws if a new name is impossible.
    var plannedItems: [PlannedItem]? {
        get throws {
            switch self {
            case .makeDirectory(let location):
                [PlannedItem(kind: .directory, action: .makeDirectory, destination: location)]
            case .createFile(let location):
                [PlannedItem(kind: .file, action: .createFile, destination: location)]
            case .createSymlink(let links):
                links.map { PlannedItem(kind: .symlink, action: .createSymlink, destination: $0.at) }
            case .setAttributes(let targets, _):
                // What the targets are is not known, and does not matter.
                targets.map { PlannedItem(kind: .file, action: .setAttributes, source: $0) }
            case .renameBatch(let directory, let renames):
                try renames.map {
                    PlannedItem(
                        kind: .file, action: .rename, source: try directory.appending($0.from),
                        destination: try directory.appending($0.to))
                }
            case .copy, .move, .delete, .trash, .syncExecution, .fetchToCache, .uploadEditedFile:
                nil
            }
        }
    }
}

extension Location {
    fileprivate func appending(_ name: FileName) throws -> Location {
        Location(fileSystem: fileSystem, path: try path.appending(name))
    }
}
