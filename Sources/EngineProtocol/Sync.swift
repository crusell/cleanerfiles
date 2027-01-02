import Foundation
import VFS

/// What to compare and how: sent with `syncCompare`, and what a preset stores (transfers.md section 18.2).
public struct SyncSpec: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable {
        case oneWay, twoWay, mirror
    }

    public enum Direction: String, Codable, Sendable {
        case leftToRight, rightToLeft
    }

    public enum Comparison: String, Codable, Sendable {
        case sizeAndModified, sizeOnly, checksum
    }

    public var left: Location
    public var right: Location
    public var mode: Mode
    public var direction: Direction  // ignored for .twoWay
    public var compareBy: Comparison
    public var exclude: [String]  // glob patterns
    public var includeHidden: Bool
    public var trashLocalDeletions: Bool
    public var preserveModified: Bool

    public init(
        left: Location, right: Location, mode: Mode = .oneWay, direction: Direction = .leftToRight,
        compareBy: Comparison = .sizeAndModified, exclude: [String] = [], includeHidden: Bool = true,
        trashLocalDeletions: Bool = true, preserveModified: Bool = true
    ) {
        self.left = left
        self.right = right
        self.mode = mode
        self.direction = direction
        self.compareBy = compareBy
        self.exclude = exclude
        self.includeHidden = includeHidden
        self.trashLocalDeletions = trashLocalDeletions
        self.preserveModified = preserveModified
    }
}

/// The result of a comparison. The engine holds the entries; the app fetches them with `syncPlanPage`.
public struct SyncPlan: Codable, Sendable, Equatable {
    public struct Counts: Codable, Sendable, Equatable {
        public var copy: Int
        public var update: Int
        public var delete: Int
        public var conflict: Int  // without those that count as an error
        public var identical: Int
        public var error: Int
        public var bytesToCopy: UInt64

        public init(
            copy: Int = 0, update: Int = 0, delete: Int = 0, conflict: Int = 0, identical: Int = 0, error: Int = 0,
            bytesToCopy: UInt64 = 0
        ) {
            self.copy = copy
            self.update = update
            self.delete = delete
            self.conflict = conflict
            self.identical = identical
            self.error = error
            self.bytesToCopy = bytesToCopy
        }
    }

    public var id: SyncPlanID
    public var spec: SyncSpec
    public var createdAt: Date
    public var reconnectedDuringCompare: Bool
    public var counts: Counts

    public init(id: SyncPlanID, spec: SyncSpec, createdAt: Date, reconnectedDuringCompare: Bool, counts: Counts) {
        self.id = id
        self.spec = spec
        self.createdAt = createdAt
        self.reconnectedDuringCompare = reconnectedDuringCompare
        self.counts = counts
    }
}

public struct SyncPlanEntry: Codable, Sendable, Equatable {
    public enum Difference: String, Codable, Sendable {
        case identical, leftOnly, rightOnly, leftNewer, rightNewer, differentUndetermined, typeMismatch, caseCollision,
            unreadable
    }

    public enum Action: String, Codable, Sendable {
        case copyToRight, copyToLeft, deleteLeft, deleteRight, skip
    }

    /// What is in a directory that is not one on the other side, at every depth.
    public struct Contents: Codable, Sendable, Equatable {
        public var items: Int
        public var bytes: UInt64
        /// Items in it that are left alone. What is below an excluded folder is not counted.
        public var excluded: Int
        /// The latest modification time of the files that are counted; nil if none has one.
        public var newest: Timestamp?

        public init(items: Int = 0, bytes: UInt64 = 0, excluded: Int = 0, newest: Timestamp? = nil) {
            self.items = items
            self.bytes = bytes
            self.excluded = excluded
            self.newest = newest
        }
    }

    public var index: Int
    public var relativePath: [FileName]  // below the left root, also of what is missing there
    public var rightPath: [FileName]?  // below the right root, if a name in it has other bytes there
    public var kind: Entry.Kind  // of the left item if there is one
    public var left: Entry?  // snapshots taken during the comparison
    public var right: Entry?
    public var contents: Contents?
    /// Only for the engine: changes with the name, the kind, the size and the time of anything that `contents` counts.
    public var contentsDigest: UInt64?
    public var difference: Difference
    public var action: Action
    public var reason: String  // a short code that the UI turns into text; empty for none
    public var error: VFSError?  // why it is unreadable
    public var isConflict: Bool

    public init(
        index: Int, relativePath: [FileName], rightPath: [FileName]? = nil, kind: Entry.Kind, left: Entry?,
        right: Entry?, contents: Contents? = nil, contentsDigest: UInt64? = nil, difference: Difference,
        action: Action, reason: String = "", error: VFSError? = nil, isConflict: Bool
    ) {
        self.index = index
        self.relativePath = relativePath
        self.rightPath = rightPath
        self.kind = kind
        self.left = left
        self.right = right
        self.contents = contents
        self.contentsDigest = contentsDigest
        self.difference = difference
        self.action = action
        self.reason = reason
        self.error = error
        self.isConflict = isConflict
    }
}

/// How far a running `syncCompare` is.
public struct SyncCompareProgress: Codable, Sendable, Equatable {
    public var requestID: RequestID
    public var itemsCompared: Int
    public var currentPath: VFSPath  // below both roots

    public init(requestID: RequestID, itemsCompared: Int, currentPath: VFSPath) {
        self.requestID = requestID
        self.itemsCompared = itemsCompared
        self.currentPath = currentPath
    }
}

public struct SyncPlanPage: Codable, Sendable, Equatable {
    public var entries: [SyncPlanEntry]
    public var hasMore: Bool

    public init(entries: [SyncPlanEntry], hasMore: Bool) {
        self.entries = entries
        self.hasMore = hasMore
    }
}
