# CleanerFiles: Transfers, Sync, Remote Editing and Batch Rename

Status: approved design, 2026-12-28. No production code exists yet.
Audience: an engineer or agent implementing the `TransferEngine` and `SyncEngine` modules and the parts of `AppCore` that drive them.

This document builds on [architecture.md](architecture.md), which is the contract. Module names, the `FileSystem` protocol, `Capabilities`, `VFSError`, the connection pool and the persistence table are defined there and are only referenced here. Section 23 lists what an earlier draft of this document needed from the contract and where the contract now provides it. The local half of every rule (what `LocalFS` does with `copyfile`, the Trash, permissions) is in [local-files.md](local-files.md). The decision record is [ADR 0013](adr/0013-transfer-engine-design.md).

Facts about protocols come from [research/ftp-s3-webdav-archives.md](research/ftp-s3-webdav-archives.md), [research/ssh.md](research/ssh.md) and [research/platform.md](research/platform.md). Anything those notes mark as unverified is marked **[unverified]** here too.

Spikes referenced in this document (defined in [roadmap.md](roadmap.md) milestone 0):

| Spike | Question | Rules that depend on it |
|---|---|---|
| S4 | Does our own SFTP codec reach the throughput of `/usr/bin/sftp`? | Chunk size and pipelining assumptions (section 6.1), SFTP performance targets (section 21) |
| S5 | Does the engine inherit the app's Full Disk Access, is there a working Full Disk Access probe on macOS 27, and does "Put Back" work for items the engine trashes? | Trash and its undo (sections 6.6 and 17), sync deletions (section 18.5) |
| S13 | Can `XPCSession` carry the event rate we need, and does the queue recover after an engine crash? | Progress events (section 12), crash recovery (sections 14.3 and 16) |

## 1. Terms

- **Engine**: the `CleanerFilesEngine.xpc` process. It hosts `TransferEngine`, `SyncEngine` and every backend.
- **Job**: one user-visible unit of work in the transfer queue, for example "copy 3 items to /var/www". The app describes it with a `JobSpec`.
- **Item**: one file, directory or symbolic link that a job acts on. A job expands into items.
- **Expansion**: turning the sources named in a `JobSpec` into items by listing directory trees.
- **Source** and **destination**: the two `Location` values of an item. Either may be local or remote.
- **Partial file**: the incomplete destination data of an interrupted item. For most backends it is a temporary file (section 6.2); for S3 it is the uploaded parts of a multipart upload.
- **Snapshot**: the size, modification time (with its precision) and, where the backend gives one, the ETag of a file as recorded at one moment. Snapshots are how the engine notices that a file changed.
- **Slot**: permission from the scheduler to run one item. Slots are limited globally and per connection (section 4).
- **Journal**: the SQLite database in which the engine records jobs and items so they survive a crash (section 14).

## 2. Job and item model

### 2.1 `JobSpec`

`JobSpec` is defined in `EngineProtocol` and is submitted with the `submit(JobSpec)` request. Sketch (types, not production code):

```swift
struct JobSpec: Codable, Sendable {
    var operation: Operation
    var conflictPolicy: ConflictPolicy      // default .ask (section 9)
    var verification: VerificationLevel     // default .size (section 10)
    var preserveModified: Bool              // default true
    var preservePermissions: Bool           // default false for remote ends; always true local to local (section 11)
    var origin: Origin                      // .user, .dragAndDrop, .shareExtension, .sync, .remoteEdit, .preview, .undo
    var showInQueue: Bool                   // false only for Quick Look fetches
    var destinationIsHeld: Bool?            // true only for a promised file (local-files.md section 5.1)
}

enum Operation: Codable, Sendable {
    case copy(sources: [SourceRef], destinationDirectory: Location)
    case move(sources: [SourceRef], destinationDirectory: Location)
    case delete(targets: [Location])                         // permanent
    case trash(targets: [Location])                          // local only in v1
    case renameBatch(directory: Location, renames: [RenamePair])
    case makeDirectory(at: Location)
    case createFile(at: Location)                            // new empty file
    case createSymlink(links: [SymlinkSpec])                 // new symbolic links
    case setAttributes(targets: [Location], changes: AttributeChanges)   // permissions, dates, locked flag, tags
    case syncExecution(plan: SyncPlanID, overrides: [SyncOverride])
    case fetchToCache(source: Location, purpose: CachePurpose)   // .preview, .edit, .archive
    case uploadEditedFile(cachedFile: String, destination: Location,
                          baseline: Snapshot, ifRemoteChanged: RemoteChangePolicy)  // .ask or .overwrite
}

struct SourceRef   { var location: Location; var newName: FileName? }   // newName for "copy as"; Duplicate uses keepBoth without it
struct RenamePair  { var from: FileName; var to: FileName }
struct SymlinkSpec { var at: Location; var target: String }             // target text is stored as given, never resolved
struct SyncOverride { var entryIndex: Int; var action: SyncPlanEntry.Action }   // a row the user changed in the preview (section 18.6)
```

This list is the complete and authoritative set of `JobSpec` operations for v1. [ui.md](ui.md), [local-files.md](local-files.md) and architecture section 7.2 rely on these variants and on no other; a UI command that changes files maps to exactly one of them. `AttributeChanges` is defined in architecture section 4.3. Names typed by the user (new folder, new file, new link, rename) are turned into a `FileName` by the app with `makeName` on the pane's file system before the `JobSpec` is built, so a name the backend cannot represent is rejected with `nameInvalid` before anything is submitted.

The priority class of a job is derived from its operation and is not chosen by the UI; the origin does not change it: `fetchToCache` and `uploadEditedFile` are **interactive**, `syncExecution` is **sync**, everything else is **user**.

| Variant | Expands into | Notes |
|---|---|---|
| `copy` | one item per file, directory and symbolic link under each source | Section 6 |
| `move` | same file system: one `rename` item per source; otherwise copy items followed by source removal | Section 6.5 |
| `delete` | one item per entry; directories complete after their children | Section 6.6 |
| `trash` | one item per target, no expansion | Local only; section 6.6 |
| `renameBatch` | one `rename` item per pair, plus temporary steps for swaps | Section 20 |
| `makeDirectory` | one item | Fails with `alreadyExists` if the name is taken; never merges |
| `createFile` | one item | Creates an empty file with `openWrite` in mode `.create` followed by `finish()`, with no temporary name. Fails with `alreadyExists` if the name is taken; never overwrites. Section 6.7 |
| `createSymlink` | one item per `SymlinkSpec`, no expansion | Needs `Capabilities.symlinks` at the destination; otherwise the item fails with `unsupported` before anything is created (section 6.4). Fails with `alreadyExists` if the name is taken. Section 6.7 |
| `setAttributes` | one item per target, no expansion | Calls `setAttributes` once per target. "Apply to enclosed items" is not in v1. Section 6.7 |
| `syncExecution` | the copy and delete items of a confirmed sync plan | Section 18 |
| `fetchToCache` | one file item whose destination is the cache directory | Sections 15 and 19 |
| `uploadEditedFile` | one file item with a remote-change check before it | Section 19 |

### 2.2 Job fields

| Field | Type | Meaning |
|---|---|---|
| `id` | `JobID` (UUID) | Assigned by the engine on `submit` and returned in the reply. |
| `spec` | `JobSpec` | As submitted. Never changes, except that Retry clears `destinationIsHeld`. |
| `priorityClass` | interactive, user, sync | Derived (section 2.1). |
| `queuePosition` | integer | Order within the priority class. New jobs go last. The user can reorder queued jobs. |
| `groupID` | UUID, optional | Jobs shown as one group in the UI (a sync run is one group). |
| `state` | see 2.4 | |
| `pauseReason` | user, destinationFull, restoredPaused | Set only while `paused`. |
| `expansionComplete` | Bool | False while directory trees are still being listed. |
| `itemsTotal`, `itemsDone`, `itemsFailed`, `itemsSkipped` | integers | Counted over items discovered so far. |
| `bytesTotal`, `bytesDone` | `UInt64` | Sum of file sizes discovered so far; bytes written so far. |
| `totalsAreEstimates` | Bool | True until `expansionComplete`. The UI must show totals as estimates while it is true. |
| `pendingDecisions` | integer | Number of items in `needsDecision`. Shown as "Needs decision". |
| `rememberedChoices` | map from conflict kind to choice | "Apply to all" answers (section 9.3). |
| `createdAt`, `startedAt`, `finishedAt` | timestamps | `startedAt` is the first start and is kept by Retry. `finishedAt` is set when the job becomes terminal and is cleared by Retry. |
| `summary` | `JobSummary`, optional | Set once the job is terminal (section 13). |
| `syncFolders` | two `Location`s, optional | Only of a sync: its left and right folders, taken from the `SyncSpec` in the journal. The app asks about them before an eject. |

`rememberedChoices` stays in the engine and is not part of the `Job` sent to the app.

### 2.3 Item fields

| Field | Type | Meaning |
|---|---|---|
| `id` | 64-bit integer | Unique within the journal; increasing in discovery order. |
| `jobID` | `JobID` | |
| `parentItemID` | integer, optional | The directory item that contains this item. Nil for top-level sources. |
| `kind` | file, directory, symlink | |
| `action` | copy, moveByRename, removeSource, delete, trash, rename, makeDirectory, createFile, createSymlink, setAttributes | What the item does. A cross-file-system move produces a `copy` item whose `removeSourceAfter` flag is set. |
| `source`, `destination` | `Location`, optional | `destination` is the final name, never the temporary one. Delete and trash items have no destination. |
| `tempName` | `FileName`, optional | The temporary name in use (section 6.3). Empty after success. In the row of a cancelled item it means, like `isDirectPartial`, that a clean-up is still owed (section 5). |
| `sourceSnapshot` | `Snapshot`, optional | Taken when the item is discovered, and again each time its copy starts from zero, so that it describes the bytes in the temporary file. It is saved only after the partial data of an earlier version is gone, so the journal never has the two together. Nil if the item was not made by listing (section 6.7) or its source could not be read (section 3, step 1). |
| `size`, `bytesDone` | `UInt64` | Both are 0 for directories and symbolic links. |
| `state` | see 2.5 | |
| `step` | none, replacing, copied, renamedToTemp, published, madeFolder, continuing | Sub-step of a multi-step action, so recovery knows where it stopped (sections 6.3, 6.5, 20). `published` is saved before the call that gives the complete file its final name: for a copy to a sink that publishes, and for a move by copy with a temporary name. The file may therefore not be there yet. `madeFolder` means that the item gives the folder at its destination the date and permissions of its source at the end (section 2.5); it is saved before the folder is made, if the name was free. `continuing`: under the policy `resume` the item writes at the end of the file with its final name (section 9.1). `none` after success, except that a file or link moved by copy and remove keeps `copied`. |
| `attempts` | integer | Attempts made so far (section 8). |
| `isDirectPartial` | Bool | The partial data belongs to the final name: the connection writes directly (direct mode, section 6.3), or the item has started a resumable upload for it. The engine continues or drops such an upload only while this is set. |
| `uploadID` | String, optional | Names the upload that the item itself started for its final name (`ByteSink.uploadID`). Only that one is ever continued or aborted. Nil unless `isDirectPartial` is true. Never logged. |
| `wasInterrupted` | Bool | An earlier run ended without a known outcome. In the row of a cancelled item it means that a marker folder can be left, so a clean-up is owed. |
| `distrustsPartialData` | Bool | What is at the destination proves nothing by its length or name (section 7.2, check 4). |
| `expectation` | `SyncExpectation`, optional | Only of an item of a sync: what the comparison found at its source and at the other side, so that it is looked at again before anything is changed (section 18.6). Nil once the item is done, skipped or cancelled, and once a folder was handed to the lister; a failed item keeps it for Retry. |
| `lastError` | `VFSError`, optional | The error of the last failed attempt. |
| `conflict` | kind and chosen resolution, optional | Section 9. |
| `resultPath` | `VFSPath`, optional | Where the item ended up when that differs from `destination` (keep-both name, Trash location). Needed for undo. |
| `wasServerSide` | Bool | True when no bytes travelled through the engine (clone, S3 CopyObject, WebDAV COPY, rename). |
| `verification` | notRun, passed, downgraded(reason), failed | Section 10. |
| `warnings` | list of short codes | `attributesDropped`, `symlinkSkipped`, `sourceNotRemoved` (section 6.5), `replacedFileNotRemoved` (section 6.3), `keptTemporaryName` (section 20.3). Collected into the job summary (section 13). |
| `previousAttributes` | `AttributeChanges`, optional | For a `setAttributes` item on the local file system: the old values of the fields being changed, read with `stat` before the change (section 6.7). Needed for undo (section 17). |
| `resultSnapshot` | `Snapshot`, optional | For an `uploadEditedFile` item: the remote file after the upload, which is the app's next baseline (section 19). |

`parentItemID`, `tempName`, `sourceSnapshot`, `step`, `attempts`, `isDirectPartial`, `uploadID`, `wasInterrupted`, `distrustsPartialData`, `expectation` and the `removeSourceAfter` flag exist only in the engine's journal; `JobItem` in `EngineProtocol` does not carry them.

### 2.4 Job state machine

```mermaid
stateDiagram-v2
    [*] --> queued: submit
    queued --> running: first item gets a slot
    running --> paused: pause (user) or destination full
    paused --> queued: resume
    running --> queued: engine restarted (recovery only)
    waitingForConnection --> queued: engine restarted (recovery only)
    running --> waitingForConnection: every runnable item needs a connection that is not connected
    waitingForConnection --> running: connection is connected again
    queued --> paused: pause (user)
    waitingForConnection --> paused: pause (user)
    queued --> cancelled: cancel
    running --> cancelled: cancel
    paused --> cancelled: cancel
    waitingForConnection --> cancelled: cancel
    running --> completed: all items done or skipped by choice
    running --> completedWithErrors: all items terminal, at least one failed
    running --> failed: all items terminal, none succeeded, at least one failed
    completedWithErrors --> queued: retry failed items
    failed --> queued: retry failed items
    completed --> [*]
    completedWithErrors --> [*]
    failed --> [*]
    cancelled --> [*]
```

Rules:

- Once its first item has started, a job is `running` while expansion is in progress even if no item is transferring. Before that it is `queued`, also while it is being listed.
- A job with items in `needsDecision` stays `running` (or `waitingForConnection`) and cannot reach a terminal state until every decision is made. The UI shows it as "Needs decision".
- "Skipped by choice" means the user or the conflict policy chose Skip. Such items do not make the job "completed with errors".
- Terminal jobs stay in the journal until the user clears them (section 14.2).
- The arrows marked "recovery only" are written while the journal is opened (section 14.3). A running engine refuses them.
- A job that had started and is `queued` again goes to `waitingForConnection` if all that is left needs a lost connection. One that never started stays `queued`.

### 2.5 Item state machine

```mermaid
stateDiagram-v2
    [*] --> pending: discovered by expansion
    [*] --> failed: top-level source cannot be read
    [*] --> awaitingChildren: directory of a delete
    pending --> running: slot granted and parent directory exists
    pending --> needsDecision: conflict found, policy is ask
    needsDecision --> pending: decision received
    needsDecision --> skipped: decision is skip
    running --> needsDecision: name at the destination is taken, policy is ask
    running --> skipped: policy or decision says skip
    running --> pending: keep both chose another name
    running --> verifying: data written, verification level above none
    verifying --> done: check passed, rename to final name done
    running --> done: no verification needed
    running --> awaitingChildren: directory created (copy)
    running --> pending: connection lost and already back, starts after its back-off
    running --> pending: stopped to make way for an interactive item, or stopped by a pause that was resumed before the item had ended, or a directory rename that became copy and remove
    awaitingChildren --> done: all children terminal, directory finalised
    awaitingChildren --> awaitingChildren: finalising was interrupted, tried again after the back-off
    awaitingChildren --> failed: a child failed and the directory cannot be finalised
    running --> paused: job paused
    paused --> pending: job resumed
    running --> waitingForConnection: connection lost or reconnecting
    waitingForConnection --> pending: connection is connected again
    running --> retryWait: retryable error, attempts left
    retryWait --> pending: back-off delay elapsed
    running --> failed: non-retryable error or attempts exhausted
    verifying --> failed: verification mismatch, second time
    verifying --> pending: engine restarted (recovery only)
    pending --> skipped: policy says skip
    pending --> failed: directory cannot be listed
    pending --> cancelled: job cancelled
    running --> cancelled: job cancelled
    needsDecision --> cancelled: job cancelled
    awaitingChildren --> cancelled: job cancelled
    verifying --> cancelled: job cancelled
    paused --> cancelled: job cancelled
    waitingForConnection --> cancelled: job cancelled
    retryWait --> cancelled: job cancelled
    failed --> pending: retry failed items
    done --> [*]
    skipped --> [*]
    failed --> [*]
    cancelled --> [*]
```

`verifying` appears only in `jobProgress`: the journal keeps `running` while an item is checked, and the repeat after a mismatch is part of the run (section 10). `lastError` is saved with every interruption, stays while the item waits, and is cleared when the item is done.

"Finalised" for a directory means: for a copy, its modification time, permissions and lock are applied after the children are written (writing children changes the directory's modification time); for a delete or a cross-file-system move, the now-empty directory is removed. A directory whose child failed is not removed and is reported as failed with the reason "not empty because N items failed".

A directory that was there before the job keeps its own modification time and permissions. If several items have one destination directory, each applies those of its own source, so the last one decides. Permissions or a lock that would end the right to write are not applied while another item fills the directory or if a child has failed, and give the warning `attributesDropped`. If the first item has ended before the second is allowed to merge, for example because the user has not answered yet, the directory counts as one that was there before; if it is read-only by then, the second fails.

## 3. Expansion of directory trees

Recursive operations are not part of `FileSystem` (architecture section 4.3); the engine walks trees itself.

1. For each source the engine calls `stat` (not following symbolic links) and creates a top-level item. A top-level item that cannot be read becomes a `failed` item; the other sources continue. The first source is handed over before the second is read; the others follow in batches of 500. Sources of a batch that follow each other on one file system are asked for at the same time, at most 16 and at most `maxConcurrentOperations` of them. A file system root has no name, so as the target of a delete or trash, or as the source of a copy or move without a new name, it becomes a `failed` item with `nameInvalid`. A directory that would be copied or moved, on one file system, into itself or below itself fails with `nameInvalid` before it is listed, because the lister would find the new copies for ever; the other sources go on. To find this out, the destination directory and the parent of the source are walked component by component with `stat` without following links. The target of a link is put in the place of the link, at most 40 times, and a component that cannot be read is taken as it is. Names are equal also in another Unicode form, and without regard to case only where the file system ignores case or does not say. A second route to the same folder (another connection to the same server, another mount point, a firmlink) is found with a marker: an empty folder `.cfm-<16 hex digits>.cfmmark` that the lister makes in the destination directory, looks for through the source and removes on every way out. It is made only for folder sources, and only if the source has a folder with the end of the destination's path, or if the name and the date of the source allow it to be the destination itself. An unknown date or time zone allows it, so on servers whose listings lack them (FTP `LIST`, S3 prefixes) each batch with a folder source makes one. If the connection or the engine is lost, the next run of the lister removes its marker, or the queue does when the job ends and the destination is connected. The marker of an item is removed by its next run after an interruption, or by the clean-up after a cancel. Only the exact name is removed, and only if the folder is empty. If the server refuses the removal, a warning is logged. Not found are a destination connection whose root lies below the source folder, and a mount that caches missing names.
2. Each job has one **lister task**. It lists directories breadth-first: all children of the top-level directories first, then their children, and so on. Listing uses the connection's browse session as a "small operation" and yields to interactive listings from panes.
3. Items are written to the journal in batches of at most 500 and become eligible to run once the journal holds them. The first children of a directory are saved as soon as the listing delivers them, so a small directory costs two transactions: one for its children and one that records it as listed. **Transfers start while listing continues**; the first file starts as soon as the first batch is journalled.
4. Directories that have been discovered but not yet listed are kept in the journal table `pending_dirs`, so expansion continues after a crash without relisting finished directories. A directory whose listing was interrupted is listed again, and children that are already recorded are left out by name. After the last level the lister reads `pending_dirs` again, because a rename that becomes copy and remove can add a directory meanwhile; expansion is complete only when it is empty.
5. The lister pauses when the job has more than 10,000 `pending` items and continues when the number falls below 5,000. This bounds memory and journal growth for trees with millions of entries. The limit is checked before each batch, so the number can reach 10,500. Directories of a delete are never `pending`, so the limit does not bound a delete of very many directories.
6. `itemsTotal` and `bytesTotal` grow as items are discovered. `totalsAreEstimates` is true until the last directory is listed. While it is true the UI shows "at least N items" and no time-left figure.
7. Entries are never followed through symbolic links to directories (section 9.6), so expansion cannot loop.
8. Exclusions apply only to sync jobs (section 18.4). Ordinary copies copy everything, including hidden files and `.DS_Store`.
9. A directory that cannot be listed becomes a `failed` item with the listing error; its siblings continue. One that a `delete` finds gone (`notFound`) counts as empty. The children that were already saved keep their rows, but those that have not ended fail with the error of the directory. A child that is already done stays done, also if its batch has not ended yet. Errors that say nothing about the directory (`connectionLost`, `timedOut`, `serverBusy`, `authenticationFailed`, `hostKeyRejected`, `certificateRejected`, `hostNotFound`, `connectionRefused`, `cancelled`) end the lister instead, and it can run again from the journal. The lister has the 5 attempts and the back-off of section 8, also for connection-level errors while the connection is reported as connected; it counts anew after each saved listing, and without a connection it waits and uses no attempt. Any other error, and the last attempt, is final for the job's expansion: all directories that are not listed yet fail in one write.
10. If a directory is skipped, cancelled or failed while it is being listed, no more children are added and it counts as listed. Its known subdirectories are still listed unless they are ended too, so whoever ends a directory also ends its known descendants. The queue does this in the same transaction in which it records the end of the directory.

Order of execution within a job is discovery order, with two constraints: a child item does not start until its parent directory item has created the destination directory, and a directory is finalised only after all of its children are terminal. In a delete, a child does not wait for its parent: the directory is `awaitingChildren` from the start, and is removed when it is listed and all its children are terminal. If it stayed `pending`, more than 10,000 directories would stop the lister for good.

`trash`, same-file-system `move` without a merge, and `renameBatch` do not expand: they act on the named entries only. Five later cases reopen expansion: Retry of a directory whose listing failed, the resume of a job in which a listed directory found the disk full, the rename of a directory that falls back to copy and remove, a move that merges (section 9.4), and a folder of a sync that its performer has compared and hands over (section 18.6), whose source stays. Such a rename makes the item a copy with `removeSourceAfter`, sets `expansionComplete` back to false and adds the directory to `pending_dirs` at depth 0, in one transaction. If a stop was requested, the rename is tried again instead. When keep-both gives a directory a new name, the destinations of its children follow it. Below a folder that waits for a decision nothing is listed.

## 4. Scheduling and concurrency

### 4.1 Limits

| Limit | Default | Range | Scope |
|---|---|---|---|
| Running items, all jobs together | 4 | 1 to 8 | Global setting |
| Extra slot reserved for the interactive class | 1 | fixed | Global; so at most 5 items run |
| Transfer slots per connection | 4 | 1 to 8 | From the pool (architecture section 6); per-connection setting |
| Concurrent items reading one archive | `maxConcurrentOperations` of that archive | n/a | From `Capabilities` |
| Local file system | no own limit | n/a | Only the global limit applies |

The number of running items is part of `EngineSettings` (section 23.1). An item needs one global slot, plus one transfer slot on each remote connection it touches (two for a remote-to-remote item). A file that is copied within one connection that does one operation at a time takes two slots there, because it needs a second session; if the connection has only one slot, the item has to be alone on it and still gets its second session. A server that has no room for that one cannot do the copy: the item fails with `unsupported` and is not tried again by itself. The single-entry items of section 6.7 take a global slot and use the browse session, but take no transfer slot; the connection must be there. The engine asks the pool for transfer slots; how slots map to sessions is the pool's concern ([protocols.md](protocols.md)). The pool has no waiting list: at the cap it answers `serverBusy` instead of letting the caller wait, and the queue counts that as an attempt. A session must therefore be returned before its slot is freed; its slot in the pool is free when its `close` returns.

An archive gives one transfer slot. An archive on a server is opened for the jobs that name it before their items start, and no run downloads one, so no item holds a slot while it is downloaded. Until then the archive counts as not connected, and its items wait like those of a connection; so do new items while a changed file is fetched again. If the connection is lost, the items wait for it. An error that can pass is tried once more; one that stays is given to every item, so the server is not asked for each. A download that the user cancels in the queue counts as one that stays, with the error `cancelled`. Such an error is forgotten when a request opens the archive, when the connection comes back, or when no active job names the archive any more.

Two items never write the same destination path at the same time: the second waits in `pending` until the first is terminal and its task has returned, because a stopped task can still be writing its temporary file. The copy or move of a file or link also holds the names `.<name>.cfmpart` and `.<name>.cfmold` beside its destination, all three or none, because a leftover file with such a name can itself be an item. A cancelled item keeps what it holds until its partial data has been deleted (section 5). A directory in `awaitingChildren` does not hold its destination: it writes nothing until it is finished, and then waits like any other item. Two folders with the same destination can therefore be filled at the same time.

### 4.2 Priorities

Three classes, highest first:

1. **Interactive**: `fetchToCache` and `uploadEditedFile`. The user is waiting for a preview, an editor or a save.
2. **User**: copy, move, delete, trash, rename, make directory, create file, create symbolic link, set attributes.
3. **Sync**: `syncExecution`.

The scheduler always picks the runnable item of the highest class; within a class the job with the lowest `queuePosition`; within a job the item with the lowest `id`. The four ordinary global slots are shared by all classes; the fifth is used only by the interactive class. If an interactive item finds no free transfer slot on its connection, the scheduler pauses the most recently started lower-class item on that connection, provided that item can resume (section 7); the paused item returns to `pending` and continues when a slot is free. If no running item can resume, the interactive item waits. The slot that becomes free is kept for the interactive item. An item that needs a slot on two full connections stops a run on both or on none. No run is stopped while a connection is over a limit that was lowered, because one stop would not free a slot.

### 4.3 Small-file batching

A **small file** is a file of at most 256 KiB (one chunk). A file or link to delete counts as one of 0 bytes, whatever its size. Consecutive small-file items of one job with the same source and destination file systems are grouped into a **batch** of at most 64 items or 16 MiB, whichever comes first. A batch takes one slot, runs its items one after another on one session without returning to the scheduler, and saves the end of its items in one transaction. The temporary name is still journalled for each item before its file is created, because otherwise the engine could not tell its own leftover from a foreign file. Each item still has its own state, conflict check and error. Batching exists because for small files the cost is round trips and scheduling, not bytes ([research/ssh.md](research/ssh.md) section 10, item 7).

Where `bulkRemove` is true, consecutive deletes of files and links form one run of at most 1,000 items with no byte limit (section 6.6). A stop before the call leaves all of them to do.

### 4.4 Speed limit

One global limit in bytes per second, default off, part of `EngineSettings` (section 23.1). It is a token bucket (capacity one second of tokens) consulted before each chunk write and shared by all running items. Server-side copies and local-to-local copies are exempt.

## 5. Pause, resume, cancel

| Command | Effect on running items | Effect on partial data | Afterwards |
|---|---|---|---|
| Pause job | Each stops at the next chunk boundary, within 1 s. The sink is ended with `abort()`, which leaves resumable state where the backend can. If the item does not react within 1 s, its task is cancelled; its partial data is kept all the same. | Kept. | Items `paused`, job `paused`. Slots are released. |
| Resume job | n/a | Validated and continued under the rules of section 7. | Job `queued`, items `pending`. Items that failed with `insufficientSpace` or `quotaExceeded`, and the children that failed with their directory, become `pending` too, with `attempts` 0, whatever the reason of the pause was. |
| Cancel job | Stopped within 1 s through task cancellation (architecture section 9). | Deleted: temporary files are removed and S3 multipart uploads that the item started are aborted, best effort. | Items that were already `done` stay done; nothing is rolled back. Job `cancelled`. |
| Pause All, Resume All | The same for every job that is not terminal. | | |
| Remove terminal jobs from the queue (`removeJobs([JobID])`): one job, or all of them with Clear Completed | n/a | Partial data of its failed items is deleted, best effort. | Jobs and items leave the journal. A job that is not terminal is not removed; it must be cancelled first. |

Pausing a single item is not offered in v1; the unit of pause is the job. A local-to-local copy that is paused blocks inside the `copyfile` progress callback and continues from the same byte ([local-files.md](local-files.md) section 5.2). While it blocks, it gives its global slot to others and takes one again when the job is resumed. Only an item whose source and destination are both local can block like this; an item with a connection always ends its run when it is paused.

A job in `needsDecision` can be paused and cancelled like any other. Cancelling answers all its open conflicts with "stop".

**Clean-up after a cancel.** The task of a cancelled item only stops. The queue then deletes the partial data, for items with and without a run, one after the other per job, over the browse session and without a slot. A resumable upload for the final name is dropped only by the id that the journal has of it (`uploadID`), and only where `sinkPublishesAtomically` and `resumeWrite` are both true: elsewhere, opening the final name would empty the file that has it. Without an id nothing is dropped. The destination stays claimed until that has returned. Without a connection the clean-up waits; after any other error it gives up with a warning in the log and frees the destination. When the queue ends in order, the clean-up of the current item is finished and the others stay owed; `removeJobs` then keeps the job. The request `removeJobs` for a job that is still being cleaned up is answered when that has ended and the job is gone. If the clean-up waits for a connection, the answer does not wait and the job stays.

The renames that publish a copy run in a task that a cancel does not reach, because between the two renames of a replacement the final name is empty (section 6.3). A cancelled task can therefore return after more than 1 s.

### 5.1 Prepared transfers and saved lists

The user can collect transfers to any number of folders and start them together. This is a matter of the app alone: the engine does not know prepared transfers, and nothing is copied, reserved or locked before Go.

- **Entry.** An operation (copy or move), one source `Location` and one destination folder `Location`. Adding the same entry again changes nothing. A folder is one entry; what it contains is read when the job runs.
- **Go.** `AppCore` first asks `stat` for each source. Entries whose source is missing, or whose connection was deleted or is not connected, stay in the section with the reason; nothing is asked about a folder on a server that is not connected, because the engine would connect for it. The others are submitted as one `JobSpec` per operation and destination folder, with the chosen conflict policy. An entry leaves the section when the engine has accepted its job; if `submit` fails, it stays. From then on they are ordinary jobs. A second Go does nothing while the first is under way.
- **A move** between two volumes, two servers, or the Mac and a server stays too, as long as such moves are refused (the limit of Move to Other Pane), and so does a move to a folder that does not exist. Any other problem the engine finds, and the row of the job says it.
- **Entries that get into each other's way** do not all start, because the jobs run at the same time. The others stay with a reason, and can start with the next Go. The case and the form of the letters do not matter for this.
  - A move waits while another entry copies the same item, something in it or a folder that it is in, or puts something into it. Of two moves of one item, the first starts.
  - With "Replace" and "Replace if newer" nobody is asked. So two entries with one name for the same folder both stay, until the user removes one or makes another choice. An entry waits if it would replace what another one still has to read, or if it goes into a folder that another one brings.
- **The choice "If a file exists"** is for one list: it is Ask again when the section is empty.
- **Limits.** Two paths to one folder, for example through a symbolic link, count as two folders. Go starts nothing until every entry has been checked, so one volume that does not answer holds all of them up. After Go the app does not wait for a copy before it lets a second Go move the same file. If the connection to the engine is lost before the reply to `submit`, the entry stays although the engine may have the job; the same is true of Copy to Other Pane.
- **Undo.** The jobs are submitted for the window in which the user pressed Go, like those of the other commands. Each move is then a step that can be undone there (section 17), one for each destination folder; copies leave no step. Without this, the same move could be undone after F6 and not after Go.
- **Current contents.** An entry refers to a file, it does not contain it. Go transfers the file as it is at that moment.
- **Saved list.** A name, a conflict policy and entries. Opening a list adds its entries to the Prepared section for review and applies its policy, which then counts for everything in the section; the list itself stays and can be opened again, so files that are updated often can be sent again with "Replace" or "Replace if newer". Saving under an existing name asks before it replaces that list. A saved list holds copies only: Save as List… is disabled, with a reason, while a move is prepared, because its sources would be gone the next time. It is disabled too while the file could not be read, because the list would not be kept. Names are compared without regard to case, and a list can be renamed or, after a question, deleted. No list is opened or saved while Go is under way.
- **Storage.** The prepared entries and the saved lists are in `Store/transfer-lists.json` (architecture section 8), so they survive quitting. They hold `Location`s and names only, never credentials, and do not sync with iCloud in v1. `TransferListStore` is the only owner of the file. A damaged file gets the name "transfer-lists damaged.json" (or with a number) before a new one is written, and a banner in the transfer panel says so. A file of a newer version is left alone, and nothing is saved then.
- **Not in v1.** Starting at a set time, starting a list without the Prepared section, and folder comparison (that is folder sync, section 18).

## 6. Data path

### 6.1 Streaming

Both ends of every transfer are in the engine (architecture section 2, rule 1). Bytes never cross XPC.

For an item that needs bytes moved, the engine opens a `ByteSource` on the source and a `ByteSink` on the destination and copies in a loop: read up to one chunk, write it, repeat. The chunk is 256 KiB by default; a backend may ask for another size (architecture section 9), for which the contract has no field yet (architecture section 4.3). There is exactly one chunk in flight per item: the next `read` is not issued until `write` has returned, which is the back-pressure. Buffering and pipelining inside a backend (for example 64 outstanding SFTP requests of 32 KiB, [research/ssh.md](research/ssh.md) section 10) are the backend's business and must themselves be bounded. Spike S4 showed that this loop over our SFTP codec keeps up with `/usr/bin/sftp` at 80 ms of latency; without latency the engine is slower for small files (section 21, P3). The SFTP backend asks for a chunk equal to its request size ([protocols.md](protocols.md) section 4.2).

Remote-to-remote items stream through the Mac in the same loop. Server-to-server transfer (FXP) is not used in v1.

**Free-space check.** Before 64 MiB or more are streamed (a whole file, or what a resumed copy still misses), and where the destination's `Capabilities.freeSpace` is true, the engine calls `freeSpace`. If less than that is free, the item fails with `insufficientSpace` without writing anything (section 8 then pauses the job). Smaller files are not checked; they fail when the write fails. A copy with `copyWithinFileSystem` is not checked either: it may be a clone that needs no space, and the engine cannot tell. The backend then fails with `insufficientSpace` and removes its unfinished file.

### 6.2 Same-file-system copies

When source and destination are on the same file system and its `copyWithinFileSystem` capability is true, the engine calls `copyWithinFileSystem` instead of streaming: an APFS clone or `copyfile` locally, `CopyObject` on S3, `COPY` on WebDAV. The item is marked `wasServerSide`. Where section 6.3 uses a temporary name for the destination, `copyWithinFileSystem` is called with the temporary name as its target and the commit step of 6.3 follows, so a same-file-system copy never appears under its final name half-written either; where `sinkPublishesAtomically` is true the target is the final name. There the step `published`, and that the server copies, are saved before the call, because its answer can be lost; section 14.3 says how the next run finds out. If an existing object is to be replaced there, the engine streams, because the contract does not say what `copyWithinFileSystem` does with an existing target. If the call throws `unsupported`, the engine falls back to streaming for that item, with the step back at `none` before that. Within one connection that does one operation at a time (`maxConcurrentOperations` 1: FTP, SCP) streaming needs a second session, which the run opens beside its first one (section 4.1). The engine passes the `progress` closure of `copyWithinFileSystem` (architecture section 4.3); a backend that copies for a long time inside one call (a local cross-volume `copyfile`, an S3 multipart copy of an object over 5 GB) reports `bytesDone` through it, and the engine turns those reports into the item's `bytesDone` and into `jobProgress` events. A backend whose copy is instantaneous (a clone, a single `CopyObject`, WebDAV `COPY`) may never call it; the item's bytes then count as done when the call returns (section 12). Cancellation and pause reach the call through task cancellation and, for the local case, through the `copyfile` progress callback (section 5).

### 6.3 Temporary name, then rename

A destination file must never look complete while it is not. The rule depends on the destination backend:

| Destination | How an incomplete file is kept apart | Commit |
|---|---|---|
| `atomicRename` is true (local, SFTP with `posix-rename`) | Data is written to `.<name>.cfmpart` in the destination directory. | After verification: `rename(temp, final, overwrite: true)`. An existing destination is replaced atomically. |
| `atomicRename` is false but rename exists (FTP, WebDAV, SFTP without `posix-rename`, SCP limited mode) | Same temporary name. | If the final name is free: rename. If it exists and is to be replaced: rename the existing file to `.<name>.cfmold`, rename the temporary file to the final name, remove `.cfmold`. If the second rename fails, the first is undone. The item's `step` is `replacing` during this sequence so recovery can finish or undo it. |
| `Capabilities.sinkPublishesAtomically` is true: the backend publishes an object only when the sink finishes (S3) | No temporary name. The parts of the multipart upload are the partial file; a single `PUT` is all-or-nothing. | `finish()` on the sink. |
| Temporary names are not possible | See "Direct mode" below. | |

Details:

- If `.<name>.cfmpart` would exceed 255 bytes, the temporary name is `.cfm-<16 hex digits of a hash of the name>.cfmpart`.
- The temporary file is what resume continues (section 7). A run that may not continue it removes it first and starts from zero. Where the sink publishes on finish and can resume, the upload that the item itself started takes its place. `isDirectPartial` is saved before the sink is opened, and the id of the upload (`uploadID`) as soon as the sink has one, before the next byte is written. Only the upload with that id is ever continued or dropped. One of somebody else for the same name is not looked for, asked about or changed. If the engine dies between the opening and the save of the id, an upload that nobody owns stays on the server.
- A resumed upload that replaces nothing looks for the final name again before `finish`, because `.resume`, unlike `.create`, does not refuse an existing one.
- A leftover temporary file that belongs to no journalled item is never deleted or reused silently. The engine looks for a foreign `.cfmpart` before it records the temporary name, and for a foreign `.cfmold` before `step` becomes `replacing`. Either raises the `partialExists` conflict (section 9.2), under every policy. An item that is skipped or gets another name under section 9.1 is not asked about them. If both the partial file and the final name need an answer, the partial file is asked about first.
- If the call that creates the temporary file ends with `connectionLost`, `timedOut` or `cancelled`, the server may have made the file all the same. The item keeps the temporary name then, and its source snapshot is replaced by a value that matches no version, until the item starts over. So long the file counts as its own only if its size is 0, because it has written nothing: the next run replaces an empty file without a question, and a cancel removes it. If there is none, the item forgets the name, and directly before the removal it looks again. A file with content, or without a known size, can be that of another Mac, which uses the same name for the same file. It raises `partialExists`, and a cancel leaves it. After any other error the name is forgotten. Two limits: if the engine ends during the create itself, the journal still has the snapshot of the source, so the file counts as the item's own; and a copy that the server makes itself writes its content in the same call, so one whose answer is lost is asked about.
- `replacing` is settled from the names that exist. `.cfmold` without the final name: the old file is put back and the copy goes on under the rules of section 7, so that a complete temporary file is only published. The final name without the temporary file: the new file is published, and `.cfmold` is removed. If a move finds neither, the final name can still have the old file, so the content is compared with the source first. If the item is marked (section 7.2) and the destination is this Mac, the content is always compared; if it differs, the old file is put back. A cancel puts it back without comparing. All three: the item fails with `alreadyExists` and nothing is removed. If the new file is not published, `step` `none` is saved before the temporary file is removed.
- If one of the renames of a replacement is interrupted or ends with `protocolViolation`, or cannot be undone, `step` stays `replacing`, because the server may have done it. A `.cfmold` that cannot be removed gives the warning `replacedFileNotRemoved`.
- A symbolic link gets a temporary name only when it replaces something. Where `sinkPublishesAtomically` is true, a link neither replaces nor is replaced, because truncating would write through it.
- A move never replaces its own source. Before the temporary file is published over an existing one, the engine looks for the temporary name in the source folder. If it is there, both sides are one folder (two connections, two mount points or a symbolic link), and the item is skipped with the warning `sameFile`. A partial file of an earlier run that already shows in the source folder proves nothing, so the item then starts over. Keep both on a move is checked too: if name, kind, size and date allow the existing file to be the source, a marker (section 3) that is made in the destination folder is looked for in the source folder. Where `sinkPublishesAtomically` is true there is no temporary name, so the move is refused before anything is written if the existing file has the size of the source and a date that can be the same: within one step of the coarser precision, or unknown, or with an unknown time zone. A source of unknown size is refused too.
- Downloads to a local folder use the same rule, so Finder never shows a half-written file under its real name.
- The engine chooses the row of the table from the destination's capabilities, never from the backend type: `sinkPublishesAtomically` is checked first, then `atomicRename` (architecture section 4.4).

**Direct mode** (not built yet, `M3-T28`). Some servers forbid renaming or forbid names that begin with a dot (upload-only FTP drop boxes, for example). When creating the temporary file fails with `permissionDenied` or `nameInvalid`, or the final rename fails with `permissionDenied` or `unsupported`, the item fails with a message that says so and the UI offers "Retry writing directly". Accepting sets the per-connection option "Write directly to the final name" (default off). In direct mode the engine writes to the final name, the journal marks the item as a direct partial, an existing destination is overwritten from the first byte, and on cancel or on a failure that cannot resume the incomplete file is deleted. The engine never switches to direct mode by itself, because direct mode gives up the guarantee of this section. On some servers the old file is lost before the new one is accepted: a WebDAV `PUT` that is refused as too large can leave it empty (spike S11).

### 6.4 Destination directories

A directory item creates the destination directory with `createDirectory`. If it already exists as a directory, that is a merge (section 9.4); an existing file or link in its place is a `typeMismatch` (section 9.2). An item whose source and destination are the same location is skipped with the warning `sameFile`, so a folder is never merged with itself; only a copy with the policy `keepBoth` gets a new name instead. Parents of the job's destination directory are not created; a missing destination directory fails the job's top-level items with `notFound`.

**Pre-flight check.** There is no per-directory writability hint in the contract (architecture section 4.4), so the app validates a drop or paste from `Capabilities` only. Each item that creates or trashes something asks `capabilities(at:)` of its destination directory (for a `trash`, of the folder that holds the target, because a link would answer for what it points to) before it acts, and fails with `VFSError.readOnly` when `readOnly` is true for what it would create, or with `VFSError.unsupported` when it is a `trash` and `trash` is false, or a symbolic link and `symlinks` is false. A rename is not checked: it moves no bytes, the backend refuses it, and the copy that it falls back to is checked. The root of an S3 connection, where creating an entry would mean creating a bucket, is `readOnly`; a merge into a bucket that exists still goes on, and nothing is made or removed in the root. Where a backend cannot create an entry for another reason, the engine learns it from the call: the creating call (`createDirectory`, `openWrite`, `copyWithinFileSystem` or `createSymlink`) throws `unsupported` before sending or accepting any data ([protocols.md](protocols.md) section 7.3). The items of a job start side by side, so each top-level item is refused by its own check or call. The content of a refused folder is not attempted, and a job whose items are all refused ends `failed`.

### 6.5 Move

1. Source and destination on the same file system: one `rename(from, to, overwrite: false)` per top-level source after the conflict check. A directory moves as a whole, without expansion, unless it merges into an existing directory; then it is expanded and its children are renamed one by one. The first rename never overwrites. If the name is taken, section 9 decides: Replace uses a rename that overwrites where `atomicRename` is true, and otherwise the exchange through `.cfmold`. Before a file replaces a folder, the engine finds out whether a rename between the two directories is possible, by renaming an empty marker folder (section 3), because macOS reports an existing name before it reports another volume. If it is not possible, the file is copied, and the folder goes only after the copy is complete.
2. If the backend reports that a rename is impossible between these two paths (a local move across volumes, [local-files.md](local-files.md) section 5.4, or an SFTP server that refuses it between two folders, [protocols.md](protocols.md) section 4.3), or the file systems differ: **copy, verify, delete**. Of the errors of a rename, only `unsupported` leads to this. The item is copied as in sections 6.1 to 6.3, verified at level `size` or higher even if the job asked for `none`, its `step` becomes `copied`, and only then is the source removed. A source file or link is removed only if its size and date are unchanged and the copy has the same kind, the right size and, for a link, the same target. Source directories are removed after all their children, only if every child succeeded and only if they are still directories; if that took the destination folder too, it is created again. If both sides turn out to be one folder, each file whose name exists there is skipped with `sameFile`, or fails with `alreadyExists` where `sinkPublishesAtomically` is true, and stays, and so do the folders that hold them (section 6.3). A top-level folder that merges into itself in this way is found out before its first child moves, with a marker (section 3), and is skipped with `sameFile`. If the marker cannot be made, that is not known, and the folder merges.
3. If removing the source fails, the item is `failed` with the reason "copied, but the original could not be removed" and the warning `sourceNotRemoved`; the destination is kept. The same holds if the source has changed. If the copy is gone or is another file by then, or the source has changed, `step` goes back to `none` and an earlier decision of the user is dropped: both files stay, and the next Retry copies anew and asks again.

### 6.6 Delete and trash

- `delete` is permanent. The engine expands the tree, removes files and symbolic links with `remove`, and removes each directory after its children. Each removal says whether it means a file or a folder (`remove(_:isDirectory:)`), because in S3 an object and a folder can have one name. A directory that cannot go itself although its content can, because its parent is `readOnly` and it is not (a bucket), is refused with `readOnly` before it is listed; the same holds for the source of a move. A symbolic link is removed itself; its target is never touched. Where the file system's `Capabilities.bulkRemove` is true (S3 in v1), the engine still expands the tree into items, but removes the files and symbolic links of one job with `removeMany`, in calls of at most 1,000 paths, instead of one `remove` each. A path that `removeMany` returns with an error makes its item `failed` with that `VFSError`; every other path of the call is `done`. If the whole call throws, the retry policy of section 8 applies to all items of the call. `notFound` counts as done for `delete` and for each path of `removeMany`, because an interrupted call may already have removed it. Directories are still removed one by one after their children.
- `trash` exists only where `Capabilities.trash` is true for the target's path, which in v1 means local volumes that have a Trash. It is one `trash` call per target, with no expansion. `trash` returns the item's path in the Trash when the system reports it (architecture section 4.3); the engine stores it in the item's `resultPath`, for undo. When `trash` returns nil the item is still `done`, but it cannot be undone (section 17). Whether Finder's "Put Back" works for items the engine trashed is **[unverified]**; its records are written (spike S5).
- The UI confirms every remote delete and every permanent local delete before it submits the job; the engine does not ask again.

### 6.7 Single-entry mutations

New empty files, new symbolic links and attribute changes are jobs like any other (architecture section 4.4), so they are journalled, reported through the same events and retried under section 8. They are small: each item is one backend call, takes a global slot and uses the connection's browse session instead of a transfer session. The engine makes these items from the spec at `submit`; an impossible new name is refused with `nameInvalid`, and no job is created.

- **`createFile`**: `openWrite(path, options)` with mode `.create` and `expectedSize` 0, then `finish()`. No temporary name is used, because an empty file is complete as soon as it exists. An existing name fails with `alreadyExists`; the conflict policy is not consulted. On servers that ignore the condition the backend looks first ([protocols.md](protocols.md) section 8.3), which leaves a short window.
- **`createSymlink`**: `createSymlink(at:target:)` once per `SymlinkSpec`. The target text is stored as given. An existing name fails with `alreadyExists`.
- **`setAttributes`**: `setAttributes(path, changes)` once per target, with only the non-nil fields of `AttributeChanges` applied (architecture section 4.3). A backend that cannot set a field throws `unsupported` naming it, and the item fails with that error; fields the UI offers are limited by `Capabilities` beforehand ([ui.md](ui.md) section 9.8). On the local file system the engine first records the old values in `previousAttributes`: modified, created, permissions, owner and group, only for the fields that change, read from the link itself if the target is one. `locked` and `tags` cannot be recorded yet, because `Entry` does not hold them. The local meaning of each field (mode bits, locked flag, tags, dates) is in [local-files.md](local-files.md) sections 6 and 7.
- A single rename is a `renameBatch` with one pair (section 20). A new folder is `makeDirectory`.

## 7. Resume

An interrupted item can continue from the middle only if the backend can read from an offset (when it is the source) and write from an offset (when it is the destination).

### 7.1 Per backend

| Backend | As source: read from offset | As destination: continue writing | Notes |
|---|---|---|---|
| Local | Yes | Yes, appends to `.cfmpart` | A local-to-local copy made with `copyfile` restarts from zero after a crash or quit; a pause does not restart it. |
| SFTP | Yes | Yes, opens without truncation and writes at the offset | |
| SCP (limited mode) | No | No | The `scp -f`/`-t` protocol has no offset. Always restarts. |
| FTP, FTPS | Yes if the server advertises `REST STREAM` | Yes with `REST` + `STOR`, or `APPE` where `REST STOR` is refused; the remote size is read with `SIZE` first | Binary type only. Source: RFC 3659, RFC 959. |
| S3 | Yes (`Range` on `GetObject`) | Yes for multipart uploads: `ListParts`, skip parts already stored. A single `PUT` restarts. | Multipart resume gave an identical 2 GiB object on SeaweedFS (spike S10), and an upload that was broken off went on at AWS and B2; R2 is not tested. An object stored with a content coding may have to be read again from the start ([protocols.md](protocols.md) section 7.3). |
| WebDAV | Yes if the server answers `Range` requests with 206 | No. The baseline is to restart the `PUT`. | Server-specific upload resume (Apache `Content-Range`, SabreDAV `PATCH`, Nextcloud chunking) exists but is not relied on in v1. |
| Archive | Yes for zip members; for compressed tar streams the backend must decompress from the start | n/a (read-only) | |

The engine does not look at the backend type. It reads `Capabilities.resumeRead` of the source and `Capabilities.resumeWrite` of the destination; a backend sets them per connection after probing the server. If either is false the item restarts from zero and the existing partial data is discarded first. An item that is copied with `copyWithinFileSystem` (section 6.2) also restarts from zero.

### 7.2 Validation before resuming

Partial data is deleted or continued only while it is the item's own. A failed item, or a cancelled one whose clean-up still waits without a claim, forgets its temporary name, its `step` and its earlier decision as soon as another item claims the same destination, one above it or one below it. This also holds for a failed item without partial data whose decision was `replace`, `replaceIfNewer`, `replaceFolder`, `startOver` or `resume`. The next run then judges what it finds as a conflict. If this cannot be saved, the queue halts. A file that a program outside the queue puts under the temporary name cannot be told apart, unless its kind or length rules it out.

A partial file is continued only if all of these hold:

1. The journal has an item for this source and destination with a recorded `sourceSnapshot` and `tempName`. For an upload, `isDirectPartial` and `uploadID` take the place of `tempName`.
2. A new `stat` of the source equals the snapshot: the same size and exactly the same modification time. The tolerance of section 9.7 does not apply: both snapshots describe one file at one source, and a tolerance could mix two versions. A size or time that is not known counts as changed. Where both snapshots carry an ETag, the ETags are equal too.
3. The partial data exists, is not empty and is not larger than the source.
4. The resume offset is exactly the size of the partial data; `WriteOptions.mode` is `.resume(at:)` with that size. It is not compared with `bytesDone`: a chunk can be written in part, a server can hold less than it was sent, and after a crash the journal knows less than there is. An SFTP upload that is stopped has handed the sink up to a window of data more than the server has; that part is sent again, and the progress starts from the size of the partial data. That there is no gap before that length is a promise of the backend (`ByteSink` in architecture section 4.3). A backend that cannot keep it for a file refuses `.resume(at:)` with `unsupported(operation: "resume")`, and the item starts from zero in the same run without using up an attempt ([protocols.md](protocols.md) section 4.3). One exception is the mark `distrustsPartialData`; marked data is never continued. It is set when the journal is opened after an unclean end. If the Mac has restarted since `meta.last_opened_at`, or its boot time is not known, every unfinished or failed item is marked, and every cancelled one whose replacement was interrupted (`step` = `replacing`), because after a power loss neither the tail of a file nor the last rows of the journal need have reached the disk. Otherwise only remote items are marked that were writing a temporary file, or at the end of a file with its final name (`continuing`): what the engine wrote to a local file is there, but a server can lack a part in the middle. A sink can also set it, through `ByteSink.leavesGap` after `abort`, and so does a failed verification of a file that was continued. A local sink that has tried to write brings the file to the disk in `abort`, before it closes it, so that an orderly quit can be trusted also if the power fails shortly afterwards. It uses `F_FULLFSYNC` (`fsync` only hands the data to the drive, and `F_BARRIERFSYNC` only orders the writes of one drive, while the journal can be on another). If that fails, for whatever reason, it uses `fsync`, because SMB, exFAT and FUSE volumes answer differently; the data can then still be in the cache of the drive. It sets the mark only if `fsync` fails too. The mark stays in the journal, also over orderly quits, until the data is gone or proved. The offset that a server states for an upload is what it has acknowledged, and is still trusted. A published file is compared by content only if it is marked and on this Mac, because a server has answered `finish`. A marked item is never offered Resume, and does not go on under the policy `resume`.

Where `stat` cannot show the partial data (S3, whose partial file is the stored parts of a multipart upload), the engine calls `resumableWriteOffset(path, uploadID:)` on the destination with the id from the journal (architecture section 4.3). Without an id there is nothing to continue. The value it returns takes the place of "the size of the partial data" in checks 3 and 4; nil means there is nothing to continue and the item restarts from zero. This is the way whenever the destination's `sinkPublishesAtomically` and `resumeWrite` are both true; otherwise the engine uses `stat` of the temporary file.

Before a resumed copy is finished, the engine calls `stat` on the source again. If it no longer equals the snapshot, the item fails with `sourceChanged`, nothing is published, and the next run starts from zero. If the number of bytes is not the size of the source, the item drops its own partial data and fails, because the next run would otherwise fail in the same way. The size of a resumed temporary file is also checked before it is published.

If check 2 fails the source changed: the partial data is discarded and the item restarts, or, when the policy is `ask`, the Resume sheet of the design spec (section 12.4) is shown with Resume unavailable. Where the destination cannot resume, or the server copies the file itself, there is nothing to choose and the item restarts without a question. If check 1 fails (a `.cfmpart` file with no journal record) the conflict `partialExists` is raised; Resume is then offered only when check 3 holds, both sides can resume, the item is not a move (which would remove the only file that is known to be whole), the partial file is open to nobody who could not read a new file ([security.md](security.md) section 4.3), and it was last modified after the source was: "newer" under section 9.7, so not within its tolerance and not if a date is missing or unclear. A foreign upload never raises it (section 6.3).

"Resume interrupted transfers automatically" is on by default. When it is off, an item that could resume raises `partialExists` after a lost connection, after any other failure, and in a job that was loaded from the journal, where the reason of the stop is not known. It goes on without a question when the queue itself stopped it: after a pause, because the user's Resume is already the answer, and after it gave up its slot to an interactive transfer. The queue keeps that reason in memory only. A run that ends before the item got to its partial data changes nothing: the reason of the stop before it still counts. A changed source follows the policy in all these cases. A change of the setting counts from the next start of an item.

While a question about the item's own partial data is open, the data stays and the destination stays claimed. The question says in `canResume` whether `resume` is accepted; `resolveConflict` refuses it otherwise, and "Apply to all" with `resume` leaves the items that cannot go on asking. "Apply to all" about partial data never counts for a question about an old file (section 9.3). The checks are made again when the answer has come. An answer is for one interruption and for one name (Start Over for the partial data does not allow the item to delete a `.cfmold` file that is found later): the next interruption asks again, and an answer about a file that is gone by then, or about the temporary file of a name that keep both has changed, is dropped. What a run has written itself is not asked about in that run. A partial file of somebody else that the item was told to resume becomes its own only when it has been opened. Until then the journal has only the answer, and no failure, skip or cancel deletes the file. If the server refuses to go on in it, the item asks again, without Resume. Skip deletes the item's own partial data, but never a file of somebody else. An item can have two answers at once, one about the partial data and one about what has the final name; neither takes the other away.

## 8. Retry policy

| `VFSError` | Class | Engine reaction |
|---|---|---|
| `connectionLost`, `timedOut`, `serverBusy` | Retryable (`isRetryable`) | Retry with back-off, below. |
| `insufficientSpace`, `quotaExceeded` | Not retryable | The item fails and the job is paused with reason `destinationFull`, in one write; a job that the user has paused keeps its reason. The item's partial data is deleted, because it would keep the disk full, except in the middle of a replacement that is not atomic. Resuming the job retries the item from zero. |
| `authenticationFailed`, `hostKeyRejected`, `certificateRejected`, `hostNotFound`, `connectionRefused` | Connection-level | While the connection is not connected, the item goes to `waitingForConnection`. The pool and the app resolve the connection (for `hostNotFound` and `connectionRefused` through the pool's reconnect back-off, [protocols.md](protocols.md)); no attempt is consumed. While the connection is reported as connected, such an error is retried with back-off like a retryable one, and the item fails after its last attempt. An `authenticationFailed` of a member of an archive fails the item at once: the user has been asked for the password three times already. |
| `cancelled` | n/a | The item becomes `cancelled`, or `paused` if the cause was a pause. |
| Everything else (`notFound`, `permissionDenied`, `alreadyExists`, `nameInvalid`, `readOnly`, `unsupported`, `protocolViolation`, `other`, …) | Not retryable | The item fails at once. |

Numbers:

- **Attempts**: at most 5 per item, counting the first. An attempt counts when it fails; a stop never counts.
- **Back-off** before attempt *n* (n = 2 to 5): 1 s × 2^(n−2), that is 1 s, 2 s, 4 s and 8 s, each multiplied by a random factor between 0.75 and 1.25. The cap is 30 s (reached only if the number of attempts is raised in a later version).
- **A stated wait**: a `serverBusy` that carries the time after which the server wants to be asked again (`Retry-After`, protocols.md sections 7.5 and 8.4) adds that time to the back-off. So the server is never asked early, the random factor cannot shorten its time, and the items that it refused together come back spread out. Of a longer time only 300 s count (`VFSError.maxRetryAfter`, a decision of ours): a server must not hold an item for hours, and after the last attempt the user sees the reason. The same holds for a listing. It keeps waiting over a pause, as the items do. The item can be paused and cancelled at any moment of the wait.
- **Counter reset**: when an attempt moved at least 8 MiB of new bytes before failing, `attempts` is set back to 1. A long transfer over an unreliable link therefore keeps going as long as it makes progress. New bytes are those beyond the furthest point that an earlier attempt reached; that point is kept in memory only.
- **Stall watchdog**: an item that has moved no byte for 120 s is cancelled by the engine and treated as `timedOut`. It watches the reading and writing of chunks, including a read-back. A hold, the speed limit, a copy made by the file system, a checksum, finishing, publishing and a write into an upload in parts (`sinkPublishesAtomically` and `resumeWrite`), which returns only when a whole part is sent, are not watched; they rely on the timeouts of the backends. Per-protocol timeouts shorter than this are in [protocols.md](protocols.md).
- **Resume on retry**: a retry continues from the partial data under the rules of section 7; otherwise it restarts from zero.

Interplay with the pool. The pool owns reconnection and its own back-off (architecture section 6). The engine only observes the connection state:

- While a connection is `reconnecting` or `disconnected`, items that need it wait in `waitingForConnection` and release their slots. Waiting does not consume attempts and has no time limit, but an attempt that had its session and ended with `connectionLost`, `timedOut` or `serverBusy` has used one, also when the connection is gone by then. An item whose session could not be opened has used one only if the connection is reported as connected when the queue judges the result; the UI shows "Waiting for connection".
- When the state returns to `connected`, the items go back to `pending`. An item that had failed with `connectionLost` has used one attempt and waits its back-off delay first.
- The engine never opens or re-authenticates connections itself.

## 9. Conflict resolution

### 9.1 Policies

A **conflict** is found when an item is about to start and its destination name is already taken. The job's `conflictPolicy` decides what happens:

| Policy | File onto existing file | UI name |
|---|---|---|
| `ask` (default) | The item enters `needsDecision`; the engine emits `conflictRaised`; the app answers with `resolveConflict`. | Ask |
| `skip` | The item is `skipped`. | Skip |
| `overwrite` | The destination is replaced (section 6.3). | Replace |
| `overwriteIfNewer` | Replaced only if the source is newer under section 9.7; otherwise skipped. | Replace if newer |
| `keepBoth` | The incoming item gets a new name. | Keep both |
| `resume` | If the existing destination is smaller than the source and the backends can resume, the transfer continues at the end of the existing file; otherwise as `ask`. It writes to the final name, and nothing removes the file: an interrupted or cancelled item leaves it longer, and the next run goes on at its new end unless the source has changed or another item has claimed the name since. The step `continuing` in the journal says that the item has written there, and keeps the name claimed while it waits for a decision. It asks for a link, for a move (which would remove the only file that is known to be whole), where the sink publishes on finish, and for a file that another item of the same job can have written. That the file is the beginning of the source is not checked, except with the verification `checksum` or `readBack`. Not a job default in the settings. | Resume |

A decision for one conflict is one of: skip, replace, replace if newer, keep both, merge, replace folder, resume, start over, stop. "Stop" cancels the job. On the wire these are the cases of `ConflictDecision`. For `remoteChanged`, Overwrite is sent as `replace` and Discard Mine as `skip`. `replaceIfNewer` is a valid decision, but no sheet of section 9.2 offers it.

**Keep both** names the incoming item `name 2.ext`, then `name 3.ext`, up to 9,999. The extension is the text after the last dot, except that `.tar.gz`, `.tar.bz2`, `.tar.xz` and `.tar.zst` count as one extension. The chosen name is recorded in `resultPath`. A name that would exceed 255 bytes loses the end of the part before the number.

A decision of the user is for what has the name. As soon as the engine finds the name free, or has removed what was to be given up, the decision is used up: what appears there later is a conflict again. It is also used up when the copy that it allowed was published and is no longer there or is another file, and when another item has written where this one had partial data. A choice for all conflicts of a kind and the overwrite policies go on counting. The journal does not keep the entries of a question, so an answer also covers a file that took the place of the shown one before the engine looked again.

While items wait for a decision the rest of the job and the rest of the queue continue. Open decisions are stored in the journal and are raised again after an engine restart or an app relaunch.

### 9.2 Conflict kinds

| Kind | When | Choices offered |
|---|---|---|
| `fileExists` | File or symbolic link onto an existing file or symbolic link | Skip, Keep Both, Replace, Stop |
| `directoryExists` | Directory onto an existing directory | Skip, Keep Both, Merge (default), Replace Folder, Stop |
| `typeMismatch` | File onto a directory, or directory onto a file or symbolic link | Skip, Keep Both, Replace, Stop. Never decided by `overwrite` or `overwriteIfNewer`; under those policies the item is asked about. |
| `caseCollision` | Section 9.5 | Skip, Keep Both, Stop |
| `partialExists` | Section 7.2 | Skip, Start Over, Resume (when valid) |
| `remoteChanged` | Remote editing, section 19 | Overwrite (`replace`), Discard Mine (`skip`) |

Replace is refused with "The folder to be replaced contains the original" (`replacedHoldsSource`) if the folder holds a source of the job, as far as the engine can see it: on the same file system, or through the connection of the item's source. It is also refused with "Another transfer is writing to the folder to be replaced" (`replacedIsInUse`) while an item of any job that has started writes to the folder or below it on the same connection; the item fails and the folder stays. That both sides are one file is not known when the question is asked; the item is then skipped with the warning `sameFile` after the answer.

### 9.3 Apply to all

"Apply to all further conflicts of this kind" stores the choice in the job's `rememberedChoices` for that conflict kind. It applies to the rest of that job only, never to other jobs and never to another kind: an answer given for files does not decide folders or type mismatches. `stop` is never remembered. A question about an old file (the `.cfmold` name that a replaced file gets for a moment) stands for itself: its answer is not remembered and answers that item only, and a remembered choice about partial data neither answers it while it is open nor decides it later. A question can be on its way to the app when the engine gets such an answer. So each question carries the remembered choice that the engine had when it asked, and `jobStateChanged` carries the remembered choices: the app takes away an open question that a choice of a later event accepts and that was asked without that choice.

### 9.4 How directories merge

- **Merge** keeps the destination directory and everything in it, and applies the job's policy to each child. A child that exists on both sides is itself a conflict; a child that exists only in the destination is left alone.
- With policy `ask`, the question is asked once for each top-level directory that already exists. Directories below a merged directory merge without a further question.
- With `skip`, the whole source subtree is skipped. With `overwrite` and `overwriteIfNewer`, directories merge and the policy applies to the files inside. With `keepBoth`, the whole directory is copied under a new name.
- **Replace Folder** deletes the existing destination directory first (to the Trash where the destination has one, permanently otherwise) and then copies. Where `bulkRemove` is true, the files and links of each folder go with `removeMany`, at most 1,000 per call; a stop takes effect before the next call. It is offered only as an explicit choice in the sheet and is never the result of a policy. It fails with `replacedIsInUse` while another item runs in the folder or has a temporary file there. Other waiting items forget what they relied on below it, before it is removed. A merge changes nothing for them.
- If the Trash refuses the folder, the item fails. It is never removed for good instead, because the sheet did not say so. A move keeps a source folder of which children were skipped, with the warning `sourceNotRemoved`.

### 9.5 Names that differ only by case

Whether names that differ only by case are the same name comes from `Capabilities.caseSensitive`, which the engine asks for with `capabilities(at:)` for the destination directory (architecture section 4.3). Local volumes differ, so the engine caches the answer per volume; remote backends give one answer per connection.

- **Incoming name matches an existing entry except for case** (copying `Readme.md` where `README.md` exists, case-insensitive destination): this is an ordinary `fileExists` conflict; the sheet shows the existing spelling. On Replace the result carries the incoming spelling; if the file system kept the old spelling the engine follows with a case-only rename. It needs the stored spelling from `stat` for this, which `LocalFS` gives ([local-files.md](local-files.md) section 2).
- **Two sources in one directory differ only by case and the destination is case-insensitive**: found by conflict detection, not by the lister, by grouping siblings by their case-folded, NFC-normalised name. The first is transferred; each later one raises `caseCollision`. A policy of `overwrite` never resolves this kind, because it would silently lose a file.

### 9.6 Symbolic links

- A symbolic link is copied as a link (same target text, not resolved) when the destination's `Capabilities.symlinks` is true. The engine creates it with `createSymlink(at:target:)` (architecture section 4.3), passing the source's `Entry.symlinkTarget` unchanged.
- Links are never followed. A link whose target is not valid text fails and stays, because the copy would get another target. When the destination has no symbolic links, the link is `skipped` with the warning `symlinkSkipped`, and the job summary says how many links were left out. The lister asks this once, of the job's destination directory. A link that it could not judge is skipped with the same warning when it runs: a link moved by a rename that became copy and remove, or one below a folder on another volume. The same if the server has links by its capabilities but refuses to make this one (`unsupported(operation: "createSymlink")`), as SFTPGo does.
- Expansion never descends through a link to a directory.
- Deleting or moving a link acts on the link, never on its target.
- Replacing an existing destination that is a link replaces the link itself, except where `sinkPublishesAtomically` is true (section 6.3). A directory arriving onto a link to a directory is a `typeMismatch`.

### 9.7 What "newer" means

Timestamps carry a precision (`nanosecond`, `second`, `minute` or `day`) and a flag saying whether the time zone is known (architecture section 4.2). The engine compares two modification times A and B like this:

1. **Tolerance** = the coarser of the two precisions (1 ns, 1 s, 60 s or 86,400 s), and never less than 2 s. Two seconds covers FAT volumes, which store times in 2 s steps, and rounding on servers.
2. If |A − B| ≤ tolerance, the times are **equal**.
3. If either timestamp has an unknown zone and |A − B| ≤ 14 hours + tolerance, the order is **undetermined**: the difference could be nothing but a time-zone offset.
4. Otherwise the larger one is **newer**.

`overwriteIfNewer` replaces only when the source is newer. Equal and undetermined both mean "do not replace"; undetermined items are skipped with the warning `dateUnclear` so the user can see them in the summary. The conflict sheet labels a side "newer" only in case 4.

## 10. Verification

| Level | What is checked | Cost |
|---|---|---|
| `none` | Nothing beyond the absence of errors. | None |
| `size` (default) | After the sink finishes, `stat` of the written file must report exactly the number of bytes read from the source. Before that, these must be at least as many as the size that the source reported when the copy began. | One `stat` |
| `checksum` | `checksum()` is called on both sides with an algorithm both offer in `Capabilities.checksums`, preferring SHA-256, then SHA-1, then MD5, then CRC-32C, then CRC-32 (the `ChecksumAlgorithm` cases of architecture section 4.5). | The server hashes the file; the local side reads it again |
| `readBack` | The destination is read again and compared chunk by chunk with a second read of the source. | The transfer's bytes a second time |

Rules:

- For destinations that use a temporary name, verification runs on the temporary file, before the rename. For S3 it runs after `finish()`.
- If no common algorithm exists, or a backend answers `unsupported` for this file, `checksum` is downgraded to `size` for that item. In v1 only FTP servers and the local file system advertise checksums ([protocols.md](protocols.md) capability matrix), so in practice `checksum` verifies FTP transfers and downgrades elsewhere; `readBack` works on every backend. The item records `downgraded(reason)` and the job summary counts such items; the job is not marked as having errors.
- FTP checksums are used only when the server's `FEAT` reply lists `HASH` or one of the `X*` commands ([research/ftp-s3-webdav-archives.md](research/ftp-s3-webdav-archives.md) A4).
- **Mismatch**: the written data is deleted (the temporary file, or the S3 object), the item is transferred once more from zero, within the same run and without a delay. A second mismatch makes the item `failed` with the reason "verification failed"; nothing is left under the final name by that attempt.
- **FTP uploads** are also checked by the backend: after every `STOR`, whatever the level, it compares the remote size with the bytes sent before `finish()` returns, because a server can answer `226` for a truncated file ([protocols.md](protocols.md) section 6.4). A difference is `connectionLost` and follows the retry and resume rules of sections 7 and 8.
- **Size not readable**: if the server offers no way to read the size of the written file, the `size` check cannot run. The item becomes `done` with `downgraded(reason)` and is counted in the job summary. A move does not delete its source in that case: the copy stays and the item fails with the reason "size could not be checked".
- A cross-file-system move never deletes its source without a passed verification of at least `size`.
- Server-side copies (`wasServerSide`) are verified at `size` at most.
- A copy that went on from partial data is verified at least at `size`, also if the job asked for `none`.
- The size is always compared first. The reasons of `downgraded` are `sizeUnknown` (the destination does not report the size, and nothing more was compared), `noCommonChecksum`, `serverSideCopy` and `sourceChanged` (a copy that the file system made itself has another size, because the source has changed meanwhile; a move fails then). `readBack` counts against the speed limit, but not as progress.
- **A source that ends early** is a mismatch too, at every level but `none`, and also of a move: the bytes read are fewer than the reported size. It is found before `finish()`, so a file that was to be replaced is still there. A source that has grown meanwhile, or whose size is not known, passes.
- "Verify after upload" in Settings sets `checksum` for jobs whose destination is remote; everything else uses `size`.

## 11. Attribute preservation

What survives a copy depends on both ends. "Yes" means it is applied when the corresponding job option is on. The engine decides from `Capabilities.setModifiedOnWrite`, `Capabilities.setModified` and `Capabilities.posixPermissions`, not from the backend type; the table shows the expected outcome per pair.

| Source → destination | Modification time | Permissions (mode bits) | Extended attributes, ACLs, Finder tags, creation date |
|---|---|---|---|
| Local → local | Yes, always | Yes, always, with owner and group where allowed | Yes, all, through `copyfile` ([local-files.md](local-files.md) section 5) |
| Local → SFTP | Yes (1 s) | Optional, default off | No |
| SFTP → local | Yes | Optional, default off; set-user-ID and set-group-ID bits are never applied | No |
| Local ↔ SCP limited mode | Yes | Optional, default off | No |
| Local → FTP/FTPS | Only if the server has `MFMT` (or the non-standard `MDTM` form) | Only if the server accepts `SITE CHMOD` and the option is on | No |
| FTP/FTPS → local | Yes, at the precision the listing gave | No | No |
| Local → S3 | No. S3 sets the time of upload. | No | No |
| S3 → local | Yes (`LastModified`) | No | No |
| Local → WebDAV | Nextcloud and ownCloud: yes, 1 s (`X-OC-Mtime`, spike S11). Others: no | No | No |
| WebDAV → local | Yes (`getlastmodified`, 1 s) | No | No |
| Archive → any | Yes if the destination can set it | Mode bits if the destination has POSIX permissions and the option is on | No |
| Remote → remote | Yes if the destination can set it | Only if both ends have POSIX permissions and the option is on | No |

Rules:

- `preserveModified` defaults to on. Where the destination's `setModifiedOnWrite` is true, the time is passed in `WriteOptions.modified` and applied when the sink finishes. Where it is false but `setModified` is true, the engine calls `setAttributes` with `AttributeChanges.modified` after the file has its final name. Where both are false the time is not preserved. Directory times are always applied with `setAttributes` when the directory is finalised (section 2.5), so they need `setModified`. For a `copyWithinFileSystem` copy the backend preserves what it can itself.
- `preservePermissions` defaults to off for any pair with a remote end, so the server's own defaults (umask) decide; it cannot be turned off for local-to-local copies.
- When a copy leaves the local file system, extended attributes, resource forks, ACLs and Finder tags are dropped. The job records the warning `attributesDropped` once (not per file) if at least one source file had any.
- Owner and group are never transferred between different file systems.
- An attribute that cannot be applied after the data was written is a warning on the item, not a failure: `attributesDropped`. Only a stop or a lost connection ends the finishing of a folder, which is then done again.
- A copy that a server makes itself gets its attributes afterwards. A copy by `LocalFS` has them already. The same warning says that an attribute was asked for that the destination cannot store.
- Mode bits are masked with `0777`. A file is written with read and write permission for its owner, so that the engine can go on with it and read it back; a mode without these is set at the end.
- The lock of a local item is applied to a local copy, after everything else. No other pair has one.
- Where `sinkPublishesAtomically` is true, a move that replaces a file does not pass the date on and gives the warning. If the two were one object after all, only the new date would keep the source from being removed (section 6.3). The same holds elsewhere if the replaced file has the name and size of the source and no clearly different date, because a mount can answer the look for the temporary name from its cache. A move that was interrupted after its replacement leaves the date out too where it would be set afterwards: the replaced file is gone, so nothing can tell any more whether it was the source.
- Not built yet: the warning for extended attributes, ACLs and tags that are lost when a copy leaves the local file system, and these attributes and the creation date of a folder. The contract has no operation that reads or copies them.

## 12. Progress and throughput reporting

Events are defined in architecture section 5; this section says what they carry.

| Event | When | Content |
|---|---|---|
| `jobStateChanged` | Every job state change, and when `expansionComplete` or `pendingDecisions` changes | Job id, state, pause reason, counters, the remembered choices (section 9.3); the directories whose contents the job changed since its previous event, so panes showing them can refresh. While a job runs, this list is also sent at most once per second. Such an event is never dropped or reordered. After the terminal one no `jobProgress` follows; it has the final counters. It carries `revision`, the number of state changes that the engine process has sent, with this one; it starts again with a new process. The app reads the changed directories again in every pane that shows one. |
| `jobProgress` | At most 10 per second per job, only while something changed | Job id; `bytesDone`, `bytesTotal`, `itemsDone`, `itemsTotal`, `totalsAreEstimates`; speed; time left; the running items (at most 5) each with name, `bytesDone`, `size` and state |
| `conflictRaised` | An item enters `needsDecision`; for every open question again when a session says `hello` | Job id, item id, kind, both entries (source and destination `Entry`) and both locations (the destination is the final name, never the temporary one), remaining-conflict count, whether `resume` is accepted, whether a `partialExists` question is about an old file (a `.cfmold` name), and the choice for all of its kind that the engine had then |
| `logLine` | Warnings and errors | Date, level, module and the line as literal text plus classed `LogValue`s, never rendered text ([security.md](security.md) section 11.2) |
| `queueProblem` | A problem of the whole queue (section 13) | Which problem; the path of the journal that was set aside, or the `VFSError` |

**Aggregate progress** has no event of its own. The app adds up the latest `jobProgress` of each active job (queued, running or waiting for its connection) for the toolbar ring and the Dock icon; a paused job does not count. The time left is the bytes left divided by the sum of the average speeds, and is not shown while a total is an estimate.

Item rows beneath a job row are not pushed. The app asks for them page by page with `jobItems(JobID, page)` when the user opens the group (section 23.1).

Throughput:

- The engine counts bytes written per job in buckets of 250 ms, also bytes that are sent again after an interruption.
- **Speed** is the sum of the buckets of the last 5 s divided by 5 s (or by the elapsed time, during the first 5 s).
- **Time left** is the remaining bytes divided by the average speed of the last 20 s. It is not reported while `totalsAreEstimates` is true, during the first 3 s of a job, or when the speed is zero.
- Bytes of server-side copies and clones count as done at once and are left out of the speed. A copy by the file system that reports its bytes while it copies (a local copy to another volume) counts for the speed.
- An item in `verifying` reports no byte progress; the UI shows "Verifying…".

`XPCSession` sustains these rates: spike S13 sent 10 events per second for each of 20 and 50 jobs without loss. It gives no backpressure, however, so the engine coalesces events before it sends them (`Sources/TransferEngine/Progress/`). Every session that has said `hello` gets the events.

## 13. Error reporting

- A failed item never stops its job. The job continues with the other items and ends as `completedWithErrors` (or `failed` if nothing succeeded).
- Every failed item keeps its `lastError` (a `VFSError`) in the journal. User-facing text is built in `PaneUI` (`TransferTexts`) from the case (architecture section 4.5); `other` of the domain `TransferEngine` by its code.
- The job's terminal `jobStateChanged` event carries a summary, and so does the `Job` itself from then on, so that `listJobs` returns it after a restart: counts of done, skipped, failed and warned items; the five most frequent error cases with counts, equal counts in the order of the cases, and `other` grouped by domain and code; the list of warning codes. A cancelled job has a summary too. If the lister ended with an error that no item has, the summary carries it.
- **Retry failed items** (`completedWithErrors` or `failed` job; the app sends `retryFailed(JobID)`): every `failed` item returns to `pending` with `attempts` 0, directory items that failed because of a child are re-evaluated, and the job returns to `queued`. The button on the row is called Retry. Partial data is reused under section 7. Directories whose listing failed and sources that never became items are listed again. A source that the lister could not look at (its `stat` failed) is looked at again and gets a new item with a new id, because nothing was known of it, not even that it is a folder. A top-level folder that was refused with `nameInvalid` is not retried. A copied folder that ended as `done` although a child failed is not finalised again, so its date changes when Retry adds the child.
- Errors that concern the whole queue (journal replaced, journal unavailable, cache unavailable) are reported with the event `queueProblem`; the UI shows the banner described in design-spec section 12.2.

## 14. Journal

### 14.1 Storage

`~/Library/Application Support/org.crusell.cleanerfiles/Transfers/journal.sqlite`, opened only by the engine, through the system SQLite library (architecture section 8). Write-ahead logging is on and `synchronous` is `NORMAL`, except for the transaction of the opening (migration, marks and `clean_shutdown` 0): it waits until the disk has it, so a power loss cannot make an unclean end look clean. `quick_check` runs before anything is written. A lock held by an engine that is just ending is waited for, for up to 5 s. All writes go through the queue actor. The directory has mode 0700.

### 14.2 Tables

| Table | Columns | Purpose |
|---|---|---|
| `meta` | `schema_version`, `engine_build`, `clean_shutdown` (0 or 1), `last_opened_at` | Schema migration and crash detection. `clean_shutdown` is set to 0 on open and to 1 on orderly shutdown. |
| `jobs` | `id`, `priority_class`, `queue_position`, `group_id`, `state`, `pause_reason`, `expansion_complete`, `items_total`, `items_done`, `items_failed`, `items_skipped`, `bytes_total`, `bytes_done`, `pending_decisions`, `remembered_choices` (encoded), `summary` (encoded, terminal jobs), `created_at`, `started_at`, `finished_at` | One row per job (section 2.2). |
| `job_specs` | `job_id`, `spec` (encoded `JobSpec`), `sync` (encoded `SyncSpec`, only of a sync) | The spec of each job. Not in `jobs`, because it can name thousands of files and the row of a job is written again each time an item changes. |
| `items` | `id`, `job_id`, `parent_item_id`, `kind`, `action`, `source` and `destination` (encoded `Location`), `temp_name`, `source_snapshot` (encoded), `size`, `bytes_done`, `state`, `step`, `attempts`, `remove_source_after`, `last_error` (encoded `VFSError`), `conflict` (encoded), `result_path`, `was_server_side`, `verification`, `warnings`, `previous_attributes` (encoded), `result_snapshot` (encoded), `direct_partial`, `updated_at`, `was_interrupted`, `distrusts_partial_data`, `upload_id`, `expectation` (encoded `SyncExpectation`, only of a sync) | One row per item (section 2.3). Indexed by (`job_id`, `state`) and by `parent_item_id`. |
| `pending_dirs` | `job_id`, `item_id`, `source` (encoded `Location`), `depth` | Directories discovered but not yet listed (section 3). A row is deleted in the same transaction that inserts the directory's children. |

Encoded values are JSON. Times are seconds since 2001-01-01 UTC. An item id is never used again, even when its row is gone.

Writing rules:

- A change is written before the engine acts on it. The job's row, with its counters, is written in the same transaction as the items that changed. If the write fails, the engine does not act. The queue then halts: it cancels what runs, starts nothing more and answers every command with the error, because memory and journal could otherwise disagree. The app is told with `queueProblem` (journal unavailable), once. The halt ends when the journal has been opened again without a new process: `waitUntilStopped` returns when no task can touch a file and the connection is closed, and `open` then recovers as after a crash (section 14.3). The next `hello` does that; the engine does not try by itself. Until then `listJobs` and `jobItems` still answer.
- An item's row is written when it is discovered, when it starts, at every change of `step`, and when it reaches a terminal state. `bytes_done` is written at those moments and on pause or failure only; it is not updated during the transfer, because the size of the partial data is the truth on recovery.
- The fields that the running item decides (`tempName`, `step`, `sourceSnapshot`, `resultPath`, `wasServerSide`, `previousAttributes`, `warnings`, `isDirectPartial`, `uploadID`, `distrustsPartialData`) are saved as a whole, per item also in a batch, before the engine acts on them, and again with the end state.
- The end states of a small-file batch are committed once per batch (section 4.3).
- Secrets never enter the journal. Locations contain connection ids and paths, not credentials.
- Terminal jobs stay until the user clears them. The setting "Remove completed transfers" (manually, on quit, after 1 hour; default manually) is part of `EngineSettings` and is applied by the engine to jobs in state `completed` only: "on quit" with `prepareShutdown`, "after 1 hour" when the queue opens, when the setting changes and then every minute. Independently, the item rows of a terminal job are reduced after 7 days to what Retry needs: the failed items, the folders they are in, the children of failed folders and, for a job that can be retried, its top-level items and what a move skipped; and at most 1,000 terminal jobs are kept. Jobs in state `completed` are removed first, then the others, each from the oldest, so that many small completed jobs do not push out a failed one that can still be retried. The 100 jobs that ended last are not removed before older ones, because the app reads the items of a job that has just completed (Undo). The engine applies these two limits when it starts and each time an ended job leaves its memory; a job that it still has something to do for keeps everything. Before it removes a job, it deletes the partial data of the job's failed items, as for `removeJobs` (section 5).

### 14.3 Recovery after a crash

On start the engine opens the journal. One of schema version 1, 2 or 3 is brought to version 4. Version 3 added `upload_id`; an upload from before has no id and is left alone. Version 4 added `expectation` and `sync`, which only the jobs of a sync have. If the file is damaged, `PRAGMA quick_check` fails, the schema is newer than the engine or a value cannot be read while opening or restoring the jobs, the engine renames it with its `-wal` and `-shm` files to `journal-corrupt-<yyyyMMddTHHmmssZ>[-n].sqlite`, overwriting nothing. A busy, full or read-only disk and I/O errors leave the file and are reported as unavailable. Directly after the renaming it sends `queueProblem` (journal replaced) with the path of the old file, and then starts with an empty journal; the UI offers Discard Queue and Show Details. If no journal can be opened at all, it sends `queueProblem` (journal unavailable) with the error, also after a journal replaced: a later start has nothing left to report of the old file. An empty journal is tried once per opening.

Steps 1 and 2 are written in the transaction of the opening, also after an orderly end. If `clean_shutdown` was 0, the same transaction sets the marks of section 7.2, check 4. The rest follows in this order: live items that rely on what is at their destination get their claims, then owed clean-ups, then listers and items.

1. Every item in `running`, `verifying`, `retryWait`, `paused` or `waitingForConnection` is set to `pending` and flagged as interrupted. `awaitingChildren` and `needsDecision` are kept.
2. Every job that was `running` or `waitingForConnection` is set to `queued`. If "Resume interrupted transfers automatically" (part of `EngineSettings`, so it arrives with `hello`) is off, it is set to `paused` with reason `restoredPaused` instead. Jobs that were `paused` stay paused. Jobs that had not begun stay `queued` with either setting.
3. Expansion continues from `pending_dirs`. One that had given up is not repeated: its error is in `expansion_failure`, the job cannot end as completed, and Retry clears it.
4. A cancelled item that still has a `tempName` or `isDirectPartial` is owed a clean-up. The same holds for a cancelled item that was interrupted, which can have left a marker folder. A clean-up waits for its connection without a claim, claims its places when its turn comes, and is forgotten if anybody else has a claim or data there by then, because nothing there is provably its own. When an interrupted item is next scheduled, the engine first finds out what actually happened, because the journal may be one step behind reality. The same checks apply when an item is repeated after an interruption without a restart, also if the interrupted run had not reached the server:

| Interrupted action | Check | Outcome |
|---|---|---|
| Copy, data phase | Section 7.2, including its rule for a restarted Mac | Resume or restart |
| Copy (not a move), temporary file gone | The file under the final name: size, and date if the copy sets one | It is the copy: done. Where no date can be compared, it counts as the copy only if nothing allowed the item to replace a file (a decision, a choice for all, an overwrite policy); otherwise it may be the old file, and the copy starts again. |
| Copy, `step` = `replacing` | Which of final name, `.cfmold` and `.cfmpart` exist | Settled as in section 6.3: the publishing is confirmed, or the old file is put back and the copy goes on under the rules of section 7. Where only the final name is left, a move compares the content first |
| Copy, `step` = `published` | The object under the final name. The step is saved before the sink is asked to finish, so the file may not be there | It has to be a file whose size, if the server gives one, is that of the source, whatever the job asks to be verified, also with verification `none`; then it is verified as after the copy. If it is missing it is copied again; if it is something else or differs it stays, and is judged as a conflict. Where the sink publishes and the item's own upload is still there, `finish` did not happen: the step goes back to `none`, and the copy goes on from the parts with the decision it had. If the upload is gone, a move, and a copy that was allowed to replace, count as published only if the content of the object equals the source; otherwise the file is judged as a conflict. The decision to replace then still counts only for an item without an upload id (one PutObject), where nothing tells whether `finish` was done; an upload that is gone was finished, or dropped by the store for that of somebody else. A copy that the server makes replaces nothing, so for one that is not a move the size is enough. A move with a temporary name: if that file is still there, the rename did not happen and the copy goes on. If it is gone, the final file is the copy when nothing could be replaced and size and date match, or otherwise when the content is equal. Size alone never proves it, because the source goes for this |
| Copy, `step` = `continuing` | The file under the final name and the source, against the snapshot | Goes on at the end of the file if the source is the same version and the file is not marked (section 7.2, check 4), also if all of it had been written, so that it gets its date. Otherwise judged as a conflict |
| Copy for a move, `step` = `copied` | The source is unchanged and the destination is its copy (section 6.5) | Remove the source |
| Copy of a folder, `step` = `madeFolder` | `stat` the path | A folder there is its own; if there is none it is made. |
| Copy of a symbolic link | The link under the final name | The same target: done. A move asks. |
| Rename, same-file-system move | `stat` both names; the snapshot of the source is saved before the first rename, usually by the expansion | Source gone and destination present with the saved kind, size and date: done. Where the destination can set no date (S3, whose rename is a copy), the same size and a date that is not older are enough for a file or link, but nothing is removed because of that: a `.cfmold` stays, with the warning `replacedFileNotRemoved`. If the server gives no size or date the item fails with `notFound`, although the rename may have succeeded. Source present and destination absent: run it. Both present: conflict check as for a new item. |
| Rename batch, `step` = `renamedToTemp` | `stat` the temporary name and, unless another item of the cycle can have it by now, the old name | The file has its temporary name: it goes on to the final name as soon as the rest of its cycle has ended (section 20.3). Only the old name is there: the rename had not happened, and the item starts again. Neither, and the final name has the saved size and date: done. Otherwise it fails and nothing is deleted |
| Delete | `stat` the target | `notFound`: done. Otherwise run it. |
| Trash | `stat` the source | `notFound`: done, with unknown `resultPath` (such an item cannot be undone). Otherwise run it. |
| Make directory | `stat` the path | Exists as a directory: done. Otherwise run it. |
| Create file | `stat` the path | Exists as a file of size 0: done. Otherwise run it (an existing non-empty file then fails the item with `alreadyExists`). |
| Create symbolic link | `stat` the path without following links | Exists as a link with the same target text: done. Otherwise run it. |
| Set attributes | none | Run it again; applying the same values twice is harmless. `previousAttributes` recorded before the interruption is kept. |

Two cases stay undecided, and in both of them both files stay: a moved symbolic link asks, or makes a second one; and where a rename is a copy and a delete (S3), one that ended between the two asks about its own object. If somebody takes a free name between the save of the step and the call, a folder there is merged without a question, and for a copy a file that passes the item's verification counts as the copy.

5. Items in `needsDecision` raise `conflictRaised` again once the app is connected. In a paused job they do so when the job is resumed: its items in `needsDecision` and `waitingForConnection` then become `pending` like the others.
6. Remote jobs wait in `waitingForConnection` until the pool has a session; the pool obtains credentials through the app as usual.

`Unit_Transfer_Recovery` cuts the engine off before and after every journal write and every call that changes something, and `LocalDisk_Transfer_CrashRecovery` and `Integration_Transfer_CrashRecovery` (an upload to a server) kill a real process.

## 15. Cache directory

The path layout is fixed by architecture section 7.4: `~/Library/Caches/org.crusell.cleanerfiles/Remote/<ConnectionID>/<hash of path>/<filename>`, with `Mac` in place of `<ConnectionID>` for a member of an archive on this Mac, which has no connection. The engine writes there; the app reads.

- `<hash of path>` is the first 32 hexadecimal digits of the SHA-256 of the raw path bytes. For a member of an archive the bytes are the archive's path, one NUL byte and the member's path, so a member never shares a folder with a file or with a member of another archive. Each such directory holds one file under its real name (so editors and Quick Look show the right name and type) and a small `entry.json` with the remote `Location`, the snapshot of the remote file from before the download, or from after the last upload, the purposes, the time of last use, and the size and date of the local copy. Beside a file that is itself called `entry.json` the record is `entry-record.json`; a record counts only if its `Location` belongs to the folder it is in.
- Directories have mode 0700 and files 0600.
- A cached file is reused without a download when a fresh `stat` of the remote file equals the recorded snapshot and the local copy is as it was downloaded. Without a date the snapshot proves nothing, and the file is downloaded again.
- The source is followed if it is a symbolic link; a folder is refused with `isADirectory`. Files of connections and members of archives, on a server or on this Mac, can be fetched. A local file and a member of an archive inside an archive are refused with `unsupported`. Every fetched file is quarantined, also a member of an archive on this Mac ([security.md](security.md) section 4.4).
- An edit copy that differs from its download has changes that were not uploaded. No eviction or cleanup touches it, and a fetch or `removeFromCache` only with `discardingChanges`. Any other fetch, also one for a preview, returns it at once with the snapshot in its record and says that it has unsent changes (`CachedFile.hasUnsentChanges`).
- A record holds the set of its purposes. A fetch adds its own, and `removeFromCache` takes one away; the folder goes when none is left. So closing Quick Look leaves a file alone that is open in an editor.
- A fetch with `discardingChanges` downloads beside the edit copy. The copy and its record stay until the new file takes the place in one step, so a fetch that fails, is cancelled or is ended by a crash leaves the changes as they were.
- When an `uploadEditedFile` ends well, the engine writes the new snapshot of the remote file into the record, with the size and date that the local copy had before it was read. A save during the upload therefore still counts as not uploaded.
- The fetch is a job with the id of its request. Cancelling the request ends the job. A job that is shown in the queue can also be cancelled there, and the request then ends with `cancelled`. A job with `showInQueue` false leaves the queue when it has ended, and its state changes say so (`JobStateChange.showInQueue`). A fetch of an earlier engine process is ended when the queue is opened, because nobody waits for it.
- Downloads into the cache use a `.cfmpart` temporary name like any other download, so the app never opens a half-written file.
- **Size cap**: 2 GiB by default (setting, 256 MiB to 50 GiB, part of `EngineSettings`). When a fetch would exceed it, the engine evicts entries by least recent use first. Entries that belong to an active edit session, that are being fetched, or that back an archive currently open in a pane are never evicted. The engine evicts only entries with the preview purpose, so neither an edit session nor an open archive loses its file. A single file larger than the cap is still fetched if the volume has that much free space plus 1 GiB.
- **Cleanup on request**: the app sends `removeFromCache(Location, purpose:, discardingChanges:)` to delete an entry: for a preview when the Quick Look panel closes ([ui.md](ui.md) section 6), and for an edit copy when its session ends (section 19). An archive that was opened from the entry is closed.
- **Cleanup on app quit** (the app sends `removeFromCache` before `prepareShutdown`, and waits at most 1 s for it): remaining preview entries are deleted; edit entries are deleted unless they hold changes not yet uploaded (architecture section 8).
- **Cleanup on engine start**: leftover `.cfmpart` files in the cache and entries unused for 7 days are deleted, except edit entries with changes not yet uploaded.
- The system may empty a caches directory at any time. An edit entry that has vanished ends its edit session with an error that says the local copy was removed.
- A cache directory that cannot be written is reported with `queueProblem` (cache unavailable).

## 16. Engine crash and app quit

**App quit.** The engine dies with the app (architecture section 2, rule 5). When the user quits while jobs are active (queued, running or waiting for a connection; paused, failed and finished jobs do not hold up the quit), the app asks and offers: Quit When Transfers Finish, Quit Now, Cancel. Quit Now sends the engine `prepareShutdown` (architecture section 5): the engine carries out the commands that came before, pauses every running item within 1 s (sinks are aborted leaving resumable state; a local copy that holds in place is ended and starts again from zero), waits at most 2 s in all for what runs, sets `clean_shutdown` to 1, closes the journal, which flushes its log into the file, and replies. From then on every job request fails until the next `hello`. The reply is `done` also when no clean end could be marked, because something did not stop in time or the journal refused; the next opening then recovers as after a crash. The jobs keep their states, so the next opening applies the automatic-resume setting. Connection attempts, reconnections and open prompts end at once when the request arrives; the connections that stand are closed after the queue has ended, within 1 s, and then the engine replies. The app then exits, and the engine exits with it. The app also sends `prepareShutdown` on an ordinary quit with no active job, so the journal is closed in order. It sends it once, only when the quit can no longer be cancelled, and waits at most 5 s for the reply. Without a session it sends nothing, because that would launch the engine. While the engine is stopped after three crashes, no job counts as active. **Quit When Transfers Finish** keeps the app running with its windows closed until no job is active (a paused one is not), then quits the same way. A decision that a job needs, also one that is open already, brings the app forward, and so does a queue that has halted or cannot be read, because then nothing tells the app that the jobs have ended. Quitting again meanwhile asks again, and Cancel then ends the waiting. At the next launch the app sends `hello` and then `listJobs`, and the queue is restored from the journal; jobs resume or appear paused according to the automatic-resume setting. Pending uploads of edited files are asked about separately (section 19).

**Engine crash.** The app sees the XPC session interrupted. It marks every non-terminal job as "Waiting", makes a new session, shows panes of remote connections as disconnected (local folders are read without the engine and stay as they are), and, if any job was not terminal or the queue has never been read, sends a request at once so the engine is relaunched; otherwise the engine is relaunched on the next request (architecture section 2, rule 6). The client replays `hello` to the new engine, which reloads the journal (architecture section 5) and runs the recovery of section 14.3; the app then sends `listJobs` to rebuild its queue view. Connections must be re-established; secrets held in the old engine's memory are gone and are requested from the app again. The relaunch takes well under a second for an engine that ran for at least 10 s, and up to about 11 s for a younger one, because the system holds it back; the jobs stay "Waiting" and no error is shown before the 15 s `hello` timeout. If the engine crashes 3 times within 60 s the app stops relaunching it automatically and shows a banner with Try Again and Show Details.

**System sleep, logout, power loss.** These need no special handling beyond the above: connections drop, items wait for the connection or are recovered from the journal.

## 17. Undo

Undo covers local operations only: **move**, **rename** (single and batch), **move to Trash**, and the single-entry mutations of section 6.7 and `makeDirectory` (new folder, new file, new symbolic link, attribute change), which architecture section 4.4 requires to be undoable where local. Copy, permanent delete, sync runs and every operation with a remote end are not undoable in v1.

- The undo stack lives in `AppCore` (one `UndoManager` per window, 20 levels). It is not persisted; quitting the app clears it.
- When an undoable job reaches `completed` or `completedWithErrors`, `AppCore` registers an undo action built from the job's succeeded items and their `resultPath` values.
- Undo submits an ordinary job with origin `undo`: a move back to the original parent directory, a rename batch with the pairs reversed, or a move from the Trash location back to the original path. The conflict policy is `ask`. Undoing a new folder, new file or new symbolic link submits a `trash` job for the created entry (so nothing the user added to a new folder meanwhile is lost for good). Undoing an attribute change submits one `setAttributes` job per distinct `previousAttributes` value among the succeeded items; the app reads those values with `jobItems`.
- An item that changed in the meantime simply fails in the undo job (`notFound`, `alreadyExists`) and is listed in an alert.
- Redo submits the original `JobSpec` again, without the items that were not undone: something else can have their names by now. Its conflict policy is `ask`, also when a prepared move had replaced without a question.
- `UndoModel` follows the jobs of its window through `TransferQueueModel`, whatever submitted them, so a submit has to name the window. Move, rename and Move to Trash are done (`M2-T24`); new folder, new file, new symbolic link and attribute change are not yet, and leave no step.
- Items that go back to different folders take one job for each folder. A folder that was merged into an existing one is left out, because what was there before would move with it.
- While the jobs of a step run, both commands are disabled, and jobs that end in the meantime are registered after it. Items that could not go back stay on the Undo side, so that it can be tried again; one that no longer exists is forgotten. The step is on the Redo side when nothing is left. An item that went back under another name or was merged into a folder cannot be redone.
- Limits: a redo that does only a part forgets the rest. When the window is closed during an undo, its jobs go on, but a second round (below) is not started.
- When one job has taken a folder and something from inside it, which search results allow, the folder goes back first and the rest in a second round.
- Retry counts too: of the original job it adds to the step, or makes a new one if the step was undone; of an undo job it completes the undo.
- The next step is checked when a job ends, when the window comes to the front and once more before the submit: each folder that items go to has to exist, on the volume where the items are, and at least one item has to be there. Otherwise the command is disabled, or an alert gives the reason if that was only found out now.
- An item is gone when it is missing although the folder that held it is there, or when another item has its path. The step keeps the file number (device and inode, no link followed) of each item from the moment when its job, undo or redo was dealt with, and the check compares it. A gone item is forgotten, so that no job takes the other one, and if nothing is left the step makes way for the next one. When the folder or the volume is not there, the item stays in the step, because it can come back. The jobs leave out whatever is not there, and an alert names it.
- Nothing is forgotten while a job of the window that moves items is under way or not yet registered: undoing that job can bring the item back.
- Limits: an app that saves by replacing the file gives it a new number, so the move of a file that was edited since cannot be undone. What cannot be read, such as the Trash without Full Disk Access, does not count as gone; the engine then finds out what is missing, but not that it is another item. File numbers count only on volumes that name items by them (APFS and HFS+, not exFAT or network volumes). The same inode on another device counts as the item, because a volume can get another device number when it is mounted again; another disk with the same name and device number counts as the same volume. If another window moves the item on, this window forgets it, also if that window then undoes its move.
- Undoing a trash uses the Trash location that `trash` returned for each item (`resultPath`, section 6.6). An item whose `trash` call returned nil is left out of the undo action; if no item of the job has a Trash location, no undo action is registered. The engine can move items out of the Trash by that path without Full Disk Access (spike S5).

## 18. SyncEngine

`SyncEngine` compares two directory trees, produces a plan, and after the user confirms it executes the plan through `TransferEngine`. It never changes anything during comparison. There is no continuous or scheduled sync in v1.

### 18.1 Modes

| Mode | Copies | Deletes |
|---|---|---|
| One-way, left to right or right to left | New and changed items from the source side to the destination side | Nothing |
| Two-way | Items that exist on one side only, to the other side; for items on both sides, the newer one over the older one | Nothing |
| Mirror, left to right or right to left | As one-way | Items on the destination side that do not exist on the source side, except excluded items, the folders that hold them, and names whose encoding leaves a doubt (sections 18.4 and 18.5) |

Two-way sync keeps no record of earlier runs, so it cannot tell "deleted on the left" from "created on the right". It therefore never deletes, and an item present on one side is always copied to the other.

### 18.2 Plan model

```swift
struct SyncSpec {            // sent with syncCompare; also what a preset stores
    var left: Location, right: Location
    var mode: Mode                           // .oneWay, .twoWay, .mirror
    var direction: Direction                 // .leftToRight, .rightToLeft; ignored for .twoWay
    var compareBy: Comparison                // .sizeAndModified (default), .sizeOnly, .checksum
    var exclude: [String]                    // glob patterns, section 18.4
    var includeHidden: Bool                  // default true
    var trashLocalDeletions: Bool            // default true
    var preserveModified: Bool               // default true
}

struct SyncPlan {
    var id: SyncPlanID
    var spec: SyncSpec
    var createdAt: Date
    var reconnectedDuringCompare: Bool
    var counts: Counts                       // copy, update, delete, conflict, identical, error; bytes to copy
    // entries are held by the engine and fetched by the app in pages with syncPlanPage(PlanID, page)
}

struct SyncPlanEntry {
    var index: Int
    var relativePath: [FileName]             // below the left root, also of what is missing there
    var rightPath: [FileName]?               // below the right root, if a name in it has other bytes there
    var kind: Entry.Kind                     // of the left item if there is one
    var left: Entry?, right: Entry?          // snapshots taken during comparison
    var contents: Contents?                  // of a directory that is not one on the other side: items, bytes,
                                             // excluded (items left alone; not what is below an excluded folder) and
                                             // newest (latest modification time of the counted files, if any has one)
    var contentsDigest: UInt64?              // only for the engine: changes with any name, kind, size, time or link
                                             // target among the items that contents counts (section 18.6)
    var difference: Difference               // identical, leftOnly, rightOnly, leftNewer, rightNewer,
                                             // differentUndetermined, typeMismatch, caseCollision, unreadable
    var action: Action                       // copyToRight, copyToLeft, deleteLeft, deleteRight, skip
    var reason: String                       // short code the UI turns into text; empty for none
    var error: VFSError?                     // why it is unreadable
    var isConflict: Bool                     // conflicts default to action skip
}
```

Identical items are entries too, with the action skip; a plan is "empty" when it has no others. `counts.error` is the number of unreadable entries, and `counts.conflict` that of the other conflicts. `counts.copy` and `counts.delete` include what is in a folder that is one entry. `counts.update` is the number of files that are overwritten. An item that is replaced by one of another type counts as a delete and as a copy. A folder that stays because of what is in it is in no count.

The reasons (`PlanReason`, in `EngineProtocol` with the counting of `counts`, which the app uses too):

| Reason | Meaning |
|---|---|
| `destinationNewer` | One-way: the destination is newer, so nothing is copied. |
| `destinationWasNewer` | Mirror: the source replaces a newer file. |
| `orderUnclear` | The files differ or may differ, and the times do not say which one is newer. |
| `containsExcluded` | Mirror: the folder stays, or is not replaced, because it holds an excluded item. |
| `nameEncoding` | Mirror: the item stays, because a name in another encoding may be its twin. |
| `linksUnsupported` | The other side cannot hold a link. |
| `linkTargetUnknown` | The target of the link is not known. |
| `notCopyable` | Neither a file, a folder nor a link. |

Saved presets are `SyncSpec` values with a name, stored by `ConnectionStore` (architecture section 8) as `SyncPreset`, whose `spec` has the same keys and values as `SyncSpec`. A preset whose connection is deleted is kept. Running a preset always goes through comparison and preview.

### 18.3 Comparison algorithm

1. Both roots are checked with `stat`. A root that is missing or not a directory is an error shown in the setup step. So is one that is the other root or lies in it (`unsupported`, "syncIntoItself"); links are not followed for this.
2. The engine walks both trees together, breadth-first. For each pair of directories it lists the left and the right directory concurrently, then matches their entries by name.
3. **Matching names**: first by identical raw bytes. If either side is case-insensitive, remaining entries are matched by case-folded name. Remaining entries whose names both decode as UTF-8 are matched by NFC-normalised name, because one side may store decomposed characters. If two entries on one side match the same entry on the other, all of them become `caseCollision` conflicts.
   - A pair whose names differ by case is a `caseCollision` too, also when it is a pair of directories, and is not compared further. So are several names on one side that match each other, even if the other side has none of them, because it could not hold them side by side. Names that differ only in Unicode form count here on every file system: case-sensitive APFS ignores the form too, and no capability tells.
   - A local directory has the case rule of its own volume, which need not be that of the root.
   - Of a name that is listed twice the later entry counts, as in an archive that is still being read.
   - Several forms of a name that both sides have with the same bytes are ordinary pairs.
   - Only the directories that are compared are checked for this, not what is inside a directory that exists on one side only.
4. A matched pair of directories is queued for the next level. A directory present on one side only is not listed pair-wise; it becomes one entry with a summary of its contents (item count and bytes, from a one-sided listing) and one action that applies to everything in it.
5. A matched pair of files is classified by `compareBy`:
   - `sizeAndModified`: different sizes mean different; equal sizes and equal times (section 9.7) mean identical; equal sizes with different times mean different, with the direction given by the newer side.
   - `sizeOnly`: equal sizes mean identical.
   - An unknown size is not equal to any other. `checksum` then hashes the files.
   - `checksum`: different sizes mean different without hashing; equal sizes are hashed on both sides with a common algorithm. This option is available only when both file systems share an algorithm in `Capabilities.checksums`. Checksums say that files differ, not which is newer; direction still comes from the times.
6. A file opposite a directory, or a symbolic link opposite anything that is not an identical link, is a `typeMismatch`. The target of a link that the listing does not give is asked for with `stat`. A target with a character that could not be decoded is not known, and so not equal to any other. Two items that are neither files, directories nor links count as identical, because nothing in them could be copied.
   - A directory that cannot be listed, or that lists a name which is not a path component, is `unreadable`, and so is one that is summed up if any part of it is.
7. Each entry gets its default action from the mode:

| Difference | One-way (source → destination) | Two-way | Mirror |
|---|---|---|---|
| Only on the source side | Copy | Copy to the other side | Copy |
| Only on the destination side | Skip | Copy to the other side | Delete |
| Source newer | Copy | Copy newer over older | Copy |
| Destination newer | Skip, reason "destination is newer" | Copy newer over older | Copy (source wins), reason "destination was newer" |
| Different, order undetermined | Conflict | Conflict | Copy (source wins) |
| Type mismatch | Conflict | Conflict | Delete destination item, then copy |
| Case collision, unreadable | Conflict (skip) | Conflict (skip) | Conflict (skip) |

   A link for a side without links, and an item that is neither a file, a folder nor a link, is skipped with a reason, and nothing is deleted for it. A link whose target is not known does not replace an item of another type: that is a conflict.

8. The plan is complete only when both trees are fully walked. While comparing, the app receives `syncCompareProgress` events (request id, items compared, current path below both roots), and the plan afterwards; it stops a comparison with `cancelRequest`; a half-built plan is never exposed, and a comparison that was cancelled or has failed leaves no plan, also if the cancel crosses the finished one. The first event comes at once, and then at most 4 per second.
9. If a connection drops, comparison pauses and reads the directory pair it was on again from its beginning once the pool reports `connected`. Two pairs that fail together, and two sides on one connection, need one reconnection. The pool's reconnect attempts decide when it gives up; a pair that loses its connection five times ends the comparison too, and so does a login that the user stopped. The plan records that a reconnect happened. A busy answer or a timeout is no lost connection: that operation is tried again with the waits of section 8, and after the last attempt the comparison ends with the error. While one side is slow, the connection of the other can be disconnected as idle, because a comparison is not exempt from that. The comparison then connects it again as any request does and goes on, and the plan records this as a reconnect. If the user disconnects, the comparison ends with `connectionLost`.
10. Comparison runs at most 2 directory pairs at a time per connection, and no more operations than `maxConcurrentOperations` allows for both sides together if they are on one connection, and holds the plan in engine memory, about 300 bytes per entry. A plan goes when the sync window closes (the app sends `discardSyncPlan(PlanID)`), when it has become a job, when the session of the app that asked for it ends, or when the engine exits. A page of a plan that is gone fails with `other("EngineService", 3)`; discarding it again is no error. A page past the end is empty.

### 18.4 Exclusions

- `exclude` holds glob patterns (`*`, `?`, `[…]`), matched without regard to case against the name of each entry. A pattern that contains `/` is matched against the path relative to the sync root instead. An excluded directory excludes everything below it.
- The default list, editable by the user, is `.DS_Store`, `.git`, `node_modules`, `*.tmp` (design-spec section 13.1).
- Always excluded, not editable: `.*.cfmpart`, `.*.cfmold`, `.cfm-*`, `.Trashes`, `.Spotlight-V100`, `.fseventsd`, `.TemporaryItems`.
- With `includeHidden` off, entries whose `isHidden` is true are excluded as well.
- Excluded entries appear in no count and are never deleted by Mirror, even when they exist only on the destination side. Only `contents.excluded` of a folder that is one entry says how many it holds.
- Names are matched before anything is excluded, so an item that is excluded on one side takes its partner along.
- A `/` at the end of a pattern is dropped. One at the start ties the pattern to the root.
- With Mirror, a folder that exists only on the destination and holds an excluded item at any depth stays, and the rest of it is deleted item by item. A folder with only a `.DS_Store` in it therefore stays behind, and neither a count nor a conflict shows it. If any part of the folder cannot be read, nothing in it is deleted.

### 18.5 Edge cases

- **Destinations that cannot set modification times** (S3, plain WebDAV, FTP without `MFMT`): after an upload the destination's time is the time of upload, so it is later than the source's. In one-way and mirror modes a pair with equal sizes is therefore identical when the destination's time is equal to or later than the source's. In two-way mode with such a side, equal sizes mean identical; different sizes with times less than 60 s apart are a conflict rather than a guess. If either time has no zone and `stat` gives no better one, a difference of up to 14 hours leaves the order undetermined: one-way shows a conflict, and Mirror copies the file again on each run. The same holds for a file without a time, whatever the difference. With `preserveModified` off, a side counts as one that cannot set times, except between two local folders, where a copy always keeps the date.
- **Clock skew**: the engine compares file times with each other and never with the Mac's clock, so nothing is deleted because of a wrong server clock. A file that was changed on a server carries the clock of the server, though: one that is newer by less than the skew looks older, and one-way or two-way sync can then overwrite it. Nothing in two listings can tell, and the product owner decided (2027-01-01) that the newer time wins without a question. The 60 s rule covers only two-way sync with a side that keeps no times. The setup step shows a note when one side cannot keep modification times.
- **Daylight saving time and unknown zones**: where times are in UTC with a known zone, daylight saving has no effect. FAT and exFAT volumes store local time, and FTP `LIST` output has no zone. For a pair with equal sizes where either side is such a file system, a time difference that is a whole multiple of 30 minutes (within the tolerance) of at most 14 hours is treated as identical. With different sizes the undetermined rule of section 9.7 applies.
- **Imprecise times**: minute or day precision widens the tolerance (section 9.7). The FTP backend can refine a listing time with `MDTM` or `MLST`; `SyncEngine` asks for a refined `stat` only for pairs with equal sizes and a listing time of minute or day precision, if the times differ within the coarse tolerance, or if the order is undetermined because a zone is not known and the difference is not a whole number of half hours.
- **Names in another encoding**: a name that is not UTF-8 does not match the same name in UTF-8. Mirror does not delete an item that exists only on the destination if its name is not UTF-8, nor, when the source folder has any name that is not UTF-8, if its name is not ASCII. These are conflicts with the reason `nameEncoding`.
- **Case**: section 18.3 step 3. Copying to a case-insensitive side never overwrites a name that differs only by case without the user choosing an action for that conflict.
- **Symbolic links**: never followed. Two links are identical when their target texts are equal. A link is copied as a link where the destination supports links and is otherwise skipped with a reason.
- **Deletions**: on a local side, deleted items go to the Trash when `trashLocalDeletions` is on (the default) and the volume has a Trash; otherwise, and always on remote sides, deletion is permanent. The preview states the number of permanent deletions and the UI confirms them explicitly (design-spec section 13.2). Whether Finder's "Put Back" works for them is open (spike S5).
- **Empty directories** are created and, in Mirror mode, deleted like any other entry.

### 18.6 Execution

The app submits `syncExecution(plan:overrides:)`, where the overrides are the rows whose action or checkbox the user changed. `SyncEngine` turns the plan into one job (one group in the queue) of priority class sync. The engine looks the plan up when the request arrives, so a `discardSyncPlan` or the end of the session after it does not stop the job. The plan goes once the queue has accepted the job; if the submit fails, for example because an override names an entry that does not exist, nothing changes and the plan stays. A plan becomes a job only once: a second submit fails with `other("EngineService", 3)`. The journal keeps the items and the `SyncSpec`, so the job goes on after a crash without the plan:

1. Order: folders to copy first, then files and links, then deletions. No deletion starts before all copies have ended. Each entry with an action is one item, also a folder that exists on one side only; an entry with the action skip makes none. A `typeMismatch` replacement deletes immediately before its own copy, and only after the source has been looked at again and could be read.
2. **Revalidation**: immediately before acting on an entry, the engine looks at both sides again, without following links, and compares them with the snapshots in the plan: kind, size, time, link target and ETag, as far as both are known. Two precise times must be equal; the tolerance of section 9.7 applies only if one is coarse or has no zone. If exactly one has no zone, as when an FTP server without `MLST` lists in its own zone and `MDTM` answers in UTC, they are also equal when they differ by a whole number of half hours up to 14 hours, or, for a time with only a day, by up to 14 hours more than the day. A file that was changed by exactly such a step and kept its size is therefore not noticed on those servers. The date of a folder does not count. An entry that has changed, appeared or disappeared is `skipped` with a warning code, and nothing else is affected. If a side cannot be read, the item fails and nothing is touched. This makes an old plan safe to run; the UI warning about plans older than 10 minutes is advice only.
3. A folder that is one entry is counted again with the exclusions, by the same code as in the comparison, before it is copied or deleted. Any difference from the plan skips it: the counts must be equal, and so must a digest of the name, kind, size, time and link target of every item in it, so a file that was renamed, moved or replaced by an older one of its size is noticed. Limits: a change that keeps the size and the time of a file, as far as the listing shows them, is not noticed; neither is one below an excluded folder.
4. Local deletions go to the Trash if `trashLocalDeletions` is set and the file system has one. If the Trash fails, the item fails; nothing is then deleted for good. An item on another disk inside the synced folder, which has no Trash although the synced folder has one, is skipped (`noTrash`): the app tells the user what goes to the Trash by the synced folder. A folder that is deleted for good is never removed recursively: the engine saves the checked listing in the journal, removes exactly those items, files first, and then the folders from the deepest up. Anything new in it therefore survives. A file that is edited after that check is deleted with the folder.
5. A copy replaces only a file that is still the one in the plan, and uses the temporary-name rule, verification and retries of this document. A destination that is changed while a long copy runs, after the last look, is overwritten. No item of a sync asks a question: whatever would be a conflict is skipped. Partial data of its own that may not be resumed is discarded, and the copy starts again once.
6. An override that could lose something is refused (`SyncPlanEntry.allows` in `EngineProtocol`, which the app asks too): a deletion or replacement of an entry with the reason `containsExcluded` or `nameEncoding`, of a folder with excluded items or unknown contents; anything for an unreadable entry; a folder onto a folder; a copy of what cannot be copied (`linksUnsupported`, `linkTargetUnknown`, `notCopyable`); an action whose source is missing. The app also offers no copy of an item out of a folder that Mirror keeps and the other side does not have: only the folder itself can be copied back.
7. After a pause, a lost connection or a crash, an item is looked at again. A half-removed folder goes on only if everything left is in the saved listing and unchanged. A `typeMismatch` whose old item is gone goes on with the copy. **Retry failed** looks again too.
8. Errors are collected as for any job (section 13).

| Warning code (`SkipReason`) | Meaning |
|---|---|
| `changedSinceComparison` | The item changed, appeared or disappeared on either side since the comparison. |
| `excludedItemAppeared` | The folder now holds an excluded item that it did not have. |
| `overrideRefused` | The chosen action could lose something, or is not possible. |
| `noTrash` | The synced folder has a Trash, and the disk of the item in it has none. |

## 19. Remote editing

An **edit session** is the state for one remote file opened in an external editor. Sessions live in `AppCore` (architecture section 3).

```swift
struct EditSession {
    var id: UUID
    var remote: Location
    var localFile: URL                // inside the cache directory
    var baseline: Snapshot            // remote size, modification time, ETag at the last download or upload
    var lastUploaded: LocalStamp?     // size and modification time of the local copy at the last upload
    var editor: EditorApp             // bundle identifier and name
    var state: State                  // downloading, watching, uploading, conflict, failed
}
```

Flow:

1. **Open.** `AppCore` sends `fetchToCache(location, purpose: .edit)`. The engine runs an interactive-class job that downloads the file into the cache (section 15) and returns the local path and the remote snapshot, which becomes the `baseline`. A symbolic link is resolved by the app first, so that the upload changes the file and does not replace the link; a folder is refused.
2. **Launch.** The app starts watching and opens the local file in the app chosen in Settings (Editing, "Edit files with"), for every type of file. Without a choice, or when that app is no longer on the Mac, it is the app that edits files of the type by default, or else TextEdit. A file that is being edited goes to the app that has it open, while that runs, also when the setting has changed. A terminal is never used and cannot be chosen: it would run a `.command` file instead of showing it. An app counts as one when it declares the role Shell for a document type. Scripts of a shell and programs go to the editor of plain text, because other terminals say that they edit such files. Two places that lead to one file share its session.
3. **Watch.** The app watches the directory that contains the cached file, not only the file, because many editors save by writing a new file and renaming it over the old one. After the last change event it waits 500 ms; if the file's size or modification time then differs from `lastUploaded` (or from the downloaded state when nothing was uploaded yet), it submits an upload. A connection that was closed because nobody used it is opened by the upload. Without any other connection the session is `failed` instead, and the upload follows when the connection is back. A save that arrives while an upload is running marks the session dirty; one further upload follows when the current one ends. At most one upload per session runs at a time.
4. **Upload.** The job is `uploadEditedFile(cachedFile, destination, baseline, ifRemoteChanged: .ask)`. The engine takes a fresh `stat` of the remote file and compares it with `baseline` (size, modification time within its precision, ETag where both have one).
   - Unchanged: the engine uploads with the temporary-name rule and the job's verification level, then takes a new `stat` and returns it as the item's `resultSnapshot`. The app stores it as the new `baseline`. The file keeps the permissions that it has on the server. Where the server cannot set them, the file is saved all the same, without an error.
   - Changed, but to the size and content of the local copy: that is no conflict, and the item is done without an upload.
   - A folder in the place of the file is an error and never a question.
   - The engine gives the job the conflict policy `overwrite`, whatever its sender says: the changed file is the only question of an upload. What is left of an interrupted upload of an earlier save is removed without one.
   - Changed, or the remote file is gone: the item enters `needsDecision` with kind `remoteChanged` and nothing is uploaded. The choices are **Overwrite** (the upload runs with `.overwrite`; decision `replace`) and **Discard Mine** (the app fetches the remote file with `discardingChanges`, takes a new baseline, and then answers `skip`; if the fetch fails, the changes and the question stay; if the server has the file no more, the session ends). Overwrite counts only for the file that the question was about: if that has changed again when a failed upload is retried, the item asks again. There is no Compare yet.
   - The question shows in the banner of every pane on that server and not as a sheet by itself. It counts for the badge of the Transfers panel, whose Resolve… opens the sheet. Any other question of the upload shows like that of every job; meanwhile the session is `failed`, and Skip for it discards nothing.
5. **Failure.** A failed upload follows the retry policy. After the attempts are used up the session is `failed`; the local copy is untouched and the app retries when the connection returns or the user chooses Retry Now. After a reconnect the check of step 4 runs again.

The check and the upload are not one atomic step: another client can change the remote file between them. v1 accepts that window for every backend. Conditional writes (WebDAV `If-Match`, [research/ftp-s3-webdav-archives.md](research/ftp-s3-webdav-archives.md) section C) are not part of the `FileSystem` contract.

A copy that is missing is looked for once more 500 ms later, because some editors move the old file aside before they write the new one. When an upload ends and the copy has changed meanwhile, the next one also waits 500 ms. If its job leaves the queue, the session is `failed` and Retry Now submits a new one.

**End of a session.** A session ends when:

- the user chooses Stop Editing;
- the editor application quits (this is the only form of "the editor closed the file" that the app can observe reliably; closing one document inside a running editor cannot be detected in general);
- the user disconnects the connection or quits the app.

In each case, if the local copy has changes that are not uploaded, the app asks Upload, Discard or Cancel first; quitting and disconnecting wait for the uploads the user chose, and do not go on if one fails or has a question. When the editor quits nobody is asked: the changes are uploaded and then the session ends. Discard covers the copy as it was at the answer, not a later save. When the app quits without an engine, it removes a discarded copy itself, because a request would launch the engine. Then the cache entry is deleted with `removeFromCache` (section 15). Sessions are also written to `Remote/edit-sessions.json` in the cache directory after every state change, so that after a crash of the app the next launch can offer, for each session with changes not uploaded: Upload, Discard, Show Local Copy. A session without such changes goes on if its editor still runs, and ends otherwise. Until the next launch has looked at them, which takes the list of the transfers, they stay in the file, also when the app quits before that. Esc while a lost connection is made again ends no session.

## 20. Batch rename

### 20.1 Rename plan

The plan is computed in `AppCore`; nothing touches the file system until the user confirms. Input: the selected entries of one directory in the pane's current sort order, and an ordered list of rules. Each rule transforms the name produced by the rule before it. The extension is left alone unless a rule targets it, and only Change case can: the other rules work on the name without its extension. The extension is what follows the last dot, unless that dot is the first or the last character; a folder has none.

| Rule | Parameters |
|---|---|
| Replace text | Find, replacement, plain or regular expression (ICU syntax, capture groups as `$1`), case-sensitive or not |
| Add text | Text; before or after the name |
| Number (counter) | Start value, number of digits (zero padded), position (before, after, or replacing the name), separator. Numbers follow the pane's sort order and count every selected item, also one whose name the other rules leave alone. Replacing the name keeps the extension. |
| Change case | lower case, upper case, title case; applied to the name, the extension or both. Case is changed with a fixed POSIX locale. Title case makes the first letter of each word upper case and the rest lower case; a word starts at the beginning and after white space, `-` or `_` (not after an apostrophe or a digit, as `capitalized` would) |
| Insert date | Source (modification or creation date), format (default `yyyy-MM-dd`, formatted with a fixed POSIX locale in the Mac's time zone), position (before, after, or replacing the name, without a separator: the format can end with one). An item without that date keeps its name |
| Remove characters | From the start or the end; count |

A "pattern" such as `Holiday-001.jpg` is built from these rules (a Number rule that replaces the name, an Add text rule before it); there is no separate pattern language in v1.

The preview lists every item with its current and new name and marks problems. The Rename button is disabled while any problem exists:

- two items of the batch get the same new name ("Duplicate name"), compared under the directory's case rule; names that differ only in their Unicode form count as the same, because the engine refuses such pairs (section 20.2);
- a new name equals an existing entry of the directory that is not itself being renamed away ("Name already exists in folder"), compared in the same way. Every entry of the pane's listing counts, hidden ones too, also when they are not shown; an item of the batch whose name does not change keeps its name taken. Items that swap names are no problem;
- the new name is empty, is `.` or `..`, contains `/` or a NUL byte, or is longer than 255 bytes in UTF-8;
- the old name has bytes that cannot be read as text, and the new name still has the replacement character U+FFFD in their place ("Name has unreadable characters"): the rename would lose those bytes for good;
- a regular expression does not compile. Its rule shows the app's own text ("Unmatched parenthesis" when the brackets do not pair up, otherwise "Not a valid regular expression"), never the system's error. A pattern can take very long on an ordinary name, so a match is stopped when a newer rule replaces it or the sheet closes.

When the folder's listing changes while the sheet is open, the problems are computed again against the new listing. Items whose name does not change are left out of the job. Each new name is made into a `FileName` with the file system's `makeName` before the job is submitted.

### 20.2 Execution

The app submits one job: `renameBatch(directory:renames:)`. Each pair becomes a `rename` item executed with `rename(from, to, overwrite: false)`. The engine never overwrites in a batch rename: if a target name is taken at execution time, by a file that appeared after the preview, the item fails with `alreadyExists`. Two pairs with the same new name, also if only the Unicode form differs, are refused with `alreadyExists` when the job is submitted. If new names differ only in case and the file system says that case does not count, every item fails (`TransferEngine` 12) before anything is renamed.

### 20.3 Swaps and chains: two phases

New names may be names that other items of the batch hold now (`a → b` together with `b → a`, or `1 → 2, 2 → 3`).

1. The engine builds a graph with an edge from each item to the item that currently holds its target name: the same bytes, or else a name that differs only in case or Unicode form. An item waits until that one has ended or has its temporary name. Items without an edge run side by side.
2. Chains (`1 → 2 → 3`, where the last target is free) are executed from the free end backwards: first `2 → 3`, then `1 → 2`. No temporary name is needed.
3. Each cycle is broken with one temporary name. **Phase one**: one member is renamed to `.cfm-rename-<first 8 hex digits of the job id>-<item id>` (with `-2`, `-3` and so on added if that is taken). The name and the `step` `renamedToTemp` are saved before the rename. The item is then `pending` until the rest of its cycle has ended. The rest of the cycle is then a chain and is executed as in 2. **Phase two**: the parked member is renamed from the temporary name to its target.
4. A rename that changes only the case of a name is tried directly ([local-files.md](local-files.md) section 5.5), and goes through a temporary name if the file system answers `alreadyExists`. One that changes only the Unicode form always goes through a temporary name, because case-sensitive APFS reports success for the direct one and changes nothing.
5. If phase two fails, the engine renames the parked item back to its original name; if that also fails, the item is `failed` with the warning `keptTemporaryName`, whose text gives the beginning of the temporary name, and Retry goes on from there. After a lost connection or another interruption the engine does not go back, because the rename may have been done.
6. If the job is cancelled while a file has its temporary name, the clean-up (section 14.3) takes the cycle back: each item that was renamed and still has its saved size and date gets its old name, the last one first, and then the parked file. If the old name stays taken, the parked file gets its new name if that is free. Otherwise, or if the server refuses, it keeps the temporary name with the warning `keptTemporaryName`, and the next start of the queue tries again. The renamed items of such a cycle become `cancelled` in the same write as the job, so that Undo and the counters never take them for renamed. One that turns out to keep its new name becomes `done` again after the clean-up; Undo does not offer it. Items outside such a cycle keep the state `done`.
7. If the user removes a failed job while a file has its temporary name, the file first gets its old name, or its new one if the old one is taken. The items that are done stay renamed. The limit on the number of jobs (section 5) leaves such a job alone, because only its rows know the names of the file.

A failed item does not stop the batch, except that items of the same chain behind it fail with the reason "blocked by an earlier failure" (`TransferEngine` 11), unless their new name is free by then. Items already renamed stay renamed. The sheet offers "Retry N Failed" (section 13).

### 20.4 Undo

A batch rename on the local file system is undone as one step (section 17): the reverse pairs of the succeeded items form a new batch, with the same two-phase handling. Batch renames on remote file systems are not undoable in v1.

## 21. Performance targets

Each target is measured on a current Apple silicon Mac with an internal SSD; remote targets use the container servers of [testing.md](testing.md).

| # | Target | How it is measured |
|---|---|---|
| P1 | Time from `submit` to the first byte written is at most 200 ms for a local job, whatever the size of the tree. | 500,000-file tree; timestamp of the first `jobProgress` with bytes |
| P2 | SFTP: one 5 GB file on a LAN, and the same with 80 ms of added latency, is within 10% of `/usr/bin/sftp`. | In spike S4 met with latency, open without it; then a benchmark test |
| P3 | SFTP: 20,000 files of 4 KiB are within 20% of `/usr/bin/sftp`, with the default number of running items. | Met in spike S4 with 4 at a time; one at a time took 1.6 times as long for uploads. `Perf_Transfer_SmallFiles` (`M3-T16`, uploads, release build, loopback, shared Mac): **missed** without delay, 20,000 files take 2.3 to 3.3 times as long as `put -r`; with an added round trip of 20 ms, 1,000 files take 0.8 times and 400 files 0.96 times as long, login included. Not measured on the reference Mac, and downloads not at all |
| P4 | Local copy across volumes (no clone) is within 10% of `/bin/cp` for one 10 GB file. | Benchmark test |
| P5 | Local clone copy of 10,000 files of 1 MiB on one APFS volume completes in at most 10 s. | Benchmark test |
| P6 | The journal sustains at least 5,000 item state changes per second. | Unit benchmark on `TransferEngine` with the in-memory `FileSystem` |
| P7 | Engine overhead per item (scheduling, journal, events), excluding I/O, is at most 1 ms of CPU. | Same benchmark |
| P8 | A job of 1,000,000 items keeps engine memory under 300 MB. | Memory high-water mark during the benchmark |
| P9 | Pause and cancel take effect within 1 s on every backend. | Fault-injection tests with a stalled server (toxiproxy) |
| P10 | After a killed engine, a queue of 100,000 pending items is scheduling again within 2 s of relaunch, for an engine that ran for at least 10 s (otherwise about 11 s, architecture section 5.1). | `Perf_Transfer_Recovery`: medians of 1.08 to 1.53 s from opening the journal to the first item, on a Mac that was not quiet (`M2-T18`). With the relaunch, `XPC_Engine_CrashRelaunch` measured 583 to 1,197 ms from the interruption to the reply of `listJobs`, for one job of 20,000 small files that was still being listed (debug build, `M2-T19`); the relaunch with 100,000 pending items has not been measured |
| P11 | Event traffic stays within 10 `jobProgress` per second per job, with 20 jobs active, without the app's main thread exceeding 5% CPU for event handling. | Met in S13 (at most 2.3%); `XPC_Engine_EventCoalescing` |
| P12 | Sync comparison of two local trees of 100,000 files each completes in at most 10 s by size and modification time. | Benchmark test |

## 22. Out of scope for v1

- Server-to-server transfers without passing through the Mac (FXP, SFTP `copy-data` between two servers).
- Transfers that continue after the app quits.
- Continuous, scheduled or background sync; sync that remembers earlier runs (and therefore deletion detection in two-way mode).
- Delta transfer (rsync-style), compression in transit, and splitting one file over several connections.
- Bandwidth schedules (the limit is one number).
- Pausing single items; reordering items inside a job.
- Undo for copies, permanent deletes, sync runs and anything with a remote end.
- Writing into archives.
- Conditional writes and locks for remote editing (`If-Match`, WebDAV `LOCK`); text diff for conflicts.
- Storing modification times or permissions in S3 object metadata.
- AppleDouble encoding of extended attributes and resource forks for remote destinations.
- Privileged (root) operations.
- Server-specific WebDAV upload resume.

## 23. Needs from the contract

An earlier draft of this document listed nine things it needed that [architecture.md](architecture.md) did not define. The contract now provides all of them; the body of this document uses the real contract. The numbers are kept because other documents refer to them.

| # | Need | Status |
|---|---|---|
| G1 | A `FileSystem` operation that creates a symbolic link. | Resolved: `createSymlink(at:target:)`, see architecture.md section 4.3. |
| G2 | `trash` should return the resulting path. | Resolved: `trash` returns the Trash path, see architecture.md section 4.3. |
| G3 | `copyWithinFileSystem` needs a way to report progress. | Resolved: the `progress` parameter, see architecture.md section 4.3. |
| G4 | A capability saying that a sink publishes atomically on `finish()`. | Resolved: `Capabilities.sinkPublishesAtomically`, see architecture.md section 4.4. |
| G5 | A way to ask a backend how many bytes of an interrupted write can be continued. | Resolved: `resumableWriteOffset`, see architecture.md section 4.3. |
| G6 | A capability and an operation for bulk delete. | Resolved: `Capabilities.bulkRemove` and `removeMany`, see architecture.md sections 4.3 and 4.4. |
| G7 | Capabilities per volume for the local file system. | Resolved: `capabilities(at:)` is asked per path, see architecture.md section 4.3. |
| G8 | Engine protocol messages for the queue and for sync plans. | Resolved: `listJobs`, `jobItems`, `retryFailed`, `reorder`, `prepareShutdown`, `syncPlanPage`, `discardSyncPlan`, see architecture.md section 5. |
| G9 | A system-library target for SQLite on Linux. | Resolved: `TransferEngine` may import SQLite3, through a `CSQLite` system-library target on Linux, see architecture.md section 3. |

### 23.1 Engine messages this document uses

The names are those of architecture section 5; `EngineProtocol` defines the payloads.

| Message | Kind | Used for | Section |
|---|---|---|---|
| `hello`, `updateSettings(EngineSettings)` | request | The application-wide settings: running items, speed limit, resume interrupted transfers, completed transfers, cache size, quarantine, and the three of [protocols.md](protocols.md) section 2.1. `hello` carries them, and `updateSettings` sends all of them again when one changes. | 4.1, 4.4, 14.2, 14.3, 15 |
| `submit(JobSpec)` | request | Every job. The reply carries the `JobID`. If the app cancels the request, the engine may have accepted the job; the app then learns of it from its first event and from `listJobs`. The commands for the queue are carried out in the order in which they arrive. | 2 |
| `pause(JobID)`, `resume(JobID)`, `cancel(JobID)` | request | Pause, resume and cancel. Pause All and Resume All are the same requests sent for every non-terminal job. | 5 |
| `reorder(JobID, before:)` | request | Moving a queued job before another job of its priority class that has not ended, or to the end of the class; changes `queuePosition`. Has no effect on a job that is not `queued`. | 2.2 |
| `resolveConflict` | request | The answer to `conflictRaised`: job id, item id, decision, "apply to all" flag. | 9 |
| `retryFailed(JobID)` | request | Retry failed items. | 13 |
| `removeJobs([JobID])` | request | Removes terminal jobs: Clear Completed, or one job. | 5 |
| `listJobs` | request | Queue restore at launch and after an engine restart; returns every job in the journal with its full `JobSpec`, its counters, once it is terminal its summary, and the `revision` at the time of the reply: a `jobStateChanged` whose `revision` is not higher is ignored. The journal does not keep it. An empty reply has none. About 200 bytes for each source: 1,000 jobs of one source are 0.8 MB, one job of 100,000 sources is 20 MB and takes seconds. So ask at launch and after a restart, not repeatedly. | 16 |
| `jobItems(JobID, page)` | request | Item rows beneath a job row, in pages of 200. | 12 |
| `fetchToCache(Location, purpose, discardingChanges)` | request | Quick Look, remote editing, opening a remote archive. The engine runs it as a `fetchToCache` job and replies with the local path and the remote snapshot. The `JobID` of that job is the id of the request, so the app can follow its `jobProgress`; it is stopped with `cancelRequest`, not with `cancel(JobID)`. | 15, 19 |
| `removeFromCache(Location, purpose, discardingChanges)` | request | Ends one use of a cache entry, and deletes it after the last one: when the Quick Look panel closes, when an edit session ends, and at quit. | 15, 19 |
| `measureTree(Location)` | request | Recursive size and item count for the inspector and Calculate Size. It is not a job and does not appear in the queue: the engine walks the tree on the browse session (not with the lister of section 3: the walk keeps only the folders still to be listed and writes nothing to the journal), never follows symbolic links, sends running totals as `measureTreeProgress` events, the first after the first batch and then at most 4 per second, and then the total, and stops when the app sends `cancelRequest(requestID)`. Unreadable directories are counted and reported with the total. | 3 |
| `syncCompare(SyncSpec)` | request | Starts a comparison; `syncCompareProgress` events, then the `SyncPlan` header. | 18.3 |
| `syncPlanPage(PlanID, page)` | request | Entries of a plan, in pages of 500. | 18.2 |
| `discardSyncPlan(PlanID)` | request | Frees a plan the user abandoned. | 18.3 |
| `cancelRequest(requestID)` | request | Stops a running request, in this document `list`, `measureTree`, `fetchToCache` or `syncCompare`. `EngineClient` sends it for every request whose task is cancelled. | 15, 18.3 |
| `prepareShutdown` | request | Orderly quit. | 16 |
| `jobProgress`, `jobStateChanged`, `conflictRaised`, `logLine` | event | Section 12. | 12 |
| `queueProblem` | event | The journal was replaced or is unavailable, or the cache is unavailable. | 13, 14.3, 15 |

The other requests of architecture section 5 are not used by this document and are specified elsewhere, under exactly these names: `connect`, `disconnect`, `list`, `stat`, `capabilities` and `listSSHConfigHosts` in [protocols.md](protocols.md); `makeName(FileSystemID, String)`, which is how the app's `RemoteFileSystem` proxy implements `FileSystem.makeName` for a name the user typed (new folder, new file, rename, batch rename) before the name is put into a `JobSpec`, in [ui.md](ui.md) section 2.5; `openTerminalInfo(ConnectionID)`, `terminalOpened(ConnectionID)` and `terminalClosed(ConnectionID)` in ui.md section 9.7; `probeFullDiskAccess` in [local-files.md](local-files.md) section 11.2; `listKnownHosts` and `forgetKnownHost(entry)` in [security.md](security.md) section 6.3; `recentLog(limit)` in security.md section 11.2.

## 24. Decisions made while writing

Approved by the product owner on 2026-12-28, except the wording of decision 24 and decision 28, which come from `M2-T13`.

These were not settled by the approved decisions; the simplest option was chosen.

1. Priority classes are derived from the operation; the UI cannot set them. The interactive class has one reserved slot and may pre-empt a resumable item on its connection.
2. A small file is at most 256 KiB; a batch is at most 64 items or 16 MiB.
3. Expansion back-pressure: the lister stops at 10,000 pending items and continues below 5,000.
4. Retry numbers: 5 attempts, counting the first; 1, 2, 4, 8 s with ±25% jitter; counter reset after 8 MiB of progress; 120 s stall watchdog. Waiting for a connection consumes no attempts.
5. `insufficientSpace` and `quotaExceeded` pause the job instead of failing every remaining item.
6. Where rename is not atomic, an existing destination is replaced through a `.cfmold` name and not by delete-then-rename.
7. Direct mode (writing to the final name) is a per-connection option the user must accept; the engine never falls back to it silently.
8. Resume always continues at the exact size of the partial data; local partial files are discarded only when the Mac restarted after an unclean engine shutdown.
9. Time comparison: tolerance of at least 2 s; an unknown zone makes differences up to 14 hours undetermined; undetermined counts as "not newer".
10. Keep-both names are `name 2.ext`, `name 3.ext`, with the listed double extensions kept together.
11. "Apply to all" is remembered per job and per conflict kind. Type mismatches and case collisions are never resolved by an overwrite policy.
12. Symbolic links are copied as links where the destination supports them and skipped with a warning where it does not; they are never followed.
13. Verification mismatch: one automatic retry from zero, then failure; the mismatching data is deleted.
14. Permissions are preserved by default only between local volumes.
15. Speed is a 5 s window, time left a 20 s window.
16. Journal retention: at most 1,000 terminal jobs, of which completed ones leave first; item rows reduced to failures after 7 days.
17. Cache cap 2 GiB, least-recently-used eviction, 7-day cleanup at engine start.
18. Three engine crashes within 60 s stop automatic relaunch.
19. The undo stack is in `AppCore`, 20 levels, not persisted. Local new folder, new file and new symbolic link are undone by moving the created entry to the Trash; a local attribute change is undone from the old values the engine recorded.
20. Sync: names are matched by raw bytes, then case-folded, then NFC-normalised; the `sizeOnly` comparison from the design spec is included; plans are revalidated item by item at execution; the fixed exclusion list of section 18.4.
21. Edit sessions end when the editor application quits, since closing a single document cannot be observed; sessions are mirrored to `edit-sessions.json` for crash recovery.
22. Batch rename has no pattern language; patterns are composed from the rule list of the design spec. Cycles use one temporary name each.
23. New empty files, new symbolic links and attribute changes are `JobSpec` variants (`createFile`, `createSymlink`, `setAttributes`) run on the browse session; a drop that makes several links is one `createSymlink` job.
24. Each item that creates or trashes something is refused in a pre-flight check, before any of its bytes move, when the destination's capabilities or the backend rule out the operation.
25. `removeMany` is called with at most 1,000 paths; `jobItems` pages hold 200 items and `syncPlanPage` pages 500 entries.
26. Quit When Transfers Finish keeps the app running without windows until no job is active, then shuts the engine down with `prepareShutdown`.
27. Prepared transfers and saved lists live in the app and become ordinary jobs at Go; the engine and the journal do not know them. Saved lists hold copies only (section 5.1).
28. A move that would replace a file which can be its own source is skipped with the warning `sameFile`, or refused with `alreadyExists` where the sink publishes (section 6.3). The price of the second is that a different file with the same size and date on a publishing sink is refused too.
29. An upload on a server is the item's own only if its id is in the journal. After a lost answer, a sink that publishes is believed for a move or a replacement only when the content of the object equals the source, which reads the object once more (section 14.3).
