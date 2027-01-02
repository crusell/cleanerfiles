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

    /// `entry` is asked for only if more than the date is kept. Nil if it is not there. `capabilities` are those of the
    /// destination.
    init?(
        modified date: Timestamp?, isDirectory: Bool, _ work: ItemWork, for capabilities: Capabilities,
        entry: () async throws -> Entry?
    ) async throws {
        self.isDirectory = isDirectory
        self.capabilities = capabilities
        let (source, from) = try work.requiredSource
        let isLocal = try source.id == .local && work.requiredDestination.fileSystem.id == .local

        if isLocal || work.spec.preserveModified, let date {
            if capabilities.setModified || !isDirectory && capabilities.setModifiedOnWrite {
                modified = date
            } else {
                isIncomplete = true
            }
        }
        guard isLocal || work.spec.preservePermissions else { return }
        guard let entry = try await entry() else { return nil }
        isLocked = isLocal && entry.isLocked
        guard let mode = entry.permissions?.mode else { return }
        if !capabilities.posixPermissions {
            if !isLocal { isIncomplete = true }
        } else if try await isLocal ? true : source.capabilities(at: from.parent ?? from).posixPermissions {
            // Never the bits that let a file run as its owner.
            permissions = mode & 0o777
        }
    }

    /// An edited file keeps those that it has on the server.
    mutating func keepPermissions(of replaced: Entry) {
        // Never the bits that let a file run as its owner.
        if capabilities.posixPermissions { permissions = replaced.permissions.map { $0.mode & 0o777 } }
    }

    /// For a moved file that replaces one that can be itself, seen on another way. If it is, only the new date tells
    /// before the source is removed (transfers.md section 6.3).
    mutating func leaveNewDate() {
        if modified != nil { isIncomplete = true }
        modified = nil
    }

    func adding(to options: WriteOptions) -> WriteOptions {
        var options = options
        if capabilities.setModifiedOnWrite { options.modified = modified }
        if let permissions { options.permissions = permissions | needed }
        return options
    }

    /// Sets what is left when the file has its final name, or the folder all of its children. By then the data is
    /// complete, so what cannot be kept is a warning. Throws only what ends the run, and can then be called again.
    ///
    /// `isServerSide`: the file system has made the copy itself. The local one keeps all but the lock then, and a server
    /// nothing.
    func apply(
        to path: VFSPath, on destination: any FileSystem, _ work: ItemWork, isServerSide: Bool = false,
        _ details: inout ItemDetails
    ) async throws {
        let isCloned = isServerSide && destination.id == .local
        let isDateLost = isServerSide && !isCloned && modified != nil && !capabilities.setModified
        if isIncomplete && !isCloned || isDateLost { details.warn(ItemWarning.attributesDropped) }
        for change in remaining(isCloned: isCloned, isWritten: !isDirectory && !isServerSide) {
            do {
                try await destination.setAttributes(path, change)
            } catch {
                if work.isEnded(by: error) { throw error }
                details.warn(ItemWarning.attributesDropped)
            }
        }
    }

    /// The lock goes last, because nothing can be changed after it. One by one, so that one that is refused does not
    /// take the others with it.
    private func remaining(isCloned: Bool, isWritten: Bool) -> [AttributeChanges] {
        var changes: [AttributeChanges] = []
        if !isCloned {
            if let modified, isWritten ? !capabilities.setModifiedOnWrite : capabilities.setModified {
                changes.append(AttributeChanges(modified: modified))
            }
            if let permissions, !isWritten || isRestrictive {
                changes.append(AttributeChanges(permissions: permissions))
            }
        }
        if isLocked { changes.append(AttributeChanges(locked: true)) }
        return changes
    }

    /// Nothing more can be written after `apply`.
    var stopsWriting: Bool { isLocked || isRestrictive }

    /// Leaves out what `stopsWriting`.
    mutating func stayWritable() {
        guard stopsWriting else { return }
        if isRestrictive { permissions = nil }
        isLocked = false
        isIncomplete = true
    }

    private var isRestrictive: Bool { permissions.map { $0 & needed != needed } ?? false }
    /// Without this the engine could not go on writing, or read its file back.
    private var needed: UInt16 { isDirectory ? 0o700 : 0o600 }
}
