import EngineProtocol
import VFS

/// What the comparison of a sync found where an item works, so that the performer can look again just before it acts
/// (transfers.md section 18.6). An item that has it is one entry to the queue, also a folder.
package struct SyncExpectation: Codable, Sendable, Equatable {
    package struct Seen: Codable, Sendable, Equatable {
        package var kind: Entry.Kind
        package var snapshot: Snapshot
        /// Nil if unknown, or if it is no link.
        package var linkTarget: String?
        /// Only of a folder that is one entry.
        package var contents: SyncPlanEntry.Contents?
        /// As in `SyncPlanEntry`. Nil if unknown.
        package var contentsDigest: UInt64?

        package init(
            kind: Entry.Kind, snapshot: Snapshot, linkTarget: String? = nil, contents: SyncPlanEntry.Contents? = nil,
            contentsDigest: UInt64? = nil
        ) {
            self.kind = kind
            self.snapshot = snapshot
            self.linkTarget = linkTarget
            self.contents = contents
            self.contentsDigest = contentsDigest
        }
    }

    /// One item of a folder that is being removed. The names are below that folder.
    package struct Removable: Codable, Sendable, Equatable {
        package var names: [FileName]
        package var kind: Entry.Kind
        package var snapshot: Snapshot

        package init(names: [FileName], kind: Entry.Kind, snapshot: Snapshot) {
            self.names = names
            self.kind = kind
            self.snapshot = snapshot
        }
    }

    /// What is copied, or what is deleted.
    package var source: Seen
    /// The destination of a copy, or the counterpart of a deletion. Nil if nothing was there.
    package var other: Seen?
    /// Only of a deletion: where its counterpart is or would be.
    package var counterpart: Location?
    /// Set before the first removal in a folder.
    package var removal: [Removable]?

    package init(source: Seen, other: Seen?, counterpart: Location? = nil, removal: [Removable]? = nil) {
        self.source = source
        self.other = other
        self.counterpart = counterpart
        self.removal = removal
    }
}

/// Whether the lister of a sync leaves out `entry` of `directory`.
package typealias EntryFilter = @Sendable (_ entry: Entry, _ directory: Location) -> Bool
