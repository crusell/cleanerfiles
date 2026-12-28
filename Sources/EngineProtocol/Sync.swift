import Foundation
import VFS

// Placeholders: roadmap tasks M4-T01 and M4-T03 fill in the fields of transfers.md section 18.2.

public struct SyncSpec: Codable, Sendable, Equatable {
    public var left: Location
    public var right: Location

    public init(left: Location, right: Location) {
        self.left = left
        self.right = right
    }
}

public struct SyncPlan: Codable, Sendable, Equatable {
    public var id: SyncPlanID
    public var spec: SyncSpec

    public init(id: SyncPlanID, spec: SyncSpec) {
        self.id = id
        self.spec = spec
    }
}

public struct SyncPlanEntry: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case copyToRight, copyToLeft, deleteLeft, deleteRight, skip
    }

    public var index: Int
    public var action: Action

    public init(index: Int, action: Action) {
        self.index = index
        self.action = action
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
