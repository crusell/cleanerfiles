# 0020: SMB shares through the system mount

## Status

Accepted, 2026-12-28. The product owner asked for SMB support in v1 on that date. Of the points under "To be measured", 1 to 3 are still open: they need a person at the screen.

## Context

SMB is the file sharing protocol of Windows, Samba, most NAS devices and macOS itself. macOS has an SMB client in the kernel. A **mount** makes a share appear as a folder, normally under `/Volumes`. **NetFS** is the public system framework that asks macOS to mount a share. The **NetAuth agent** is the system process that NetFS calls go through; it shows the system's own sign-in window.

[local-files.md](../local-files.md) already treats a network volume mounted by Finder as part of the local file system. A favourite on a share that is not mounted is not found: favourites never mount (section 10 there).

Facts read on 2026-12-28 in `NetFS.h` of the macOS 27 SDK, unless another source is named:

- `NetFSMountURLSync`, `NetFSMountURLAsync` and `NetFSMountURLCancel` are public and not deprecated. They mount a URL and return the POSIX path of each mount point.
- The calls go through the NetAuth agent. If the URL has no password and one is needed, the user is prompted with a window.
- If the URL names only a server, the user is prompted with a window to select one or more shares.
- A user name and a password can be passed as arguments; they override those in the URL.
- The result is 0, a positive `errno` value or a negative `OSStatus`; -128 means that the user cancelled. The header lists further codes for expired passwords, restricted accounts, no shares, no common sign-in method and no common protocol version.
- After `NetFSMountURLCancel` the completion block is not called.
- The open option `kNAUIOptionKey` can suppress the sign-in window, and `kNetFSAllowLoopbackKey` allows a mount from the Mac itself. A mount is "soft" unless the caller says otherwise, which means that file system calls fail after some seconds when the server is gone (`mount_smbfs` manual page).
- `volumeURLForRemountingKey` in Foundation gives the server address of a mounted network volume.
- By default macOS accepts at least NTLMv2 for sign-in and requires signing for SMB 2 and 3; encryption is not forced (`nsmb.conf` manual page).

## Decision

1. **No SMB protocol code of our own.** The app mounts the share through NetFS and shows the mount point in the pane as part of `FileSystemID.local`. There is no SMB backend, no engine session, no pool and no `FileSystemID.connection` for an SMB connection.
2. **SMB is a saved connection type.** `ConnectionProtocol` gets the case `smb`, with one option, `smb.share`. `smb://` is accepted by Connect to Server. The portable modules know the type and its validation, nothing more.
3. **The app process mounts.** `NetworkShareMounter`, a macOS-only part of `LocalFS`, calls `NetFSMountURLAsync` off the main actor. The engine cannot be used: a mount can show a window, and the user answers it in the app's login session. The rule that the engine owns all network I/O still holds for our code: the app opens no socket and moves no file data; the NetAuth agent and the kernel do. All changes to files on the share run in the engine, as for every local volume.
4. **macOS asks for the password.** The app passes the address and the user name, never a password. The editor has no password field for SMB, and nothing about SMB is stored in the app's Keychain items. This is the simplest safe choice: the secret never enters our processes, and Kerberos, guest access and changed passwords are handled by the system window.
5. **A mounted share is reused.** Before it mounts, the app compares the server, port, share and user with the remount address of each mounted volume. Without a share name the system's share picker is used.
6. **Only a user action mounts.** Launch, restored tabs and background work never do.
7. **Disconnect is Eject.** It follows the existing eject rule: check the queue, move the panes away, unmount.

The behaviour, the address format and the error table are in [local-files.md](../local-files.md) section 12.1.

## Alternatives rejected

| Alternative | Reason for rejection |
|---|---|
| A bundled client library such as libsmb2 | It is LGPL, so it must be linked dynamically and signed as a separate library. We would own credentials, signing, encryption and Kerberos, and would need a full backend with its conformance and fault tests. The system client already does all of this. |
| Telling the user to mount in Finder | The share would work in the pane, but could not be saved, grouped, synced or opened from the app. |
| `mount_smbfs` or `mount -t smbfs` as a child process | We would have to pass a password on a command line or to a prompt, create the mount point and parse error text. |
| Our own password sheet and Keychain item, passed to NetFS | It would allow the password to sync with the connection, but it puts the secret in our process and copies what the system window does. It is the fallback if the measurements below show that the window is unusable. |

## Consequences

Good:

- No new dependency and no new code that parses data from a server.
- Transfers, conflicts, Quick Look, sync, search and undo work as on any network volume.

Bad:

- A share is mounted for the whole Mac: other apps and Finder see it, and it stays mounted when the app quits.
- No change events from other computers, possibly no Trash, and a server that stops answering can block a system call. [local-files.md](../local-files.md) sections 4, 5.6 and 5.8 cover this.
- "Sync with iCloud" carries the connection but never its password. The user signs in once on each Mac.
- The app cannot tell the user whether a connection is encrypted, so it shows neither the lock nor the "Not encrypted" indicator for SMB.
- Files copied from a share are local copies: they keep the attributes they have and get no quarantine attribute from us ([security.md](../security.md) section 4.4).

## To be measured

`M3-T26` records the answers here in a section "Measured results".

1. Does the system window offer to remember the password in the Keychain, and does the next mount from our app then work without a window? The header does not say. If not, the user signs in at each mount, which is accepted for v1.
2. In front of which window does the sign-in window appear, and does the call return -128 when it is cancelled?
3. Does a mount from our app need the Local Network permission, and to which process does macOS attribute it? Apple's technical note TN3179 exempts daemons started by launchd, but says nothing about NetFS. If it does, `NSLocalNetworkUsageDescription` is added to `scripts/Info.plist`.
4. What does NetFS return for a share that is already mounted, also under another name of the same server or as another user?
5. Which codes arrive for an unknown host, a closed port, a wrong password without a window, and a missing share?
6. Does a high port in the URL work, and does a server on `127.0.0.1` need `kNetFSAllowLoopbackKey`?
7. Can a mount with a password and without a window run unattended under `swift test`?
8. Is `DOMAIN;user` or `DOMAIN\user` the form that NetFS accepts in the user argument?

## Measured results

On macOS 27.2.1 (2026-12-29), against Samba 4.22 in a container on `127.0.0.1:4450`, with a small command-line program and `Integration_Local_SMBMount`. Both pass a password and forbid the window.

1. **Open.** It needs the window.
2. **Open.** It needs the window.
3. **Open.** A mount from `127.0.0.1` needs no permission. That says nothing about a server on the local network.
4. A share that is mounted already gives 17 (`EEXIST`) at once, with its mount point: also as `localhost` instead of `127.0.0.1`, and also with a wrong password. Another user of the same server was not tried.
5. A wrong password gives 80 (`EAUTH`), and so does none. A closed port gives 61 (`ECONNREFUSED`). An unknown host name gives 65 (`EHOSTUNREACH`), the same as a host that cannot be reached. **A missing share gives 60 (`ETIMEDOUT`)**, after 0.4 s and also while another share of the server is mounted, so it cannot be told from a server that does not answer. All of them arrive in the completion block, not as the return value of the call. No share name gives 32 (`EPIPE`), because the picker is a window.
6. A high port works, and `kNetFSAllowLoopbackKey` is not needed.
7. Yes, under `swift test`, also with the screen locked.
8. `DOMAIN\user`. `DOMAIN;user` is refused with `EAUTH`, although the remount address of the volume has that form. The mounter converts it.

Also measured:

- macOS passes on what the server tells it: a file made on the server is reported through FSEvents after 0.1 to 0.3 s, as "must scan subdirectories". This depends on the server, so the look every 10 s stays.
- When the given password is refused, macOS (`NetAuthSysAgent`) goes on to the NTLM sign-ins that it has kept, also those of another user name and of another server address. It keeps one while a share is mounted, and sometimes longer: once it stayed after a test run in which an eject failed and the server stopped. The server then sees the first user, but the remount address shows the name that was asked for. So a mount that works does not prove that the password is right.
- After the server has stopped, `statfs` and the resource values of the mounted share often block, for more than 60 s or until the share is ejected; on an idle Mac they mostly do not. `getfsstat` with `MNT_NOWAIT` does not block. `VolumeList` therefore reads network volumes apart from the others and for a limited time, and a disk image that is attached then is in the list within 1 s. The share can be ejected. A server that is frozen but keeps its connection was not tried.

## Sources

All read on 2026-12-28.

- `NetFS.framework/Headers/NetFS.h` and `Foundation.framework/Headers/NSURL.h` in the SDK of Xcode 27.
- Manual pages `mount_smbfs(8)` and `nsmb.conf(5)` on macOS 27.2.
- TN3179, Understanding local network privacy: https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy
- **Unverified**: the licence and features of libsmb2 (from general knowledge).
