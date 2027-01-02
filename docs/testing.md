# CleanerFiles: Test Strategy

Status: approved design, 2026-12-28, amended the same day after spikes S1, S2, S3, S5, S9, S10, S12, S13 and S14. The suites that exist are listed in section 3.2.
Audience: an engineer or agent who implements the tests and the test infrastructure and has seen no other project material. Read [architecture.md](architecture.md) sections 2 to 5 first.

This document builds on [architecture.md](architecture.md), which defines the process model, the module list and the `FileSystem` protocol. Where the two disagree, architecture.md wins and this document has a bug. The decisions behind this document are recorded in [ADR 0014](adr/0014-test-infrastructure.md) (test infrastructure) and [ADR 0016](adr/0016-toolchain-and-dependency-policy.md) (toolchain). Facts about third-party tools come from [research/testing.md](research/testing.md). A fact followed by "(unverified)" was not checked against a primary source and must be checked before anyone relies on it.

## 1. Terms

- **Portable module**: a module marked "portable" in architecture.md section 3. It must build and pass its tests on Linux arm64 as well as on macOS.
- **Suite**: a Swift Testing `@Suite` type. **Test**: a Swift Testing `@Test` function.
- **Tier** (or **layer**): a group of suites that needs the same environment and runs at the same moment (section 2).
- **Test server**: a real server program (for example OpenSSH `sshd`) that the tests connect to. It runs in a container, or as a native macOS binary in the macOS smoke tier.
- **Compose stack**: all test servers described by `Tests/Servers/compose.yaml` and started with `docker compose`.
- **Endpoint**: one `host:port` at which a test reaches one test server configuration.
- **toxiproxy**: a TCP proxy by Shopify that sits between the tests and the test servers. A **toxic** is one fault that toxiproxy applies to a proxied connection (delay, reset, byte limit and so on).
- **Transcript server**: an in-process fake server from `TestSupport` that replays a scripted dialogue on a loopback socket.
- **Conformance suite**: the set of checks in `TestSupport` that every `FileSystem` implementation must pass (section 4.2).
- **Scratch directory**: a directory with a unique name that one test creates on a server, uses, and deletes.
- **Seed tree**: a fixed set of files and directories that every test server contains at start, used by read-only checks.

## 2. Test pyramid

Durations are targets for a complete run of the tier on the named machine, not measurements.

| ID | Tier | Suite prefix | What it proves | Where it runs | When | Target duration |
|---|---|---|---|---|---|---|
| L0 | Unit | `Unit_` | Parsers, codecs, signers, state machines and engine logic are correct for given bytes and given in-memory file systems. No sockets, no disk outside the temporary directory. | macOS and Linux arm64 | every push | 30 s |
| L1 | Transcript | `Transcript_` | Protocol clients behave correctly against scripted dialogues that real servers will not produce on demand (odd FTP dialects, active mode, HTTP error replies). Loopback sockets only. | macOS and Linux arm64 | every push | 90 s |
| L2 | Local disk | `LocalDisk_` | `LocalFS` is correct on real volumes: APFS, case-sensitive APFS, HFS+, exFAT, read-only volumes, permissions, clones, FSEvents. On Linux, the portable core of `LocalFS` (architecture.md section 3) passes the conformance suite on a temporary directory (`LocalDisk_Local_PortableConformance`). On macOS that suite leaves out C30, which would use the user's own Trash; `LocalDisk_Local_Conformance` runs it on disk images. | macOS for the volume suites; Linux arm64 for the portable-core suite | every push | 2 min |
| L3 | Integration | `Integration_` | Each backend passes the conformance suite and its protocol-specific checks against real servers in the compose stack. | Linux arm64 in CI; a developer Mac with Colima | every pull request | 6 min |
| L3m | macOS smoke | `Integration_` (same suites, fewer endpoints) | The macOS build of each backend works against real servers. Servers are native binaries because hosted macOS runners cannot run containers. | macOS | every pull request | 4 min |
| L4 | Fault | `Fault_` | Clients and the transfer engine behave as specified when the network or the server fails (section 8). | Linux arm64 in CI; a developer Mac with Colima | every pull request | 10 min |
| L5 | XPC | `XPC_` | `EngineClient` works against a real `CleanerFilesEngine.xpc` process, including engine crash and relaunch. | macOS only; `swift test --filter 'XPC_'` against the debug bundle built by `BUNDLE_CONFIG=debug scripts/bundle.sh` (section 12) | every pull request | 2 min |
| L6 | UI smoke | XCUITest bundle `UISmokeTests` in `Extensions/CleanerFilesExtensions.xcodeproj` | The assembled app launches and the main user journeys work end to end. Exists from roadmap milestone 8; before that the same journeys are checked by `Unit_App_` suites and manual steps (section 13). | macOS only | merge to main | 10 min |
| L7 | Nightly matrix | `Nightly_`, plus `Integration_` and `Fault_` against extra servers | Second and third server implementations per protocol, large files, soak runs and repetition runs that find intermittent failures. | Linux arm64 | nightly | 60 min |
| L8 | Performance | `Perf_` | The targets in architecture.md section 9 hold and do not regress (section 14). | the reference Mac | before each release and on demand | 10 min |
| L9 | Real cloud | `Cloud_` | SigV4 signing, multipart, copies and deletes work against real AWS S3 and Backblaze B2, and region redirects against AWS. | any machine with test credentials for one of them | weekly (AWS) | 5 min each |

Rules that follow from the pyramid:

1. A plain `swift test` with no arguments is always safe and fast. It runs L0, L1, L2 (on macOS) and whichever L3 suites find their servers. The tiers L4, L7, L8 and L9 are opt-in through an environment variable (section 3.3).
2. Tests never start or stop servers. The script `scripts/test-servers` does that (section 7). A suite whose server is absent is skipped, not failed.
3. A behaviour is tested at the lowest tier that can show it. A parser bug must be reproducible in L0 from a fixture file; a real server is used only for behaviour that depends on a real implementation.
4. CI runs on GitHub Actions, for tests only (decided by the product owner on 2026-12-28; [roadmap.md](roadmap.md) section 6, Q3). Every tier still has a local command (section 18), and CI only calls the same commands (section 19). Releases are made locally and are not a CI job.
5. A plain `swift test` also runs the `XPC_` suites when it finds a debug bundle, and skips them when it does not (section 12).

## 3. Suite naming, filtering and server discovery

### 3.1 Why names carry the tier

Swift 6.4, which ships with Xcode 27, cannot select tests by tag on the command line. `swift test --filter tag:...` arrives in Swift 6.5 (proposal ST-0025). Until then `swift test --filter` takes a regular expression that is matched against the test identifier, so the tier and the protocol are encoded in the suite name. Suites also carry tags (`.unit`, `.integration`, `.fault`, `.sftp` and so on) so that Xcode test plans can select by tag today and the command line can do so after the move to Swift 6.5.

### 3.2 Scheme

Every top-level suite type is named `<Tier>_<Area>_<Subject>`.

- `<Tier>` is one of `Unit`, `Transcript`, `LocalDisk`, `Integration`, `Fault`, `XPC`, `Nightly`, `Perf`, `Cloud`.
- `<Area>` is one of `VFS`, `SSH`, `SFTP`, `SCP`, `FTP`, `HTTP`, `S3`, `WebDAV`, `Archive`, `Local`, `Transfer`, `Sync`, `Engine`, `Security`, `App`.
  - `App` covers the app-side modules `AppCore`, `ConnectionStore`, `Credentials`, `PaneUI`, `AppUI` and `TerminalUI`; their unit suites are named `Unit_App_<Subject>`, for example `Unit_App_ConnectionStoreLibrary`. The connection types themselves are in `VFS`, so their suites are `Unit_VFS_ConnectionSpec` and `Unit_VFS_ConnectionValidation`.
  - `Engine` covers `EngineProtocol`, `EngineService` and `EngineClient`. `SSH` covers `SSHTransport`, `HTTP` covers `HTTPTransport`, `Local` covers `LocalFS`, `VFS` covers `VFS`, `Diagnostics` and `TestSupport`, and `Security` is for the cross-cutting suites of section 15, whichever test target holds them.
- `<Subject>` is free text in UpperCamelCase, for example `Codec`, `ListParser`, `Conformance`, `Resume`.

Examples: `Unit_SFTP_Codec`, `Unit_FTP_ListParser`, `Unit_App_Settings`, `Transcript_FTP_ActiveMode`, `Integration_SFTP_Conformance`, `Fault_FTP_Resume`, `XPC_Engine_RoundTrip`, `Perf_Local_Listing`.

The UI smoke tier (section 13) is XCUITest, not Swift Testing, and is outside this scheme: it is selected by the scheme `UISmokeTests` of the extensions' Xcode project, and its ten tests are referred to by their number in section 13.

Constraints: a tier word followed by an underscore appears nowhere except at the start of a suite name. Suites may contain nested suites, but the top-level name carries the tier and area. Each module has one test target named `<Module>Tests` in `Tests/<Module>Tests/`; a test target may contain suites of several tiers.

Suites that exist (2026-12-30): `Unit_VFS_Types`, `Unit_VFS_Errors`, `Unit_VFS_ConnectionSpec`, `Unit_VFS_ConnectionValidation`, `Unit_VFS_Dates`, `Unit_VFS_HTTPOptions`; in `Tests/TestSupportTests/` `Unit_VFS_InMemoryFileSystem`, `Unit_VFS_InMemoryConformance`, `Unit_VFS_ConformanceProof`, `Unit_VFS_ConformanceContext`, `Unit_VFS_SyntheticFileSystem`, `Unit_VFS_SeededContent`, `Unit_VFS_TreeBuilder`, `Unit_VFS_FaultyFileSystem`, `Unit_VFS_ManualClock`, `Unit_VFS_ListingFileSystem`, `Unit_VFS_TestEndpoints`, `Unit_VFS_ServerEvidence`, `Unit_VFS_SeedScript`, `Unit_VFS_TestServersScript`, `Unit_VFS_TestFaultScript`, `Unit_VFS_Toxiproxy`, `Unit_VFS_ComposeStack`, `Unit_VFS_CancellableWait`, `Unit_VFS_LoopbackSSHServer` (macOS only), `Unit_VFS_FaultTier`, `Unit_VFS_FTPServerFiles`, `Unit_VFS_HTTPServerFiles`, `Fault_SSH_Harness`, `Fault_FTP_Harness`, `Fault_FTP_Fragments`, `Fault_FTP_Resume`, `Fault_FTP_Truncation`, `Fault_FTP_Bandwidth`, `Fault_FTP_DataTLS`, `Fault_FTP_DiskFull`, `Fault_FTP_AuthExpiry`, `Fault_FTP_PassivePorts`, `Fault_FTP_Blackhole`, `Fault_FTP_SlowClose`, `Fault_FTP_Stall` and `Fault_FTP_ServerRestart` (in `Tests/FTPBackendTests/`), `Fault_FTP_Certificates`, `Fault_FTP_Pool` and `Fault_FTP_RateLimit` (in `Tests/EngineServiceTests/`, `TerminalUI`), `Unit_VFS_ScratchDirectory`, `Unit_VFS_Fixtures`, `Unit_VFS_Digest`, `Unit_VFS_DiskFileSystem`, `Unit_VFS_Transcript`, `Transcript_FTP_Harness` and `Transcript_HTTP_Harness`; `LocalDisk_Local_DiskImages`, `LocalDisk_Local_Listing`, `LocalDisk_Local_Conformance`, `LocalDisk_Local_PortableConformance`, `LocalDisk_Local_ListingAgreement`, `LocalDisk_Local_EdgeCases`, `LocalDisk_Local_Attributes`, `LocalDisk_Local_Mutations`, `LocalDisk_Local_Quarantine`, `LocalDisk_Local_StoredName`, `LocalDisk_Local_FreeSpace`, `Unit_Local_BlockingReads`, `Unit_Local_BulkRecords`, `Unit_Local_EntryMaker`, `Unit_Local_ErrorMapping`, `Unit_Local_MakeName`, `Unit_Local_Checksum`, `Unit_Local_RenameRelation`, `Unit_Local_ShareMounter`, `LocalDisk_Local_Coordination`, `Integration_Local_SMBMount`, `Unit_Local_NetworkVolumes`, `Unit_Local_PrivacyDenial`, `Unit_Local_FolderBookmark`, `LocalDisk_Local_FolderBookmark` and `LocalDisk_Local_PaneRefresh` (in `Tests/AppCoreTests/`); `Unit_Engine_Messages`, `Unit_Engine_Routing`, `Unit_Engine_IdleExit`, `Unit_Engine_RuntimeDirectory`, `Unit_Engine_OpenFileLimit`, `Unit_Engine_XPCPeer`, `Unit_Engine_EngineConnection`, `Unit_Engine_Client`, `Unit_Engine_ClientSession`, `Unit_Engine_RelaunchPolicy`, `Unit_Engine_EngineRequests`, `Unit_Engine_PromptBroker`, `Unit_Engine_CredentialReply`, `Unit_Engine_KnownHosts`, `Unit_Engine_ClientRequestIDs`, `Unit_Engine_RemoteFileSystem`, `Unit_Engine_DebugFileSystem`, `Unit_Engine_DebugConnection`, `Unit_Engine_Jobs` (job requests, their order, the end and reopening, settings), `Unit_Engine_JobsAtExit`, `Unit_Engine_JobSessions`, `Unit_Engine_SyncJobs`, `Unit_Engine_Pool`, `Unit_Engine_PoolSessions`, `Unit_Engine_PoolReconnection`, `Unit_Engine_PoolRouting`, `Unit_Engine_PoolWaiting`, `Unit_Engine_PoolSSHProcess`, `Unit_Engine_PoolSecondSession`, `Unit_Engine_FTPLink`, `Unit_Engine_FTPPool`, `Unit_Engine_FTPPoolServer`, `Integration_FTP_Pool` (in `Tests/EngineServiceTests/`; the same rules run without containers in `Unit_Engine_FTPPool`), `Integration_Transfer_LocalToSFTP`, `Integration_Transfer_FetchToCache`, `Integration_Transfer_RemoteToRemote` (in `Tests/EngineServiceTests/`), `Unit_Engine_SSHConfigHosts`, `Unit_Engine_SFTPLink` (starts `sshd` with `LoopbackSSHServer`; skipped without `/usr/sbin/sshd`), `Unit_Engine_ProbeBridge`, `Unit_Engine_PooledFileSystem`, `Unit_Engine_ConnectionPrompts`, `Unit_Engine_CertificateTrust`, `Unit_Engine_Cache`, `Unit_Engine_CacheRequests`, `Unit_Engine_Archives`, `Integration_Archive_RemoteContainer` (in `Tests/EngineServiceTests/`; the same walk runs without a server in `Unit_Engine_Archives`), `Unit_Engine_SystemTrust`, `Unit_Engine_SSHPrompts`, `Unit_SSH_ConnectionLoss`, `Integration_SSH_Pool`, `Integration_SSH_Terminal`, `Integration_SSH_TerminalShells` (bash 5, fish and tcsh of `sshd-nosftp`), `Unit_Engine_TreeMeasurement`, `Unit_Engine_SyncRequests`, `Unit_Engine_ClientJobs`, `Unit_Engine_ClientSync`, `XPC_Engine_RoundTrip`, `XPC_Engine_EngineRequests`, `XPC_Engine_CrashRelaunch`, `XPC_Engine_EventCoalescing`, `XPC_Engine_Shutdown`, `XPC_Engine_MeasureTree`, `XPC_Engine_SyncPlan` and `XPC_Engine_SFTPListing`; `Unit_FTP_TLSSession`, `Unit_FTP_ReplyParser`, `Unit_FTP_ListParser`, `Unit_FTP_ControlTLS`, `Unit_FTP_TLSMinimum`, `Unit_FTP_DataAddress`, `Unit_FTP_DataConnection`, `Unit_FTP_DataTLS`, `Unit_FTP_SecureTransfer`, `Unit_FTP_DataCertificate`, `Unit_FTP_CertificateCheck`, `Integration_FTP_Certificates` (in `Tests/EngineServiceTests/`), `Unit_FTP_SessionOwnership`, `Unit_FTP_Reconnect`, `Unit_FTP_TransferServer`, `Integration_FTP_SessionReuse`, `Unit_FTP_Mapping`, `Transcript_FTP_Connection`, `Integration_FTP_Basics`, `Integration_FTP_Conformance`, `Transcript_FTP_Dialects`, `Transcript_FTP_Login`, `Transcript_FTP_TransferReplies`, `Transcript_FTP_PassiveMode`, `Transcript_FTP_ActiveMode`, `Transcript_FTP_DataSteps`, `Unit_SCP_ShellListing`, `Unit_SCP_ServerProbe`, `Unit_SCP_Quoting`, `Unit_SCP_Wire`, `Unit_SCP_TimeLimits`, `Unit_SCP_Capabilities`, `Unit_SCP_FileSystem`, `Fault_SCP_Reset`, `Fault_SCP_Blackhole`, `Transcript_SCP_Replies`, `Integration_SCP_Conformance`, `Integration_SCP_ShellInjection`, `Integration_SCP_Operations`, `Integration_SCP_Record` (only with `CFM_TEST_RECORD=1`), in `Tests/EngineServiceTests/` `Integration_SCP_Fallback`, `Fault_SCP_Fallback` and `Unit_Engine_NoSFTPMemory`, `Unit_WebDAV_Multistatus`, `Unit_WebDAV_Profiles`, `Unit_S3_XML`, `Unit_S3_SigV4`, `Unit_S3_Address`, `Unit_S3_PartSize`, `Transcript_S3_Operations`, `Transcript_S3_Multipart`, `Integration_S3_Basics`, `Integration_S3_Multipart`, `Integration_S3_Conformance`, `Integration_S3_CloudBodies`, `Unit_S3_CloudBuckets`, `Cloud_S3_Signing`, `Cloud_S3_Backblaze`, `Nightly_S3_LargeCopy`, `Fault_S3_Resume`, `Fault_S3_Blackhole`, `Fault_S3_Stall`, `Fault_S3_ServerRestart`, `Fault_S3_AuthExpiry`, `Fault_S3_RateLimit`, `Transcript_WebDAV_Operations`, `Transcript_WebDAV_Connect`, `Transcript_WebDAV_NextcloudChunks`, `Integration_WebDAV_Auth`, `Integration_WebDAV_Operations`, `Integration_WebDAV_Conformance`, `Fault_WebDAV_Reset`, `Fault_WebDAV_Blackhole`, `Fault_WebDAV_SlowClose`, `Fault_WebDAV_Truncation`, `Fault_WebDAV_DiskFull`, `Fault_WebDAV_Certificates`, `Integration_Transfer_FTPToWebDAV`, `Integration_WebDAV_Nextcloud`, on macOS `Integration_WebDAV_DigestAuth`, `Unit_HTTP_Transport`, `Transcript_HTTP_Errors`, on macOS `Unit_HTTP_BodyPipe`, `Unit_HTTP_RetryAfter`, `Unit_HTTP_ServerTrust`, `Transcript_HTTP_DigestChallenge`, `Transcript_HTTP_NTLMChallenge`, `Transcript_HTTP_DownloadBackPressure`, `Transcript_HTTP_DownloadCancel` and `Transcript_HTTP_SlowSourceRelay`, on Linux `Transcript_HTTP_RangedDownload`, and `Unit_Security_ListingTraversal` (FTP, SFTP, legacy SCP, WebDAV and S3); `Unit_SFTP_Codec`, `Unit_SFTP_DecoderFuzz`, `Unit_SFTP_Pipeline`, `Unit_SFTP_Session`, `Integration_SFTP_Session`, `Unit_SFTP_FileIO`, `Unit_SFTP_Mapping`, `Integration_SFTP_FileIO`, `Integration_SFTP_Conformance`, `Integration_SFTP_Links`, `Integration_Transfer_FTPToSFTP`, `Integration_Transfer_SFTPToS3` and `Integration_Transfer_Resume`, `Integration_Sync_LocalToSFTP`, `Integration_Sync_SFTPToSFTP`, `Integration_Sync_FTP`, `Integration_Transfer_CrashRecovery` (all in `Tests/SFTPBackendTests/`), `Fault_SFTP_Latency` (about 4 minutes), `Fault_SFTP_Bandwidth`, `Fault_SFTP_Fragments`, `Fault_SFTP_Reset`, `Fault_SFTP_Blackhole`, `Fault_SFTP_Stall`, `Fault_SFTP_DiskFull`, `Fault_Transfer_Cancellation` (also in `Tests/SFTPBackendTests/`), `Fault_Transfer_ServerRestart`, `Fault_SSH_Reconnection` and `Fault_SSH_AuthExpiry` (in `Tests/EngineServiceTests/`, because the pool is there) and `Perf_SFTP_Codec`; `Unit_Transfer_StateMachine`, `Unit_Transfer_JobModel`, `Unit_Transfer_Journal`, `Unit_Transfer_Expansion`, `Unit_Transfer_ExpansionIntoItself`, `Unit_Transfer_DirectoryOrder`, `Unit_Transfer_Scheduler`, `Unit_Transfer_SchedulerCleanUp`, `Unit_Transfer_SchedulerControl`, `Unit_Transfer_SchedulerItems`, `Unit_Transfer_SchedulerReadyItems`, `Unit_Transfer_SchedulerReopening`, `Unit_Transfer_SchedulerRunControl`, `Unit_Transfer_SchedulerSlots`, `Unit_Transfer_UploadEditedFile`, `Unit_Transfer_SecondSession`, `Unit_Transfer_SchedulerSpeedLimit`, `Unit_Transfer_DataPath`, `Unit_Transfer_HeldDestination`, `Unit_Transfer_DataPathCopy`, `Unit_Transfer_DataPathPrimitives`, `Unit_Transfer_DataPathQueue`, `Unit_Transfer_Resume`, `Unit_Transfer_Verification`, `Unit_Transfer_Attributes`, `Unit_Transfer_ResumeCorrectness`, `Unit_Transfer_BackPressure`, `Unit_Transfer_ConflictsAliasedFileSystem`, `Unit_Transfer_ConflictsLister`, `Unit_Transfer_ConflictsNames`, `Unit_Transfer_ConflictsPerformer`, `Unit_Transfer_ConflictsPolicies`, `Unit_Transfer_ConflictsQueue`, `Unit_Transfer_ConflictsRules`, `Unit_Transfer_ConflictsResume`, `Unit_Transfer_ConflictsScenarios`, `Unit_Transfer_ConflictsSecondRoute`, `Unit_Transfer_ConflictsTime`, `Unit_Transfer_Retry`, `Unit_Transfer_RetryPolicy`, `Unit_Transfer_RepeatedRun`, `Unit_Transfer_RepeatedRunQueue`, `Unit_Transfer_Summary`, `Unit_Transfer_OutcomeTally`, `Unit_Transfer_PartialDataOwners`, `Unit_Transfer_RemovalByKind`, `Unit_Transfer_DataPathReadOnlyRoot`, `Unit_Transfer_UploadOwnership`, `Unit_Transfer_UnansweredPublication`, `Unit_Transfer_Progress`, `Unit_Transfer_ThroughputMeter`, `Unit_Transfer_Recovery` with `Unit_Transfer_RecoveryJournal`, `Unit_Transfer_RecoveryQueue`, `Unit_Transfer_RecoveryPerformer`, `Unit_Transfer_RecoveryHalt`, `Unit_Transfer_RecoveryRetention` and `Unit_Transfer_RecoveryRows`, `Unit_Transfer_EndInOrder`, `Unit_Transfer_SyncItems`, `Unit_Transfer_RenameBatch`, `Unit_Engine_EventCoalescer` (in `Tests/TransferEngineTests/`), `Perf_Transfer_Journal`, `Perf_Transfer_Recovery` (P10), `Perf_Transfer_FirstByte` (P1 up to the first byte written, and its first part up to the hand-over of the first file) and `Perf_Transfer_SmallFiles` (P3, in `Tests/EngineServiceTests/`); `Unit_SSH_Arguments`, `Unit_SSH_ConfigHosts`, `Unit_SSH_AskpassClassifier`, `Unit_SSH_ChildProcess`, `Unit_SSH_ErrorMapping`, `Unit_SSH_HostResolution`, `Unit_SSH_PromptRouting`, `Unit_SSH_StaleMasters`, `Unit_SSH_KnownHosts`, `Unit_SSH_HostKeyFlow`, `Unit_SSH_ChangedHostKey`, `Integration_SSH_Auth`, `Integration_SSH_MasterLifetime`, `Integration_SSH_HostKey`, `Unit_SSH_AgentSocket`, `Integration_SSH_Agent`, `Integration_SSH_TOTP`, `Integration_SSH_Jump`, `Integration_SSH_Certificates`, `Fault_SSH_HostKey`, `Fault_SSH_HalfOpen`, `Unit_Security_AskpassSocket`; `Unit_Archive_Link`, `Unit_Archive_Index`, `Unit_Archive_Read`, `Unit_Archive_Sessions`, `Unit_Archive_Damaged`, `Unit_Archive_HostileBuilders`, `Integration_Archive_Conformance`, `Unit_Security_ArchiveTraversal` (in `Tests/ArchiveBackendTests/`) and `Perf_Archive_Index`; `Unit_App_ConnectionStoreLibrary`, `Unit_App_ConnectionStoreContents`, `Unit_App_ConnectionStoreExchange`, `Unit_App_ConnectionStoreFile`, `Unit_App_ConnectionStoreSecrets` and `Unit_App_ConnectionStoreIntegration`; `Unit_App_CredentialsReference`, `Unit_App_CredentialsBinding`, `Unit_App_CredentialsLifecycle`, `Unit_App_CredentialsSweep`, `Unit_App_CredentialsQueries`, `Unit_App_CredentialsErrors` and `Unit_App_CredentialsInMemoryKeychain`; `Unit_App_WindowModel`, `Unit_App_Commands`, `Unit_App_KeyBindings`, `Unit_App_NavigationHistory`, `Unit_App_Selection`, `Unit_App_ListingModel`, `Unit_App_Sorting`, `Unit_App_PaneState`, `Unit_App_PaneFolder`, `Unit_App_PaneSummary`, `Unit_App_TypedPath`, `Unit_App_PaneChrome`, `Unit_App_EventRouter`, `Unit_App_PromptCoordinator`, `Unit_App_PromptQueue`, `Unit_App_ConflictModel`, `Unit_App_ConflictSheet`, `Unit_App_ConflictSheetKeys`, `Unit_App_PromptSheets`, `Unit_App_PromptBanner`, `Unit_App_CredentialPrompts`, `Unit_App_TrustPrompts`, `Unit_App_CertificatePrompts`, `Unit_App_CredentialSheet`, `Unit_App_ListCells`, `Unit_App_ListDataSource`, `Unit_App_ListServices`, `Unit_App_ListSelection`, `Unit_App_PaneArea`, `Unit_App_OpenFromFinder`, `Unit_App_ServicesEntry`, `Unit_App_WindowLaunch`, `Unit_App_MenuBar`, `Unit_App_MenuItems`, `Unit_App_SheetKeys`, `Unit_App_GoCommands`, `Unit_App_Help`, `Unit_App_Restoration`, `Unit_App_QuickLookItems`, `Unit_App_QuickLookPlaceholder`, `Unit_App_QuickLookCache`, `Unit_App_RemoteEdit`, `Unit_App_RemoteEditPane`, `Unit_App_RemoteEditViews`, `Unit_App_FolderColumns`, `Unit_App_ColumnView`, `Unit_App_IconView`, `Unit_Sync_Compare`, `Unit_Sync_Rules`, `Unit_Sync_Exclusions`, `Unit_Sync_Reconnect`, `Unit_Sync_ExecutionPlan`, `Unit_Sync_Execution`, `Unit_Sync_ExecutionFolders`, `Unit_Sync_ExecutionRecovery`, `Unit_Sync_EdgeCases`, `Unit_Sync_Properties`, `Perf_Sync_Compare`, `Unit_App_ViewModeSwitch`, `Unit_App_Sidebar`, `Unit_App_StateViews`, `Unit_App_PaneKeyboard`, `Unit_App_TypeSelect`, `Unit_App_TypeIcons`, `Perf_App_PaneLoad`, `Perf_Local_Sorting` and `Unit_App_Entitlements`; `Unit_Security_Redaction`, `Unit_Security_CheckEntitlements`, `Unit_Security_BundleScript`, `Unit_Security_InfoPlists`, `Unit_Security_CommittedLibarchive` (the last four in `Tests/ScriptsTests/`), `Unit_App_MakeLargeFolder`, `Unit_App_Search`, `Unit_App_TabSearch`, `Unit_App_SearchFieldModel`, `Unit_App_Filter`, `Unit_App_ResultRows`, `Unit_App_SearchViews`, `Unit_App_TransferQueueModel`, `Unit_App_QuitGate`, `Unit_App_Eject`, `Unit_App_AppEngine`, `Unit_App_CopyToOtherPane`, `Unit_App_ServerTransfers`, `Unit_App_CommandCoverage`, `Unit_App_SelectByPattern`, `Unit_App_FocusRegions`, `Unit_App_MenuCommands`, `Unit_App_MenuCommandViews` (in `Tests/AppUITests/`), `Unit_App_FileCommands`, `Unit_App_DropToJob`, `Unit_App_Pasteboard`, `Unit_App_PromiseStaging` (in `Tests/AppCoreTests/` and `Tests/PaneUITests/`), `Unit_App_SpringLoading`, `Unit_App_DropController`, `Unit_App_FilePromises`, `Unit_App_PromisedItem`, `Unit_App_FileViewDrag`, `Unit_App_TabAndCrumbDrop`, `Unit_App_DragJourney`, `Unit_App_SidebarDrops`, `Unit_App_FileCommandAlerts`, `Unit_App_Undo`, `Unit_App_UndoBatchRename`, `Unit_App_BatchRename`, `Unit_App_BatchRenameModel`, `Perf_Local_BatchRenamePreview`, `LocalDisk_Transfer_SetAttributes`, `LocalDisk_Transfer_UndoTrash`, `LocalDisk_Transfer_RenameBatch` (in `Tests/AppCoreTests/`), `Unit_App_PreparedTransfers`, `Unit_App_TransferLists`, `Unit_App_TransferListStore` (in `Tests/ConnectionStoreTests/`), `Unit_App_SyncSession`, `Unit_App_SyncPreview`, `Unit_App_SyncCommands`, `Unit_App_SyncPresets` (in `Tests/AppCoreTests/` and `Tests/ConnectionStoreTests/`), `Unit_App_SyncWindow`, `Unit_App_SyncPreviewTable` (in `Tests/PaneUITests/` and `Tests/AppUITests/`), `Perf_App_SyncPreview`, `Unit_App_RenameEditor`, `Unit_App_InlineRename`, `Unit_App_Inspector`, `Unit_App_InspectorViews`, `Unit_App_ContextMenu`, `Unit_App_PaneRefresh`, `Unit_App_BottomPanel`, `Unit_App_TransferTexts`, `Unit_App_TransfersTable`, `Unit_App_TransferViews`, `Unit_App_TerminalSessions`, `Unit_App_TerminalPanel`, `Unit_App_PseudoTerminal`, `Unit_App_TerminalEmulator`, `Unit_App_TerminalPolicy`, `Unit_App_TerminalShells` (bash and zsh of the Mac), `Tests/TerminalUITests/`, `Unit_App_QuitPrompt`, `Perf_App_TransfersTable`, `Unit_App_SearchField`, `Unit_App_FilterBar`, `Unit_App_ResultList`, `Unit_App_SearchJourney`, `Unit_App_ParentRow`, `Unit_App_Settings`, `Unit_App_KnownHosts`, `Unit_App_SettingsWindow`, `Unit_App_ShortcutSettings`, `Unit_App_ShortcutsTab`, `Unit_App_Palette`, `Unit_App_PalettePanel`, `Unit_App_ConnectionEditor`, `Unit_App_ConnectionEditorOpening`, `Unit_App_ConnectionEditorView`, `Unit_App_UnencryptedWarning`, `Unit_App_UnencryptedWarning_Chrome`, `Unit_App_UnencryptedWarning_Indicator`, `Unit_App_UnencryptedSheet`, `Unit_App_ConnectionList`, `Unit_App_ConnectionsWindow`, `Unit_App_ConnectionPromptPresenter`, `Unit_App_TestConnection`, `Unit_App_QuickConnect`, `Unit_App_QuickConnectSheet`, `Unit_App_PaneStateRemote`, `Unit_App_PaneStateViews`, `Unit_App_ServerCommands`, `Unit_App_ConnectionBadge`, `Unit_App_SidebarServers` (in `Tests/AppCoreTests/` and `Tests/AppUITests/`), `LocalDisk_Local_Search` (also in `Tests/ScriptsTests/`), `XPC_Engine_BundleLayout`, `XPC_Engine_Service`, `XPC_Engine_Lifetime`, `XPC_Engine_PeerRequirement`, `XPC_Engine_AskpassPeer` and `XPC_Engine_AskpassGroup`, and one placeholder suite `Unit_<Area>_<Module>Placeholder` for each other module, which the module's first real suite replaces.

A suite that needs a window uses `OffscreenWindow` in `Tests/PaneUITests/`: borderless, outside every screen, never key or main, in a process that cannot be activated. Every test closes it with `close()`, which empties its tables before their views go. While one is open, a watchdog ends the process with exit code 3 when it uses more than 1.5 GB or the window is open longer than its deadline (120 s by default), because a busy main thread cannot stop itself. A posted event stops the run loop that is running; when that is the test runner's, the process ends with exit code 0 and cut-off output. Do not send mouse events to a table header; use the accessibility press. `click(following:mouseDown:)` beside `OffscreenWindow` gives a click a run loop of its own; each test that uses it is an exit test (`Unit_App_ListSelection`).

**Tags** that more than one test target uses are declared once, in `Sources/TestSupport/Tags.swift`. The test target of every module depends on `TestSupport`, so each can use them. A second `extension Tag` with the same name in a test target is a mistake: the two are different tags, so a selection by tag misses one of them.

### 3.3 Filter commands and opt-in variables

```sh
swift test --filter 'Unit_'                     # one tier
swift test --filter 'Unit_|Transcript_'         # two tiers
swift test --filter '_SFTP_'                    # one protocol, every tier that is enabled
swift test --filter 'Integration_SFTP_'         # one tier, one protocol
swift test --filter 'Integration_(FTP|WebDAV)_' # one tier, two protocols
swift test --filter 'Unit_FTP_ListParser'       # one suite
```

| Variable | Effect when set to `1` |
|---|---|
| `CFM_TEST_FAULT` | Enables `Fault_` suites. They change shared toxiproxy state, so they must not run in the same invocation as `Integration_` suites. |
| `CFM_TEST_NIGHTLY` | Enables `Nightly_` suites (soak and large-file runs) and the long runs of `Unit_SFTP_DecoderFuzz` and `Unit_Sync_Properties`, and the slow destination of `Integration_Transfer_RemoteToRemote`. |
| `CFM_PERF` | Enables `Perf_` suites. `CFM_PERF_STRICT=1` additionally turns the targets into hard failures (section 14). |
| `CFM_TEST_AWS_BUCKET`, `CFM_TEST_AWS_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | All four present: enables `Cloud_S3_Signing`. With `AWS_SESSION_TOKEN` as well, its requests carry that token. |
| `CFM_TEST_B2_BUCKET`, `CFM_TEST_B2_REGION`, `CFM_TEST_B2_KEY_ID`, `CFM_TEST_B2_APPLICATION_KEY` | All four present: enables `Cloud_S3_Backblaze`. Neither provider takes anything from the variables of the other. |
| `CFM_TEST_S3_RECORDINGS=<folder>` | The `Cloud_S3_` suites, and `Integration_S3_CloudBodies`, write the XML answers of the store there, without account data (section 18). |
| `CFM_TEST_REQUIRE_SERVERS` | A missing endpoint fails the suites that require it instead of skipping them (section 3.4). |
| `CFM_TEST_REQUIRE_BUNDLE` | A missing debug bundle fails the `XPC_` suites instead of skipping them (section 12). |
| `CFM_TEST_BUNDLE_SCRIPT` | Enables the four tests of `Unit_Security_BundleScript` that build a whole bundle or a release engine and search the executables for the marker `CFM_ADHOC_PEERS`. They take minutes and use the scratch path `.build/bundle-script`. |

### 3.4 Server discovery

`scripts/test-servers up` writes `Tests/Servers/.env.generated`, a file of `KEY=value` lines. It is listed in `.gitignore`. The keys are in section 6. `TestSupport.TestEndpoints` reads each key first from the process environment and, when it is not set there, from that file, which it locates relative to the package root. An empty value counts as no server, so the environment can also switch off a server that the file lists. A plain `swift test` and a test run inside Xcode therefore find the servers without a wrapper script, and CI can override single values through the environment.

Every suite that needs a server declares it with a trait, for example `.requires(.sshMain)`. The trait expands to `.enabled(if: TestEndpoints.sshMain != nil, "server sshMain not running")`. When a server is listed but stops answering during a run, the test calls `Test.cancel()` (Swift 6.3 and later) with the reason, so an absent server never shows up as a failure. In CI the variable `CFM_TEST_REQUIRE_SERVERS=1` reverses this: a missing endpoint that the started profile should provide is a failure, so a broken stack cannot produce a green run of skipped tests.

A scoping trait from `TestSupport` (Swift Testing `TestScoping`, Swift 6.1 and later) wraps every integration and fault test: it creates the scratch directory, runs the test, deletes the scratch directory and, in the fault tier, sends `POST /reset` to toxiproxy.

## 4. The `TestSupport` module

`TestSupport` is the portable module listed in architecture.md. It is a dependency of test targets only and is never linked into the app. It contains six things.

### 4.1 In-memory `FileSystem`

`InMemoryFileSystem` implements the whole `FileSystem` protocol in memory, including `makeName`, `createSymlink`, `removeMany`, `resumableWriteOffset`, `copyWithinFileSystem` with its `progress` closure, and `trash` returning the path in an in-memory Trash directory. `remove(_:isDirectory:)` fails when the kind is wrong, and several interrupted uploads of one path are kept side by side, each with its id. Its `Capabilities` value is a constructor argument (optionally a function of the path, to imitate local volumes that differ, since `capabilities(at:)` is asked per path), so one implementation can imitate a case-insensitive backend, a backend without resume, a read-only backend or a backend with day-precision timestamps. It is the reference implementation of the conformance suite: the suite is first run against it for every capability combination used by a real backend. Panes, the transfer engine and the sync engine are unit tested against it.

A second small implementation, `SyntheticFileSystem`, serves files whose content is computed from a seed and the byte offset, and accepts writes by hashing and counting the bytes without storing them. It makes 5 GB transfers possible without 5 GB of memory or disk. It lists its root in batches of 500, in a stream without back-pressure. On platforms without CryptoKit the hashes are pure Swift and slow in a debug build, so the 5 GiB write test uses 32 MiB there.

### 4.2 `FileSystem` conformance suite

The conformance suite is the main guarantee that panes, the transfer queue and sync never need to know which backend they talk to. Each backend test target declares one suite (`Integration_SFTP_Conformance`, `Integration_FTP_Conformance`, `LocalDisk_Local_Conformance`, `Unit_VFS_InMemoryConformance` and so on) that hands the suite a **subject**: a factory for a connected `any FileSystem`, a scratch directory path, and the path of the seed tree. The suite reads `capabilities(at:)` for the scratch directory and chooses, for each optional behaviour, between the "supported" check and the "must throw `VFSError.unsupported`" check. A backend can therefore not pass by claiming a capability it lacks, nor by silently ignoring an operation.

A subject may also supply a **writer**: a file system over the same storage that prepares and removes the files of the checks, for a file system under test that cannot write. C31 to C33 and the scratch directory of each check use it. `DiskFileSystem` in `TestSupport` is such a writer for the local disk. The `LocalFS` suites need no writer: `LocalFS` prepares the files of the checks itself. A subject may also declare **companions** (`isCompanion`): files that the volume itself adds beside others, such as `._name` on exFAT. The checks leave them out of listings. A subject whose folders exist only through what is in them declares **implied folders** (`hasImpliedFolders`); C22, C23 and C26 then check that behaviour instead. A subject whose server shows links but makes none declares `refusesToMakeLinks`, and the text that the server gives for the target of a seed link (`seedLinkTarget`); C09, C25 and C42 then check exactly that and are not skipped. By default a link can be made and keeps its text. `Unit_VFS_ConformanceProof` shows that a missing and a wrong declaration fail.

Every server configuration in section 6 that offers a full file system is a separate subject. The suite runs once per subject.

Behaviours checked (IDs are stable; a failing check is reported by ID):

| ID | Behaviour |
|---|---|
| C01 | `id` is stable across calls and equals the id the subject was created with. `capabilities(at:)` returns the same value on repeated calls for one path within one session, and a remote backend returns the same value for the root, the scratch directory and a missing path, `readOnly` excepted. |
| C02 | `list` of an empty directory finishes without yielding any entry. |
| C03 | `list` of the seed directory yields exactly the seed entries: no `.` or `..`, no duplicates, no entry missing, each with the correct `kind`. |
| C04 | `list` of a directory with 5,000 files yields all 5,000 across more than one batch, and the first batch arrives before the last entry has been read from the server. |
| C05 | `list` of a missing path fails with `notFound`; `list` of a file fails with `notADirectory`. The error arrives through the stream, not as a crash or an empty listing. |
| C06 | Cancelling the task that consumes `list` ends the stream within 1 s and leaves the session usable for the next call. |
| C07 | `stat` of a file returns the same `name`, `kind`, `size` and `modified` as the entry from `list` of its parent. `stat` may give a finer time (FTP: `MDTM` beside `LIST`), which must then lie within the minute or day that the listing gives. |
| C08 | `stat` of a missing path fails with `notFound`. `stat` of the root `/` succeeds and reports a directory. |
| C09 | With `symlinks` true: `stat(followSymlinks: false)` reports `symlink` with `symlinkTarget`, exactly the text of the link or the one that the subject declares (`seedLinkTarget`); `followSymlinks: true` reports the target; a dangling link fails with `notFound` only when followed; a link loop fails with an error and does not hang. |
| C10 | `openRead` at offset 0 returns the exact bytes for files of 0 bytes, 1 byte, 256 KiB minus 1, 256 KiB, 256 KiB plus 1 and 8 MiB (SHA-256 compared with the source). |
| C11 | `read(upTo:)` never returns more than `count` bytes, never returns empty `Data` before the end, and returns `nil` at the end and on every later call. |
| C12 | With `resumeRead` true: `openRead` at offsets 1, size minus 1 and size returns the exact remaining bytes. With `resumeRead` false: a non-zero offset fails with `unsupported`. |
| C13 | `openRead` of a missing path fails with `notFound`; of a directory fails with `isADirectory`. |
| C14 | `close` on a source that was read only partly returns within 10 s, and the session is usable afterwards. (A shared CI machine needed more than 1 s for a local file.) |
| C15 | `openWrite` with mode `.create` creates a file that is visible to `stat` after `finish`, with the exact bytes. On an existing path it fails with `alreadyExists` and leaves the existing file unchanged. |
| C16 | `openWrite` with mode `.truncate` replaces an existing file completely, including when the new content is shorter. |
| C17 | With `resumeWrite` true: mode `.resume(at: n)` on a file of length n appends; the result is byte-exact. `.resume(at:)` with an offset that differs from the current length fails and does not corrupt the file. With `resumeWrite` false, or with `sinkPublishesAtomically` true (only an interrupted write can be continued there, C44), it fails with `unsupported` and the file stays as it is, also when the id of an interrupted write beside it is given. |
| C18 | `abort` instead of `finish` leaves no complete file under the target name. A later `.create` on the same path succeeds or, where the backend keeps resumable state, `.resume` succeeds. |
| C19 | A zero-byte write (`openWrite` then `finish`) creates an empty file. |
| C20 | `WriteOptions.modified` is applied when `setModifiedOnWrite` is true: `stat` returns the timestamp to the precision the backend reports. When `setModifiedOnWrite` is false the option is ignored without error. |
| C21 | `WriteOptions.permissions` is applied when `posixPermissions` is true and ignored without error otherwise. |
| C22 | `openWrite` into a missing parent directory fails with `notFound`; onto an existing directory fails with `isADirectory`. With implied folders the first writes the file. |
| C23 | `createDirectory` creates one level. On an existing path it fails with `alreadyExists`; with a missing parent it fails with `notFound`, or with implied folders makes the parent a directory too. |
| C24 | `remove` deletes a file and deletes an empty directory. On a non-empty directory it fails with `directoryNotEmpty` and deletes nothing. On a missing path it fails with `notFound`. The same with `remove(_:isDirectory:)` and the right kind. |
| C25 | With `symlinks` true: `remove` of a symlink removes the link, not the target. If the subject declares `refusesToMakeLinks`, `createSymlink` fails with `unsupported`, nothing is at the name and the files beside it can still be read. |
| C26 | `rename` moves a file and moves a directory with its content. With `overwrite: false` and an existing target it fails with `alreadyExists` and changes nothing. With implied folders the rename of a directory fails with `unsupported` and changes nothing. |
| C27 | `rename` with `overwrite: true` replaces an existing file. With `atomicRename` true, a concurrent reader of the target sees either the complete old or the complete new content during 200 repetitions, never a missing or partial file. |
| C28 | `rename` of a missing source fails with `notFound`. `rename` of a path onto itself succeeds without change. |
| C29 | `setAttributes` changes the modification time (when `setModified`) and the mode bits (when `posixPermissions`); only the non-nil fields of `AttributeChanges` are applied; each unsupported change fails with `unsupported` naming the field and applies nothing. `setModified` and `setModifiedOnWrite` are checked independently (WebDAV with the Nextcloud profile declares only the second). |
| C30 | `copyWithinFileSystem`, `checksum`, `freeSpace` and `trash`: when the capability is declared, the operation works (copy is byte-exact and independent of the source afterwards; a `progress` closure, when the backend calls it, reports values that never decrease and never exceed the file size; checksum equals a locally computed value for each declared `ChecksumAlgorithm`; free space is greater than 0; a trashed item is gone from its directory and, when `trash` returns a path, the item is found at that path). When it is not declared, the operation fails with `unsupported`. |
| C31 | Timestamps: `modified` carries a precision. A file written "now" has a `modified` within 2 minutes of the test clock at second precision, or within the declared coarser precision. |
| C32 | Names round-trip by `raw` bytes: create, list and open files named with spaces, a leading dash, a leading dot, `#`, `%`, `?`, `&`, `+`, a backslash, a single quote, a double quote, a 200-byte name, composed Unicode (NFC "é"), decomposed Unicode (NFD "é") and a four-byte emoji. The listed `raw` equals the `raw` that was written, or the subject declares the server's documented normalisation and the suite checks exactly that. Writing a name that the subject declares as refused (`refusedNames`) fails with `nameInvalid`. |
| C33 | Case: when `caseSensitive` is true, `a.txt` and `A.txt` coexist with different content. When false, creating the second with `.create` fails with `alreadyExists`. |
| C34 | With `readOnly` true: every mutating call fails with `readOnly` and the seed tree is unchanged afterwards. |
| C35 | Permission errors: reading a file and listing a directory, both outside the seed tree, that the test user may not access fails with `permissionDenied` (skipped for backends without permissions). |
| C36 | Concurrency: `maxConcurrentOperations` operations (mixed `stat`, `list`, read and write) run at the same time on one session without error, and one more is queued or rejected with `serverBusy`, never deadlocked. |
| C37 | Cancellation (the first call may take up to 10 s): cancelling a task blocked in `read` or `write` returns within 1 s with `cancelled`, and the next call on the session succeeds or fails with `connectionLost` (which the pool handles), never hangs. |
| C38 | Error typing: no check above may be satisfied by `VFSError.other`. `isRetryable` is true exactly for `connectionLost`, `timedOut` and `serverBusy`. |
| C39 | Hidden files: `isHidden` is true for the dot-file in the seed tree; hidden entries are listed, not dropped. |
| C40 | A path component that contains `/` or a zero byte is rejected with `nameInvalid` before anything is sent to the server. |
| C41 | `makeName`: every name of C32 given as text produces a `FileName` whose `raw` creates a file that lists back with the same `raw`, and whose `display` equals the text (or the backend's documented normalisation of it). An empty name, `.`, `..`, a name containing `/` or a zero byte, a character the backend's encoding cannot represent and a name that the subject declares as refused fail with `nameInvalid`. `makeName` sends nothing to the server. |
| C42 | With `symlinks` true and `readOnly` false: `createSymlink(at:target:)` creates a link whose `stat(followSymlinks: false)` reports `symlink` with exactly the given target text, for a relative target, an absolute target and a target that does not exist. On an existing path it fails with `alreadyExists`. With `symlinks` false, or if the subject declares `refusesToMakeLinks`, it fails with `unsupported` and leaves nothing at the name. |
| C43 | With `bulkRemove` true: `removeMany` of 2,500 files (more than one server batch) removes them all and returns no failures; a call that includes a missing path and a path the test user may not delete returns the second with `permissionDenied` and removes the rest. The missing path either comes back with `notFound` or counts as removed, as DeleteObjects of S3 does; no other path comes back. With `bulkRemove` false it fails with `unsupported` and removes nothing. |
| C44 | `resumableWriteOffset`: when `sinkPublishesAtomically` and `resumeWrite` are both true, three interrupted writes of one path have three ids (`ByteSink.uploadID`, the same after `abort`), and for each it returns the byte count of its complete parts; for an unknown id, or one of another path, nil. `.resume(at:)` without an id fails with `unsupported`, `.truncate` without one leaves all three, and with one drops only that. `.resume(at:)` with the first id completes a byte-exact object, though a newer upload is there. Other backends have no `uploadID`, and return nil or fail with `unsupported`. |
| C45 | With `sinkPublishesAtomically` true: while a sink is open and after `abort`, `stat` and `list` do not show the target name; it appears only after `finish`. With it false, C18 applies. |
| C46 | Connect-time errors (run by the subject factory, not on a session): an unresolvable host name fails with `hostNotFound`, a closed port with `connectionRefused`; neither is `isRetryable`. |

Special subjects:

- `ArchiveBackend` is read-only. Its subject is a fixture archive that contains the seed tree, so C01 to C14, C31, C32, C34, C38 and C39 run and the write checks, C33 and C41 to C45 included, are replaced by C34. C35 is skipped with "no permissions" and C46 with "nothing to connect to". The suite runs for the browse session and for the transfer session. The backend must override the optional operations to throw `readOnly`, because the protocol defaults throw `unsupported` and C34 expects `readOnly`.
- `RemoteFileSystem` (the XPC proxy) is run with a read-only `InMemoryFileSystem` behind a real engine process, through `EngineProbe serve`. Its profile is C01 to C09, C31, C35, C38 and C39. architecture.md section 5 makes `openRead`, `openWrite` and every change deliberately unsupported on the proxy, so C10 to C22 are replaced by a check that `openRead` and `openWrite` fail with `unsupported`, and C32 by a check that the names of the seed tree keep their bytes through `list`, `stat` and `makeName`. Not run: C34, because it expects `readOnly` and the proxy answers `unsupported`; C36, because it reads and writes; C41, because it creates files (its `makeName` part is in the check of the names); C40 and C46, because they do not reach the proxy; and every other check that needs `openRead`, `openWrite` or a change. `Unit_Engine_RemoteFileSystem` covers the refused changes.
- `WebDAVBackend` runs against `httpd`, `nginx-dav`, `hacdias` and `sftpgo` (`Integration_WebDAV_Conformance`). All four declare `resumeWrite`, `setModified` and `freeSpace` false, and the composed form (NFC) that `makeName` gives, for C41 only. Beyond that a subject declares what its server does differently (protocols.md sections 8.4 and 8.6):

  | Server | Declared | Reason |
  |---|---|---|
  | `httpd` | no denied directory (C35) | It closes the connection without an answer. |
  | `nginx-dav` | `link-good` is a companion (C03, C07); no denied directory | It lists a link as a file, and answers `500` for the directory. |
  | `hacdias` | `link-good` is a companion | As above. |
  | `sftpgo` | the three links are companions; nothing denied, so C35 is skipped; `back\slash` is a refused name (C32, C41) | It lists broken links too, answers `500` for the denied file and a malformed `207` for the directory, and takes a backslash for a slash. |

- `S3Backend` runs against `seaweedfs`, and against `garage` with the nightly profile (`Integration_S3_Conformance`). Both subjects declare the same: `sinkPublishesAtomically`, `bulkRemove` and `resumeWrite` true with parts of 5 MiB, `setModified` false, implied folders, and the composed form (NFC) that `makeName` gives, for C41 only. The buckets start empty, so the suite uploads the seed tree itself, once per server. C09 and C25 (no links), C34 (writable) and C35 (no permissions) are skipped.

- `SFTPBackend` runs against `sshd-main`, `sshd-chroot` and `sftpgo` (`Integration_SFTP_Conformance`, serialised). All three declare a denied file and directory and the composed form (NFC) that `makeName` gives, for C41 only. `sftpgo` has no `atomicRename` and no `copyWithinFileSystem`, and declares `back\slash` as a refused name, `refusesToMakeLinks`, and `/seed/` before the target of each seed link. Only C34 (writable) and C45 (the sink does not publish atomically) are skipped.
- `FTPBackend` runs over plain FTP against `vsftpd-tls12`, `vsftpd-legacy`, `vsftpd-badpasv` and `sftpgo`, and over TLS against `vsftpd-tls13` and `vsftpd-implicit` (`Integration_FTP_Conformance`). Every suite that uses these servers is inside `Integration_FTP_Basics`, which is `.serialized`. FTP shows links but cannot create them, so `symlinks` is false and every link of the seed tree is a companion; `sftpgo` lists the links as files, and there `back\slash` is a refused name. `makeName` gives the composed form (C41 only). ProFTPD is not a subject: 1.3.9g of Alpine fails C16 (protocols.md section 6.8), and C17 and C18, because it refuses to resume uploads.

- Legacy SCP declares `limited: true`. The suite runs the checks its capabilities allow; the capability set itself is asserted against a fixed expected value in `Unit_SCP_Capabilities`, so a regression cannot hide behind a capability that was switched off. `Integration_SCP_Conformance` runs against `sshd-nosftp` (GNU `ls`) and `dropbear` (BusyBox), serialised, with the denied file and directory and the composed form of C41; C34 (read-only) and C45 (atomic publishing) are skipped by the capabilities.

### 4.3 Scripted transcript server

`TranscriptServer` listens on a loopback port chosen by the kernel and replays a transcript: a list of steps, each of which either expects a line from the client or sends bytes. It is built on POSIX sockets, carries plain TCP only, and needs no third-party package. A step can add a delay, split its bytes into fragments of a given size, or close the socket abruptly. An unexpected client line fails the test with the transcript position. A second listener plays FTP data connections, including the active-mode case in which the fake server dials the client.

Transcripts are text files under `Sources/TestSupport/Fixtures/transcripts/`. Example:

```text
# ftp/iis-msdos-listing.transcript
S: 220 Microsoft FTP Service
C: USER test
S: 331 Password required
C: PASS *
S: 230 User logged in.
C: SYST
S: 215 Windows_NT
C: PASV
S: 227 Entering Passive Mode ({data})
C: LIST
S: 125 Data connection already open; Transfer starting.
D: 12-28-26  09:15AM       <DIR>          reports
D: 12-27-26  04:02PM              1048576 archive.zip
D: close
S: 226 Transfer complete.
```

`C:` is an expected client line, compared byte for byte, so NFC and NFD names differ. `*` at the end of the line matches any argument that is not empty; elsewhere it is an ordinary character. `S:` is sent on the control connection and `D:` on the data connection. `R: n` receives n bytes from the client on the data connection, and `R: end` expects its orderly end; `finish()` returns all bytes received. One piece of `R: n` is at most 64 KiB, also with a larger `fragment`. HTTP transcripts have no `R:` steps. `{data}` is replaced by the data listener's address in `PASV` form, `{dataport}` by its port number and `{p1,p2}` by the port in `PASV` form alone, so that a reply can name another host. `{client}` at the end of a `PORT` or `EPRT` line makes the server dial the client for the next data connection, until a later reply with `{data}`, `{p1,p2}` or `{dataport}` cancels it. After `S: close` or `S: abort` only `D:` and `R:` steps may follow. The full format, with the options `delay` and `fragment`, is documented in `Fixtures/transcripts/ftp/example.transcript`. After the last step the client must close the connection and send nothing more. A suite always awaits `finish()`, also when its client failed: only `finish()` reports an unexpected line and its position. Hostile-server cases from security.md (traversal names, oversized messages, a disconnect in the middle of a transfer) are transcripts too. A wrong certificate and a changed host key or pin are simulated in two ways, and [security.md](security.md) section 16 says the same. For integration tests, the dedicated containers of section 6 are used: `vsftpd-selfsigned`, `vsftpd-wronghost`, `vsftpd-expired`, the `CFM_TEST_TLS_*` endpoints and the `ssh-swap` proxy (faults F13 and F14). For unit tests, where no real TLS or SSH handshake is needed, a scripted fake is used: the certificate decision logic in `EngineService` is fed scripted chain summaries and pins, and the host-key path is fed recorded askpass prompts and `ssh` error output from `Fixtures/askpass/` through a scripted `SSHChannelProvider`. The transcript server itself carries plain TCP only and never terminates TLS or SSH. `HTTPTranscriptServer` plays HTTP with the same expect and send steps, for S3 and WebDAV error cases (for example `503 SlowDown` with `Retry-After`, or an S3 multipart error document with status 200). It accepts several connections and compares the request line, the named headers and the body; `Fixtures/transcripts/http/example.transcript` documents the format.

### 4.4 Fault-injecting `FileSystem` wrapper

`FaultyFileSystem` wraps any `FileSystem` and applies a plan: fail the n-th call of a given operation with a given `VFSError`, fail a read or write after a given number of bytes, delay a call, return short reads, or run a hook at a byte count (used to kill the process in crash tests). It lets the transfer and sync engines be tested for every error path in L0 with no network.

### 4.5 Fixture builders and fixtures

- `TreeBuilder` creates a directory tree on any `FileSystem` from a compact description (names, sizes, timestamps, content seed) and can generate random trees from a seed for property-style tests.
- `Fixtures` gives access to the files under `Sources/TestSupport/Fixtures/`: `listings/` (FTP), `transcripts/`, `sftp/` (packet captures), `sigv4/`, `s3/` (recorded XML), `webdav/`, `askpass/`, `archives/`, `shell-ls/` (legacy SCP listings), `scp/` (one recorded transcript of the scp protocol).
- `TestEndpoints`, the `.requires(...)` trait, the scoping trait, a toxiproxy HTTP client of about 100 lines, and a helper that runs `docker compose` commands (pause, unpause, restart, exec) for the fault tier.

### 4.6 Listing file system and manual clock

`ListingFileSystem` wraps an `InMemoryFileSystem` and hands out each listing batch, the end of the stream included, only when the test releases it. It can also list batches that the test supplies, and `trapFromNowOn()` makes every later call of the `FileSystem` protocol stop the process with a message naming the call. `ManualClock` is a `Clock` that moves only when a test says so. Before a test advances it to wake a pause, the test calls `waitForSleeper()`: `sleep` runs off the main actor, and a sleeper that registers after the advance gets a later deadline.

## 5. Protocol unit tests (L0 and L1)

| Suite | What is tested | Input |
|---|---|---|
| `Unit_SFTP_Codec` | Every SFTP version 3 packet type, and from `M3-T13` every supported OpenSSH extension, encodes and decodes to an equal value (round trip). Packets split at every byte boundary decode to the same result. | Hand-written vectors plus packets captured in spike S4 from OpenSSH 10.0p2 and SFTPGo 2.7.6 under `Fixtures/sftp/`. |
| `Unit_SFTP_DecoderFuzz` | The decoder never crashes, never reads out of bounds, never buffers or reserves more than the codec's maximum packet size because of a length or count on the wire (checked by a manual sanitiser run with an allocation cap, not by the plain run) and reports malformed input as `protocolViolation`. Each run mutates the captured packets 100,000 times (bit flips, truncation, length-field changes, random insertions) from a fixed seed. The nightly tier runs 10,000,000 mutations from a random seed that is printed, so a failure is reproducible. | `Fixtures/sftp/` A seed repeats a run with the same version of the standard library. |
| `Unit_SFTP_Pipeline` | Replies in any order reach their callers; at most 64 requests or 8 MiB are outstanding; time-outs with a manual clock; cancellation while waiting, queued and sent; at most 127 discarded replies; every pending request fails once at the end of the channel; requests that are started now and waited for later, taking back those not yet sent, and the limit of 120 s for a slow request. | `ScriptedChannel`, an in-memory `SSHChannel`. Its waits fail after 30 s, because the time limit of a suite does not end a test that waits for a continuation. |
| `Unit_SFTP_FileIO` | Bytes in order although replies are not; short reads; the bounds of source and sink; the write modes; a prefix or nothing after a refused `WRITE`; `SFTPGapRecord`, also for a lost connection and a refused `fsync` or `CLOSE`; one `CLOSE` per handle; cancellation in every step of `finish`; the 500 ms of an abort. | `ScriptedFileServer`, a small SFTP server in memory behind a channel double. |
| `Unit_SFTP_Session` | `VERSION`, `limits@openssh.com`, request sizes and the home folder, and every failure on the way closes the channel. | The same double; the captured `VERSION` of OpenSSH. |
| `Unit_FTP_ReplyParser` | Single-line and multi-line replies, replies split across reads, a `226` that arrives before the `150`, `227` and `229` (PASV and EPSV) parsing including IPv6, `FEAT` and `MLST` fact lists, over-long lines rejected. | Inline vectors. |
| `Unit_FTP_ControlTLS` | Explicit and implicit FTPS: everything after `AUTH TLS` is encrypted, a refused `PROT P`, no `USER` to a server whose certificate is not trusted, and cancellation during the handshake. | `FTPSServer`, a control connection behind a local NIO TLS server. |
| `Unit_FTP_TLSMinimum` | A server with TLS 1.1 only is refused before `USER`, and one with TLS 1.2 is accepted, although the configuration allows TLS 1.0; explicit and implicit FTPS. | `FTPSServer`. |
| `Unit_FTP_TLSSession` | Session resumption on TLS 1.2 and 1.3, a session never leaves its control connection, the test hook that offers none, the same-certificate rule on a full handshake, and telling an alert of the server from our own findings. | A local NIO TLS server. |
| `Unit_FTP_DataAddress` | Where a passive connection goes, and the arguments of `EPRT` and `PORT`, IPv6 included. | Inline values. |
| `Unit_FTP_DataConnection` | One data connection: refused, ended early, the listener takes one connection and only from the peer, back-pressure in both directions, a reset is never the end, an upload closes only after the last flush. | A plain loopback socket. |
| `Unit_FTP_DataTLS` | TLS on one data connection, TLS 1.2 and 1.3: whole downloads and uploads with and without a resumed session, no close_notify is never the end, close_notify and then the end of TCP after the last flush of an upload, a rejected or different certificate before any byte, alerts during and after the handshake, ending during a silent handshake and after `finish`, active mode, back-pressure, and whether data was sent. | A local NIO TLS server; a plain loopback socket for a silent handshake. |
| `Unit_FTP_SecureTransfer` | Whole transfers of an FTPS session, passive and active, TLS 1.2 and 1.3: downloads, listings and uploads over resumed sessions, a missing close_notify, an upload that the server cuts, refusals, and a handshake that is never answered (cancellation within 1 s, the connect limit). | `FTPSTransferServer`. |
| `Unit_FTP_DataCertificate` | A data connection with a full handshake and another trusted certificate fails the transfer with `certificateRejected`, whatever the server replies, and no byte is sent or handed out; the same certificate is accepted. With a verifier: one exception covers the data connections, without a call when the session is resumed and with one after a full handshake; no reply hides its refusal; its time counts towards the limit of a connection. | `FTPSTransferServer` with a second certificate. |
| `Unit_FTP_CertificateCheck` | The verifier on the control connection, explicit and implicit FTPS: its decision and its error are those of the attempt; no `USER` before it; its time does not count; a cancellation or a lost connection ends it; a handshake that fails earlier never calls it; a reconnection says that it is one. | `FTPSServer`. |
| `Unit_Engine_CertificateTrust` | Each row of the exception table of security.md section 7.2, the pin, the event `certificatePinIsStale`, the changed certificate, no question in a reconnection, the time limit, cancellation, and the same through the FTP verifier. | An evaluation that the test decides; certificates made at run time. |
| `Unit_Engine_SystemTrust` | What the system evaluation reports for each kind of fault, several at once included, and the summaries. | Certificates made at run time with `/usr/bin/openssl`; nothing is added to a keychain or to the trust settings. |
| `Unit_App_CertificatePrompts` | `PromptCoordinator`: Continue stores the pin of a saved connection and nothing for an ad-hoc one, a changed address keeps none, a stale pin is deleted, the remembered answer after an idle disconnect and when it ends, and no question for a login with other values. | A double of the engine and of the pin store. |
| `Unit_App_TrustPrompts` | The sheets for host keys and certificates: what they show, escaped names, Return and Esc, no key for Continue, the second step and the input guard. | `SheetDriver`, a manual clock. |
| `Integration_FTP_Certificates` | The question with its reason and SHA-256, a refusal, and no `USER` or `PASS` in the server log before the decision. | `vsftpd-selfsigned`, `vsftpd-wronghost`, `vsftpd-expired`. |
| `Unit_FTP_SessionOwnership` | Two control connections each resume only their own TLS session. A refused session (`522` or `425` at once or after the handshake, or an alert) leads to one new control connection and one repeat, for downloads, uploads and empty uploads; the second refusal; a refused login; data already sent or received; ending the repeat before its turn, its login or its data connection. TLS 1.2 and 1.3, passive and active. | `FTPSTransferServer`. |
| `Unit_FTP_Reconnect` | A new control connection repeats the login over a new TLS session without asking; a refused login; after the server or `disconnect` has closed; cancellation and `disconnect` during it and right after its last reply; waiting commands; no data TLS between two connections; what is remembered of a refused `EPSV` or `EPRT`. | `FTPSServer`, with a hook for each control connection. |
| `Unit_FTP_TransferServer` | The scripted FTPS server itself: each way a data connection can end (with and without close_notify, an alert, a silent handshake, a cut upload, another certificate), a session resumed only with its own control connection, active mode, a refused login, clear text reported as a failure, and nothing left open. | `FTPSTransferServer`, with a control connection and a small NIO TLS client. |
| `Unit_FTP_Mapping` | `FTPFileSystem`: the commands of each operation, the size check, the error of each reply and text, the capabilities, and names in each encoding (`protocols.md` sections 6.4 to 6.7). | Inline transcripts. |
| `Unit_FTP_ListParser` | Every line in the corpus parses to the expected `Entry` (name bytes, kind, size, timestamp with its precision, symlink target). One parameterised test per corpus file. | `Fixtures/listings/`, see below. |
| `Unit_S3_SigV4` | Canonical request, string to sign and signature equal the published values for every vector, plus the header-signing examples from the S3 documentation; a clock offset produces the expected signature. Only the header form of the vectors is used: v1 has no presigned URLs and no chunked payload signing. | The 38 AWS Signature Version 4 vectors from `awslabs/aws-c-auth`, directory `tests/aws-signing-test-suite/v4`, commit `24bae874`, Apache-2.0. The files stay unmodified, with `LICENSE`, `NOTICE` and a `README.md` that names source and licence beside them. The documentation examples are in the suite; they were compared with the AWS page on 2026-12-29. |
| `Unit_S3_XML` | Parsing of list, error and multipart documents, including an error body delivered with status 200 and continuation tokens. | Fixtures recorded from SeaweedFS and the second S3 server. |
| `Unit_S3_Address` | Host and path of a bucket and a key: path-style, virtual-hosted, a bucket that cannot be in a host name, the regions of Amazon. | Inline vectors. |
| `Unit_S3_PartSize` | The part size for an expected size, the limit of 625 GiB, and which stored parts can be continued. | Inline vectors. |
| `Unit_WebDAV_Multistatus` | `PROPFIND` responses parse to the expected entries: namespace prefixes that differ per server, absolute and relative `href` values, percent-encoding, missing `getcontentlength`, dates in each server's format, Nextcloud `oc:` properties. | One directory per server and version under `Fixtures/webdav/`, recorded from Apache httpd, nginx, `hacdias/webdav`, SFTPGo and Nextcloud by `scripts/test-servers record`. |
| `Unit_WebDAV_Profiles` | The profile that the recorded answers of eight servers give, a chosen one, the paths of Nextcloud beside the files, and the size of the chunks. | The `.headers` files and `status-php.body` of `Fixtures/webdav/`. |
| `Unit_SSH_AskpassClassifier` | Each prompt text that `/usr/bin/ssh` passes to `cfm-askpass` is classified as password, key passphrase, one-time code, host-key confirmation, security-key PIN, security-key touch notice or unknown. Unknown prompts are never answered automatically. | `Fixtures/askpass/prompts.tsv`: OpenSSH version, whether the prompt was observed, hint, account of the target, expected class and prompt text; filled by spike S1 and `M3-T05`. Hostile variants inline. On macOS also what `ssh -G` prints, on temporary files only. |
| `Unit_SSH_Arguments` | The argument lists, environment and generated `-F` file for `/usr/bin/ssh` (section 15). On macOS also what `ssh -G` makes of them, on temporary files only. | Inline vectors. |
| `Unit_SSH_ChildProcess` | The end of a child, signals, inherited descriptors and pipes; waiting calls leave the cooperative threads free. | Small shell commands |
| `Unit_SSH_ErrorMapping` | Every row of `protocols.md` section 3.6. | Recorded and remembered texts |
| `Unit_SSH_HostResolution` | `ssh -G` for the target and every jump host. | Generated config files |
| `Unit_SSH_PromptRouting` | Which prompts go to the user, notices and refusals. | Prompts of the classifier |
| `Unit_SSH_KnownHosts` | The app-owned file: modes, one edit at a time, Forget, dates, and that `~/.ssh/known_hosts` is never written. | Temporary files |
| `Unit_SSH_HostKeyFlow` | The decisions about host keys during one connect: trust, once, replace, restore, forged text. | An imitated `ssh` |
| `Unit_SSH_ChangedHostKey` | The changed-key text of `ssh`, and the host name in a question. | Inline texts |
| `Unit_SSH_ConfigHosts` | Alias discovery from `~/.ssh/config`: `Include` with globs, nesting and loops, `Match`, wildcards and negations left out. | Fixture files in a temporary home directory. |
| `Unit_SCP_ShellListing` | Parsing of the listing variants of protocols.md section 5.5 from GNU coreutils, BusyBox, a FreeBSD userland and macOS, one parameterised test over every file, and the BusyBox recovery pass. | `Fixtures/shell-ls/`, copied from spike S12 by `M7-T08`. |
| `Unit_SCP_ServerProbe` | The probe result: choice of the listing variant, `df`, the home folder, and output that is not the probe's. | Inline vectors. |
| `Unit_SCP_Quoting` | Every command of protocols.md section 5.3 with hostile names, evaluated by the shells of the machine as inner and login shell with a harmless program in place of the real one; the refused characters and the length limit. | Inline vectors. |
| `Unit_SCP_Capabilities` | The capability set equals the Legacy SCP column of protocols.md section 10, with and without `df`. | Fixed expected value |
| `Unit_SCP_FileSystem` | The probe, batches of 1,000, the BusyBox recovery pass, the error table, the upload guards, `chmod` before `touch`, `df` and `makeName` of protocols.md sections 5.2 to 5.6. | A scripted exec channel, the `dropbear` fixtures of `shell-ls/` |
| `Transcript_SCP_Replies` | The probe of the settled command, eleven failing commands and a folder without `x`, as recorded from `sshd-nosftp` and `dropbear`, read as the backend reads them. | `Fixtures/scp/<server>/recording.json`, written by `Integration_SCP_Record` with `CFM_TEST_RECORD=1` |
| `Unit_SCP_TimeLimits` | The limits of protocols.md section 2.4 for commands, listings and each phase of a transfer, a slow transfer that goes on, and how long an abort waits for its removal. | A scripted channel |
| `Unit_SCP_Wire` | Upload and download records, limits, errors, cancellation and overlapping calls of the scp protocol. | A scripted channel, and `Fixtures/scp/` from spike S12, copied by `M7-T09`. |
| `Transcript_FTP_Harness` | The transcript server itself, with a plain socket client: replay in order, the position of an unexpected line, fragments, delays, orderly and abrupt closes, passive and active data connections, time-outs. | `Fixtures/transcripts/ftp/example.transcript` |
| `Transcript_FTP_DataSteps` | The transcript steps for data connections: `{p1,p2}` and `R:`, with a plain socket client. | Inline transcripts. |
| `Transcript_HTTP_Harness` | The HTTP mode of the transcript server, with a plain socket client: several requests on a connection, several connections, chunked bodies, the position of a difference. | `Fixtures/transcripts/http/example.transcript` |
| `Unit_HTTP_Transport` | Requests as written, streamed uploads and downloads, a source that is held back when the server stops reading, cancelling, redirects, time limits, Basic challenges, error mapping. | none |
| `Unit_HTTP_RetryAfter` | `Retry-After` as seconds and as a date: the limit, numbers that no integer holds, signs, fractions and other text, and a date without the `Date` of the same response. | Inline values. |
| `Unit_HTTP_BodyPipe` | A streamed body that was given up stays open until the session has closed it (macOS). | none |
| `Unit_HTTP_ServerTrust` | TLS 1.0 and 1.1 are refused even if the hook trusts everybody. An unknown certificate is refused by the system; the hook sees the chain and decides (macOS). | none; `openssl s_server` with a new certificate |
| `Transcript_HTTP_RangedDownload` | Downloads on Linux, in ranges of 8 MiB that look like one response. | none |
| `Transcript_FTP_Login` | The control connection: the login sequence, refusals, anonymous login, no `USER` after a refused `AUTH TLS`, clear text after `234`, line breaks in arguments, one command at a time, time-outs, cancellation, `NOOP`, and the end of the password. | Inline transcripts. |
| `Transcript_FTP_TransferReplies` | Preliminary and final replies of a transfer, and `NOOP` answered before or after the final reply. | Inline transcripts. |
| `Transcript_FTP_PassiveMode` | `EPSV`, then `PASV` with the address ignored, ports below 1024, the end of downloads and uploads, a slow server, refusals in the middle, a transfer that is given up or dropped, cancellation, no gap after a cancelled upload, time-outs, `NOOP`. | Inline transcripts. |
| `Transcript_FTP_ActiveMode` | `EPRT`, then `PORT`; the server dials the client; a server that refuses or never dials; cancellation. | Inline transcripts. |
| `Transcript_FTP_Dialects` | A whole session against each recorded dialect: servers without `FEAT`, `MLSD`, `SIZE` or `REST`, IIS in MS-DOS and UNIX listing style, a PASV reply with an unroutable address, `421` in the middle of a transfer, `332` account request, active mode with `PORT` and `EPRT`. | `Fixtures/transcripts/ftp/` |
| `Transcript_HTTP_Errors` | S3 and WebDAV clients against `503 SlowDown`, `Retry-After`, a redirect to another region, `507 Insufficient Storage`, a truncated body (`M6-T01`), and a server without a `DAV:` header. One suite of this name for the transport and one for each backend. | `Fixtures/transcripts/http/` |
| `Transcript_S3_Operations` | The requests of every row of the table in protocols.md section 7.3 except multipart uploads, the corrections of region and clock, objects with a content coding, and the error table of section 7.5. | Inline scripts for `HTTPTranscriptServer`; the clock of the client is fixed. |
| `Transcript_S3_Multipart` | The requests of an upload in parts, of its continuation and its removal (protocols.md section 7.4), and of a copy in ranges. | Inline scripts; parts of 4 bytes. |
| `Transcript_WebDAV_Operations` | The requests of every row of the table in protocols.md section 8.3, the error table of section 8.4, a `207` that hides a failure, a file with a content coding, and what an aborted upload leaves. | Inline scripts for `HTTPTranscriptServer`. |
| `Transcript_WebDAV_Connect` | Section 8.2: one question for the password, a wrong one, a method that is not allowed, a server without `PROPFIND`, a redirect to another origin, and an upload that is challenged. | Inline scripts for `HTTPTranscriptServer`. |
| `Transcript_WebDAV_NextcloudChunks` | The requests of a chunked upload, which files are sent in one piece, `X-OC-Mtime`, and what is removed after an error or an abort at each step. | Inline scripts for `HTTPTranscriptServer`. |

FTP listing corpus. Each fixture file starts with a comment header naming its source, the source's licence and the date it was taken. Sources, in order of preference:

| Source | Licence | Formats | URL |
|---|---|---|---|
| Our own captures from every server in section 6 (`scripts/test-servers record` writes `listings/<server>-<version>.txt`) | ours | whatever the servers emit | n/a |
| Apache Commons Net parser tests | Apache-2.0 | Unix, NT, VMS, OS/2, OS/400, MVS, Netware, MLSx | https://github.com/apache/commons-net/tree/master/src/test/java/org/apache/commons/net/ftp/parser |
| FluentFTP parsers and `ParserTests.cs` | MIT | Unix, Windows/IIS, VMS, z/OS, OS/400, NonStop, MLSD | https://github.com/robinrodricks/FluentFTP/tree/master/FluentFTP/Helpers/Parsers |
| basic-ftp `parseListSpec.js` | MIT | Unix, DOS, MLSD | https://github.com/patrickjuchli/basic-ftp/blob/master/test/parseListSpec.js |
| jlaffaye/ftp `parse_test.go` | ISC | Unix, DOS, MLSD | https://github.com/jlaffaye/ftp/blob/master/parse_test.go |
| curl tests 574 to 576, 1113, 1114, 1162, 1163 | curl licence | Unix, DOS | https://github.com/curl/curl/tree/master/tests/data |

The Cyberduck parser tests (GPL-3.0) are used only as a checklist of formats to cover; nothing is copied from them.

## 6. Server matrix and port plan

All endpoints are on `127.0.0.1`. Every port in the table is published by the toxiproxy container, never by a server, unless the row says "direct". The proxy listens on the same port number inside the compose network, so a proxy is always written `<port> -> <service>:<server port>`. "Profile" is the compose profile: `core` services start with `scripts/test-servers up`; `nightly` services start only with `--profile nightly`.

SSH family (own image `images/sshd`: Alpine with `openssh-server`, one base image and one configuration file per service; `sshd-nosftp` uses the stage `nosftp`, which adds GNU coreutils):

| Service | Port | Env key | Profile | Configurations exercised |
|---|---|---|---|---|
| `sshd-main` | 2201 | `CFM_TEST_SSH_MAIN` | core | Password; public key with ed25519, ECDSA and RSA (rsa-sha2) keys; the same keys encrypted with a passphrase (exercises askpass); user certificates through `TrustedUserCAKeys`; a host certificate for `@cert-authority` trust; SFTP subsystem and legacy `scp`; a 16 MB tmpfs at `/home/test/full` for disk-full tests. |
| `sshd-totp` | 2202 | `CFM_TEST_SSH_TOTP` | core | `AuthenticationMethods publickey,keyboard-interactive` with a time-based one-time password (TOTP) from `pam_google_authenticator` (Alpine package `google-authenticator`). The secret is made with the keys, not fixed. |
| `sshd-chroot` | 2203 | `CFM_TEST_SSH_CHROOT` | core | `ChrootDirectory %h` with `ForceCommand internal-sftp`. |
| `sshd-nosftp` | 2204 | `CFM_TEST_SSH_NOSFTP` | core | No `Subsystem sftp` line: the only file transfer is legacy `scp -t`/`-f`, with GNU coreutils `ls`. Target of `SCPBackend`. |
| `sshd-bastion` | 2205 | `CFM_TEST_SSH_BASTION` | core | ProxyJump topology: the bastion is on the default network and on the internal network `inner`; `sshd-inner` is only on `inner` and has no published port. Tests connect to `sshd-inner:22` through the bastion. |
| `sshd-bastion-noforward` | 2206 | `CFM_TEST_SSH_BASTION_NOFWD` | core | `AllowTcpForwarding no`: the client must report a clear error. |
| `ssh-swap` (proxy only) | 2207 | `CFM_TEST_SSH_SWAP` | core | A proxy whose upstream the test switches between `sshd-main` and `sshd-altkey` (same users, different host keys, one ed25519 and one RSA) to simulate a host-key change. |
| `dropbear` | 2208 | `CFM_TEST_SSH_DROPBEAR` | core | Own image `images/dropbear`: Alpine with Dropbear and BusyBox, no `sftp-server` binary. Legacy SCP against BusyBox `ls` output. Dropbear allows 5 connections at a time from one address that have not logged in, and behind toxiproxy all tests share one address. |
| `sftpgo` | 2209 | `CFM_TEST_SSH_SFTPGO` | core | SFTPGo 2.8.0, upstream image, unmodified: a non-OpenSSH SFTP server; password, public key, keyboard-interactive with TOTP. Users are created per run through its REST API (port 8087, direct, `CFM_TEST_SFTPGO_ADMIN`; user `admin` with `CFM_TEST_PASSWORD`): `CFM_TEST_USER` with password and public key, and `<CFM_TEST_USER>-totp`, which can log in only with keyboard-interactive (password, then code), because SFTPGo asks for no code after a key or a plain password. It takes each code only once, so `Integration_SSH_TOTP` makes an account with a secret of its own for each test. |
| `proftpd` (mod_sftp) | 2210 | `CFM_TEST_SSH_PROFTPD` | nightly | Third SFTP implementation with a different extension set. Not built yet; no task has it. |

`Integration_SFTP_Session` runs against `sshd-main` and `sftpgo`: handshake, offered extensions, request sizes and 1,000 concurrent `LSTAT`s, and cancelled requests on `sshd-main`. `Integration_SFTP_FileIO` runs against `sshd-main` too: 0 bytes, 1 byte and 64 MiB with SHA-256, resume at 20 MiB in a new session and after an abort, a refused resume, cancellation within 1 s, time and permissions, and, only with the compose servers, a full disk. `Integration_SFTP_Links` shows on `sshd-main`, `sshd-chroot` and `sftpgo` that `setAttributes` refuses a link and that neither the link nor its target changes; on `sftpgo` it uses the links of the seed tree.

FTP family (own images `images/vsftpd` and `images/proftpd`, Alpine based). Each service has its own range of four passive ports. `pasv_address` (or `MasqueradeAddress`) is `127.0.0.1`, and each passive port of a server that is not direct has a proxy with the same number (section 8.1). The vsftpd services run with an init process (`init: true`): as process 1, vsftpd exits with 139 after its first session (spike S3).

| Service | Control port | Passive ports | Env key | Profile | Configurations exercised |
|---|---|---|---|---|---|
| `vsftpd-tls12` | 2121 | 21100 to 21103 | `CFM_TEST_FTP_MAIN` | core | Plain FTP and explicit TLS on one listener; `require_ssl_reuse=YES`; TLS 1.2 only (vsftpd 3.0.5 of Alpine names the options `ssl_tlsv11`, `ssl_tlsv12` and `ssl_tlsv13`, as Debian does, and does not start with `ssl_tlsv1_2`); PASV and EPSV; certificate signed by the test certificate authority (CA) for `localhost` and `127.0.0.1`; a 16 MB tmpfs at `/home/test/full` for disk-full tests. |
| `vsftpd-tls13` | 2122, direct | 21110 to 21113, direct | `CFM_TEST_FTP_TLS13` | core | Explicit TLS, `require_ssl_reuse=YES`, TLS 1.3 only. Session reuse works differently in TLS 1.3, so this is a separate case. Direct because of the half-close of toxiproxy (section 8.1). |
| `vsftpd-noreuse` | 2123 | 21120 to 21123 | `CFM_TEST_FTP_NOREUSE` | core | Explicit TLS, `require_ssl_reuse=NO`. |
| `vsftpd-implicit` | 2990 (server port 990), direct | 21130 to 21133, direct | `CFM_TEST_FTPS_IMPLICIT` | core | `implicit_ssl=YES`. Direct for the same reason as `vsftpd-tls13`. |
| `vsftpd-legacy` | 2124 | 21140 to 21143 | `CFM_TEST_FTP_LEGACY` | core | Plain FTP. The names in ISO-8859-1, Windows-1251 and Shift_JIS bytes are in `legacy` in the login directory, made by `seed/legacy.sh`, next to the seed directory that C03 lists. `FEAT` lists `UTF8` all the same, because vsftpd always does. |
| `vsftpd-badpasv` | 2125, direct | 21150 to 21153, direct | `CFM_TEST_FTP_BADPASV` | core | `pasv_address=10.0.0.1`: the client must fall back to the control host. |
| `vsftpd-active` | 2126 | none | `CFM_TEST_FTP_ACTIVE` | core, Linux hosts only | `port_enable=YES`, `pasv_enable=NO`. The server dials the test process at the compose network's gateway address (`CFM_TEST_FTP_ACTIVE_ADDRESS`, `172.30.0.1`). The script writes these keys only on Linux; on macOS the virtual machine's address translation makes this unreliable, and active mode is covered by `Transcript_FTP_ActiveMode` and `Transcript_FTP_Dialects`. No test uses it: behind toxiproxy the client announces `127.0.0.1`, where the server would find only itself (roadmap `M5-T11`). |
| `vsftpd-selfsigned` | 2127 | 21160 to 21163 | `CFM_TEST_FTP_SELFSIGNED` | core | Explicit TLS with a self-signed certificate, TLS 1.2 only because of the half-close of toxiproxy (section 8.1). |
| `vsftpd-wronghost` | 2128 | 21170 to 21173 | `CFM_TEST_FTP_WRONGHOST` | core | Certificate from the test CA for `wrong.example.test`; TLS 1.2 only, as `vsftpd-selfsigned`. |
| `vsftpd-expired` | 2129 | 21180 to 21183 | `CFM_TEST_FTP_EXPIRED` | core | Certificate from the test CA that expired in 2020; TLS 1.2 only, as `vsftpd-selfsigned`. |
| `sftpgo` | 2130 | 21190 to 21193 | `CFM_TEST_FTP_SFTPGO` | core | Second FTP implementation, 2.8.0: plain FTP and explicit TLS without required session reuse, `MLSD`. `LIST` writes links with the type `L`; a name with a backslash is not listed. The toxiproxy names are `sftpgo-ftp` and `sftpgo-ftp-<port>`. |
| `proftpd` | 2131 | 21200 to 21203 | `CFM_TEST_FTP_PROFTPD` | nightly | ProFTPD 1.3.9g. Plain FTP and `mod_tls` explicit, session reuse required, `MLSD`, which leaves dangling and looping links out. |
| `proftpd-implicit` | 2991 | 21210 to 21213 | `CFM_TEST_FTPS_PROFTPD_IMPLICIT` | nightly | The same server with `UseImplicitSSL`. |

vsftpd and ProFTPD leave names that start with a dot out of `LIST`.
| IIS, FileZilla Server, VMS, z/OS | none | none | none | L1 | No container exists for these. Their greetings and listings are replayed by the transcript server. |

S3:

| Service | Port | Env key | Profile | Configurations exercised |
|---|---|---|---|---|
| `seaweedfs` (`weed mini`, upstream image 4.59) | 9001 | `CFM_TEST_S3_MAIN` | core | Primary S3 server: path-style addressing (`http://127.0.0.1:9001/<bucket>/<key>`); virtual-hosted addressing (`http://<bucket>.s3.localhost:9001/<key>`); list pagination; multipart upload with 3 parts of 5 MiB plus a short last part, abort, and resume by listing parts; server-side copy; batch delete. Image `chrislusf/seaweedfs:4.59`. Options: `-s3.domainName=s3.localhost` for virtual-hosted addressing, `-s3.allowBackslashInKey` (otherwise `\` in a key becomes `/`) and `-master.telemetry=false` (telemetry is on by default). Session tokens need `-s3.iam.config` with `sts` and `policies`, and `policyNames` on the identity. |
| `garage` (upstream image v2.6.0) | 9002 | `CFM_TEST_S3_SECOND` | nightly | Second implementation, same suites. Garage has no bucket versioning and no access-control-list endpoints; v1 uses neither. Virtual-hosted addressing: `root_domain = ".s3.localhost"`. |

The two servers differ (spike S10), and the suites allow for it:

- Every test uses a new key prefix. No test asserts on SeaweedFS that a folder without a marker disappears after its last object is deleted, because it can stay listed for minutes.
- SeaweedFS lists `a//b` as `a/b` and refuses key components over 255 bytes. Tests of empty components and long keys use Garage or a transcript.
- The wrong-region test uses Garage and so runs in the nightly tier, because SeaweedFS accepts any region. The clock-skew and wrong `Content-MD5` tests use SeaweedFS, because Garage accepts both.
- Garage returns the buckets of ListBuckets in any order, which changes between requests; tests compare them as a set.
- Both servers have the buckets `cfmtest` and `cfmtest-second` and take the same key pair, new for each `up`. The signing region is `us-east-1` for SeaweedFS and `garage` for Garage.
- Names are compared as bytes. Swift `String` equality treats the NFC and NFD forms of a name as equal.

Virtual-hosted addressing needs `<bucket>.s3.localhost` to resolve to `127.0.0.1`. macOS 27.2 does this without configuration, and so does Ubuntu 24.04 when `systemd-resolved` answers; an Ubuntu container that uses Docker's DNS does not (spike S10). A GitHub runner was not tested. `scripts/test-servers hosts` checks the resolution and prints the two lines to add to `/etc/hosts` only when it fails; the virtual-hosted tests of `Integration_S3_Basics` are skipped until the names resolve.

WebDAV and HTTPS:

| Service | Port | Env key | Profile | Configurations exercised |
|---|---|---|---|---|
| `httpd` (official image 2.4.72, `mod_dav`) | 8081 | `CFM_TEST_DAV_APACHE` | core | Basic authentication over HTTP, and none for reading `/public/`, which holds only `hello.txt` (its time is that of the container's start, so no test asserts it); a 16 MB tmpfs at `/full/` for the disk-full test; class 2 (locking). The Debian image `httpd:2.4`: with `httpd:2.4-alpine`, `PUT` and `COPY` answered `500` (spike S8). |
| | 8082 | `CFM_TEST_DAV_APACHE_DIGEST` | core | Digest authentication; used on macOS only (section 20, S8). |
| | 8443 | `CFM_TEST_DAV_APACHE_TLS` | core | HTTPS, Basic, good certificate, TLS 1.2 and 1.3. |
| | 8444 to 8446 | `CFM_TEST_TLS_SELFSIGNED`, `_WRONGHOST`, `_EXPIRED` | core | Self-signed, wrong-host and expired certificates. |
| | 8447, 8448 | `CFM_TEST_TLS_12ONLY`, `CFM_TEST_TLS_13ONLY` | core | TLS 1.2 only; TLS 1.3 only. |
| `nginx-dav` (own image on `dgraziotin/nginx-webdav-nononsense:1.31.11`) | 8083 | `CFM_TEST_DAV_NGINX` | core | nginx `dav` module plus `dav-ext`: a partial server with quirks; Basic. |
| `hacdias` (own Alpine image with the program of `hacdias/webdav` 6.0.2) | 8084 | `CFM_TEST_DAV_HACDIAS` | core | Go `x/net/webdav` behaviour; Basic. |
| `sftpgo` | 8086 | `CFM_TEST_DAV_SFTPGO` | core | WebDAV on the multi-protocol server; Basic. |
| `nextcloud` (official image 35.0.4, with SQLite) | 8085 | `CFM_TEST_DAV_NEXTCLOUD` | nightly | App passwords, `oc:` properties, quota, chunked upload version 2. Path `/remote.php/dav/files/cfmtest/`. Needs about 20 s to initialise on an Apple silicon Mac. |

SMB (own image `images/samba`: Alpine with the packages `samba-server` and `samba-common-tools`):

| Service | Port | Env key | Profile | Configurations exercised |
|---|---|---|---|---|
| `samba` | 4450, direct (server port 445) | `CFM_TEST_SMB_MAIN` | core | SMB 2 and 3; share `cfmtest` with the login directory (`seed`, `scratch`, `denied`), for the test user; share `cfm share` (a space in the name). Used by `Integration_Local_SMBMount`, on macOS only. |

It is direct, because no fault test uses it: a stalled mount can block system calls of the whole Mac. The first run on a Mac makes macOS ask whether the program that started the tests (the terminal, Xcode or Claude Code) may access files on a network volume. Until somebody answers, listing the share and asking for its address wait, and the suite ends with "Time limit was exceeded" and leaves the share mounted. An update of that program can bring the question back.

Trust in the test CA differs by platform. On macOS `HTTPTransport` decides through its server-trust hook. FoundationNetworking on Linux has no such hook, and `URLSessionCertificateAuthorityInfoFile`, `SSL_CERT_FILE` and `CURL_CA_BUNDLE` have no effect there, so the test CA must be installed system-wide: copy its certificate to `/usr/local/share/ca-certificates/` with the extension `.crt` and run `update-ca-certificates` as root (spike S8). Without this every HTTPS test on Linux fails with "self-signed certificate".

A container that stores files of 1 GiB needs more than 512 MB of memory; 1,500 MB was enough for `httpd` (spike S8). With 512 MB, hacdias, SabreDAV and ownCloud failed during a 5 GiB `PUT`; 1,400 MB was enough (spike S11). The limits are therefore 1,500 MB for `seaweedfs` and `httpd`, 1,400 MB for `hacdias` and `nextcloud`, and 512 MB for `nginx-dav` and `garage`. `hacdias` accepts only a bcrypt hash as password, and Nextcloud and ownCloud need `files:scan` repeated until folder times are stable.

Other keys in `.env.generated`: `CFM_TEST_TOXIPROXY=http://127.0.0.1:8474`, `CFM_TEST_RUNTIME` (`compose` or `native`), `CFM_TEST_COMPOSE_PROJECT=cfmtest`, `CFM_TEST_USER`, `CFM_TEST_PASSWORD` (random per `up`), `CFM_TEST_TOTP_SECRET`, `CFM_TEST_KEY_DIR` and `CFM_TEST_PKI_DIR` (both under `Tests/Servers/.generated/`), `CFM_TEST_S3_ACCESS_KEY`, `CFM_TEST_S3_SECRET_KEY`.

The test user is `cfmtest` on every SSH server, and tests read the name from `CFM_TEST_USER`. Its login directory holds `seed` (exactly the seed tree), `denied` (the file and the directory of C35 and C43), `scratch` (writable) and, on `sshd-main`, `full` (the 16 MB file system). On `dropbear` it also holds `.ssh` with the authorised keys.

The native servers differ: the test user is the current account, sshd takes keys only, there is no `full` directory, and nothing confines a session of sshd to its login directory, so `/` is the disk of the Mac. A suite that runs with `CFM_TEST_RUNTIME=native` works only below the login directory: it asks the server for that directory and never uses `/` or `/home/test`, also not as the parent of `.scratchDirectory`, whose default is the root. The suites of the login itself (`Integration_SSH_Auth`, `_Agent`, `_Certificates`, `_HostKey` and `_Pool`) need passwords and are skipped (`.requiresPasswordLogin`).

Port ranges in short: 2201 to 2210 SSH, 2121 to 2131 and 2990 to 2991 FTP control, 21100 to 21213 FTP passive, 8081 to 8087 HTTP, 8443 to 8448 HTTPS, 8474 toxiproxy API, 9001 to 9002 S3, 4450 SMB.

Not used: MinIO (its repository is archived and no images are published) and LocalStack (its repository is archived). Public images `atmoz/sftp`, `fauria/vsftpd`, `stilliard/pure-ftpd` and `bytemark/webdav` are amd64-only or stale, which is why the sshd, vsftpd and ProFTPD images are our own.

Licence note: SFTPGo, Garage and Nextcloud (all AGPL-3.0) run as unmodified upstream images, and Samba (GPL-3.0), vsftpd and ProFTPD (both GPL-2.0) and, in the image of `sshd-nosftp`, GNU coreutils (GPL-3.0) as Alpine's packages, as separate processes, in development and CI only. They are never linked into, bundled with or shipped with the app, so the dependency policy in ADR 0016, which governs shipped dependencies, is not affected. Their source is never copied into this repository.

The native servers keep their files on a volume of the Mac, which normally does not tell names apart by their case, and neither SFTP nor WebDAV can say so: conformance check C33 is cancelled there, with that reason. SFTPGo is 2.7.6 there, the newest release with a file for macOS; it answers `LSTAT` of a link to itself with a failure, so C09 is cancelled for it too. The login directory of sshd must be in a folder that only the user can write to: below `/tmp` sshd refuses every key.

`XPC_Engine_SFTPListing` does not use the native servers: it starts its own server with `LoopbackSSHServer` of `TestSupport` (macOS only). That is one `/usr/sbin/sshd` of the Mac on 127.0.0.1, run by the current user for one test, with generated keys, `internal-sftp` as the forced command, starting in an empty folder of the test's own, and optionally a relay that adds a round-trip delay. Every process it starts has ended and its folder is gone when the test's body returns or throws. It reads nothing from `~/.ssh` and uses no agent.

## 7. Compose layout and the `test-servers` script

Directory structure:

```text
Tests/Servers/
  compose.yaml              one file; common compose subset only (short-form ports, service-name DNS)
  toxiproxy.json            every proxy: name, listen port, upstream
  images/
    sshd/                   Dockerfile, entrypoint.sh, conf/{main,totp,chroot,nosftp,bastion,bastion-noforward,inner,altkey}.conf and common.inc
    dropbear/               Dockerfile, entrypoint.sh
    vsftpd/                 Dockerfile, entrypoint.sh, conf/common.inc and conf/{tls12,tls13,noreuse,implicit,legacy,badpasv,active,selfsigned,wronghost,expired}.conf
    proftpd/                Dockerfile, entrypoint.sh, conf/common.inc and conf/{explicit,implicit}.conf
    samba/                  Dockerfile, entrypoint.sh, smb.conf
    httpd/, nginx-dav/, hacdias/   each with Dockerfile and entrypoint.sh
    pki/                    Dockerfile, make-pki.sh (one-shot service that writes the test CA, the certificates localhost, wronghost, expired
                            and selfsigned, and the SSH keys)
  config/                   httpd/, nginx/, hacdias/, sftpgo/, seaweedfs/, garage/, nextcloud/
  seed/                     the seed tree and seed.sh, which each server runs or mounts at start; also makes the
                            file and directory of C35, which the test user may not access, outside the seed tree; recording.sh makes the tree that `record` lists on the WebDAV servers
  scripts/private-agent.sh  runs an ssh-agent of its own with one key for `Integration_SSH_Agent`, until its standard input ends
  record-ftp.pl             asks an FTP server for its listings, for `record`
  native/                   sftpgo.json, sshd_config, toxiproxy.json, versions.txt (pinned versions and SHA-256 of native binaries)
  .generated/               keys, certificates, downloaded native binaries; in .gitignore
  .env.generated            in .gitignore
```

Shape of `compose.yaml` (abridged):

```yaml
name: cfmtest
networks:
  default:
    ipam: { config: [{ subnet: 172.30.0.0/24, gateway: 172.30.0.1 }] }
  inner: { internal: true }
services:
  toxiproxy:
    image: ghcr.io/shopify/toxiproxy:2.13.0@sha256:<digest>
    command: ["-host=0.0.0.0", "-config=/config/toxiproxy.json"]
    volumes: ["./toxiproxy.json:/config/toxiproxy.json:ro"]
    ports:
      - "127.0.0.1:8474:8474"
      - "127.0.0.1:2201:2201"
      # ... one line for each port of section 6
  sshd-main:
    build: ./images/sshd
    environment: { SSHD_CONF: main }
    volumes: ["./.generated:/generated:ro", "./seed:/seed:ro"]
    tmpfs: ["/home/test/full:size=16m,mode=1777"] # without the mode, a restart makes it 755
    cap_add: [NET_ADMIN]            # for netem in the fault tier
    healthcheck:                    # each check writes to the server's log, so they are rare after the start
      test: ["CMD", "nc", "-z", "127.0.0.1", "22"]
      start_period: 30s
      start_interval: 1s
      interval: 30s
      retries: 3
  garage:
    image: dxflrs/garage:v2.6.0@sha256:<digest>
    profiles: [nightly]
```

Rules for the file: every upstream image is pinned by tag and digest; our own images are built by `docker compose build` from a pinned Alpine base; every service has a health check so that `docker compose up --wait` returns only when the stack is usable; no `network_mode: host`, no `extends`, no long-form ports, so that Colima, Docker Desktop, OrbStack and Docker on Linux all accept the file. Apple's `container` tool cannot consume it: it has no compose support and no service-name DNS on custom networks.

Runtime on a developer Mac: Colima (MIT licence) with the standard `docker` command and the compose plugin is the documented default. Docker Desktop and OrbStack work unchanged, subject to their own licence terms; the stack has been run with Docker Desktop (Engine 28.4) and, from `M7-T10`, with Colima (Docker 29.5, virtiofs, the `docker-buildx` plugin from Homebrew for `COPY --chmod`), not yet on Linux. Docker Engine 25 or later is needed, for `start_interval`. One-time setup of Colima: `brew install colima docker docker-compose`, then `colima start --cpu 4 --memory 6`.

`scripts/test-servers` subcommands:

| Command | Effect |
|---|---|
| `up [--profile nightly]` | Runs the `pki` service if the keys or the TLS certificates are missing from `.generated/` or older than `make-pki.sh`, builds our images, runs `docker compose up -d --wait`, creates SFTPGo users, S3 keys and buckets, and writes `.env.generated`. Took 19 to 43 s with cached images. The nightly profile adds ProFTPD, Garage and Nextcloud. If it fails or is interrupted, it prints the last log lines and removes the stack. There is one stack per machine: `up`, `down`, `reset`, `record` and `status` refuse one that another checkout started, and only one `up`, `down`, `reset` or `record` runs at a time (`/tmp/cfmtest.lock`); a second one stops with a message. |
| `up --native` | macOS smoke tier on Apple silicon, no containers and no `sudo`: gets the SFTPGo and toxiproxy programs of `native/versions.txt` into `.generated/bin`, checks their SHA-256 on every `up` before anything is unpacked or started, starts them and a private `/usr/sbin/sshd` on port 2201 with `native/sshd_config`, all on 127.0.0.1 only, and writes `.env.generated` with only the keys these provide: `CFM_TEST_SSH_MAIN` (direct, without a proxy), `CFM_TEST_SSH_SFTPGO`, `CFM_TEST_DAV_SFTPGO`, `CFM_TEST_SFTPGO_ADMIN`, `CFM_TEST_TOXIPROXY`, `CFM_TEST_RUNTIME=native`, `CFM_TEST_USER`, `CFM_TEST_PASSWORD`, `CFM_TEST_TOTP_SECRET`, `CFM_TEST_KEY_DIR` and `CFM_TEST_PKI_DIR`. SFTPGo does not serve FTP here. It stops when a port is taken, and refuses to start beside the containers. `status`, `reset` and `down` then act on the native servers. The system `sshd` runs unprivileged on a high port, with keys only (checked with M3-T02). There is no native S3 server in this tier; S3 on macOS is covered by L0, L1 and local container runs. |
| `down` | Stops and removes everything, deletes `.env.generated`. |
| `reset` | Restores the upstreams of `toxiproxy.json`, enables every proxy, removes all toxics, makes `seed`, `denied` and `scratch` anew and empties `full`. Other files in the login directory and netem rules stay: use `down` and `up`. The fault tier removes its own netem rules (section 8.1). |
| `status` | Lists services, health and endpoints, and makes one request to each S3 and WebDAV endpoint: a signed ListBuckets, which must name both buckets, or a `PROPFIND` of depth 0. Exits with 1 if a service is not healthy, a proxy is off, a request fails or the stack is not running. |
| `record` | Writes `LIST`, `MLSD`, `FEAT` and `SYST` of vsftpd, SFTPGo and, with the nightly profile, ProFTPD to `Sources/TestSupport/Fixtures/listings/<server>-<version>.txt`, with expectations from the seed tree and the documented rules. A new version gives a new file: remove the old one and update `corpus` in `ListParserTests.swift`. It also writes the WebDAV replies of httpd, nginx, hacdias, SFTPGo and Nextcloud to `Fixtures/webdav/<server>-<version>/`, each directory replaced as a whole, and 14 S3 documents each of SeaweedFS and Garage to `Fixtures/s3/<server>-<version>/`, file by file. Times, upload ids and key prefixes differ from run to run. Not available with the native servers. |
| `hosts` | Checks that the virtual-hosted S3 names resolve; if not, prints the `/etc/hosts` lines they need and exits with 1. Checks `s3.localhost` and `cfmtest.s3.localhost`, needs no Docker and never writes `/etc/hosts`. |

## 8. Fault injection

### 8.1 Mechanics

toxiproxy 2.13.0 runs as one container with an HTTP API on port 8474. Its toxics are `latency`, `bandwidth`, `slow_close`, `timeout`, `reset_peer`, `slicer`, `limit_data` and `packet_loss`; each applies to one direction (upstream or downstream) of one proxy. Tests drive it through the small client in `TestSupport`. What the catalogue calls `down` is not a toxic but a disabled proxy: no new connection, and the open ones are closed.

FTP data connections: toxiproxy does not rewrite PASV replies, so each FTP server has a fixed range of four passive ports, advertises `127.0.0.1`, and, unless it is direct (section 6), has one proxy per passive port with the same number (for example `21100 -> vsftpd-tls12:21100`). Control and data proxies take toxics independently, which makes "data stalls while control stays healthy" testable. TLS session reuse is unaffected because the proxy relays bytes unchanged. Suites that use one FTP server are `.serialized`, because four passive ports are shared.

toxiproxy does not pass on a half-close: when the client ends an upload with FIN, it closes its whole socket to the server. A TLS 1.3 server sends session tickets on the data connection, which a client that uploads has no reason to wait for. If toxiproxy has not read them when it closes, its kernel sends RST instead of FIN, the server loses the data that it has not read yet, and vsftpd answers `426 Failure reading network stream`. This failed about 1 in 20 runs of a conformance suite on a Mac (2026-12-30; seen in a packet capture, and gone with a relay that passes the half-close on). So `vsftpd-tls13` and `vsftpd-implicit` are published directly, and a fault test of an upload over TLS 1.3 has to expect this error. `vsftpd-selfsigned`, `vsftpd-wronghost` and `vsftpd-expired` need the proxy for the fault tests and were affected (2 of about 300 runs of a test, 2027-01-01), so they allow TLS 1.2 only; 750 runs then passed. ProFTPD, SFTPGo and `vsftpd-noreuse` stay behind toxiproxy with TLS 1.3; whether they are affected was not measured. A user behind such a relay gets a visible failure (`connectionLost`), not a file that is cut off without a word.

toxiproxy works at the TCP level. It cannot leave a connection half-open (the peer gone without FIN or RST). Two further tools cover that:

- `docker compose pause <service>` freezes the server process. The kernel still acknowledges packets but the application is silent. This is the portable stall.
- `tc qdisc add dev eth0 root netem loss 100%` inside the server container (which has `NET_ADMIN` and `iproute2`) drops every packet: a true half-open connection. The kernel of Docker Desktop includes `sch_netem` (checked with `M3-T02`); Colima and OrbStack are unverified. Where it is missing the test is cancelled with a message.

The trait `.faultReset` runs after each fault test, also a failed or cancelled one: it unpauses paused services, removes netem rules from `sshd-main` (`tc qdisc del`), then enables every proxy and removes every toxic. `.faultReset` does not switch an upstream back: a test does that itself, and `scripts/test-servers reset` too. The compose helper acts only on the project `cfmtest`, and only when this checkout started it. After a pause Docker shows the service as unhealthy until its next health check, at most 30 s later.

The fault tier runs with `swift test --no-parallel` (it serialises the suites, checked with `M3-T02`; `.faultReset` fails a test that starts while another one is in its scope). Triggers are deterministic: a fault is armed by byte count (`limit_data`) or applied when the client reports a given progress value, never after a sleep. The product timeouts of protocols.md section 2.4 (connect 20 s, reply 30 s, data stall 60 s, `keepAliveInterval` 30 s) are injected with short test values: connect 3 s, reply 2 s, data stall 2 s, `keepAliveInterval` 1 s. Reconnection back-off is injected as 100 ms steps. The values are in `FaultTimeouts` of `TestSupport`.

### 8.2 Catalogue

"Retry policy" means the policy defined in [transfers.md](transfers.md); these tests assert that policy and do not define it.

| # | Fault | Tool and toxic | Applied to | Expected client behaviour |
|---|---|---|---|---|
| F01 | Latency 300 ms with 100 ms jitter | `latency` | SFTP channel; FTP control; HTTP | Everything succeeds; SFTP pipelining still gives at least 5 times the throughput of one request at a time on a 64 MiB file. |
| F02 | Bandwidth cap 512 KiB/s | `bandwidth` | Data path of every protocol | Transfer completes; reported speed is within 20% of the cap after 5 s (for an FTP upload only the mean is near the cap, because the kernel takes the data in bursts; the test prints the reported values); `jobProgress` stays at or below 10 events per second per job. |
| F03 | One-byte fragments | `slicer` (average size 1) | FTP control; SSH stdio; HTTP headers | All parsers work; no reply is lost or merged. |
| F04 | Connection reset in the middle of a transfer, then resume | `limit_data` at byte 0, 1, 262,144, and size minus 1; `reset_peer` | SFTP read and write; FTP data during `RETR` and `STOR`; S3 and WebDAV `GET` and `PUT` | Error is `connectionLost`; the engine reconnects and resumes with the protocol's mechanism (SFTP offset, FTP `REST`, HTTP `Range`, remaining S3 parts only); final SHA-256 equals the source; toxiproxy byte counters show that no more than one chunk (256 KiB) was sent twice; an FTP download also keeps what had arrived before the reply `426`; no partial file exists under the final name at any time. |
| F05 | Reset on a backend without resume | `reset_peer` | WebDAV `PUT`; legacy SCP | The item restarts from byte 0 according to the retry policy; result byte-exact. |
| F06 | Blackhole (connection open, no bytes) | `timeout` with timeout 0 | Connect phase; authentication; middle of a transfer; idle browse session | The matching timeout (connect, reply or data stall) fires at its test value plus at most 1 s, with `timedOut`; connection state becomes `reconnecting(attempt)`; a user cancel during the stall takes effect within 1 s. |
| F07 | Slow close | `slow_close` 3,000 ms | FTP data connection after upload; HTTP `PUT` | The upload is reported complete only after the `226` reply or HTTP response has arrived, not when the local side has finished writing. |
| F08 | Data truncation: server closes the data connection cleanly before the end | `limit_data` downstream; transcript server | FTP `RETR`; HTTP body shorter than `Content-Length` | The short read is detected by size comparison, reported as `connectionLost`, and resumed; a truncated file is never committed under the final name. |
| F09 | Stall after `docker compose pause` | `pause`, then `unpause` after 5 s | Middle of a transfer on SFTP, FTP, S3 | Stall detected within 3 s; after unpause the transfer resumes and is byte-exact. An upload notices a stall after one to two times the limit and then waits for the final reply, so the FTP upload test injects 500 ms for the data stall and for the abort. |
| F10 | True half-open | `netem loss 100%` | Idle browse session; middle of a transfer | Loss is detected by the mechanism of protocols.md section 2.3 within 5 s at test values; state becomes `reconnecting(attempt)` and, after the configured attempts, `disconnected`; no call hangs longer than 5 s. |
| F11 | Server restart in the middle of a transfer | `docker compose restart <service>` when progress reaches 50% (WebDAV: after 8 of 64 MiB, because `httpd` ends its reply before it stops, and the buffers on the way take over 11 MiB) | SFTP, FTP, S3 multipart, WebDAV | Reconnect and resume; `createDirectory` and `rename` steps that were already done are not reported as errors; the S3 upload id is reused when the server still knows it and the upload is restarted when it does not. |
| F12 | TLS failure on the FTP data connection | Client test hook that disables session reuse against `vsftpd-tls12`; `reset_peer` on the data proxy directly after connect | FTPS `LIST`, `RETR`, `STOR` | For a refused session: exactly one new control connection and one repeat, then the typed error of protocols.md section 6.2; vsftpd 3.0.5 closes the control connection after the refusal, so the backend session is then lost (`connectionLost`) and the next operation needs a new one. The typed error is the `522` of the server, for `LIST` too. "Usable" means that the pool opens a new session. For the reset: `connectionLost`; vsftpd closes the control connection then as well, so this also costs the session. In both cases nothing is left under the final name. The reverse case passes: reuse enabled against `vsftpd-tls12` and `vsftpd-tls13`. |
| F13 | Certificate problems | Endpoints `*_SELFSIGNED`, `*_WRONGHOST`, `*_EXPIRED`, `CFM_TEST_TLS_12ONLY`, `_13ONLY` | FTPS control; HTTPS | The engine raises `confirmCertificate` with the right reason; refusal gives `certificateRejected`; no credential is sent before the decision (checked in the server log). The HTTPS part (`Fault_WebDAV_Certificates`) runs on macOS only (section 20, S8). |
| F14 | Host key changes between two connections | Switch the upstream of proxy `ssh-swap` | SSH connect | The second connection raises `confirmHostKey` with state "changed"; refusal gives `hostKeyRejected`; no authentication attempt reaches the server (checked in the `sshd` log). Suite `Fault_SSH_HostKey`; only fault tests switch `ssh-swap`. |
| F15 | Authentication expiry | Change the password or disable the user through the SFTPGo REST API during a session, then drop the connection; revoke the S3 key; sign S3 requests with a clock 20 minutes off | Reconnect on SFTP and FTP; next request on WebDAV and S3 | `authenticationFailed` with a reason. Reconnection stops at once and raises no prompt (protocols.md section 2.3, rules 4 and 5); the connection becomes `disconnected`, and the prompt appears only when the user reconnects. The clock-offset case follows the S3 clock-skew rule of protocols.md. SSH is the exception to "no prompt": it raises `needCredential` again (rule 4), within the one attempt up to three times for each way to log in, and no other attempt follows (`Fault_SSH_AuthExpiry`). |
| F16 | Disk full on the server | Upload 32 MiB into the 16 MB tmpfs; SFTPGo user quota of 16 MB | SFTP, FTP, WebDAV upload | `insufficientSpace` or `quotaExceeded` where the protocol reports the cause (FTP `452`/`552`, WebDAV `507`); for SFTP version 3, which reports only a generic failure, the mapping specified in protocols.md. Not retried. With `insufficientSpace` and `quotaExceeded` the temporary file is removed. vsftpd 3.0.5 reports a full disk as `451 Failure writing to local file.`, which is `other`: the item fails and its partial file stays until the job is removed (transfers.md section 5). SFTPGo 2.8.0 answers `552` only if the quota is used up before the upload; if it runs out in the middle, SFTPGo removes the file and answers `550` without the cause, which is `permissionDenied`. |
| F17 | Rate limiting | Transcript server: `503 SlowDown` with `Retry-After: 2`, FTP `421`; vsftpd with a limit of 2 connections per client (`max_per_ip=2`, checked with vsftpd 3.0.5) | S3 and WebDAV requests; FTP connect of a third transfer session | `serverBusy`; retried after at least the stated delay; the pool lowers the number of transfer sessions and does not fail the job. |
| F18 | Passive port exhaustion | Open 4 data connections and hold them | FTP | The fifth operation waits or fails; no deadlock, and a job goes on when a port is free. vsftpd answers `500 OOPS: vsf_sysutil_bind`, which is `serverBusy`; SFTPGo answers `421`, which is `connectionLost` after login (protocols.md section 6.5). Both end the session. |

## 9. Transfer engine tests

Unit tier (`Unit_Transfer_*`), using `InMemoryFileSystem`, `SyntheticFileSystem` and `FaultyFileSystem`:

- **Resume correctness.** For file sizes 0, 1, 256 KiB and 10 MiB plus 3 bytes, and for a failure injected after every chunk boundary and at three offsets inside a chunk, the transfer is interrupted and resumed. The destination's SHA-256 equals the source's, the destination length equals the source length, and the count of bytes written shows that no more than one chunk was written twice.
- **Conflict policies.** Each policy defined in transfers.md is run against each combination of source kind and existing target kind (file onto file, file onto directory, directory onto file, directory onto directory) with newer, older and equal timestamps at each precision. The test asserts the resulting tree and the `conflictRaised` events.
- **Temporary name then rename.** At every injected failure point the final name holds either the complete old file or the complete new file.
- **Journal.** Every state transition is written before it is acted on. A journal cut off at every byte position (simulating a crash during a write) opens without error and yields a consistent queue.
- **Interruption matrix.** `Unit_Transfer_Recovery` cuts an engine off before and after each journal write and each changing call, and while it verifies, for every action and every `step` value; a new engine goes on with the same journal and files, also as if the Mac had restarted with damaged partial files. The job completes once, the tree is as without the cut, and no `.cfmpart`, `.cfmold` or marker is left. Seven scenarios are cut twice. The two undecided cases of transfers.md section 14.3 are the only ones allowed, and an upload of somebody else for the same name is never touched. Batch renames are cut as a swap, a cycle of three beside a plain rename, a chain, changes of case and of Unicode form, and a cycle without regard to case; no `.cfm-rename-` name is left. It also cuts copies with verification `none` to sinks that publish, and copies that continue a file with its final name. A new `step` does not compile in the tests until it is listed there.
- **Scheduling and retries.** With an injected clock: at most the allowed number of sessions per connection are used; a retryable error is retried according to the policy and a non-retryable error is not; pause, resume and cancel are honoured in every job state.

Integration and fault tiers (`Integration_Transfer_*`, `Fault_Transfer_*`): the same resume and conflict checks between real backends (SFTP to S3, FTP to WebDAV, local to SFTP on macOS). So far `Integration_Transfer_FTPToWebDAV`, `Integration_Transfer_FTPToSFTP` and `Integration_Transfer_SFTPToS3` copy a tree there and back. `Integration_Transfer_LocalToSFTP` does the same through the connection pool, with 2,000 small files and one of 256 MiB, and also moves a tree. `Integration_Transfer_RemoteToRemote` copies a tree from `sshd-main` to `sftpgo` and back through the pool, and two trees in opposite directions at once, with every allowed session of both connections in use. `Integration_Transfer_Resume` stops a transfer between `sshd-main` and a file system in memory at 40% and lets it go on. `Fault_Transfer_ServerRestart` restarts `sshd-main` in the middle of an upload and of a download (F11). Conflicts between real backends, and resume between two of them, are not covered.

- **Crash recovery.** A Swift Testing exit test (`#expect(processExitsWith:)`, Swift 6.2 and later) runs a transfer of a 64 MiB synthetic file in a child process. A `FaultyFileSystem` hook sends `SIGKILL` to that process after 20 MiB. The parent test then opens the same journal in a new engine instance and lets it resume. The result must be byte-exact, the journal must show the job as completed once, and no temporary file may remain. The destination is a temporary directory through `LocalFS`, on macOS only (`LocalDisk_Transfer_CrashRecovery`), once continued where it stopped and once from zero as after a restart of the Mac. `Integration_Transfer_CrashRecovery` does it with an upload to `sshd-main`, on macOS and Linux; there the new engine starts from zero, because it does not trust a remote file that was being written (transfers.md section 7.2, check 4). The same scenario at process level, with the real XPC service, is in section 12.
- **Cancellation latency.** Cancel is called during a transfer in each of these states: healthy at full speed, bandwidth capped, blackholed (F06), paused server (F09). The job reaches the cancelled state and the socket or child process is closed (observed on toxiproxy or with `kill -0`) within 1 s, as required by architecture.md section 9. `Fault_Transfer_Cancellation` does this for SFTP in both directions and asks with `kill -0`.
- **Back-pressure and memory ceiling.** A 5 GiB file is copied from `SyntheticFileSystem` to a `SyntheticFileSystem` sink that delays every write by 1 ms. The test runs as an exit test and samples resident memory at every write; the baseline is taken after the first 8 MiB. The peak must stay within 64 MiB of the baseline. Without CryptoKit it copies 128 MiB. In the nightly tier `Integration_Transfer_RemoteToRemote` copies four files of 64 MiB from `sshd-main` to `sftpgo` with a 512 KiB/s cap for 60 s, also as an exit test, to show that a slow destination does not make the engine buffer the source: it grew by 36 MiB, and by 161 MiB with the window of the SFTP session removed. The baseline is taken when the job is submitted.

## 10. Sync engine tests

`SyncEngine` compares two trees and produces a plan. Tests are property-style: there is no property-testing dependency; `TreeBuilder` generates trees from a seed, the seed is printed on failure, and each property runs the seeds 0 to 499 per push and 20,000 from a random first seed, which is printed, in the nightly tier. The nightly run takes about 25 minutes in a debug build and half a minute in release (`-c release -Xswiftc -enable-testing`).

Properties:

1. After executing the plan for a one-way sync from A to B, comparing A with B yields a plan without actions. Where B was made from A every entry is then identical, except files without a time, which stay undetermined.
2. Executing the same plan twice gives the same result as executing it once.
3. The plan never contains an operation outside the two roots.
4. A dry run, which is a comparison and its plan, changes nothing on either side.
5. For two-way sync, an item changed on exactly one side is copied to the other, and nothing is deleted. Two-way sync keeps no record of earlier runs, so of an item that was changed on both sides the newer one wins, and it is a conflict only where the order is undetermined (transfers.md section 18.1).
6. The plan for identical trees is empty for every combination of the capabilities that the comparison looks at, compared by size and time. Files without a time are the exception: they are conflicts, or Mirror copies them.
7. Nothing is lost: excluded, unreadable and doubtful items stay as they are, only Mirror deletes, and outside Mirror a file is overwritten only by one that is clearly newer.

Explicit cases:

- **Timestamp precision.** One side reports seconds, the other minutes or days (FTP `LIST`), with and without a known time zone. Files whose timestamps are equal within the coarser precision are treated as unchanged when sizes match. Cases: 2 s granularity (FAT), a listing without a year, a listing exactly six months old.
- **Clock skew.** The remote clock is 5 minutes ahead, 5 minutes behind, and off by exactly 1 hour (a daylight-saving error). The skew alone never deletes a file, and never overwrites one that is newer by more than the skew, except in Mirror, where the source wins (transfers.md section 18.5). A file that has not changed, in a listing without a zone that is off by exactly 1 hour, is identical.
- Case-insensitive against case-sensitive sides, NFC against NFD names, symlinks on one side only, a file replaced by a directory, and an entry that disappears between compare and execute.

With real servers, `Integration_Sync_LocalToSFTP` (a local folder and `sshd-main`) and `Integration_Sync_SFTPToSFTP` (`sshd-main` and `sftpgo`) run one-way, Mirror and two-way syncs on seeded trees through a real transfer queue: both sides then hold what the mode says, and a second comparison has no action and no conflict. One test in each changes files between comparison and run. `Integration_Sync_FTP` does the first part with a local folder and the FTP of `sftpgo`, and mirrors new files from and to `vsftpd`, which has only `LIST`. They are in `Tests/SFTPBackendTests/`, because only that test target can import `SyncEngine` and `SFTPBackend` on Linux as well as on macOS: `EngineService` is macOS only, and `SyncEngine` imports no backend. No test there uses the Trash. SFTPGo makes no links, so it is the source of the server-to-server sync, and the two-way run has no link. `Integration_Sync_S3` (`seaweedfs`) and `Integration_Sync_WebDAV` (`httpd`), in the same target, run a one-way sync of a tree without links or times into an empty folder, once to the server and once from it, and expect a second comparison to find nothing to do: neither server keeps the time of the source, so this checks that a listing and `stat` agree on what was copied. In `Tests/EngineServiceTests/`, `Unit_Engine_HTTPLink` checks the link of S3 and WebDAV with a login of its own (questions, reconnection, close, and that a session token reaches neither the journal, nor a message to the app, nor the encoded connection), and `Integration_Engine_HTTPLink` opens both protocols through the real pools against `seaweedfs`, `httpd` and `httpd-tls`.

## 11. Local file system tests (L2)

These run only on macOS. Each suite creates sparse disk images in a suite-level fixture, `DiskImageTrait` in `Sources/TestSupport/DiskImages.swift`, and detaches them afterwards. No root access is needed. The `hdiutil` usage below works on macOS 27.2, which prints deprecation warnings for it in favour of `diskutil`.

```sh
hdiutil create -size 128m -fs APFS -volname CFMT -type SPARSE -nospotlight "$TMPDIR/cfm-apfs"
hdiutil attach -nobrowse -mountpoint "$TMPDIR/cfm-apfs.mnt" "$TMPDIR/cfm-apfs.sparseimage"
hdiutil detach -force "$TMPDIR/cfm-apfs.mnt"
```

- The first access to each mount runs in a child process with a 60 s deadline, because it can wait for a privacy prompt that nobody answers.
- Clean-up detaches the mount points that the file system shows in the suite's own directory, with `-force` only when a plain detach fails and the volume is still there. `hdiutil info` is used only for images that are attached but not mounted: it lists all images of the Mac, and its entries can be incomplete while another image is being attached or detached.
- On the hosted CI runner, `hdiutil detach` sometimes reports an error although the volume is gone; the clean-up accepts that.

| Volume | `-fs` value | What is checked there |
|---|---|---|
| APFS | `APFS` | Conformance suite; clone verification; extended attributes and Finder tags preserved; trash. |
| APFS, case-sensitive | `Case-sensitive APFS` | Conformance suite with `caseSensitive` true; copying `a.txt` and `A.txt` to the case-insensitive volume raises a conflict. |
| HFS+ | `HFS+J` | Conformance suite with the decomposed-name normalisation declared for C32. Names are stored decomposed (NFD): a name written as NFC is found again. A byte that is not UTF-8 is stored as `%XX`. No clone support, so copy falls back to a byte copy. |
| exFAT | `ExFAT` | Conformance suite with decomposed names and `._` companions declared; C09, C25 and C35 are skipped because there are no symlinks and no permissions. No POSIX permissions, no symlinks; extended attributes become `._` files, which are listed as hidden entries; names are listed decomposed (C32); timestamp granularity. |

Further cases:

- **Clone verification.** After copying a 32 MiB file within the APFS volume, the volume's free space has changed by less than 1 MiB and the two files share content (`URLResourceKey.mayShareFileContentKey`). After copying to another volume the free space there has fallen by about 32 MiB. Changing the copy leaves the source unchanged.
- **Trash.** Only items on the images are trashed, behind a check of the device, so that nothing reaches the user's own Trash. The volume without a Trash is a writable image whose `.Trashes` is a regular file. All tests on one image share its Trash, so a test that checks that a name in the Trash is free again uses a file name of its own.
- **Read-only volume.** An image attached with `-readonly`: `capabilities.readOnly` is true and every mutation fails with `readOnly`.
- **Full volume.** An 8 MB image filled to the last megabyte: a copy fails with `insufficientSpace` and the partial file is removed.
- **Permission denied.** A directory with mode `000`, a directory without the execute bit, a file with the user-immutable flag (`chflags uchg`), and an access-control entry that denies delete. Each gives `permissionDenied`; tests run as a normal user.
- **Names.** A 255-byte name, a path longer than 1,024 bytes, names in NFC and NFD that differ only in normalisation, names with a trailing dot or space, and names that are not valid UTF-8 where the volume allows them. `FileName.raw` round-trips. On macOS 27.2 APFS (`EILSEQ`) and exFAT (`EINVAL`) refuse names that are not valid UTF-8 and HFS+ escapes them, so `Unit_Local_EntryMaker` and `Unit_Local_BulkRecords` cover the raw round trip.
- **Special files.** Symlink loops, dangling symlinks, hard links, a FIFO and a sparse file: listing never hangs and copying never reads a FIFO.
- **Disappearing volume.** `hdiutil detach -force` during a copy gives `connectionLost` or an `other` error with the system code, not a crash.
- **FSEvents.** The watched folder is on a mounted image. Tests wait for a change with a deadline and then compare a fresh listing with the directory; they do not assert an exact event sequence, and are `.serialized`. That something is not reported is checked against a second watcher that does report.
- **Volumes.** Tests attach their own images, look only at their own mount points and eject only their own images. The images are hidden from Finder, so the tests ask `VolumeList` for hidden volumes too.
- **SMB mounts** (`Integration_Local_SMBMount`, needs the `samba` service, so a developer Mac with Colima; hosted macOS runners have no containers). The test passes the test user's password to `NetworkShareMounter` and forbids the sign-in window. Only tests may do that. It mounts, lists, finds the mounted share again, maps errors, watches for a change that is made on the server, and ejects. It also stops the service with a share mounted and starts it again. It runs unattended (macOS 27.2.1), but the shares show in Finder for some seconds. What needs the window is in the manual item "SMB share".
- **Large directory.** Creating and listing 100,000 entries is a performance test (section 14), not part of every push.

## 12. XPC tests (L5)

XPC services can only be launched from inside an app bundle, and the app has no Xcode project that could host a test bundle (architecture.md section 3). The tier is therefore built the simplest way that works with a script-built bundle:

1. `BUNDLE_CONFIG=debug scripts/bundle.sh` assembles a debug `build/CleanerFiles.app`. Debug bundles, and only debug bundles, contain the executable `Contents/MacOS/EngineProbe` (the SwiftPM executable target `EngineProbe`) next to the app's own. When such a bundle is signed ad hoc, the script also sets the compile-time flag that drops the XPC peer requirement ([security.md](security.md) section 13.1); without it no ad hoc bundle could reach its engine. The script writes the bundle's absolute path to `build/bundle.env` as `CFM_APP_BUNDLE=<path>`.
2. The `XPC_` suites are ordinary Swift Testing suites in `Tests/EngineClientTests/` (`XPC_Engine_AskpassPeer` and `XPC_Engine_AskpassGroup` in `Tests/SSHTransportTests/`), run with `swift test --filter 'XPC_'`. They find the bundle through the environment variable `CFM_APP_BUNDLE` and, when it is not set, through `build/bundle.env`. When neither names an existing bundle the suites are skipped with `.enabled(if:)`, like a suite whose server is absent, unless `CFM_TEST_REQUIRE_BUNDLE=1` is set, as it is in CI.
3. Each test starts `EngineProbe <scenario>` with Foundation `Process`. The probe links `EngineClient`, opens an `XPCSession` to the bundled service `org.crusell.cleanerfiles.Engine`, runs the named scenario and prints one JSON object per line on standard output: results, timings, and the engine's process identifier from the `hello` reply. The test asserts on those lines. To test crash recovery the test sends `SIGKILL` to that process identifier while the probe is running and reads what the probe reports next.
4. `EngineProbe` contains scenarios only; every check it performs goes through the public interface of `EngineClient`, and in `relaunch` also through the models of a pane in `AppCore`. It is never part of a release bundle, and `scripts/release.sh` fails if it finds it. Its scenario `serve` reads one `ProbeCommand` per line on standard input and writes `ProbeAnswer` lines, so that the conformance checks run in the test process on the `RemoteFileSystem` inside the probe. It also writes each question of the engine (`needCredential`, `confirmHostKey`, `confirmCertificate`) to the test and waits for the `.answer` command; a test that gives no answers refuses them all. A secret crosses that pipe in clear text, so only generated secrets are used. `ProbeRunner` removes `SSH_AUTH_SOCK` from every run of the probe, so that no XPC test reaches the user's agent. The debug connection takes a file count, a tree, a delay before each batch and a read-only switch (`DebugConnection.Setup`), and `stat` of `batch-counter` in its root gives the number of batches that its listings have produced. The scenarios `submit`, `coalesce`, `crash-transfer` and `shutdown` copy a local folder through the queue, one at a time (`TransferGate`); `measure` and `cancel-measure` cover `measureTree`, and `list-jobs` measures the size and time of `listJobs`.

The probe is in `Contents/MacOS/` because launchd does not find the bundled XPC service for an executable in `Contents/Helpers/` ("No such process"); from `Contents/MacOS/` it does (spike S13).

A test that kills the engine must know its age. launchd holds the relaunch of an engine that ended less than 10 s after its start until those 10 s have passed (architecture.md section 5.1), so a test of the 2 s recovery limit first lets the engine run for at least 10 s, and any other test that restarts the engine allows 15 s.

The limits of `XPC_Engine_CrashRelaunch` and `XPC_Engine_EventCoalescing` hold on a Mac that does little else. If one of them fails while builds or other tests run, repeat the suite alone before looking for a fault.

Pure logic that does not need a second process (message encoding, protocol version check, the event coalescer with an injected clock) is in `Unit_Engine_*`. `Unit_Engine_XPCPeer` uses the real XPC types over an anonymous listener inside the test process: refusal of another team, the end of a session, a reply after the end, and the release of a closed session.

| Suite | Check |
|---|---|
| `XPC_Engine_RoundTrip` | `connect`, `list`, `stat` and `submit` (a local folder, compared byte by byte) through `EngineClient` against the real `CleanerFilesEngine.xpc`, with an `InMemoryFileSystem` registered in the engine through a test-only connection type that exists only in debug builds. The `RemoteFileSystem` proxy passes its conformance profile (section 4.2). A listing of 100,000 entries arrives as 100 batches of 1,000 in order, and is complete also when the final reply overtakes the last batch: the reply carries the batch count and the proxy waits for that many. Cancelling the task that reads a listing ends the stream within 1 s, measured in the probe. The stream ends without the engine, so the proof that the engine stops is the batch counter of the debug connection: two readings 1 s apart differ by at most one batch. |
| `XPC_Engine_EngineRequests` | The engine sends `needCredential`, `confirmHostKey` and `confirmCertificate`; the app replies; the engine continues. A reply that never comes times out in the engine and fails the connection with `authenticationFailed`. An engine-initiated request works while an app request is still outstanding. A connection that is dropped while the app thinks gives `requestCancelled`, and the task of the handler is cancelled. The debug connection asks the questions in `DebugConnection.Setup.prompts` before it opens. |
| `XPC_Engine_CrashRelaunch` | The test kills the engine process with `SIGKILL` during an active transfer, once the engine has run for at least 10 s. Within 1 s every connection reports `disconnected`; the next request makes a new session, relaunches the engine and is answered within 2 s; the transfer queue is restored from the journal and the transfer completes byte-exact. No nightly run repeats it yet (`M9-T09`). A second case kills an engine right after its start: the request is held, not failed, and is answered within 15 s, and the pane shows the waiting state meanwhile. The transfer is the scenario `crash-transfer`; the scenario `relaunch` shows a folder of the debug connection in a `ListingModel`: it becomes `disconnected`, and after `connect` it is listed again. |
| `XPC_Engine_KeychainIsolation` | The app, run as `CleanerFiles --keychain-check` (debug builds only, because macOS gives the entitlement to no other executable than the app's), adds, reads, updates and deletes a local item with an account of its own. While the item is there, `EngineProbe keychain` asks for it with the same query and gets `missingEntitlement`. The probe stands for the engine: both are signed without entitlements, which `scripts/check-entitlements` checks. Skipped unless the bundle was built with `PROVISIONING_PROFILE`. |
| `XPC_Engine_EventCoalescing` | A job that produces 1,000 progress updates per second for 3 s delivers at most 10 `jobProgress` events in any window of 1 s, and the last event, the terminal `jobStateChanged`, carries the final byte count. The load is 6,000 sparse files just above 256 KiB: each that completes is a saved change, so an update. A quiet Mac makes more than 1,000 per second; the test accepts at least 100, for at least 3 s. The probe takes the time when it reads an event, so 11 are accepted if the probe itself was 25 ms late or more, and a run in which it was 100 ms late is repeated, three runs at most. Exactly 1,000 updates per second are tested with an injected clock in `Unit_Engine_EventCoalescer` and `Unit_Transfer_Progress`. With 50 jobs the limit holds for each job; there is no event for the aggregate, which the app adds up. `jobStateChanged` events are never dropped or reordered. |
| `XPC_Engine_Shutdown` | `prepareShutdown` during a transfer answers within 1 s. When the reply is there, and the session is still open, the log of the journal is empty and `clean_shutdown` is 1. The next engine, with automatic resume off, has the job as `paused` with `restoredPaused`; after `resume` the copy is byte-exact. |
| `XPC_Engine_MeasureTree` | Progress and then the exact total for a local tree. After a cancel at the first progress, two readings of the batch counter 1 s apart differ by at most one. |
| `XPC_Engine_SyncPlan` | `syncCompare` of 2,000 files of a debug connection with an empty one: progress, a plan with 2,000 entries to copy, four pages of 500 with each index once, and after `discardSyncPlan` a page is `other("EngineService", 3)`. |
| `XPC_Engine_SFTPListing` | Against a `LoopbackSSHServer` (section 6): `connect` with an encrypted key, the host key question answered with trust only if the fingerprint is that of the server, the passphrase given in the test, a recursive listing of a seed tree (names, kinds, sizes), the target of a link, the advertised limit of 8 concurrent operations, the key in the engine's `known_hosts`, and no `ssh` process left after `disconnect`. The home of `ssh` is `debug-home` in the support folder, which the test makes before the probe starts. |
| `XPC_Engine_PeerRequirement` | A copy of `EngineProbe` re-signed by the test with a different identity (ad hoc, when the bundle is signed with a real identity) is refused. The requirement is set on the listener and on each accepted session. The test is skipped, with that reason, when the bundle itself is ad hoc signed, as in CI, because such a bundle is built without the requirement ([security.md](security.md) section 13.1); it then runs only on a developer Mac. The same holds for the peer check of the askpass socket. |
| `XPC_Engine_AskpassPeer` | With a valid token the bundled `cfm-askpass` is answered; an ad hoc signed copy with the same identifier is refused, and so is the bundled one when another team is required. Other programs of the bundle do not meet the requirement. Skipped on an ad hoc bundle, like `XPC_Engine_PeerRequirement`. |
| `XPC_Engine_AskpassGroup` | The bundled `cfm-askpass` is refused outside the process group of the attempt's `ssh` and answered inside it. An ad hoc bundle will do. |
| `XPC_Engine_Service` | `hello` is answered by another process; a listing of 2,500 entries arrives in three batches; a local folder is listed; an engine that launchd did not start exits with status 1 and does not crash. |
| `XPC_Engine_Lifetime` | Four sessions opened one after another reach the same process; the engine ends by itself 2 s after the last one, or later while its journal waits for a busy disk (15 s are allowed), and removes its runtime directory; no engine is left 5 s after the probe has quit, and the next engine removes the directory that was left. A connection that ends with a listing under way (closed, or released with its last stream after the stream was read or dropped) does not trap, and the engine still ends by itself. |

## 13. UI tests (L6)

XCUITest is the only UI automation interface; Swift Testing has none. XCUITest needs an Xcode test bundle, and the only Xcode project is `Extensions/CleanerFilesExtensions.xcodeproj`, which appears in roadmap milestone 8 (architecture.md section 3). The smoke tier therefore exists from milestone 8: roadmap task `M8-T09` writes all ten tests. The bundle `UISmokeTests` has no host app; each test launches the app that `scripts/bundle.sh` built, with `XCUIApplication(bundleIdentifier: "org.crusell.cleanerfiles")`, after the debug bundle has been registered with Launch Services (`lsregister -f` on the path from `build/bundle.env`, done by the test bundle's set-up). That this launches the script-built bundle and not another copy of the app on the Mac is **unverified**: spike S13 did not run XCUITest. `M8-T09` checks it; the fallback is `XCUIApplication(url:)` with the bundle's path.

Before milestone 8 the ten journeys below are still checked, in two parts that each roadmap task names: a `Unit_App_` suite on the `AppCore` model (and a `PaneUI` controller test with an off-screen view where that is feasible under `swift test`), and a manual step with an exact sequence of actions and the expected result, run on `build/CleanerFiles.app`.

The smoke tier is deliberately small: at most 10 tests and 10 minutes. It runs against two temporary folders and the native SFTPGo server from `scripts/test-servers up --native`. Every table row, toolbar item and sheet button has an `accessibilityIdentifier`, from the task that creates the view, so that the tests of `M8-T09` need no change to the views.

The smoke tier covers:

1. Launch: a window with two panes appears within 5 s; each pane shows a temporary folder passed as a launch argument (`-leftFolder <path> -rightFolder <path>`, an absolute path or one that starts with `~`; they count for the first window only).
2. Keyboard navigation: move the selection, open a folder, go to the parent, switch pane.
3. Local copy between panes: the transfer panel shows the job and reaches "completed"; the file exists in the other pane.
4. Conflict: copying again raises the conflict sheet; "Skip" leaves the target unchanged.
5. Inline rename and delete to the trash.
6. Connect to SFTPGo by SFTP with a password from `.env.generated`: the host-key sheet appears and is accepted; the remote listing appears.
7. Upload a file and download it again; both jobs complete.
8. Quick Look opens for a selected local file.
9. Quit during an active (bandwidth-capped) transfer: the "transfers are active" prompt appears.
10. Engine crash: after the engine is killed, the remote pane shows the reconnect banner and recovers on reconnect.

Not covered by automation: drag and drop between panes, context menus, and the Finder Sync and Share extensions. They are known to be unreliable under XCUITest (unverified, from experience) and are on the manual checklist. Whether the ten tests above are stable on the hosted `xcode-27` image is also unverified; [roadmap.md](roadmap.md) risk R20 covers both points.

The ten tests are the whole automated UI tier; no later feature adds an eleventh (the Finder Sync registration check that spike S7 leaves behind is part of test 1). A user-interface feature that is not in the list (the sync window, the command palette, Settings, the terminal panel, the Send sheet and so on) is verified in two parts, and a roadmap task for such a feature names both in its acceptance criteria: (a) a `Unit_App_<Subject>` suite that drives the feature's `AppCore` model with a fake engine and asserts the messages it sends and the state it reaches; (b) a manual step written as an exact sequence of actions and the result to observe, run against the two temporary folders or the native servers of `scripts/test-servers up --native`.

Snapshot testing (comparing rendered views with stored images) is not used in v1. It would need a new dependency and therefore an ADR; rendered output of the system's Liquid Glass materials changes between macOS point releases and hardware, so reference images would need frequent replacement; and a known issue on the hosted `xcode-27` image affects window captures. Visual review against the mockups in `docs/design/` is on the manual checklist.

## 14. Performance benchmarks (L8)

`Perf_` suites run only with `CFM_PERF=1`, built in release mode. Each benchmark runs 5 times and reports the median.

A few timing checks run in the default tiers. They judge the best of several rounds, because other work on the machine only adds time: 20 ms from navigation to listing (`LocalDisk_Local_PaneRefresh`), and that measuring 100,000 selected items does not hold up the main actor (`Unit_App_PaneFolder`). The exception is the 500 ms in which a new file must appear, which every round must meet.

| Benchmark | Target | Source of target | How it is measured |
|---|---|---|---|
| First rows of a 100,000-entry local folder | 100 ms | architecture.md section 9 | `Perf_Local_Listing`: sparse APFS disk image of 20 GB with 100,000 empty files; time from `list` to the first batch. `M1-T19`: 2.6 ms on the reference Mac (M1) and 1.7 ms on an M3; right after the volume was attached 114 ms and 89 to 96 ms. The volume must not be small: on one of 1 GB, `ls -l` too takes 8 s for these files instead of 0.5 s. |
| Complete listing of the same folder | 2 s | architecture.md section 9 | Time until the stream finishes; 0.18 s and 1.0 s in the same runs. The peak memory with all entries kept, measured in a process of its own, may be 60 MB ([local-files.md](local-files.md) L-P10, without the attributes that are read later); 35 MB. Sorting 100,000 entries by name is reported separately. |
| Pane with 100,000 rows | No main-thread block longer than 100 ms during load and scroll | derived from the above. Spike S14 met it for loading and scrolling with self-drawn cells, not for resizing the window; the real view meets it for all three (`M1-T13`: 49 ms at most, resizing 38 ms) | `Perf_App_PaneLoad` hosts the pane in an off-screen window under `swift test`. A second thread measures the longest main-thread block. Scrolling smoothness on a visible window is on the manual checklist. |
| One listing batch of 1,000 rows, list scrolled | p95 at most 33 ms, maximum 50 ms | [ui.md](ui.md) section 2.7; relaxed from 8 ms, which no variant met in spike S14 | Main-thread time of applying the batch and releasing the old rows, in `Perf_App_PaneLoad`: the controller times its signpost intervals with `ContinuousClock`, because `OSLogStore` does not return the signposts of its own process. `M1-T13`: p95 17 ms, maximum 19 ms. |
| Icon view with 100,000 items | No main-thread block longer than 100 ms during load and scroll | as for the pane; `M4-T09` on an M3: 34 to 54 ms while loading and 26 to 28 ms while scrolling (medians of seven runs); single peaks under load reached 80 ms, and once 102 ms | `Perf_App_IconView`, with the real icons and thumbnails, in an off-screen window. |
| A local folder of apps, each with its own icon | No main-thread block longer than 100 ms | as for the pane; `M1-T13`: 47 ms at most with the system's icon cache warm | `Perf_App_PaneLoad`. |
| Select All on 100,000 rows | 50 ms | [ui.md](ui.md) section 2.7; **missed**: 65 ms in `M1-T13` (roadmap section 9, gap 19) | `Perf_App_PaneLoad`. |
| Sorting 100,000 entries by name | 300 ms | [local-files.md](local-files.md) L-P2, roadmap `M1-T11` | `Perf_Local_Sorting`: one batch of 100,000 entries appended to an empty listing, one name in eight with diacritics. 0.13 to 0.26 s on the shared development Mac, so a strict run can fail while other builds are running. |
| Batch rename preview of 10,000 items | 1 s | [transfers.md](transfers.md) section 20.1, roadmap `M4-T07` | `Perf_Local_BatchRenamePreview`: rules Replace Text with a regular expression, Number with five digits and Title Case on name and extension, off the main actor. `M4-T07` on an M2 (16 GB), median of 5 in three release runs: visible rows 2.0 ms, all rows with their problems 79 to 81 ms, longest main-actor gap 2.2 ms; `makeName` for the 10,000 new names on the local disk 2.2 to 2.5 ms. |
| One update of the transfers table | 8 ms | [ui.md](ui.md) section 2.7; 5.9 to 7.4 ms in S14, thin margin | `Perf_App_TransfersTable`: main-thread time of an in-place update of the visible rows, 5,000 rows, 20 running jobs, 10 updates per second, at the default height of the panel and at twice that, with the quit gate and the eject model following the queue. The SwiftUI views and the Dock icon are not in it. `M2-T20`, shared Mac under load: median 4.1 and 7.4 ms, p95 above 8 ms; not met yet. |
| Sync preview with 10,000 rows | No main-thread block longer than 100 ms while scrolling and changing an action | roadmap `M4-T04`; open: in a debug build on a busy Mac the slowest jump of one page took 94 to 193 ms, of which at most 74 ms CPU; changing an action at most 10 ms | `Perf_App_SyncPreview`. |
| Archive index of a compressed tar | 2 s per gigabyte of uncompressed data | `M7-T02`; spike S9: 1.2 to 1.9 s on an M1; 1.1 s on an M1 and 0.75 s on an M3 with the finished index | `Perf_Archive_Index`: a tar.zst with 1 GiB of text that zstd makes about three times smaller. |
| Archive index of a zip with 100,000 entries | 1 s | roadmap `M7-T02`; 0.6 to 1.06 s in spike S9, 0.5 s on an M1 and 0.4 s on an M3 | `Perf_Archive_Index`: 5,000 bytes in each file. |
| Largest archive index | less than 500 MB of memory; 1 s to load from the cache | roadmap `M7-T02`; tar.zst 347 MB, zip 386 MB, both at most 0.5 s on an M1 | `Perf_Archive_Index`: 998,000 files, close to the limit of 1,000,000 entries. Each archive in a process of its own; its whole memory counts, until the index has been saved. |
| Cancellation latency | 1 s | architecture.md section 9 | As in section 9; the maximum of 20 runs is reported. |
| Progress event rate | 10 per second per job | architecture.md sections 5 and 9 | Counted in the XPC tier. |
| Memory during a 5 GiB transfer | Peak within 64 MiB of baseline | chosen here | Section 9. |
| Remote listing of 100,000 entries through XPC | 1 s on top of the backend's time | chosen here; 0.38 to 0.67 s in spike S13 | `InMemoryFileSystem` behind the engine. |
| XPC event throughput | 5,000 small events per second without a main-thread stall | ADR 0001; met in spike S13 | XPC tier. |
| Transfer, journal and sync targets P1 to P12 | as stated there | [transfers.md](transfers.md) section 21 | `Perf_Transfer_*` and `Perf_Sync_*`, one benchmark per target; remote targets use `sshd-main` without toxics, and with a `latency` toxic of 80 ms for P2. |
| Upload of small files over SFTP (P3) | Within 20% of `/usr/bin/sftp` | [transfers.md](transfers.md) section 21; **missed** without delay (roadmap section 9, gap 28), so a strict run fails | `Perf_Transfer_SmallFiles`: queue, data path and pool against a `LoopbackSSHServer`, `put -r` in turn; 20,000 files of 4 KiB (3 runs) and 400 with 20 ms of added round trip (5 runs), about seven minutes. No baseline yet: it comes from the reference Mac. |
| Sync comparison of two trees of 100,000 files in memory | 1 s | P12 (10 s) without the disk; `M4-T01` on an M3: 0.17 s; the modes and exclusions of `M4-T02` are not measured on a quiet Mac yet. The cases: plain, ignoring case, with exclusions, Mirror | `Perf_Sync_Compare`. |
| SFTP codec in memory | At least 1 GiB/s encode and decode of data packets | chosen here; `M3-T12`: encode 6.0 to 6.7 GiB/s, decode 16.9 to 23.9 GiB/s | `Perf_SFTP_Codec`: 1 GiB in packets of 261,120 bytes, decoded from chunks of 64 KiB; in memory, no server. |

Tracking: each run writes `.build/perf/<date>-<commit>.json` with the machine model, the OS version and every median. `Tests/Perf/baseline.json` is checked in and holds the accepted values from the reference Mac. The reference Mac is the product owner's development Mac, which the product owner provides for every baseline run (decided 2026-12-28; [roadmap.md](roadmap.md) section 6, Q8); its model is recorded in the file. With `CFM_PERF_STRICT=1`, a run fails when a value misses its target or is more than 20% worse than the baseline. The baseline is updated by hand in the same commit that explains the change. `writePerfResults` in `TestSupport` writes the file; only `Perf_Local_Listing` calls it so far. The comparison with the baseline is not built yet. Strict runs need an idle Mac: when the window server is busy, the main thread waits for it while it draws. Hosted CI runners have three cores and variable timing, so CI runs the benchmarks without the strict flag and only reports.

## 15. Security tests

| Suite | Check |
|---|---|
| `Unit_Security_ListingTraversal` | A server listing (FTP `LIST` and `MLSD`, SFTP `READDIR`, WebDAV `href`, S3 key, legacy SCP `ls`) that contains `..`, `.`, an absolute path, a name with `/`, an empty name, a zero byte or an `href` on another host never produces a `VFSPath` outside the listed directory. As [security.md](security.md) specifies, the backend drops such an entry and counts it; the test asserts the remaining entries and the count for every backend. |
| `Unit_Archive_Damaged` | The seven seed archives cut off at 25, 50 and 75 %: the names before the damage, then `protocolViolation`, also for every read and for a copy job, which leaves nothing at the destination. A zip with one damaged entry: the copy reports it and copies the others. Archives with one wrong bit, seeded: no crash, no hang and no untyped error; a wrong bit can also go unnoticed (the content of a tar has no checksum), or give `unsupported`, another name or a question for a password. 1,000 bits for each small archive built in code; for each seed archive 100, and 1,000 with `CFM_TEST_FAULT=1`. | Built in code, and `Fixtures/archives/` |
| `Unit_Security_ArchiveTraversal` | Archives built in code (zip, tar, 7z; the hard link only in tar, the false size only in zip) with entries named `../../evil`, `/etc/evil`, a symlink that points outside followed by a file written through it, a hard link to an outside path, duplicate names and a 4 GiB entry that claims to be 1 KiB. Also names with a backslash or a NUL byte, a link and a folder whose names differ only in case, set-user-ID modes, names that come twice while the index is being built, and a second archive whose folder meets the link of the first. Browsing shows them as specified, and a real copy job with the policy `overwrite` leaves everything beside the destination folder as it was: names, kinds, content, modes, dates and link counts. |
| `Unit_Security_HostileNames` | Names with control characters, a newline, the right-to-left override character, terminal escape sequences, a leading dash, 255 bytes and invalid UTF-8. `display` is safe to show (control characters replaced), `raw` is unchanged, and log output contains only the redacted or escaped form. |
| `Unit_SSH_Arguments` | For a host, user, port, jump host, identity path or remote path that starts with `-`, contains spaces, `%` tokens, quotes, a newline, shell characters (`` ` $ ; & \| < > ( ) { } # ``), a trailing backslash or `ProxyCommand=`: either the specification is rejected with `nameInvalid`, which carries the field name and never the value, or the value appears in the argument list as one element: after `--`, as the value of an explicit `-o Key=value`, or as the argument of `-l`, `-p` or `-J`. No element that begins with `-` is ever derived from user input. |
| `Integration_SCP_Fallback` | An SFTP connection through the engine's factory to `sshd-nosftp` and `dropbear` becomes one of legacy SCP, with two logins the first time and one after that; one host key question; a connection that asks each time falls back too; with `ssh.fallBackToSCP` false it fails with `unsupported`; a change to the login forgets the fallback; `sshd-main` stays SFTP; a connection of type SCP logs in once. |
| `Fault_SCP_Reset` | F05 through the real transfer queue between memory and `sshd-nosftp`, both ways: a reset after 12 of 32 MiB gives one retry that opens the file from byte 0, nothing has the final name before it, and the result is byte-exact. In `Tests/SCPBackendTests/`. |
| `Fault_SCP_Blackhole` | F06 on `sshd-nosftp`: a silent command, download and upload end with `timedOut` at the limits of section 8.1, and a cancel ends a command, and an upload with its clean-up, within 1 s. In `Tests/SCPBackendTests/`. |
| `Fault_SCP_Fallback` | With 100 ms of latency each way on `sshd-nosftp`, where the refusal of the master's `sftp` channel comes after the login has ended, the connection still falls back with two password questions; `sshd-main` with the same latency stays SFTP with one. Only toxiproxy is reset afterwards. |
| `Integration_SCP_ShellInjection` | Against `sshd-nosftp` and `dropbear`: listing, uploading, downloading and deleting files named `$(touch pwned)`, `` `touch pwned` ``, `a; touch pwned`, `a b`, `a'b`, `a"b`, `a!b`, `a\b`, `-rf` and a name with a newline, each with bash, fish and tcsh as the login shell, and with bash whose `.bashrc` prints on both streams and ends without a newline. Also `'; touch pwned; '`, `!!`, `$HOME`, `*`, `é` and a name that is not UTF-8. Afterwards no file named `pwned` is in the home folder, the test folder, `/` or `/tmp`, and each file round-trips or is rejected with `nameInvalid` (the newline). |
| `Integration_Security_LogRedaction` | The test plants unique secrets (`CFM-SECRET-<uuid>`) as the password, the key passphrase, the TOTP secret and code, the S3 secret key and an HTTP `Authorization` value. It runs connect, list, upload and download on every protocol with logging at debug level, with `ssh -vvv` output captured and with one forced failure per protocol. It then searches everything that was captured: the output of the redacting log wrapper through an injected sink, the `logLine` events, the unified log of the process on macOS (`OSLogStore`), the "Details" text attached to errors, and the transfer journal file. The secrets must not appear in plain form, base64 form or percent-encoded form. Zero matches is the only passing result. |
| `Unit_Security_AskpassSocket` | A prompt with a wrong or missing per-connection token, or from a program that fails the peer check, is refused; the socket file has mode `0600`; prompt and hint arrive byte for byte; the secret is erased once it is sent. |
| `Unit_App_UpdateInstallGate` | The updater never installs while transfers run ([ADR 0019](adr/0019-auto-update-sparkle.md), decision 9). `UpdateInstallGate` in `AppCore` is tested with a fake transfer queue and a fake remote-edit registry, without Sparkle: with no active job and no upload pending it allows the install at once; with an active job or a pending upload it defers; "install when transfers finish" calls the install handler exactly once when the queue becomes idle; "install now" sends `prepareShutdown` first and then calls the handler; "cancel" never calls it; a job that starts while the gate waits keeps it waiting. |

The updater itself (Sparkle's download, signature checks and installation) is not covered by an automated test, because it needs two signed and notarised builds and a web server. It is covered by the manual checklist item "Automatic update" in section 16.

## 16. Manual test checklist

Run before each release on a real Mac; results are recorded in the release notes draft. These cannot be automated because they need hardware, a second device, system consent prompts or a paid account.

The product owner provides everything these rows need (decided 2026-12-28; [roadmap.md](roadmap.md) section 6, Q8): a second Mac signed in to the same Apple Account (row "iCloud sync"), an AWS test bucket and a Cloudflare R2 account, a Backblaze B2 account or both (row "Real providers"), a FIDO security key (row "FIDO security key"), and 1Password and Secretive (row "1Password SSH agent"). The same AWS bucket serves the `Cloud_` tier.

| Item | Steps and expected result |
|---|---|
| 1Password SSH agent | Connect with a key held in 1Password: the 1Password approval prompt appears; the connection succeeds; no key file is read; macOS shows no privacy prompt. Repeat with Secretive, and both with Full Disk Access on and off. |
| FIDO security key | Connect with an `ed25519-sk` key: PIN prompt in the app, then the touch notice; touching the key connects. Removing the key gives a clear error. Repeat with the key as the login of a jump host. |
| Full Disk Access | Without the grant, open `~/Library/Mail`: the app explains how to grant access. After granting, the folder lists and a copy out of it (done by the engine) succeeds. Revoke and repeat. |
| Privacy prompts | First access to Desktop, Documents, Downloads, a removable volume and a network volume: one system prompt each, attributed to the app. A folder that a cloud service manages has a prompt of its own. |
| iCloud sync (release 2) | Two Macs on one Apple Account: create, edit and delete a connection on one; it appears on the other within 1 minute, with its password when "Sync with iCloud" is on and without it when off. Edit on both while one is offline: after both are online again, both show the edit made later (the conflict rule of [security.md](security.md) section 12.1). Sign out of iCloud on one Mac: its connections stay and are marked as not synced. |
| Real providers | Connect, list, upload 100 MiB (multipart), download, server-side copy and delete on AWS S3 and on each of Cloudflare R2 and Backblaze B2 for which the product owner has provided an account (at least one of the two), and there also a full and a ranged read of an object stored with `Content-Encoding: gzip`; one hosted WebDAV provider; one shared-hosting FTP server. |
| SMB share | With `scripts/test-servers up`, and once with a NAS, a Windows PC or another Mac: open `smb://<user>@127.0.0.1:4450/cfmtest` from Connect to Server. The macOS sign-in window appears; the pane opens the share and the volume is in Locations. Copy a file each way. Disconnect: the volume disappears. Connect again: note whether macOS asks again. Connect without a share name: the macOS share picker appears. Cancel the sign-in window: the pane keeps its folder and shows no error. |
| Finder Sync and Share extensions (release 2) | Context menu item appears in Finder; "Open in CleanerFiles" works; "Send to CleanerFiles" in the share sheet opens the app's Send sheet, and Send uploads the file. |
| Drag and drop, context menus | Between panes (a move within a volume, a copy between volumes, ⌘ between volumes gives an alert), to and from Finder, on a folder row after spring-loading, on a tab, a crumb and a sidebar favourite, a promised file from Mail or Photos into a pane, and file promises from a remote pane to the Desktop: a folder with 50 files is one job and appears when it ends, without a wait at the end; what the Finder leaves of a folder that fails halfway; a file into an app in a sandbox, without Full Disk Access; the same folder on the Dock's Trash does nothing. |
| Visual review | Light and dark appearance, increased contrast, reduced transparency and both ends of the glass slider against the mockups; a Retina display and a 60 Hz or 120 Hz display; VoiceOver reads pane rows and transfer state. |
| Shortcuts on a Swedish keyboard layout | Every shortcut of [ui.md](ui.md) section 3.1 can be typed, runs its command and is shown correctly in the menu. |
| Sleep and network change | Close the lid during a transfer; switch from Wi-Fi to a phone hotspot: the transfer resumes. |
| Unplugged disk | Pull a USB drive during a copy: a clear error, no hang. |
| Notarized build | A fresh download launches on a clean user account without Gatekeeper warnings; the engine and extensions start. |
| Automatic update | Uses a local appcast. The test mode of the release script (`scripts/release.sh --update-test <feed URL>`, roadmap task `M9-T12`), run on the product owner's Mac, produces two builds, N and N+1, whose `SUFeedURL` is the given local address, and an appcast signed with the release key; nothing is published. Serve the appcast and the N+1 zip archive from an HTTPS server on the test Mac with a certificate that Mac trusts, and install build N. Expected: (1) the first launch makes no request to the server; the second launch shows Sparkle's question about automatic checks, and no request arrives before it is answered; (2) Check for Updates… offers build N+1, and the server log shows a request for the appcast with no query string and with a User-Agent that names only the app, its version and Sparkle; (3) while a speed-limited transfer runs, choosing to install shows the sheet that offers to install when transfers finish, and the install starts only after the transfer has ended; (4) the relaunched app is build N+1, passes Gatekeeper, and its engine starts; (5) an appcast with one byte changed, a zip archive with one byte changed, and an appcast that offers build N−1 are each refused, and the app stays on its build. |

## 17. Flakiness policy

- **Timeouts.** Every test in L3 has `.timeLimit(.minutes(1))`, in L4 `.minutes(2)`, in L7 soak suites `.minutes(15)`. A disk test (L2) that could hang has `.minutes(5)`, because the limit also counts the wait for the shared disk images, which took 110 s on a hosted runner. The limit of 1 s for a cancelled local copy (`M2-T07`) is 10 s where `CI` is set, because the runner itself needs more than 1 s now and then. Swift Testing time limits have minute granularity, so they are a backstop only; the real limits are the injected client timeouts (section 8.1) and explicit waits of at most 10 s.
- **No sleeps as synchronisation.** A test waits for a condition (an event, a byte count, a health check) with a deadline, never for a fixed time.
- **Retries.** No test in L0 to L3, L5 or L8 is ever retried. In the fault tier only, `scripts/test-fault` reruns the failed tests once. It does so only when every failure names a test: a build error, a crash or cut-off output fails the run without a rerun. It also fails when every fault test was skipped, as without the servers. A test that passes on the second attempt is reported as "flaky" in the run summary and counts as one strike.
- **Quarantine.** A test with two strikes within 7 days, and no product bug found, is quarantined: it gets `.disabled("QUARANTINED <date>: <reason>")`. At most 5 tests may be quarantined at any time, and a quarantined test must be fixed or deleted within 14 days. `grep -rn QUARANTINED Tests Sources` is the list. A test is never quarantined for a failure that is reproducible; that is a bug.
- **Finding flakiness early.** The nightly tier runs the fault tier with `swift test --repeat-until fail --maximum-repetitions 20` (Swift 6.4, proposal ST-0024).
- **Evidence.** On failure, integration and fault tests attach the protocol transcript, the toxiproxy state and the last 200 lines of the server's log to the test result (Swift Testing attachments). The health checks write to the same logs, but only every 30 s once a server is up. The trait `.serverEvidence(<services>)` attaches the toxiproxy state and the logs; list it after `.faultReset`. `cancelRejectsTheKeyAndNoAuthenticationReachesTheServer` of `Integration_SSH_HostKey` reads the log to decide, so it needs the `docker` command where the tests run. The protocol transcript is not attached yet. The files are kept only with `swift test --attachments-path <existing folder>`, which `scripts/test-fault` and CI do not pass yet.
- **Isolation.** Each test uses its own scratch directory. Shared resources (one FTP server's passive ports, the `ssh-swap` proxy) are owned by one `.serialized` suite.
- **Open points.** Without an owner yet.
  - `Unit_FTP_DataCertificate`, `aReplyThatComesTogetherWithTheCertificateDoesNotHideIt`: failed in 1 of 3 full runs on Linux arm64 (container), in one of its 32 cases (2027-01-01).

## 18. Commands for every tier

This section is the single source for commands; it is meant to be copied into the root `CLAUDE.md`. All commands run from the repository root. There is no `xcodebuild` command for the app: it has no Xcode project.

```sh
# --- Build, lint and bundle ---------------------------------------------------
swift build                                             # all package modules and executables
CFM_WARNINGS_AS_ERRORS=1 swift build --explicit-target-dependency-import-check error                    # as CI builds: warnings are errors
swift format lint --strict --recursive Sources Tests Package.swift
swift format --in-place --recursive Sources Tests Package.swift
scripts/lint                                            # the lint command above; from roadmap task M9-T03 also scripts/lint-strings
scripts/bundle.sh                                       # release build assembled and signed as build/CleanerFiles.app
BUNDLE_CONFIG=debug scripts/bundle.sh                   # debug build with EngineProbe; writes build/bundle.env (needed by L5 and L6)
PROVISIONING_PROFILE=<file> scripts/bundle.sh           # with the entitlement to store passwords; needs a real identity
CODESIGN_IDENTITY=- scripts/bundle.sh                   # ad hoc signature, as CI bundles (default identity: Apple Development)
scripts/make-large-folder <new directory> <count>       # that many empty files, to look at and measure the list view

# --- L0 Unit, L1 Transcript, L2 Local disk (no servers) -----------------------
swift test                                              # everything that needs no opt-in
swift test --filter 'Unit_|Transcript_'
swift test --filter 'LocalDisk_'                        # macOS only

# --- Test servers -----------------------------------------------------------
colima start --cpu 4 --memory 6                         # once per login; not needed if Docker Desktop is running
scripts/test-servers up                                 # core profile, writes Tests/Servers/.env.generated
scripts/test-servers up --profile nightly               # core plus nightly servers
scripts/test-servers up --native                        # macOS smoke tier, no containers
scripts/test-servers status | reset | record | hosts
scripts/test-servers down

# --- L3 Integration (after "up" or "up --native") ----------------------------
swift test --filter 'Integration_'
swift test --filter 'Integration_SFTP_'                 # one protocol: SSH SFTP SCP FTP S3 WebDAV Archive Transfer

# --- L4 Fault (after "up") -----------------------------------------------------
CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_'
CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_FTP_'
scripts/test-fault                                      # the first command, with one rerun of failed tests; fails if all are skipped

# --- L5 XPC (macOS; after "BUNDLE_CONFIG=debug scripts/bundle.sh") --------------
swift test --filter 'XPC_'                              # skipped when no debug bundle is found
CFM_TEST_BUNDLE_SCRIPT=1 swift test --filter 'Unit_Security_BundleScript'   # builds whole bundles and checks them for CFM_ADHOC_PEERS; takes minutes

# --- L6 UI smoke (macOS; from roadmap milestone 8; after the debug bundle and "up --native") ---
xcodebuild test -project Extensions/CleanerFilesExtensions.xcodeproj -scheme UISmokeTests \
  -destination 'platform=macOS,arch=arm64'

# --- L7 Nightly (after "up --profile nightly") --------------------------------
CFM_TEST_NIGHTLY=1 swift test --filter 'Integration_|Nightly_|Unit_SFTP_DecoderFuzz|Unit_Sync_Properties'
CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_' --repeat-until fail --maximum-repetitions 20

# --- L8 Performance (reference Mac) -------------------------------------------
CFM_PERF=1 CFM_PERF_STRICT=1 swift test -c release --filter 'Perf_'
scripts/perf-gate.sh                                    # rehearsal release build, measured by scripts/measure.sh; writes docs/perf-results.md

# --- L9 Real cloud (a test bucket at the provider; keys: "Keys for the cloud tier" below) ---
scripts/test-cloud aws                                  # asks for bucket, region and keys, and shows no key
scripts/test-cloud b2
scripts/test-cloud save b2                              # keeps the keys in .env.cloud-b2, so that the next runs do not ask
swift test --filter 'Cloud_'                            # with the variables of section 3.3 in the environment, as CI does

# --- Release checks (macOS) ----------------------------------------------------
scripts/lint-strings                                    # String Catalog lint (ui.md section 11.2)
scripts/check-entitlements <path to built .app>         # every signed item against scripts/Entitlements/allowlist.json
scripts/build-libarchive.sh --verify                    # committed libarchive against its recorded hashes and build inputs
scripts/release.sh --no-notarize                        # local rehearsal: every step except notarisation; ad hoc if the Developer ID identity is missing
scripts/release.sh                                      # product owner's Mac only: sign, notarise, staple, verify; zip, DMG and appcast.xml in build/release/
```

The scripts under `scripts/` have fixed names, used by every document. The directory name is lowercase, and `bundle.sh`, `release.sh`, `perf-gate.sh` and `measure.sh` carry the names and the environment-variable interface of the sibling apps' scripts:

| Script | Purpose | Specified in | Created by roadmap task |
|---|---|---|---|
| `scripts/bundle.sh` | Assembles and signs `build/CleanerFiles.app` from `swift build` products (architecture.md section 3). Environment: `BUNDLE_APP`, `CODESIGN_IDENTITY`, `BUILD_FLAGS`, `SIGN_FLAGS`, `BUNDLE_CONFIG`, `PROVISIONING_PROFILE` (security.md section 14). Writes `build/bundle.env`. | architecture.md section 3; ADR 0016 | `M1-T02`, extended by `M2-T02` (`EngineProbe` in `Contents/MacOS/`, `CFM_ADHOC_PEERS`), `M3-T04` (askpass), `M8-T10` (provisioning profile), `M8-T08` (extensions), `M9-T11` (Sparkle) |
| `scripts/make-large-folder` | `scripts/make-large-folder <new directory> <count>` creates a new folder with `<count>` empty files with shuffled names. It fails if the folder exists. | this section | `M1-T13` |
| `scripts/lint` | Runs `swift format lint --strict --recursive Sources Tests Package.swift` and, once it exists, `scripts/lint-strings`. | this section | `M1-T01` |
| `scripts/test-servers` | Starts, stops and inspects the test servers. | section 7 | `M3-T01`, extended by `M3-T02` (`up --native`) and `M5-T07` (FTP, `--profile nightly`, `record`) |
| `scripts/test-fault` | Runs the fault tier with its single permitted rerun. | sections 8.1 and 17 | `M3-T02` |
| `scripts/test-cloud` | `scripts/test-cloud aws` or `b2` runs the cloud suite of that provider. It builds the tests, asks for the keys without showing them, and gives them to the test process only. `scripts/test-cloud save aws` or `b2` asks once and keeps them in `.env.cloud-<provider>`, which git ignores and only the user can read; the runs then ask nothing. A person starts it in a terminal of their own whenever it asks. It writes the output, without the values that were typed, to `.build/cloud/<provider>.log` and the answers of the provider to `.build/cloud/<provider>/`. | this section | `M6-T07` |
| `scripts/build-libarchive.sh` | Builds the static libarchive XCFramework into `Vendor/`. `--verify` checks the committed one, without network or build, against its recorded hashes; it also fails when the script, `scripts/keep-names.patch` or the minimum macOS version in `scripts/Info.plist` changed without a new build. | architecture.md section 3; ADR 0010 | `M7-T01` |
| `scripts/check-entitlements` | Prints the entitlements of every signed item in a built app with `codesign -d --entitlements -` and compares them with the allow-list file `scripts/Entitlements/allowlist.json` (one entry per signed item); any difference is a failure. In an app with a provisioning profile the entries of `allowlist-profile.json` replace those of the same path. | security.md sections 13 and 14 | `M1-T02`, extended by `M8-T10` |
| `scripts/lint-strings` | The String Catalog lint: fails on user-visible string literals outside a catalogue, on keys without a comment, on keys that break the naming rule, and on US spellings in catalogue values. | ui.md section 11.2 | `M9-T03` |
| `scripts/release.sh` | Runs on the product owner's Mac. Calls `scripts/bundle.sh` with the Developer ID identity, the hardened runtime and a secure timestamp; notarises and staples the app; writes `CleanerFiles-<version>.zip` and `CleanerFiles-<version>.dmg` (with an Applications shortcut) into `build/release/`; notarises and staples the disk image; verifies; writes the signed `appcast.xml` with `generate_appcast`, whose item points at the zip. `--no-notarize` is a rehearsal that works without any key; `SKIP_APPCAST=1` leaves the feed out; `SPARKLE_KEY_FILE=<file>` signs with a key file instead of the login keychain; `--update-test <feed URL>` builds for a local feed and publishes nothing. | security.md section 14; ADR 0019 | `M9-T08`, extended by `M9-T12` |
| `scripts/measure.sh` | Measures a built app and prints JSON lines: the medians of the `Perf_` suites from `.build/perf/`, the size of the bundle, and the launch time. | section 14 | `M9-T05` |
| `scripts/perf-gate.sh` | Builds a rehearsal release (`SKIP_APPCAST=1 scripts/release.sh --no-notarize`), runs `scripts/measure.sh` on it, compares the values with `Tests/Perf/baseline.json` and writes `docs/perf-results.md`. Exit status 0 if nothing fails. Run before each release. | section 14 | `M9-T05` |

### Keys for the cloud tier

The suites need a bucket that holds nothing else, and stop before they write if it holds a key that does not begin with `cfm-cloud-`. Everything they write is in a folder `cfm-cloud-<UUID>/`, and only that is removed. Connecting lists one key at the root of the bucket, as in the app; the check of the bucket lists two at most. No name from these lists is printed. The same tests run against SeaweedFS and Garage as `Integration_S3_CloudBodies`: never aim a cloud suite at another store by changing its endpoint.

The key needs rights for that one bucket only.

- **AWS**: a bucket without versioning, and an IAM user or role with this policy. `s3:GetBucketLocation` is used only when an answer to the wrong region does not name the right one, and `s3:GetObjectTagging` for a copy in ranges.

  ```json
  {
    "Version": "2012-10-17",
    "Statement": [
      {
        "Effect": "Allow",
        "Action": ["s3:ListBucket", "s3:GetBucketLocation"],
        "Resource": "arn:aws:s3:::<bucket>"
      },
      {
        "Effect": "Allow",
        "Action": [
          "s3:GetObject", "s3:GetObjectTagging", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload",
          "s3:ListMultipartUploadParts"
        ],
        "Resource": "arn:aws:s3:::<bucket>/cfm-cloud-*"
      }
    ]
  }
  ```

- **Backblaze B2**: an application key, not the master key, limited to the bucket, with the capabilities `listFiles`, `readFiles`, `writeFiles` and `deleteFiles` ("Read and Write" on the web page). "Allow List All Bucket Names" is not needed. No file name prefix, because connecting lists without one. B2 keeps versions, so the suite deletes each version in its folder.

A run that is cut off can leave a folder `cfm-cloud-<UUID>/` or parts of an upload. A lifecycle rule for one day removes them.

Before declaring a change complete, run at least: the lint command, `swift test`, and the `Integration_` and `Fault_` filters for each protocol the change touches.

## 19. CI workflow outline

CI runs on GitHub Actions and runs tests only (decided by the product owner on 2026-12-28; [roadmap.md](roadmap.md) section 6, Q3 and Q9). Each job only calls commands from section 18. The workflows are added in this order: `ci.yml` comes first, in the shape of the sibling apps' workflow (one macOS job: select the newest Xcode, `swift build`, `swift test`, `CODESIGN_IDENTITY=- scripts/bundle.sh`), with roadmap task `M1-T02`; roadmap task `M9-T09` extends it to the three jobs below and it must be green on the main branch before `nightly.yml` and `cloud-weekly.yml` are added.

There is no release workflow. Releases are made on the product owner's Mac with `scripts/release.sh`, as the sibling apps do; the Developer ID certificate, the notarisation profile and the EdDSA private key for updates are in that Mac's login keychain and never in CI ([security.md](security.md) section 14). Every workflow declares `permissions: contents: read`, as the siblings' workflow does, so no job can write a release.

| Workflow and job | Runner | Trigger | Steps |
|---|---|---|---|
| `ci.yml` / `lint` | `ubuntu-24.04-arm` | push, pull request | Install Swift 6.4; `swift format lint --strict ...`; check that `Package.resolved` is unchanged after `swift package resolve`. |
| `ci.yml` / `linux-portable` | `ubuntu-24.04-arm` | push, pull request | Install Swift 6.4 on the runner host (not in a container, so that published ports on `127.0.0.1` are reachable); `CFM_WARNINGS_AS_ERRORS=1 swift build` (the import check has no effect on Linux); `swift test --filter 'Unit_|Transcript_'`; restore the image cache; `scripts/test-servers up`; install the test CA (section 6); `CFM_TEST_REQUIRE_SERVERS=1 swift test --filter 'Integration_'`; `scripts/test-fault`; upload attachments and server logs on failure; `scripts/test-servers down`. Only portable modules build here; the package manifest excludes macOS-only targets on Linux. |
| `ci.yml` / `macos` | `xcode-27` | push, pull request | `CFM_WARNINGS_AS_ERRORS=1 swift build --explicit-target-dependency-import-check error` as a clean full build, the only step that enforces the module boundaries; `swift test --filter 'Unit_|Transcript_|LocalDisk_'`; `scripts/test-servers up --native`; `swift test --filter 'Integration_'`; `CFM_TEST_BUNDLE_SCRIPT=1 swift test --filter 'Unit_Security_BundleScript'`; `BUNDLE_CONFIG=debug CODESIGN_IDENTITY=- scripts/bundle.sh`; `CFM_TEST_REQUIRE_BUNDLE=1 swift test --filter 'XPC_'`; `scripts/check-entitlements build/CleanerFiles.app` on the release bundle and on the debug bundle; on merge to main, from milestone 8, also the UI smoke command. No containers: hosted arm64 macOS runners do not support nested virtualisation. The bundle is ad hoc signed, because CI has no signing identity, so it must be a debug bundle: a release bundle signed ad hoc keeps the peer requirement and cannot reach its own engine. |
| `nightly.yml` / `matrix` | `ubuntu-24.04-arm` | 02:00 UTC daily | `scripts/test-servers up --profile nightly`; the two L7 commands; open or update one issue listing failures and flaky tests. |
| `nightly.yml` / `perf-report` | `xcode-27` | 02:00 UTC daily | `CFM_PERF=1 swift test -c release --filter 'Perf_'` without the strict flag; upload the JSON. |
| `cloud-weekly.yml` / `aws` | `ubuntu-24.04-arm` | Monday 03:00 UTC, and manually | `swift test --filter 'Cloud_'` with credentials from repository secrets, limited to the one test bucket the product owner provides, which has a 1-day lifecycle rule. Never runs for pull requests from forks. |

Notes on runners: `xcode-27` is the only hosted image with macOS 27 and Xcode 27; there is no `macos-27` label according to [research/testing.md](research/testing.md). The first run of `ci.yml` (2026-12-28) confirmed that `xcode-27` works. That image is on macOS 27.0.1, so tests built with a deployment target above 27.0 cannot run there; the deployment target is 27.0 (ADR 0016).

Until `M9-T09`, `ci.yml` has two kinds of job in place of `macos`, both on `xcode-27`. `tests` builds with warnings as errors and the import check and runs the tests in three jobs side by side: `transfers` (`TransferEngineTests`), `windows` (`AppCoreTests`, `AppUITests`, `PaneUITests`) and `others` (every other target, so a new target needs no change). `bundle` runs the lint, both bundles, the entitlement checks and the `XPC_` tests. The runners have three cores, and tests with time limits failed there when they ran side by side, so each `tests` job uses `--no-parallel`. `XPC_Engine_EventCoalescing` is left out, because it measures a rate and refuses to on a machine that busy: run it locally after a change to the event path. The tests that need servers are skipped in CI, so they too are run locally. The whole run takes 20 to 40 minutes, and a newer push to the same branch cancels it. The first green run of this shape is [53197977295](https://github.com/crusell/cleanerfiles/actions/runs/53197977295) (2027-01-01).

Swift on `ubuntu-24.04-arm`: Linux jobs install the pinned toolchain 6.4.4 with swiftly, and the packages `libsqlite3-dev` and `pkg-config`:

```sh
curl -fsSLO "https://download.swift.org/swiftly/linux/swiftly-$(uname -m).tar.gz"
tar zxf swiftly-*.tar.gz
./swiftly init --assume-yes --skip-install --quiet-shell-followup
. "$HOME/.local/share/swiftly/env.sh"
swiftly install --assume-yes --use 6.4.4 --post-install-file=post-install.sh   # then run post-install.sh as root, if it exists
```

Only the toolchain version is pinned. The address of swiftly has no version (it gave 1.2.0 on 2026-12-28), and these commands do not check its signature. The signed tarball `swift-6.4.4-RELEASE-ubuntu24.04-aarch64.tar.gz`, checked with `gpg`, also works and pins everything. The complete commands for both, with all packages, are in `spikes/S08-linux-portability/linux/install-swift.sh`. They were run as root in an `ubuntu:24.04` arm64 container, not on a runner, where jobs are not root (spike S8). GitHub's image list also names a preinstalled Swift (6.4.3 in image 20261213.212.1), but that version changes with the image.

## 20. Test-related spikes

A spike is a short experiment that answers one question before the design depends on the answer. Spike code lives in `spikes/S<nn>-<name>/` (two digits) with its report in `RESULT.md`, and is not production code. The spike list and schedule are in [roadmap.md](roadmap.md) milestone 0; the IDs below are fixed.

### S8: Linux portability of the portable modules

- **Question.** Do the two riskiest building blocks of the portable modules work on Linux arm64 with Swift 6.4: (a) `URLSession` from FoundationNetworking for streamed uploads and downloads, which `HTTPTransport` needs, and (b) launching and supervising OpenSSH with Foundation `Process`, which `SSHTransport` needs? And how is Swift 6.4 installed on `ubuntu-24.04-arm`?
- **Method.** protocols.md lists the features to exercise (module list, authentication challenges including NTLM, the XML parser; no proxy configuration is exercised, because HTTP backends follow the system proxy settings only); this section adds the measurable part. A skeleton package with `VFS`, a minimal `HTTPTransport` and a minimal `SSHTransport`, built on macOS and on Linux arm64 (a `ubuntu-24.04-arm` runner, or a Linux virtual machine under Colima). Against `httpd` from the compose stack: upload a 1 GiB body from a stream that produces data on demand, download 1 GiB, cancel each halfway, and answer a Basic and a Digest challenge through the challenge hook. Against `sshd-main`: start a ControlMaster with `Process`, open the SFTP subsystem with standard input and output as pipes, answer a password prompt through `SSH_ASKPASS` with `SSH_ASKPASS_REQUIRE=force`, read 1 GiB through the pipe, cancel, and terminate the child. Build the forked swift-nio-ssl on Linux.
- **Pass criteria.** Everything builds with zero warnings in Swift 6 language mode on both platforms. Upload and download: peak resident memory within 64 MiB of baseline, at least 50 MiB/s on loopback, and with a stalled receiver the body stream is read no more than 1 MiB ahead. (Changed after the run; the criterion used to compare with `didSendBodyData`, which lags on both platforms.) Cancellation closes the socket or kills the child within 1 s. The askpass round trip works with the Ubuntu 24.04 OpenSSH client. No child process is left after the parent exits.
- **Fallback.** As in protocols.md: a single feature that fails on Linux is marked macOS-only behind `#if`, its tests run only on Macs, and the gap is listed in this section. If `Process` fails: use `posix_spawn` directly behind the `SSHChannelProvider` seam. If streaming itself fails in `URLSession` on Linux, S3 and WebDAV integration tests run only on Macs. If both building blocks fail: drop the Linux tier; the compose stack then runs only on developer Macs with Colima and on a self-hosted Mac runner, and CI on hosted runners is limited to L0 to L2, L3m, L5 and L6.
- **Result (2026-12-28).** Passed with changes: the Linux tier stays. `Process` failed on Linux, so `ssh` is started with `posix_spawn`; no `ssh` is left after the parent exits only if the ControlMaster carries a channel instead of `-N`, and no other channel is still busy (protocols.md section 3.2). Memory was within 64 MiB in every round in which the reader kept up. The speed criterion is not established, because the Mac was under heavy load. The source ran 448 KiB (Linux) and 768 KiB (macOS) ahead of a stalled server; against `didSendBodyData` the check failed on macOS and was intermittent on Linux. swift-nio-ssl 2.39.1 with the S3 patch was built on Linux, not the fork. Details in [ADR 0014](adr/0014-test-infrastructure.md), [ADR 0016](adr/0016-toolchain-and-dependency-policy.md), [ADR 0009](adr/0009-webdav-handwritten-urlsession.md) and [ADR 0005](adr/0005-ssh-system-openssh-own-sftp-codec.md), "Spike result".
- **Tested on macOS only.** These features of `HTTPTransport` fail on Linux. The named task writes each suite behind `#if canImport(Darwin)`; those of `M6-T01` exist. Suites that need the compose stack run only on a developer Mac with Colima, because hosted macOS runners have no containers.

  | Feature | On Linux | Suite | Task |
  |---|---|---|---|
  | Digest challenge | The hook is never called; the `401` is delivered. | `Transcript_HTTP_DigestChallenge`; `Integration_WebDAV_DigestAuth` against `httpd` | `M6-T01`; `M6-T10` |
  | NTLM challenge | As Digest. | `Transcript_HTTP_NTLMChallenge` | `M6-T01` |
  | Server-trust hook | It does not exist (section 6). | `Fault_WebDAV_Certificates` | `M6-T13` |
  | Back-pressure of a single full-speed `GET` | Neither `suspend()` nor a blocked delegate callback bounds memory. | `Transcript_HTTP_DownloadBackPressure` | `M6-T01` |
  | Cancelling a single full-speed `GET` | The cancel can be lost entirely; the task then completes without an error. | `Transcript_HTTP_DownloadCancel` | `M6-T01` |
  | Relay from one HTTP session to another with a slow source | All sessions of a process share one queue, so a waiting body stream stops them all and the relay hangs. | `Transcript_HTTP_SlowSourceRelay` | `M6-T01` |

  With `Range` requests of 8 MiB, slow readers and cancelling work on Linux too, and the ordinary suites cover them there.

### S13: XPCSession requests in both directions, event throughput, crash recovery

- **Question.** Does `XPCSession` with Codable messages support what architecture.md section 5 needs: requests from the engine to the app while app requests are outstanding, a steady stream of events, and clean recovery when the engine dies?
- **Method.** A minimal app with a bundled XPC service and the three message families. The app is assembled by a script from SwiftPM executable targets, in the way `scripts/bundle.sh` will assemble the real app (architecture.md section 3), not built by Xcode; it also contains a helper executable in `Contents/Helpers/`, one resource bundle with a compiled String Catalog, and an embedded copy of `Sparkle.framework`. Check: the service launches from the script-assembled bundle signed ad hoc, with a development identity and with Developer ID plus the hardened runtime; the helper executable can open an `XPCSession` to the service by name; a localised string from the String Catalog is shown; the embedded framework loads; and an XCUITest bundle without a host app launches this bundle by bundle identifier after `lsregister -f`. Measure: 1,000 engine-initiated requests interleaved with 1,000 app requests; a listing of 100,000 synthetic entries in batches of 1,000; 20 and 50 simulated jobs sending 10 progress events per second each for 60 s; a burst of 5,000 small events per second for 10 s; a journal with 100,000 pending items; 20 cycles of `SIGKILL` on the service followed by a new request. Also record what happens to the service when the app is idle for 10 minutes (the idle-exit rules are unverified).
- **Pass criteria.** No deadlock and no lost or reordered message in the interleaving test. The 100,000-entry listing takes at most 1 s. In the event test no event is lost, the app's memory is stable (growth under 10 MiB) and its main thread spends at most 5% of its time on event handling (transfers.md P11). The 5,000-per-second burst arrives complete without a main-thread stall above 100 ms (ADR 0001). After a kill with 100,000 pending items the queue is scheduling again within 2 s of relaunch (transfers.md P10). After a kill, the app's session reports the interruption within 1 s and the next request relaunches the service and gets its reply within 2 s, in all 20 cycles. The listener refuses a client that is not signed by the same team. Build setup: the service launches under all three signatures, and each of the four bundle checks passes or its fallback is recorded.
- **Fallback.** If only engine-initiated requests fail on one session: the app passes an anonymous `XPCEndpoint` for a second, reverse session (ADR 0001). If throughput is too low: lower the per-job event rate (transfers.md). Last resort: `NSXPCConnection`, which is not deprecated, carrying the same `EngineProtocol` messages as encoded `Data`. `EngineProtocol` and `EngineClient`'s public interface stay unchanged. Build setup: if the helper executable cannot resolve the service, `EngineProbe` becomes the debug-only mode `CleanerFiles --engine-probe` (section 12); if a SwiftPM executable cannot be hosted as an XPC service at all, the engine alone gets a minimal Xcode target and ADR 0001 and ADR 0016 are amended; if launch by bundle identifier picks the wrong copy, the smoke tests use `XCUIApplication(url:)`.
- **Result (2026-12-28).** Passed with changes: `EngineProbe` moved to `Contents/MacOS/`, the reply to `list` carries the batch count, and the 2 s recovery limit applies only to an engine that ran for at least 10 s. Not tested: Developer ID, notarisation, and the XCUITest launch. Numbers in [ADR 0001](adr/0001-process-model-xpc-engine.md), "Spike result".
- **Leaves behind.** The measurement code becomes the scenarios of `EngineProbe` and the `XPC_Engine_*` suites, and the "Remote listing through XPC" benchmark; the assembly script becomes the first version of `scripts/bundle.sh` (roadmap task `M1-T02`).

### What every other spike leaves behind

A spike is complete only when its listed artefact is checked in. For S1, S2, S9 and S12 the artefacts are still in the spike folders. So are the vectors, the recorded XML of SeaweedFS and Garage, and the server configurations of S10; its AWS recordings and its test suite do not exist. S3 left only its patch, scripts and Debian-based server set-up there: its test image, suite and fault test are not written. The task named in [roadmap.md](roadmap.md) moves each one.

| Spike | Subject | Reusable test or fixture it must leave |
|---|---|---|
| S1 | ssh subprocess and askpass | `Fixtures/askpass/prompts.tsv` with every prompt text observed, per OpenSSH version; the `sshd-main` and `sshd-totp` images and configurations; a first `Integration_SSH_Auth` suite. |
| S2 | Agent sockets under container protection | A script that starts a private `ssh-agent` on a temporary socket with a test key, used by `Integration_SSH_Agent`; the 1Password and Secretive items of the manual checklist with the exact steps found. |
| S3 | FTPS session reuse | The `vsftpd-tls12`, `vsftpd-tls13`, `vsftpd-noreuse` and `vsftpd-implicit` services with their proxies; `Integration_FTP_SessionReuse`; fault F12. |
| S4 | SFTP codec throughput | The `Unit_SFTP_Codec` vectors and captured packets; the two SFTP benchmarks with first baseline values. |
| S5 | Privacy consent (TCC) and Full Disk Access for the engine | A probe function with a unit test behind a seam; the Full Disk Access and privacy-prompt items of the manual checklist with observed prompt texts. |
| S6 | CloudKit and synchronizable Keychain under Developer ID | A `ConnectionStore` sync test against an in-memory fake of the CloudKit interface; the iCloud item of the manual checklist; a signing checklist. |
| S7 | Finder Sync reliability | The Finder Sync item of the manual checklist with the observed failure cases; a launch-argument hook the UI smoke tier can use to check that the extension is registered. |
| S9 | libarchive XCFramework | `scripts/build-libarchive.sh`; fixture archives for every supported format built from the seed tree; the hostile archives of `Unit_Security_ArchiveTraversal`; the `ArchiveBackend` conformance subject. |
| S10 | S3 signer and multipart resume | The SigV4 vector files with their licence files beside them; recorded XML from SeaweedFS, Garage and AWS; the `seaweedfs` and `garage` configurations; the answer on `*.localhost` name resolution (section 6). `M6-T06` writes `Integration_S3_Multipart`. |
| S11 | WebDAV fixtures | `Fixtures/webdav/<server>-<version>/` for eight servers; the `httpd`, `nginx-dav` and `hacdias` configurations in `Tests/Servers/config/`; the quirk list that `Unit_WebDAV_Multistatus` asserts. |
| S12 | Legacy SCP `ls` parsing | `Fixtures/shell-ls/` from GNU coreutils (also in other locales), BusyBox, a FreeBSD userland and macOS; the `sshd-nosftp` and `dropbear` images; `Integration_SCP_ShellInjection`. |
| S14 | AppKit table performance at 100,000 rows | `scripts/make-large-folder`, `Perf_App_PaneLoad` and `Tests/Perf/baseline.json` (`M1-T13`). |

## 21. Decisions made while writing

Approved by the product owner on 2026-12-28.

Nothing in the approved material settled these points; the simplest option was chosen.

1. Suite names use underscores (`Tier_Area_Subject`) so that a filter expression cannot match by accident.
2. `TestEndpoints` reads `Tests/Servers/.env.generated` itself when a variable is not in the environment, so no wrapper is needed around `swift test`.
3. The fault, nightly, performance and cloud tiers are opt-in through environment variables, so that a plain `swift test` never changes toxiproxy state.
4. Tests always run on the host and reach servers at `127.0.0.1`, on macOS and on Linux. One address mode is used everywhere; the Linux CI job does not run tests inside a container.
5. The second S3 server is Garage (reasons in ADR 0014).
6. All keys, certificates and passwords are generated by `scripts/test-servers up` into a directory that is not committed; no private key is checked in. The TLS server inside the unit tests has a new certificate each time it starts, made with `/usr/bin/openssl`.
7. The transcript server uses POSIX sockets and plain TCP, so `TestSupport` needs no dependency beyond Foundation, `VFS` and Testing.
8. Crash recovery of the transfer engine is tested with Swift Testing exit tests instead of a separate helper executable.
9. Fixtures live in `Sources/TestSupport/Fixtures/` as resources of `TestSupport`.
10. Fuzzing and property tests use seeded generators written for this project; no fuzzing or property-testing dependency is added.
11. Numbers chosen here: 64 MiB memory ceiling, 4 passive ports per FTP server, 20% regression threshold, 5 quarantined tests at most, 14 days of quarantine, 500 seeds per property per push.
12. The reference machine for performance is the product owner's development Mac.
13. Snapshot testing is not used in v1.
14. Real-server active-mode FTP is tested only on Linux hosts; the transcript server covers it everywhere.
15. The macOS smoke tier has no native S3 server.
16. Revised on 2026-12-28, when the product owner chose the sibling apps' build setup: the XPC tier is a family of Swift Testing suites that drive the bundled engine through the executable `EngineProbe` (section 12), and the UI smoke tier is the test bundle `UISmokeTests` in the extensions' Xcode project, from milestone 8 (section 13). Both need the bundle that `scripts/bundle.sh` assembles. (This point used to say that both tiers were test bundles in an Xcode project of the app.)
17. In ADR 0016: actor-isolation defaults are left at the compiler default and main-actor modules are annotated explicitly; swift-format starts with line length 120 and 4-space indentation; warnings become errors through `CFM_WARNINGS_AS_ERRORS=1`; the deployment target is exactly macOS 27.0.
18. A second script, `scripts/test-fault`, wraps the fault tier so that the single permitted rerun is implemented in one place.
19. A wrong certificate and a changed host key are simulated by containers in the integration and fault tiers and by a scripted fake of the decision inputs in the unit tier; the transcript server is not given TLS or SSH. security.md section 16 states the same.
20. Conformance checks C41 to C46 were added for `makeName`, `createSymlink`, `removeMany`, `resumableWriteOffset`, `sinkPublishesAtomically` and the connect-time errors; the batch of 2,500 paths in C43 is chosen to exceed one S3 `DeleteObjects` request (1,000 keys).
21. The suite-name area `App` covers the app-side modules, and the UI smoke tier stays at ten tests; later UI features are verified by a `Unit_App_` suite plus a described manual step (section 13).
22. The scripts under `scripts/` have the fixed names listed in section 18; the directory is lowercase and four names come from the sibling apps.
23. The bundle script is steered by environment variables, as in the siblings; `BUNDLE_CONFIG=debug` was added for the debug bundle because the sibling script has no flags. The XPC suites skip without a bundle unless `CFM_TEST_REQUIRE_BUNDLE=1`.
24. The pane-load signpost benchmark moved from the UI test bundle to a `Perf_App_PaneLoad` suite under `swift test`, because no UI test bundle exists before milestone 8.
