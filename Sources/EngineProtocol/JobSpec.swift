import Foundation
import VFS

public typealias JobID = UUID
/// Unique within the journal, increasing in discovery order.
public typealias JobItemID = Int64
public typealias SyncPlanID = UUID

/// What `submit` asks the engine to do (transfers.md section 2.1).
public struct JobSpec: Codable, Sendable, Equatable {
    public enum Origin: String, Codable, Sendable {
        case user, dragAndDrop, shareExtension, sync, remoteEdit, preview, undo
    }

    /// Nested because Foundation has an `Operation`.
    public enum Operation: Codable, Sendable, Equatable {
        case copy(sources: [SourceRef], destinationDirectory: Location)
        case move(sources: [SourceRef], destinationDirectory: Location)
        case delete(targets: [Location])  // permanent
        case trash(targets: [Location])  // local only in v1
        case renameBatch(directory: Location, renames: [RenamePair])
        case makeDirectory(at: Location)
        case createFile(at: Location)  // new empty file
        case createSymlink(links: [SymlinkSpec])
        case setAttributes(targets: [Location], changes: AttributeChanges)
        case syncExecution(plan: SyncPlanID, overrides: [SyncOverride])
        case fetchToCache(source: Location, purpose: CachePurpose)
        case uploadEditedFile(
            cachedFile: String, destination: Location, baseline: Snapshot, ifRemoteChanged: RemoteChangePolicy)
    }

    public var operation: Operation
    public var conflictPolicy: ConflictPolicy
    public var verification: VerificationLevel
    public var preserveModified: Bool
    public var preservePermissions: Bool
    public var origin: Origin
    public var showInQueue: Bool  // false only for Quick Look fetches
    /// The other app that waits for a promised file holds the coordinated access to the destination until the job ends,
    /// so the engine must not wait for it there (local-files.md section 5.1). Retry clears it. Optional because the specs
    /// in older journals lack it.
    public var destinationIsHeld: Bool?

    public init(
        operation: Operation, conflictPolicy: ConflictPolicy = .ask, verification: VerificationLevel = .size,
        preserveModified: Bool = true, preservePermissions: Bool = false, origin: Origin = .user,
        showInQueue: Bool = true, destinationIsHeld: Bool? = nil
    ) {
        self.operation = operation
        self.conflictPolicy = conflictPolicy
        self.verification = verification
        self.preserveModified = preserveModified
        self.preservePermissions = preservePermissions
        self.origin = origin
        self.showInQueue = showInQueue
        self.destinationIsHeld = destinationIsHeld
    }
}

public struct SourceRef: Codable, Sendable, Equatable {
    public var location: Location
    public var newName: FileName?  // for Duplicate and "copy as"

    public init(location: Location, newName: FileName? = nil) {
        self.location = location
        self.newName = newName
    }
}

public struct RenamePair: Codable, Sendable, Equatable {
    public var from: FileName
    public var to: FileName

    public init(from: FileName, to: FileName) {
        self.from = from
        self.to = to
    }
}

public struct SymlinkSpec: Codable, Sendable, Equatable {
    public var at: Location
    public var target: String  // stored as given, never resolved

    public init(at: Location, target: String) {
        self.at = at
        self.target = target
    }
}

/// A row the user changed in the sync preview.
public struct SyncOverride: Codable, Sendable, Equatable {
    public var entryIndex: Int
    public var action: SyncPlanEntry.Action

    public init(entryIndex: Int, action: SyncPlanEntry.Action) {
        self.entryIndex = entryIndex
        self.action = action
    }
}

public enum ConflictPolicy: String, Codable, Sendable {
    case ask, skip, overwrite, overwriteIfNewer, keepBoth, resume
}

public enum VerificationLevel: String, Codable, Sendable {
    case none, size, checksum, readBack
}

public enum CachePurpose: String, Codable, Sendable {
    case preview, edit, archive
}

public enum RemoteChangePolicy: String, Codable, Sendable {
    case ask, overwrite
}

/// What a file looked like at one moment, to tell later whether it changed.
public struct Snapshot: Codable, Sendable, Equatable {
    public var size: UInt64?
    public var modified: Timestamp?
    public var etag: String?

    public init(size: UInt64?, modified: Timestamp?, etag: String?) {
        self.size = size
        self.modified = modified
        self.etag = etag
    }
}
