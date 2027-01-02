# CleanerFiles: Security and Privacy

Status: approved design, 2026-12-28, updated the same day with the results of spikes S1, S2, S3, S5, S9, S12 and S13. `Diagnostics` (section 11.2) and the entitlement check exist; the rest is not built yet.
Audience: an engineer or agent implementing or reviewing the app who has seen no other project material.

This document stands alone, but it builds on [architecture.md](architecture.md), which defines the processes and module names used here. Where the two disagree about process model or module names, architecture.md wins and this document has a bug. Platform facts come from [research/platform.md](research/platform.md) and [research/ssh.md](research/ssh.md). A statement tagged **[UNVERIFIED]** has not been confirmed from a primary source or by a test; each one is covered by a spike in section 17 or an item in section 18, and must stay tagged until that work is done.

Identifiers (decided on 2026-12-28; the full table is architecture.md section 1.1): `org.crusell.cleanerfiles` is the app's bundle identifier, `W6GD3S4634` is the Apple developer team identifier, `iCloud.org.crusell.cleanerfiles` is the CloudKit container identifier, and `https://github.com/crusell/cleanerfiles/releases/latest/download/appcast.xml` is the HTTPS address of the update feed, an asset of the newest GitHub release ([ADR 0019](adr/0019-auto-update-sparkle.md)). One placeholder remains: `<ConnectionID>` is the lower-case UUID of a connection.

## 1. Terms

- **App**: the main process, `CleanerFiles.app`. It owns the user interface, the Keychain and CloudKit.
- **Engine**: the bundled XPC service `CleanerFilesEngine.xpc`. It owns all network I/O and all mutating file operations. XPC is the macOS mechanism for typed messages between processes of one product.
- **ssh child**: a `/usr/bin/ssh` process (the OpenSSH client that ships with macOS) started by the engine, or by the app for the built-in terminal.
- **ControlMaster**: the one long-lived ssh child per SSH connection. Other ssh processes reuse its authenticated link through a Unix domain socket called the **control socket** (OpenSSH option `ControlPath`).
- **Askpass**: the helper tool `cfm-askpass`. OpenSSH runs it whenever it needs a password, a passphrase, a one-time code or a yes/no answer, instead of reading from a terminal.
- **Secret**: a password, key passphrase, S3 secret access key, S3 session token or one-time code.
- **Host key**: the public key an SSH server presents to prove its identity. Its **fingerprint** is the SHA-256 hash of that key, written as `SHA256:<base64>`.
- **known_hosts file**: a text file that lists host names with the host keys trusted for them.
- **TOFU** (trust on first use): accepting a host key the first time it is seen and detecting any later change.
- **Leaf certificate**: the TLS certificate that belongs to the server itself, as opposed to the certificates of the authorities that signed it.
- **Pin**: a stored SHA-256 hash of one specific leaf certificate that the user chose to accept for one connection.
- **Data protection keychain**: the modern macOS keychain. Access is controlled by **access groups** granted through entitlements, not by per-item access control lists. It is the only keychain that supports synchronizable items.
- **Synchronizable item**: a Keychain item with `kSecAttrSynchronizable = true`; iCloud Keychain copies it to the user's other devices with end-to-end encryption.
- **TCC**: the macOS privacy system that gates access to protected folders. **Full Disk Access** is the TCC permission that lifts most of those gates.
- **Quarantine attribute**: the extended attribute `com.apple.quarantine`. macOS uses it to run Gatekeeper checks the first time a downloaded item is opened.
- **Runtime directory**: a directory with mode 0700 that the engine creates at start for its sockets (section 5.6).

## 2. Assets

| # | Asset | Where it lives | Why it matters |
|---|---|---|---|
| A1 | Secrets for remote servers | Keychain (app only); engine memory while a connection is live | Give full access to the user's servers and buckets. |
| A2 | SSH private keys | Files the user owns (usually `~/.ssh`), SSH agents, hardware keys. Never copied by us. | Same as A1, and often reused across many servers. |
| A3 | Authenticated sessions | ControlMaster control sockets, live FTP/HTTP connections in the engine | Usable without the secret while they exist. |
| A4 | Trust decisions | App-owned `known_hosts` file; per-connection TLS pins in `ConnectionStore` | Tampering turns a network attacker into a trusted server. |
| A5 | Connection metadata (host names, user names, paths, S3 access key IDs) | `ConnectionStore` JSON files; CloudKit private database | Reveals what the user administers; changing it redirects connections. |
| A6 | Local files | The whole local file system the user can reach | The engine can read, overwrite and delete them. |
| A7 | Remote files in transit and cached copies | Engine memory; `~/Library/Caches/org.crusell.cleanerfiles/` | May be confidential; cached copies outlive the connection. |
| A8 | Integrity of the shipped code | Signed, notarized bundle; build pipeline; dependencies | A compromised build has every asset above. |
| A9 | Logs and diagnostics | Unified log, in-app Activity log, exported diagnostics | Can leak A1, A5 and A7 if not redacted. |
| A10 | The update channel | The EdDSA private key (the product owner's login keychain, account `cleanerfiles`, and one offline backup); the appcast and the update archives among the release assets of the GitHub repository `crusell/cleanerfiles`; the EdDSA public key and the feed address inside the app | Whoever controls it decides what code every user installs next. It is the way to attack A8 after release. |

## 3. Trust boundaries

```mermaid
flowchart TB
  subgraph Mac["The user's Mac, one login session"]
    subgraph Team["Code signed by our team"]
      APP["App: UI, Keychain, CloudKit, terminal pty"]
      ENG["Engine (XPC service): network, file mutation, parsers"]
      ASK["cfm-askpass"]
      EXT["Finder Sync and Share extensions (sandboxed)"]
    end
    SSH["/usr/bin/ssh children (Apple code, user's ssh config)"]
    KC[("Keychain: access group of the app")]
    FS[("Local file system, ~/.ssh, cache directory")]
    AG["SSH agents (system, 1Password, Secretive)"]
    OTHER["Other local processes of the same user"]
  end
  CK[("CloudKit private database and iCloud Keychain")]
  NET["Remote servers: SSH, FTP, S3, WebDAV"]
  UPD["Appcast host (static files over HTTPS)"]
  SMB["macOS SMB client: NetAuth agent and kernel"]

  APP <-- "B1: XPC, same-team check" --> ENG
  ENG -- "B2: spawn, argv and environment" --> SSH
  SSH -- "spawns for prompts" --> ASK
  ASK -- "B3: Unix socket, token and code-signature check" --> ENG
  APP -- "B4: access group entitlement" --> KC
  APP <-- "B5: iCloud account" --> CK
  ENG <-- "B6: TLS or plain TCP" --> NET
  SSH <-- "B6: SSH" --> NET
  APP -- "B12: share address and user name" --> SMB
  SMB <-- "SMB" --> NET
  SSH -- "B7: agent socket" --> AG
  ENG -- "B8: user privileges, TCC" --> FS
  APP -- "read-only browsing, cache reads" --> FS
  EXT -- "B9: untrusted requests" --> APP
  UPD -- "B11: signed appcast and signed zip archive" --> APP
  OTHER -. "B10: can reach files and sockets of the same user" .-> FS
  OTHER -. "must be rejected" .-> ENG
```

| Boundary | Between | What crosses | Rule |
|---|---|---|---|
| B1 | App and engine | Control messages, small payloads, secrets in replies to engine-initiated requests | Both ends require a peer signed by the same team (section 4.3). The app treats the engine as less trusted than itself, because the engine parses hostile network data (section 5.5). |
| B2 | Engine (or app, for the terminal) and ssh | Argument vector, environment, stdin/stdout bytes | No shell is involved. Every argument is validated (section 4.5). |
| B3 | Askpass and engine | Prompt text in, answer out | Socket in the runtime directory, per-connection random token, code-signature check of the peer (section 5.6). |
| B4 | App and Keychain | Secrets | Only the app target has the access group. |
| B5 | App and iCloud | Connection metadata (CloudKit); secrets (iCloud Keychain, synchronizable items only) | Secrets never go into CloudKit records. Records arriving from CloudKit are validated like an imported file. |
| B6 | Engine or ssh and remote servers | Everything a server sends | All server data is hostile until authenticated, and still untrusted in content afterwards. |
| B7 | ssh and SSH agents | Signing requests | We never talk to an agent ourselves; ssh does. |
| B8 | Engine and local file system | File contents and metadata | The engine acts with the user's full privileges. It only acts on jobs the app submitted. |
| B9 | Extensions and app | File URLs and command names | Extensions hold no secrets and no network access. The app validates what they send and never treats it as a confirmed user decision for a destructive action. |
| B10 | Other local processes | Nothing by design | They run as the same user, so file permissions do not stop them. Section 4.3 lists what they can and cannot do. |
| B11 | App (the Sparkle framework inside it) and the appcast host (GitHub release assets) | The appcast and the update archive (a zip) in; HTTPS requests with a User-Agent header out | Everything that arrives is hostile until its EdDSA signature and its code signature have been verified (section 4.7). The engine does not take part. |
| B12 | App and the macOS SMB client | Server address, share and user name out; mount point or error code in | The app never sees the password ([ADR 0020](adr/0020-smb-system-mount.md)). SMB traffic is parsed by macOS, not by us. File names and contents on the share are as untrusted as on any volume. |

## 4. Threat model

The tables use four columns: the threat, how the attack would work, what the design does about it, and what risk remains. "Fail closed" means the operation stops with an error and nothing is sent or written.

### 4.1 Network attacker

A network attacker can read, change, drop and inject traffic between the Mac and a server, but has no code on the Mac.

| Threat | Attack path | Mitigation | Residual risk |
|---|---|---|---|
| SSH man-in-the-middle on first contact | Attacker answers in place of the server and presents its own host key. | First-contact sheet shows key type and SHA-256 fingerprint; the key is saved so any later change is detected (section 6). Keys already in `~/.ssh/known_hosts` are trusted without a prompt. | TOFU: a user who does not compare the fingerprint accepts the attacker once. Accepted, as in OpenSSH. |
| SSH host-key substitution later | Attacker presents a different key for a known host. | ssh refuses to connect; the app shows the changed-key sheet where Return and Esc both disconnect; replacing the key needs two deliberate clicks (section 6.3). | A user who replaces the key without checking. |
| SSH algorithm downgrade | Attacker strips strong algorithms from the negotiation. | Negotiation is done by system OpenSSH, which authenticates the negotiation and ships with weak algorithms disabled. We never pass options that re-enable them (section 15). | Weak algorithms the user enabled in their own `~/.ssh/config`. |
| TLS man-in-the-middle or certificate substitution | Attacker presents a certificate that is untrusted, for another name, or different from the pinned one. | System trust evaluation with host-name check on every connection, including FTPS data connections. Exceptions are per connection and pinned to one leaf certificate (section 7). | A user who accepts an exception for the attacker's certificate on first contact. |
| TLS version downgrade | Attacker forces TLS 1.0 or 1.1. | Minimum TLS 1.2 in every backend; no setting lowers it in v1. | Servers limited to TLS 1.0/1.1 cannot be used. |
| FTPS downgrade to plain FTP | Attacker removes `AUTH TLS` from the server's feature list or rejects it. | For an explicit-FTPS connection the client sends `AUTH TLS` regardless of the feature list and fails closed if it is refused. It requires a protected data channel (`PROT P`) and fails closed otherwise. It never clears the control channel (`CCC` is not supported). | None for FTPS connections. |
| HTTPS to HTTP redirect, or redirect to another host | Server or attacker answers with a redirect so credentials go elsewhere. | `HTTPTransport` does not follow a redirect to a different scheme, host or port. The error names the new address so the user can edit the connection. | None. |
| Plain FTP or HTTP WebDAV sniffing | Attacker reads the password and data. | Persistent "Not encrypted" indicator, and a warning before the first password is sent (section 7.4). | Full exposure if the user proceeds. This is inherent in the protocol. |
| Replay of S3 requests | Attacker captures a signed request. | HTTPS by default; SigV4 signatures cover method, path, headers and time, and expire after 15 minutes. | On `http://` S3-compatible endpoints a captured request can be replayed within 15 minutes. |

### 4.2 Malicious or compromised server

The server is authenticated but hostile, or an attacker controls file names on an honest server.

| Threat | Attack path | Mitigation | Residual risk |
|---|---|---|---|
| Path traversal in listings | A listing returns names such as `..`, `.`, an empty name, or names containing `/` or a NUL byte. | Backends drop such names before building an `Entry` and count them (FTP and SFTP leave `.` and `..` out without a warning, because servers send them in every listing); the pane shows "N items with unsafe names hidden". `VFSPath` cannot hold `.` or `..`. S3 keys are split on `/`; keys with empty components are hidden the same way. | None known. |
| Path traversal in archive entries | An archive holds entries named `../../x`, `/etc/x`, or reaching out through a symlink entry. | `ArchiveBackend` maps entry names to `VFSPath` components with the same filter; a leading `/` is stripped so the name is relative to the archive root. A name with a NUL byte is cut at that byte, because libarchive does not show the rest. Hard-link entries are presented as plain files and never created with `link()`; one whose target is not in the archive is an empty file. Of two entries with one name the later counts, so a file below a link makes a folder of it. Extraction goes through `TransferEngine` and the local write rule below. | None known. |
| Symlink tricks during recursive download or extraction | The tree contains a symlink `x` pointing outside the destination, then files under `x/`. | Symlinks are recreated as symlinks and never followed, on both sides; no setting changes this ([transfers.md](transfers.md) section 9.6). Local write rule: every create, open, mkdir and rename under a job's destination root uses descriptor-relative calls (`openat`, `mkdirat`, `renameat`) with `O_NOFOLLOW_ANY`, so no symlink inside the destination is ever traversed. `LocalFS` applies this to the whole path, not only below the destination root; only links in `/` itself are resolved. A folder that meets a link from an earlier job is a `typeMismatch`, which no policy decides: the user is asked, and Replace puts a real folder in the place of the link. Finder tags are written through `/.vol/<device>/<file id>` after a check that the item is no symbolic link. | A downloaded symlink is inert data that points wherever the server chose; the user may open it later. |
| Dangerous permission bits | Server or archive supplies setuid, setgid or sticky bits, or owner ids. | Modes are masked with `0777` on download and extraction. Ownership is never applied. | None. |
| Oversized or malformed protocol messages | Huge length fields, endless lines, endless listings, to exhaust memory. | Fixed limits, all fail closed with `VFSError.protocolViolation`: SFTP packet 256 KiB plus 1 KiB of header, whatever the server's `limits@openssh.com` reply says, because the codec never requests more than 256 KiB ([protocols.md](protocols.md) section 4.2); FTP control line 8 KiB, multi-line reply 1,000 lines, listing line 8 KiB; legacy SCP listing line or recovery record 32 KiB, scp record or error text 8 KiB, text before its start marker 64 KiB; WebDAV and S3 XML with 64 KiB per text node, element depth 32 and 2,000 attributes per element, WebDAV parsed as a stream with at most 4 MiB without a new `response`, S3 as a whole document of at most 16 MiB and 100,000 elements; any listing stops at 1,000,000 entries; ssh stderr is kept in a 64 KiB ring buffer. Parsers are written in Swift and fuzzed ([testing.md](testing.md)). | Slow-drip denial of service; covered by timeouts in [protocols.md](protocols.md). |
| Terminal escape sequences and control characters in file names and banners | Names or banners contain ESC sequences, newlines or bidirectional-override characters to mislead the user, corrupt logs or inject commands. | Display: C0 and C1 control characters are drawn as visible placeholder glyphs; bidirectional override and isolate characters are drawn as visible marks and do not reorder text. Banners and server messages are shown as plain text, control characters removed, at most 4 KiB, never as markup or links. Logs: control characters are escaped by the logging wrapper (section 11). Terminal: the app never types a path into the terminal if it contains a control character; other paths are shell-quoted first. | "Copy Path" puts the exact name on the pasteboard; pasting it into a terminal is the user's action. |
| Hostile output in the built-in terminal | Remote output uses escape sequences to write the clipboard, set a misleading title or start a file transfer. | Terminal defaults in section 15: clipboard access by escape sequence off (a setting lets a server write the clipboard, never read it), inline-image protocols off, links open only on ⌘-click after showing the destination. **[UNVERIFIED]** that SwiftTerm exposes a switch for each; if not, the delegate callbacks ignore the request. | Bugs in SwiftTerm's parser run in the app process. |
| Encrypted symbolic links in zip archives | libarchive returns the target of a ZipCrypto-encrypted link as ciphertext, without an error (spike S9). | The link target of an encrypted entry is never used, shown or recreated. | None known. |
| Zip bombs and oversized archives | A small archive expands to fill the disk or memory. | Index limit of 1,000,000 entries, folders that no entry names included, and of 256 MiB of names, link targets and owners; an index whose file would exceed 512 MiB is not cached; an archive inside an archive is never opened as a folder in v1 ([protocols.md](protocols.md) section 9.4), it is an ordinary file that the user can copy out; reading an entry stops when it exceeds its declared size; going past an entry that unpacks to gigabytes can be cancelled (in a solid 7z the caller goes on, and the thread ends when libarchive returns); any extraction stops when free space on the destination volume falls below 1 GiB (not built yet: today a file of 64 MiB or more is refused when it does not fit, and a smaller one fails when a write does). | The user can still fill the disk up to that reserve. |
| FTP PASV redirection and bounce | The `PASV` reply names another host so the client connects to, or sends a file to, a third party. | `EPSV` is tried first because it carries no address. For `PASV` the address in the reply is ignored and the data connection always goes to the control connection's peer address. Ports below 1024 are refused. In active mode the listener accepts one connection, only from the control peer's address. | None known. |
| Hostile `ls` output in legacy SCP mode | A file name with newlines forges extra listing lines; shell start-up files print noise. | Output is parsed only between two random 128-bit markers printed before and after each command. `LC_ALL=C` is set. The markers alone do not stop a forged line inside one listing (shown in spike S12), so the listing command is chosen for output that escapes names, or a second pass reads the names raw ([protocols.md](protocols.md) section 5.5). Lines that do not parse as a complete entry are dropped and the pane shows "listing may be incomplete". Names with control characters are shown but every operation on them is refused in this mode. | The server itself can lie about its own files in any protocol. On a server whose `ls` offers none of the three safe forms, plain `ls -lan` is used and a name with a newline can still forge an entry. Limited mode stays fragile; the pane carries the "limited" badge. |
| Hostile file names in the legacy SCP byte stream | `scp -f` sends a `C` record whose name differs from the requested file. | The name in the record is ignored; data is written to the path the engine chose. `scp -r` is never used: `TransferEngine` walks trees and fetches one file per command. Declared size is enforced. | None known. |
| WebDAV and S3 XML entity expansion | The response declares entities that expand to gigabytes or pull in external resources. | Neither protocol needs a DTD, so a document with `<!DOCTYPE` is refused with `protocolViolation` before `XMLParser` sees it, and so is one with a zero byte or with a declared encoding other than UTF-8 and US-ASCII, because UTF-16 or UTF-7 would hide the word. The delegate of `XMLParser` is not enough: with external entity resolution off, macOS does not report an external entity, and on Linux FoundationXML crashes on a notation declaration without a public identifier (measured, macOS 27.2.1 and Swift 6.4.2). External entity resolution stays off. Tests include a "billion laughs" document and an external-entity document. | None known. |
| Prompt spoofing to steal a stored secret | An SSH server sends a keyboard-interactive prompt that imitates a passphrase or password prompt so the engine answers from the Keychain. | Stored secrets are used only for prompts that match the exact expected text built from the connection's own fields (section 5.7). Everything else is shown to the user as quoted server text and is never auto-answered. | A user who types a secret into a spoofed prompt. The sheet states which server is asking. |
| Engine compromise through a parser bug | Memory corruption in C code inside the engine (libarchive, BoringSSL inside swift-nio-ssl, SQLite). | Hardened runtime; our own parsers are Swift; the engine holds no Keychain access and can obtain secrets only for connections the app asked it to open (section 5.5). | The engine is not sandboxed, so a compromise has the user's file access. See section 18, item 6 (a sandboxed archive helper is not in v1). |

### 4.3 Other local processes

These run as the same user without our team's signature. Malware with the user's privileges can already read the user's files; the aim is to give it nothing extra, in particular no stored secrets and no free authenticated sessions.

| Threat | Attack path | Mitigation | Residual risk |
|---|---|---|---|
| XPC connection spoofing | A process connects to the engine and submits jobs, or poses as the engine to the app. | A bundled XPC service is reachable only through the app bundle that contains it. The engine requires `XPCPeerRequirement.isFromSameTeam` on its `XPCListener` and again on every accepted session, because an accepted session does not inherit the listener's requirement; the app's `XPCSession` sets the same requirement on the engine. Spike S13 saw ad hoc signed peers refused in both directions; a client signed by another team was not tried. One debug-only exception is in section 13.1. Release builds carry no entitlement that allows code injection (section 13). | Other software signed by our own team is trusted. An ad hoc debug bundle has no peer check at all (section 13.1). |
| Askpass socket abuse | A process connects to the askpass socket and asks for a password, or answers a prompt. | Section 5.6: socket in the 0700 runtime directory; 256-bit per-connection token compared in constant time; the peer's code signature must be `cfm-askpass` from our team; a request is accepted only while that connection is waiting in authentication. The socket only receives prompts; it never hands out a stored secret to a prompt that fails the match in section 5.7. | A same-user process cannot read the environment of `/usr/bin/ssh`, but it can read that of a waiting `cfm-askpass`, also with the hardened runtime (measured on macOS 27.2.1). With that token its own program fails the code-signature check, but it can run the bundled `cfm-askpass` itself, and then gets the answer to a prompt that it wrote. Until roadmap task `M3-T06`, which starts `ssh`, makes the server accept only a peer in the process group of our own `ssh`, this is open. |
| ControlMaster socket access | A process runs `ssh -S <control socket>` and gets a shell without authenticating. | Control sockets live in the runtime directory with random names. `ControlPersist=no`: the master exits when the connection is closed. It carries a channel on a pipe of the engine, so it also ends when the engine exits or is killed (spike S8), unless another channel is still open, for example an exec channel whose command ignores end of input. The next engine stops such a master with `ssh -O exit` ([protocols.md](protocols.md) section 3.2). OpenSSH checks that the peer has the same user id. | A same-user process that finds the socket can use the session while it is live. This equals the exposure of any user who enables ControlMaster in a terminal. See section 18, item 5. |
| Cache directory snooping | A process reads previewed or edited remote files from `~/Library/Caches/org.crusell.cleanerfiles/Remote/`. | Directories are 0700 and files 0600. Preview and edit files are deleted (`removeFromCache`) when the preview closes, the edit session ends or the app quits, and leftovers, as after a crash, are removed at the first launch after 7 days without use, except files with edits not yet uploaded. Sandboxed apps cannot read the directory at all. | Non-sandboxed processes of the same user can read files while they exist. |
| Temporary file races | A process pre-creates or swaps a temporary file so data lands in the wrong place or with loose permissions. | Temporary files are created next to the final file under the name `.<name>.cfmpart` ([transfers.md](transfers.md) section 6.3; the name is fixed, not random, because resume must find it again), with `O_CREAT | O_EXCL | O_NOFOLLOW` and mode 0600, and renamed into place on success. An existing `.cfmpart` file is opened with `O_NOFOLLOW` and continued only when the journal has a matching item or the user has chosen Resume for it; one that belongs to no journalled item is never written to or deleted silently, it raises the `partialExists` conflict. An empty one counts as the item's own if the answer to its own create was lost ([transfers.md](transfers.md) section 6.3). Resume is offered there only if nobody else can write to the file, and nobody can read it who could not read a new one: the mode is compared with that of the source if permissions are kept, and otherwise with 0644. The file of another user cannot be opened then. The engine never uses `/tmp`. | A same-user process can pre-create the name and so force a conflict prompt; it cannot make data land elsewhere. If a server does not say what mode a file has, or the session is one of root, the user can be offered Resume for the file of another user. |
| Tampering with trust or connection files | A process edits the app-owned `known_hosts`, the pins or the connection JSON. | Files are 0600 in a 0700 directory. No stronger protection exists against the same user. | Accepted; such a process could also edit `~/.ssh/known_hosts`. |
| Reading secrets from the Keychain | A process queries our items. | Items are in the data protection keychain under an access group that only the app target holds (section 5.2). | None without our team's signature and profile. |
| Requests through extensions or URL opening | Another app invokes the Share extension or opens a URL the app handles. | The app treats these as untrusted input: it never connects, transfers or deletes as a direct result. It opens a pre-filled sheet that the user must confirm, and discards any password embedded in a URL. | None known. |

### 4.4 Malicious files

| Threat | Attack path | Mitigation | Residual risk |
|---|---|---|---|
| Quick Look of untrusted content | A remote file exploits a preview generator. | The preview runs in the system's Quick Look service, outside our processes; the file is fetched to the cache, quarantined (below), and deleted with `removeFromCache` when the panel closes. Files above the preview size limit in [ui.md](ui.md) are not fetched automatically. | Bugs in Apple's preview generators. Whether an HTML preview can load remote resources is **[UNVERIFIED]**. |
| Executing downloaded content without Gatekeeper checks | A downloaded app or script runs on double-click with no warning. | **Decision: every file written to the local disk from a remote backend gets `com.apple.quarantine`**, as a browser download would. The engine sets it through the URL resource value `quarantinePropertiesKey` with the app as the agent, type "other download", and an origin of scheme and host only (no user name, no path; the origin is not set yet, because the transfer engine does not know the host of a connection). A mark that cannot be set makes the item fail. Folders get none. Files extracted from a local archive inherit the archive's own quarantine attribute, if it has one (not built yet: `M7-T05`). Local-to-local copies keep whatever attribute the source has; a mounted SMB share counts as local. Settings has one switch, "Mark downloaded files as downloaded from the internet", on by default; it does not apply to the preview and edit cache, which is always quarantined, also a member of an archive on this Mac and the copy of a remote archive. | Users who turn the switch off. Reason for the default: a file manager is a common path for moving executables, and the cost is one system prompt on first open. |
| Archive content | See section 4.2 (traversal, symlinks, zip bombs). | Tested by `Unit_Security_ArchiveTraversal` with real copy jobs. | |

### 4.5 Injection through our own command construction

| Threat | Attack path | Mitigation | Residual risk |
|---|---|---|---|
| Shell injection in legacy SCP mode | A path such as `x'; rm -rf ~; '` is placed into a remote shell command. | One function in `SCPBackend` builds every command from a fixed list of templates (`ls`, `readlink`, `mkdir`, `rmdir`, `rm`, `mv`, `chmod`, `touch`, `ln`, `df`, `test`, `scp -t`, `scp -f`). Fixed text is a `StaticString` and everything else is quoted on its way in, so an unquoted path does not compile. Each path is absolute and wrapped in single quotes with every `'` written as `'\''`. The whole script is then quoted for the login shell by a second rule that also writes `\` and `!` outside the quotes, because fish and tcsh treat them as special inside single quotes; with one rule for both layers, a hostile name ran a command under fish (spike S12). `--` is given once, before the first operand, and never inside `[ ]`. Paths and link targets containing a control character are rejected, and so is a final command longer than 9,000 bytes. The rules are in [protocols.md](protocols.md) section 5.2. Modes are validated as octal digits. No other user or server text enters a command. Tests round-trip fuzzed names through a real `sh`. | A login shell that passes the probe but quotes in yet another way. The probe prints a fixed string with `\` and `!` to detect this; bash, dash, ash, fish and tcsh were tested on servers, zsh only locally, ksh not at all. |
| Option injection into ssh arguments | A host name `-oProxyCommand=...`, or a user name beginning with `-`, becomes an ssh option. | ssh is started with an argument array, never through a shell. Fields are validated in `VFS` (`ConnectionSpec`) when a connection is saved, imported or received from CloudKit, and again by `SSHTransport` before use: host is a DNS name, IPv4 or IPv6 literal, or an ssh config alias made of letters, digits, `.`, `_` and `-`, not starting with `-`; user has no control characters, whitespace or `%` and does not start with `-` (for SMB, where ssh is not involved, it may have spaces inside, as Windows accounts do); for SFTP and SCP, and for the user of a jump host, it also has none of the characters ``" ' = ` $ ; & \| < > ( ) { } #`` and does not end with a backslash; port is 1 to 65535. ssh starts the jump host's ssh through the user's shell and does not check a user name that comes from a configuration file (tested with OpenSSH 10.5p1: a command in the jump user ran), so we do not rely on a check in ssh. The user, port and jump host are arguments of their own (`-l`, `-p`, `-J`), other values are passed as `-o Key=value`, and the destination comes after `--`. Key file and agent socket paths must be absolute after `~` expansion and contain no control character and no `${`; `%`, quotes and backslashes are escaped. A rejection names the field, never the value. How paths are quoted is in [protocols.md](protocols.md) section 3.2. | None known. |
| Hostile ssh options from connection data | A connection carries `ProxyCommand`, `LocalCommand` or a forwarding. | Connections have no free-form ssh options field in v1; only the typed fields in section 8 exist. The engine forces `PermitLocalCommand=no`, `ClearAllForwardings=yes`, `ForwardAgent=no` and `ForwardX11=no`, in the generated configuration file and so also on a jump host's ssh. | See next row. |
| `ProxyCommand` and other directives in the user's own `~/.ssh/config` | The user's config runs a local command when connecting. | Accepted by design: with "Use ~/.ssh/config for this host" on, behaviour matches `ssh` in Terminal, and that file is as trusted as the user's shell profile. With the option off the user's file is not read. | A tampered `~/.ssh/config` runs commands, exactly as it would from Terminal. |

### 4.6 Imported and synced data, accounts and devices

| Threat | Attack path | Mitigation | Residual risk |
|---|---|---|---|
| Malicious imported connection file | A file from someone else is imported. | v1 imports only its own export format and hosts from `~/.ssh/config`. Import files are limited to 1 MiB, checked against the schema, and every field passes the same validation as the editor, and so do group names; a group with an invalid name is dropped and its connections are imported ungrouped. Export files never contain secrets, host keys or TLS pins; such fields in an import are ignored. The import sheet lists what will be added before saving. No connection field can run a local command. | A connection that points at a hostile server; first contact still shows the trust prompt. |
| iCloud account compromise | The attacker edits records in the CloudKit private database, for example changing the host of a saved connection to their own server so the stored password is sent there. | CloudKit records hold no secrets. Each stored secret is bound to the endpoint it was saved for (section 5.3); a mismatch means the secret is not used and the user is prompted with an explanation. Host keys and TLS pins are never synced, so a redirected connection shows a first-contact prompt. A connection whose protocol, host, port or user changed through sync is flagged "Changed on another device" with the old and new values until the user connects or dismisses it. Synchronizable Keychain items are end-to-end encrypted by iCloud Keychain, separately from CloudKit. | Metadata disclosure (A5). An attacker who also controls a trusted device has the synced secrets. |
| Stolen unlocked Mac | A person at the keyboard opens the app. | The app never displays a stored secret; the editor shows "Saved in Keychain" and allows replacement only. Exports contain no secrets. | That person can connect to every saved server and reach live sessions. After the first login since the Mac started, the app can read its local items behind a locked screen too, so a locked screen protects them less than a Mac that is shut down. A Touch ID gate is not in v1 (section 18, item 4). |
| Supply chain: SwiftPM dependencies | A dependency release is malicious or vulnerable. | `Package.resolved` is committed; every dependency is pinned to an exact version or revision; updates are separate reviewed changes. The complete list is in architecture.md section 3 and adding one needs an ADR. CI fails if a dependency has an open security advisory. | Malicious code in a reviewed, pinned release. |
| Supply chain: forked swift-nio-ssl | Our fork falls behind upstream security fixes. The fork contains BoringSSL. | The fork (`crusell/swift-nio-ssl`) carries one patch (TLS session get and set). An update of the fork is adopted only after `Integration_FTP_SessionReuse` passes. A weekly CI job compares it with upstream and fails when it is more than 30 days behind a release, or behind any release marked as a security fix. | The window between an upstream fix and our release; it grows when the patch needs a manual rebase, as it would have between 2.37.8 and 2.38.0 (upstream made 14 releases in 2026). Once we release, the update channel (section 14) brings the fix to users who allow automatic checks within about a day. |
| Supply chain: Sparkle | Sparkle is delivered as a prebuilt binary framework, and it contains the code that replaces the app bundle. A malicious or vulnerable Sparkle release has asset A8. | Pinned to an exact version in `Package.swift`; the package manifest of that version carries the checksum of the binary, and `Package.resolved` is committed. An update of Sparkle is a separate reviewed change, after reading its change log and security notes. Its two XPC services are removed from the bundle by `scripts/bundle.sh` because a non-sandboxed app does not need them. [ADR 0019](adr/0019-auto-update-sparkle.md). | Malicious code in the pinned binary, which we do not build ourselves. |
| Supply chain: libarchive build script | `scripts/build-libarchive.sh` downloads a tampered source archive. | The script pins exact versions of libarchive, xz, zstd, zlib and bzip2, downloads from the projects' official release locations and verifies a SHA-256 recorded in the repository before building. The build enables only built-in filters and removes the objects of libarchive that can start programs, so a call to `archive_read_support_filter_all` or `archive_read_support_filter_program` fails to link. The built library is committed with the SHA-256 of its files, of the script and of the patch; `Unit_Security_CommittedLibarchive` checks them. | A compromised upstream release that we pin. |
| System OpenSSH version drift | A macOS update changes prompt texts, messages or defaults that the engine relies on. Observed version on macOS 27.2.1: `OpenSSH_10.5p1, LibreSSL 3.3.6`. | The engine logs `ssh -V` at start. Every text the engine parses has a fixture test that runs against the system ssh on each macOS release and beta. Unrecognised prompts are shown to the user and never auto-answered; unrecognised failures map to a generic error. No part of the design falls back to a weaker check when parsing fails. | A release can break SSH connections until we ship a fix. |
| Known-vulnerable SSH libraries | Research found that the Citadel library pins a fork of swift-nio-ssh that lacks the fix for a critical advisory (GHSA-998x-vgvp-xwpc, fixed upstream in 0.14.1; the CVE number and the "fork lacks the fix" claim are **[UNVERIFIED]**). | Neither swift-nio-ssh nor Citadel is a dependency. Adopting any SSH library later needs a new ADR. | None while system OpenSSH is the transport. |

### 4.7 The update channel

The app updates itself with Sparkle 2 ([ADR 0019](adr/0019-auto-update-sparkle.md)). The asset is A10 and the boundary is B11. An update is installed only if all of these hold: the appcast carries a valid EdDSA signature and names our bundle identifier (`SURequireSignedFeed`, `SURequireFeedBundleIdentifier`); the update archive (`CleanerFiles-<version>.zip`) carries a valid EdDSA signature, checked before it is extracted (`SUVerifyUpdateBeforeExtraction`); the app inside is signed with a Developer ID certificate of our team; and its version is higher than the running one.

| Threat | Attack path | Mitigation | Residual risk |
|---|---|---|---|
| Appcast tampering | A network attacker, or someone who can change the release assets of the GitHub repository, changes the appcast: a different download address, false release notes, or an old entry presented as new. | The appcast is fetched over HTTPS only; the app has no App Transport Security exception. The appcast must be signed with our EdDSA key, so a changed appcast is rejected as a whole. Release notes are part of the signed appcast and JavaScript in them is off. | The attacker can withhold the appcast or serve an old, validly signed one, so users stay on their version without knowing (a freeze). |
| Archive tampering | The zip among the release assets or in transit is replaced or modified. | The EdDSA signature of the zip is verified before it is extracted, and the app inside must carry our team's Developer ID signature. Sparkle then performs the Gatekeeper check. | None beyond key compromise (below). |
| Downgrade | The attacker offers an older, genuinely signed release that has a known vulnerability. | Sparkle offers an item only if its version is higher than the running app's `CFBundleVersion`, and the signed appcast cannot be edited to claim a higher number for an old archive. `scripts/release.sh` refuses to build a release whose build number is not higher than the newest one in the published appcast. | Whether Sparkle also compares the version inside the archive with the running version is **[UNVERIFIED]** (ADR 0019); the signed appcast is the control we rely on. An old appcast is itself validly signed, so re-serving it freezes users but cannot downgrade them. |
| EdDSA private key compromise | The key leaks from the product owner's login keychain, from its offline backup, or from a key file used with `SPARKLE_KEY_FILE`. | The key lives in the login keychain of one Mac (account `cleanerfiles`), where Sparkle's `generate_keys` put it; the signing tools read it from the keychain, so it is never an argument, an environment variable or a file in the repository, and it is never in CI. `SPARKLE_KEY_FILE` is for rehearsals with a throwaway key only. A leaked EdDSA key is not enough: the update must also carry our Developer ID signature, and the attacker must be able to change the release assets or the network path. Rotation: ship an update signed with the old Developer ID certificate that carries a new public key. | The EdDSA key, the Developer ID certificate and the notarisation profile are all in the same login keychain, and the same person can write the repository's releases. Malware that runs as the product owner on that Mac, or theft of the unlocked Mac, therefore reaches the whole channel; the keychain's per-application access prompt is the only barrier between them. This is weaker separation than a CI secret store read by one workflow, and it was accepted on 2026-12-28 to match the sibling apps. The Mac (FileVault, screen lock, no untrusted software) and the GitHub account (two-factor authentication) are the things to protect (section 14). |
| Developer ID certificate compromise | The signing certificate leaks. | Apple can revoke it; the EdDSA signature is the second check, so the certificate alone cannot push an update through our feed. | Malware signed with our name outside the update channel, until revocation. The two checks are independent only against a thief who gets one key; both keys are in one keychain (row above). |
| Appcast host compromise | The appcast host is GitHub: someone with write access to the releases of `crusell/cleanerfiles` replaces a release's assets or marks an older release as latest. | The host is trusted for availability only. Everything it serves is verified with keys it does not hold. The account is protected with two-factor authentication, and no CI job can write releases, because no workflow has `contents: write`. | Freeze, as above, and loss of availability. The person who can write releases is also the person who holds the keys (row "EdDSA private key compromise"). |
| A flaw in Sparkle's installer | Sparkle's helper programs run with the user's privileges and replace the app bundle; past versions had local privilege-escalation and signature-bypass bugs. | Sparkle is pinned and updated promptly (section 4.6). Its XPC services, which were the subject of two of those bugs, are not shipped. The helpers have no entitlements (section 13). | A new flaw in the pinned version until we ship the fix. |
| Sparkle's helpers as same-team code | `Autoupdate` and `Updater.app` are signed by our team, so they pass the same-team check of the engine and of the askpass socket (section 4.3). | They are a fixed, pinned binary that never opens an XPC connection to the engine. The tighter peer check is item 3 of section 18. | A flaw that lets an attacker run code inside a helper would reach the engine as a trusted peer. |
| Update during a transfer | An install relaunches the app, and the engine dies with it, in the middle of a transfer or before an edited file is uploaded. | The app never installs while transfers run: the install waits for the queue or for the user's explicit choice, by the rule for quitting (architecture.md section 2 rule 5; [ui.md](ui.md) section 9.9). | None; an interrupted job resumes from the journal in any case. |

## 5. Credential storage

### 5.1 Rules

1. The app is the only process that calls Keychain or CloudKit APIs. The engine, askpass and the extensions have no Keychain access group and no iCloud entitlement.
2. Secrets are never written to `ConnectionStore` files, CloudKit records, `UserDefaults`, the transfer journal, logs, export files or the pasteboard.
3. SSH private keys are never read, copied, imported or synced by our code. A connection refers to a key by file path or relies on an agent. Only ssh reads key files.
4. One-time codes, keyboard-interactive answers and S3 session tokens are never stored.
5. Secrets are stored only for saved connections. For an ad-hoc connection the "Remember in Keychain" checkbox is hidden. With authentication set to "Ask Each Time" the checkbox is also hidden.

### 5.2 Keychain items

All items are generic password items (`kSecClassGenericPassword`) in the data protection keychain (`kSecUseDataProtectionKeychain = true`), whether or not they sync. Internet password items are not used: they are keyed by server, port and account, which would duplicate connection fields and need rewriting whenever the user edits a host name.

| Attribute | Value |
|---|---|
| `kSecAttrAccessGroup` | `W6GD3S4634.org.crusell.cleanerfiles`, listed in the app's `keychain-access-groups` entitlement and authorised by its provisioning profile. No other target has it. |
| `kSecAttrService` | `org.crusell.cleanerfiles.password`, `org.crusell.cleanerfiles.s3-secret` or `org.crusell.cleanerfiles.key-passphrase` |
| `kSecAttrAccount` | `<ConnectionID>` for `password` and `s3-secret`. For `key-passphrase`: the key file path with the home directory written as `~`, for example `~/.ssh/id_ed25519`. |
| `kSecValueData` | The secret as UTF-8 bytes, nothing else. |
| `kSecAttrGeneric` | The endpoint binding (section 5.3) as UTF-8 bytes. |
| `kSecAttrLabel` | `CleanerFiles: <connection name>` (for a passphrase: the key file name). For people inspecting the keychain; never used in queries. |
| `kSecAttrDescription` | `SFTP password`, `FTP password`, `WebDAV password`, `S3 secret access key` or `SSH key passphrase`. |
| `kSecAttrSynchronizable` | `true` when the connection has "Sync with iCloud" on, otherwise `false`. Always `false` for `key-passphrase`, because the key file it unlocks is never synced. |
| `kSecAttrAccessible` | `kSecAttrAccessibleWhenUnlocked` for synchronizable items; `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` for local items, so that an SFTP transfer that loses its connection while the screen is locked can log in again (product owner, 2027-01-02). With `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, used until then, macOS refused with `errSecInteractionNotAllowed` while the screen was locked (macOS 27.2, development profile). |

Passwords cover SFTP, legacy SCP, FTP, FTPS and WebDAV. SMB passwords are not ours: macOS asks for them and keeps them, if it keeps them ([ADR 0020](adr/0020-smb-system-mount.md)), so they never sync through us and "Forget Password" is not offered. No item carries a user-presence (Touch ID) requirement in v1, because background reconnection would prompt repeatedly (section 18, item 4).

Queries always state `kSecAttrSynchronizable` explicitly: `true` or `false` when writing, `kSecAttrSynchronizableAny` when looking up a secret or when the user forgets or deletes. The launch sweep and the rewriting of a binding state `false`, because they concern local items only. A query that omits it silently ignores synchronizable items. A keychain call without the entitlement fails with `errSecMissingEntitlement`, which `Credentials` reports as an error of its own, not as "no item", and logs once.

### 5.3 Endpoint binding

The binding is the text `v1|<protocol>|<host in lower case>|<port>|<user>`; for S3 it is `v1|s3|<endpoint host>|<port>|<access key ID>`; for a passphrase it is `v1|key|<path>`. A missing port or user is an empty field. A host that contains `|` has no binding, so nothing is stored for it. `Credentials` returns a secret only when the stored binding equals the binding computed from the connection as it is now; a missing or malformed binding is a mismatch. On a mismatch the app does not use the item; the credential sheet opens with the line "The address or user of this connection has changed since this password was saved." When the user edits the host, port or user of a connection in the editor on this Mac, the app rewrites the binding in the same step, because that edit is the user's own decision. Undo and redo of such an edit do the same, and it does not depend on the authentication chosen at that moment. It does so only if the stored binding equals the one from before the edit; otherwise the item is left alone and the user is asked. Until `M8-T03` only local items are rewritten. A change that arrives through CloudKit never rewrites a binding. This is what stops a tampered CloudKit record from redirecting a stored password (section 4.6).

### 5.4 Lifecycle

| Event | Action |
|---|---|
| User ticks "Remember in Keychain" and the server accepts the secret | Add or update the item. A secret typed in a prompt is stored only after a successful authentication, never before. A later request for a password or passphrase in the same attempt discards the secret typed before it, because `ssh` may have given up on it; a later one-time code does not. So a passphrase is not remembered for a login that then also asks for a password. From the third request for the same secret in one attempt, answers of the Keychain counted, "Remember in Keychain" is hidden: `ssh` asks at most three times and may then log in another way, so a wrong third answer could not be told from a right one. The connection editor is the exception: a secret typed there is stored at once, because the user asks for exactly that, and only for a saved connection. |
| Stored secret is rejected by the server | The item is kept; the user is prompted. It is replaced only if a newly typed secret succeeds and "Remember" is ticked. |
| "Sync with iCloud" turned on for a connection | Add the synchronizable item, read it back, then delete the local item. |
| "Sync with iCloud" turned off | Add the local item, read it back, then delete the synchronizable item. The deletion propagates, so the user's other Macs will ask for the secret again. |
| Both a local and a synchronizable item exist for one account | Use the one that matches the connection's current sync setting and delete the other. |
| Connection deleted on this Mac, or its deletion (a tombstone, section 12.1) arrives from CloudKit | Delete every item whose account is that `<ConnectionID>`, with `kSecAttrSynchronizableAny`. Also remove its TLS pins. Host keys stay until the user chooses Forget, because other connections may use the same host. |
| Launch | Delete local (non-synchronizable) `password` and `s3-secret` items whose account matches no connection. Synchronizable items are never swept: an item can arrive through iCloud Keychain before its connection record arrives through CloudKit. The items are listed before the connections are loaded, so the secret of a connection created meanwhile is never swept. Nothing is deleted when the list of connections could not be read or is empty, and an account that is no UUID is left alone. |
| "Forget Password" in the editor | Delete the items as for a deleted connection. |
| Key passphrase items | Deleted only by "Forget Passphrase" in the editor; they are not tied to one connection. |

Migration: version 1 is the first schema, so there is nothing to migrate from. The app stores `credentialsSchemaVersion = 1` in `UserDefaults`. A later schema change must be done in the app at launch, item by item, adding the new item before deleting the old one. If spike S6 fails, see section 17 for the fallback, which changes this section.

### 5.5 How the engine obtains and holds secrets

The engine asks the app with the engine-initiated request `needCredential(kind, fileSystem, prompt)`. The app applies these checks before answering, because the engine is the process most exposed to hostile data:

1. The file system must be a connection that the app itself asked the engine to connect, and that connection must currently be connecting, reconnecting or connected. For `archivePassword` it is an archive; the app must have opened that archive, and when the archive is on the Mac there is no connection to check.
2. The app answers from the Keychain at most once per kind per connection attempt. A second request in the same attempt means the stored secret was rejected, so the app prompts the user. An attempt begins with a `connect` of the app and with each change to `connecting` or `reconnecting`. A further `connect` while the connection is connecting belongs to the same attempt, unless the engine begins anew (it then reports `connecting` after another state). When the `connect` has other values than the login that the engine still has, every question is refused until the engine reports `connecting` again, because it is still one of the old login, which must not get the secret of the new address. A secret that may not be used is not read either: after the passphrase of one key has come from the Keychain, that of a second key is asked of the user. `s3SecretKey` and `s3SessionToken` are two kinds that one sheet answers; the token is never in the Keychain.
3. The binding check in section 5.3 passes.

What the engine keeps in memory, and for how long:

| Secret | Kept | Dropped |
|---|---|---|
| SSH password, key passphrase, one-time code | Only until the bytes are written to the askpass socket. | Immediately afterwards. A reconnect asks the app again. |
| FTP and FTPS password | While the connection is connecting, connected or reconnecting, because each pooled session logs in separately. | When the connection becomes `disconnected` (also as idle), when the app disconnects it, or when the engine exits. The pool's link holds it until then, also while the connection is idle. |
| WebDAV password | Same as FTP. A password asked for after the login, by a server that wants one only for changes, is held by the file system alone, and dropped when the server refuses it (protocols.md section 8.2). `URLSession` is configured as ephemeral with no credential storage, no cookie persistence and no disk cache; credentials are supplied per challenge with persistence `forSession`: `URLSession` holds them in memory until the connection's session is invalidated, and no other session gets them (spike S11). With `none` each request is challenged again, which sends a `PUT` body twice or costs a round trip, and a few parallel Digest uploads failed with the right password. | Same as FTP. |
| S3 secret access key and session token | Same as FTP. | Same as FTP, and also when the server refuses the keys after the connection is ready, for example with `ExpiredToken`: the connection then ends as after a refused login (protocols.md section 7.2). |
| Archive password | As long as the file system of the archive, for all its entries. libarchive has a copy while its reader is open, and frees it without overwriting it. | When it proves wrong, when the file system is released, or when the engine exits. |

Secrets cross XPC only inside the reply to `needCredential`. In engine code a secret is held in a `Secret` value (section 11.2), which keeps the bytes in a buffer it allocated itself and overwrites that buffer with `memset_s` when the last reference is released. Zeroing is best effort: XPC decoding and system APIs that take a `String` (for example `URLCredential`) make temporary copies we cannot clear; so do the buffers of SwiftNIO and BoringSSL that carry the `PASS` command of FTP. Code must not convert a `Secret` to `String` or `Data` except at such an API boundary.

### 5.6 The askpass channel

The engine creates one **runtime directory** at start: a directory with a random name and mode 0700 inside the per-user temporary directory that `confstr(_CS_DARWIN_USER_TEMP_DIR)` returns. Short file names inside it keep socket paths under the 104-byte limit of a Unix socket address. It holds askpass sockets, control sockets, the generated `-F` files and the scratch files of Connect Once. The engine removes it on exit. At start it removes stale ones from earlier runs: empty ones before it accepts a session, because launchd can end it at any moment, and the others in the background, after it has asked every ControlMaster in them to exit (`ssh -O exit`). The name is `cfm-<process id>-<6 random characters>`: short, because a ControlPath may be at most 86 bytes. Stale ones are directories with such a name that belong to this user and whose process is no longer running, such as that of an engine that launchd killed together with its client.

For each SSH connection attempt the engine:

1. Creates a listening Unix domain socket in the runtime directory.
2. Generates a token of 32 random bytes (from the system random generator), hex encoded.
3. Starts ssh with a constructed environment, not an inherited one: `HOME`, `USER`, `LOGNAME`, `PATH=/usr/bin:/bin`, `LC_ALL=C`, `SSH_AUTH_SOCK` (section 8), `SSH_ASKPASS=<absolute path of cfm-askpass inside our bundle>`, `SSH_ASKPASS_REQUIRE=force`, `CFM_ASKPASS_SOCKET=<socket path>` and `CFM_ASKPASS_TOKEN=<token>`. The askpass path is computed from the engine's own bundle location, never from `PATH`.

`cfm-askpass` reads the two `CFM_` variables, the prompt from its first argument and the hint in `SSH_ASKPASS_PROMPT`. Spike S1 saw the hint only for `ControlMaster=ask` (`confirm`); for passwords, passphrases, codes and the host-key question it is unset. That notices carry `none` is **[UNVERIFIED]**: it needs a hardware key. It sends token, prompt and hint (together at most 8 KiB) over the socket, waits for a reply (at most 4 KiB), prints the answer followed by a newline and exits 0, or exits 1 when the engine refuses. It reads no files, writes no logs and exits 1 if a variable is missing.

The engine accepts a request only if all of these hold: the token matches (constant-time comparison); the peer is in the process group of the `ssh` that this attempt started, as the askpass of a jump host's `ssh` is too (checked before the signature); the peer's code signature, obtained from the socket's audit token (`LOCAL_PEERTOKEN`), is our team's `cfm-askpass` (spike S1: an ad hoc copy with our identifier, a same-team program with another identifier and a wrong token were all rejected); the connection the token belongs to is in its authentication phase. The token is invalidated when authentication ends. Failed checks close the socket and are logged without the prompt text. The team is the one that signed the engine; an engine without a team accepts nobody.

To cancel, the engine signals the process group of ssh, not only ssh itself, and closes the askpass sockets: a signal to the outer ssh alone leaves the jump host's ssh and its askpass running. After the user refuses a prompt the engine stops ssh, which would otherwise ask again, up to three times.

### 5.7 Classifying prompts

A server can put any text into a keyboard-interactive prompt, so the engine must not decide by loose matching. A stored secret may be used only for these exact forms, anchored at both ends, where user, host and key path are the engine's own values for this connection. Spike S1 confirmed the texts on macOS 27.2.1 (`OpenSSH_10.5p1`); `Fixtures/askpass/prompts.tsv` holds them, and `PromptClassifier` in `SSHTransport` applies this table. A prompt shows the `HostKeyAlias` if the configuration sets one, otherwise the **resolved** host name (the `HostName` of an alias, not the alias), and never the port, so the expected user and host are taken from the output of `ssh -G`. If a jump host has the same `user@host` as the target, their prompts are identical, and no password is answered from the Keychain. The same holds when that cannot be ruled out: a jump host was not resolved, a `ProxyJump` contains anything but letters, digits and `._+@:/[]-` (`ssh -G` does not expand a `%` token, and prints a shell variable such as `$ADMIN` unchanged, although `ssh` runs the jump through the shell, which replaces it), or a `ProxyCommand` is used, which may run an `ssh` of its own. A key passphrase is not affected, because it goes to `ssh` on this Mac and to no host. A path of more than 100 bytes never matches, because `ssh` cuts it off in the prompt, and neither does one that `ssh -G` prints with a `%` token. A form with a hint other than `none` counts as "anything else".

| Prompt, as produced by OpenSSH | Kind | May be answered from the Keychain |
|---|---|---|
| `<user>@<host>'s password: ` | Password | Yes |
| `Enter passphrase for key '<path>': ` where `<path>` is a key this connection is configured to use | Key passphrase | Yes |
| `(<user>@<host>) Password: ` or, from the server of macOS, the same without the space at the end (a keyboard-interactive prompt; OpenSSH prefixes these with user and host in brackets), only as the first prompt of an attempt and only when the connection's authentication is Password | Password | Yes |
| Host-key confirmation: starts with `The authenticity of host '`, ends with `(yes/no/[fingerprint])? ` and contains exactly one line `<key type> key fingerprint is: SHA256:<43 characters>`; other lines between them are allowed. It has **no hint**. Without that line the engine answers `no`. | Host-key decision | Never; see section 6 |
| `Please type 'yes', 'no' or the fingerprint: ` (ssh repeats the question after a fingerprint that does not match) | Host-key decision | Never; the engine always answers `no` |
| `Enter PIN for <type> key <path>: ` where `<path>` is a key this connection is configured to use (text from the `ssh` program; not observed) | PIN of a security key | No |
| Hint `none` | Notice, for example "touch your security key" | Not applicable; sent to the app as the `connectionNotice` event, which needs no reply, and shown as a banner |
| `(<user>@<host>) ` and a text that contains neither "password" nor "passphrase" | One-time code | No. Shown to the user as quoted plain text; never remembered. |
| Anything else, including prompts for a jump host | Unknown | No. Shown like a one-time code; never remembered. |

## 6. SSH host-key trust

### 6.1 Files and options

- App-owned file: `~/Library/Application Support/org.crusell.cleanerfiles/known_hosts`, mode 0600 in a 0700 directory. A sidecar file `known_hosts.meta.json` records the date each key was trusted, for the "Manage Known Hosts" table only; it plays no part in trust decisions.
- The user's `~/.ssh/known_hosts` is an additional trusted source. Our code never writes to it. The system file `/etc/ssh/ssh_known_hosts` also stays in effect, as do `@cert-authority` and `@revoked` lines in the user's file.
- Every ssh child is started with these options. The terminal's ssh gets the same set except that `StrictHostKeyChecking` is `yes` (section 8). Spike S1 confirmed with `ssh -G` that each option below overrides a conflicting `~/.ssh/config`. Command-line options do **not** reach the ssh that `ProxyJump` starts, so ssh gets them through a generated configuration file as well ([protocols.md](protocols.md) section 3.2); with that file both hops used our known-hosts file.

| Option | Value | Reason |
|---|---|---|
| `UserKnownHostsFile` | for Connect Once a scratch file, then the app-owned file, then `~/.ssh/known_hosts` | ssh adds new keys to the first file and reads all. |
| `GlobalKnownHostsFile` | `/etc/ssh/ssh_known_hosts` | The user's config must not name another file whose keys the app never shows. |
| `KnownHostsCommand` | `none` | No keys from a command. |
| `VerifyHostKeyDNS` | `no` | No trust from DNS records. |
| `NoHostAuthenticationForLocalhost` and, on macOS only, `NoHostAuthenticationForProxyCommand` | `no` | No connection without a check of the key. Only Apple's ssh knows the second one, and an option that ssh does not know makes it refuse the whole file. |
| `CheckHostIP` | `no` | With `yes`, ssh also saves the key for the address of the host, which the app did not show. |
| `StrictHostKeyChecking` | `ask` | Unknown keys go to askpass; changed keys are refused by ssh without a prompt (confirmed by S1). |
| `FingerprintHash` | `sha256` | One fingerprint format everywhere. |
| `UpdateHostKeys` | `no` | ssh must not add keys the user did not see. |
| `HashKnownHosts` | `no` | "Manage Known Hosts" must be able to list hosts. |
| `ControlPersist` | `no` | No session outlives the engine's supervision. |

A user whose config sets a custom `UserKnownHostsFile` will find it ignored (section 18, item 7). The same goes for the options from `GlobalKnownHostsFile` to `CheckHostIP` in the table, which `M3-T07` decided to force: a key is trusted only by the user's answer or from a file that the app names. A user who distributes keys in another way is asked once per host. Tests show that a user's `GlobalKnownHostsFile`, `KnownHostsCommand` and both `NoHostAuthentication` options would otherwise let ssh connect without a question; for `VerifyHostKeyDNS` and `CheckHostIP` only the output of `ssh -G` was checked.

If ssh cannot write the app-owned file it connects anyway and prints `Failed to add the host to the list of known hosts`. That line is a warning. The engine does not read it: it looks in the file after the login, and if a key that the user trusted is not there, it tells the user that the key was not saved. An `ssh` that a `ProxyCommand` runs has files of its own, so a key that it asked about is not reported.

### 6.2 First contact

1. ssh asks through askpass. The engine parses host, key type and fingerprint from the prompt. If any is missing it answers "no" and the connection fails with `hostKeyRejected` (fail closed). The port of an alias comes from `ssh -G`.
2. The engine sends `confirmHostKey(fingerprint, state: unknown)`. The app shows the sheet from design-spec section 11.1 with address and port, key type and the selectable SHA-256 fingerprint. If the connection was started in the background, the pane shows a banner with a Review button instead.
3. Buttons and what they do:

| Button | Key | Effect |
|---|---|---|
| **Trust and Connect** | Return (default) | The engine answers askpass with the fingerprint text the user was shown. ssh accepts a fingerprint as an answer only if it matches the offered key, so approval is bound to what was displayed. ssh appends the key to the app-owned file; the engine records the date. |
| **Connect Once** | none | The engine answers "no", then reconnects at once with a new, empty scratch file placed first in `UserKnownHostsFile`. In that second attempt it approves the prompt automatically only if the fingerprint equals the one the user approved; otherwise the flow restarts at step 1. The scratch file is deleted when the ControlMaster exits. Nothing is saved. If the question may come from an `ssh` that the user's `ProxyCommand` runs, Connect Once refuses the key: that `ssh` does not get our scratch file and would save the key for good. |
| **Cancel** | Esc | The engine answers "no". Nothing is saved. |

A decision holds for the later attempts of the same connect call, for the same host and fingerprint only. If one connect call has both a key to trust and one for Connect Once, the trusted key is copied from the scratch file to the app-owned file.

**Decision on the default button.** "Trust and Connect" is the default. Reasons: saving the key is the only thing that makes a later substitution detectable, so the safest outcome for the following years is that the key gets saved; most users cannot verify a fingerprint, and a stricter default (no default button, or a typed confirmation) adds friction without adding verification and trains people to click through, which weakens the changed-key warning that matters more; "Connect Once" as a default would leave every later connection as exposed as the first. The remaining risk is an accidental Return typed while the sheet appears. To remove it, **the sheet ignores all button activation, keyboard and mouse, for 0.75 seconds after it appears**, and it is never raised for a background connection. The same guard applies to the changed-key sheet, again at each of its two steps, and to the certificate sheet.

### 6.3 Changed key

With `StrictHostKeyChecking=ask`, ssh exits without prompting when the offered key differs from a known one. The engine recognises this from ssh's error output (run with `LC_ALL=C`), reads the offered fingerprint and the file and line of the old key from it, and sends `confirmHostKey(fingerprint, state: changed)`. Spike S1 found all of these in the output. A key marked `@revoked` gives a different text, `REVOKED HOST KEY DETECTED`, and is always `hostKeyRejected`. If the output cannot be parsed, the connection fails with `hostKeyRejected` and no option to replace anything.

The text is the same in `OpenSSH_10.5p1` of macOS 27.2.1 and `OpenSSH_10.2p1` of Ubuntu 26.04, except that Ubuntu adds two lines between `Offending ...` and `Host key for ...`: `  remove with:` and `  ssh-keygen -f '<file>' -R '<name>'`. The engine accepts them only together, only there, and only when file and name are written as in the other lines.

The text is only a claim, because a server on the way can print it. The engine reads it only when every host-key question of the attempt was approved. It asks the user only when the host is the target or a resolved jump host, the file is one that we named, and, for the app-owned file, the line in it holds another key of that host and type. A hashed or pattern line in the app-owned file gives `hostKeyRejected` without a question. A changed key is asked about once per host and connect call.

The sheet (design-spec section 11.2) says that CleanerFiles did not connect, and shows the trusted key with the date it was trusted and the offered key.

| Button | Key | Effect |
|---|---|---|
| **Disconnect** | Return and Esc (default) | Nothing changes. Queued transfers to the host stay paused. |
| **Copy Details** | none | Copies both fingerprints and the host as text. |
| **Replace Trusted Key…** | none | Opens a second alert, "Replace the trusted key for "host"?", with **Cancel** as the default (Return and Esc) and **Replace and Connect** with no key equivalent. |

**Decision:** no keyboard default leads towards replacement at either step; Return is always the safe choice. There is no "Connect Once" for a changed key.

On "Replace and Connect" the engine removes the old entry for that host from the app-owned file (the equivalent of `ssh-keygen -R`), then reconnects and approves the first-contact prompt automatically only if its fingerprint equals the one the user confirmed. Another key of the same type is refused. A key of another type is a new first-contact question, because ssh prefers the type of a known key and takes its own order once that key is gone, so a server with several keys then offers another one. Connect Once counts as Cancel there. If the old key is in `~/.ssh/known_hosts` or the system file, "Replace Trusted Key…" is not offered; the sheet names the file and line and tells the user to correct it themselves, because we never write to those files.

Whole lines that name the host are removed, for every key type, so other names on the same line lose their trust too; hashed, pattern and `@` marker lines stay, unlike with `ssh-keygen -R`. The file decides what happens next: if it holds the confirmed key, the old lines stay away even if the login fails; if not, they come back with their dates. If the file cannot be written, the connection fails and nothing is replaced. ssh names the last file with a conflict, so with an old key in both files Replace ends in `hostKeyRejected` and the app's entry comes back.

"Forget" in the connection editor and in "Manage Known Hosts" removes entries from the app-owned file only. "Manage Known Hosts…" is a button in the Connections tab of Settings that opens a sheet with a table of host, key type, fingerprint and date trusted ([ui.md](ui.md) section 9.11). The app never reads or edits the file itself: the table is filled by the engine request `listKnownHosts` and Forget sends `forgetKnownHost(entry)` (architecture.md section 5). `listKnownHosts` returns the entries of the app-owned file only, each with host pattern, key type, SHA-256 fingerprint and the trust date from the sidecar file; entries of `~/.ssh/known_hosts` are not listed. All edits of that file are made by the engine in one actor. ssh may append to the file at the same moment; if an append is lost the user is asked to trust that key again, which is the safe direction.

## 7. TLS certificate trust and unencrypted protocols

### 7.1 Evaluation

Every TLS connection (FTPS control and data, WebDAV over HTTPS, S3) is checked by the system trust evaluation (`SecTrustEvaluateWithError`) with the server policy for the host name the user configured. `HTTPTransport` gets this from `URLSession`. A hook takes its place only when the caller gives one; it then has to do the whole evaluation, with the chain that the hook receives. `FTPBackend` is a portable module that may not import Security, so `EngineService` injects a verification function that performs the same evaluation on the chain swift-nio-ssl received. By default swift-nio-ssl would use the system trust evaluation as well (spike S3); the injected function is what lets section 7.2 apply. The decision logic of section 7.2 exists once, in `EngineService` (`CertificateTrust`). The function decides about the whole certificate, the host name included, in place of swift-nio-ssl. An evaluation that fails refuses. One that is cancelled or takes longer than 15 s accepts nothing either, but ends as `cancelled` or `timedOut`: it says nothing about the certificate, so the connection can be tried again. The time in which the user is asked does not count. The system cannot tell whether a certificate of an unknown issuer is revoked, and it reports no failure when it gets no answer about a revocation.

On an FTPS data connection that resumes the control connection's TLS session, no certificate is checked again and the verification function does not run (spike S3): the connection inherits the result of the control connection. When the server does not resume, the function runs again. TLS sessions are therefore never offered outside the control connection that received them.

### 7.2 Exceptions

When evaluation fails, the engine sends `confirmCertificate(chain summary)` and the app shows the sheet from design-spec section 11.3 with the certificate, the reason and the SHA-256 of the leaf certificate.

| Failure | Exception offered |
|---|---|
| Untrusted issuer or self-signed | Yes |
| Host name mismatch | Yes |
| Expired or not yet valid | Yes |
| Revoked | No |
| Any other finding of the system, for example a validity that is too long under a trusted issuer | No; no sheet appears and the connection fails |
| Protocol below TLS 1.2, or handshake failure | No |
| Any failure on an Amazon endpoint (host ends in `.amazonaws.com`) | No |

- If there are several failures, one without an exception decides; otherwise the sheet names the first of untrusted issuer, host name and dates. Behind an untrusted issuer the host name and the dates are not looked at any more. The same holds for anything behind dates that never overlap within the chain.
- The default button is **Cancel** (Return and Esc). **Continue** has no key equivalent.
- Continue stores a pin: the SHA-256 of the leaf certificate in DER form, in `ConnectionStore`, for that connection only. Pins are not synced and not exported. There is no global "accept all certificates" setting and no per-host wildcard. Changing the protocol, host or port of the connection deletes the pin.
- Later connections: the engine does not store pins, so the app sends the stored SHA-256 with `connect(ConnectionSpec, certificatePin)`. If system evaluation succeeds, connect; when a pin was sent, the engine sends the event `certificatePinIsStale(ConnectionID)`, its pool forgets the pin, and the app deletes the pin. If it fails and the leaf hash equals the pin, connect. If it fails and a pin exists but differs, show the "certificate has changed" variant, where continuing needs the same second confirmation as replacing a host key (default **Cancel**).
- For FTPS an exception accepted for the control connection, stored or for this session only, also covers its data connections, without a second prompt. A resumed data connection inherits it; one with a full handshake must present the same leaf certificate as the control connection, otherwise the transfer fails with `certificateRejected` before any file data is sent or handed out, also when the certificate would be trusted on its own.
- For S3 and WebDAV each certificate is checked for the host that its request goes to, not for the host of the endpoint: S3 sends requests to `<bucket>.<host>` with virtual-hosted addressing, and to another regional endpoint after a region correction (`ServerTrusts` in the engine). A sheet names that host. The stored pin holds for the endpoint's own host and port only. For a host below the endpoint's host (`<bucket>.<host>`, on the endpoint's port) the app asks too, and Continue excuses the certificate for that host during the session, without a pin; a certificate accepted for one host counts for no other. A question about any other host is refused without a sheet. Amazon's regional endpoints need no question, because Amazon has no exception: the system evaluation for the right host decides.
- Only the certificate accepted last is excused. The one that it replaced counts as changed when it comes back. A certificate that the system trusted before is not excused when it fails later.
- Nobody is asked when a connection is made again after a loss, when a further session is opened, or when an FTPS session logs in again by itself: an exception that the connection already has still counts, and any other failure is `certificateRejected`.
- Ad-hoc connections can accept an exception for the current session only; nothing is stored. The app remembers the certificate accepted last for a connection, saved or not, and answers a repeated question about it without a sheet after an idle disconnect. That memory ends with any other disconnect, and with another protocol, host or port.

### 7.3 Client behaviour that supports this

`HTTPTransport` never follows a redirect to another scheme, host or port. Credentials are sent only to the configured origin. HTTP Basic and Digest credentials are supplied per challenge and never cached by the system: they stay in the memory of the connection's own session until it ends. A redirect that would change the method or repeat a streamed body is not followed either; the caller gets the redirect as the response.

### 7.4 Plain FTP, and S3 and WebDAV over HTTP

- These are plain FTP, and S3 or WebDAV whose endpoint or URL begins with `http://`, a loopback address included (`ConnectionSpec.isUnencrypted`). A "Not encrypted" indicator (open-lock symbol and text) is always visible in the pane's path bar and in the connection editor for these connections. It cannot be dismissed.
- Before the first password is sent, a warning sheet explains that the password and all files travel unencrypted (for S3: that the files travel unencrypted and the requests can be read and repeated, while the secret key itself is never sent, because S3 signs each request with it), with **Cancel** as the default and **Connect Anyway**. For a saved connection the acknowledgement is stored with the connection on this Mac only, is not synced, and is forgotten when the protocol, host or port of the connection changes, or its WebDAV URL or S3 endpoint; these are compared in a normal form (scheme and host in lower case, default port filled in, no trailing slash), and a change from `https` to `http` always counts; for an ad-hoc connection the warning appears every time. The warning comes before the password or secret key is read from the Keychain and before the password or key sheet. Test Connection shows it every time. The setting "warn before unencrypted FTP and HTTP" is on by default.
- An anonymous FTP login sends no secret, so only the indicator applies.

### 7.5 SMB

macOS decides sign-in, signing and encryption for SMB; the app sets no option that weakens them. By default macOS accepts NTLMv2 or better and requires signing for SMB 2 and 3, but does not force encryption (`nsmb.conf` manual page). The app cannot tell whether a mounted share is encrypted, so it claims neither. There is no trust prompt as for SSH or TLS: a user who connects to a hostile address gives that server a sign-in attempt. A mount therefore starts only from a user action, and an SMB connection changed through iCloud is flagged like any other (section 4.6).

## 8. SSH agents and keys

We never implement SSH authentication ourselves; ssh does. Which keys ssh offers depends on the connection's Authentication field:

| Authentication | Options the engine adds | Keys offered to the server |
|---|---|---|
| Password | `PubkeyAuthentication=no`, `PreferredAuthentications=keyboard-interactive,password`, `PasswordAuthentication=yes`, `KbdInteractiveAuthentication=yes` (the last two override a user's config that turns them off; confirmed with `ssh -G` in `Unit_SSH_Arguments`) | None. |
| Ask Each Time | Same as Password; nothing is stored. | None. |
| SSH Key | `IdentityFile=<path>`, `IdentitiesOnly=yes`, `PubkeyAuthentication=yes`, `PreferredAuthentications=publickey,keyboard-interactive,password` | That key, plus any `IdentityFile` that the user's config names for the host: `IdentityFile` adds to the list, it does not replace it (spike S1). Only that key when "Use ~/.ssh/config" is off. An agent is used only for the listed keys. |
| Agent | None | Whatever ssh would offer in Terminal: agent keys, then default identity files, subject to the user's config. |

- "Use ~/.ssh/config for this host" on (the default for hosts imported from that file): the user's config applies beneath our forced options, including `ProxyJump`, `IdentityAgent`, `CertificateFile` and `Match` blocks. Off: the generated configuration file does not include the user's config. Either way ssh runs with `-F <generated file>` ([protocols.md](protocols.md) section 3.2).
- Offering a public key identifies the user to the server. Password mode offers none. SSH Key mode avoids offering the agent's unrelated keys and so "too many authentication failures", within the limit in the table; the editor must not promise "only that key" while the user's config applies.
- Agent socket: a GUI app inherits `SSH_AUTH_SOCK` from launchd (the system agent). The engine inherits it from the app (spikes S1 and S13), but the app still reads the variable and passes the path in the `hello` message that opens the XPC session (architecture.md section 5); the engine sets it in the ssh environment after checking it is an absolute path. `IdentityAgent` in the user's config takes precedence inside ssh, which is how 1Password and Secretive are normally selected. A connection may also name an agent socket path, passed as `IdentityAgent=<path>`.
- Third-party agent sockets live in another team's container or group container. macOS 27 denies access to those by default; it did not block the 1Password agent: the engine connected and listed its keys (spike S2). Signing, Secretive and the effect of Full Disk Access are still **[UNVERIFIED]**.
- Agent forwarding is off and not offered in v1. `ForwardAgent=no` is forced on every ssh child, including the terminal's, and overrides the user's config. A forwarded agent would let a hostile server sign with the user's keys.
- Hardware (FIDO) keys work as far as system ssh supports them. The macOS build lists the `sk-` key types and ships `/usr/libexec/ssh-sk-helper`, but whether a key works with no extra provider library is **[UNVERIFIED]** (needs a hardware key; a manual step left open by S1). The touch request arrives as an askpass notice and is shown as a banner; a PIN prompt is treated as a one-time code and never stored. We bundle no provider library.
- Key passphrases may be stored (section 5.2). Apple's own `UseKeychain` option in the user's config keeps working independently of us.
- PuTTY PPK keys are out of scope; OpenSSH does not read them.
- The built-in terminal runs ssh in the app process through the engine's control socket. It gets the options in section 6.1 plus `ForwardAgent=no`, `StrictHostKeyChecking=yes`, `BatchMode=yes` and `ProxyCommand=/usr/bin/false`, so that if the ControlMaster has gone, or refuses another session, it fails instead of authenticating or accepting a host key inside the terminal, outside our trust sheets. `BatchMode` alone is not enough: with a usable key ssh then logs in by itself (spike S1). Every other mux client gets the same `ProxyCommand`. The app then asks the engine to reconnect.

## 9. S3 credentials

- The access key ID is an identifier, not a secret. It is stored in the connection record and syncs with it.
- The secret access key is a `s3-secret` Keychain item (section 5.2), bound to endpoint host and access key ID.
- A session token for temporary credentials can be entered in the credential sheet, which answers `s3SecretKey` and `s3SessionToken` together. It is held in engine memory for the life of the connection and never stored, because it expires.
- v1 does not read `~/.aws/credentials` or `~/.aws/config` and supports no single-sign-on flow (section 18, item 8).
- Signing (SigV4) happens in the engine. The derived signing key, the `Authorization` header, `X-Amz-Security-Token` and any `X-Amz-Signature` query value are secrets for logging purposes.
- v1 generates no presigned URLs. If that feature is added, a presigned URL is a secret until it expires and must not be logged.
- Amazon endpoints are HTTPS only. A custom S3-compatible endpoint may use `http://`; it then gets the indicator and warning of section 7.4.

## 10. Local file system and privacy permissions

- The app and engine are not sandboxed, so they reach whatever the user can, subject to TCC. Onboarding recommends Full Disk Access and never requires it.
- macOS 27 silently denies access to other teams' app containers and group containers. Panes show the "access needed" state for those folders; this is the system working as intended.
- macOS attributes the engine's file access, and that of a child process of the engine, to the app: spike S5 saw the system look up the grant under the app's identifier. That a Full Disk Access grant to the app therefore covers the engine and its ssh children is a strong inference, still **[UNVERIFIED]** because no grant was ever present (manual steps in roadmap task `M0-S5`). No public API reports Full Disk Access, and reading the TCC database no longer works on macOS 27.
- The engine performs local mutations only for jobs submitted by the app over XPC. It never acts on a path that came from a server except as a name beneath a destination the user chose, under the local write rule in section 4.2.

## 11. Logging, crash reports and diagnostics

### 11.1 What is never logged

Never, at any log level, in any process, including debug builds: passwords; key passphrases; one-time codes and other keyboard-interactive answers; S3 secret access keys, session tokens, derived signing keys and signatures; presigned URLs; `Authorization`, `Proxy-Authorization`, `Cookie` and `Set-Cookie` header values; the askpass token; private key material (we never hold it); the contents of files or of transferred data; raw protocol payloads that can contain any of these (the FTP `PASS` line, HTTP request headers, XML bodies).

Protocol traces for debugging log the command or method name, sizes and status codes only.

### 11.2 Redaction

**Decision on defaults.** Host names, user names, paths and file names are redacted by default in the persistent system log, as a hash so that lines about the same host or file can still be matched up. They are shown in clear in the in-app Activity log, which exists only in memory on the user's own screen.

| Value | Unified log (`os.Logger`) | In-app Activity log | Diagnostics export |
|---|---|---|---|
| Anything in section 11.1 | Not logged | Not logged | Not present |
| Host names, IP addresses, user names, S3 bucket names and access key IDs | `.private(mask: .hash)` | Clear | Hash, unless the user ticks "Include server names" |
| Paths and file names, local and remote | `.private(mask: .hash)` | Clear | Hash |
| Server-supplied text (banners, error messages, prompts) | `.private`, characters escaped as below, cut to 512 bytes | Clear, same clean-up | Omitted |
| Protocol, port, connection UUID, job id, error case, byte counts, durations, algorithm names, versions | `.public` | Clear | Clear |

Mechanism, two types that every module uses:

- `Secret`: wraps secret bytes. Its text description, debug description and reflection all produce `<redacted>`. It conforms to no logging or encoding protocol; it crosses XPC only inside the dedicated credential reply. This makes accidental interpolation into a log line, an error message or a `fatalError` text harmless.
- `LogValue`: wraps a value that came from the network or from the user, together with a class (`host`, `user`, `path`, `serverText`, `public`). The logging helper accepts only literals and `LogValue`s, maps the class to the `os.Logger` privacy option in the table and escapes characters as described below. In an ordinary string (description, debug description, reflection) a `LogValue` shows only its class, for example `<host>` or `<server text>`; only a `public` value shows its text. A plain `String` cannot be interpolated into a log call; this is enforced by the helper's types and by a lint rule that forbids direct `Logger` calls outside it.

Escaping replaces each of these characters by the visible text `\u{XX}` (its code in upper-case hexadecimal, at least two digits): every control character (Unicode category Cc: C0, DEL and C1), and the bidirectional controls U+061C, U+200E, U+200F, U+202A to U+202E and U+2066 to U+2069. Nothing else is changed. Host, user, path and public values are escaped at any length; server text and the texts of `VFSError` are also cut to at most 512 bytes of UTF-8, never inside a character or an escape.

A line of the unified log carries at most three hashed values; further ones appear as `<redacted>`. The hash can differ between two processes, so lines of the app and of the engine about the same host cannot be relied on to match.

Both types, and the logging helper, are defined in the portable module `Diagnostics` (architecture.md sections 3 and 10), which every module may import; none of them is in `VFS`. No module calls `os.Logger` or `print` directly. Portable modules must build on Linux, where `os.Logger` does not exist, so the `Diagnostics` facade has two back ends: on macOS it wraps `os.Logger` with subsystem `org.crusell.cleanerfiles` and one category per module, and on Linux (tests only) it writes the hashed form to standard error. `Credentials` uses `Secret` from `Diagnostics` and imports nothing else of ours.

Every text inside a `VFSError` is cleaned the same way, both when the error is encoded and when it is decoded, so the app does not depend on the engine having done it. Paths inside an error keep their raw bytes. The "Details" disclosure shows the cleaned text.

The Activity log keeps the most recent 2,000 lines in memory and is never written to disk. It is shown in the Activity window, opened with Window › Activity ([ui.md](ui.md) section 9.11). Its lines are the app's own warnings and errors and the engine's, which arrive as `logLine` events (architecture.md section 10). The engine also keeps its most recent 2,000 log lines of every level in memory and returns up to `limit` of them, oldest first, for the request `recentLog(limit)` (architecture.md section 5); the app sends `recentLog(2000)` after it starts and after an engine restart, to fill the Activity log with the warnings and errors it missed, and when a diagnostics export is built (section 11.4). A line crosses XPC as its literal text plus its `LogValue`s with their classes, never as rendered text, so the app renders the column of the table above that the destination needs. A `Secret` cannot be part of a line.

### 11.3 Crash reports

There is no third-party crash reporter and nothing is uploaded by us. macOS writes its own crash reports to `~/Library/Logs/DiagnosticReports`. A crash report contains stack traces and the text of a failed assertion; because of the `Secret` type that text cannot contain a secret. Assertion messages must not interpolate `LogValue`s either.

### 11.4 Diagnostics export

"Export Diagnostics…" is a user action, the item Help › Export Diagnostics… and a button of the same name in the Activity window ([ui.md](ui.md) section 9.11), that writes one archive to a location the user chooses. The engine's lines come from `recentLog(2000)` (section 11.2). It contains: app, macOS and `ssh -V` versions; the last 2,000 log lines of the app and of the engine, rendered with the "Diagnostics export" column above; settings; the list of connections reduced to protocol, options and hashed host; optionally the app's and engine's crash reports from the last 7 days. The sheet shows the full text before saving. Nothing is sent anywhere; the user decides whom to give the file to.

## 12. Privacy

v1 has no telemetry, no analytics, no crash upload and no licence check. The app makes exactly one kind of network request that the user did not start: the update check ([ADR 0019](adr/0019-auto-update-sparkle.md)). It goes to GitHub, which hosts the appcast and the update archives as release assets; we operate no server of our own, so GitHub sees what the table below lists and we see nothing. Sparkle's system profiling is disabled, so the check carries no information about the Mac or the user. No update check is made before the user has answered Sparkle's question on the second launch, and none at all if the user declines; the user can change this in Settings at any time. This is what leaves the Mac:

| Data | Goes to | When |
|---|---|---|
| Protocol traffic, including DNS lookups | Servers and proxies the user configured | When the user connects. |
| Connection metadata: name, protocol, host, port, user, paths, options, key file path in `~` form, S3 access key ID, groups, favourites, sync presets | The user's own CloudKit private database | Only for connections with "Sync with iCloud" on, and the groups, favourites and presets that belong to them (section 12.1). |
| Secrets of synced connections | iCloud Keychain, end-to-end encrypted by Apple | Same condition. |
| Certificate revocation checks | Certificate authorities, made by macOS | During TLS trust evaluation. |
| Gatekeeper and notarization checks of the app | Apple, made by macOS | At first launch. |
| Public keys offered during SSH authentication | The SSH server | Section 8. |
| The update check: one HTTPS request for the appcast at `https://github.com/crusell/cleanerfiles/releases/latest/download/appcast.xml`, which GitHub answers with redirects to the release asset, so the request and its follow-ups reach GitHub's web and asset hosts. It carries a User-Agent header of the form `CleanerFiles/<version> Sparkle/<Sparkle version>` and, as every request does, the Mac's IP address. It carries no query parameters, no system profile (model, macOS version, language and similar are not sent), no identifier of the user, the Mac or the installation, and no cookie that we set. | GitHub (github.com and its release-asset host) | Once a day while the app runs, if the user allowed automatic checks, and when the user chooses Check for Updates…. |
| The update download: one HTTPS request (plus redirects) for the zip archive named in the appcast, with the same header. | GitHub (github.com and its release-asset host) | Only after the user agreed to install an update, or in the background if the user turned on automatic download in Sparkle's window. |

Not synced and never leaving the Mac through us: host keys, TLS pins, plain-text warning acknowledgements, the transfer journal, logs, caches and key passphrases. The quarantine attribute records the origin host of a download on the local disk only. Whether Sparkle makes any request besides the two in the table (for example for a separate release-notes file) is **[UNVERIFIED]**; release notes are embedded in the appcast so that none is needed, and manual checklist item "Automatic update" ([testing.md](testing.md) section 16) checks the log of the local test server it uses. GitHub's own logs are not available to us.

### 12.1 iCloud sync of connection metadata

Release 2 (product owner, 2027-01-02). Release 1 has no iCloud or push entitlement, makes no synchronizable item and contains no extension.

This section is the specification that `ConnectionStore` implements; the decision record is [ADR 0012](adr/0012-credentials-keychain-icloud-sync.md). Only the app process uses CloudKit (section 5.1). Secrets travel separately as synchronizable Keychain items (section 5.2) and are never part of a record.

**Container, database and zone.** The container is `iCloud.org.crusell.cleanerfiles`. Only its private database is used, in the production environment for release builds. All records live in one custom record zone named `Connections`, which the app creates the first time the user turns sync on for a connection. Nothing is written to the default zone, the public database or a shared database.

**API.** `ConnectionStore` talks to CloudKit through one internal protocol (the sync seam), which has two implementations: an in-memory fake for tests, and the CloudKit one. The CloudKit implementation uses `CKSyncEngine`, which keeps the change tokens, schedules sends and fetches, retries, and reports account changes. That `CKSyncEngine` works in a Developer ID build with a custom zone of the private database is **[UNVERIFIED]**: the research notes do not cover it, and spike S6 checks it (section 17). If it does not work, the same seam is implemented with `CKModifyRecordsOperation`, `CKFetchRecordZoneChangesOperation`, a `CKDatabaseSubscription` for push notifications, and server change tokens stored by `ConnectionStore`; nothing else in this section changes. Sync state that must survive a relaunch (the serialised engine state or change tokens, the pending changes, the identifier of the iCloud account last seen, and a random device identifier) is stored in `~/Library/Application Support/org.crusell.cleanerfiles/Store/cloud-state.json` and is never synced.

**What syncs.** The product owner decided the following on 2026-12-28 ([roadmap.md](roadmap.md) section 6, Q11). The user controls one switch: "Sync with iCloud" on each connection (`ConnectionSpec.syncWithICloud`, [protocols.md](protocols.md) section 2.1). It is off by default and it is per connection; there is no application-wide switch. Favourite folders on local volumes and sync presets between two local folders do not sync. There is no switch for the other item kinds; they follow the connections:

| Item | Synced when |
|---|---|
| Connection | Its "Sync with iCloud" switch is on. |
| Group | At least one of its connections is synced. |
| Favourite folder | It is a folder on a synced connection. A favourite server is the `isFavourite` field of its connection, not a record of its own. Favourite folders on local volumes are not synced, because their bookmark data and paths belong to one Mac. |
| Sync preset | Every remote side of its `SyncSpec` is on a synced connection, and at least one side is remote. A preset between two local folders is not synced. |

**Records.** The record name of every record is the item's UUID in lower case. Field names and types:

| Record type | Fields |
|---|---|
| every type | `schemaVersion` (Int64, value 1); `modifiedAt` (Date: when the user made the change, taken from the clock of the Mac that made it); `modifiedBy` (String: the random device identifier of that Mac, which is not the computer name); `deleted` (Int64, 0 or 1: 1 marks a tombstone) |
| `Connection` | `name`, `protocol`, `host`, `user`, `initialPath`, `localFolder` (Strings; a path inside the home folder is written in `~` form); `port`, `maxTransferSessions`, `sortIndex` (Int64); `reconnectAutomatically`, `isFavourite` (Int64, 0 or 1); `groupID` (String, the record name of a `Group`, or absent); `options` (String: the JSON text of the per-protocol options record, exactly as the local store writes it) |
| `Group` | `name` (String); `sortIndex` (Int64) |
| `Favourite` | `name` (String); `connectionID` (String, the record name of a `Connection`); `location` (String: the JSON text of the favourite's `Location`); `sortIndex` (Int64) |
| `SyncPreset` | `name` (String); `spec` (String: the JSON text of the `SyncSpec`, [transfers.md](transfers.md) section 18.2); `sortIndex` (Int64) |

No record of any type carries a secret, a host key, a TLS certificate exception, a plain-text warning acknowledgement, the "Sync with iCloud" switch itself (the existence of the record is the switch), or anything from section 11.1. A test compares the field names a fully populated item produces with the table above. A record whose `schemaVersion` is higher than this build knows is left untouched and not applied.

**Sending and receiving.** A local create or edit of a synced item sets `modifiedAt` and `modifiedBy` and queues the record; queued changes are sent 2 s after the last edit and survive a relaunch. Changes are fetched at launch, when the Mac wakes, when the app becomes active, and on the push notification for the zone. A push is only a hint: spike S6 saw them arrive 4 to 8 minutes late, and once not within 10 minutes. The server can also send a Mac its own records again; a record that is already known changes nothing. A received record is validated exactly like an imported connection (section 4.6): a record with an unknown protocol or a field that fails `ConnectionSpec` validation is ignored and counted, never applied. A received change never rewrites an endpoint binding (section 5.3), and a change of protocol, host, port or user raises the "Changed on another device" flag (section 4.6). A received record for an item that does not exist locally creates it with the switch on.

**Conflict rule: the last writer wins, per record.** When the same record was changed on two Macs, the version with the later `modifiedAt` replaces the other as a whole; there is no merging of single fields. If the two dates are equal, the version with the greater `modifiedBy` string wins, so both Macs decide alike. The field `modifiedAt` is used, not the date on which CloudKit stored the record, because a Mac that was offline uploads an old edit late and that edit must not win. A Mac whose clock is wrong can therefore make an older edit win; this is accepted for v1.

**Deletions are tombstones.** When the user deletes a synced item, its record is not removed: it is saved with `deleted` = 1, a new `modifiedAt`, and every other field of its type cleared. A tombstone takes part in the conflict rule like any other version: a deletion wins over an edit made before it, and an edit made after the deletion brings the item back on every Mac. A Mac that receives a winning tombstone deletes the item locally, with the Keychain clean-up of section 5.4. Any Mac may remove a tombstone record from CloudKit once its `modifiedAt` is more than 90 days old.

**Turning the switch off, or a record that vanishes.** Turning "Sync with iCloud" off for a connection removes its record from CloudKit outright (no tombstone), together with the records of the groups, favourites and presets that no longer qualify, and handles the secret as section 5.4 states. A Mac that sees a record removed without a tombstone keeps its local item and turns the item's switch off; it never deletes local data for that reason. The same happens when a tombstone that expired was removed before a long-offline Mac saw it.

**When iCloud is unavailable.** If no iCloud account is signed in, or the account is restricted or temporarily unavailable, the switch in the editor is disabled with an explanation; switches that are already on stay on, local editing works as usual, and queued changes wait in `cloud-state.json` until the account is available again. Network failures, a full iCloud quota and server errors do not change any local data: the sync state shows the error, and sending is retried (by `CKSyncEngine`, or in the fallback after 1 minute, doubling to at most 1 hour).

**When the account changes.** The app remembers which iCloud account it last synced with. If the user signs out, or a different account is signed in, or the `Connections` zone was deleted from outside the app (for example through the iCloud storage settings): sync stops; every local connection, group, favourite and preset is kept; every switch is turned off, so the items are shown as not synced; change tokens and queued changes are discarded. Nothing is uploaded to a new account until the user turns the switch on again for each connection they want there. Synchronizable Keychain items of the old account are not deleted by the app on an account change; where such a secret is still readable it is copied to a local item, and otherwise the user is asked for it once.

**What the user sees.** `ConnectionStore` publishes one account state (`available`, `noAccount`, `restricted`, `temporarilyUnavailable`) and one sync state (`idle`, `syncing`, `error` with a message). The connection editor uses the account state for the switch; the Connections tab of Settings shows both ([ui.md](ui.md) sections 7 and 9.9).

## 13. Entitlements per bundle target

Every target is signed with the Developer ID certificate, the hardened runtime and a secure timestamp. Extensions are sandboxed; the app, the engine and askpass are not. The keys of the app below are verified for a development profile (spike S6); in a Developer ID profile they are **[UNVERIFIED]**.

| Target | Entitlement | Reason |
|---|---|---|
| App | `com.apple.application-identifier`, `com.apple.developer.team-identifier` | Identity that the provisioning profile authorises; required for the two rows below. |
| App | `keychain-access-groups` = `W6GD3S4634.org.crusell.cleanerfiles` | Data protection keychain, local and synchronizable items. |
| App | `com.apple.developer.icloud-services` (CloudKit), `com.apple.developer.icloud-container-identifiers`, `com.apple.developer.icloud-container-environment` (Production; `Development` in a development build) | CloudKit private database for connection metadata. |
| App | `com.apple.developer.aps-environment` (`development` in a development build) | Push notifications that tell the app a CloudKit record changed. |
| App | `com.apple.security.application-groups` = `group.org.crusell.cleanerfiles` | Only if [ADR 0015](adr/0015-finder-mounting-deferred-extensions-scope.md) uses an app group to talk to the extensions. Whether macOS wants the team-prefixed form `W6GD3S4634.org.crusell.cleanerfiles` instead is settled by spike S7. |
| Engine | None beyond its signed identity | Not sandboxed, so network and subprocess use need no entitlement. It must not have a keychain access group or any iCloud entitlement. |
| `cfm-askpass` | None | It only reads its environment and talks to one socket. |
| `Sparkle.framework` and its helpers `Autoupdate` and `Updater.app` (nested in the app) | None | They are signed with our Developer ID certificate, the hardened runtime and a secure timestamp, like our own targets. The app is not sandboxed, so Sparkle needs no entitlement and no mach-lookup exception. Sparkle's XPC services `Installer.xpc` and `Downloader.xpc` are removed from the bundle by `scripts/bundle.sh` and their `Info.plist` switches stay off. That the helpers carry no entitlements is **[UNVERIFIED]** until roadmap task `M9-T11` runs `scripts/check-entitlements` on a build. |
| Finder Sync extension | `com.apple.security.app-sandbox`; the app group if used | App extensions must be sandboxed even in a non-sandboxed app (evidence is forum snippets only, **[UNVERIFIED]** as an Apple document). |
| Share extension | `com.apple.security.app-sandbox`; the app group if used | Same. It needs no network entitlement because it hands work to the app. |

Hardened runtime exceptions and resource entitlements that are **not** needed and must not appear in a release build of any target: `com.apple.security.cs.allow-jit`, `cs.allow-unsigned-executable-memory`, `cs.disable-executable-page-protection`, `cs.disable-library-validation`, `cs.allow-dyld-environment-variables`, `cs.debugger`, `com.apple.security.get-task-allow`, `com.apple.security.automation.apple-events`, and every `com.apple.security.device.*` and `com.apple.security.personal-information.*` entitlement. The first seven would let other code run inside our processes and so defeat the same-team XPC check. `scripts/check-entitlements` compares the entitlements of each built target with the allow-list file `scripts/Entitlements/allowlist.json` and fails on any difference; it runs locally, in CI on the ad hoc signed bundle and inside `scripts/release.sh` ([testing.md](testing.md) section 18).

The update check needs no entitlement in the app either: the app is not sandboxed, and its `Info.plist` has no `NSAppTransportSecurity` exception, so the appcast and the update can only load over HTTPS. Sparkle is the one dynamic framework in the bundle; it is signed by our team, so library validation stays on and `cs.disable-library-validation` stays forbidden.

Two Info.plist settings matter although they are not entitlements. The engine sets `NSAppTransportSecurity` / `NSAllowsArbitraryLoads`, because users may choose `http://` endpoints and servers with certificates that need an exception; the engine enforces TLS 1.2 and the rules of section 7 itself. The engine's `XPCService` dictionary keeps `JoinExistingSession` at its default (false): spikes S1 and S13 passed with both values, and the engine receives the app's `SSH_AUTH_SOCK` either way.

### 13.1 Ad hoc builds and the XPC peer requirement

`XPCPeerRequirement.isFromSameTeam` refuses an ad hoc signed peer, even when both sides are ad hoc (spike S13). CI has no certificate and signs ad hoc, so with the requirement no XPC test could run there. Therefore (decided 2026-12-28):

- The compile-time flag `CFM_ADHOC_PEERS` drops the peer requirement in `EngineClient` and `EngineService`, and the check of the signature of `cfm-askpass` (section 5.6), because an ad hoc signature has no team. The token and the process group are still checked.
- Only `scripts/bundle.sh` sets it, and only when `BUNDLE_CONFIG=debug` and the identity is ad hoc (`CODESIGN_IDENTITY=-`). It is never set for a release configuration, whatever the signature. An ad hoc release bundle, as CI and `scripts/release.sh --no-notarize` can produce, therefore starts but cannot talk to its engine. The script first unsets an inherited value. `Package.swift` passes the flag to debug configurations only, and a compile error (`#error`) stops any build that has the flag without `DEBUG`.
- Code compiled with the flag contains the marker text `CFM_ADHOC_PEERS`. `scripts/release.sh` searches the app and engine executables for it and stops if it is there (roadmap task `M9-T08`). `scripts/bundle.sh` makes the same search in every bundle that must check its peers. If it finds the text it deletes the bundle and stops before signing. `Unit_Security_BundleScript` tests each of these guards, the release and debug bundles from their built executables.

The reason for a compile-time flag is that nothing at run time, such as an environment variable or a preference, can then switch the check off in a shipped app. The risk is limited to a debug bundle on a developer's Mac or a CI runner.

A debug engine has one more difference: if the folder `debug-home` exists in the support directory that `hello` names, the engine uses it instead of the user's home folder for `ssh` (`HOME`, `~/.ssh/config`, `~/.ssh/known_hosts`) and for the host aliases of `listSSHConfigHosts`, so that a test names no file of the user. The system's `/etc/ssh/ssh_config` and `/etc/ssh/ssh_known_hosts` are still used. The code is inside `#if DEBUG`, so a release engine does not contain it.

## 14. Signing, notarization and updates

- **CI is GitHub Actions, for tests only**; releases are made locally (decided by the product owner on 2026-12-28, following the sibling apps; [roadmap.md](roadmap.md) section 6, Q3 and Q9). The only workflows are the test workflows of [testing.md](testing.md) section 19; there is no release workflow, and no workflow has a signing key or permission to write releases.
- **Release signing happens only on the product owner's Mac.** `scripts/release.sh` builds from a tagged commit with a clean working tree and performs every step of this section. That Mac is the one with the Developer ID certificate in its login keychain; no other Mac makes a release. The script needs three things in that keychain: the certificate "Developer ID Application: Cristoffer Crusell (W6GD3S4634)", which it names by its SHA-1, the `notarytool` keychain profile `cshot-notary` (shared with the sibling apps), and, from `M9-T12` on, the Sparkle EdDSA key under the account `cleanerfiles`. It also needs the Developer ID provisioning profile, a file outside the repository that `PROVISIONING_PROFILE` names, and refuses a development profile. No secret is an argument or an environment variable, or is printed. `scripts/release.sh --no-notarize` is a rehearsal that needs none of them: it signs ad hoc when the identity is missing and submits nothing. The one-time setup and the steps of a release are in [RELEASING.md](RELEASING.md).
- Code is signed from the inside out by `scripts/bundle.sh` (askpass, engine, extensions, Sparkle's `Autoupdate`, `Updater.app` and `Sparkle.framework`, then the app), each item separately with its own entitlements file from `scripts/Entitlements/`; `scripts/release.sh` adds the hardened runtime and a secure timestamp to every signature. `codesign --deep` is not used for signing because it breaks extension entitlements. The app embeds a provisioning profile, which gives it the keychain entitlement (spike S6, roadmap task `M8-T10`): `PROVISIONING_PROFILE` names the file, and `scripts/bundle.sh` then signs the app with `CleanerFiles-profile.entitlements`. Profiles are not in the repository, because a development profile names the Macs it is for. Without one the app has no entitlement and stores no password. In a debug build the app has the option `--keychain-check`, which stores, reads and deletes an item of its own; it takes no account from outside and is not in a release build.
- The app is submitted with `notarytool` and stapled; it is then zipped (`CleanerFiles-<version>.zip`) and put on a disk image (`CleanerFiles-<version>.dmg`), and the disk image is signed, submitted and stapled as well. The script then verifies: `codesign --verify --strict` on every nested item, a Gatekeeper assessment with `spctl`, `stapler validate`, that no item has `get-task-allow`, that no executable was built with `CFM_ADHOC_PEERS` (section 13.1), the entitlement allow-list check (`scripts/check-entitlements`, section 13), and that the app contains no path from the home folder of the Mac that built it. What can be checked without notarisation is checked before the upload, and once more on the app out of the zip.
- The Developer ID signing key, the notarisation credentials and the EdDSA private key for updates exist only in the product owner's login keychain (the EdDSA key also as one offline backup). They are not in the repository and not in CI. `ci.yml`, `nightly.yml` and `cloud-weekly.yml` reference none of them; the only repository secret is the AWS test credential of `cloud-weekly.yml`. Residual risk: all three keys are on one Mac under one user account (section 4.7, row "EdDSA private key compromise"), and a release cannot be made without that Mac.
- arm64 only, minimum macOS 27, no Mac App Store build ([ADR 0004](adr/0004-distribution-developer-id-arm64-macos27.md)).
- **Update channel: Sparkle 2 with EdDSA-signed updates** ([ADR 0019](adr/0019-auto-update-sparkle.md); approved by the product owner on 2026-12-28). After stapling, `scripts/release.sh` runs `generate_appcast --account cleanerfiles`, which signs the zip and writes the signed `appcast.xml`; the EdDSA private key is read from the login keychain. The zip is the update archive; the disk image is the first download. The product owner tags `v<version>` and attaches the zip, the disk image, their unversioned copies and `appcast.xml` to the GitHub release, so that the feed address `https://github.com/crusell/cleanerfiles/releases/latest/download/appcast.xml` serves the newest appcast over HTTPS. The app holds the EdDSA public key in its `Info.plist`, requires a signed appcast and verifies an archive before extracting it. Checks are daily after the user's consent, system profiling is off, and an update is never installed while transfers run. Threats and mitigations are in section 4.7; what the check sends is in section 12.
- If the EdDSA private key is lost or leaked, the next release rotates it as ADR 0019 describes; the procedure is part of `docs/release-checklist.md`. A lost key is more likely now that it lives on one Mac, which is why the offline backup exists.

## 15. Secure defaults

| Area | Default | Can the user change it in v1? |
|---|---|---|
| TLS minimum version | 1.2, all backends | No |
| TLS certificate validation | System trust with host-name check | Per-connection pin only (section 7.2) |
| Explicit FTPS | `AUTH TLS` and `PROT P` required; fail closed, also when clear text arrives where TLS should start | No |
| Plain FTP, HTTP WebDAV, HTTP S3-compatible | Allowed with permanent indicator and warning before the first password | The warning can be turned off in Settings; the indicator cannot |
| SMB sign-in, signing and encryption | The macOS settings (section 7.5) | Only through the system's own `nsmb.conf` |
| XPC peer requirement (same team) | On in every build except an ad hoc debug bundle (section 13.1) | No |
| Unknown SSH host keys | Always ask | No ("Always ask" is the only option, shown for transparency) |
| Changed SSH host keys | Refuse; Return disconnects | No |
| Legacy SSH algorithms (for example `ssh-rsa` with SHA-1, old key exchanges, CBC ciphers) | Off, as in system OpenSSH. We pass no algorithm options. | Only through the user's own `~/.ssh/config` for that host, when "Use ~/.ssh/config" is on |
| SSH agent forwarding, X11 forwarding, port forwardings, `LocalCommand` | Off, forced | No |
| `UpdateHostKeys` | Off | No |
| Keys offered to servers | Per Authentication field (section 8) | Yes, per connection |
| "Remember in Keychain" | On for saved connections; hidden for ad-hoc and "Ask Each Time" | Per prompt |
| "Sync with iCloud" | Off for a new connection; nothing is sent to iCloud until the user turns it on | Yes, per connection (section 12.1) |
| One-time codes and session tokens | Never stored | No |
| Symbolic links in transfers | Recreated as links where the destination has them, otherwise skipped with a warning; never followed | No ([transfers.md](transfers.md) section 9.6) |
| Downloaded permission bits | Masked with `0777`; ownership not applied | No |
| Quarantine on downloads | On | Yes, one switch; never off for the preview and edit cache |
| FTP data connections | Passive, `EPSV` first, reply address ignored | Active mode per connection |
| HTTP redirects to another origin | Not followed | No |
| Terminal: a server writes the clipboard by escape sequence | Off | Yes, in Settings (product owner, 2027-01-02) |
| Terminal: a server reads the clipboard by escape sequence, inline images | Off. SwiftTerm 1.99.6 still decodes a sixel image, up to its fixed limits of 64 MiB of input and 64 MiB of pixels, and then drops it | No: the clipboard can hold passwords |
| Terminal: pasting text that contains a newline | Asks for confirmation | Yes |
| Terminal: what the app runs on the server | `cd` to the folder of the pane and the login shell. bash also gets fixed code of ours in its environment, with the quoted folder, which goes there again after the login files and lets the prompt report itself ([ui.md](ui.md) section 9.7). No file is written, and no control character gets in (section 4.2) | No |
| Terminal: the shell follows the active pane | Off; it then types `cd` and the quoted folder at an empty prompt | Yes, per session |
| Logging of hosts, users, paths | Hashed in the system log | No |
| Telemetry, system profiling in the update check | None | No |
| Automatic update checks | Off until the user answers Sparkle's question on the second launch; then daily if allowed | Yes, in Settings (General) and in Sparkle's prompt |
| Automatic download and installation of updates | Off: the user confirms each update. Never installed while transfers run | Automatic download can be turned on in Sparkle's update window; the transfer rule cannot be turned off |
| Unsigned or wrongly signed appcast or update archive | Refused | No |

## 16. Security review checklist per backend

An implementer runs this list for each backend before it is merged, and records the result in the pull request.

Names and paths
- [ ] Names that are empty, `.`, `..`, or contain `/` or NUL are dropped in the backend and counted.
- [ ] No server-supplied text is used as a local path except as a single validated name component.
- [ ] Local writes for this backend's downloads go through `TransferEngine` and the descriptor-relative no-follow rule; the backend opens no local files itself.
- [ ] Symlink targets are stored as data and never resolved by the backend.

Parsing and limits
- [ ] Every length field, line and collection has an explicit limit from section 4.2, with a test at the limit and one past it.
- [ ] Malformed input produces `VFSError.protocolViolation`, never a crash; the parser has a fuzz test.
- [ ] XML parsing aborts on entity and notation declarations (WebDAV, S3).
  Accepted: there is no limit on namespace declarations. 30 nested elements that each declare 2,000 prefixes made `XMLParser` on macOS take 3.1 s for a document of 3.2 MB, against 0.2 s for 2.2 MB with one such element (measured 2026-12-29). The cost is bounded per megabyte and off the main thread.
- [ ] Timeouts exist for connect, authentication and idle read.

Transport security
- [ ] TLS minimum 1.2 is set in code and tested against a TLS 1.1-only server.
- [ ] Certificate decisions go through the shared logic in `EngineService`; the backend has no "skip verification" path, including in tests.
- [ ] Pins are checked on every connection the backend opens, including data and pooled connections.
- [ ] No downgrade path: FTPS never continues in clear; HTTPS never follows a redirect to another origin.
- [ ] Plain-text variants report themselves so the UI shows the indicator and warning.

Credentials
- [ ] Secrets arrive only through `needCredential` and are held in `Secret` values.
- [ ] Secrets are dropped at the points listed in section 5.5; a test checks the session holds none after disconnect.
- [ ] Nothing from section 11.1 can reach a log line, an error value or an event; a test connects with a marker password and searches all log output and all XPC events for it.
- [ ] Authentication failures do not loop: a stored secret is tried once per attempt.

Command and argument construction
- [ ] Anything passed to ssh is a separate argument, validated, after `--` where it is a destination (SSH backends).
- [ ] Remote shell commands come only from the fixed template function, with quoted absolute paths and the separate quoting rule for the login shell (SCP); tested with fish as the login shell.
- [ ] FTP commands reject paths containing CR or LF, so a file name cannot inject a second command.
- [ ] HTTP paths are percent-encoded per component; header values reject CR and LF.

Server behaviour
- [ ] Addresses supplied by the server (FTP `PASV`, HTTP redirects, S3 region redirects) are not followed to another host without the rule that covers them.
- [ ] Banners and server messages are cleaned and limited before display or logging.
- [ ] Declared sizes are enforced on download; extra data is an error.

Tests
- [ ] The scripted transcript server in `TestSupport` covers: traversal names, oversized messages and a mid-transfer disconnect.
- [ ] A wrong certificate and a changed host key or pin are covered in two ways, as [testing.md](testing.md) section 4.3 specifies: in integration tests by the dedicated containers (the self-signed, wrong-host and expired certificate endpoints and the `ssh-swap` proxy, faults F13 and F14), and in unit tests by a scripted fake that feeds chain summaries and pins to the decision logic in `EngineService` and recorded askpass prompts and ssh error output to the host-key path. The transcript server carries plain TCP only and is not used for these.

## 17. Security-relevant spikes

A spike is a short, throw-away experiment that answers one question before implementation depends on the answer. The IDs are fixed and match [roadmap.md](roadmap.md) milestone 0. All run on macOS 27.0 and the current 27.x, with a Developer ID-signed, hardened, notarized build installed outside the build folder.

### S1: ssh subprocess and askpass from the hardened XPC engine

- **Question:** Can the engine drive `/usr/bin/ssh` entirely through `cfm-askpass`, and are the behaviours this document relies on true for Apple's OpenSSH build?
- **Method:** Minimal engine and askpass tool. Connect to five targets: password; encrypted ed25519 key; 1Password agent through `IdentityAgent`; keyboard-interactive one-time code; `ProxyJump` with a FIDO key. Capture the exact askpass prompt texts and `SSH_ASKPASS_PROMPT` values. Present an unknown and a changed host key and record prompts, error output and exit codes. Answer a host-key prompt with the fingerprint. Run `ssh -G` to confirm that each forced option overrides a conflicting `~/.ssh/config`. Check the audit-token code-signature test on the askpass socket. Test with `JoinExistingSession` false and true.
- **Pass:** All five targets connect with no terminal. Every prompt falls into exactly one row of section 5.7. Unknown key, changed key, wrong password, timeout and network drop are distinguishable. Forced options win. A process that is not our askpass is rejected by the socket even with a valid token.
- **On failure:** If prompts cannot be classified reliably, stored secrets are never auto-answered for SSH and the user types them each time. If the subprocess approach fails as a whole, the fallback in research/ssh.md applies (libssh as a signed dynamic library behind `SSHChannelProvider`); sections 5.6, 5.7, 6 and 8 are then rewritten and [ADR 0005](adr/0005-ssh-system-openssh-own-sftp-codec.md) and [ADR 0017](adr/0017-host-key-and-certificate-trust.md) are superseded.

- **Result (2026-12-28): passed with changes; open for manual steps.** Password, encrypted key, private agent, one-time code and a jump host with passwords work; every failure is distinguishable from standard error; forced options win, except on the jump hop. Still open: FIDO keys, a Developer ID build, sleep and wake, macOS 27.0. Details in [ADR 0005](adr/0005-ssh-system-openssh-own-sftp-codec.md), "Spike result".

### S2: agent socket reachability under macOS 27 container protection

- **Question:** Can an ssh child of the engine reach the system agent, the 1Password agent and the Secretive agent, given that the latter two sockets are inside another team's container?
- **Method:** From the real engine, log in with a key held only in each agent: through the `SSH_AUTH_SOCK` value passed from the app, through `IdentityAgent` in `~/.ssh/config`, and through a per-connection socket path. Repeat with and without Full Disk Access, and after granting access in Privacy & Security. Record whether the engine itself inherits `SSH_AUTH_SOCK`.
- **Pass:** The system agent works with no grant. Each third-party agent works either with no grant or after one documented, user-visible grant, and a failure produces an error that the engine can tell apart from "no key accepted".
- **On failure:** The connection editor and help explain the required grant; the "agent unreachable" error links to it. If no grant makes it work, third-party agents are documented as unsupported except through a symlink onto the system socket path as 1Password describes, and the Agent mode notes this limit.

- **Result (2026-12-28): open.** The engine reached the 1Password agent and listed its keys. No signature was requested, Secretive is not installed on the test Mac, and the system agent and Full Disk Access on and off were not tested. An unreachable agent looks like "no key accepted" in ssh's output, so the engine connects to the socket itself before it starts ssh.

### S5: TCC attribution and Full Disk Access for the engine

- **Question:** When the engine, or an ssh child, touches a protected folder, which process does TCC hold responsible, and does Full Disk Access granted to the app cover them? Is there a working way to detect the grant?
- **Method:** From the engine: list and copy in Desktop, Documents, Downloads, a removable volume, a network volume and `~/Library/Mail`; let ssh read `~/.ssh/config` with an `Include` and a key in Documents. Observe which app name each prompt shows and what System Settings lists. Repeat with Full Disk Access granted to the app only. Try the probe of reading a location gated by Full Disk Access.
- **Pass:** Prompts name CleanerFiles; a grant to the app covers the engine and its children; the probe distinguishes granted from not granted without a prompt.
- **On failure:** If the engine is treated as a separate client, onboarding must direct the user to grant access in a way that covers it, or local mutating operations move into the app process, which changes rule 1 of the process model and reopens [ADR 0001](adr/0001-process-model-xpc-engine.md). If no probe works, onboarding shows no "granted" check mark and the app relies on the in-pane "access needed" state.

- **Result (2026-12-28): open for its manual steps.** Attribution goes to the app and the probe reports "not granted" correctly, without a prompt, in both processes. No grant was ever present, so the "granted" half is untested. Details in [ADR 0018](adr/0018-local-file-operations.md), "Spike result"; the steps are in roadmap task `M0-S5`.

### S6: CloudKit and synchronizable Keychain under Developer ID

- **Question:** Does a Developer ID build with an embedded provisioning profile get CloudKit (production environment) and the data protection keychain with synchronizable items, with access from the app only?
- **Method:** Sign and notarize a minimal app plus XPC service with the entitlements in section 13. On two Macs signed in to one iCloud account: save and fetch a private-database record and receive its change notification; add, read, update and delete a local and a synchronizable generic password with the attributes in section 5.2; confirm the synchronizable item appears on the second Mac; check the accessibility classes. From the XPC service, attempt the same Keychain queries. Record the exact entitlement keys the profile contains. With `CKSyncEngine` and a custom zone `Connections` in the private database (section 12.1): send a record from one Mac, receive it on the other after its push notification, relaunch and confirm that the serialised engine state resumes without a full fetch, and sign out of iCloud to observe the account-change event.
- **Pass:** All app operations succeed on a clean Mac after a Gatekeeper first launch. The item syncs. Every Keychain query from the XPC service fails or finds nothing. No user prompt appears for Keychain access. The `CKSyncEngine` record arrives on the second Mac within 1 minute and the account-change event is delivered.
- **On failure:** If the data protection keychain is unusable, secrets become local items in the login (file-based) keychain, "Sync with iCloud" syncs metadata only and each Mac asks for the secret once; section 5.2 is rewritten. If only `CKSyncEngine` fails, the operation-based implementation of section 12.1 is used. If CloudKit is unusable, connection sync is removed from v1 and connections move between Macs by export and import. [ADR 0012](adr/0012-credentials-keychain-icloud-sync.md) is revised either way.

## 18. Open questions

None of these is open any more. The product owner decided all eleven on 2026-12-28 ([roadmap.md](roadmap.md) section 6, Q2 and Q7): item 1 by approving the update channel, and items 2 to 11 each as its own recommendation says. The items keep their numbers because other documents cite them.

1. **Update channel.** Decided: Sparkle 2 with EdDSA-signed updates over HTTPS, in v1 ([ADR 0019](adr/0019-auto-update-sparkle.md); sections 4.7, 12 and 14). The appcast is an asset of the GitHub release (decided 2026-12-28); nothing remains open.
2. **Launch constraints.** A responsible-process constraint on the engine (team ID plus the app's signing identifier) would stop any other program from starting it. Decided: add it once S1 has shown the engine works as designed (S1 passed with changes on 2026-12-28); roadmap task `M9-T07` records the result.
3. **Tighter XPC peer check.** `isFromSameTeam(andMatchesSigningIdentifier:)` would restrict the engine to the app alone. Decided: the rule stays same-team in v1 so that an extension process can use `EngineClient` later; it is revisited when that seam is used.
4. **Touch ID gate.** An optional setting that requires user presence before a stored secret is used after the Mac has been idle would reduce the stolen-unlocked-Mac risk. Decided: not in v1.
5. **ControlMaster socket exposure.** OpenSSH's `ControlMaster=ask` confirms each new session through askpass, which would let the engine refuse sessions it did not start. Decided: its cost is measured in S1, and roadmap task `M9-T07` records the outcome. S1 measured 2 to 41 ms more per session; `ask` needs `-M` given twice and prompts once per session, with the hint `confirm`. Until then `ControlMaster` is used as section 4.3 describes.
6. **Sandboxing the archive parser.** libarchive is C code that parses hostile files inside the unsandboxed engine. Moving it into a small sandboxed helper would contain a parser bug. Decided: not in v1.
7. **Custom `UserKnownHostsFile` in the user's config** is ignored because we force the option, and so are `GlobalKnownHostsFile`, `KnownHostsCommand` and `VerifyHostKeyDNS` (`M3-T07`). Decided: it stays ignored in v1; reading that value as a third trusted source is deferred, and roadmap task `M9-T07` records this in the review document.
8. **AWS profiles.** Reading `~/.aws/credentials` by profile name, in the way key files are referenced. Decided: not in v1.
9. **Deleting a synchronizable secret when sync is turned off** removes it from the user's other Macs. Decided as designed in section 12.1: the record is removed without a tombstone, the other Macs keep the connection as a local, unsynced one, and each asks for the secret once.
10. **Quick Look and remote resources.** Whether an HTML preview can make network requests. Decided: roadmap task `M9-T07` checks it on macOS 27 and records the result.
11. **Other import formats** (ForkLift, Transmit, FileZilla) often contain passwords. Decided: not in v1; importing them needs its own rules for moving passwords into the Keychain.

## 19. Decisions made while writing

Approved by the product owner on 2026-12-28.

These were not settled by the approved decisions; the safer simple option was chosen in each case.

1. First-contact default button is **Trust and Connect**, with a 0.75 s input guard on all trust sheets; on a changed key, Return and Esc disconnect and no key equivalent leads to replacement (sections 6.2, 6.3).
2. "Trust and Connect" answers ssh with the displayed fingerprint, not "yes". "Connect Once" is a refused first attempt followed by a reconnect with a scratch known-hosts file.
3. A changed key found in `~/.ssh/known_hosts` cannot be replaced from the app.
4. `UpdateHostKeys=no`, `HashKnownHosts=no` and the options of section 6.1 that keep ssh from trusting a key that the app has not shown are forced; the terminal runs with `BatchMode=yes`, `StrictHostKeyChecking=yes` and `ProxyCommand=/usr/bin/false`.
5. All Keychain items are generic password items in the data protection keychain, local or synchronizable; internet password items are not used.
6. Key passphrases are keyed by key file path and are never synchronizable.
7. Every stored secret is bound to its endpoint, and a change arriving through CloudKit does not rebind it.
8. The app answers `needCredential` only for connections it asked the engine to open and archives it opened, once per attempt.
9. Secrets are stored only for saved connections, and only after a successful authentication or when the user types them in the connection editor.
10. The askpass socket checks the peer's code signature in addition to the token; sockets live in a runtime directory under the per-user temporary directory.
11. Downloads get the quarantine attribute, with one switch to turn it off except for the preview and edit cache.
12. TLS exceptions are also offered for expired certificates, never for revoked ones or Amazon endpoints.
13. Redirects to another origin are not followed.
14. The FTP `PASV` reply address is always ignored and ports below 1024 are refused.
15. Host names, user names and paths are hashed in the system log and clear in the in-memory Activity log.
16. No free-form ssh options field, no `~/.aws` reading, no third-party import formats, no presigned URLs and no session-token storage in v1.
17. Downloaded modes are masked with `0777`; symlinks are never followed.
18. `Secret`, `LogValue` and the logging helper live in the `Diagnostics` module, as architecture.md sections 3 and 10 fix.
19. iCloud sync (section 12.1): one custom zone `Connections`; one record per connection, group, favourite folder and sync preset; "Sync with iCloud" is off by default and is a switch on connections only; the last writer wins per record by the `modifiedAt` field; deletions are tombstones kept for 90 days; a record removed without a tombstone, an account change and a deleted zone never delete local data.
20. The Activity log is a window opened from the Window menu, Export Diagnostics… is in the Help menu, and Manage Known Hosts… is in the Connections tab of Settings.
