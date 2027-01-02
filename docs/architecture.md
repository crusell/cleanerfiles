# CleanerFiles: Architecture

Status: approved design, 2026-12-28, updated the same day with the results of spikes S1, S2, S5, S9, S12, S13 and S14. Production code exists for `VFS` and `Diagnostics`; the other modules are placeholders.
Audience: an engineer or agent implementing the app who has seen no other project material.

This document is the contract the other documents build on. Where another document disagrees with this one about module names, the VFS interface or the process model, this one wins and the other is a bug.

## 1. Product

CleanerFiles is a native dual-pane file manager for macOS, in the spirit of ForkLift and Captain's Deck: fast local file management plus remote connections. It follows the build, signing and release conventions of its sibling apps CleanerBar and CleanerSnapTool, except where a decision record says otherwise.

Fixed product decisions (made by the product owner):

| Topic | Decision |
|---|---|
| Minimum OS | macOS 27. Apple silicon (arm64) only. |
| Distribution | Developer ID with notarization and hardened runtime. No Mac App Store build, no App Sandbox for the main app. |
| UI stack | AppKit file panes (`NSTableView`/`NSOutlineView`/`NSCollectionView`) inside a SwiftUI shell. |
| Backends in v1 | Local, SFTP, SCP (legacy mode), FTP, FTPS explicit and implicit, S3 and compatibles, WebDAV, SMB (mounted by macOS, no backend of our own; [ADR 0020](adr/0020-smb-system-mount.md)), archives (read-only: zip, tar, tar.gz, tar.bz2, tar.xz, tar.zst, and 7z and RAR without encryption, also in volumes, ISO 9660 and CAB; creating archives is deferred). |
| Features in v1 | Transfer queue, folder sync, remote editing, batch rename, archive browsing, built-in SSH terminal, Quick Look. |
| Features in release 2 | iCloud sync of connections, Finder Sync and Share extensions (product owner, 2027-01-02). |
| Out of scope for v1 | Mounting remotes in Finder (FSKit/File Provider), licensing/trial, Mac App Store, Intel, local shell in the terminal, PuTTY PPK keys. See [roadmap.md](roadmap.md) "Deferred". |
| Licences | MIT, BSD (including 0BSD), Apache-2.0, ISC, zlib, curl licence, bzip2 licence, Unicode-3.0, CC0, public domain; LGPL only when dynamically linked. No GPL/AGPL in the shipped app (AGPL test servers that are never shipped are fine). |
| Language | English (British spelling in UI copy), all strings in String Catalogs. |
| Toolchain | Xcode 27 (toolchain and SDK), Swift 6.4, Swift 6 language mode with strict concurrency, one SwiftPM package for all modules and executables, Swift Testing. No Xcode project for the app; `scripts/bundle.sh` assembles it ([ADR 0016](adr/0016-toolchain-and-dependency-policy.md)). |
| Source and licence of the app | Public GitHub repository `crusell/cleanerfiles`, MIT licence. |
| Releases | Made on the product owner's Mac with `scripts/release.sh`; GitHub Actions runs tests only ([ADR 0004](adr/0004-distribution-developer-id-arm64-macos27.md), [ADR 0019](adr/0019-auto-update-sparkle.md)). |

Sources for platform facts are in [research/platform.md](research/platform.md); each ADR cites the specific sources it relies on. Facts marked "unverified" there are covered by a spike in [roadmap.md](roadmap.md) milestone 0.

### 1.1 Identity

Decided by the product owner on 2026-12-28. These values are used literally in every document.

| Item | Value |
|---|---|
| App name | `CleanerFiles` (one word, like the sibling apps); bundle `CleanerFiles.app` |
| Bundle identifier | `org.crusell.cleanerfiles`. This deliberately differs from the siblings' `org.cleaner<thing>.Cleaner<Thing>` pattern, by the product owner's choice. |
| Team ID and signing identity | `W6GD3S4634`; "Developer ID Application: Cristoffer Crusell (W6GD3S4634)" |
| Engine XPC service | bundle `CleanerFilesEngine.xpc`, identifier `org.crusell.cleanerfiles.Engine`, executable `CleanerFilesEngine` |
| Extensions | `org.crusell.cleanerfiles.ShareExtension`, `org.crusell.cleanerfiles.FinderSync` |
| CloudKit container | `iCloud.org.crusell.cleanerfiles` |
| App group (app and extensions) | `group.org.crusell.cleanerfiles`. Whether macOS wants the team-prefixed form `W6GD3S4634.org.crusell.cleanerfiles` instead is settled by spike S7. |
| Keychain access group | `W6GD3S4634.org.crusell.cleanerfiles` |
| URL scheme | `cleanerfiles` |
| `os.Logger` subsystem, Application Support and Caches directory names, Keychain service prefix | the bundle identifier |
| Repository | `crusell/cleanerfiles` on GitHub, public, MIT licence; the fork of swift-nio-ssl is `crusell/swift-nio-ssl` (public, Apache-2.0) |
| Update feed (`SUFeedURL`) | `https://github.com/crusell/cleanerfiles/releases/latest/download/appcast.xml` |
| Version numbers | `CFBundleShortVersionString` starts at `0.1.0`; `CFBundleVersion` is an integer that rises with every release; release tags are `v<version>` (sibling convention) |

## 2. Process model

Three kinds of process, all signed by the same team:

```mermaid
flowchart LR
  subgraph App["CleanerFiles.app (main process)"]
    UI["SwiftUI shell + AppKit panes"]
    AC["AppCore (pane/tab models, commands)"]
    LB["LocalFS (read-only browsing, FSEvents)"]
    EC["EngineClient (XPC proxy)"]
    CS["ConnectionStore + Credentials (Keychain, CloudKit)"]
    TERM["TerminalUI (SwiftTerm + pty)"]
  end
  subgraph Engine["CleanerFilesEngine.xpc (bundled XPC service)"]
    ES["EngineService (sessions, pool)"]
    TE["TransferEngine + SyncEngine"]
    BE["Backends: SFTP, SCP, FTP, S3, WebDAV, Archive, LocalFS"]
  end
  subgraph Children["Child processes of the engine"]
    SSH["/usr/bin/ssh (one ControlMaster per host)"]
    ASK["cfm-askpass"]
  end
  UI --> AC --> EC
  AC --> LB
  EC <-- "XPCSession, Codable messages" --> ES
  ES --> TE --> BE
  BE -- "stdio (SFTP subsystem, exec)" --> SSH
  SSH -- "spawns for prompts" --> ASK
  ASK -- "Unix socket" --> ES
  ES -- "credential / trust request" --> EC
  EC --> CS
  TERM -- "pty: ssh -tt via ControlPath" --> SSH
  BE -- "TCP/TLS" --> NET[(Remote servers)]
  SSH --> NET
```

Rules:

1. **The engine owns all network I/O and all mutating file operations** (copy, move, delete, trash, rename, mkdir, chmod), local ones included. Both ends of any transfer live in the engine process, so data never crosses XPC. One thing looks like an exception and is not: for an SMB connection the app asks macOS to mount the share (section 6). The app opens no socket for it; the system's NetAuth agent and the kernel carry the SMB traffic, and changes to files on the share still run in the engine.
2. **The app browses local folders directly** (listing, stat, FSEvents) through `LocalFS` for latency. It never mutates the file system itself; it submits jobs to the engine. The one exception is its own cache folder `Drops` for promised files (ui.md section 4.3), which the app creates, marks and cleans.
3. **The app is the only process that touches the Keychain, CloudKit and UI.** When the engine needs a password, passphrase, one-time code or a host-key decision, it sends a request to the app over XPC; the app answers from the Keychain or by prompting. Secrets live in engine memory only for the life of the connection.
4. **XPC carries control messages and small payloads only** (listings in batches, progress, errors). Bulk bytes for Quick Look and remote editing are written by the engine into a cache directory that the app reads (section 8).
5. **Engine lifetime**: `CleanerFilesEngine.xpc` is a bundled XPC service whose life follows the app's. The engine exits by itself when its last session has been gone for 2 seconds and the transfer queue has nothing to do; it then ends the queue in order first. Jobs that are paused, or that wait for the user or for a connection, do not keep it. It does not exit at once, because launchd holds the relaunch of a service that ended early (section 5.1), so an engine that exits between two sessions would make the second one wait. The app therefore refuses to quit silently while transfers are active: it asks, and offers "Quit when transfers finish". A launch agent that outlives the app is deferred ([ADR 0001](adr/0001-process-model-xpc-engine.md)).
6. **Crash isolation**: if the engine crashes, the app shows panes as disconnected, makes a new session on the next request, which relaunches the engine, and the transfer queue resumes from its journal (see [transfers.md](transfers.md)). Recovery takes at most 2 s when the crashed engine had run for at least 10 s; otherwise it can take about 11 s, and the UI shows a waiting state (section 5.1).
7. **Open files**: the engine raises its soft limit of open files to 10,240 when it starts, because launchd sets 256 and every channel of an SSH connection takes seven descriptors.

## 3. Modules

One SwiftPM package at the repo root (`Package.swift`) holds everything: the library modules in the table below and four executable targets. There is no Xcode project for the app, as in the sibling apps ([ADR 0016](adr/0016-toolchain-and-dependency-policy.md)). Executable targets contain an entry point only; all logic is in library modules, so `swift build` and `swift test` cover it.

| Executable target | Role | Where `scripts/bundle.sh` puts it |
|---|---|---|
| `CleanerFiles` | The app. Its `main` calls into `AppUI`; it also holds `UpdaterController`, the only code that imports Sparkle. | `Contents/MacOS/CleanerFiles` |
| `CleanerFilesEngine` | Hosts the `XPCListener` and calls into `EngineService`. | `Contents/XPCServices/CleanerFilesEngine.xpc/Contents/MacOS/CleanerFilesEngine`, with `scripts/Engine-Info.plist` as the service's `Info.plist` |
| `cfm-askpass` | The askpass helper that `/usr/bin/ssh` runs. | `Contents/Helpers/cfm-askpass` (`scripts/Askpass-Info.plist` is embedded in the binary as its `__info_plist` section, which gives it a signing identifier) |
| `EngineProbe` | Test helper for the XPC tier ([testing.md](testing.md) section 12): connects to the bundled engine and prints results. | `Contents/MacOS/EngineProbe`, in debug bundles only; never in a release. It cannot be in `Contents/Helpers/`: from there it does not find the XPC service (spike S13) |

`scripts/bundle.sh` assembles `CleanerFiles.app` from the products of `swift build -c release` (or the debug products with `BUNDLE_CONFIG=debug`). It copies `scripts/Info.plist` and the executables to the places above, embeds `Sparkle.framework` from `.build/artifacts` with `ditto` and adds the `@executable_path/../Frameworks` run path as the siblings do, copies each module's resource bundle into `Contents/Resources/`, where `Bundle.module` looks for it, compiles the asset catalogue with `actool`, embeds `scripts/embedded.provisionprofile` when that file is present (CloudKit and the synchronizable Keychain need a Developer ID provisioning profile; spike S6), and signs every item separately from the inside out with its entitlements file from `scripts/Entitlements/`. It is steered by environment variables, as in the siblings: `BUNDLE_APP` (output path, default `build/CleanerFiles.app`), `CODESIGN_IDENTITY` (default `Apple Development`; `-` for ad hoc), `BUILD_FLAGS`, `SIGN_FLAGS` (`scripts/release.sh` passes `-o runtime --timestamp`) and `BUNDLE_CONFIG`. It writes the absolute path of the bundle to `build/bundle.env` as `CFM_APP_BUNDLE=<path>`. It removes the old file before it assembles the new bundle, so after a failure the file never names an unfinished one. `swift build` itself compiles the String Catalogs of the modules to `.lproj` files; `xcstringstool` is needed only for a catalogue outside a SwiftPM target. The script also copies the resource bundles of the packages, which hold privacy manifests, but not the one of `TestSupport`. There is no asset catalogue yet, so it does not run `actool`. Spike S13 showed that such a bundle launches its XPC service, finds a module's resource bundle and String Catalog strings and loads the Sparkle framework, signed for development. A Developer ID signature and notarisation are still open ([ADR 0016](adr/0016-toolchain-and-dependency-policy.md)).

One compile-time flag relaxes a security check: `CFM_ADHOC_PEERS` drops the XPC peer requirement. Only `scripts/bundle.sh` sets it, and only for a debug bundle that is signed ad hoc ([security.md](security.md) section 13.1).

A minimal Xcode project, `Extensions/CleanerFilesExtensions.xcodeproj`, appears only in roadmap milestone 8. It holds the two sandboxed extensions (Share, Finder Sync), which SwiftPM cannot build, and the UI smoke test bundle `UISmokeTests`, an XCUITest bundle that drives the already built app by its bundle identifier. It contains no app target. `scripts/bundle.sh` builds the extensions with `xcodebuild`, copies them into `Contents/PlugIns/` and signs them ([ADR 0015](adr/0015-finder-mounting-deferred-extensions-scope.md)).

```mermaid
flowchart TD
  VFS
  LocalFS --> VFS
  SSHTransport --> VFS
  SFTPBackend --> SSHTransport
  SCPBackend --> SSHTransport
  FTPBackend --> VFS
  HTTPTransport --> VFS
  S3Backend --> HTTPTransport
  WebDAVBackend --> HTTPTransport
  ArchiveBackend --> VFS
  TransferEngine --> VFS & EngineProtocol
  SyncEngine --> TransferEngine & EngineProtocol
  EngineProtocol --> VFS
  EngineService --> EngineProtocol
  EngineService --> TransferEngine
  EngineService --> SyncEngine
  EngineService --> InMemoryFS
  EngineService --> SSHTransport
  InMemoryFS --> VFS
  TestSupport --> InMemoryFS
  EngineService --> SFTPBackend & SCPBackend & FTPBackend & S3Backend & WebDAVBackend & ArchiveBackend & LocalFS
  EngineClient --> EngineProtocol
  ConnectionStore --> VFS
  Credentials
  AppCore --> EngineClient & LocalFS & ConnectionStore & Credentials
  PaneUI --> AppCore
  TerminalUI --> AppCore
  AppUI --> PaneUI & TerminalUI
```

| Module | Responsibility | Platform | May import |
|---|---|---|---|
| `VFS` | Core types and the `FileSystem` protocol (section 4); `ConnectionSpec` with its options and validation, which the app stores, the engine receives and the backends read ([protocols.md](protocols.md) section 2.1); the trust prompts and credential requests that a backend raises; a streaming digest for each checksum algorithm. No I/O. | portable | Foundation, CryptoKit where it exists (`canImport`) |
| `Diagnostics` | Logging facade (`os.Logger` on macOS, stderr on Linux) and the redacting wrapper type every module uses for values from the network or the user. | portable | Foundation, os (macOS only) |
| `LocalFS` | `FileSystem` for local volumes. Portable core (list, stat, read, write, rename, remove through POSIX/Foundation) so Linux tests have an on-disk file system; Darwin-only extras behind `#if canImport(Darwin)`: `copyfile` with clone, trash, tags, xattrs, ACLs, `DirectoryWatcher` (FSEvents), `FolderBookmark` (finds a watched folder that was renamed) and `VolumeList` (mounted volumes, DiskArbitration notifications, eject). `NetworkShareMounter` mounts SMB shares through NetFS. Only the app calls `NetworkShareMounter` and `VolumeList.eject`. | portable core, macOS extras | Foundation, Dispatch, Synchronization, Darwin, UniformTypeIdentifiers, CoreServices, DiskArbitration, NetFS (the last not used yet) |
| `SSHTransport` | Spawns and supervises `/usr/bin/ssh` ControlMasters, opens subsystem/exec channels as child processes, askpass socket server, `ssh_config` discovery. Children are started with `posix_spawn`, because Foundation `Process` cannot supervise a ControlMaster on Linux ([protocols.md](protocols.md) section 3.2). | portable (needs OpenSSH) | Foundation, Darwin or Glibc; Security for the peer check of the askpass socket, on macOS only |
| `SFTPBackend` | SFTP v3 codec with pipelining and OpenSSH extensions; `FileSystem` over an `SSHTransport` channel. | portable | Foundation |
| `SCPBackend` | Legacy `scp -t/-f` plus shell listing for servers without an SFTP subsystem. Reduced capabilities. | portable | Foundation |
| `FTPBackend` | FTP/FTPS client: control connection state machine, data connections, listing parsers, TLS session reuse. | portable | SwiftNIO, forked swift-nio-ssl |
| `HTTPTransport` | Small async wrapper over `URLSession` (request, streamed body up/down, auth challenge hook). Follows the system proxy settings; there is no per-connection proxy for HTTP backends in v1. A slow reader is never held back with `URLSessionTask.suspend()`, which bounds no memory and corrupts data on Linux: macOS blocks the delegate callback, Linux reads in bounded `Range` requests (spike S8). | portable via FoundationNetworking, with the macOS-only features listed in [testing.md](testing.md) section 20 (S8) | Foundation |
| `S3Backend` | SigV4 signing, bucket/object operations, multipart. | portable | Foundation |
| `WebDAVBackend` | PROPFIND/MKCOL/MOVE/COPY/PUT/DELETE, server quirk profiles. | portable | Foundation (XMLParser) |
| `ArchiveBackend` | Read-only `FileSystem` over an archive file via bundled libarchive; index cache. | macOS | Foundation, CryptoKit, `CArchive` (static XCFramework) |
| `TransferEngine` | Job queue, scheduling, conflict policy, resume, retries, verification, journal. Knows only `FileSystem`. | portable | `EngineProtocol`, Foundation, SQLite3 (the system module on macOS; a `CSQLite` system-library target on Linux) |
| `SyncEngine` | Compare two trees, produce a plan, execute it through `TransferEngine`. | portable | `EngineProtocol`, Foundation |
| `EngineProtocol` | Codable request/reply/event types shared by app and engine, among them `JobSpec` and `SyncSpec`; versioned. Messages, and the sync rules that app and engine share (`PlanReason`, `SkipReason`, which actions an entry allows, the counts of a plan), so that the preview shows and counts what the engine will do. No XPC. | portable | Foundation |
| `EngineService` | Engine side: session registry, connection pool, routes messages to backends and engines, raises credential/trust requests. | macOS | XPC |
| `EngineClient` | App side: `XPCSession` wrapper with async API; `RemoteFileSystem` proxy that implements `FileSystem`. | macOS | XPC |
| `ConnectionStore` | Stores connections (`ConnectionSpec` of `VFS`), groups, favourites, sync presets and TLS exceptions; import and export; CloudKit sync. | macOS | CloudKit |
| `Credentials` | Keychain wrapper (local and synchronizable items). | macOS | Security |
| `AppCore` | UI-independent state: window, pane, tab, selection, commands, settings, remote-edit sessions, Quick Look cache. Its observable model classes are `@MainActor` (section 9). | macOS | Observation, UniformTypeIdentifiers |
| `PaneUI` | AppKit file views (list, column, icon), the transfers table, path bar, drag and drop, inline rename. | macOS | AppKit, Observation, UniformTypeIdentifiers, os (`OSSignposter` only) |
| `TerminalUI` | SwiftTerm view wrapper and pty management. | macOS | AppKit, SwiftTerm |
| `AppUI` | SwiftUI shell: window scenes, toolbar, sidebar, inspector, transfer panel, sheets, settings, command palette. | macOS | SwiftUI, AppKit (hosting glue only) |
| `InMemoryFS` | In-memory `FileSystem` for tests and for the debug-only connection of the engine. It is apart from `TestSupport`, so that the engine does not link Testing. | portable | Foundation, `VFS` |
| `TestSupport` | The `FileSystem` conformance suite, scripted transcript server, fault-injecting `FileSystem` wrapper, a listing `FileSystem` whose batches a test releases, a manual clock, the resident memory of the process, fixtures, the shared test tags. | portable | Foundation, Synchronization, Testing, Darwin or Glibc (`canImport`, POSIX sockets of the transcript server), CryptoKit where it exists (`canImport`), `InMemoryFS`, `VFS` |

Dependency rules. They follow from the package graph, but a plain `swift build` only warns when a module imports one it does not declare. They are **enforced only by building with `--explicit-target-dependency-import-check error`**, as CI does ([testing.md](testing.md) section 18). The check works only on macOS, so the `macos` job enforces the rules: on Linux the default build system accepts an undeclared import. It needs a clean full build; a `--target` build, and an incremental build after one, can miss an undeclared import (spike S8):

- `PaneUI`, `AppUI` and `AppCore` never import a backend module. They see `any FileSystem`.
- `TransferEngine` and `SyncEngine` never import a backend module or XPC. They may import `EngineProtocol`, for the job and sync types; it contains no XPC.
- Backends never import each other (except through `SSHTransport`/`HTTPTransport`), UI, or XPC.
- Every module may import `Diagnostics`; it is omitted from the graph above for clarity.
- "Portable" modules must build and pass unit tests on Linux arm64 (Swift 6.4), so protocol tests can run against containers in CI ([testing.md](testing.md)). They must not import AppKit, Network.framework, Security or XPC, except behind `#if os(macOS)` where the table names it. Use `#if canImport(FoundationNetworking)` for `URLSession` on Linux. Where CryptoKit is absent, `Digest` in `VFS` hashes in pure Swift.

Third-party dependencies (complete list for v1; adding one needs an ADR):

| Dependency | Licence | Used by | Form |
|---|---|---|---|
| apple/swift-nio, with its own dependencies apple/swift-atomics, swift-collections and swift-system | Apache-2.0 | `FTPBackend` | SwiftPM, swift-nio pinned with `exact:` |
| swift-nio-ssl (our fork, session get/set patch) | Apache-2.0 | `FTPBackend` | SwiftPM, fork at `crusell/swift-nio-ssl`, pinned to a revision |
| libarchive 3.8.x with xz, zstd, zlib, bz2 | BSD-2 (zlib: Zlib; bzip2: bzip2-1.0.6; xz, liblzma only: 0BSD; zstd: BSD-3; some libarchive files: BSD-3, CC0, Unicode-3.0 or public domain) | `ArchiveBackend` | static XCFramework in `Vendor/`, built by `scripts/build-libarchive.sh`; licence texts in `Vendor/CArchive-LICENCES.txt` |
| migueldeicaza/SwiftTerm | MIT | `TerminalUI` | SwiftPM, pinned with `exact:`, without its default trait, declared only when the manifest is evaluated on macOS. SwiftPM also fetches apple/swift-argument-parser (Apache-2.0) for a tool of its own, which is neither built nor shipped ([ADR 0011](adr/0011-terminal-swiftterm-over-system-ssh.md)) |
| sparkle-project/Sparkle 2 | MIT (bundled bsdiff: BSD-2; bundled ed25519: zlib) | the `CleanerFiles` executable target only; no library module imports it ([ADR 0019](adr/0019-auto-update-sparkle.md)) | SwiftPM binary package (prebuilt framework with a checksum) in the root `Package.swift`, pinned with `exact:`, declared only when the manifest is evaluated on macOS; `scripts/bundle.sh` embeds the framework |
| System OpenSSH (`/usr/bin/ssh`) | n/a, ships with macOS | `SSHTransport`, `TerminalUI` | executed, not linked |

## 4. The virtual file system abstraction

Everything that shows files, moves files or compares files talks to `FileSystem`. Local volumes, every remote protocol, archives and the XPC proxy all implement it.

### 4.1 Identity and paths

```swift
/// Which file system. Stable across launches for saved connections.
public enum FileSystemID: Hashable, Codable, Sendable {
    case local
    case connection(ConnectionID)                  // a saved or ad-hoc connection
    indirect case archive(container: Location)     // an archive file opened as a folder
    public var connectionID: ConnectionID? { get } // the one it needs: an archive needs that of its file
}

public typealias ConnectionID = UUID

/// A name as the server gave it. Remote names are bytes, not always valid UTF-8.
public struct FileName: Hashable, Codable, Sendable {
    public let raw: Data          // exact bytes to send back to the backend
    public let display: String    // decoded for UI; lossy replacement if undecodable
    public init(raw: Data, display: String)
    public init(raw: Data)        // display is raw as UTF-8, with U+FFFD for undecodable bytes
}

/// Absolute path inside one file system. "/" is the root.
public struct VFSPath: Hashable, Codable, Sendable {
    public static let root: VFSPath
    public let components: [FileName]
    public init(components: [FileName]) throws   // VFSError.nameInvalid
}

public struct Location: Hashable, Codable, Sendable {
    public let fileSystem: FileSystemID
    public let path: VFSPath
    public init(fileSystem: FileSystemID, path: VFSPath)
}
```

- A mounted SMB share is `FileSystemID.local`, with the path of its mount point. `.connection` is never used with the ID of an SMB connection.
- `VFSPath.init(components:)` throws `VFSError.nameInvalid` for a component that is empty, is `.` or `..`, or contains `/` or a NUL byte. Decoding makes the same check, so a path that arrives over XPC or from a file is checked too. It always rejects and never normalises.

- Paths are always absolute and contain no `.` or `..`. Backends map them to their native form (S3: first component is the bucket; WebDAV: percent-encoded URL path; FTP: bytes in the negotiated encoding).
- UI and engines compare names by `raw`; `==` and the hash of `FileName` ignore `display`. Case sensitivity comes from `Capabilities`.

### 4.2 Entries

```swift
public struct Entry: Equatable, Codable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case file, directory, symlink, other }

    public let name: FileName
    public let kind: Kind
    public let size: UInt64?              // nil when unknown (directories, some FTP listings)
    public let modified: Timestamp?
    public let created: Timestamp?
    public let permissions: POSIXPermissions?
    public let symlinkTarget: String?
    public let isHidden: Bool
    public let backendSpecific: [String: String]   // e.g. S3 storage class, ETag; display only
    public var id: FileName { name }      // unique inside one folder
}

public struct Timestamp: Hashable, Codable, Sendable {
    public enum Precision: String, Codable, Sendable { case nanosecond, second, minute, day }
    public let seconds: Int64             // since 1970-01-01 00:00 UTC
    public let nanoseconds: Int32
    public let precision: Precision
    public let zoneKnown: Bool            // false: the server gave no zone and UTC was assumed
}

public struct POSIXPermissions: Hashable, Codable, Sendable {
    public let mode: UInt16
    public let owner: String?             // name or numeric id
    public let group: String?
}
```

All three have a public memberwise initialiser. The optional fields of `Entry` and `POSIXPermissions` default to `nil`; `isHidden` and `backendSpecific` have no default, so a backend has to decide them.

Timestamps carry their precision because FTP `LIST` output often has minute or day precision and no zone; sync and conflict logic must not treat those as exact ([protocols.md](protocols.md), [transfers.md](transfers.md)).

### 4.3 Protocol

```swift
public protocol FileSystem: Sendable {
    var id: FileSystemID { get }
    /// Capabilities can differ inside one file system (local volumes differ in case
    /// sensitivity, cloning and Trash), so they are asked for a path. Remote backends
    /// return the same value for every path, except `readOnly`, which can be true for a
    /// folder that can take no new entries and lose none while the folders in it are
    /// writable (the root of S3, whose entries are buckets). So callers must not keep
    /// `readOnly` per connection; the other fields they may.
    func capabilities(at path: VFSPath) async throws -> Capabilities

    /// Streams the directory in batches so large folders render progressively.
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error>
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry

    /// Encodes a name the user typed (new folder, rename) into this backend's byte form.
    /// Throws VFSError.nameInvalid if it cannot be represented or contains forbidden characters.
    func makeName(_ display: String) async throws -> FileName

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink

    func createDirectory(_ path: VFSPath) async throws
    func remove(_ path: VFSPath) async throws                     // file or empty directory
    /// Removes a file or link, or an empty directory: only what `isDirectory` says. Matters where a file and a folder
    /// can have one name (S3); another backend may ignore it. The default calls remove(_:).
    func remove(_ path: VFSPath, isDirectory: Bool) async throws
    /// With `overwrite`, `alreadyExists` means only that both paths are hard links of one file.
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws

    // Optional operations; throw VFSError.unsupported unless the capability says otherwise. The one exception is
    // the RemoteFileSystem proxy (section 5): its capabilities describe the backend, but it refuses every change itself.
    func copyWithinFileSystem(_ from: VFSPath, to: VFSPath,
                              progress: (@Sendable (_ bytesDone: UInt64) -> Void)?) async throws   // clone, cross-volume copyfile, S3 CopyObject, WebDAV COPY
    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data
    func freeSpace(at path: VFSPath) async throws -> UInt64
    func trash(_ path: VFSPath) async throws -> VFSPath?                   // local only in v1; returns the path in the Trash when known (needed for undo)
    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] // gated by Capabilities.bulkRemove (S3 DeleteObjects); returns per-path failures
    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64?   // bytes that the interrupted write uploadID holds and that can be continued when stat cannot show them (S3 multipart); nil if none
    func createSymlink(at path: VFSPath, target: String) async throws      // gated by Capabilities.symlinks
    func withAccessHeld(at path: VFSPath) -> any FileSystem                // LocalFS only: a job that fulfils a promise (local-files.md section 5.1)
}

public protocol ByteSource: Sendable {   // pull model, engine controls chunk size
    func read(upTo count: Int) async throws -> Data?   // nil at end
    func close() async
}
// What it leaves for .resume(at:) has no gap, also after a write that failed: the engine takes its
// length as proof that every byte before it is there.
public protocol ByteSink: Sendable {
    func write(_ data: Data) async throws
    func finish() async throws           // commits; for S3 completes the multipart upload. Throws
                                         // VFSError.attributesNotSet if all but the date or mode is done
    func abort() async                   // discards; leaves resumable state if the backend can.
                                         // After an error, also `cancelled`, the caller calls it before it uses the
                                         // path again: until it returns, the sink may still cut or remove the file.
                                         // A local sink has synced what it keeps when this returns
    var leavesGap: Bool { get async }    // asked after abort; true if what was left must not be continued although its
                                         // length looks right, also because a local sink could not sync it.
                                         // Default false; a sink that wraps another must pass it on
    var uploadID: String? { get async }  // names what the sink would leave for .resume(at:), where the backend needs a
                                         // name for it (S3); nil while there is nothing. Asked after opening, after a
                                         // write and after abort. Never logged. Default nil; a wrapper must pass it on
}

public struct WriteOptions: Equatable, Codable, Sendable {
    public enum Mode: Equatable, Codable, Sendable {
        case create                      // fail if the target exists
        case truncate
        case resume(at: UInt64)
    }
    public var mode: Mode
    public var expectedSize: UInt64?     // lets S3 choose part size, FTP send ALLO; legacy SCP needs it
    public var modified: Timestamp?      // applied on finish when the backend can
    public var permissions: UInt16?
    public var isDownload: Bool          // LocalFS sets the quarantine attribute
    public var uploadID: String?         // the caller's own interrupted write, from ByteSink.uploadID: .resume goes on
                                         // with it, .truncate gives it up; other uploads are never touched
}
```

`WriteOptions.init` needs only the mode; `isDownload` defaults to `false` and the other fields to `nil`. Every field of `AttributeChanges` (below) defaults to `nil`. `Capabilities.init` has no defaults, so that a new capability makes every backend decide. The optional operations have default implementations that throw `VFSError.unsupported`.

Recursive operations (delete a tree, copy a tree) are not in the protocol: `TransferEngine` walks trees itself so progress, cancellation and conflict handling are uniform. A backend may offer a faster path through `Capabilities` (`bulkRemove`, `copyWithinFileSystem`) which the engine uses when present.

`AttributeChanges` is a set of optional fields; only non-nil fields are applied, and a backend throws `VFSError.unsupported` naming the first field it cannot set:

```swift
public struct AttributeChanges: Equatable, Codable, Sendable {
    public var modified: Timestamp?
    public var created: Timestamp?          // local only
    public var permissions: UInt16?         // POSIX mode bits
    public var owner: String?               // read-only in v1: no backend sets it
    public var group: String?               // read-only in v1: no backend sets it
    public var locked: Bool?                // local: the user immutable flag
    public var tags: [String]?              // local: Finder tags
}
```

Owner and group are read-only in v1 ([ui.md](ui.md) section 9.8): they are shown from `Entry.permissions`, and every backend throws `unsupported` when `owner` or `group` is set.

`Entry.backendSpecific` is display-only for remote backends. `LocalFS` additionally uses three well-known keys that `AppCore` and `PaneUI` may read: `isPackage`, `isLocked` and `isDataless` (values `"1"`); of these the engines use only `isLocked`, through `Entry.isLocked`, to lock a local copy of a locked item ([local-files.md](local-files.md)). Legacy SCP sets `nameIsUncertain` (value `"1"`) on an entry that it keeps although its name or link target may be wrong ([protocols.md](protocols.md) section 5.5); it is for display only, and no code may branch on it.

Gaps that `TransferEngine` has met and that are still open:

- There is no operation for a directory's own metadata: extended attributes, ACL and creation date.
- `Entry` has no `locked` or `tags`, so their old values cannot be recorded for undo.
- A backend cannot state its chunk size, although section 9 and [transfers.md](transfers.md) section 6.1 say that it may ask for one.
- `copyWithinFileSystem` does not say what it does with an existing target, so the engine never calls it with one.

### 4.4 Capabilities

```swift
public struct Capabilities: Equatable, Codable, Sendable {
    public var caseSensitive: Bool
    public var resumeRead: Bool            // openRead with offset > 0
    public var resumeWrite: Bool           // WriteOptions.mode == .resume
    public var atomicRename: Bool          // rename replaces the target atomically
    public var sinkPublishesAtomically: Bool   // the object appears only on ByteSink.finish(), so no temporary name is needed (S3)
    public var bulkRemove: Bool            // removeMany is available
    public var copyWithinFileSystem: Bool
    public var checksums: Set<ChecksumAlgorithm>
    public var setModifiedOnWrite: Bool    // WriteOptions.modified is honoured on finish()
    public var setModified: Bool           // setAttributes can change the modification date afterwards
    public var posixPermissions: Bool
    public var symlinks: Bool
    public var trash: Bool
    public var freeSpace: Bool
    public var maxConcurrentOperations: Int     // per connection; the pool multiplies connections
    public var readOnly: Bool                   // can differ by folder, also on a remote file system (section 4.3)
    public var limited: Bool                    // legacy SCP mode: UI shows a "limited" badge
}
```

UI enables and disables commands from capabilities, never from the backend type.

There is no per-directory writability hint in v1. A drop or paste is validated from `Capabilities` only; a destination that turns out not to accept the operation fails item by item before any bytes move: with `VFSError.readOnly` where the folder says so (the root of an S3 connection, where creating an entry would mean creating a bucket), otherwise with the error of the backend ([transfers.md](transfers.md) section 6.4).

Single-entry mutations the UI needs beyond copy and move (new empty file, new symlink, change permissions or modification date, rename) are submitted as small jobs so they are journalled, undoable where local, and reported uniformly. Undo covers local move, rename, trash, new folder, new file, new symlink and attribute change; it never covers remote operations or permanent deletes. The `JobSpec` variants are listed in [transfers.md](transfers.md). Recursive search of remote trees is deferred; v1 search is specified in [local-files.md](local-files.md).

### 4.5 Errors

Every backend maps its failures to `VFSError` (Codable, crosses XPC). Engines decide retry behaviour from `isRetryable`, never from backend-specific codes.

```swift
public enum VFSError: Error, Equatable, Codable, Sendable {
    case notFound(VFSPath), alreadyExists(VFSPath), permissionDenied(VFSPath)
    case notADirectory(VFSPath), isADirectory(VFSPath), directoryNotEmpty(VFSPath)
    case insufficientSpace, quotaExceeded, nameInvalid(String), readOnly
    case unsupported(operation: String)
    case authenticationFailed(reason: String), hostKeyRejected, certificateRejected(reason: String)
    case connectionLost, timedOut                        // retryable, as the next
    case serverBusy(retryAfter: Int? = nil)              // the seconds that the server stated, transfers.md section 8
    case hostNotFound(String), connectionRefused         // connect-time failures; retried only by the pool's reconnect back-off
    case cancelled
    case protocolViolation(detail: String)               // server sent something we cannot parse
    case other(domain: String, code: Int, message: String)
    public var isRetryable: Bool { get }
    public var concernsConnection: Bool { get }  // no connection could be made, or cancelled: says nothing about the item
}
```

`ChecksumAlgorithm` is `enum { crc32, crc32c, md5, sha1, sha256 }`. Hard-link creation is not in the protocol (the SFTP `hardlink` extension is unused in v1).

Every text inside a `VFSError` is cleaned when the error is encoded and again when it is decoded ([security.md](security.md) section 11.2); paths keep their raw bytes.

Error messages shown to users are built in `AppCore` from the case, not from server text. Raw server text may be attached as a "Details" disclosure after redaction ([security.md](security.md)).

## 5. Engine protocol (XPC)

- Transport: Swift `XPCSession`/`XPCListener` with Codable messages. Both sides require `XPCPeerRequirement.isFromSameTeam`: the app on its session, the engine on its listener and again on each accepted session, because an accepted session does not inherit the listener's requirement. The low-level API has completion handlers only; `EngineClient` wraps them in async functions.
- The first message on a session is `hello`: protocol version, the app's `SSH_AUTH_SOCK` value, the support and cache directory paths, and the application-wide settings that the engine applies (`EngineSettings`). The reply carries the engine's process identifier, which the crash tests use ([testing.md](testing.md) section 12). The engine does inherit the app's environment (spike S13), but the message is kept so that a later launch-agent host works the same way ([ADR 0001](adr/0001-process-model-xpc-engine.md)). The timeout for `hello` is 15 s, because launchd can hold the engine's launch for up to 10 s; while it waits, the UI shows a waiting state, not an error. After an engine restart the client replays `hello` and the engine reloads the transfer journal.
- **Settings.** The app owns the settings. `EngineSettings` holds the number of running items, the speed limit, whether interrupted transfers resume, what happens to completed transfers, the cache size and the quarantine switch ([transfers.md](transfers.md) sections 4.1, 4.4, 14.2, 14.3 and 15; [security.md](security.md) section 15), and keep-alive, reconnect attempts and idle disconnect ([protocols.md](protocols.md) section 2.1). When one of them changes, the app sends all of them again with `updateSettings`.
- Every message carries `protocolVersion`. App and engine ship in one bundle, so a mismatch is a build error; the check guards against a stale engine during development. A message of another version is rejected with `ProtocolVersionMismatch` before its body is read. An event that the receiver cannot read, also because of an unknown value inside it, decodes to `unknown(name)`; requests and replies are strict.
- Three message families, all defined in `EngineProtocol`:

| Family | Direction | Examples |
|---|---|---|
| Request/reply | app to engine | `hello`, `updateSettings(EngineSettings)`, `connect(ConnectionSpec, certificatePin)` (the pin is the stored SHA-256 of an accepted certificate, [security.md](security.md) section 7.2), `disconnect`, `list(Location, cursor)`, `stat`, `capabilities`, `submit(JobSpec)`, `pause/resume/cancel(JobID)`, `resolveConflict`, `syncCompare(SyncSpec)`, `fetchToCache(Location, purpose, discardingChanges)`, `removeFromCache(Location, purpose, discardingChanges)`, `openTerminalInfo(ConnectionID)`, `measureTree(Location)` (recursive size and item count for the inspector and "Calculate folder sizes", streamed as progress then a total), `listSSHConfigHosts` (host aliases from `~/.ssh/config` for the connection editor), `listJobs` (queue restore at launch), `jobItems(JobID, page)`, `retryFailed(JobID)`, `removeJobs([JobID])` (terminal jobs only), `reorder(JobID, before:)`, `syncPlanPage(PlanID, page)`, `discardSyncPlan(PlanID)`, `probeFullDiskAccess`, `makeName(FileSystemID, String)` (the proxy's implementation of `FileSystem.makeName`), `listKnownHosts`/`forgetKnownHost(entry)` (the app-owned known-hosts file, for Settings > Manage Known Hosts), `recentLog(limit)` (fills the Activity log after the app or engine restarts), `terminalOpened/terminalClosed(ConnectionID)` (a connection with an open terminal is exempt from idle disconnect), `cancelRequest(requestID)` (stops a running request; `EngineClient` sends it for every request whose task is cancelled and for everything that runs when the client is closed; the request may already have taken effect), `prepareShutdown` (pause jobs, flush the journal, close sessions) |
| Events | engine to app | `listingBatch`, `jobProgress` (coalesced to at most 10 per second per job), `jobStateChanged`, `connectionStateChanged`, `conflictRaised`, `logLine`, `connectionNotice` (information from a session that needs no reply: its text, for example "Touch your security key", or the kind `hostKeyNotSaved` with host and port and no text, for which the app has its own words), `requestCancelled` (next row), `measureTreeProgress` and `syncCompareProgress` (both name the request they belong to), `queueProblem` (the journal was replaced or is unavailable, or the cache is unavailable), `certificatePinIsStale(ConnectionID)` (the certificate is valid again, so the app deletes the pin) |
| Engine-initiated requests | engine to app, app must reply | `needCredential(kind, fileSystem, prompt)`, `confirmHostKey(fingerprint, state)`, `confirmCertificate(chain summary)`. The engine sends the event `requestCancelled(requestID)` when a pending request is void (connection dropped, attempt timed out); the app then dismisses the prompt. |

- In the engine, a backend asks through the `PromptBroker` of the session that sent `connect`. A question waits as long as the user does, because nothing may close a decision by itself ([ui.md](ui.md) section 8). It becomes void when the task that asks is cancelled, which `disconnect` and the end of the session do during a `connect`. A backend can set a limit, after which the question fails with `authenticationFailed`; only the debug connection does.
- In the app, an `EngineRequestHandler` answers. `EngineClient` cancels the task of a call when its question is void, on `requestCancelled` and at the end of the session. So a question cannot be missed that is void before the handler has seen it, and an engine crash needs no rule of its own.
- `RemoteFileSystem` in `EngineClient` implements `FileSystem` by sending these messages, so `AppCore` holds `any FileSystem` for every pane. `list`, `stat`, `capabilities` and `makeName` are sent to the engine. Everything else on the proxy fails with `unsupported` and sends nothing: `openRead` and `openWrite`, because the app never streams bytes, and every change and optional operation, because the app submits jobs or calls `fetchToCache`. `capabilities` therefore says what the file system in the engine can do, also through jobs, and not what the proxy's own functions accept. A name with a zero byte is refused with `nameInvalid` before it is sent.
- `fetchToCache` runs as a job whose `JobID` is the id of the request, so the app can follow its `jobProgress` before the reply arrives. It is stopped with `cancelRequest`, not with `cancel(JobID)`.
- There is no event for the progress of the whole queue. The app adds up the `jobProgress` of each job.
- Listings: `list` returns batches of up to 1,000 entries as `listingBatch` events tied to a request id; the proxy turns them into the `AsyncThrowingStream`. A reply can overtake events that were sent before it, so the final `list` reply carries the number of batches, and the proxy ends the stream only when it has received that many. `EngineClient.measureTree` streams the `measureTreeProgress` events of its request in the same way, without a count: the reply holds the total, and progress that arrives after it is dropped. `EngineClient.syncCompare` streams the `syncCompareProgress` events of its request like `measureTree`: its last element is the plan from the reply. None of these three kinds of event reaches `EngineClient.updates`.
- Jobs: the first `hello` opens the transfer queue in `Transfers` of the support folder. Its reply does not wait for that; job requests do. Commands reach the queue in the order in which they arrive, and `removeJobs` does not hold up those after it. A `removeJobs` that still waits for a clean-up is answered with an error when the queue halts or ends. `cancelRequest` and the end of a session stop only the wait for the answer: the command still runs. Before the first `hello` and after `prepareShutdown` a job request fails with `other("EngineService", 1)`; after a failed opening or a halt with the error of the journal; for an unknown job with `other("EngineService", 2)`. After `prepareShutdown` a `connect` fails with `cancelled` until the next `hello`.
- Sync plans: `syncCompare` compares on the browse sessions of both sides and answers with the header of the plan. The engine keeps the plan in memory for the session that asked, and `syncPlanPage` reads it in pages of 500. It goes with `discardSyncPlan`, with a `cancelRequest` for its comparison, when it has become a job, and at the end of that session. An unknown plan is `other("EngineService", 3)`. Unlike other requests, a comparison waits while the pool reconnects ([transfers.md](transfers.md) section 18.3).
- `send` returns at once and gives no backpressure: events that the app does not take pile up in the engine's memory. The engine therefore coalesces events before it sends them, never after.

### 5.1 Session and engine lifetime

Measured in spike S13 on macOS 27.2.1; details in [ADR 0001](adr/0001-process-model-xpc-engine.md).

- The app keeps **one `XPCSession` for its whole life** and makes a new one only after an interruption, a `hello` without an answer, or `renewSession()`. An interrupted session is dead: every later send on it fails. `EngineClient` lives as long as the app and holds the session, a channel with the requests that run on it, as one object that it replaces. So every `RemoteFileSystem`, and the panes on it, survive a relaunch.
- The first request makes the session, and so does the next one after an interruption. `EngineClient` sends `hello` before it, with the latest `EngineSettings`. The engine then knows no connection any more: the app sends `connect` again before it lists.
- `EngineClient.updates` reports events and changes of `EngineStatus` in one order: `idle`, `starting`, `waiting` (no answer to `hello` for 1 s), `running`, `interrupted` and `stopped` (three crashes within 60 s: every request fails with `connectionLost` until `allowRelaunch()`, which is Try Again).
- **One owner type in each process** creates sessions and cancels each one before releasing it. Releasing an active `XPCSession` without `cancel` ends the process with a trap.
- XPC ends a session only when its outstanding replies have arrived. `EngineClient.close()` therefore sends `cancelRequest` for every running request before it cancels the session; the requests fail with `cancelled`. A listing keeps its session, so the last stream can release the session inside the session's own handler, which is safe (`XPC_Engine_Lifetime`).
- A `hello` that is not answered within 15 s ends its session, and the requests that waited for it fail with `timedOut`. The next request makes a new session. A client that the app has closed fails every later request with `connectionLost`. `EngineClient.renewSession()` ends the session but not the client: running requests fail with `cancelled`, the status becomes `idle`, no crash is counted, and the next request makes a new session, whose `hello` opens a halted queue again. When the new session runs, `PromptCoordinator` sends `connect` again for each connection that is not disconnected, with a background origin.
- The engine exits 2 s after its last session has gone, or later if transfers still run or the journal still waits for the disk (section 2, rule 5). A session that opens before the queue has begun to end finds it untouched; one that opens later stops the exit, and its `hello` opens the queue again. An engine that cannot create its runtime directory or its listener logs the error and exits with status 1, without a crash report.
- launchd holds the relaunch of a service that ended less than 10 s after it started, until those 10 s have passed. The request waits; it does not fail. So the recovery limit depends on the age of the engine that ended:

| How the engine ended | Age at that moment | Next `hello` answered |
|---|---|---|
| `SIGKILL` or `exit` | 10 s or more | within 2 s (measured: at most 223 ms, with a 100,000-item cut-down journal) |
| `SIGKILL` or `exit` | less than 10 s | when 10 s have passed since its start; plan for about 11 s |
| `abort` (a crash) | less than 10 s | the first two relaunches of one app run were immediate (12 to 59 ms); later ones waited like the row above |


## 6. Connections, pooling and sessions

A **connection** is a saved or ad-hoc description (`ConnectionSpec`: protocol, host, port, user, auth method, options). A **session** is a live, authenticated link owned by the engine.

- The engine keeps a pool per `ConnectionID`: one **browse session** used for listings and small operations, plus up to N **transfer sessions** (default 4, per-connection setting 1 to 8) opened on demand and closed after 60 s idle.
- For SSH, all sessions multiplex over one ControlMaster process, so extra sessions cost no re-authentication. The master carries one idle channel on a pipe of the engine, so that it ends when the engine dies ([protocols.md](protocols.md) section 3.2). For FTP each session is a separate control connection and re-authenticates with the secret held in engine memory; its TLS session is used for its own data connections only.
- Keep-alive, reconnection and back-off are specified per protocol in [protocols.md](protocols.md). The pool exposes one state per connection to the UI: `connecting`, `connected`, `reconnecting(attempt)`, `disconnected(reason)`.
- The pool gets its sessions from a **link**, which a factory per protocol makes: the link logs in and then opens sessions (for SSH it is the ControlMaster). `BackendRegistry` registers the factories when the engine starts; so far there is one for SFTP (`SFTPLinks`) and one for FTP and FTPS (`FTPLinks`). It also owns the record of damaged partial files of each connection ([protocols.md](protocols.md) section 4.3), because a link goes with every disconnect. A factory that needs `ssh` fails with `unsupported(operation: "connect")` when the engine has no runtime directory or no `hello` yet. The pool has no waiting list: it refuses a transfer session beyond the cap with `serverBusy`. A connection that an active job names (neither ended nor paused) is not idle, and such a job connects one that was disconnected as idle.
- Panes hold a `Location`, not a session. A pane on a disconnected connection shows its last listing dimmed with a reconnect banner.

- **SMB connections have no session.** Opening one mounts the share through NetFS in the app process, and the pane then navigates to a `.local` location inside the mount ([ADR 0020](adr/0020-smb-system-mount.md); [local-files.md](local-files.md) section 12.1). The app never sends an SMB connection to the engine; if `connect` receives one, it fails with `unsupported`. The choice between mounting and connecting is made in one place, `ConnectionProtocol.isMountedBySystem`, which only `AppCore`'s connection commands and models read. After that nothing depends on the protocol.

## 7. Key flows

### 7.1 Browsing a remote folder

```mermaid
sequenceDiagram
  participant P as PaneUI/AppCore
  participant C as EngineClient
  participant E as EngineService
  participant B as Backend session
  P->>C: list(Location)
  C->>E: list request
  E->>B: list(path)
  B-->>E: [Entry] batch
  E-->>C: listingBatch event
  C-->>P: stream yields batch
  Note over P: table appends rows, keeps selection and scroll
```

Remote folders have no change notifications; panes refresh after any job that touched the folder, on manual refresh, and when a pane regains focus after 30 s.

### 7.2 Transfer

`AppCore` builds a `JobSpec` (sources, destination `Location`, operation, conflict policy) and submits it. Attribute changes (permissions, locked flag, tags, dates), new empty files and new symlinks are `JobSpec` variants too. The engine expands, schedules and executes it and emits events. `JobHost` in `EngineService` hosts one queue for all sessions. It gets its sessions from the pools (section 6). A job whose connection is not open waits; a job that is active (neither ended nor paused) keeps its connection from the idle disconnect, and connects one that was disconnected as idle. A sync job does this for both of its sides, which the queue knows from the journal. Details in [transfers.md](transfers.md).

### 7.3 Credential and host-key prompts

```mermaid
sequenceDiagram
  participant S as /usr/bin/ssh
  participant A as cfm-askpass
  participant E as EngineService
  participant C as App (EngineClient + Credentials)
  S->>A: exec with prompt text
  A->>E: prompt over Unix socket (per-connection token)
  E->>C: needCredential / confirmHostKey
  C->>C: Keychain lookup, else show sheet
  C-->>E: secret or decision
  E-->>A: reply
  A-->>S: prints answer, exit 0 (or exit 1 to refuse)
```

Other backends raise the same engine-initiated requests directly, without askpass. The request types are in `VFS`, so that a backend can use them without importing `EngineProtocol`. `needCredential` names a `FileSystemID`, not a connection, because an encrypted archive on the Mac has no connection. The reply, the only message that can carry a secret, is in `EngineProtocol`.

### 7.4 Quick Look and remote editing

The engine downloads into `~/Library/Caches/org.crusell.cleanerfiles/Remote/<ConnectionID>/<hash of path>/<filename>` via a normal (high-priority) job and returns the local URL. A member of an archive is fetched the same way: it lies under the `ConnectionID` of the server that the archive is on, or under `Remote/Mac/` for an archive on this Mac, because such an archive has no `ConnectionID`; its hash takes in the path of the archive as well as that of the member ([transfers.md](transfers.md) section 15). The app hands that URL to `QLPreviewPanel` or the chosen editor. For editing, `AppCore` watches the cached file and submits an upload job on each save. The app deletes a cached file with `removeFromCache` when it no longer needs it. The container of an archive on a server is downloaded to the same place, and the archive is opened from there. Rules, limits and cleanup are in [ui.md](ui.md) and [transfers.md](transfers.md).

### 7.5 Terminal

`TerminalUI` runs `/usr/bin/ssh -tt -o ControlPath=<path from engine> -o ControlMaster=no -o ProxyCommand=/usr/bin/false -o BatchMode=yes -o StrictHostKeyChecking=yes … <host>` on a pty in the app process; the engine supplies the full argument list ([protocols.md](protocols.md) section 3.5). The pty must be the child's controlling terminal (`forkpty`), or window-size changes do not arrive. Because it reuses the engine's ControlMaster it needs no second authentication. If the master is gone or refuses the session, `ssh` would otherwise open a connection of its own, also with `BatchMode`; `ProxyCommand=/usr/bin/false` makes that connection fail ([security.md](security.md)). If the connection is not SSH the terminal command is disabled. See [ADR 0011](adr/0011-terminal-swiftterm-over-system-ssh.md).

## 8. Persistence

| Data | Where | Notes |
|---|---|---|
| Connections, favourites, sync presets | `~/Library/Application Support/org.crusell.cleanerfiles/Store/*.json` through `ConnectionStore`; mirrored to the CloudKit private database | No secrets in these records. Files: `connections.json` (connections and groups), `favourites.json` and `sync-presets.json`. `ConnectionLibrary` reads them synchronously when it is created, so `AppCore` creates it off the main actor. A damaged `sync-presets.json`, or one from a newer version, is left as it is: connections and favourites load, there are no presets, and saving or deleting one fails (`syncPresetsProblem`). |
| Secrets (passwords, passphrases, S3 secret keys) | Keychain, via `Credentials` | Synchronizable when the connection has "Sync with iCloud" on. See [security.md](security.md). |
| Known SSH host keys | `~/Library/Application Support/org.crusell.cleanerfiles/known_hosts` (app-owned file passed to ssh), read-only fallback to `~/.ssh/known_hosts` | See [security.md](security.md). |
| TLS certificate exceptions and the acknowledgement of an unencrypted connection | `ConnectionStore`, `Store/trust.json`, per connection; exceptions by SHA-256 of the leaf certificate | Not synced, exported or duplicated. Forgotten when the protocol, host or port changes. |
| Transfer journal | `~/Library/Application Support/org.crusell.cleanerfiles/Transfers/journal.sqlite` (SQLite through the system library), owned by the engine | Survives crashes and relaunch. |
| Prepared transfers and saved transfer lists | `~/Library/Application Support/org.crusell.cleanerfiles/Store/transfer-lists.json` through `ConnectionStore` | Locations and names only, no secrets. Not synced in v1. Same envelope with `schemaVersion` as the other files of the store; a damaged file is set aside. See [transfers.md](transfers.md) section 5.1. |
| Settings, window state | `UserDefaults` | |
| Runtime sockets (ssh ControlPath sockets, askpass socket) | A directory the engine creates with mode 0700 under the per-user temporary directory (`confstr(_CS_DARWIN_USER_TEMP_DIR)`), removed on engine exit | Kept there, not in Application Support, because Unix socket paths are limited to 104 bytes. See [security.md](security.md). |
| Remote file cache, archive indexes | `~/Library/Caches/org.crusell.cleanerfiles/` | Size-capped, cleared on quit for edit/preview files unless an edit is unsaved-to-server. |
| Promised files of a drop | `~/Library/Caches/org.crusell.cleanerfiles/Drops/<UUID>/` | Moved on by one job. Folders whose job never started are deleted at launch (ui.md section 4.3). |

The engine's `Info.plist` carries an App Transport Security exception allowing plain `http://` loads, because WebDAV and S3-compatible servers on private networks may be HTTP-only; the UI warns before sending credentials unencrypted ([security.md](security.md)).

## 9. Concurrency and performance rules

- `PaneUI`, `AppUI`, `TerminalUI` and the observable model classes of `AppCore` are `@MainActor`. Value types and protocols in `AppCore` that carry no UI state of their own are nonisolated and `Sendable`, so that they can be compared, and used for sorting, off the main actor. Nothing on the main actor performs file or network I/O.
- Each backend session is an `actor`. In SFTP the actor is `SFTPPipeline`, which owns all changing state of a session; `SFTPSession` is the immutable value with what was agreed at its start (extensions, limits, home folder) and holds the pipeline. Each open file is an actor for one handle, `SFTPFileSource` or `SFTPFileSink`. The clean-up of a sink runs in a task that outlives the sink and is not cancelled with its caller, because a cancelled task can send nothing. `SFTPGapRecord` outlives the sessions of a connection. The queue actor starts one task for each run (one item, or one batch of small files) and one lister task for each job that is being expanded. It keeps these tasks and cancels them itself; they are not child tasks. Cancellation is Swift task cancellation end to end and must reach the socket or child process within 1 s, except while a copy is being published ([transfers.md](transfers.md) section 5). The queue deletes the partial data of a cancelled item afterwards, over the browse session, and keeps the destination claimed until then.
- Listings are streamed in batches; a 100,000-entry local folder must show its first rows within 100 ms and finish within 2 s on an internal SSD; sorting happens off the main actor.
- Progress events are coalesced in the engine (10 Hz per job). The app adds them up for the whole queue.
- No unbounded buffers: `ByteSource` to `ByteSink` copy uses a fixed chunk (256 KiB; a backend may ask for another once the contract has a field for it, section 4.3) with back-pressure from `write`.

## 10. Logging and diagnostics

All modules log through the `Diagnostics` facade, never `os.Logger` or `print` directly. Signposts are not log lines: `PaneUI` marks intervals with `OSSignposter`, with static names and no data. On macOS it wraps `os.Logger` with subsystem `org.crusell.cleanerfiles` and one category per module; on Linux (tests only) it writes to stderr. The engine forwards warnings and errors to the app as `logLine` events for the in-app Activity log. What may never be logged is specified in [security.md](security.md) and enforced by a redacting wrapper that every module must use for values that came from the network or from the user.

## 11. Seams left for later

| Future | Seam in v1 |
|---|---|
| Finder mounting (FSKit or File Provider) | `FileSystem` plus `EngineClient` are usable from an extension process; engine already separate. [ADR 0015](adr/0015-finder-mounting-deferred-extensions-scope.md). |
| Transfers that outlive the app | `EngineService` has no dependency on being an XPC service; it can be hosted by an `SMAppService` agent. |
| Licensing/trial | `AppCore.Entitlements` protocol (`isAllowed`) with a single implementation, `AlwaysAllowedEntitlements`. |
| More backends (Google Drive, Azure) | Implement `FileSystem`, register in `EngineService` backend registry, add an editor form. |
| libssh fallback | `SSHTransport` exposes a `SSHChannelProvider` protocol; the subprocess provider is one implementation. |

## 12. Decision records

| ADR | Decision |
|---|---|
| [0001](adr/0001-process-model-xpc-engine.md) | Engine in a bundled XPC service; lifetime tied to the app |
| [0002](adr/0002-unified-vfs-abstraction.md) | One `FileSystem` abstraction for every backend |
| [0003](adr/0003-ui-stack-appkit-panes-swiftui-shell.md) | AppKit panes inside a SwiftUI shell |
| [0004](adr/0004-distribution-developer-id-arm64-macos27.md) | Developer ID, no sandbox, arm64, macOS 27 |
| [0005](adr/0005-ssh-system-openssh-own-sftp-codec.md) | System OpenSSH as SSH transport, own SFTP codec |
| [0006](adr/0006-legacy-scp-reduced-mode.md) | Legacy SCP as a reduced-capability mode |
| [0007](adr/0007-ftp-own-client-nio-forked-nio-ssl.md) | Own FTP/FTPS client on SwiftNIO with forked swift-nio-ssl |
| [0008](adr/0008-s3-handwritten-sigv4.md) | Hand-written S3 client on URLSession |
| [0009](adr/0009-webdav-handwritten-urlsession.md) | Hand-written WebDAV client on URLSession |
| [0010](adr/0010-archives-bundled-libarchive.md) | Bundled libarchive for archive browsing |
| [0011](adr/0011-terminal-swiftterm-over-system-ssh.md) | SwiftTerm terminal over the shared ControlMaster |
| [0012](adr/0012-credentials-keychain-icloud-sync.md) | Keychain for secrets, CloudKit for connection metadata, app is sole Keychain owner |
| [0013](adr/0013-transfer-engine-design.md) | Transfer engine: streaming through the engine, temp-then-rename, journal |
| [0014](adr/0014-test-infrastructure.md) | Containers via compose, Linux CI for portable modules, toxiproxy |
| [0015](adr/0015-finder-mounting-deferred-extensions-scope.md) | Finder mounting deferred; scope of Finder Sync and Share extensions |
| [0016](adr/0016-toolchain-and-dependency-policy.md) | Swift 6.4, one SwiftPM package with a bundle script and no app Xcode project, Swift Testing, dependency policy |
| [0017](adr/0017-host-key-and-certificate-trust.md) | Host-key and TLS certificate trust model |
| [0018](adr/0018-local-file-operations.md) | Local file operations: copyfile with clone, trash, permissions |
| [0019](adr/0019-auto-update-sparkle.md) | Automatic updates with Sparkle 2 and EdDSA-signed archives |
| [0020](adr/0020-smb-system-mount.md) | SMB shares through the system mount, no SMB code of our own |

## 13. Glossary

- **Backend**: a module implementing `FileSystem` for one kind of storage.
- **Connection**: saved description of how to reach a remote (`ConnectionSpec`).
- **Session**: a live authenticated link for a connection, owned by the engine.
- **Engine**: the `CleanerFilesEngine.xpc` process.
- **`cfm`**: a historical short prefix from the earlier working name. It survives in `cfm-askpass`, the `.cfmpart`, `.cfmold` and `.cfmmark` suffixes and the `CFM_` environment variables, and is not to be renamed.
- **Job**: one user-visible unit in the transfer queue (for example "copy 3 items to X"); expands into **items** (one file or directory each).
- **Location**: a file system id plus a path.
- **Limited mode**: legacy SCP, where listing comes from parsing shell output and several operations are unavailable.
