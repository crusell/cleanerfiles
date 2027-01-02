# CleanerFiles: Local Files

Status: approved design, 2026-12-28; spike S5 is open for its manual steps ([roadmap.md](roadmap.md) task `M0-S5`). The read side of `LocalFS` is written (`M1-T08`); changes, file system events and the volume list are not.
Audience: an engineer or agent implementing the `LocalFS` module and the parts of `AppCore` and `PaneUI` that show local folders.

This document specifies everything about files on volumes mounted on the Mac. It builds on [architecture.md](architecture.md), which is the contract for module names, the `FileSystem` protocol, `Capabilities`, `VFSError` and the process model; those are referenced here and not redefined. The queue that runs local operations (jobs, conflicts, retries, the journal) is specified in [transfers.md](transfers.md). The decision record is [ADR 0018](adr/0018-local-file-operations.md).

Platform facts come from [research/platform.md](research/platform.md), checked on macOS 27.2.1 on 2026-12-27. Anything marked unverified there is marked **[unverified]** here.

Spike referenced (defined in [roadmap.md](roadmap.md) milestone 0):

| Spike | Questions | Sections that depend on it |
|---|---|---|
| S5 | (a) Does the engine process inherit the app's Full Disk Access and other privacy grants? (b) Which probe detects Full Disk Access on macOS 27? (c) Does Finder's "Put Back" work for items the engine moves to the Trash? (d) To which process are privacy prompts attributed when the engine touches a protected folder? | 5.6, 11 |

## 1. Who does what

**Local file system** means every volume mounted on the Mac, including external drives and network shares, whether Finder or the app mounted them (section 12.1). All of them are the one file system with id `FileSystemID.local`.

Two processes use `LocalFS` (architecture section 2):

- **The app** uses it read-only: listing, `stat`, file system events, search, Quick Look, bookmarks, the volume list. This keeps browsing fast. The app never changes a file.
- **The engine** (`CleanerFilesEngine.xpc`) uses it for every change: copy, move, rename, make directory, trash, delete, and changes to permissions, flags and tags. The app submits a job or a request; the engine executes it.

A consequence is that privacy permissions matter for two processes. Section 11 covers that.

## 2. Listing

### 2.1 Enumeration and attributes

A listing has two tiers, so that a large folder appears at once and expensive attributes are read only for rows the user can see.

**Tier 1, bulk attributes**, read for every entry while the directory is enumerated with `getattrlistbulk(2)`, which returns many entries per system call without opening them. Where a volume does not support it, `readdir` and `fstatat` are used. The equivalent `URLResourceKey` is given for reference:

| Attribute | `URLResourceKey` equivalent | Fills |
|---|---|---|
| Name | `nameKey` | `Entry.name` |
| Object type | `isDirectoryKey`, `isRegularFileKey`, `isSymbolicLinkKey` | `Entry.kind` |
| Logical size | `fileSizeKey` | `Entry.size` (nil for directories) |
| Modification time | `contentModificationDateKey` | `Entry.modified`, precision `nanosecond` (or `second` on volumes that store no finer time, such as FAT, exFAT and HFS+), zone known |
| Creation time | `creationDateKey` | `Entry.created` |
| Mode, owner id, group id | `fileSecurityKey` | `Entry.permissions` |
| BSD flags (hidden, user-immutable, dataless) | `isHiddenKey`, `isUserImmutableKey` | `Entry.isHidden`; the well-known keys `backendSpecific["isLocked"]` and `backendSpecific["isDataless"]`, value `"1"` (architecture section 4.3) |
| File id and link count | `fileResourceIdentifierKey`, `linkCountKey` | Change detection when a folder is listed again. Not read yet: `Entry` has no field for them |

Entries are delivered through `list` in batches: the first batch after at most 200 entries so the first rows appear at once, then batches of 1,000.

- For a mount point or a firmlink (such as `/Users`), `getattrlistbulk` describes the folder underneath. These are asked for again with `fstatat`, as are records with an error or a missing attribute.
- An entry that vanishes during the listing is left out. An item that cannot be asked about for another reason (a mount point whose server is gone, or every item of a folder that may be read but not searched) is listed with its name, its kind and whatever else the listing itself returned, so that one item never hides the rest. A symlink whose target cannot be read has none, and a size that is negative is unknown.
- `stat` without following links uses the volume of the parent directory, so that it agrees with `list`.
- On a volume that ignores case, `stat` returns the letter case that is stored, not the one asked for. It asks for the name attribute, and looks through the parent folder only when the case differs and the attribute cannot be trusted: a file with several hard links can give the name of another link, a mount point gives the name of its volume, and exFAT gives accented letters in another Unicode form than a listing. If only the Unicode form differs, the name stays as asked for.

**Tier 2, lazy attributes**, read with `URL.resourceValues(forKeys:)` off the main actor, only for rows that are visible or about to be, and cached per entry until the entry changes. `LocalFS.lazyAttributes(of:)` reads them, except the icon; the choice of rows, the cache and `effectiveIconKey` belong to the caller. The two iCloud keys are requested separately: asked together with them, macOS 27.2 leaves out the tags.

| `URLResourceKey` | Used for |
|---|---|
| `isAliasFileKey` | Finder aliases (section 2.4) |
| `localizedTypeDescriptionKey`, `contentTypeKey` | Kind column, sorting by kind |
| `tagNamesKey` | Tags column, tag dots (section 7) |
| `isUbiquitousItemKey`, `ubiquitousItemDownloadingStatusKey` | iCloud status badge (section 5.8) |
| `totalFileAllocatedSizeKey` | "Size on disk" in the inspector |
| `effectiveIconKey` | Row icon; thumbnails in icon view come from `QLThumbnailGenerator` |

For a symbolic link, `Entry.symlinkTarget` is read with `readlink` during tier 1, and one extra `stat` that follows the link decides whether it is shown as a folder, a file or a broken link.

Names are shown as they are stored. The app does not hide extensions by itself and does not use localised folder names; "Show extensions" in Settings is a display option in `PaneUI`.

### 2.2 Hidden files

An entry is hidden when its name begins with a dot or it has the BSD hidden flag (this is what `isHiddenKey` reports). Hidden entries are always listed by `LocalFS` and filtered in `AppCore` according to View › Show Hidden Files (⇧⌘.), so switching the option needs no new listing. Temporary files of running transfers (`.<name>.cfmpart`, [transfers.md](transfers.md) section 6.3) begin with a dot and are hidden by the same rule.

### 2.3 Packages

A **package** is a directory that Finder presents as a single file, such as an application or a `.photoslibrary`. When `isPackageKey` is true the pane shows the entry as a file: it sorts with files, Return opens it with its default application, and it has no disclosure triangle. "Show Package Contents" in the context menu enters it as a folder. `Entry.kind` stays `directory`, and the well-known key `backendSpecific["isPackage"]` is set to `"1"` (architecture section 4.3; `AppCore` and `PaneUI` may read it, the engines never depend on it), because the engine copies, moves and deletes a package as the directory tree it is. In the transfer queue a package is one group row.

`isPackageKey` is read in tier 1. Because it costs time, a listing asks for it only for directories with a name extension or the Finder bundle bit; `stat` asks for every directory.

### 2.4 Symbolic links and aliases

- A **symbolic link** is listed as kind `symlink` with its target text. The row has the link badge. Return on a link to a folder navigates into it and the path bar keeps the link's path, not the resolved one. A link whose target is missing is shown dimmed with the kind "broken link". Copying, moving and deleting act on the link itself ([transfers.md](transfers.md) section 9.6).
- A **Finder alias** is a regular file that stores a bookmark to another item (`isAliasFileKey` is true and the entry is not a symbolic link). The row has the alias badge. Return resolves it with `URL(resolvingAliasFileAt:)` and navigates to or opens the target; if the target is on an unmounted volume, resolution may mount it. File operations act on the alias file itself.
- Hard links need no special treatment; the link count is available to the inspector.

## 3. Sorting

Sorting is done in `AppCore`, off the main actor, and is the same for local and remote panes.

| Sort key | Order |
|---|---|
| Name (default) | Natural order, below |
| Date modified, date created | By time; entries without one sort last when ascending, first when descending |
| Size | By logical size; directories and entries of unknown size count as missing: last when ascending, first when descending, by name among themselves |
| Kind | By the localised kind text, then by name |
| Tags | By the first tag's name in natural order; untagged entries last |
| Permissions, owner | Text order of the displayed value, then by name |

- **Natural order** is close to Finder's: numbers inside names compare by value (`file 9` before `file 10`), and case and diacritics are ignored at first. `AppCore` computes one key per name that gives the order of `String.localizedStandardCompare` in an English system, and calls `localizedStandardCompare` on `FileName.display` only for names with equal keys. Letters that Unicode does not decompose sort as their base letters (ø as o, æ as ae, œ as oe, ł as l, đ and ð as d, ħ as h). Everything else that is not ASCII after folding, such as þ, another script or a typographic dash, comes after z by its UTF-8 bytes. The order is the same in every system language, so å, ä and ö sort with a and o also in Swedish ([roadmap.md](roadmap.md) section 9). Entries that still compare equal are ordered by `FileName.raw` bytes, so the order is total and stable.
- **Folders first** is a setting, on by default. Packages count as files.
- Every key can be ascending or descending; the tie-break by name is always ascending.
- When a listing is refreshed, the selection and scroll position are kept by entry identity (file id on local volumes), not by row number.

## 4. File system events

The app keeps one FSEvents stream for the local directory that each visible pane shows; two panes in the same folder have one each. `PaneFolder` in `AppCore` owns it, together with the refresh rules below. Background tabs have no stream; they refresh when they become visible.

- The stream is created for the directory's path with `FSEventStreamSetDispatchQueue` (the run-loop variant is deprecated), with the flags for watching the root and for no deferral, and **without** per-file events: the app needs to know only that the watched directory changed. Events for deeper directories are ignored by comparing the event path with the watched path.
- **Coalescing**: the stream's latency is 0.25 s, but FSEvents makes many calls in a burst whatever the latency is, so `DirectoryWatcher` also joins changes itself: the first is delivered at once, later ones at most every 0.25 s. While its consumer is busy only the strongest change waits (root changed, then full listing, then changed). On a change the app schedules one refresh. A refresh is an incremental new listing compared with the current one by file id and name, so rows are inserted, removed and updated in place. At most one refresh runs at a time; the next starts no sooner than 0.25 s, or twice the duration of the previous refresh, whichever is longer, after the previous one finished. A folder that changes constantly therefore costs at most half of one core's listing time.
- Events flagged "must scan subdirectories", "user dropped" or "kernel dropped" cause a full new listing. This applies when the flagged path is the watched directory or a parent of it.
- A "root changed" event means the directory was moved, renamed or deleted. The pane follows a rename when the bookmark that it made beside the listing (`FolderBookmark`) still resolves (section 10), and then shows the resolved path; a folder that was moved to the Trash counts as deleted; otherwise it goes to the nearest existing parent and says so in the status bar. It is the last change of a watcher, whose stream then ends.
- An unmount gives no "root changed": measured on macOS 27.2 with an ordinary detach of a disk image, a watcher on the mount point gets only an ordinary change and a watcher on a folder in the volume gets nothing. The app therefore stops the watchers of a volume when the volume leaves the volume list (section 12).

**Fallback refresh.** FSEvents reports changes made by other computers on a network volume only if the server tells macOS of them (Samba does, measured on macOS 27.2.1), and may be absent on some volume formats. The following always apply as well:

1. A pane refreshes after every job that touched its directory (the engine's `jobStateChanged` events carry the changed directories, [transfers.md](transfers.md) section 12). This holds for every open column too; a hidden pane reads its folder again when shown.
2. A pane refreshes when its window becomes key if the last listing is older than 5 s.
3. For directories on volumes that are not local (`volumeIsLocalKey` is false), a visible pane refreshes every 10 s while the app is active. `DirectoryWatcher` reports this 10 s change itself; the app stops the watcher while it is inactive. When the app becomes active again, that watcher starts again and the folder is refreshed. A folder with an ordinary FSEvents watcher is not refreshed on activation, because its watcher went on; item 2 still applies to the key window.
4. View › Reload (⌘R) always performs a full listing.

## 5. Copy, move, trash and delete

All of this runs in the engine. The job model, conflict policies, retry and journal are in [transfers.md](transfers.md); this section specifies what `LocalFS` does for one item.

### 5.1 Common rules

- Paths are handled as file-system representation bytes; nothing assumes names are valid UTF-8.
- Items in iCloud Drive or another File Provider location (`isUbiquitousItemKey` is true or the path is inside a File Provider domain) are read, written, moved and deleted inside an `NSFileCoordinator` block. Plain local paths are not coordinated, because one coordination takes about 1.3 ms. Whether a path needs it is decided by its folder: a provider manages whole folders, so the parent answers for a file and for an item that does not exist yet, a directory also answers for itself, and a symbolic link that is read is judged by its target. The check costs about 0.1 ms per path; each folder is asked once per operation.
- What `LocalFS` asks the coordinator for: `.forReplacing` for a truncating write, `.forMoving` and `.forReplacing` for a move, `.forDeleting` for a removal and a trash, a read of the source together with a write of the target for a copy, `.contentIndependentMetadataOnly` for attributes other than the modification date, and `.resolvesSymbolicLink` for a read. The access of an open file lasts until it is closed. When the system grants another path, because the item was moved during the wait, the operation uses that path and its errors name it.
- **A held destination.** When another app takes a promised file (ui.md section 4.2), `NSFilePromiseReceiver` holds the coordinated access to the destination until the promise is fulfilled. The last rename of the job would wait for it, and the promise for the job. So the `JobSpec` of a promise has `destinationIsHeld`, and the engine then asks for no access to the promised item and what is in it. Every other path is coordinated as usual. Retry clears the field, because the other app was told of the end and holds nothing any more. A job that goes on after the app was quit keeps it, so its last steps are not coordinated; so does a job that the engine has taken although its reply was lost, for which the other app was told of an error. The wait is measured with the same `NSFileCoordinator` calls in two processes: the rename waited until the other process let go. Whether Finder holds the access is not measured.
- **No-follow rule.** Every operation that changes something opens the parent directory without following a symbolic link anywhere in the path, and then works relative to that descriptor. Only a link in `/` itself (`/tmp`, `/var`, `/etc`) is resolved, because only the system can change one. Another link in the path gives `notADirectory`; writing to a link itself gives `unsupported`. The cost of the rule is in ADR 0018.
- POSIX errors map to `VFSError`: `ENOENT` to `notFound`, `EEXIST` to `alreadyExists`, `EACCES` and `EPERM` to `permissionDenied`, `ENOSPC` to `insufficientSpace`, `EDQUOT` to `quotaExceeded`, `EROFS` to `readOnly`, `ENAMETOOLONG` and `EILSEQ` to `nameInvalid`, `ENOTEMPTY` to `directoryNotEmpty`, `ENOTDIR` to `notADirectory`, `EISDIR` to `isADirectory`, `ELOOP` to `notFound` (nothing can be reached through a link loop), `EINVAL` to `nameInvalid` when the last name is not valid UTF-8 (exFAT) and for every rename, anything else to `other(domain: "POSIX", …)`.
- `LocalFS` implements `checksum` for every `ChecksumAlgorithm` (SHA-256, SHA-1, MD5, CRC-32C and CRC-32) by reading the file, so the local side can match whatever algorithm a server offers ([transfers.md](transfers.md) section 10).
- Privileged operations are out of scope: the engine runs as the user and never asks for an administrator password. What the user may not do fails with `permissionDenied`.

### 5.2 Copy

A local-to-local file copy is a clone, or a byte copy with `fcopyfile(3)`, from the source to the temporary name `.<name>.cfmpart` in the destination directory, followed by a rename to the final name. It is what `LocalFS.copyWithinFileSystem(_:to:progress:)` does (architecture section 4.3); the engine calls it with the temporary name as the target and performs the rename itself ([transfers.md](transfers.md) sections 6.2 and 6.3). `Capabilities.copyWithinFileSystem` is true for every local path, across volumes too.

1. A leftover temporary file from an earlier attempt of the same journalled item is removed first. This is required because cloning needs the destination not to exist.
2. The source is opened without following a link and must be a regular file; a folder gives `isADirectory`, anything else `unsupported`. `fclonefileat` with `CLONE_NOFOLLOW` and `CLONE_ACL` is tried first, relative to the opened target directory. If it fails for any reason except an existing target, the target is created with `O_EXCL`, and `fcopyfile` copies data, extended attributes, ACL and `stat` information with `COPYFILE_DATA_SPARSE`. No call uses a path once both parent directories are open. The engine walks trees itself, so every file gets its own conflict check and progress.
3. During a byte copy a status callback reports the bytes through the `progress` closure of `copyWithinFileSystem`. The holes of a sparse file are not counted, so the last value can be far below the size. On task cancellation the copy stops. On pause the `progress` call blocks until the job is resumed or cancelled, so a paused local copy continues from the same byte; the caller must release the blocked call when it cancels, because only then does the copy stop.
4. **A clone never calls `progress`.** An empty file does not either, so the absence of a call does not prove a clone. The engine reports the item as complete when the call returns.
5. `LocalFS` removes the user-immutable and append-only flags from the copy, because a locked file cannot be renamed. The transfer engine locks it after the rename. The other BSD flags are kept where the volume knows them. `LocalFS` sets the creation date itself when it differs from the source; a volume that cannot store it does not make the copy fail.
6. Set-user-ID and set-group-ID bits are cleared on every copy. A clone drops them anyway; clearing them always makes cloned and normal copies behave the same.
7. A local-to-local copy is not resumable across an engine restart; it starts again from zero. Copies between a local volume and a remote server stream and resume ([transfers.md](transfers.md) sections 6.1 and 7).
8. A copy that fails or is cancelled removes its unfinished file. `LocalFS` compares device and inode first: when another program has put its own item in that place, the item is neither changed nor removed, and a copy that would otherwise have succeeded fails with `notFound` for the target. An error from closing the copy fails it too, because a network volume can report a full disk only then.
9. An access-control entry that denies delete is copied with the file and prevents the rename from the temporary name, so the item fails with `permissionDenied` and the source is untouched. The temporary file stays, recorded in the journal; the same entry may also prevent its removal.

What a local copy preserves: content, modification date, creation date, permissions, owner and group where the user may set them, BSD flags, extended attributes (which include Finder tags, the quarantine attribute and resource forks) and ACLs. On a byte copy the quarantine attribute stays, but the system writes a new time and no program name into it. exFAT keeps no ACL and no mode.

Directories are created by the engine item by item; a directory's own metadata is copied after its children are written. Its date, mode and lock are set by the transfer engine at the end. Its extended attributes (with Finder tags), ACL and creation date need a new `FileSystem` operation (architecture section 4.3); until then a move across volumes would lose them, so Move to Other Pane compares the device numbers of the items and the destination first and submits nothing when they differ.

Duplicate (in the same folder) is a copy with the policy keep both, so the new name is `name 2.ext`, then `name 3.ext` ([transfers.md](transfers.md) section 9.1).

### 5.3 Clone usage

A **clone** is an APFS copy that shares the data blocks with the original until one of them is modified. It takes constant time and no extra space.

- A clone is possible only when source and destination are on the same APFS volume. `LocalFS` does not test this up front; it always tries `fclonefileat` first and copies the bytes when that fails.
- Cloning is used for every local copy where it works, including Duplicate. There is no setting to turn it off.
- The engine checks free space only when it streams ([transfers.md](transfers.md) section 6.1), so never for `copyWithinFileSystem`: a clone needs no space. A byte copy that finds the volume full fails with `insufficientSpace`.
- The engine reports cloned bytes as done at once and leaves them out of the speed figure.

### 5.4 Move

- **Within one volume**: `renamex_np` with `RENAME_EXCL` when the destination must not be overwritten, and plain `rename(2)` when the conflict decision was Replace. A directory moves as a whole, in constant time. All attributes are kept, since the file is not copied.
- **Across volumes**: the rename fails with `EXDEV`. `LocalFS` reports this as `VFSError.unsupported(operation: "rename across volumes")`, and the engine then does copy, verify, delete ([transfers.md](transfers.md) section 6.5): each file is copied as in 5.2, verified (size by default), and only then removed from the source. Source directories are removed after their contents, and only if every child was moved.
- A move of a directory into a place where a directory of that name exists is a merge and is expanded item by item, on one volume too.
- Renaming a directory into itself or a descendant fails with `nameInvalid`, never with `unsupported`, because `unsupported` tells the engine to copy and delete.
- exFAT has no exclusive rename. There the target is checked just before the rename, so an item created between the two calls is replaced.

### 5.5 Rename

A rename is a move within one directory and follows 5.4. A rename that changes only the case of a name on a case-insensitive volume (`readme.md` to `README.md`) is a plain `rename(2)`, which the file system performs in place. If source and target have the same device and file id and are two spellings of one name in the same directory, the rename proceeds. If they are two hard links of one file it fails with `alreadyExists`, also with `overwrite`, because `rename(2)` would report success and change nothing. Equal numbers alone prove nothing, because some network volumes repeat them. A rename over a file whose name differs only by case keeps the old spelling on APFS, and `stat` returns the spelling that it was asked for.

### 5.6 Move to Trash

- Delete in the UI means Move to Trash for local items, without confirmation (as in Finder). It is a `trash` job.
- `LocalFS.trash` calls `FileManager.trashItem(at:resultingItemURL:)` once per selected item, in the engine. `trash` returns the resulting URL as a `VFSPath` (architecture section 4.3), or nil when the system gives none; the engine keeps it as the item's `resultPath`, because the system may rename the item in the Trash and undo needs its location.
- **Put Back**: the system writes the records that Finder uses for "Put Back" when the engine trashes an item (spike S5); whether Finder's menu then works is **[unverified]**. The app's own undo (⌘Z, [transfers.md](transfers.md) section 17) does not depend on Put Back: moving the item back by its stored path works without Full Disk Access, also after a restart. `~/.Trash` itself cannot be listed without it.
- Volumes without a Trash (some network shares): `trashItem` fails, the item fails with `unsupported(operation: "trash")`, and when the job ends the app offers "N items can't be moved to the Trash. Delete them immediately?", which submits a permanent delete. The same holds where the Trash folder cannot be made for lack of permission: the system reports a permission error, and `LocalFS` tells it from a protected item by asking whether the item itself may be deleted and whether the volume has a Trash folder. A Trash folder that exists but cannot be used gives `permissionDenied`. A read-only volume gives `readOnly`.
- `trashItem` takes only a URL. Where the volume allows it, the URL names the opened parent directory by its numbers (`/.vol/<device>/<inode>/<name>`), so a swapped path cannot lead elsewhere. Elsewhere (exFAT) the current path of the open directory is used and checked before and after. A symbolic link is trashed itself, never its target. **[unverified]**: trashing this way on the startup volume, and `trashItem` inside the coordination of an item in iCloud Drive; the tests must not touch the user's own Trash.
- A locked item is not trashed: the item fails with `permissionDenied`. The user unlocks it in the inspector first.

### 5.7 Permanent delete

Delete Immediately (⌥⌘⌫) is a separate command and always asks for confirmation, naming the items (up to five, and how many more); the default button does not delete. The engine walks the tree and removes files and symbolic links with `unlink` and directories with `rmdir` after their contents. A symbolic link is removed; its target is not. Locked items fail as in 5.6. Nothing is overwritten before deletion; there is no secure erase.

### 5.8 Edge cases

| Case | Behaviour |
|---|---|
| Locked file (user-immutable flag) as copy source | Copied; the copy is locked too. `LocalFS` leaves it unlocked so that it can be renamed; the transfer engine locks it after the rename (5.2 step 5). |
| Locked file as move, rename, trash or delete target | Fails with `permissionDenied`, reason "locked". No automatic unlocking. |
| System-immutable flag, files protected by System Integrity Protection | Fail with `permissionDenied`. Shown with a lock badge; no action offered. |
| ACL or mode denies the operation | `permissionDenied`. The message names the item; the inspector shows the permissions. |
| Denied by privacy protection (TCC) | Also arrives as `EPERM`. Told apart from a permissions problem by the rule in section 11.3. |
| Resource forks and other extended attributes | Preserved local to local. An attribute that the target volume refuses fails the copy, as in `fcopyfile` itself, and is never dropped silently; exFAT, for example, refuses an invalid resource fork. The one exception is the marker of a compressed file (`com.apple.decmpfs`), whose content is copied. On volumes without native extended attributes the system stores them in `._name` files, which stay hidden. Dropped when copying to a remote server ([transfers.md](transfers.md) section 11). |
| Sparse files | Kept sparse on local copies (`COPYFILE_DATA_SPARSE`). Progress does not count the holes. Size columns show the logical size; the inspector also shows the size on disk. To a server, holes are sent as zeros. |
| Bundles and packages | Copied, moved and deleted as directory trees (section 2.3). A failed child leaves an incomplete bundle at the destination; the job reports it as "completed with errors". |
| iCloud Drive placeholders (dataless files) | Listing never downloads content. A copy, a move to another volume or an upload needs the content: the engine calls `FileManager.startDownloadingUbiquitousItem(at:)`, polls `ubiquitousItemDownloadingStatusKey` once per second, and shows the item as "Downloading from iCloud…". Cancelling stops waiting. A move within iCloud Drive and a trash do not download. The app does not evict downloaded files. |
| Network volumes (SMB shares mounted by the app or Finder; NFS and WebDAV mounts made outside the app) | Treated as local volumes: no clone, no reliable change events (section 4), possibly no Trash (5.6). A server that stops answering can block a system call; the engine's 120 s stall watchdog fails the item, and listings in the app show "Still loading…" after 15 s with a Stop button. |
| FAT and exFAT volumes | No owners, groups or modes: errors from setting them are ignored and the inspector shows permissions as not applicable. Names are case-insensitive; the characters `\ / : * ? " < > \|` are rejected by the volume and surface as `nameInvalid`. FAT stores times in 2 s steps and in local time, which the comparison rules allow for ([transfers.md](transfers.md) sections 9.7 and 18.5). A file of 4 GiB or more cannot be written to FAT32: the engine checks the size before starting and fails the item with the reason "too large for this volume's format". |
| Case-insensitive volume, names differing only by case | The second name is a conflict, never a silent overwrite ([transfers.md](transfers.md) section 9.5). |
| Read-only volumes, disk images | `readOnly`. Commands that write are disabled when the volume reports itself read-only. |
| Source and destination are the same file (a move onto itself through a link, for example) | The `FileSystem` contract has no file id, so the engine compares paths, looks for its temporary file or a marker folder through the source, and reads `alreadyExists` of an overwriting rename as two hard links of one file. The item is `skipped` with the warning `sameFile` ([transfers.md](transfers.md) section 6.3). This is found after the question about Replace, not before it. |
| Copying a directory into itself or a descendant | Detected before the directory is listed, by comparing resolved paths; that source fails with `nameInvalid`, and the other sources go on ([transfers.md](transfers.md) section 3). `LocalFS.rename` gives the same error. |
| Path of 1,024 bytes or more | The system does not take it. Operations that need the whole path (list, `stat`, `capabilities`, `openRead`, and any change whose parent folder's path is too long) fail with `nameInvalid`. Creating or removing an item works as long as the path of its parent folder is short enough. |
| Destination volume disappears during a job | Items fail with `notFound`, `connectionLost` or `other` (on macOS 27.2 a running copy fails with `other`, POSIX code 5); the job ends "completed with errors". Temporary files stay on the volume and are found again by the resume rules if the volume returns. |

## 6. Permissions and ownership

**Display.** The inspector's Permissions section shows owner, group and everyone as pop-ups (Read & Write, Read only, Write only, No access) with the octal mode beside them, the owner and group names (numeric ids when a name cannot be resolved), a Locked checkbox (the user-immutable flag), and, if the item has an ACL, a read-only list of its entries. The optional Permissions column shows the mode as `rwxr-xr-x`.

**Editing in v1.**

| Change | Allowed | How |
|---|---|---|
| Mode bits | When the user owns the item | `chmod`, in the engine, through `setAttributes` with `AttributeChanges.permissions` |
| Locked flag | When the user owns the item | `chflags`, in the engine, through `AttributeChanges.locked` |
| Modification date | When the user owns the item or may write to it | `utimensat`, in the engine, through `AttributeChanges.modified` |
| Finder tags | When the user may write the item's extended attributes | Section 7, through `AttributeChanges.tags` |
| Owner, group | No; shown read-only | Would need privileges in most cases |
| ACL entries | No; shown read-only | |
| Apply to enclosed items | No | Deferred |

A field that cannot be set is refused with `unsupported` before anything changes: owner and group always, permissions on FAT and exFAT, locking a directory on FAT and exFAT (the volume reports success and keeps no lock), and tags on a symbolic link. A locked item is refused with `permissionDenied` unless the same call unlocks it. A later failure leaves the item changed in part, and the call throws. Tags are written while the owner may write the item, so before the mode bits when these take that permission away. Restoring the creation date after an older modification date is a best effort. For a mount point the facts are those of the mounted volume, not of the folder that it is in.

Changes apply to the selected items only and are submitted to the engine as one `setAttributes` job with the selected items as targets (architecture sections 4.4 and 7.2; [transfers.md](transfers.md) sections 2.1 and 6.7), so they are journalled, reported like every other job and undoable. `AttributeChanges.created`, `owner` and `group` exist in the contract but no v1 UI sets them. On volumes without permissions (`Capabilities.posixPermissions` is false for the path) the section is read-only.

## 7. Finder tags

- Tags are read lazily with `tagNamesKey` (section 2.1) and shown as coloured dots and in the optional Tags column. Tag colours come from the system's label list.
- Tags are changed with Tags… in the context menu and in the inspector. The change is a `setAttributes` job with `AttributeChanges.tags` holding the complete new tag list; the engine executes it by setting `URLResourceValues.tagNames` and calling `URL.setResourceValues`. The Swift setter for `tagNames` exists from macOS 26.0 ([research/platform.md](research/platform.md) section 3.5), so no `NSURL` bridging is needed on macOS 27. The item is named by `/.vol/<device>/<file id>`, after a check that it is no symbolic link, so a replaced folder or item is not followed. On volumes without `/.vol` (exFAT) the path of the opened folder is used and checked before and after.
- Tags are stored in an extended attribute, so local copies keep them (section 5.2) and copies to servers lose them.
- The sidebar's Tags section (design-spec section 2) lists the system's tags. Choosing one shows the items with that tag, found by one fixed Spotlight query for that tag over the indexed local volumes. This is the only search outside the scope described in section 8. Hidden items with the tag are left out unless hidden files are shown. When Spotlight does not answer within 2 s, the search ends with the note "Search incomplete"; there is no enumeration for a tag.

## 8. Search

Scope for v1: **search by name in the current folder and everything below it.**

- ⌘F in a local pane starts an `NSMetadataQuery` in the app with the predicate "file-system name contains the text", ignoring case and diacritics, and the search scope set to the pane's current directory.
- Results replace the listing as a flat list with an extra Path column; they update live while the query gathers. At most 10,000 results are shown, with a note when there are more.
- **Fallback when Spotlight knows of no match**: if the query finishes gathering without an item that can be shown, or delivers no path within 2 s, the app enumerates the subtree itself and matches names the same way. This is so for folders that Spotlight does not index (external volumes with indexing off, network volumes, folders excluded in System Settings), and also for a text that nothing in an indexed folder matches. The enumeration skips package contents, skips hidden entries unless hidden files are shown, and stops after 200,000 entries or 10 s with the note "Search incomplete".
- What Spotlight finds by name is held to the same rules as the enumeration: items in packages, and hidden items and items in hidden folders unless hidden files are shown, are left out, and so is the searched folder itself. An enumeration from `/` does not go into `/System/Volumes/Data`, whose items it meets at their ordinary paths. The query is stopped after 10 s with the note "Search incomplete".
- The scope switch "This Folder" filters the current listing only and uses neither Spotlight nor enumeration.
- Folders the app may not read are skipped silently by both methods.

Deferred: search of file contents; the "This Mac" scope; searching by kind, date, size or other attributes; saved searches; search on remote servers (not part of this document). The design spec offers "This Mac" in the scope bar (section 9); that button is not in v1.

## 9. Quick Look for local files

Space or ⌘Y opens the system `QLPreviewPanel`. For local files the preview items carry the files' own URLs; nothing is copied to the cache. The selection of the active pane is the item list, and the panel follows the selection. A placeholder in iCloud Drive is downloaded by Quick Look itself. Packages preview as the system previews them. Items the app cannot read show the panel's standard "no preview" state with the reason.

## 10. Bookmarks

The app is not sandboxed, so security-scoped bookmarks are not needed and bring nothing ([research/platform.md](research/platform.md) section 3.8). Plain bookmarks are still used, because a bookmark keeps pointing at a folder after it is renamed or moved, and can find a volume again after it is mounted at a different path.

- **Favourites** and **restored tabs** store two things: plain bookmark data made with `URL.bookmarkData(options: [])`, and the path as text.
- Resolving uses `URL(resolvingBookmarkData:options:bookmarkDataIsStale:)`. If the bookmark is stale but resolves, new bookmark data is stored. If it does not resolve, the stored path is tried.
- Restored tabs resolve when they are first shown, with the options that forbid user interface and forbid mounting, so launching the app never mounts a network share or shows a dialog. A tab whose folder cannot be found opens the nearest existing parent. If that is `/Volumes`, the volume is not mounted and the tab opens the home folder. The bookmark of a tab is made when its folder has been listed.
- A favourite resolves when it is opened, off the main actor, without mounting and without user interface: a network volume may not answer. A favourite on a share that is not mounted is therefore not found. `AppCore` makes and resolves the bookmark. When the folder has been renamed or moved, the new path and bookmark are stored. The stored path wins while it leads to a folder, so a folder that has taken the old name is opened, and a symbolic link keeps its own path; macOS itself tries the path of a bookmark first too (measured, macOS 27.2.1). A folder in a Trash counts as gone. A favourite that cannot be resolved is shown dimmed with "Not Found" and an offer to remove it.
- Bookmark data is specific to one Mac. If favourites are synced between Macs, only the path text may be synced; the bookmark is created again locally.

## 11. Privacy protection

macOS restricts access to some folders even for an app that is not sandboxed. **TCC** (Transparency, Consent and Control) is the system service that keeps these permissions. **Full Disk Access** is the permission in System Settings › Privacy & Security that lifts most of them at once.

### 11.1 Prompts for individual folders

The first time a process reads the Desktop, Documents or Downloads folder, a removable volume or a network volume, the system shows a prompt on its own; an app cannot trigger or repeat it. The app's `Info.plist` therefore contains a usage description for each: `NSDesktopFolderUsageDescription`, `NSDocumentsFolderUsageDescription`, `NSDownloadsFolderUsageDescription`, `NSRemovableVolumesUsageDescription`, `NSNetworkVolumesUsageDescription`, and `NSFileProviderDomainUsageDescription` for folders that a cloud service manages, which have a prompt of their own. The same strings are in the engine's `Info.plist`:

| Key | Text |
|---|---|
| `NSDesktopFolderUsageDescription` | CleanerFiles shows and manages the files in your Desktop folder. |
| `NSDocumentsFolderUsageDescription` | CleanerFiles shows and manages the files in your Documents folder. |
| `NSDownloadsFolderUsageDescription` | CleanerFiles shows and manages the files in your Downloads folder. |
| `NSRemovableVolumesUsageDescription` | CleanerFiles shows and manages the files on your removable drives. |
| `NSNetworkVolumesUsageDescription` | CleanerFiles shows and manages the files on your network drives. |
| `NSFileProviderDomainUsageDescription` | CleanerFiles shows and manages the files in your cloud storage folders. |

The read that causes a prompt blocks its thread until the user answers. It therefore never runs on an actor or on the shared thread pool, and the pane shows its waiting state meanwhile.

**Attribution.** Browsing happens in the app, so the prompt for reading a folder names the app. Changes happen in the engine. The system attributes the access of the engine and of its child processes to the app (spike S5), so the user should see one prompt and one entry in System Settings; that a grant to the app covers the engine is **[unverified]**. The working assumption is that local changes run in the engine. If the manual steps of S5 refute it, local changes move into an in-app executor ([ADR 0001](adr/0001-process-model-xpc-engine.md)).

If the user denies a prompt, the folder returns `EPERM`. The pane shows the "Access needed" state (design-spec section 9.2) with a button that opens Privacy & Security. The app does not ask again by itself.

### 11.2 Full Disk Access: detection and onboarding

Full Disk Access is requested only when it is needed: when the user browses to a location that is denied for a privacy reason (section 11.3), and as an optional step in onboarding (design-spec section 18.2). It is never required.

**Detection.** There is no public API for it. The common probe, reading the TCC database, no longer works on macOS 27: the release notes say apps can no longer access it directly, and access is reported as denied even with Full Disk Access granted ([research/platform.md](research/platform.md) section 3.9). The design is a probe that tries to read a location known to need Full Disk Access:

1. The probe paths, in order: `~/Library/Safari`, `~/Library/Mail`, `~/Library/Messages`, `/Library/Preferences/com.apple.TimeMachine.plist`.
2. For each path that exists, try to open it and read one directory entry or one byte. `stat` is not enough: it succeeds without the permission.
3. Result: **granted** if any read succeeds; **not granted** if at least one path exists and every attempt fails with `EPERM`; **unknown** if none of the paths exists.

In spike S5 this probe gave "not granted" in both processes on macOS 27.2.1, for each of the four paths and without a prompt. The "granted" answer is **[unverified]**. The app runs the probe for itself and asks the engine to run it too with the request `probeFullDiskAccess` (architecture section 5), because the two may differ (question (a)). The probe runs when the guide sheet opens and each time the app becomes active while the sheet or the onboarding step is showing; the result is never cached across launches. When the result is unknown the UI does not claim either state and keeps the guide available.

**Guide sheet.** Shown from the "Access needed" state and from onboarding. It explains in two sentences what Full Disk Access allows, shows the app's icon to look for, and has a button Open System Settings that opens the Full Disk Access pane (through the `x-apple.systempreferences:` URL for that pane; candidate `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`, **[unverified]** because the spike did not open it; if it fails the sheet opens Privacy & Security and names the row to choose). When the app becomes active again and the probe reports granted, the sheet shows a green check and a Done button. If the app's probe reports granted but the engine's does not, the sheet offers Restart Background Service, which relaunches the engine when no transfer is active. If the probe still reports not granted after the user switched the permission on, the sheet offers Quit and Reopen, since a permission change can require a new process.

### 11.3 Telling privacy denial from ordinary permissions

Both arrive as "permission denied". The app treats a failure as a privacy denial, and shows the Full Disk Access guide instead of a permissions message, when all of these hold: the error is `EPERM`; the item's owner and mode would allow the operation for the current user; and the path is inside a location known to be protected: the folders and volumes of section 11.1, the current user's `~/Library`, or the containers of section 11.4. In every other case, another user's home folder included, it is an ordinary permissions problem.

- `VFSError.permissionDenied` does not carry the error code, so `LocalFS.isPrivacyDenial(at:)` opens the path once more, for reading. Paths are compared by whole components after symlinks are resolved.
- An item inside a protected folder may refuse `stat` as well. When `stat` also fails with `EPERM`, the owner and mode are unknown and count as allowing the operation, because ordinary permissions refuse `stat` with `EACCES`. The volume is then that of the nearest folder above the item that can be asked.
- **Open**: how macOS answers `stat` deep inside a real protected folder is **[unverified]**; the tests use made-up errors, because no test may touch a protected folder.
- **Open**: `~/.Trash` also fails with `EPERM` without Full Disk Access (ADR 0018, spike S5), but it is not in the list above, so it counts as an ordinary permissions problem.

### 11.4 Other apps' containers

On macOS 27, access to the data containers and group containers of apps from other developers (`~/Library/Containers/*` and `~/Library/Group Containers/*`) is **denied without a prompt**. The user can allow it in Privacy & Security, or by granting Full Disk Access; the system may restrict some commonly targeted app data further ([research/platform.md](research/platform.md) section 1).

- Entering such a folder shows the "Access needed" state with the text that macOS protects other apps' data, and the guide of 11.2. There is no automatic retry.
- Jobs that touch such folders fail item by item with `permissionDenied`; sync comparison lists them as unreadable; search skips them.
- **Open**: an app in a sandbox that takes a promised file (ui.md section 4.2) may ask for it in its own container. Whether the engine may write there has not been tried.
- The app's own container and group container are not affected.

## 12. Volumes and eject

- The sidebar's Locations section lists mounted volumes from `getfsstat`, without those that are marked `MNT_DONTBROWSE`. (`FileManager.mountedVolumeURLs` leaves out the same ones, but it can lack a new volume for 8 to 17 ms after the mount: measured on macOS 27.2.1.) Per volume the app reads: name, whether it is internal, removable, ejectable, local and read-only, total and available capacity, the format description, the volume UUID, whether it supports cloning and whether names are case-sensitive.
- The list (`VolumeList` in `LocalFS`) updates on the DiskArbitration notifications for mount, unmount and rename, within 1 s. `NSWorkspace` has the same notifications but is AppKit, which the engine does not load. This holds for SMB shares too. A call on a share whose server has stopped can block for more than 60 s (measured, macOS 27.2.1), so network volumes are read apart from the others and for at most 0.3 s. A share that fails or has not answered by then stays in the list with the facts of its last answer, or else with those that the system keeps itself (path, read-only, capacity). The list does not change when the answer comes later, but the next one has it. A server that is frozen but keeps its connection was not tried. Capacity is read again when the status bar or inspector shows it, at most every 10 s.
- `LocalFS` uses the per-volume facts (case sensitivity, cloning, Trash) for its own decisions. `capabilities(at:)` is asked per path (architecture section 4.3), so `LocalFS` answers with the facts of the volume that holds the path: `caseSensitive` from the volume's case-sensitivity flag, `trash` false on a read-only volume, true on a writable local volume (the system makes the Trash folder on first use; when this prediction is wrong, `trash` throws `unsupported`), and on a writable network volume true only when the system finds a Trash folder (asking never creates one), `posixPermissions` and `symlinks` from the volume format (false on FAT and exFAT), `readOnly` from the volume's read-only flag, `freeSpace` true, `copyWithinFileSystem` true (cloning is decided per copy, section 5.3), `atomicRename` true, `sinkPublishesAtomically` false, `bulkRemove` false, `resumeRead` and `resumeWrite` true, `setModifiedOnWrite` and `setModified` true, `checksums` all five algorithms, `maxConcurrentOperations` 8, `limited` false. Callers cache the answer per volume.
- **Eject** is offered for ejectable and network volumes. Before ejecting, the app (1) checks the queue: if any job that is not finished touches the volume, it asks "Cancel N transfers and eject?" and ejects only when those jobs have ended (if the engine has stopped it is launched again for this, and if it refuses the cancel an alert says why and offers Try Again); (2) stops its event streams on the volume and moves panes and tabs that show the volume to the home folder; (3) calls `VolumeList.eject`, which uses `FileManager.unmountVolume(at:options:)` with all partitions, eject and no system dialog. If the volume is in use it throws `VFSError.other` with the domain `POSIX` and the code `EBUSY`; an alert says so and offers Try Again. An SMB share is ejected in the same way, also when its server has stopped. Force eject is not offered. `EjectModel` in `AppCore` does this for all windows. Paused jobs count too. After the user agrees, the app waits until the cancelled jobs have ended and checks again. Any other failure is shown and can be tried again. Jobs on other partitions of the same disk are not counted yet. A pane that shows and watches the volume does not hold it up (measured, macOS 27.2.1); the pane then goes home as below.
- When a volume disappears without an eject, panes on it go to the home folder with a status bar note, and jobs follow section 5.8. A volume that is renamed gets another mount point, so its old one disappears from the list. A pane on it goes to the same folder below the new mount point, without a note, when the list has a new volume with the same UUID (measured on macOS 27.2 with an APFS disk image: one update of the list, with the UUID kept). A volume without a UUID counts as gone. A volume list without the root volume moves no pane. A hidden volume is not in the list, so a pane on one stays where it is and shows what the next listing says.

### 12.1 SMB shares

The app mounts an SMB share through the system framework NetFS and then treats it as any other network volume. It has no SMB code of its own ([ADR 0020](adr/0020-smb-system-mount.md)). `NetworkShareMounter` in `LocalFS` (macOS only) does the mounting and runs in the app process only.

**Opening an SMB connection:**

1. The app looks for a mounted volume whose remount address (`volumeURLForRemountingKey`) has the same host, port and share, ignoring case, and the same user if the connection names one (also ignoring case, and `DOMAIN;user` equals `DOMAIN\user`). It leaves out volumes that another user of the Mac has mounted, and mounts of a folder inside the share. If there is one, go to step 4. This lookup runs only when the connection has a share name.
2. Otherwise it calls `NetFSMountURLAsync` off the main actor with `smb://host[:port]/share` and the user name, if any, as a separate argument, with a domain as `DOMAIN\user` (NetFS refuses `DOMAIN;user`). The share name is percent-encoded. The mount point is left to the system, and no password is passed.
3. macOS asks for the password if it needs one. If the connection has no share name, macOS shows its share picker. If the user picks several shares, the pane opens the first one returned; the others appear in the sidebar.
4. The pane navigates to the initial folder inside the mount point. If that folder does not exist, it opens the top of the share and says so in the status bar. Without a share name the initial folder is ignored. When the share opens in the active pane, the other pane shows the connection's Local Folder, as for a server.

While macOS mounts, the pane shows Connecting and keeps its previous location. Cancel calls `NetFSMountURLCancel`; NetFS then never calls its completion block, so the mounter itself ends the wait with `cancelled`. Each wait ends exactly once. A cancel, in the window of macOS or with Esc, shows nothing and leaves the pane where it was. Any other failure shows an alert on the window that names the connection, with a text built from the case; for `timedOut` it names both causes.

**State of the row.** A saved connection with a share name shows Connected while step 1 finds its volume among the mounted volumes, without mounting anything (`ShareMounter.mountPoint(of:)`), whoever mounted it; the lookup runs again when the volumes or the saved connections change. One without a share name shows Connected only after the app has mounted it, until the volume goes.

**When it mounts.** Only after a user action: Connect or a click on the server in the sidebar. A favourite never mounts (section 10). A restored tab on a share that is not mounted follows section 10 and never mounts. If a share disappears, the volume rule above applies; there is no automatic reconnection.

**Disconnecting** is Eject, with the rules above. Quitting the app leaves the share mounted.

**Errors.** Results of NetFS map to `VFSError`. The codes are from `NetFS.h` and the system headers; which one arrives in which case was measured on macOS 27.2.1 with Samba, for the rows that say so and for a wrong password (`EAUTH`) and an existing mount (`EEXIST`, with its mount point). The other rows follow the headers.

| Result | `VFSError` |
|---|---|
| -128 (the user cancelled) | `cancelled`; no message is shown |
| `EAUTH`; -5045, -5046 (password must change), -5999 (account restricted), -5997 (no common sign-in method), -6004 (guest not supported) | `authenticationFailed(reason:)` |
| `EACCES`, `EPERM` | `permissionDenied` |
| `ENOENT`; -5998, -6003 (no shares available) | `notFound` |
| `EHOSTUNREACH`, `EHOSTDOWN`, `ENETUNREACH` | `other(domain: "network", …)`, as for the remote protocols. An unknown host name arrives as `EHOSTUNREACH` too, so there is no `hostNotFound` (measured, macOS 27.2.1). |
| `ECONNREFUSED` | `connectionRefused` (measured with a closed port) |
| `ETIMEDOUT` | `timedOut`. **A missing share arrives as this too**, after less than 1 s (measured), so the message to the user must name both causes. |
| -5996 (no common protocol version) | `unsupported(operation:)` |
| `EEXIST` | The returned mount point is used. If there is none, the lookup of step 1 runs again; if it finds no volume, `alreadyExists` |
| anything else | `other(domain: "NetFS", …)` |

**Not in v1:** Bonjour browsing of servers, NFS and AFP, mount options, and a terminal for SMB connections.

## 13. Performance targets

Measured on a current Apple silicon Mac with an internal SSD unless stated.

| # | Target | How it is measured |
|---|---|---|
| L-P1 | A folder of 100,000 entries shows its first rows within 100 ms and is complete within 2 s (architecture section 9). | Benchmark on a generated folder, cold and warm cache |
| L-P2 | Sorting 100,000 entries by name takes at most 300 ms, off the main actor. | Unit benchmark |
| L-P3 | A change in a visible folder is on screen within 500 ms. | UI test: create a file from a second process |
| L-P4 | Cloning one 10 GiB file completes within 100 ms and is reported as a clone. | Benchmark; checks `COPYFILE_STATE_WAS_CLONED` |
| L-P5 | Cloning 10,000 files of 1 MiB completes within 10 s, journal included. | Same as transfers P5 |
| L-P6 | A non-clone copy of one 10 GB file to another volume is within 10% of `/bin/cp`. | Same as transfers P4 |
| L-P7 | Moving a directory of any size within one volume completes within 50 ms. | Benchmark |
| L-P8 | Moving 1,000 items to the Trash completes within 5 s. | Benchmark |
| L-P9 | A name search in an indexed folder shows first results within 500 ms. | UI test on a 500,000-file tree |
| L-P10 | Memory for one listing of 100,000 entries is at most 60 MB, tier-2 attributes of visible rows included. | Memory high-water mark |
| L-P11 | Lazy attributes for a newly visible screen of rows (60 rows) are loaded within 50 ms. | Benchmark |

## 14. Out of scope for v1

- Operations that need administrator rights (changing owner, writing to system locations, authorisation prompts).
- Editing ACLs; changing owner or group; applying permissions to enclosed items.
- Search of file contents, "This Mac" scope, attribute searches, saved searches.
- Evicting iCloud files; managing File Provider domains.
- Secure erase; emptying the Trash; browsing the Trash as a special folder.
- Force eject; mounting disk images from within the app; mounting network shares other than SMB (opening a Finder alias may trigger a system mount); finding servers with Bonjour.
- Time Machine and APFS snapshot browsing.
- Showing localised folder names.
- Calculating folder sizes automatically in the list. A folder's size is calculated only on request, in the engine, with `measureTree` ([ui.md](ui.md) section 2.4); for local folders it sums logical sizes and counts a hard-linked file once per link.
- A guarantee that Finder's "Put Back" works (its records are written; the menu was not seen, spike S5).

## 15. Needs from the contract

An earlier draft of this document listed six things it needed that [architecture.md](architecture.md) did not define. The contract now provides all of them, and the sections above use it. The related list for transfers is in [transfers.md](transfers.md) section 23.

| # | Need | Status |
|---|---|---|
| L1 | An engine request for attribute changes on local items (mode, locked flag, tags). | Resolved: attribute changes are a `JobSpec` variant and `AttributeChanges` is defined, see architecture.md sections 4.3, 4.4 and 7.2. |
| L2 | Capabilities per volume for the local file system. | Resolved: `capabilities(at:)` is asked per path, see architecture.md section 4.3. |
| L3 | `trash` returning the resulting location. | Resolved: `trash` returns the Trash path, see architecture.md section 4.3. |
| L4 | Progress reporting from `copyWithinFileSystem`. | Resolved: the `progress` parameter, see architecture.md section 4.3. |
| L5 | An engine request "run the Full Disk Access probe". | Resolved: `probeFullDiskAccess`, see architecture.md section 5. |
| L6 | A place for the "package", "locked" and "dataless" facts. | Resolved: the well-known `backendSpecific` keys `isPackage`, `isLocked` and `isDataless`, see architecture.md section 4.3. |

## 16. Decisions made while writing

Approved by the product owner on 2026-12-28.

1. Listing uses `getattrlistbulk` for the bulk tier and `URLResourceKey` values lazily for visible rows, to meet the 100 ms target.
2. Names are shown as stored: no localised folder names, no hiding of extensions in `LocalFS`.
3. FSEvents streams are per directory without per-file events; coalescing at 0.25 s; network volumes are polled every 10 s while the app is active.
4. Local copies always go through a `.cfmpart` name and a rename, also when cloning, so one rule covers every copy and `COPYFILE_EXCL` is always satisfied.
5. `LocalFS` sets the creation date and leaves the copy unlocked before the rename; the engine applies the lock after it (changed with `M2-T07`). Set-user-ID and set-group-ID bits are always cleared.
6. Pausing a local copy blocks in the `progress` call; a local copy does not resume after an engine restart.
7. A cross-volume rename is reported as `VFSError.unsupported`, which the engine takes as the signal for copy, verify, delete.
8. Locked items are never unlocked automatically; the operation fails with a clear reason.
9. When the Trash is unavailable the item fails and the app offers a permanent delete afterwards; the engine never deletes permanently in place of a trash.
10. iCloud placeholders are downloaded with `startDownloadingUbiquitousItem` and polled, so cancelling is possible.
11. v1 edits mode bits, the locked flag, the modification date and Finder tags, for selected items only, through a `setAttributes` job; owner, group and ACLs are read-only.
12. Search falls back to enumerating the subtree when Spotlight returns nothing, limited to 200,000 entries or 10 s.
13. The sidebar Tags section is served by one fixed Spotlight query; it is the single exception to the search scope.
14. Bookmarks are stored together with the path text; restored tabs never mount volumes at launch.
15. The Full Disk Access probe has three results (granted, not granted, unknown) and is run in both processes.
16. Eject is performed by the app after checking the queue; force eject is not offered.
17. `capabilities(at:)` answers per volume; `LocalFS` has a portable core for Linux tests and Darwin extras; `makeName` does not normalise typed names.

## 17. Portable core, names, new files and new links

This section was added when the contract was revised; it is placed here so that earlier section numbers do not change.

- **Portable core.** `LocalFS` has a portable core and Darwin-only extras (architecture section 3). The core (list, `stat`, read, write, rename, remove, `createDirectory`, `createSymlink`, `makeName`, `setAttributes` for mode bits and modification date) uses POSIX and Foundation calls only, builds on Linux and is what the Linux test jobs use as an on-disk file system ([testing.md](testing.md)). Everything in this document that names `copyfile`, cloning, `getattrlistbulk`, the Trash, tags, extended attributes, ACLs, BSD flags, FSEvents, Spotlight, bookmarks, File Provider coordination or privacy protection is a Darwin extra behind `#if canImport(Darwin)`. On Linux the core lists with `readdir` and `lstat`, `copyWithinFileSystem`, `trash` and `checksum` beyond the portable hashes throw `unsupported`, and `capabilities(at:)` reports `trash` and `copyWithinFileSystem` false. `checksums` is empty on Linux for now.
- **`openRead`** opens regular files only. A directory gives `isADirectory`; a FIFO, socket or device gives `unsupported` and never blocks. `read` throws `cancelled` when its task is cancelled, checked before each read and so also at the end of the file. A read that the volume keeps waiting is not interrupted.
- **`makeName`.** A typed name is accepted when it is not empty, is not `.` or `..`, contains no `/` and no NUL, and is at most 255 bytes in UTF-8; otherwise `makeName` throws `nameInvalid`. The bytes are the UTF-8 of the text as typed; `LocalFS` does not normalise them (APFS preserves the form it is given and compares without regard to normalisation). Characters a particular volume format rejects surface as `nameInvalid` from the operation itself (section 5.8, FAT and exFAT). exFAT refuses a name that is not valid UTF-8 with `EINVAL`, which `LocalFS` maps to `nameInvalid`.
- **`openWrite`** opens regular files only: a directory gives `isADirectory`; a symbolic link, FIFO, socket or device gives `unsupported` and never blocks. `.resume(at:)` requires the offset to be the current length. Set-user-ID and set-group-ID bits are cleared when the file is opened. A new file that will get permissions of its own has mode 0600 until `finish`. After a failed or cancelled write, `write` and `finish` keep throwing that error. `finish` throws `attributesNotSet` when the content is complete but the mode bits or the date could not be set. `abort` keeps the partial file. With `isDownload`, `finish` first sets the quarantine attribute ([security.md](security.md) section 4.4); if that fails, `finish` throws.
- **New folder** is a `makeDirectory` job: `mkdir` with mode 0777 modified by the process umask.
- **New file** is a `createFile` job: `open` with `O_CREAT | O_EXCL` and mode 0666 modified by the umask, then close. An existing name fails with `alreadyExists`.
- **New symbolic link** is a `createSymlink` job, executed with `symlink(2)`; `createSymlink` stores the target text unchanged and does not check that the target exists. It is offered where `capabilities(at:)` reports `symlinks` true, which excludes FAT and exFAT volumes. An existing name fails with `alreadyExists`.
- **Bulk removal.** `LocalFS` reports `bulkRemove` false; `removeMany` and `resumableWriteOffset` throw `unsupported` and the engine does not call them for local paths. On a read-only volume `removeMany` throws `readOnly` like every other change; the folder of the first path decides, and a volume that cannot be asked counts as writable.
