import VFS

/// What the pool knows of one file system.
package struct SessionStatus: Sendable, Equatable {
    package var isConnected: Bool
    /// Nil if the file system has no limit of its own, like the local one.
    package var transferSlots: Int?
    package var canResumeRead: Bool
    package var canResumeWrite: Bool
    /// The pool must fill it from `Capabilities.bulkRemove` of the file system and from nothing else: the queue then
    /// removes files with `removeMany`, which other file systems do not have.
    package var canRemoveMany: Bool
    /// The pool must fill it from `Capabilities.maxConcurrentOperations` and from nothing else: a file is then copied
    /// within the connection with two sessions, because one cannot read and write at the same time.
    package var doesOneThingAtATime: Bool

    package init(
        isConnected: Bool, transferSlots: Int?, canResumeRead: Bool, canResumeWrite: Bool, canRemoveMany: Bool,
        doesOneThingAtATime: Bool = false
    ) {
        self.isConnected = isConnected
        self.transferSlots = transferSlots
        self.canResumeRead = canResumeRead
        self.canResumeWrite = canResumeWrite
        self.canRemoveMany = canRemoveMany
        self.doesOneThingAtATime = doesOneThingAtATime
    }
}

/// A session that one run has to itself until it calls `close`.
package struct TransferSession: Sendable {
    package let fileSystem: any FileSystem
    package let close: @Sendable () async -> Void

    package init(fileSystem: any FileSystem, close: @escaping @Sendable () async -> Void) {
        self.fileSystem = fileSystem
        self.close = close
    }
}

/// The pool (architecture.md section 6). It calls `TransferQueue.sessionsChanged()` after every change of a status.
package protocol SessionProvider: Sendable {
    /// Called often and from any isolation: answers at once from what is known.
    func status(of fileSystem: FileSystemID) -> SessionStatus
    /// The session for listings and single entries. It is shared, and its user does not close it.
    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem
    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession
    /// Another one for a run that has one already, also where the connection has only one transfer slot.
    func openSecondTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession
}

extension SessionProvider {
    package func openSecondTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        try await openTransferSession(fileSystem)
    }
}
