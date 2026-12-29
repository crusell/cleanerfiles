# 0013: Transfer engine: streaming through the engine, temp-then-rename, journal

## Status

Accepted, 2026-12-28.

Spike S13 passed with changes, and S4 passed in part. Pending are large files without latency in S4 and the manual steps of S5 (Finder's "Put Back", Full Disk Access with a grant). The decision stands; S5 can change the handling of the Trash.

## Context

CleanerFiles copies, moves, deletes, renames and synchronises files between any two of its backends: local volumes, SFTP, SCP (limited mode), FTP and FTPS, S3, WebDAV, and read-only archives. [architecture.md](../architecture.md) fixes the frame this decision lives in:

- All mutating operations and all network I/O happen in the engine process (`CleanerFilesEngine.xpc`). The app only submits jobs and shows their state.
- Every backend implements the same `FileSystem` protocol with `ByteSource` and `ByteSink` for content, and describes itself with `Capabilities`.
- The engine dies when the app quits, and it can crash independently of the app.

Within that frame we had to decide how bytes move, how an interrupted transfer is kept from looking complete, how work survives a crash, and how the features built on transfers (folder sync, remote editing, batch rename) use the same machinery. The requirements that drove the decision:

1. A user must never find a half-written file under its real name, locally or on a server.
2. Queued and partly finished work must survive an engine crash, an app crash and a relaunch.
3. A large tree must start transferring immediately, not after it has been counted.
4. One code path for conflicts, retries, verification and progress, whatever the two backends are.
5. Memory use must not grow with file size or tree size.

The full specification is [transfers.md](../transfers.md). This record states the decision and why.

## Decision

1. **The engine owns every mutating operation, local ones included.** The module `TransferEngine` runs them. The app describes work as a `JobSpec`; the engine expands it into items (one per file, directory or symbolic link). Both ends of every transfer are in the engine, so file content never crosses XPC.

2. **Transfers are a bounded streaming loop.** The engine reads from a `ByteSource` and writes to a `ByteSink` in fixed chunks, 256 KiB by default, one chunk in flight per item; the next read waits for the previous write. Remote-to-remote transfers stream through the Mac. Server-to-server transfer (FXP) is not used in v1.

3. **Same-file-system copies avoid the loop** when the `copyWithinFileSystem` capability is present: APFS clone locally, `CopyObject` on S3, `COPY` on WebDAV.

4. **Temporary name, then rename.** Uploads and downloads write to `.<name>.cfmpart` in the destination directory and are renamed to the final name after verification. The temporary file is also what a resumed transfer continues. Fallbacks:
   - Where rename over an existing file is not atomic (`atomicRename` false), the existing file is first renamed aside to `.<name>.cfmold`, then the new file is renamed in, then the old one is removed; the sequence is journalled so it can be finished or undone.
   - S3 has no rename and publishes an object only when the upload completes, so it writes to the final key; the parts of the multipart upload are the partial file.
   - Where a server allows neither dot-names nor rename, the user can switch a connection to writing directly to the final name. The engine never does this on its own.

5. **A journal in SQLite, owned by the engine.** `Transfers/journal.sqlite` (system SQLite library) records jobs, items, the directories still to be listed and open conflict questions. After a crash or relaunch the engine reads the journal, checks what actually happened to each interrupted item, and continues. Partial data that an unclean end leaves in doubt is marked in the journal and copied again from zero; a published file in doubt is compared by content, but only on this Mac. After a refused write the queue halts, and the journal is opened again without a new process.

6. **Trees are expanded breadth-first while transferring.** Items become runnable as they are discovered; totals are marked as estimates until listing is complete.

7. **One scheduler.** At most 4 items run at once (plus one slot reserved for interactive work); each connection limits its own transfer slots through the pool; small files are batched. Priority is interactive fetches and edit uploads, then user jobs, then sync.

8. **Uniform policies.** Conflict policy (ask, skip, overwrite, overwrite if newer, keep both, resume), retry (only `VFSError` cases marked retryable; 5 attempts; exponential back-off with jitter), verification (none, size, checksum, read-back; default size) and attribute preservation are decided from `Capabilities` and `VFSError`, never from the backend type.

9. **Features built on the engine.**
   - **Sync** (`SyncEngine`): modes one-way, two-way and mirror; always compare, then show a plan the user confirms; comparison by size and modification time with respect for timestamp precision, or by checksum where both sides share an algorithm; deletions go to the Trash locally and are permanent remotely, with an explicit warning; presets live in `ConnectionStore`. No continuous or scheduled sync in v1.
   - **Remote editing**: the engine downloads to the cache directory, the app opens the editor and watches the file, and each save submits an upload job that first compares the remote file with the state recorded at download.
   - **Batch rename**: the plan is computed and previewed in `AppCore` and executed as one job of rename items, never overwriting, with a temporary name to break swaps.

10. **Undo** covers local operations only, as inverse jobs submitted by `AppCore`: move, rename, trash, the creation of a folder, an empty file or a symbolic link, and an attribute change. architecture.md section 5 makes attribute changes, new empty files and new symbolic links `JobSpec` variants that are "journalled, undoable where local"; the full variant list and the undo rules are in [transfers.md](../transfers.md) sections 2.1 and 17.

## Alternatives rejected

| Alternative | Reason for rejecting it |
|---|---|
| The app performs local file operations itself and uses the engine only for remote ones. | Two implementations of conflicts, progress, cancellation and recovery, and a local-to-remote transfer would have one end in each process, forcing file content across XPC. The architecture already rules it out. |
| Server-to-server transfer (FXP for FTP, or running `scp` on one server towards the other). | Works only for some FTP server pairs, is commonly disabled as a security risk, gives no progress the engine can trust, and has no equivalent between different protocols. |
| Writing directly to the final name and deleting on failure. | A crash or lost connection leaves a truncated file that looks complete; an existing file is destroyed before the new one is known to be good. Kept only as an explicit per-connection option. |
| Writing temporary files in a separate staging directory. | A rename across directories may cross file systems or quotas on the server and then is no longer a cheap rename; the staging directory needs permissions the user may not have. |
| Keeping the queue in memory, or in a JSON or property-list file rewritten on change. | Memory does not survive a crash. Rewriting a file for each state change does not scale to hundreds of thousands of items and can be torn by a crash; SQLite gives atomic commits and indexed queries without a new dependency. |
| Core Data or SwiftData for the journal. | Not available on Linux, where `TransferEngine` must build and be tested; more machinery than four tables need. |
| Listing the whole tree before starting, to show exact totals. | A tree with a million files on a slow server would show no progress for minutes. Estimates that firm up are the better trade. |
| Putting recursive copy and delete into the `FileSystem` protocol. | Each backend would implement its own progress, conflict handling and cancellation. Rejected in the architecture; recorded here because it shapes the engine. |
| Unbounded or per-file-sized buffers, or reading whole files into memory. | Memory would grow with file size; a fast source and slow destination would exhaust it. |
| Sync without a confirmed preview, or continuous sync. | A sync that deletes without showing what it will do is the most dangerous operation in the product. Continuous sync needs a process that outlives the app, which v1 does not have. |
| Two-way sync that deletes, using a stored record of the previous run. | Needs a per-pair database and careful handling of renamed roots and changed clocks. Deferred; two-way in v1 never deletes. |
| Verifying every transfer by checksum by default. | Not every backend can hash on the server, and where it can the cost is a second pass over the data. Size is the default; checksum is one setting away. |
| Undo for remote operations and copies. | A remote operation cannot be reliably inverted (other clients, no Trash); undoing a copy is a delete. The design spec asks for remote undo of batch rename; this record limits v1 to local. |

## Consequences

Good:

- One engine handles every pair of backends. Adding a backend adds no transfer logic.
- A crash at any point leaves either the old file or the complete new file under the real name, except in the documented non-atomic window on servers without atomic rename, which the journal repairs.
- Work resumes after relaunch without the user rebuilding the queue.
- Memory is bounded by chunk size and by the cap on pending items, not by data size.

Costs and risks:

- Remote-to-remote transfers use the Mac's bandwidth twice.
- Temporary files are visible on servers to other clients while a transfer runs, and stale ones remain if the app never returns to clean them up.
- Servers that forbid rename or dot-names need the direct mode and lose the guarantee.
- The journal is a second source of truth beside the file systems; recovery must always check reality before trusting it.
- The engine cannot continue transfers after the app quits ([ADR 0001](0001-process-model-xpc-engine.md)).
- The design needs additions to the contract (a call to create symbolic links, a resulting path from `trash`, progress from `copyWithinFileSystem`, a capability for atomic publication, a resumable-offset query, bulk delete, per-volume capabilities, several engine messages). They are listed in [transfers.md](../transfers.md) section 23 and are open until the architecture document adopts them.

## Spikes

| Spike | What it settles for this decision | If it fails |
|---|---|---|
| S4 | That the streaming loop over our own SFTP codec reaches within 10% of `/usr/bin/sftp` on a 5 GB file (LAN and 80 ms latency) and handles 20,000 small files acceptably. | Tune chunk size and pipelining depth; the fallback transport is covered by [ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md). |
| S5 | That the engine can move items to the Trash, that "Put Back" works for them, and that the engine has the app's file access. | Trash handling moves or changes; sync deletions on the local side follow. |
| S13 | That `XPCSession` carries 10 progress events per second per job for 20 jobs without loading the app, and that a killed engine recovers a 100,000-item queue within 2 s. | Lower the event rate; simplify the recovery scan. |

## Spike result

- **S13, 2026-12-28: passed with changes.** 20 and 50 jobs at 10 events per second lost nothing and cost the app at most 2.3% of one core. `send` gives no backpressure, so events are coalesced in the engine before they are sent. An engine killed after at least 10.5 s was back in 58 to 223 ms with a cut-down journal of 100,000 items; one that ends younger can take about 11 s, because launchd holds the relaunch. The recovery limit of 2 s therefore applies to an engine that ran for at least 10 s. With the real schema, 100,000 items go on 1.08 to 1.53 s after the journal is opened (`M2-T18`). Details in [ADR 0001](0001-process-model-xpc-engine.md).
- **S5, 2026-12-28: open for its manual steps.** `FileManager.trashItem` works from the engine, returns the path in the Trash and renames on a collision; undo by that path works, also after a restart, without Full Disk Access. The records that name the original place are written; whether Finder offers "Put Back" was not seen. Details in [ADR 0018](0018-local-file-operations.md).
- **S4, 2026-12-28: passed except for large files without latency, which are open.** With 80 ms of latency the loop of one chunk at a time over a pipelining codec is within 10% of `/usr/bin/sftp`. The backend asks for a chunk equal to its request size (261,120 bytes with OpenSSH, at most 8 MiB outstanding), because a 256 KiB chunk is split into a large and a 1 KiB write. For small files the round trips decide: 4 items at a time meet the target, one at a time does not. Numbers and limits of the test in [ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md).

## Result of M2-T18

Which partial data is distrusted: after a restart of the Mac, or if its boot time is not known, that of every unfinished item; otherwise only remote files that were being written, under a temporary name or continued under their final one. Offsets that a server states stay trusted. Rejected: trusting the length of a remote file (a refused `WRITE` can leave a gap); reading published files back from servers (they have answered `finish`), except where a move could otherwise delete its source for another file; setting a journal aside for every error (a full or read-only disk leaves a good file).

## Sources

From [research/ftp-s3-webdav-archives.md](../research/ftp-s3-webdav-archives.md) and [research/ssh.md](../research/ssh.md), checked 2026-12-27, and [research/platform.md](../research/platform.md), checked 2026-12-27.

- RFC 959, File Transfer Protocol (`REST`, `APPE`, `STOU`): https://www.rfc-editor.org/rfc/rfc959
- RFC 3659, Extensions to FTP (`REST STREAM`, `SIZE`, `MDTM`, `MLSD`): https://www.rfc-editor.org/rfc/rfc3659
- `MFMT` (set modification time), Internet-Draft draft-somers-ftp-mfxx: https://datatracker.ietf.org/doc/html/draft-somers-ftp-mfxx
- FTP `HASH`, Internet-Draft draft-bryan-ftpext-hash: https://datatracker.ietf.org/doc/html/draft-bryan-ftpext-hash
- RFC 4918, WebDAV: https://www.rfc-editor.org/rfc/rfc4918
- RFC 9110 section 14.5, partial `PUT` is discouraged: https://www.rfc-editor.org/rfc/rfc9110.html#name-partial-put
- SabreDAV partial update with `PATCH`: https://sabre.io/dav/http-patch/
- Nextcloud chunked upload v2: https://docs.nextcloud.com/server/latest/developer_manual/client_apis/WebDAV/chunking.html
- Apache mod_dav 2.4: https://httpd.apache.org/docs/2.4/mod/mod_dav.html . That it accepts `Content-Range` on `PUT` is from general knowledge in the research note, **unverified**.
- S3 multipart resume through `ListParts`: confirmed by spike S10 on SeaweedFS; not run on AWS, R2 or B2 ([ADR 0008](0008-s3-handwritten-sigv4.md)). Reference implementation consulted: Soto, https://github.com/soto-project/soto/blob/main/Sources/Soto/Extensions/S3/S3%2Bmultipart.swift
- OpenSSH 9.0 release notes (`scp` uses the SFTP protocol by default; legacy protocol has no offsets): https://www.openssh.com/txt/release-9.0
- SFTP pipelining and request sizes (64 requests of 32 KiB in OpenSSH's client; effect of pipelining): https://daniel.haxx.se/blog/2010/12/08 . Protocol details beyond this URL are from memory in the research note, **unverified**.
- XPC services, `XPCSession` and `XPCListener` (macOS 14+; macOS 27 SDK, Xcode 27.1): https://developer.apple.com/documentation/xpc/creating-xpc-services
- Lifetime of a bundled XPC service (terminated with its client; may be relaunched after an interruption): Apple Developer Forums threads 847615 and 845944, known from search snippets; measured in S13: https://developer.apple.com/forums/thread/847615 , https://developer.apple.com/forums/thread/845944
- `FileManager.trashItem(at:resultingItemURL:)`: https://developer.apple.com/documentation/foundation/filemanager/trashitem(at:resultingitemurl:) . "Put Back" in Finder is **unverified**; its records are written (S5).
- SQLite: the research notes contain no source for it; the system library shipped with macOS 27 is used.
