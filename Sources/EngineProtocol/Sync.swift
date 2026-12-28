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

public struct SyncPlanPage: Codable, Sendable, Equatable {
    public var entries: [SyncPlanEntry]
    public var page: Int
    public var hasMore: Bool

    public init(entries: [SyncPlanEntry], page: Int, hasMore: Bool) {
        self.entries = entries
        self.page = page
        self.hasMore = hasMore
    }
}
