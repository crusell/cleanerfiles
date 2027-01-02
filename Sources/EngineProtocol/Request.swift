import Foundation
import VFS

/// What the app sends. `listingBatch`, `measureTreeProgress`, `syncCompareProgress` and `cancelRequest` refer to the
/// request by its id.
public struct RequestMessage: Codable, Sendable, Equatable {
    public var id: RequestID
    public var request: Request

    public init(id: RequestID, request: Request) {
        self.id = id
        self.request = request
    }
}

public enum Request: Codable, Sendable, Equatable {
    case hello(Hello)  // the first message of a session
    /// The pin is the SHA-256 of the leaf certificate for which the user accepted an exception (security.md section 7.2).
    case connect(ConnectionSpec, certificatePin: Data?)
    case disconnect(ConnectionID)
    case list(Location, cursor: String?)  // the cursor is opaque; v1 always sends nil
    case stat(Location, followSymlinks: Bool)
    case capabilities(Location)
    case submit(JobSpec)
    case pause(JobID)
    case resume(JobID)
    case cancel(JobID)
    case resolveConflict(ConflictResolution)
    case syncCompare(SyncSpec)
    /// Runs as a job whose `JobID` is the id of this request, so the app can follow its `jobProgress`.
    /// `discardingChanges`: the file of the server takes the place of an edit copy with unsent changes, which stays if the
    /// download fails.
    case fetchToCache(Location, purpose: CachePurpose, discardingChanges: Bool = false)
    /// Takes one purpose of the file away. It is deleted when none is left and an edit copy has no unsent changes, or they
    /// are to be discarded.
    case removeFromCache(Location, purpose: CachePurpose, discardingChanges: Bool)
    case openTerminalInfo(ConnectionID)
    case measureTree(Location)
    case listSSHConfigHosts
    case listJobs
    case jobItems(JobID, page: Int)
    case retryFailed(JobID)
    case removeJobs([JobID])  // only terminal jobs
    case reorder(JobID, before: JobID?)  // nil means last
    case syncPlanPage(SyncPlanID, page: Int)
    case discardSyncPlan(SyncPlanID)
    case probeFullDiskAccess
    case makeName(FileSystemID, String)
    case listKnownHosts
    case forgetKnownHost(KnownHost)
    case recentLog(limit: Int)
    case terminalOpened(ConnectionID)
    case terminalClosed(ConnectionID)
    case prepareShutdown
    case updateSettings(EngineSettings)
    case cancelRequest(RequestID)  // stops a running `list`, `measureTree`, `fetchToCache` or `syncCompare`
}

public struct Hello: Codable, Sendable, Equatable {
    public var sshAuthSock: String?
    public var supportDirectory: String
    public var cacheDirectory: String
    public var settings: EngineSettings

    public init(sshAuthSock: String?, supportDirectory: String, cacheDirectory: String, settings: EngineSettings) {
        self.sshAuthSock = sshAuthSock
        self.supportDirectory = supportDirectory
        self.cacheDirectory = cacheDirectory
        self.settings = settings
    }
}

public struct HelloReply: Codable, Sendable, Equatable {
    public var processID: Int32

    public init(processID: Int32) {
        self.processID = processID
    }
}

/// The engine's answer to a `Request`.
public enum Reply: Codable, Sendable, Equatable {
    case done
    case failure(VFSError)
    case hello(HelloReply)
    /// Sent after the last `listingBatch`, but it can overtake the last batches. The listing is complete only
    /// when `batchCount` batches have arrived.
    case list(batchCount: Int)
    case entry(Entry)
    case capabilities(Capabilities)
    case name(FileName)
    case jobID(JobID)
    case jobs([Job])
    case jobItems(JobItemPage)
    case cachedFile(CachedFile)
    case terminalInfo(TerminalInfo)
    case treeSize(TreeSize)
    case sshConfigHosts([String])
    case syncPlan(SyncPlan)
    case syncPlanPage(SyncPlanPage)
    case fullDiskAccess(FullDiskAccess)
    case knownHosts([KnownHost])
    case logLines([LogLine])
}
