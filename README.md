# CleanerFiles

**A native dual-pane file manager for macOS: your Mac on one side, your servers on the other.**

> **In development.** There is no release yet, and the app works with local folders and with SFTP, SCP, FTP, FTPS, S3 and WebDAV servers so far. The first releases will be a beta for a while. What works today is listed under [Status](#status).

## What it will do

- Show two panes side by side, with tabs and a keyboard shortcut for everything.
- Browse local folders, SFTP, SCP, FTP and FTPS, S3 and WebDAV servers and SMB shares, and look inside archives (zip, 7z, RAR and tar, also in several parts, ISO and CAB).
- Copy and move through a queue that resumes after an interruption and asks before it replaces a file.
- Prepare transfers to many folders, start them together, and save the list to send the same files again later.
- Synchronise folders, edit remote files in your own editor, rename in batches and open an SSH terminal.

It will need macOS 27 and a Mac with Apple silicon.

## Status

| Part | State |
|---|---|
| Design | Done: [architecture](docs/architecture.md), [interface](docs/ui.md), [security](docs/security.md) |
| Technical trials | Under way, see [milestone 0](docs/roadmap.md#milestone-0-spikes) |
| Package, app bundle, logging and file system types | Done |
| Archives: listing, reading and copying files out of zip, tar and 7z, also zips with a password, also archives on a server (no interface yet) | Done |
| Saved connections: the Connections window with SFTP, SCP, FTP and FTPS forms, groups, Test Connection, Connect, import and export, and import of the hosts of `~/.ssh/config` | Done |
| Messages between the app and its background engine | Done |
| Background engine: starts, checks who connects, lists local folders, and the app-side client for it, which starts it again after a crash (no interface uses it yet) | Done |
| Window, pane, tab, history, selection, folder listing, sorting, filtering, commands and keyboard shortcuts: the logic | Done |
| Pane around the file list: tabs, path bar with Go to Folder, status bar, and folders that refresh by themselves | Done |
| File list of a pane: columns, sorting, selection and icons for up to 100,000 files | Done |
| Keyboard control of a pane: arrows, type to select, open a folder, switch pane | Done |
| App window: two panes side by side, stacked or alone, menu bar, toolbar, opening files in their app, sidebar with favourites and volumes, Help window, windows that come back after a relaunch, Quick Look for local files and files on servers, column view and icon view | Done |
| Search by name in a local folder and everything below it, items with a tag, and Filter in Pane | Done |
| "Open in CleanerFiles" for folders and files in Finder's context menu | Done; not yet tried by hand |
| Optional row `..` at the top of each pane that leads to the enclosing folder (View › Show Parent Folder Row) | Done |
| File commands on this Mac and on servers: copy and move to the other pane (F5, F6; a move within one volume or one server), rename in place, duplicate, new folder, new file, Move to Trash, Delete Immediately after a confirmation, and the context menu | Done |
| Drag and drop of local items between panes, windows, tabs, the path bar, favourites and other apps, and Copy, Cut, Paste, Move Item Here and Copy Path (a move within one volume); dragging items of a server to other apps, and Copy there | Done; checks at the screen open |
| Command palette (⇧⌘P): find commands, servers, favourites, recent folders and open tabs by typing, or go to a path | Done; check at the screen open |
| Remaining menu commands: Open With, Share…, Copy URL, Select by Pattern…, Swap and Equalise Panes, and tabs that move to the other pane or to a new window | Done; check at the screen open |
| Settings (⌘,): the window with what can be set so far, in eight tabs, with three presets of shortcuts and shortcuts of your own, the app for editing files on servers, and the list of trusted host keys | Done; check at the screen open |
| Edit a file on a server in an app on this Mac (F4): every save is uploaded, and CleanerFiles asks first when the file has changed on the server | Done; check at the screen open |
| Terminal on a server with SFTP or SCP: Open Terminal Here starts a shell in the folder of the pane over the open connection, without signing in again; several sessions, find, a question before several lines are pasted, and a shell that can follow the pane | Done; check at the screen open |
| Undo and redo of a move, a rename and Move to Trash on this Mac, 20 steps for each window | Done |
| Rename Items…: new names for many items of a folder from rules (replace, add, number, change case, date, remove), with a preview that shows conflicts, and one Undo for all on this Mac | Done; check at the screen open |
| Inspector: the details of the selected items, folder sizes on request, and changes of permissions, tags and the locked flag as jobs of the queue | Done; permissions on a server wait for remote folders in the app |
| Prepared transfers: collect copies and moves to several folders, also on servers (⇧F5, ⇧F6), review them in the transfer panel and start them together with Go; they are kept when you quit. Copies can be saved as a named list and sent again later | Done |
| Transfer queue: job and item model, the journal that keeps the queue through a crash, the expansion of folders into items, the scheduler with priorities, pause, resume, cancel, reordering and the speed limit, and carrying the items out: copy, move, delete, Move to Trash, new folders, files and links, continuing an interrupted copy, recovering after a crash of the engine, trying again after an interruption, asking whether to resume or start over, pausing when the disk is full, answering conflicts, checking each copy, keeping dates, permissions and locks, and running all of it in the background engine, which keeps the queue through a quit or a crash. The transfer panel, the toolbar item, progress on the Dock icon, the question at quit and ejecting a volume in use are in the app; when an item already exists, a sheet asks what to do | Done |
| Reading and changing local files: write, new folder, rename, delete, attributes, tags, checksums (no interface yet for checksums) | Done |
| Copying local files and Move to Trash | Done |
| Watching local folders for changes, and the list of mounted volumes with eject | Done |
| FTP and FTPS: signing in to a server, TLS, reading server replies and folder listings, data connections in passive and active mode, encrypted for FTPS with the TLS session of the sign-in, and browsing, uploading, downloading with resume, renaming and deleting, with a warning before a password travels unencrypted | Done |
| SSH: logging in through the system's `ssh` with a password, a key, a certificate, an agent or a one-time code, also through a jump host, checking and remembering host keys, and opening channels | Done |
| Legacy SCP for servers without SFTP: browsing and transfers in a limited mode, also as the automatic fallback of an SFTP connection | Done |
| SFTP: the protocol's packets, including the OpenSSH extensions, opening a session on a server, reading and writing files with resume, listing folders, renaming, deleting, copying on the server and setting dates and permissions, all through the background engine (opened from the Connections window, the sidebar or Connect to Server) | Done |
| S3 and WebDAV: the shared HTTP client, the file operations of S3 with uploads that can be resumed, and those of WebDAV, with large uploads to Nextcloud in chunks, and waiting as long as a busy server asks | Done |
| S3 and WebDAV in the app: connections with presets for Amazon S3, Cloudflare R2, Backblaze B2, Wasabi and other stores, temporary keys, and a warning before anything travels unencrypted | Done; check at the screen open |
| Server connections in the background engine: connect and disconnect, one set of sessions per connection, reconnection, and the transfer queue using them | Done |
| Prompts for passwords, passphrases, one-time codes, host keys and certificates that fail their check | Done |
| Connect to Server (⌘K) with an address or a saved connection, favourite servers in the sidebar, and panes that say how their connection is (SFTP, FTP and FTPS so far) | Done |
| Synchronise Folders… (⌃⌘Y): compare two folders on this Mac or on a server, review every copy and deletion, run it as one group of the transfer queue, and save the folders and options as a preset | Done; checks at the screen open |
| Other servers | Planned, see the [roadmap](docs/roadmap.md) |

## Build from source

Requirements: macOS 27, Xcode 27 and a code-signing identity in your keychain.

```bash
git clone https://github.com/crusell/cleanerfiles.git && cd cleanerfiles
```

```bash
scripts/bundle.sh && open build/CleanerFiles.app
```

An app built like this cannot remember passwords and asks for them each time. For that macOS wants a provisioning profile of the team that signs the app; `PROVISIONING_PROFILE=<file> scripts/bundle.sh` embeds it. The identifiers in `scripts/Entitlements/CleanerFiles-profile.entitlements` and the access group in `CredentialStore.swift` are those of this project's team.

Both panes show the home folder. To start in other folders:

```bash
open -n build/CleanerFiles.app --args -leftFolder ~/Documents -rightFolder ~/Downloads
```

| Command | Does |
|---|---|
| `scripts/bundle.sh` | Builds `build/CleanerFiles.app` |
| `scripts/make-large-folder <new directory> <count>` | Creates a folder with that many empty files, to try the file list |
| `swift test` | Runs the tests that need no server |
| `scripts/test-servers up` | Starts the test servers in containers (Docker Engine 25 or later); see [Test servers](Tests/Servers/README.md) |
| `scripts/test-fault` | Runs the fault tests against those servers and repeats a failed test once |
| `scripts/test-cloud` | Runs the S3 tests against your own test bucket at AWS or Backblaze B2 |
| `scripts/lint` | Checks the formatting |

`bundle.sh` signs with the identity `Apple Development`. Set `CODESIGN_IDENTITY` to use another one, or to `-` to sign ad hoc. All commands are in [Testing](docs/testing.md).

## Licence

[MIT](LICENSE) © 2026 Cristoffer Crusell

The app includes libarchive, zlib, bzip2, liblzma and zstd. Their licences are in [Vendor/CArchive-LICENCES.txt](Vendor/CArchive-LICENCES.txt). It also includes [SwiftNIO](https://github.com/apple/swift-nio) and [our fork of swift-nio-ssl](https://github.com/crusell/swift-nio-ssl), which contains BoringSSL, and [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm); their licences are in those repositories.
