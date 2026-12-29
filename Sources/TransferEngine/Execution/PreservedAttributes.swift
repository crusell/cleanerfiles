import EngineProtocol
import VFS

/// What a copy is to have of its source besides the content (transfers.md section 11), and how it gets that.
struct PreservedAttributes: Sendable {
    private let isDirectory: Bool
    private let capabilities: Capabilities
    private var modified: Timestamp?
    private var permissions: UInt16?
    private var isLocked = false
    /// Something was asked for that the destination cannot store.
    private(set) var isIncomplete = false

    /// Of `entry`, for a file or folder in a folder of the destination with these `capabilities`.
    init(of entry: Entry, _ work: ItemWork, for capabilities: Capabilities) async throws {
        let (source, from) = try work.requiredSource
        let (destination, _) = try work.requiredDestination
        isDirectory = entry.kind == .directory
        self.capabilities = capabilities
        let isLocal = source.id == .local && destination.id == .local

        if isLocal || work.spec.preserveModified, let date = entry.modified {
            if capabilities.setModified || !isDirectory && capabilities.setModifiedOnWrite {
                modified = date
            } else {
                isIncomplete = true
            }
        }
        if isLocal || work.spec.preservePermissions, let mode = entry.permissions?.mode {
            if capabilities.posixPermissions {
                var isOwn = isLocal
                if !isOwn { isOwn = try await source.capabilities(at: from.parent ?? from).posixPermissions }
                // Never the bits that let a file run as its owner.
                if isOwn { permissions = mode & 0o777 }
            } else if !isLocal {
                isIncomplete = true
            }
        }
        isLocked = isLocal && entry.isLocked
    }

    /// The date of a moved file that replaces one where the sink publishes. If the two are one object after all, only
    /// the new date tells before the source is removed (transfers.md section 6.3).
    mutating func leaveNewDate() {
        if modified != nil { isIncomplete = true }
        modified = nil
    }

    func adding(to options: WriteOptions) -> WriteOptions {
        var options = options
        if capabilities.setModifiedOnWrite { options.modified = modified }
        options.permissions = permissions.map { $0 | needed }
        return options
    }

    /// What is left to do when the file has its final name, or the folder all of its children. The lock goes last,
    /// because nothing can be changed after it.
    ///
    /// `isCloned`: the file system has copied all but the lock itself.
    func remaining(isCloned: Bool = false) -> [AttributeChanges] {
        var changes: [AttributeChanges] = []
        if !isCloned {
            if let modified, isDirectory || !capabilities.setModifiedOnWrite {
                changes.append(AttributeChanges(modified: modified))
            }
            if let permissions, isDirectory || isRestrictive {
                changes.append(AttributeChanges(permissions: permissions))
            }
        }
        if isLocked { changes.append(AttributeChanges(locked: true)) }
        return changes
    }

    /// Nothing more can be written after `remaining`.
    var stopsWriting: Bool { isLocked || isRestrictive }

    private var isRestrictive: Bool { permissions.map { $0 & needed != needed } ?? false }
    /// Without this the engine could not go on writing, or read its file back.
    private var needed: UInt16 { isDirectory ? 0o700 : 0o600 }
}
