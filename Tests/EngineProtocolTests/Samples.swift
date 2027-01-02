import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import VFS

/// Values of every message. In the full samples every optional is filled and no collection is empty, at every
/// depth, so that a walk with `Mirror` sees every type a message can carry.
enum Samples {
    // MARK: Requests

    static let requests: [Request] =
        [
            .hello(
                Hello(
                    sshAuthSock: "/tmp/agent.sock", supportDirectory: "/support", cacheDirectory: "/cache",
                    settings: settings)),
            .connect(connection, certificatePin: Data([0, 0xFF])), .disconnect(id), .list(location, cursor: "next"),
            .stat(connectionLocation, followSymlinks: true), .capabilities(archiveLocation),
            .pause(id), .resume(id), .cancel(id),
            .resolveConflict(ConflictResolution(jobID: id, itemID: 7, decision: .keepBoth, applyToAll: true)),
            .syncCompare(syncSpec), .fetchToCache(location, purpose: .preview),
            .removeFromCache(location, purpose: .edit, discardingChanges: true), .openTerminalInfo(id),
            .measureTree(location), .listSSHConfigHosts, .listJobs, .jobItems(id, page: 2), .retryFailed(id),
            .removeJobs([id]),
            .reorder(id, before: otherID), .syncPlanPage(id, page: 3), .discardSyncPlan(id), .probeFullDiskAccess,
            .makeName(.connection(id), "namn"), .listKnownHosts, .forgetKnownHost(knownHost), .recentLog(limit: 100),
            .terminalOpened(id), .terminalClosed(id), .prepareShutdown, .updateSettings(settings),
            .cancelRequest(id),
        ] + operations.map { .submit(jobSpec($0)) }

    static let operations: [JobSpec.Operation] = [
        .copy(sources: [source], destinationDirectory: location),
        .move(sources: [source], destinationDirectory: location),
        .delete(targets: [location]), .trash(targets: [location]),
        .renameBatch(directory: location, renames: [RenamePair(from: brokenName, to: name)]),
        .makeDirectory(at: location), .createFile(at: location),
        .createSymlink(links: [SymlinkSpec(at: location, target: "../target")]),
        .setAttributes(targets: [location], changes: attributeChanges),
        .syncExecution(plan: id, overrides: [SyncOverride(entryIndex: 4, action: .skip)]),
        .fetchToCache(source: location, purpose: .edit),
        .uploadEditedFile(
            cachedFile: "/cache/file", destination: location, baseline: snapshot, ifRemoteChanged: .overwrite),
    ]

    // MARK: Replies

    static let replies: [Reply] = [
        .done, .failure(.notFound(path)), .hello(HelloReply(processID: 501)), .list(batchCount: 3), .entry(entry),
        .capabilities(capabilities), .name(brokenName), .jobID(id), .jobs([job]),
        .jobItems(JobItemPage(items: [jobItem], hasMore: true)),
        .cachedFile(CachedFile(path: "/cache/file", snapshot: snapshot)),
        .terminalInfo(TerminalInfo(arguments: ["ssh", "example.org"])), .treeSize(treeSize),
        .sshConfigHosts(["work"]), .syncPlan(syncPlan),
        .syncPlanPage(SyncPlanPage(entries: [syncPlanEntry], hasMore: false)),
        .fullDiskAccess(.notGranted), .knownHosts([knownHost]), .logLines([logLine]),
    ]

    // MARK: Events and engine-initiated requests

    /// Every event but `unknown`.
    static let events: [EngineEvent] =
        [
            .listingBatch(ListingBatch(requestID: id, entries: [entry])),
            .jobProgress(
                JobProgress(
                    jobID: id, bytesDone: 1, bytesTotal: 2, itemsDone: 3, itemsTotal: 4, totalsAreEstimates: true,
                    bytesPerSecond: 5.5, secondsLeft: 6.25,
                    runningItems: [.init(name: name, bytesDone: 1, size: 2, state: .running)])),
            .jobStateChanged(jobStateChange),
            .conflictRaised(
                Conflict(
                    jobID: id, itemID: 7, kind: .partialExists, source: entry, destination: entry, remaining: 2,
                    canResume: true, sourceLocation: location, destinationLocation: connectionLocation,
                    isAboutOldFile: true, rememberedChoice: .resume)),
            .logLine(logLine), .connectionNotice(ConnectionNotice(connection: id, text: "Touch your security key")),
            .connectionNotice(
                ConnectionNotice(connection: id, kind: .hostKeyNotSaved(host: "example.org", port: 22))),
            .requestCancelled(id), .measureTreeProgress(MeasureTreeProgress(requestID: id, size: treeSize)),
            .syncCompareProgress(SyncCompareProgress(requestID: id, itemsCompared: 3, currentPath: path)),
            .certificatePinIsStale(id),
        ]
        + queueProblems.map { .queueProblem($0) }
        + connectionStates.map { .connectionStateChanged(ConnectionStateChange(connection: id, state: $0)) }

    static let queueProblems: [QueueProblem] = [
        .journalReplaced(oldJournal: "/support/old.sqlite"), .journalUnavailable(.timedOut),
        .cacheUnavailable(.timedOut),
    ]

    static let connectionStates: [ConnectionState] =
        [.connecting, .connected, .reconnecting(attempt: 2)] + disconnectReasons.map { .disconnected($0) }

    static let disconnectReasons: [DisconnectReason] = [
        .requested, .idle, .engineRestarted, .failed(.authenticationFailed(reason: "denied")),
    ]

    static let engineRequests: [EngineRequest] =
        [
            .needCredential(CredentialRequest(kind: .oneTimeCode, fileSystem: .connection(id), prompt: "Code")),
            .needCredential(
                CredentialRequest(
                    kind: .archivePassword, fileSystem: archiveLocation.fileSystem, prompt: "Password")),
            .confirmCertificate(
                CertificateRequest(
                    connection: id, host: "example.org", port: 443,
                    chain: [
                        CertificateSummary(
                            subject: "example.org", issuer: "CA", notBefore: date, notAfter: date,
                            sha256: Data([0, 0xFF]))
                    ],
                    problem: .untrustedIssuer)),
        ]
        + hostKeyStates.map {
            .confirmHostKey(
                HostKeyRequest(
                    connection: id, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
                    state: $0))
        }

    static let hostKeyStates: [HostKeyState] = [
        .unknown,
        .changed(
            TrustedHostKey(
                fingerprint: "SHA256:old", trustedAt: date, file: "known_hosts", line: 3, isReplaceable: true)),
    ]

    // MARK: Sparse samples, where nil or empty has a meaning

    static let sparseRequests: [Request] = [
        .list(location, cursor: nil), .reorder(id, before: nil),
        .hello(
            Hello(
                sshAuthSock: nil, supportDirectory: "/support", cacheDirectory: "/cache", settings: EngineSettings())),
        .connect(ConnectionSpec(id: id, name: "Work", protocol: .webdav, host: ""), certificatePin: nil),
    ]

    static let sparseReplies: [Reply] = [
        .jobItems(
            JobItemPage(
                items: [
                    JobItem(
                        id: 7, jobID: id, kind: .directory, action: .delete, source: location, destination: nil,
                        size: 0, bytesDone: 0, state: .pending, lastError: nil, conflict: nil, resultPath: nil,
                        resultSnapshot: nil,
                        wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil)
                ], hasMore: false)),
        .jobs([]),
    ]

    static let sparseEvents: [EngineEvent] = [
        .conflictRaised(
            Conflict(jobID: id, itemID: 7, kind: .remoteChanged, source: entry, destination: nil, remaining: 0)),
        .listingBatch(ListingBatch(requestID: id, entries: [])),
    ]

    // MARK: Parts

    static let id = UUID()
    static let counters = JobCounters(
        expansionComplete: true, itemsTotal: 9, itemsDone: 4, itemsFailed: 3, itemsSkipped: 2, bytesTotal: .max,
        bytesDone: 1, pendingDecisions: 1)
    static let summary = JobSummary(
        warned: 1, frequentErrors: [.init(error: .timedOut, count: 2)], warnings: ["attributesDropped"])
    static let settings = {
        var settings = EngineSettings()
        settings.speedLimit = 100
        settings.completedTransfers = .removeOnQuit
        return settings
    }()
    static let jobStateChange = JobStateChange(
        jobID: id, state: .paused, pauseReason: .destinationFull, counters: counters, changedDirectories: [location],
        summary: summary, rememberedChoices: [.fileExists: .skip], revision: 41)

    private static let otherID = UUID()
    private static let date = Date(timeIntervalSince1970: 1_798_000_000.125)
    private static let name = FileName(raw: Data("a".utf8))
    private static let brokenName = FileName(raw: Data([0x61, 0xFF]), display: "aÿ")
    private static let path = try! VFSPath(components: [name, brokenName])
    private static let location = Location(fileSystem: .local, path: path)
    private static let connectionLocation = Location(fileSystem: .connection(id), path: path)
    private static let archiveLocation = Location(fileSystem: .archive(container: connectionLocation), path: path)
    private static let timestamp = Timestamp(seconds: -1, nanoseconds: 5, precision: .nanosecond, zoneKnown: true)
    private static let snapshot = Snapshot(size: 10, modified: timestamp, etag: "etag")
    private static let source = SourceRef(location: location, newName: name)
    private static let syncSpec = SyncSpec(
        left: location, right: connectionLocation, mode: .mirror, direction: .rightToLeft, compareBy: .checksum,
        exclude: ["*.tmp"], includeHidden: false, trashLocalDeletions: false, preserveModified: false)
    private static let syncPlan = SyncPlan(
        id: id, spec: syncSpec, createdAt: date, reconnectedDuringCompare: true,
        counts: SyncPlan.Counts(copy: 1, update: 2, delete: 3, conflict: 4, identical: 5, error: 6, bytesToCopy: 7))
    private static let syncPlanEntry = SyncPlanEntry(
        index: 1, relativePath: [name, brokenName], rightPath: [brokenName, brokenName], kind: .directory, left: entry,
        right: entry, contents: SyncPlanEntry.Contents(items: 14, bytes: 8, excluded: 9, newest: timestamp),
        contentsDigest: .max, difference: .unreadable, action: .copyToRight, reason: "code",
        error: .permissionDenied(path), isConflict: true)
    private static let treeSize = TreeSize(bytes: 10, items: 2, unreadableDirectories: 1)
    private static let attributeChanges = AttributeChanges(
        modified: timestamp, created: timestamp, permissions: 0o644, owner: "root", group: "wheel", locked: true,
        tags: ["Red"])
    private static let entry = Entry(
        name: brokenName, kind: .symlink, size: 10, modified: timestamp, created: timestamp,
        permissions: POSIXPermissions(mode: 0o755, owner: "root", group: "wheel"), symlinkTarget: "a",
        isHidden: false, backendSpecific: ["ETag": "etag"])
    private static let capabilities = Capabilities(
        caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: true, sinkPublishesAtomically: false,
        bulkRemove: true, copyWithinFileSystem: false, checksums: [.sha256], setModifiedOnWrite: true,
        setModified: false, posixPermissions: true, symlinks: false, trash: true, freeSpace: false,
        maxConcurrentOperations: 4, readOnly: true, limited: false)
    private static let connection = ConnectionSpec.populated(id: id, groupID: otherID)
    private static let knownHost = KnownHost(
        hostPattern: "example.org", keyType: "ssh-ed25519", fingerprint: "SHA256:new", trustedAt: date)
    private static let logLine = LogLine(
        date: date, level: .warning, category: .sshTransport,
        segments: [
            .literal("text "), .value(.host("example.org")), .value(.user("me")), .value(.path("/srv")),
            .value(.serverText("busy")), .value(.public("22")),
        ])
    private static let job = Job(
        id: id, spec: jobSpec(operations[0]), priorityClass: .user, queuePosition: 1, groupID: otherID, state: .paused,
        pauseReason: .user, counters: counters, createdAt: date, startedAt: date, finishedAt: date,
        summary: summary, revision: 42, syncFolders: [location, connectionLocation])
    private static let jobItem = JobItem(
        id: 7, jobID: id, kind: .file, action: .copy, source: location, destination: connectionLocation, size: 10,
        bytesDone: 5, state: .needsDecision, lastError: .other(domain: "ftp", code: 550, message: "failed"),
        conflict: .init(
            kind: .partialExists, decision: .resume, canResume: true,
            earlier: .init(kind: .fileExists, decision: .replace, isAboutOldFile: true), isAboutOldFile: true),
        resultPath: path, resultSnapshot: snapshot,
        wasServerSide: false,
        verification: .downgraded(reason: "size only"), warnings: ["attributesDropped"],
        previousAttributes: attributeChanges)

    private static func jobSpec(_ operation: JobSpec.Operation) -> JobSpec {
        JobSpec(
            operation: operation, conflictPolicy: .overwriteIfNewer, verification: .checksum, preserveModified: false,
            preservePermissions: true, origin: .undo, showInQueue: false, destinationIsHeld: true)
    }
}

// MARK: Case names

// Each switch is exhaustive on purpose: a new case does not compile until it has a name, and the name makes
// `theSamplesCoverEveryCase` fail until the samples have the case too.

enum RequestName: String, CaseIterable {
    case removeFromCache, removeJobs, updateSettings
    case hello, connect, disconnect, list, stat, capabilities, submit, pause, resume, cancel, resolveConflict
    case syncCompare, fetchToCache, openTerminalInfo, measureTree, listSSHConfigHosts, listJobs, jobItems
    case retryFailed, reorder, syncPlanPage, discardSyncPlan, probeFullDiskAccess, makeName, listKnownHosts
    case forgetKnownHost, recentLog, terminalOpened, terminalClosed, prepareShutdown, cancelRequest

    init(_ request: Request) {
        self =
            switch request {
            case .hello: .hello
            case .connect: .connect
            case .disconnect: .disconnect
            case .list: .list
            case .stat: .stat
            case .capabilities: .capabilities
            case .submit: .submit
            case .pause: .pause
            case .resume: .resume
            case .cancel: .cancel
            case .resolveConflict: .resolveConflict
            case .syncCompare: .syncCompare
            case .fetchToCache: .fetchToCache
            case .openTerminalInfo: .openTerminalInfo
            case .measureTree: .measureTree
            case .listSSHConfigHosts: .listSSHConfigHosts
            case .listJobs: .listJobs
            case .jobItems: .jobItems
            case .retryFailed: .retryFailed
            case .reorder: .reorder
            case .syncPlanPage: .syncPlanPage
            case .discardSyncPlan: .discardSyncPlan
            case .probeFullDiskAccess: .probeFullDiskAccess
            case .makeName: .makeName
            case .listKnownHosts: .listKnownHosts
            case .forgetKnownHost: .forgetKnownHost
            case .recentLog: .recentLog
            case .terminalOpened: .terminalOpened
            case .terminalClosed: .terminalClosed
            case .prepareShutdown: .prepareShutdown
            case .cancelRequest: .cancelRequest
            case .removeFromCache: .removeFromCache
            case .removeJobs: .removeJobs
            case .updateSettings: .updateSettings
            }
    }
}

enum ReplyName: String, CaseIterable {
    case done, failure, hello, list, entry, capabilities, name, jobID, jobs, jobItems, cachedFile, terminalInfo
    case treeSize, sshConfigHosts, syncPlan, syncPlanPage, fullDiskAccess, knownHosts, logLines

    init(_ reply: Reply) {
        self =
            switch reply {
            case .done: .done
            case .failure: .failure
            case .hello: .hello
            case .list: .list
            case .entry: .entry
            case .capabilities: .capabilities
            case .name: .name
            case .jobID: .jobID
            case .jobs: .jobs
            case .jobItems: .jobItems
            case .cachedFile: .cachedFile
            case .terminalInfo: .terminalInfo
            case .treeSize: .treeSize
            case .sshConfigHosts: .sshConfigHosts
            case .syncPlan: .syncPlan
            case .syncPlanPage: .syncPlanPage
            case .fullDiskAccess: .fullDiskAccess
            case .knownHosts: .knownHosts
            case .logLines: .logLines
            }
    }
}

enum EventName: String, CaseIterable {
    case listingBatch, jobProgress, jobStateChanged, connectionStateChanged, conflictRaised, logLine
    case connectionNotice, requestCancelled, measureTreeProgress, syncCompareProgress, queueProblem
    case certificatePinIsStale

    /// nil for `unknown`, which no engine sends.
    init?(_ event: EngineEvent) {
        switch event {
        case .listingBatch: self = .listingBatch
        case .jobProgress: self = .jobProgress
        case .jobStateChanged: self = .jobStateChanged
        case .connectionStateChanged: self = .connectionStateChanged
        case .conflictRaised: self = .conflictRaised
        case .logLine: self = .logLine
        case .connectionNotice: self = .connectionNotice
        case .requestCancelled: self = .requestCancelled
        case .measureTreeProgress: self = .measureTreeProgress
        case .syncCompareProgress: self = .syncCompareProgress
        case .queueProblem: self = .queueProblem
        case .certificatePinIsStale: self = .certificatePinIsStale
        case .unknown: return nil
        }
    }
}

enum EngineRequestName: String, CaseIterable {
    case needCredential, confirmHostKey, confirmCertificate

    init(_ request: EngineRequest) {
        self =
            switch request {
            case .needCredential: .needCredential
            case .confirmHostKey: .confirmHostKey
            case .confirmCertificate: .confirmCertificate
            }
    }
}
