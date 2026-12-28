# 0018: Local file operations: copyfile with clone, trash, permissions

## Status

Accepted, 2026-12-28. Spike S5 is open for its manual steps: whether a Full Disk Access grant to the app covers the engine, whether the probe then reports it, and whether Finder offers "Put Back". Everything measured so far supports the decision ("Spike result").

## Context

CleanerFiles is first of all a local file manager. Users compare it with Finder, so a local copy must lose nothing Finder keeps, must be instant where APFS allows it, and Delete must be recoverable. The platform facts that shape the decision ([research/platform.md](../research/platform.md), checked on macOS 27.2.1 on 2026-12-27):

- `copyfile(3)` copies content together with permissions, extended attributes and ACLs, and can clone on APFS. A successful clone calls no progress callback, implies that the destination must not exist, and works only within one APFS volume.
- `FileManager.trashItem(at:resultingItemURL:)` moves an item to the Trash and reports where it went. Whether Finder then offers "Put Back" is not documented.
- The Swift setter for `URLResourceValues.tagNames` exists from macOS 26.0.
- The app is distributed with Developer ID and is not sandboxed ([ADR 0004](0004-distribution-developer-id-arm64-macos27.md)). Security scope on bookmarks is documented for sandboxed apps only.
- A non-sandboxed app is still subject to privacy protection (TCC): prompts for Desktop, Documents, Downloads, removable and network volumes, and Full Disk Access for the rest.
- macOS 27 no longer lets apps read the TCC database, which breaks the usual way of detecting Full Disk Access, and it denies access to other developers' app containers and group containers without a prompt.
- By [architecture.md](../architecture.md), the app browses local folders itself for speed, and the engine process performs every change. So two processes of the same team touch local files.

The full specification is [local-files.md](../local-files.md). This record states the decision and why.

## Decision

1. **Copy with `copyfile(3)`, cloning where possible.** A local-to-local copy is one `copyfile` call per file with the flags for data, `stat` information, extended attributes and ACLs, plus `COPYFILE_CLONE`. On the same APFS volume this clones; elsewhere `copyfile` falls back to a normal copy by itself. After the call the engine checks `COPYFILE_STATE_WAS_CLONED`: a clone fired no progress callbacks and is reported as complete at once. For normal copies the status callback supplies progress, cancellation (by returning `COPYFILE_QUIT`) and pause (by blocking). Because a clone implies an exclusive create, and because of the temporary-name rule of [ADR 0013](0013-transfer-engine-design.md), every copy goes to `.<name>.cfmpart` and is then renamed.

2. **Preserve what Finder preserves** between local volumes: permissions, extended attributes (which carry Finder tags, the quarantine attribute and resource forks), ACLs, modification date and creation date. BSD flags and the creation date are applied after the rename. Set-user-ID and set-group-ID bits are always cleared.

3. **Move is a rename within a volume and copy, verify, delete across volumes.** The engine learns that a rename would cross volumes from the failed rename and then copies each file, verifies it (size by default) and only then removes the source.

4. **Delete means Move to Trash**, through `FileManager.trashItem`, executed in the engine. Permanent delete is a separate command that always confirms. The engine never deletes permanently in place of a trash; if a volume has no Trash, the item fails and the app asks.

5. **Bookmarks without security scope.** Favourites and restored tabs store plain bookmark data together with the path text, so they survive renames, moves and volumes mounted at a new path. Security-scoped bookmarks are not used.

6. **Full Disk Access on demand.** It is requested only when the user browses to a protected location (and offered, never required, in onboarding), through a guide sheet. Detection is a probe that tries to read a known protected path, with three results: granted, not granted, unknown. The probe opens and reads; `stat` succeeds without the grant, and only `EPERM` counts as "not granted". Its paths were confirmed for the "not granted" result in spike S5.

7. **Protected containers are shown as protected.** Other developers' containers and group containers return "permission denied" silently on macOS 27; the app shows an "Access needed" state that explains it and points to System Settings. It does not retry or work around the protection.

8. **Permissions in v1**: display of owner, group, mode, the locked flag and ACL entries; editing of mode bits and the locked flag for items the user owns. Finder tags are read and written with `URLResourceValues.tagNames`.

9. **No privileged operations in v1.** The engine runs as the user and never asks for an administrator password.

## Alternatives rejected

| Alternative | Reason for rejecting it |
|---|---|
| `FileManager.copyItem(at:to:)` | Gives no progress and no cancellation during a file, and does not say whether it cloned. Unusable for a queue with progress bars. |
| Reading and writing the bytes ourselves (the streaming loop used for remote transfers) for local copies too. | Loses cloning, and we would have to copy extended attributes, ACLs, flags and sparse regions by hand, with every omission a silent data loss. |
| `clonefile(2)` directly, with our own fallback. | Superseded by the amendment for `M2-T07`. `copyfile` with `COPYFILE_CLONE` already does exactly this and falls back by itself; calling `clonefile` adds a second code path for no gain. |
| `copyfile` with `COPYFILE_RECURSIVE` for whole folders. | Faster for large trees, but conflicts, progress, pause and errors would be per tree instead of per item, and the engine's uniform item model would not apply. Rejected in v1; can be reconsidered for clone-only copies of whole folders. |
| `NSFileCoordinator` around every operation. | Needed for iCloud Drive and File Provider locations, where it is used; pure overhead for ordinary bulk copies. |
| Trashing through `NSWorkspace.recycle` or by scripting Finder. | `NSWorkspace` is AppKit, which the engine modules do not import; scripting Finder needs an Automation permission prompt and makes the engine depend on Finder running. Kept as the fallback to evaluate in spike S5 if "Put Back" does not work with `trashItem`. |
| Permanent delete as the default, or as a silent fallback when there is no Trash. | Unrecoverable data loss from a single key press. |
| Security-scoped bookmarks. | Documented for sandboxed apps only; they add start and stop bookkeeping and bring nothing to a non-sandboxed app. |
| Storing only paths for favourites and tabs. | A renamed folder or a volume mounted at another path breaks the favourite. |
| Adopting the App Sandbox with user-selected folders. | A dual-pane file manager must reach arbitrary paths; also ruled out by ADR 0004. |
| Requiring Full Disk Access at first launch. | A frightening request before the user has seen any value; most users never browse protected locations. |
| Detecting Full Disk Access by reading the TCC database. | No longer possible on macOS 27 according to the release notes. |
| A privileged helper for operations that need root. | A large security surface (installation, authorisation, an XPC interface running as root) for a rare need. Deferred. |
| Performing local changes in the app process to avoid the question of which process holds the privacy grants. | Contradicts the process model: one end of a local-to-remote transfer would be in the app. Revisited only if spike S5 shows the engine cannot get access. |

## Consequences

Good:

- Copies on one APFS volume are instant and take no space; the user sees them as complete at once.
- A local copy keeps tags, ACLs, resource forks and dates, as Finder does.
- Delete is recoverable by default, both through the Trash and through the app's own undo.
- Favourites keep working when folders are renamed or drives are reconnected.
- The app works without Full Disk Access and explains itself where the system blocks it.

Costs and risks:

- Per-file `copyfile` calls make copying a very large tree on one volume slower than one recursive clone would be.
- A paused local copy holds a blocked thread in the engine; a local copy does not resume after an engine restart.
- Three behaviours rest on the manual steps of spike S5; until then "local changes run in the engine" is the working assumption and moving them into the app the documented fallback. If the engine does not inherit the app's grants, users may see prompts that name a second program or may have to grant Full Disk Access twice, and the process model for local changes must be reopened in the architecture document. If no probe is reliable, the guide sheet cannot confirm success and must say so. If "Put Back" does not work, the Trash route changes or the limitation is documented.
- Locked files, volumes without a Trash and other apps' containers produce failures the user must act on; the app does not smooth them over.
- `Capabilities` is one value per file system, but local volumes differ in case sensitivity, cloning and Trash support. Until the contract can express that, `LocalFS` decides internally and the engine confirms with `stat` ([local-files.md](../local-files.md) section 15).

## Spikes

| Spike | Question | Pass criterion | If it fails |
|---|---|---|---|
| S5 (a) | Does `CleanerFilesEngine.xpc` inherit the app's Full Disk Access and per-folder grants? | With the app granted, the engine reads and writes `~/Desktop` and a Full Disk Access location without a further prompt, on macOS 27.0 and the current 27.x, signed with Developer ID and hardened runtime. | Reopen where local changes run (architecture). |
| S5 (b) | Which probe detects Full Disk Access on macOS 27? | A probe that reports correctly with access on, off, and on a fresh user account. | Guide sheet without automatic confirmation. |
| S5 (c) | Does Finder offer "Put Back" for items trashed by the engine with `FileManager.trashItem`? | "Put Back" is offered and restores the item. | Evaluate `NSWorkspace.recycle` from the app, or document that only the app's undo restores items. |
| S5 (d) | Which process name appears in privacy prompts caused by the engine? | The prompt names CleanerFiles. | Adjust usage strings and onboarding text; consider (a). |

## Spike result

**S5, 2026-12-28: open for its manual steps** (listed once, in roadmap task `M0-S5`). macOS 27.2.1, development signature; nobody was at the screen, and no grant was given. The spike's program targeted macOS 26.0; the checker rebuilt it for 27.0 and repeated the probe, the attribution and the Trash with the same results. Report: `spikes/S05-tcc/RESULT.md`.

| Point | Result |
|---|---|
| (a) Attribution | The engine and a child process of it are attributed to the app; the system looks up the grant under the app's identifier. That a grant covers them is a strong inference, not shown. |
| (b) Probe | Without the grant, opening `~/Library/Safari`, `~/Library/Mail`, `~/Library/Messages`, the Time Machine preferences file or `~/.Trash` fails with `EPERM` in both processes, and no prompt appears. The "granted" answer is untested. |
| (c) Trash | `trashItem` from the engine returns the new path (8 to 55 ms) and renames on a collision. Moving the item back by that path works without Full Disk Access, also after a restart; `~/.Trash` cannot be listed. The records of the original place are written; Finder's menu was not seen. |
| (d) Prompts | One prompt was logged, attributed to the app. It was the prompt for a folder that a cloud service manages, which has its own usage string (`NSFileProviderDomainUsageDescription`). The name in it followed the bundle's file name; whether a display name changes that is untested. |

A read of a protected folder blocks its thread for as long as the prompt is open. The engine and the app therefore do such reads outside any actor and show a waiting state.

Not tested: plain Desktop, Documents, Downloads, removable and network volumes; a copy out of `~/Library/Mail`; real `ssh` reading a key in Documents; Developer ID; macOS 27.0; a fresh account; the System Settings address, which was found in system files but not opened.

## Amendment, 2026-12-28 (`M2-T06`)

- Every changing operation of `LocalFS` refuses a symbolic link anywhere in the path, not only below the destination root of a job. Only links in `/` itself are resolved. `LocalFS` gets an absolute path without a trusted root, so it cannot tell a link that the user opened from one that was swapped in.
- The cost: changes are refused in a folder that was entered through a link, such as a provider's link in the home folder (`~/Dropbox`) or `/Volumes/<startup disk>`. The product owner has yet to decide whether the folder that the user opened is resolved once (roadmap section 9, gap 17).
- A rename of one hard link onto another of the same file fails with `alreadyExists`, also with `overwrite`.

## Amendment, 2026-12-28 (`M2-T07`)

- Copies use `fclonefileat` and then `fcopyfile` on open descriptors instead of `copyfile` with `COPYFILE_CLONE`. `copyfile` takes only paths and `fcopyfile` never clones, so one call cannot keep the no-follow rule. This replaces the first point of the decision and the rejection of `clonefile` with our own fallback.
- `LocalFS` returns the copy unlocked and with its creation date; the engine locks it after the rename.
- An extended attribute that the target refuses fails the copy. On macOS 27.2 `fcopyfile` itself fails for `ENOTSUP`, `EPERM`, `EACCES`, `EINVAL` and `ENOSPC` from an attribute (measured with a simulated failure of `fsetxattr`). The cost: a volume that stores no attributes at all refuses every file that has one. No such volume was available to test.
- An item is trashed through a `/.vol` URL of its opened parent directory. A Trash folder that cannot be made gives `unsupported`.

## Amendment, 2026-12-28 (`M1-T09`)

- The volume list uses DiskArbitration for its notifications and `FileManager.unmountVolume(at:options:)` for eject instead of `NSWorkspace`, because the engine also loads `LocalFS` and does not load AppKit.
- FSEvents does not report the unmount of a watched volume as "root changed" (measured on macOS 27.2 with an ordinary detach of a disk image). The volume list is the only signal for a volume that disappears.

## Sources

All from [research/platform.md](../research/platform.md), checked 2026-12-27 on macOS 27.2.1 (26B131) with Xcode 27.1 (27A9275).

- `copyfile(3)`: local manual page (`man copyfile`) and SDK header `usr/include/copyfile.h`, macOS 27 SDK. Clone flags, exclusivity, absence of progress callbacks after a clone, `COPYFILE_STATE_WAS_CLONED`, `COPYFILE_DATA_SPARSE`.
- That a clone and a byte copy carry the ACL (not to exFAT): shown by the tests of `M2-T07`. The creation date is kept because `LocalFS` sets it.
- `FileManager.trashItem(at:resultingItemURL:)`: https://developer.apple.com/documentation/foundation/filemanager/trashitem(at:resultingitemurl:) . "Put Back" in Finder is **unverified** (S5 saw its records written).
- `NSFileCoordinator`: https://developer.apple.com/documentation/foundation/nsfilecoordinator . Coordinating only ubiquitous and File Provider items is the research note's judgement, not an Apple statement.
- FSEvents: SDK header `FSEvents.framework/Headers/FSEvents.h`, macOS 27 SDK (`FSEventStreamSetDispatchQueue`; run-loop scheduling deprecated since macOS 13).
- Finder tags: `NSURLTagNamesKey` (macOS 10.9+); Swift `URLResourceValues.tagNames` setter from macOS 26.0, read from `Foundation.swiftinterface` in the macOS 27 SDK.
- Bookmark security scope is for sandboxed apps: https://developer.apple.com/documentation/foundation/nsurl/bookmarkcreationoptions/withsecurityscope
- Developer ID capabilities, App Sandbox not required: https://developer.apple.com/help/account/reference/supported-capabilities-macos
- macOS 27 release notes (apps can no longer access the TCC database; other teams' containers and group containers denied without a prompt): https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes
- Report that the TCC database probe fails even with Full Disk Access granted: Apple Developer Forums thread 841091, known from a search snippet only, **unverified**: https://developer.apple.com/forums/thread/841091
- Absence of a public API for Full Disk Access detection; a probe by reading another protected location; inheritance of privacy grants by an XPC service: unverified in the research note, partly measured in S5 (above).
- The `x-apple.systempreferences:` URL for the Full Disk Access pane: not in the research note. Candidate from S5, not opened: `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`.
- Quick Look needs a file URL (`QLPreviewItem.previewItemURL`): https://developer.apple.com/documentation/quicklookui/qlpreviewitem
