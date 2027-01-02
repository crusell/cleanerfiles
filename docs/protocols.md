# CleanerFiles: Protocols

Status: approved design, 2026-12-28. No production code exists yet.
Audience: an engineer or agent implementing a backend module who has seen no other project material. Read [architecture.md](architecture.md) sections 3 to 6 first.

This document specifies how each backend talks to its server and how it implements the `FileSystem` protocol. The contract it builds on is [architecture.md](architecture.md): the process model (section 2), module names (section 3), `FileSystem`, `Capabilities` and `VFSError` (section 4), and the connection pool (section 6). Nothing here redefines those. Section 14 lists the choices made while writing, including the points an earlier draft needed from the contract and where the contract now provides them.

Facts about third-party software come from [research/ssh.md](research/ssh.md), [research/ftp-s3-webdav-archives.md](research/ftp-s3-webdav-archives.md) and [research/platform.md](research/platform.md). A statement marked **(unverified)** was not confirmed from a primary source in those notes, or is protocol knowledge written from memory; each one is covered by a spike in section 13 or, where the statement says so, by a named test and risk R20 of [roadmap.md](roadmap.md) section 7. Trust decisions (host keys, certificates, what may be stored or logged) are specified in [security.md](security.md); this document defines only the wire mechanics that carry them.

## 1. Terms

- **Backend**: a module that implements `FileSystem` for one kind of storage.
- **Connection**: the saved description of a remote (`ConnectionSpec`). **Session**: one live, authenticated link for a connection, owned by the engine. A connection has one **browse session** and up to N **transfer sessions** (architecture section 6).
- **Control connection** (FTP): the TCP connection that carries commands and replies. **Data connection** (FTP): a second, short-lived TCP connection that carries one listing or one file.
- **ControlMaster** (OpenSSH): one `ssh` process that holds the authenticated SSH connection and lets other `ssh` processes open channels through a Unix socket, the **ControlPath**, without authenticating again. A process that connects through the ControlPath is a **mux client**.
- **Askpass**: a helper program that `ssh` runs whenever it needs to ask the user something. Ours is `cfm-askpass`, bundled with the app.
- **Subsystem** (SSH): a named service that the server starts on a channel; `sftp` is the one we use. **Exec channel**: a channel that runs one shell command.
- **Pipelining**: sending several requests before the reply to the first has arrived.
- **SigV4**: AWS Signature Version 4, the request signing scheme of S3.
- **Multipart upload** (S3): uploading an object as numbered parts that the server assembles when the client completes the upload.
- **Quirk profile** (WebDAV): a named set of flags that adapts the client to one server family.
- **Marker object** (S3): a zero-byte object whose key ends in `/`, used to make an empty "folder" visible.

## 2. Rules shared by all protocols

### 2.1 `ConnectionSpec`

Architecture section 6 defines `ConnectionSpec` as "protocol, host, port, user, auth method, options". This section lists the fields the backends read. `VFS` defines the type, its options and its validation, because the app and the engine both use them: `ConnectionStore` stores it, `connect` carries it to the engine, and the backends read it. Secrets are never part of it (architecture section 8).

Common fields:

| Field | Type | Default | Meaning |
|---|---|---|---|
| `id` | `ConnectionID` (UUID) | generated | Identity of the connection; key of the pool. |
| `name` | String | host name | Display name. |
| `protocol` | enum `sftp`, `scp`, `ftp`, `ftpsExplicit`, `ftpsImplicit`, `s3`, `webdav`, `smb` | none | Selects the backend. `scp` forces legacy SCP mode (section 5). `smb` has no backend: macOS mounts the share (below). |
| `host` | String | none | Host name or IP literal. For SSH it may be a `Host` alias from `~/.ssh/config`. Unused for WebDAV and S3, which carry a URL. |
| `port` | UInt16? | nil | nil means the protocol default: 22, 21, 990 (implicit FTPS), 445 (SMB), or the port in the URL. For SSH, nil also lets `~/.ssh/config` decide. |
| `user` | String? | nil | For SSH, nil lets `~/.ssh/config` decide, then the local user name. Which characters are refused is in [security.md](security.md) section 4.5. |
| `initialPath` | String? | nil | Folder shown after connecting. nil means the root, the top folder of the server. |
| `reconnectAutomatically` | Bool | true | Enables the reconnection sequence of section 2.3. |
| `maxTransferSessions` | Int, 1 to 8 | 4 | Size of the transfer part of the pool (architecture section 6). |
| `options` | per-protocol record | see each protocol | The "Options" table of each protocol section below. |

Fields that only the app reads. They are part of `ConnectionSpec` and are stored with it, but no backend uses them and the engine ignores them:

| Field | Type | Default | Meaning |
|---|---|---|---|
| `groupID` | UUID? | nil | The user-defined group the connection belongs to in the Connections window (the editor's "Group" field). nil means ungrouped. Groups are `ConnectionStore` records with an id, a name and a sort index. |
| `sortIndex` | Int | appended last | Position inside its group, changed by dragging. |
| `isFavourite` | Bool | false | The star in the Connections window; favourite servers appear in the sidebar ([ui.md](ui.md) section 7). |
| `localFolder` | String? | nil | The editor's "Local Folder" field: a local path, stored in `~` form when it is inside the home folder. When the connection is opened from the Connections window, the sidebar or quick connect, the other pane of that window navigates to this folder; if it is nil or no longer exists, the other pane is left as it is. A path that is neither absolute nor from `~` counts as missing. It is not sent to any server. |
| `syncWithICloud` | Bool | false | The editor's "Sync with iCloud" switch ([security.md](security.md) section 12.1). It is local state of each Mac and is not itself a field of the synced record. |

How the editor fields of the design spec (DS 10.2) map to this type: Name, Protocol, Group, Initial Folder, Local Folder and "Reconnect automatically" are the common fields above; Server and Port are `host` and `port`; User is `user`, which for S3 holds the Access Key ID (section 7.2); the WebDAV URL is `webdav.url` and the S3 Endpoint, Region, Bucket and "Path-style addressing" are the `s3.` options; Authentication, Private Key, "Use ~/.ssh/config for this host", Mode, Encoding and the Anonymous checkbox are options in the per-protocol tables. Password, Passphrase and Secret Key are secrets: they go to the Keychain and are not fields. The SFTP "Host Key" line is a read-only display of the app-owned known-hosts entry for the host (engine request `listKnownHosts`), not a field. Two fields of DS 10.2 do not exist in v1 and are not stored: "Open built-in terminal in the same folder" (the terminal always starts in the pane's current folder) and the FTPS "Encryption" choice (TLS 1.2 is the fixed minimum, section 6.9); [ui.md](ui.md) section 14 lists both as deviations D14 and D15. The options `ssh.agentSocketPath`, `ssh.jumpHost`, `ssh.fallBackToSCP`, `sftp.fsyncAfterUpload`, `ftp.serverTimeZone`, `ftp.listCommand`, `ftp.keepAliveDuringTransfers`, `s3.sendACLHeaders`, `s3.useSessionToken` and `webdav.profile` have no field in DS 10.2; the editor shows them in its collapsed Options section.

**SMB.** An `smb` connection uses `host`, `port`, `user`, `initialPath` (a path inside the share) and the app-only fields. `reconnectAutomatically` and `maxTransferSessions` have no effect. It has one option, `smb.share` (String, default empty): the share name, one path component without `/`, or empty for the system's share picker. `VFS` holds the type and its validation, and no other portable module uses it. Nothing else in this document applies to SMB; mounting, errors and sign-in are in [local-files.md](local-files.md) section 12.1 and [ADR 0020](adr/0020-smb-system-mount.md).

Three application-wide settings also affect every connection: `keepAliveInterval` (default 30 s), `reconnectAttempts` (default 6) and `idleDisconnect` (default 30 minutes; "Never" allowed). The app sends them to the engine in `EngineSettings` (architecture section 5). The engine takes a `keepAliveInterval` of less than 1 s as 1 s, and a link keeps the value with which it was made.

### 2.2 Credentials and trust requests

Backends never read the Keychain. When a backend needs a secret or a trust decision it asks `EngineService`, which sends one of the engine-initiated requests of architecture section 5: `needCredential`, `confirmHostKey` or `confirmCertificate`. The credential kinds this document needs are `password`, `keyPassphrase`, `oneTimeCode` (any keyboard-interactive prompt that is not a password), `s3SecretKey`, `s3SessionToken` (asked for together with `s3SecretKey`; the app answers both from one sheet) and `archivePassword`. `VFS` owns the enum and the request types, so that a backend can raise them. `needCredential` names a `FileSystemID`: the connection, or the archive for `archivePassword`.

How long the engine keeps a secret is specified in [security.md](security.md) section 5.5. In short: FTP, WebDAV and S3 secrets stay in engine memory while the connection is connecting, connected or reconnecting, so additional sessions and reconnection need no new request; SSH secrets are dropped as soon as they are written to the askpass socket, so every new SSH authentication asks the app again. A `oneTimeCode` is never reused.

Quick-connect URLs (see [ui.md](ui.md)) map to `protocol` as follows; every other field takes its default.

| URL scheme | `protocol` |
|---|---|
| `sftp://` | `sftp` |
| `scp://` | `scp` |
| `ftp://` | `ftp` |
| `ftpes://`, and `ftps://` without a port or with a port other than 990 | `ftpsExplicit` |
| `ftps://` with port 990 | `ftpsImplicit` |
| `s3://<bucket>/<key prefix>` | `s3` with provider `aws` and `s3.bucket` set |
| `https://`, `http://`, `davs://`, `dav://` | `webdav` |
| `smb://<host>/<share>/<folder>` | `smb`, with `smb.share` and `initialPath` set from the path; both may be missing |

A URL without a host is refused. An FTP or FTPS URL without a user is an anonymous login. An `s3://` URL may carry the access key ID as its user and no port; the connection is named after the bucket and opens at `/<bucket>/<key prefix>`. A WebDAV URL becomes `webdav.url` as typed, with `davs://` read as `https://` and `dav://` as `http://`; `host` and `port` follow from the URL or endpoint (`ConnectionSpec.endpoint`). `smb://` is refused until `M3-T27`.

### 2.3 Pooling, keep-alive, reconnection and back-off

The pool structure is fixed by architecture section 6. This table gives the per-protocol behaviour inside it.

| Protocol | What a session is | Keep-alive | Loss detected by |
|---|---|---|---|
| SSH (SFTP, SCP) | One mux client process on the shared ControlMaster. | `ServerAliveInterval` = `keepAliveInterval` (30 s), `ServerAliveCountMax=3`, sent by the ControlMaster. | ControlMaster process exits (after about 90 s of silence), or a channel's standard output reaches end of file. |
| FTP, FTPS | One control connection. | `NOOP` every `keepAliveInterval` while idle and during transfers (section 6.6); TCP keep-alive on the control socket. | Socket error, end of file, reply `421`, or no reply within the reply timeout. |
| S3, WebDAV | A logical handle on one shared `URLSession` per connection. There is no persistent link to keep alive. | None. `URLSession` reuses HTTP connections on its own. | A request fails. The pool notices an idle loss only with the next request (`HTTPLink`). |
| Archives | One open libarchive reader on the container file. | None. | Not applicable. |

Rules:

1. **Idle transfer sessions** close after 60 s (architecture section 6). One in which a request ended with `connectionLost`, `timedOut`, `protocolViolation` or a cancellation is closed when it is given back and never used again. The same goes for one that the backend knows to be lost, as FTP does after `serverBusy` for a passive port. A `protocolViolation` that concerned only one request, such as a listing past its limit or a `BAD_MESSAGE` status, costs a new session too; it is never taken for a loss of the link. The browse session is replaced on the same link after such a request; the old one closes when nobody uses it any more. After `connectionLost` one new session is tried at once, and only if that fails too does the connection count as lost. The same check follows when a transfer session cannot be opened because the server cannot be reached, so that a loss is noticed while nobody browses. For SSH, the end of every channel at once is a loss of the link: the master has a channel of its own and ends with the last one.
2. **Idle connections**: when a connection has had no request, and no job that names it and is neither terminal nor paused, for `idleDisconnect` (30 minutes), the pool closes every session and reports `disconnected(reason:)` with the reason "idle". The next request for that connection, or such a job, starts a normal connect. The engine cannot see terminal processes, which belong to the app (architecture section 7.5), so the app tells it: a connection is exempt from idle disconnect from `terminalOpened(ConnectionID)` until the matching `terminalClosed(ConnectionID)` (architecture section 5). If the app's XPC session ends, every such exemption ends with it.
3. **Reconnection**: when a session is lost and `reconnectAutomatically` is true, the pool reports `reconnecting(attempt)` and tries again after 1, 2, 4, 8, 16 and 30 s (each delay varied randomly by plus or minus 20%). After `reconnectAttempts` failures (6, about one minute in total) it reports `disconnected(reason:)` carrying the last `VFSError`. A manual reconnect resets the counter: it is tried at once, and if it fails for another reason than those of rule 5, the caller gets the error and the sequence starts again at its first delay. The connect-time failures `hostNotFound` and `connectionRefused` are retried only by this sequence (architecture section 4.5): they count as a failed attempt and the next delay applies; `TransferEngine` never retries them itself. The sequence starts only when a connection that stood is lost: a first connect that fails is not retried. A `connect` for a connection that is already connecting joins that attempt. The attempt ends when the last of these callers is cancelled, unless a request or a job began it. A `connect` whose spec differs in a field that the engine uses, or whose certificate pin differs, disconnects first; the name and the fields that only the app reads do not count. While the pool reconnects, requests fail with `connectionLost` at once; only a running sync comparison waits until the pool is connected or gives up.
4. **Reconnection authenticates like a first connect.** FTP, WebDAV and S3 log in again with the secret held in engine memory. SSH raises `needCredential` again; the app answers from the Keychain or asks the user, as [security.md](security.md) section 5.5 specifies. A reconnection attempt that needs a host-key or certificate decision is not answered automatically: the attempt stops and the connection becomes `disconnected` with that error, so the decision is made in an explicit connect. The same holds when an FTPS session logs in again by itself in the middle of a transfer (section 6.2). A certificate that was accepted for this connection still counts. A host key that was accepted with Connect Once therefore stops a reconnection.
5. **Errors that stop reconnection at once**: `authenticationFailed`, `hostKeyRejected`, `certificateRejected`, `cancelled`. The first three also end a connection that stands, when an additional session gets them, so that a wrong password is not repeated.
6. **Server-imposed session limits**: when opening an additional transfer session is refused because the server limits sessions (SSH `MaxSessions`, FTP `421` at greeting or login, or a `530` that says there are too many connections), the pool lowers the transfer session cap for that connection to the number currently open, but at least 1, keeps it there until the connection is closed, reconnections included, and fails the request with `serverBusy` so that `TransferEngine` reschedules it. Before it opens a session, the pool waits at most 1 s for single sessions that are just closing.
7. **Backends do not retry.** Retrying is `TransferEngine`'s job, driven by `VFSError.isRetryable`. The only exceptions are named in the protocol sections (S3 region redirect and clock skew, FTP `LIST -a` fallback, FTPS refused session).

### 2.4 Timeouts

| Timeout | Default | Applies to |
|---|---|---|
| Connect | 20 s | TCP connect plus protocol greeting (SSH banner, FTP `220`, TLS handshake, first HTTP response headers). With implicit FTPS the time in which the certificate is judged, a question to the user included, does not count. With explicit FTPS the TLS handshake comes after the greeting and counts as authentication. |
| Authentication | 30 s, not counting time during which a prompt is waiting for the user | From greeting to authenticated session. For SSH, connecting and authentication share one limit of 50 s from the start of the master, because they cannot be told apart from outside. |
| Reply | 30 s | One control request without its reply: an SFTP request, an FTP command, HTTP response headers, a shell command in SCP mode. Exception: the S3 requests CopyObject, UploadPartCopy and CompleteMultipartUpload may take 120 s, the limit of the engine's stall watchdog ([transfers.md](transfers.md) section 8), and the data-stall limit does not apply while they wait. The server does the work before it answers; one 512 MiB UploadPartCopy range took up to 10.6 s on a loaded Mac (spike S10). This is a precaution: no request was seen to exceed 30 s. The same holds for the WebDAV requests `PUT` (from the last body byte), `MOVE` and `COPY`: the reply to a 5 GiB `PUT` came up to 23 s after the last byte, in one unrecorded run 59 s, and the final `MOVE` of a Nextcloud chunked upload took up to 51 s (spike S11). In SCP mode a removal has 120 s too, the answer to the end of an upload 600 s, and `mv` 24 hours (below). |
| Data stall | 60 s | A transfer or listing during which no byte moved in either direction. An FTP upload that stops in the middle of a piece of 64 KiB is noticed after 60 to 120 s: the client looks every 60 s whether the system has taken bytes since the last look. |
| Cancellation | 1 s | Architecture section 9: a cancelled task must reach the socket or child process within 1 s. Child processes get `SIGTERM`, then `SIGKILL` after 500 ms. `abort` of an SFTP write waits at most 500 ms for its clean-up; the rest of it goes on in the background, because other transfers use the session (section 4.3). The `abort` of an SCP write gives its clean-up the same 500 ms once its task is cancelled, and then ends it (section 5.3). An SFTP session that is disconnected with requests unanswered ends its `ssh` at once, without the time to end by itself. |

Every timeout maps to `VFSError.timedOut`.

HTTP: a request has one reply limit, which includes connecting; the first request of a connection therefore gets the connect limit. For a request with a body it runs from the last byte that has gone out; until then the data-stall limit applies, or the reply limit if that is longer. The time in which a challenge or trust hook is asked, a slow reader and a slow source do not count.

SFTP: the clock of a request starts when it is given to the channel; waiting for the window does not count. A control request (every request but `READ` and `WRITE`, `INIT` included) expires 30 s after the later of that moment and the last byte read from the channel, so a small request behind megabytes of replies on a slow link does not expire. `READ` and `WRITE` follow the data-stall row: 60 s after the latest of that moment, the last byte read and the last completed write. A write that the server does not take is under the same 60 s, even when its reply has arrived. A timeout ends the SFTP session, also when the caller was cancelled: every pending request fails with `timedOut` and the channel is closed; the SSH connection stays. The time in which the Mac sleeps does not count, so that a session whose connection survives a short sleep goes on. No prompt can fall within these limits, because the channel is opened on a connection that has logged in. `fsync@openssh.com` has 120 s instead of 30 s, counted in the same way, because the server answers only after the data is on its disk; it is the limit of the engine's stall watchdog and of the S3 exceptions above. OpenSSH answers the requests of one channel one after the other, so while such a request has no reply, also when its caller was cancelled, no other request and no running write of the session expires before it. Afterwards the usual limits apply again, counted from that reply. `copy-data` has the same 120 s, because it also answers only after the work is done; a copy without a reply for longer ends the session.

SCP mode: each limit counts from the start of one wait for the channel, so every byte that comes starts it anew, and so does every piece of 64 KiB of an upload that the channel takes. The data-stall limit holds for the content of a file, and the reply limit for everything else, with four exceptions. A listing has 120 s, because `ls` prints only when it has read the whole folder, and so has the removal of a file. The answer to the end of an upload has 600 s, because about 2 MiB can still be on their way when the channel has taken them. `mv` has 24 hours, because it copies the file when it goes to another volume, prints nothing meanwhile, and would still be at work when a retry came. A connection that is gone is noticed earlier, by the keep-alive of `ssh`. A timeout ends the channel of that command; the SSH connection stays. What the command had begun on the server can still be done there.

### 2.5 Proxies

SOCKS5 and HTTP CONNECT are two ways of asking an intermediate proxy host to open a TCP connection on the client's behalf.

| Protocol | What v1 supports |
|---|---|
| SSH (SFTP, SCP, terminal) | Whatever `~/.ssh/config` configures (`ProxyJump`, `ProxyCommand`), plus a per-connection jump host field that becomes `-J`. No SOCKS5 or HTTP CONNECT field in the connection editor. |
| FTP, FTPS | None. System proxy settings are ignored. |
| S3, WebDAV | The system proxy settings, which `HTTPTransport` follows because `URLSession` does by default (architecture section 3). There is no per-connection proxy for HTTP backends in v1: the connection editor has no proxy field for S3 or WebDAV, and `HTTPTransport` sets no proxy configuration of its own. |
| Archives | Not applicable. |

### 2.6 Names

`FileName.raw` holds the exact bytes the server sent and is what is sent back. `FileName.display` is `raw` decoded with the encoding of the backend (UTF-8 unless a section below says otherwise); undecodable bytes become U+FFFD. A name the user types is converted by the backend that will use it, through `FileSystem.makeName(_:)` (architecture section 4.3): the backend encodes the string, in Unicode normalisation form C, with its encoding and throws `nameInvalid` if a character cannot be encoded, the name is empty, `.` or `..`, or it contains `/` or a NUL byte (section 14, decision 3). `makeName` makes no request to the server. `LocalFS` is the one exception to normalisation: it keeps the typed form ([local-files.md](local-files.md) section 17). `Entry.isHidden` is true when the name starts with `.`.

### 2.7 Timestamps

`Timestamp` carries a value, a precision (`.nanosecond`, `.second`, `.minute`, `.day`) and `zoneKnown` (architecture section 4.2). Each protocol section states what it reports. A backend never guesses a higher precision than the server gave.

### 2.8 Error mapping rules

- Each protocol section has a table from native errors to `VFSError`. Anything not in the table maps to `other(domain:code:message:)` with the domain given in that section.
- Connection-phase failures: a host name that does not resolve maps to `hostNotFound(<host>)` and a refused TCP connection to `connectionRefused` (architecture section 4.5). Neither is retryable by `TransferEngine`; the pool's reconnect back-off retries them (section 2.3). Connection-phase failures that `VFSError` has no case for (network unreachable, no route to host) map to `other(domain: "network", code: <errno>, message:)` and are not retryable.
- When a write cannot be resumed as asked (`WriteOptions.mode == .resume(at:)` and the backend cannot continue at exactly that offset), the backend throws `unsupported(operation: "resume")` and leaves the remote state untouched. `TransferEngine` then restarts the item from zero in the same run, without using up an attempt. The same applies when the source refuses `openRead` at an offset with `unsupported`. A backend also refuses it, without any request, for a partial file whose length does not prove its content (SFTP, section 4.3).
- Server text is attached only as the `message` or `detail` payload and is treated as untrusted (architecture section 4.5).

## 3. SSH transport (`SSHTransport`)

### 3.1 Scope

`SSHTransport` gives the SFTP and SCP backends byte channels to a server: the `sftp` subsystem or one exec command. It spawns and supervises `/usr/bin/ssh`; it implements no SSH cryptography. On macOS 27.2.1 the system client is `OpenSSH_10.5p1, LibreSSL 3.3.6` (research/ssh.md section 7). The module is written against this interface so that a library implementation can replace the subprocess one (architecture section 11). Every value it uses comes from the `ConnectionSpec` of section 2.1 and is validated again before use ([security.md](security.md) section 4.5):

```swift
public protocol SSHChannelProvider: Sendable {
    func connect(_ spec: ConnectionSpec, prompts: any SSHPromptHandler) async throws
    func openSubsystem(_ name: String) async throws -> any SSHChannel      // "sftp"
    func openExec(_ command: [UInt8]) async throws -> any SSHChannel      // bytes: a path need not be UTF-8
    func terminalInvocation() async throws -> [String]                     // argv for TerminalUI
    func disconnect() async
}
public protocol SSHChannel: Sendable {      // stdin, stdout and stderr of one channel
    func write(_ data: Data) async throws
    func read(upTo count: Int) async throws -> Data?
    func readError() async -> Data
    func close() async -> Int32            // remote exit status, or 255 for a transport failure
}
```

### 3.2 Processes, files and environment

- **Runtime directory**: the mode 0700 directory with a random name inside the per-user temporary directory, defined in [security.md](security.md) section 5.6. It holds one ControlPath socket per connection and one askpass socket per connection attempt. File names in it are at most 16 characters. A Unix socket path is limited to 104 bytes on macOS, and `ssh` appends a temporary suffix while creating the control socket, so the engine refuses to start SSH connections if a ControlPath would exceed 86 bytes (spike S1: 86 works, 87 fails). Before the engine removes a stale runtime directory from an earlier run, it asks every control socket in it to exit (`ssh -F /dev/null -S <path> -O exit -- x`). This is needed although the master normally ends with the engine: it lives on while another channel is open (see "Lifetime of the master" below).
- **Generated configuration file**: `ssh` is always started with `-F <file>`, a mode 0600 file that the engine writes to the runtime directory for each connection. Options on the command line do not reach the `ssh` that `ProxyJump` starts, but the `-F` file does (spike S1). The first value of an option wins, so the file holds, in this order:
  1. the forced options: `ControlMaster no`, `ControlPath none`, `ControlPersist no`, `BatchMode no`, `ClearAllForwardings yes`, `PermitLocalCommand no`, `ForkAfterAuthentication no`, `LogLevel INFO`, `ConnectTimeout 20`, `NumberOfPasswordPrompts 3`, `ServerAliveInterval 30`, `ServerAliveCountMax 3`, `UserKnownHostsFile <app-owned file> ~/.ssh/known_hosts`, `StrictHostKeyChecking ask`, `FingerprintHash sha256`, `UpdateHostKeys no`, `HashKnownHosts no`, `ForwardAgent no`, `ForwardX11 no`, `GlobalKnownHostsFile /etc/ssh/ssh_known_hosts`, `KnownHostsCommand none`, `VerifyHostKeyDNS no`, `NoHostAuthenticationForLocalhost no`, `CheckHostIP no` and, on macOS only, `NoHostAuthenticationForProxyCommand no`. The scratch file of Connect Once, if there is one, comes first in `UserKnownHostsFile`;
  2. `Include` of `~/.ssh/config`, unless "Use ~/.ssh/config for this host" is off;
  3. `Include` of `/etc/ssh/ssh_config`, because `-F` makes `ssh` skip it.

  The file names the home directory with its absolute path, never `~`, because `ssh` takes `~` from the password database and not from `HOME`. Glob characters in the path of the first `Include` are escaped. The file is written to a temporary name and renamed, so `ssh` never reads a partial one.

  `ControlMaster no` and `ControlPath none` keep the jump hop from using a master of the user's; the engine gives its own master and socket on the command line. `LogLevel INFO` is forced because `QUIET` in the user's file removes the error texts of section 3.6, and `ForkAfterAuthentication no` because the master would otherwise leave the engine's supervision.
- **Validation**: a host, port, user, jump host or path that `ssh` could misread is rejected with `nameInvalid`: a leading `-`, white space or control characters in names, shell characters in a user name, and a path that is not absolute (`~/` is expanded first), contains a control character or contains `${`. The jump host is one hop, its user name is limited to letters, digits and `._+@-`, and `none` is rejected because `-J none` means no jump host. The runtime directory may contain only letters, digits and `/._+-`, because `ssh` passes the `-F` path to the jump host's `ssh` through an unquoted shell command.
- **Paths as option values**, in the generated file and after `-o` alike: `%` is written as `%%`, and a path with any character other than letters, digits and `/._+@%-` is put in double quotes with every `\` and `"` escaped, because `ssh` treats a backslash as an escape there.
- **One ControlMaster per `ConnectionID`**, a child of the engine, started as:

```
/usr/bin/ssh -M -T -S <ControlPath> -F <generated file>
    -o RemoteCommand=none -o StdinNull=no
    [-p <port>] [-l <user>] [-J <jump host>] [-o IdentityAgent=<socket>]
    [authentication options, section 3.4]  -s -- <host> sftp
```

  For a connection of type SCP, and for a server without SFTP (section 4.2), the last line ends in `-o SessionType=default -- <host> cat` instead. `-T`, `RemoteCommand=none`, `StdinNull=no` and `SessionType=default` are there for the same reasons as on a channel ("Channels" below).

  The forced options in the file override `~/.ssh/config`. The host-key and agent options among them are those [security.md](security.md) sections 6.1 and 8 require; that document owns their values. `-p` and `-l` are given only when the connection has an explicit value. Behind a jump host or a `ProxyCommand` the master also gets `-o ConnectTimeout=86400`: `ssh` would otherwise count the time that the user takes to answer a question of the jump host's `ssh`. The engine's own time limit for a login does not count open questions.
- **Lifetime of the master**: it is not started with `-N`. `ssh -M -N` outlives an engine that exits or is killed, on macOS and on Linux. The master carries one channel, `sftp` or `cat`, whose standard input is a pipe that only the engine holds; the engine sends nothing on it and discards its output. When the engine dies, the pipe closes and the master ends; in spike S8 within 15 ms, also after `SIGKILL`. Two limits:
  - The master stays while any other channel is open. An exec channel whose remote command ignores end of input keeps it alive until that command ends: with `sleep 20`, master and channel were still there after 12 s and gone at 25 s. An open terminal is such a channel too (not tested). The engine therefore needs a kill path for exec channels: `close()` closes standard input, and a channel that has not ended after 500 ms gets `SIGTERM` and then `SIGKILL`, as in section 2.4. After a killed engine only the next start helps, with `ssh -O exit` as above.
  - The idle channel counts against the server's `MaxSessions` (section 3.5).
- **Starting children**: every `ssh` is started with `posix_spawn` behind `SSHChannelProvider`, on macOS and on Linux: an empty signal mask, default signal handlers, only descriptors 0 to 2, a session of its own (and so a process group that no process of another session can join), and `waitpid` on a thread of its own. When a child ends, what is left of its group is killed before the child is reaped; nothing is signalled after that. No child may inherit the master's pipe, or the master does not see the engine die. Foundation `Process` cannot do this on Linux: `ssh -M` closes the socket by which `Process` learns that a child has ended, so the end of every other child goes unreported until the master ends, and children start with `SIGTERM` blocked. On macOS `Process` has neither defect (spike S8).
- **Channels**: each session is a mux client, `ssh -T -S <ControlPath> -F <generated file> -o ControlMaster=no -o RemoteCommand=none -o StdinNull=no -o ProxyCommand=/usr/bin/false -s -- <host> sftp` for SFTP or the same with `-o SessionType=default -- <host> <command>` instead of `-s -- <host> sftp` for an exec channel, with pipes on standard input, output and error. `--` stands before the host in every invocation. Without it `ssh` also reads options that follow the host (`ssh h -oPort=99` uses port 99); with it, it does not. A command that begins with `-` is rejected as well. `RemoteCommand=none` stops a `RemoteCommand` in the user's configuration from conflicting with ours; `-T`, `StdinNull=no` and `SessionType=default` do the same for `RequestTTY`, `StdinNull` and `SessionType`, which would corrupt or close the channel. `ProxyCommand=/usr/bin/false` stops a mux client from logging in by itself when the master has gone or refuses the session, which `ssh` otherwise does (both confirmed by spike S1).
- **Environment of every `ssh` process**: constructed, not inherited, exactly as [security.md](security.md) section 5.6 lists it: `HOME`, `USER`, `LOGNAME`, `PATH=/usr/bin:/bin`, `LC_ALL=C`, `SSH_AUTH_SOCK` (left out when it is empty), `SSH_ASKPASS=<path to cfm-askpass in the app bundle>`, `SSH_ASKPASS_REQUIRE=force`, `CFM_ASKPASS_SOCKET=<askpass socket path>` and `CFM_ASKPASS_TOKEN=<random token>`. The app reads its own `SSH_AUTH_SOCK` and sends it in the `hello` message that opens the XPC session (architecture section 5), so that the engine does not depend on how it is hosted. No controlling terminal is attached. `SSH_ASKPASS_REQUIRE=force` is documented in `man ssh` as sending every prompt to the helper; it works without `DISPLAY` (spike S1).
- **Readiness**: `ssh` creates the ControlPath socket only after authentication succeeds (spike S1). The engine polls for the socket every 50 ms and then confirms with `ssh -F /dev/null -S <ControlPath> -O check -- x` (exit status 0). The host is a placeholder, because a control path without tokens does not depend on it.
- **Cancel**: the engine closes the attempt's askpass socket, then signals the process group of `ssh`, and returns only when no `ssh` of the attempt is left, the one for `-O check` included. A signal to `ssh` alone leaves the jump host's `ssh` and its askpass running. On `SIGTERM` an established master that carries a channel ends with exit status 255 (spike S8), so after our own signal 255 is not an error.

### 3.3 Connection and authentication sequence

```mermaid
sequenceDiagram
  participant E as Engine (SSHTransport)
  participant M as ssh ControlMaster
  participant K as cfm-askpass
  participant A as App
  participant S as Server
  E->>M: spawn ssh -M -T -S path -s -- host sftp (environment of 3.2)
  M->>S: TCP connect, key exchange
  S-->>M: host key
  alt host key unknown
    M->>K: exec, prompt "Are you sure you want to continue connecting ..."
    K->>E: frame {token, prompt, hint} on the askpass socket
    E->>A: confirmHostKey(fingerprint, unknown)
    A-->>E: accept or reject
    E-->>K: {answer: approved fingerprint} or {answer: "no"}
    K-->>M: prints the answer, exit 0
  end
  M->>S: authentication (agent, key file, password, keyboard-interactive)
  opt ssh needs a secret
    M->>K: exec, prompt "user@host's password:" or "Enter passphrase for key ..."
    K->>E: frame {token, prompt, hint}
    E->>A: needCredential(kind, fileSystem, prompt)
    A-->>E: secret from the Keychain or from a sheet
    E-->>K: {answer: secret}
    K-->>M: prints the secret, exit 0
  end
  S-->>M: authentication success
  M->>S: open the master's own idle channel
  M-->>E: ControlPath socket appears
  E->>M: ssh -S path -O check (exit 0)
  E->>M: spawn mux client: ssh -S path -s -- host sftp
  M->>S: open channel, request subsystem sftp
  Note over E,S: SFTP packets flow over the mux client's standard input and output
```

Askpass mechanics:

- `ssh` runs `cfm-askpass "<prompt text>"` and may set `SSH_ASKPASS_PROMPT`. Spike S1 saw it set only for `ControlMaster=ask` (`confirm`); the host-key question comes **without** a hint and is recognised by its text. The value `none` for a notice, for example "touch your security key", is **unverified**. `cfm-askpass` connects to `CFM_ASKPASS_SOCKET`, sends one frame and waits for one frame. A frame is a 4-byte big-endian length followed by that many bytes. The request (at most 8 KiB) is token, prompt and, if there is one, hint, separated by NUL. The reply (at most 4 KiB) is the answer; to refuse, the engine closes the socket without a reply. It is not JSON, because a prompt need not be UTF-8 and because encoding would leave copies of the secret in memory. `cfm-askpass` prints the answer and a newline to standard output and exits 0; without a reply, or if a variable or the socket is missing, or if the request would be too long, it exits 1. It treats the hint `none` like any other: the engine does not reply to a notice, and `cfm-askpass` waits until `ssh` terminates it **(unverified**; needs a hardware key). The engine's question is cancelled when `cfm-askpass` ends.
- The engine validates the request (token, process group of this attempt's `ssh`, peer code signature, connection in its authentication phase) and classifies the prompt by the exact, anchored forms of [security.md](security.md) sections 5.6 and 5.7. This document fixes only what each class turns into:

| Prompt class (security.md section 5.7) | Engine request to the app | Text written back to `ssh` |
|---|---|---|
| Password | `needCredential(password)` | the password |
| Key passphrase | `needCredential(keyPassphrase)` | the passphrase |
| Host-key confirmation | `confirmHostKey(fingerprint, unknown)`, fingerprint parsed from the prompt | the fingerprint text the user approved, which `ssh` accepts only if it matches the offered key, or `no` ([security.md](security.md) section 6.2) |
| Notice (hint `none`) | the event `connectionNotice` carrying the text (architecture section 5), which needs no reply; the app shows it as connection status text, for example "Touch your security key" | nothing |
| Anything else (keyboard-interactive, one-time codes, the PIN of a security key) | `needCredential(oneTimeCode)` with the server's text as prompt | the user's answer |

- A changed host key produces no prompt: with `StrictHostKeyChecking=ask`, `ssh` prints a warning and exits with 255 (spike S1). The engine recognises this on standard error (section 3.6), extracts the offered fingerprint, sends `confirmHostKey(fingerprint, changed)` and fails with `hostKeyRejected` unless the user replaces the key; after a replacement it starts a new attempt within the same `connect`. What the user may then choose, and how an accepted key is recorded, is specified in [security.md](security.md) section 6.
- `ssh` asks up to three times in one attempt for a password, for the passphrase of a key and in a keyboard-interactive login, one-time codes included (`NumberOfPasswordPrompts`, which a user's config cannot change). Each prompt is a new `needCredential`; a second request in the same attempt tells the app that the first answer was rejected ([security.md](security.md) section 5.5). When the user refuses a password, `ssh` also asks again, so the engine remembers the refusal and stops `ssh`.
- After a wrong fingerprint `ssh` asks `Please type 'yes', 'no' or the fingerprint: `; the engine always answers `no`.
- Prompts name the resolved host (or its `HostKeyAlias`), never the alias or the port. The engine gets the expected user, host and key paths from `ssh -G` with the arguments of the master (`SSHInvocation.resolve(_:)`; a `Match` in the user's config can depend on them), and runs it again for every jump host that the output names (`resolve(jumpHost:)`), until none is new ([security.md](security.md) section 5.7). A jump host that cannot be resolved is left out, so no stored password is used. Each `ssh -G` may take 20 s.

### 3.4 Authentication methods, agents and configuration

| Editor choice | Options passed to `ssh` |
|---|---|
| Agent (default) | None. `ssh` uses the agent, the identities and the order from `~/.ssh/config` and its own defaults, then keyboard-interactive, then password. |
| SSH Key | `-o IdentityFile=<path> -o IdentitiesOnly=yes -o PubkeyAuthentication=yes -o PreferredAuthentications=publickey,keyboard-interactive,password` (the last two override a user's config that turns keys off). An `IdentityFile` in the user's config is offered as well, because the option adds to the list (spike S1). |
| Password, Ask Each Time | `-o PubkeyAuthentication=no -o PreferredAuthentications=keyboard-interactive,password -o PasswordAuthentication=yes -o KbdInteractiveAuthentication=yes` (the last two override a user's config that turns them off; confirmed with `ssh -G` in `Unit_SSH_Arguments`) |

- **Agent socket**: `ssh` uses `IdentityAgent` from `~/.ssh/config` if present, otherwise `SSH_AUTH_SOCK`. The per-connection "Agent socket" option adds `-o IdentityAgent=<path>`, which overrides both. The 1Password agent listens at `~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock`; Secretive listens inside `~/Library/Containers/com.maxgoedjen.Secretive.SecretAgent` (exact socket file name **unverified**). Both paths are inside another team's container. The engine could connect to the 1Password socket and list its keys (spike S2); signing with it, and Secretive as a whole, are **unverified**. `ssh` reports an unreachable agent only as `Permission denied`, so with the choice Agent the engine tries `connect()` on the socket that `ssh` will use, by the output of `ssh -G`, before it starts `ssh` (`SSHAgentSocket`). An agent that the connection names itself and that does not answer ends the attempt at once with `other(domain: "ssh-agent", code: <errno>, …)`. Any other agent can be a leftover that `ssh` does without, so the login goes on; if it ends with `authenticationFailed`, the reason begins with "The SSH agent cannot be reached", and the error stays one that stops reconnection. The check ends with the time limit of the login and when the attempt is cancelled. The agent of a jump host is not checked.
- **`~/.ssh/config`** is honoured because `ssh` reads it: `Host` aliases, `Include`, `Match`, `ProxyJump`, `ProxyCommand`, `IdentityFile`, `CertificateFile`, FIDO keys and certificates all work without code of ours. Whether FIDO keys work on Apple's build without an extra provider library is **unverified** (research/ssh.md section 7).
- **`listSSHConfigHosts`** (architecture section 5) is answered by the `ssh_config` discovery in `SSHTransport`. It reads `~/.ssh/config` and the files it names with `Include` (relative paths are taken from `~/.ssh`, globs are expanded, quotes and backslashes are read as `ssh` reads them, nesting is followed to a depth of 16), and returns the `Host` patterns that contain no `*`, `?` or `!`, each once, in file order, with nothing else: no host names, users, ports or key paths. The connection editor needs only the alias, because `ssh` itself resolves everything else when the alias is used as `host`. A missing or unreadable file gives an empty list. `Match` blocks are skipped, and so is an `Include` inside one. `%` tokens and `${VAR}` in an `Include` path are not expanded, although `ssh` expands them, so aliases in such files are not listed; typing the alias still works. The discovery executes nothing (`Match exec` is never run).
- **PuTTY PPK keys** are not supported; OpenSSH does not read them.

### 3.5 Pooling and failure handling

All sessions of a connection share the one ControlMaster, so additional sessions do not authenticate again. The terminal ([ADR 0011](adr/0011-terminal-swiftterm-over-system-ssh.md)) is one more mux client, started by the app with the argument list from `terminalInvocation()`: `/usr/bin/ssh -tt -F <generated file> -o ControlPath=<path> -o ControlMaster=no -o ProxyCommand=/usr/bin/false -o BatchMode=yes -o StrictHostKeyChecking=yes -o ForwardAgent=no -o RemoteCommand=none -o StdinNull=no -o SessionType=default [-p <port>] [-l <user>] -- <host>`. The last three keep a user's config from taking the place of the shell. The app adds one argument, the command that starts the login shell in the folder of the pane ([ui.md](ui.md) section 9.7). `openTerminalInfo` answers only while the connection stands and never connects. `ProxyCommand=/usr/bin/false` makes the terminal fail, instead of authenticating on its own, when the ControlMaster has gone or refuses the session; `BatchMode=yes` and `StrictHostKeyChecking=yes` are a second barrier and do not suffice alone ([security.md](security.md) section 8). The OpenSSH server default `MaxSessions` is 10 (research/ssh.md section 10), of which the master's idle channel takes one; a refused channel triggers rule 6 of section 2.3. When the ControlMaster exits, every channel fails with `connectionLost` and the pool runs the reconnection sequence: it starts a new ControlMaster, whose prompts go to the app again. Sleep and wake need no special code: keep-alives fail after wake and the same sequence runs.

### 3.6 Errors

The ControlMaster and mux clients exit with status 255 on a transport failure; otherwise a mux client's status is the remote command's. The engine classifies the last two lines of standard error, not counting the lines of a proxy that ended and warnings about known hosts, because earlier text can be a banner of the server. The last line that a row knows decides. The strings marked S1 were recorded on macOS 27.2.1 (`OpenSSH_10.5p1`); the others are from memory. A `\r` at the end of a line is removed first. The exit status is 255 for every failure, so only the text and the prompts seen tell them apart.

| Standard error contains | `VFSError` |
|---|---|
| on the master: `Permission denied (` (S1), `Too many authentication failures` (SFTPGo writes `too`) | `authenticationFailed(reason:)` |
| on the master: `Host key verification failed`, `REMOTE HOST IDENTIFICATION HAS CHANGED`, `REVOKED HOST KEY DETECTED` (S1) | `hostKeyRejected` |
| on the master: `Connection timed out`, `Operation timed out` (S1), `Connection timed out during banner exchange` (S1) | `timedOut` |
| `Connection reset`, `Connection closed by`, `Broken pipe`, `Timeout, server … not responding` (S1), `closed by remote host` (S1) | `connectionLost` |
| on the master: `stdio forwarding failed` or `Connection closed by UNKNOWN port 65535` (S1) | the jump host failed: classify the line before it; without one, `connectionLost` |
| on a mux client: `Connection closed by UNKNOWN port 65535` (from `ProxyCommand=/usr/bin/false`) | `connectionLost`, or `serverBusy` when `Session open refused by peer` came before it |
| on the master: `Could not resolve hostname` (S1) | `hostNotFound(<host>)` |
| on the master: `Connection refused` (S1) | `connectionRefused` |
| on the master: `Network is unreachable`, `No route to host` | `other(domain: "network", code: ENETUNREACH or EHOSTUNREACH, …)` |
| `Session open refused by peer` (S1) | `serverBusy`, and rule 6 of section 2.3 |
| nothing; the engine could not connect to the agent that the connection names (section 3.4) | `other(domain: "ssh-agent", code: <errno>, …)` |
| askpass refused by the user | `cancelled`; for a host key `hostKeyRejected` |
| anything else | `other(domain: "ssh", code: 255, message: last line)` |

A mux client never logs in, so on a channel a line about logging in comes from the remote command and maps to `other(domain: "ssh", code: 255, …)`. Status 255 without any text, while the master lives, is the status of the remote command and no error.

When the master is lost, its mux clients end with 255 and mostly without any text; the reason is on the master's standard error only, so the engine reads it there. `Failed to add the host to the list of known hosts` is a warning, not a failure ([security.md](security.md) section 6.1).

### 3.7 Options the connection editor exposes (SFTP and SCP)

| Name | Type | Default |
|---|---|---|
| `ssh.authentication` | enum `agent`, `key`, `password`, `askEachTime` (SCP has no `askEachTime`) | `agent` |
| `ssh.privateKeyPath` | file path, required when `key`: connecting without one fails with `nameInvalid("privateKeyPath")` | none |
| `ssh.useUserConfig` ("Use ~/.ssh/config for this host"; off leaves it out of the generated file, section 3.2) | Bool | true |
| `ssh.agentSocketPath` | file path | empty (use `IdentityAgent` or `SSH_AUTH_SOCK`) |
| `ssh.jumpHost` | String, `[user@]host[:port]`, one hop; an IPv6 address in square brackets; no `:` in the user name | empty (no `-J`) |
| `ssh.fallBackToSCP` (SFTP only) | Bool | true |

### 3.8 Out of scope

PuTTY PPK keys; SOCKS5 or HTTP CONNECT fields in the editor; port forwarding; agent forwarding controls; choosing ciphers or key exchange algorithms in the editor (use `~/.ssh/config`); a library SSH implementation (documented fallback only, [ADR 0005](adr/0005-ssh-system-openssh-own-sftp-codec.md)).

## 4. SFTP (`SFTPBackend`)

### 4.1 Scope

Our own implementation of SFTP protocol version 3 (the version OpenSSH speaks), with pipelined reads and writes and these OpenSSH extensions when the server offers them: `posix-rename@openssh.com`, `statvfs@openssh.com`, `fsync@openssh.com`, `hardlink@openssh.com`, `limits@openssh.com` and `copy-data`. It runs over one `SSHChannel` opened with `openSubsystem("sftp")`.

### 4.2 Session establishment

1. Open the subsystem channel. The master itself carries an `sftp` channel (section 3.2), and on a server without SFTP the server refuses it and the master ends: measured as status 255 with `subsystem request failed on channel 1` from OpenSSH and status 127 with `sftp-server: not found` from Dropbear (`M7-T10`). When that happens is a race. `ssh` creates the control socket before it asks for the channel, so the login ends when `ssh -O check` answers, and the refusal comes a few round trips later: on a nearby server `connect` fails with `other(domain: "ssh")`, with a round trip of 200 ms `connect` succeeds and the master ends afterwards (`Fault_SCP_Fallback`). So the engine opens the first session right after the login, and the server has no SFTP when either `connect` fails with `other(domain: "ssh")`, or that session fails with `unsupported(operation: "sftp subsystem")`, or the master ends within 2 s of the session's failure without a failure that section 3.6 names. The session's own error is not enough, because what it says of a master that ends meanwhile varies (`connectionLost` among it); a master that ends with a failure of section 3.6, such as a lost network, gives that failure and no second login. Any `other(domain: "ssh")` counts: one before the login asks nothing, and the second attempt then fails the same way. A session that opens is the pool's first session.

   A server without SFTP gets a second master, with `cat`, which logs in a second time (**Ask Each Time** becomes a password login there, with the same `ssh` arguments, because a connection of type SCP cannot have it). The engine opens the subsystem channel on it. If the output of that channel ends before the server's `VERSION` packet, the server has no SFTP (both test servers: the channel ends, and the master stays). The channel's own check takes the place of `ssh -O check`: its `read` throws, instead of reporting the end, when the connection was lost, when the server refused another session (`serverBusy`) and when its `ssh` ended with status 255 and text. A write that fails before `VERSION` decides nothing, because a server without SFTP closes its input first. The text `subsystem request failed` cannot be used: it never appears through a ControlMaster, and Dropbear accepts the request and then fails to start the program (spike S12). Then, when `ssh.fallBackToSCP` is true, the engine runs the probe of section 5.2 on the master with `cat`, and the connection's sessions are those of legacy SCP (section 5); the session of that probe is the pool's first, and every later one probes again. Otherwise, or when the probe fails, the connection fails with `unsupported(operation: "sftp subsystem")` or the error of the probe. A server that answers `VERSION` after all is served over the master with `cat`.

   Only a fallback whose probe passed is remembered, per connection, for the life of the engine: the next connection, a reconnection included, starts its master with `cat` and logs in once. A change to the protocol, host, port, user or options of the connection forgets it, and with `ssh.fallBackToSCP` false it is not used, so the connection fails with `unsupported` again. `Integration_SCP_Fallback` checks this against `sshd-nosftp` and `dropbear`: two password questions for the first connection, one for the next.
2. Send `SSH_FXP_INIT` with version 3. Read `SSH_FXP_VERSION`; record the extension names and versions it lists. A version other than 3 is a `protocolViolation`.
3. If `limits@openssh.com` is offered, request it and record the maximum read length, write length and open handles. Any `STATUS` reply means that there are no limits; a reply of another type or a malformed one is a `protocolViolation`. A length of 0 means that none is stated, and gives 32 KiB.
4. Send `SSH_FXP_REALPATH "."` to learn the home folder, used when `initialPath` is nil. It is kept as bytes. The reply must hold exactly one name that is not empty, otherwise it is a `protocolViolation`.
5. Send `SSH_FXP_REALPATH` for the path `/\`. A server that answers `/` takes a backslash for a slash (SFTPGo); `makeName` and every operation then refuse a name with a backslash with `nameInvalid`, before anything is sent, because `a\b` would be the file `b` in the folder `a`. Any other name and any `STATUS` mean that it does not. A reply of another type is a `protocolViolation`. The question changes nothing on the server and costs one round trip for each session. Tried on OpenSSH, with and without a chroot, and SFTPGo 2.8.0.

Packet framing: a 4-byte big-endian length, a 1-byte type, a 4-byte request id, then the type-specific fields. A packet longer than 256 KiB plus 1 KiB is a `protocolViolation`. The length must be at least 1. An unknown packet type, a string or count that does not fit in the packet, an unknown attribute flag, and bytes after the last field are also a `protocolViolation`, after which the stream is not read further. A `STATUS` reply may end after the code or after the message; both are accepted.

Pipelining: the session keeps at most 64 requests or 8 MiB of payload outstanding, whichever is reached first. The request size for `READ` and `WRITE` is the length from `limits@openssh.com` capped at 256 KiB (OpenSSH gives 261,120 bytes, not 262,144; the contract has no way yet to ask the engine for a chunk of that size, so a chunk of 256 KiB is split into 261,120 and 1,024 bytes), or 32 KiB when the extension is absent. A `READ` that returns fewer bytes than requested is followed at once by a request for the remainder, until the chunk is full or the server answers `EOF`. A `DATA` reply that is empty or longer than requested is a `protocolViolation`. Replies are matched by request id and may arrive in any order.

Each open file has the same bound for itself. A source keeps at most 64 chunks or 8 MiB, counting both what has no reply and what has arrived but was not read by the engine yet; a sink has at most as much without a reply. `WRITE`s are sent in the order of their offsets; `READ`s can go out in any order, and the source gives the bytes in the order of the file. The size from `FSTAT` only decides how far to read ahead: the last chunk asks for exactly what is left, and beyond the size there is one `READ` of full length at a time, sent with the others. The `EOF` of the server ends the file, so a file that has grown or shrunk since `FSTAT`, or whose size the server does not state, is read to its real end. An error is given out after the bytes before it, and again by every later read. A cancelled read ends the source: only `close` is left.

Requests enter the window in the order of the calls. A request can also be started without waiting for its reply: it stays in the window until its reply comes, also when the caller is cancelled. Started requests that were not given to the channel yet can be withdrawn in one step: they are never sent and end with `cancelled`, so what was sent of a row of `WRITE`s has no gap. Cancelling one request leaves the session usable, and its caller gets `cancelled` at once. A request that was not yet sent is dropped. One that was sent leaves the window, and its late reply is discarded; a handle in the late reply to an `OPEN` or `OPENDIR` is closed by the session. While 64 or more replies are still to be discarded, no new request is sent. A full window can be cancelled on top of 63 of them, so at most 127 discarded replies are due, for which the server may still send just under 24 MiB; none of it is buffered. Request ids wrap around and skip those in use.

### 4.3 Operation mapping

| `FileSystem` operation | Wire operations |
|---|---|
| `list` | `OPENDIR`, then `READDIR` repeatedly (two outstanding) until status `EOF`, then `CLOSE`, which is also sent, once, after an error, a cancellation and when the reader stops half-way. Replies are taken in the order of the requests, and the next `READDIR` is sent only when one was read, so a slow reader holds at most two. `.` and `..` are dropped and counted without a warning, because every server sends them; a name that is empty or holds `/` or a zero byte is dropped and counted as unsafe, and one warning per listing gives the number. Past 1,000,000 entries, dropped names and empty replies included, the listing ends with `protocolViolation`. If `OPENDIR` or a `READDIR` fails with `NO_SUCH_FILE` or `FAILURE`, `STAT` tells a file (`notADirectory`) from nothing; SFTPGo opens a file too and refuses only `READDIR`. Each reply with an entry left becomes one batch; attributes come from the reply, with no extra `STAT` per entry. For a symbolic link, `symlinkTarget` is filled lazily by `stat`. |
| `stat` | `STAT` when `followSymlinks`, else `LSTAT`; `READLINK` in addition when the entry is a symbolic link. Its reply must hold exactly one name, otherwise it is a `protocolViolation`. If the server refuses it, `symlinkTarget` is nil; `NO_SUCH_FILE` is `notFound`. When `STAT` fails with `FAILURE`, `LSTAT` follows: a link that cannot be followed is `notFound`, because SFTPGo says `FAILURE` of a loop of links, of which OpenSSH says `NO_SUCH_FILE`. |
| `openRead(offset:)` | `OPEN` (read), `FSTAT` for the size (a directory is `isADirectory`), pipelined `READ` from `offset`, `CLOSE`. `CLOSE` is sent once and its reply is not waited for, because it can tell nothing about a file that was only read. The handle is also closed when `FSTAT` fails, when opening is cancelled and when the source is released without `close`. |
| `openWrite` | `OPEN` with flags `WRITE|CREAT|EXCL` for `.create`, `WRITE|CREAT|TRUNC` for `.truncate`, `WRITE` for `.resume(at:)` (then `FSTAT` must show exactly the size `at`, otherwise `unsupported(operation: "resume")` and the file is untouched; the same when this `OPEN` is refused with `PERMISSION_DENIED`, because the partial file can have a read-only mode already). When a `.create` is cancelled while its `OPEN` is on the way, the file that the server still makes is closed and removed as soon as the reply comes. The engine keeps the name for the case that the reply is lost ([transfers.md](transfers.md) section 6.3). When `permissions` are asked for, `OPEN` carries 0600 for `.create` and `.truncate`, so that a new file is private until `finish`. Pipelined `WRITE` at explicit offsets. `finish`: wait for every acknowledgement, `fsync@openssh.com` if offered and `sftp.fsyncAfterUpload` is on, one `FSETSTAT` for `modified` and `permissions` if asked for, `CLOSE`; the status of each step counts, except that a refused `FSETSTAT` only makes `finish` throw `attributesNotSet` after `CLOSE`. `abort`: take back the `WRITE`s that were not sent, wait for the replies to the others, `CLOSE`; the partial file stays, so the write can be resumed. If the server has refused a `WRITE` while later ones were outstanding, those can have left a gap: after the last reply and before `CLOSE` the file is cut with `FSETSTAT` at the start of the first `WRITE` that failed, or removed if that is refused. `CLOSE` is always sent last and once. See below the table. |
| `createDirectory` | `MKDIR`. On status `FAILURE`, `LSTAT` the path: if it exists, `alreadyExists`. |
| `remove` | `REMOVE`. If it fails with `FAILURE` or `PERMISSION_DENIED`, `LSTAT`; if the path is a directory, `RMDIR`. After a `FAILURE` from `RMDIR`, `LSTAT`: a folder, or an item whose kind the server does not state, is `directoryNotEmpty`, anything else `notADirectory` (SFTPGo answers `FAILURE` for a file); if `LSTAT` fails, the first error stays. With `isDirectory` true only `RMDIR` is sent, and after `NO_SUCH_FILE` an `LSTAT` too, because OpenSSH says that of a file (`notADirectory`); with `isDirectory` false a directory is `isADirectory` and stays. A link is never followed. The root is refused without a request. |
| `rename(overwrite: true)` | `posix-rename@openssh.com` when offered. Otherwise `RENAME`; if that fails, `LSTAT` the target and the source. If both exist and neither is a directory, `RENAME` the target to a temporary name in its folder, `RENAME` the source to the target, `REMOVE` the old file (not atomic). If the second `RENAME` fails, the old file gets its name back and that error is thrown. These steps run to their end also when the caller is cancelled, and it waits for them. A directory as the target is `isADirectory`, a directory onto a file `notADirectory`. A `FAILURE` between two different folders is `unsupported`, because OpenSSH gives it when they are on different disks and nothing tells that from other reasons; the engine then copies, verifies and deletes ([transfers.md](transfers.md) section 6.5). |
| `rename(overwrite: false)` | `LSTAT` the target (`alreadyExists` if present; any refusal but `NO_SUCH_FILE` is thrown), then `RENAME`; a `FAILURE` between two different folders is `unsupported`, as above. With the same path twice, `rename` only sends `LSTAT`, whatever `overwrite` says. |
| `setAttributes` | `LSTAT`, then `SETSTAT` with permissions, modification and access time (both set to the new modification time). For a link it is `unsupported` and no `SETSTAT` is sent: OpenSSH and SFTPGo change the target instead, which is another file. So a copy into an existing destination folder that is a link to a folder gives `attributesDropped` and leaves the target's attributes. Owner and group are `unsupported`: they are read-only in v1 (architecture section 4.3). So is a date outside 1970 to 2106. Nothing is sent then. |
| `copyWithinFileSystem` | `copy-data` when offered: `OPEN` source, `OPEN` target with `WRITE|CREAT|EXCL` and no permissions (an existing target is `alreadyExists` and stays untouched), `copy-data` in pieces, `CLOSE` both; the status of the target's `CLOSE` counts. `FSTAT` on the source gives the size. Every request copies 64 MiB, and the last one goes to the end of the file. Progress is reported after each piece. The server answers a piece only when it is copied, so each has the 120 s of section 2.4. After a failure or a cancellation the target that this call made is closed and removed; a cancelled call waits at most 500 ms for that, because its session is closed next. A piece or `CLOSE` that fails with the generic `FAILURE` asks `statvfs` like a failed `WRITE` (section 4.5), so a full disk is `insufficientSpace`. Otherwise `unsupported`. |
| `checksum` | `unsupported` (OpenSSH offers no checksum extension). |
| `freeSpace` | `statvfs@openssh.com`: available blocks times fragment size, or the largest number if that overflows. |
| `trash` | `unsupported`. |
| `makeName` | Local: UTF-8 bytes of the NFC form, checked as in section 2.6. No wire operation. |
| `createSymlink` | `LSTAT` the path (`alreadyExists` if present), then `SSH_FXP_SYMLINK`. OpenSSH's server takes the two arguments in the order target path, then link path, the reverse of the protocol draft; the codec sends the OpenSSH order when the server's version string starts with `SSH-2.0-OpenSSH` or the server offers any `@openssh.com` extension, and the draft order otherwise (conformance check C42 of [testing.md](testing.md) section 4.2 confirms the OpenSSH order on `sshd-main` and `sshd-chroot`; SFTPGo 2.8.0 refuses the request in either order, which is `unsupported(operation: "createSymlink")`, so a copy skips the link; no server with the draft order was tried). |
| `removeMany` | `unsupported`; `bulkRemove` is false. The engine pipelines single `remove` calls instead. |
| `resumableWriteOffset` | `unsupported`. A partial file is an ordinary file whose size `stat` shows; the engine reads it from there. |

Partial files that prove nothing: the engine takes the length of a partial file as proof of its content. Where that does not hold, the path is kept in a record in the memory of the engine, one per connection id for the life of the engine process, across sessions, reconnections and disconnects (`SFTPGapRecord`, held by `SFTPLinks`), and `.resume(at:)` is refused with `unsupported(operation: "resume")` without a request, so the item starts from zero. A path is recorded:

- when a `WRITE` was refused and the file could be neither cut nor removed, or the connection was lost before that was acknowledged; the error is then that of the session (`connectionLost`, `timedOut`), not the refusal;
- when `fsync@openssh.com` or `CLOSE` was refused, because a server may report only there that a `WRITE` has failed; the reply to `CLOSE` is read after every upload, also after an abort, a failed write or a cancelled `finish`;
- when `abort` gave up after 500 ms, or a sink was released without an end, until the last reply has come; the clean-up then no longer changes the file.

A successful `.create` clears the entry; a successful `.truncate` clears it unless an earlier write is still being cleaned up. After a cancelled `write` or `finish` the clean-up goes on, so the caller calls `abort` before it uses the path again. If the engine process ends without order before the retry, the journal marks the partial file and the item starts from zero ([transfers.md](transfers.md) section 7.2, check 4). The sink also reports a gap that it knows of through `leavesGap`, so that the mark outlives an orderly quit. While replies are still missing after an abort it reports none: the mark would stay when they turn out to be good, and every pause on a slow uplink would throw the upload away. Until they have come, this record refuses the resume, so an upload that is resumed within that time still starts from zero, which is safe. An orderly quit in that time is not covered. It does harm only if a later `WRITE` was carried out and an earlier one was not. The `WRITE`s go down one stream in the order of the file, so a cut connection leaves the first part of the file, also with SFTPGo, whose library carries out `WRITE`s in parallel but finishes all that it has received before it closes the file (read in the source of `pkg/sftp`, `packet-manager.go` and `request-server.go`, on its master branch, not in the version of the container). What remains is a refused `WRITE` whose reply is lost, or a server that is killed. Also not covered: the refusal never reached us; a server that carries out writes in parallel loses the connection in the middle; a `REMOVE` or, for `.truncate`, late `WRITE`s of a sink that was given up, if the next `OPEN` uses another session. The engine uses `.create` for its temporary files.

`hardlink@openssh.com` is implemented in the codec, but no `FileSystem` operation uses it in v1 (architecture section 4.5).

### 4.4 Capabilities

See the matrix in section 10. `atomicRename`, `copyWithinFileSystem` and `freeSpace` depend on the extensions the server offered. They are answered from memory. `maxConcurrentOperations` is 8. It is only advertised: `SFTPFileSystem` holds back no call, because an open file would keep a place and could block the call that has to end it. The session actor below it bounds requests, not operations (section 4.2), and matches replies by request id.

`symlinks` is true for every server: it says that the file system has links. A server can still refuse to make one, as SFTPGo does; `createSymlink` is then `unsupported` for that call.

### 4.5 Errors

| SFTP status | `VFSError` |
|---|---|
| `NO_SUCH_FILE` (2) | `notFound` |
| `PERMISSION_DENIED` (3) | `permissionDenied` |
| `FAILURE` (4) | By context, as in section 4.3. For a failed `OPEN`, `LSTAT`: a directory is `isADirectory`, anything else is `alreadyExists` for `.create`; if it tells nothing, the first error stays. After `OP_UNSUPPORTED` for `OPEN`, which SFTPGo gives for a folder, `LSTAT` is asked too, for a directory only. For a failed `WRITE`: `statvfs` the path if offered; zero available space gives `insufficientSpace`. Otherwise `other(domain: "sftp", code: 4, message:)`. A refused `fsync@openssh.com` or `CLOSE` gives `other` and records the path (section 4.3). |
| `BAD_MESSAGE` (5) | `other(domain: "sftp", code: 5, message:)`. It is the server's answer to one request, and the session goes on. |
| Malformed packet, unknown reply type | `protocolViolation` |
| `NO_CONNECTION` (6), `CONNECTION_LOST` (7), channel end of file | `connectionLost` |
| `OP_UNSUPPORTED` (8) | `unsupported` |

A reply to no request (an unknown id, or a request not yet sent) and a second `VERSION` are a `protocolViolation`; only the reply to a cancelled request is discarded. An error thrown by the channel's `read` is passed on as it is and is not an end of file. The first failure of the session is final: every pending request fails once with that error, later ones get it too, and the channel is closed.

A `STATUS` in reply to the `REALPATH "."` of section 4.2 has no path of the user, so codes 2, 3 and 5 give `other(domain: "sftp", code:, message:)` there.

OpenSSH's server reports most errno values as plain `FAILURE` **(unverified**, from memory), which is why several rows probe with `LSTAT`. Checked with the `sftp-server` of macOS (`M3-T16`); the `BAD_MESSAGE` answers also with `sshd-main` and `sshd-chroot` (`M3-T17`): `OPENDIR` of a file gives `NO_SUCH_FILE`; a name that is too long, a `RENAME` of a folder into itself and `READLINK` of a non-link give `BAD_MESSAGE`, and the session goes on.

### 4.6 Names, timestamps, quirks

- Names are bytes; display decoding is UTF-8. The `longname` field of directory replies is ignored. Owner and group are shown as numeric ids.
- Timestamps are whole seconds since the epoch in UTC: precision `.second`, `zoneKnown` true. The protocol holds 1970 to 2106: an upload whose `WriteOptions.modified` is outside keeps the time that the server gives it. `finish` then throws `attributesNotSet`, which the transfer engine turns into a warning.
- SFTP version 3 `RENAME` on OpenSSH refuses to replace an existing target; other servers may replace it. The `LSTAT` in the non-overwriting path makes the behaviour uniform.
- Servers without `limits@openssh.com` get 32 KiB requests, which every server accepts.
- The SSH channel window is managed by `ssh`, not by us. With 80 ms of latency it is probably what limits one channel: spike S4 reached 20 to 22 MB/s, and so did `/usr/bin/sftp`. With 300 ms of latency one channel moved 6.2 MB/s up and 6.1 MB/s down (`M3-T15`), which fits a window of about 2 MiB per round trip (not traced); one request at a time moved 0.8 MB/s.
- Rekeying during long transfers is handled inside `ssh`. In spike S4, 12 transfers of 1 GiB with `RekeyLimit 1M` all kept their checksum.
- SFTPGo 2.7.6 (spike S4) and 2.8.0 (`Integration_SFTP_Session`) offer only `statvfs@openssh.com` (version 2) of the extensions that we support: no `limits@openssh.com`, `hardlink@openssh.com`, `copy-data`, `posix-rename@openssh.com` or `fsync@openssh.com`. Both refuse `SYMLINK`, in either argument order.
- An extension counts as supported only if the server offers it with our name and our version: "2" for `statvfs@openssh.com`, "1" for the others. Any other offer is ignored.

### 4.7 Options the connection editor exposes

The SSH options of section 3.7, plus:

| Name | Type | Default |
|---|---|---|
| `sftp.fsyncAfterUpload` | Bool | false |

### 4.8 Out of scope

SFTP versions 4 to 6; non-UTF-8 display encodings; creating hard links; checksums; server-side name resolution of owner ids.

## 5. Legacy SCP (`SCPBackend`)

### 5.1 Scope

Since OpenSSH 9.0, `scp` itself uses the SFTP protocol, so a connection of type SCP to a server with an SFTP subsystem would gain nothing from the old protocol. Legacy SCP mode exists only for servers without an SFTP subsystem (embedded devices, BusyBox systems, Dropbear without `sftp-server`). It is selected when `protocol` is `scp`, or automatically when an `sftp` connection finds no subsystem and `ssh.fallBackToSCP` is true. In this mode `Capabilities.limited` is true and the UI shows the "limited" badge.

File bytes travel with the old `scp` (rcp) protocol over an exec channel; everything else is done with shell commands whose output is parsed.

### 5.2 Session establishment

After the ControlMaster is up (section 3.3) the backend runs one probe command on an exec channel. Every new session probes again, because the engine cannot tell whether the server changed in between. The command goes to `ssh` as its bytes, one argument, so a path that is not UTF-8 reaches the server unchanged (`Integration_SSH_Auth`):

```
sh -c 'LC_ALL=C; export LC_ALL; TZ=UTC0; export TZ; echo CFM-PROBE-1; printf "%s\n" 'CFM \ \\ ! \! '\'' \'\'' quoting'; command -v scp;
  ls -lan --time-style=+%s --quoting-style=c -- / >/dev/null 2>&1; echo gnu=$?;
  ls -lan -B -D %s -- / >/dev/null 2>&1; echo bsd=$?;
  ls -lan --full-time -- / >/dev/null 2>&1; echo busybox=$?;
  df -Pk -- / >/dev/null 2>&1; echo df=$?; pwd'
```

- If the output does not contain the line `CFM-PROBE-1` and then the fixed string with its backslash and `!` unchanged, the server has no usable POSIX shell: fail with `unsupported(operation: "POSIX shell")`. The fixed string is `CFM \ \\ ! \! ' \' quoting` (`ShellCommand.probeString`), shown in the script above before the second quoting layer. `Unit_SCP_Quoting` checks it under sh, bash, dash, zsh and tcsh, and under fish where it is installed. Probe output of more than 64 KiB, a missing or malformed status line, and a home folder that is empty, relative or has an unusable component fail with `protocolViolation`.
- If `command -v scp` printed nothing, fail with `unsupported(operation: "scp on server")`.
- The first of `gnu`, `bsd` and `busybox` that is 0 selects the listing variant of section 5.5. The order matters: GNU `ls` accepts `-D` with another meaning. If none is 0, the plain variant is used. `df=0` enables `freeSpace`. The `pwd` line is the home folder.

Every later command is sent as `sh -c '<script>'`, where the script starts with `LC_ALL=C; export LC_ALL; TZ=UTC0; export TZ;`. With `TZ` set, every listed time is in UTC.

**Quoting rules** (corrected by spike S12: one rule for both layers let a hostile name run a command when the login shell was fish):

- *Inner layer*, read by `sh`: every path is written inside single quotes with each `'` replaced by `'\''`.
- *Outer layer*, read by the user's login shell: the whole script is written inside single quotes, with each of the characters `'`, `\` and `!` closed out of the quotes and written with a backslash: `'\''`, `'\\'`, `'\!'`.
- `--` is given once, before the first operand (`chmod -- 600 <path>`, not `chmod 600 -- <path>`), and never inside `[ ]`. Paths are always absolute.
- A path or link target containing a control character (0x00 to 0x1F or 0x7F) is rejected with `nameInvalid` before any command is built, and so is an empty link target.
- A final command longer than 9,000 bytes, counted after both layers, is refused with `nameInvalid`: Dropbear closes the whole connection on a longer one. A `'` in a path takes 16 bytes, and a `\` or a `!` takes 4.

Every script, the probe included, prints a line holding a random 128-bit marker before the command's output and another after it, and the parser reads only what lies between the two, so text printed by shell start-up files cannot be taken for output. The start marker counts wherever it stands, because start-up text need not end with a newline (`printf 'Welcome '`, `tput clear`); the end marker counts only at the beginning of a line ([security.md](security.md) sections 4.2 and 4.5). The first marker is also printed on standard error, so that start-up noise is not taken for the error text, and before `scp -t` and `scp -f`, whose first byte it would otherwise spoil. The command runs in a subshell, so that the second marker follows also when the script calls `exit`, and its exit status is passed on. `scp -t` and `scp -f` have only the first marker, because their output is a protocol that marks its own end. The command lines in this section leave out the `--` and the marker lines. Each operation is one exec channel; a session runs one at a time.

**A server with `MaxSessions 1`** (derived from section 3.6, not tested: neither test server limits sessions). The master's own `sftp` or `cat` channel takes the only session, so the exec channel of the probe is refused with `Session open refused by peer`: `serverBusy`. The user sees the connection fail with the text of `serverBusy`, as for an SFTP server that refuses a second session, and the engine does not retry it, because no session will come free while the master holds its own. Raising `MaxSessions` on the server to 2 or more is the only remedy; gap 15 of [roadmap.md](roadmap.md) section 9 tracks whether the master can do without its channel.

### 5.3 Operation mapping

| `FileSystem` operation | Commands |
|---|---|
| `list` | The `ls` command of the variant (section 5.5) on `<dir>/`; emitted in batches of 1,000. |
| `stat` | The same command with `-d` on `<path>`, with `-L` added when `followSymlinks`. If `-L` still reports a link, the link is dangling (BSD and macOS `ls`): `notFound`. In the BusyBox variant a link whose target shows a `?` is read again with `readlink <path>`, because BusyBox prints `?` for every byte outside printable ASCII; if `readlink` fails the entry has no target, and the engine reports the target as unknown instead of copying a wrong one. |
| `openRead` | Exec `scp -f <path>` and speak the source side of the scp protocol (section 5.4). `offset` must be 0. |
| `openWrite` | Exec `scp -t <path>` (with `-p` only when `permissions` are asked for: with it scp gives an existing file the mode of the `C` record, which would make a private file readable for everybody; `modified` goes into the `T` record, which needs no `-p`). Requires `expectedSize`; without it, `unsupported(operation: "upload of unknown size")`. The script first checks that `<path>` is not a folder (`[ -d <path> ]` gives `isADirectory`), because `scp -t` would write into it and report success. `.create` also runs `[ -e <path> ] || [ -L <path> ]` and throws `alreadyExists` if true. `.resume` is `unsupported(operation: "resume")`. `permissions` go into the `C` record; the server applies its umask to those of a new file, and an existing file keeps its mode unless `permissions` are asked for. An existing link is followed: its target is overwritten. `abort()` removes what the upload wrote, because nothing can continue it and it would stop the next upload with `.create`; `scp -t` writes over a file in place, so nothing whole was left of a file that was there before. The removal runs in a task that the caller's cancellation does not reach, because the engine calls `abort()` in the task it has cancelled, and `abort()` waits for it: after a failure at most 10 s and after a cancellation at most 500 ms, after which the removal is ended. The engine removes its partial files itself after a cancellation and before a retry. An upload whose connection breaks leaves a partial file. The guards print `Is a directory` with status 21 and `File exists` with status 17 on standard error, before scp starts. |
| `createDirectory` | `mkdir <path>` |
| `remove` | `if [ -d <path> ] && [ ! -L <path> ]; then rmdir <path>; elif [ -e <path> ] || [ -L <path> ]; then rm -f <path>; else echo "No such file or directory" >&2; exit 1; fi`. A missing path is `notFound`, as the conformance suite requires; `rm -f` alone would end with 0. |
| `rename` | `if [ -d <to> ]; then echo "File exists" >&2; exit 17; fi; mv -f <from> <to>`. The guard also stops at a link to a folder, because `mv -f` would move the file into that folder. With `overwrite: false` the guard is `[ -e <to> ] || [ -L <to> ]`. `File exists` is `alreadyExists` of `<to>`, as in SFTP and FTP. A rename of a path onto itself sends no `mv`, which GNU refuses: it is a `stat` that gives `notFound` for a missing path. |
| `setAttributes` | `chmod <octal> <path>`; `touch -c -t <CCYYMMDDhhmm.SS> <path>`, after a check that the path exists: plain `touch` would create it. A time outside the years 1 to 9999 is `unsupported`. Only the bits 07777 of the mode are sent. Owner and group are `unsupported`: they are read-only in v1 (architecture section 4.3). |
| `freeSpace` | `df -Pk <path>`, second line: the number before the first capacity field (`<digits>%`) that three numbers precede, times 1,024. Counting columns would fail for a device name with a space (`//nas/My Files`). |
| `makeName` | Local: UTF-8 bytes of the NFC form, checked as in section 2.6; a name containing a newline is `nameInvalid` (section 5.4). No command. |
| `createSymlink` | `if [ -e <path> ] || [ -L <path> ]; then echo "File exists" >&2; exit 17; fi; ln -s <target> <path>`. The target is quoted like a path. |
| `copyWithinFileSystem`, `checksum`, `trash`, `removeMany`, `resumableWriteOffset` | `unsupported` |

### 5.4 The scp wire protocol

Confirmed by spike S12 against the `scp` of Dropbear, OpenSSH and macOS. An acknowledgement is one byte: `0x00` for success, `0x01` followed by a text line for an error, `0x02` followed by a text line for a fatal error.

Download (`scp -f`): the client sends `0x00`; the server sends `C<mode> <size> <name>\n` (preceded by `T<mtime> 0 <atime> 0\n` when `-p` is used); the client sends `0x00`; the server sends exactly `<size>` bytes and then `0x00`; the client sends `0x00`.

Upload (`scp -t`): the server sends `0x00`; the client sends `T<mtime> 0 <atime> 0\n` if a time is to be set and waits for `0x00`; the client sends `C0644 <size> <name>\n` and waits for `0x00`; the client sends `<size>` bytes and `0x00` and waits for `0x00`. The name in the record is the constant `f`; the server ignores it because the target is a file path. An empty file still has its `0x00` after the acknowledgement. A name containing a newline is `nameInvalid` in both directions: Dropbear's `scp -f` cannot send one, and OpenSSH writes it as `\^J`.

Limits: 64 KiB of text before the start marker, and 8 KiB per record or error text, else `protocolViolation`. A download gives exactly the announced number of bytes, and reports its end only after the server's last status byte. A record that does not fit the state, or a number that does not fit in 64 bits (a time: 63 bits), is `protocolViolation`. More or fewer bytes than announced in an upload, or two overlapping calls, are `other(domain: "scp", code: 0)`. A modification time before 1970 is not sent.

### 5.5 Listing variants and parser

The listing command first documented here (`ls -lan`, with `--time-style=+%s` where possible) lost or invented entries on every userland that spike S12 tried. The variants below listed every seeded entry correctly, names with newlines included: 65 of 65 on Alpine (BusyBox), OpenWrt, Debian and a FreeBSD userland on Linux, 60 of 60 on macOS run locally. A real BSD, macOS over SSH, and older or vendor-built BusyBox were not tested.

| Variant | Command | Names |
|---|---|---|
| GNU | `ls -lan --time-style=+%s --quoting-style=c <dir>/` | in double quotes with C escapes, decoded to bytes |
| BSD, macOS | `ls -lan -B -D %s <dir>/` | `\ooo` octal escapes, decoded to bytes |
| BusyBox | `ls -lan --full-time <dir>/` | raw, but BusyBox replaces bytes with `?`; see the recovery pass |
| Plain (none of the three) | `ls -lan <dir>/` | raw |

**Recovery pass (BusyBox).** If any name or link target in the listing contains `?`, a second script loops over the folder with shell globs and prints, for each link and each name with a `?` or a byte outside printable ASCII, the raw name, a `/`, one `ls -land --full-time` line and, for a link, its target. The pass is needed only if such a `?` exists. Each record then replaces the listed entry of the same printed name (every link and name outside printable ASCII, not only those with `?`); a record without such an entry is added. A record whose raw name is unsafe is dropped and counted, and its listed entry is kept and marked. The pass has failed if the script's exit status is not 0, a record does not parse or the output is cut; then no record is used and every listed entry is kept. A kept entry with a `?` in its name or target carries `backendSpecific["nameIsUncertain"] = "1"`: the name or target may be wrong. The listing is marked incomplete if the pass failed, a name was unsafe or an entry is marked. It costs about 1 ms per name concerned.

A line has the fields: mode string (ten characters, optionally followed by `+`, `.` or `@`), link count, numeric owner, numeric group, size, date, name. Devices and folders have no size; for a device the field is `major, minor`, or on BSD and macOS one hexadecimal number with `0x` (the number 0 without it). A number that does not fit in 64 bits makes the line unparseable. The date is epoch seconds (GNU, BSD), a full date with zone (BusyBox) or, in the plain variant, three tokens, `Mon DD HH:MM` or `Mon DD YYYY`; a date that does not exist or lies outside the years 1 to 9999 keeps the entry without a time. The name is the rest of the line after one space. The GNU variant splits a symbolic link at its quotation marks. The others split it by the size field, which is the length of the target in bytes, and at the first ` -> ` only if the size does not fit; a link without ` -> ` does not parse. `total` (as the first line only) and the folders `.` and `..` are dropped. An entry whose name is unsafe ([security.md](security.md) section 4.2) is dropped and counted. A line that does not parse, an empty line and a last line without a newline are skipped and counted; if any were skipped, the backend emits a warning `logLine` and the pane shows "listing may be incomplete". If more than half of the lines fail to parse, the listing fails with `protocolViolation`, as it does for a line or recovery record of more than 32 KiB and for more than 1,000,000 lines and records together. A limit that first shows when the output has ended fails only the recovery pass. Exit status 1 alone is not a failure: `ls` also gives it with a good partial listing, for an entry that vanished or cannot be read. When the end marker came and at least one line parsed, the folder's own `.` included, the entries are kept and a warning `logLine` says that the listing may be incomplete; otherwise the status and standard error decide as in section 5.6, so a missing folder is `notFound` and one that cannot be read is `permissionDenied`. A folder with `r` but without `x` gives no entry: GNU `ls` prints lines of `?`, which fail the listing as above, and the others print no entry line, so the backend reads standard error first (section 5.6).

Known limits: in the plain variant a name containing a newline is split and can forge an entry. A name that contains any control character is listed, but every operation on it is refused with `nameInvalid` in this mode ([security.md](security.md) section 4.2).

### 5.6 Capabilities, errors, timestamps

Capabilities: section 10. Errors are classified from the exit status and the first line of standard error, which is in English because of `LC_ALL=C`. Matching ignores case:

| Standard error contains | `VFSError` |
|---|---|
| `No such file or directory` | `notFound` |
| `Permission denied`, `Operation not permitted` | `permissionDenied` |
| `File exists` | `alreadyExists` |
| `Directory not empty` | `directoryNotEmpty` |
| `Not a directory` / `Is a directory`, `not a regular file` (scp) | `notADirectory` / `isADirectory` |
| `No space left on device` | `insufficientSpace` |
| `Disk quota exceeded`, `Quota exceeded` | `quotaExceeded` |
| `Read-only file system` | `readOnly` |
| `Symbolic link loop` (BusyBox, GNU `ls`), `Too many levels of symbolic links` | `notFound`, as an SFTP server reports a loop |
| nothing in particular, but the exit status is 127 (the text `not found` alone does not count, because it can be about a file) | `unsupported(operation: <command name>)` |
| scp acknowledgement `0x01` or `0x02` | the same table applied to its text |
| anything else | `other(domain: "scp", code: <exit status>, message: first line)` |

If the line has the text of several rows, the last one in the line counts, because a path stands before the message. An acknowledgement that fits no row gives `other` with code 1 or 2, the type of the record. Only the text after the start marker on standard error is used, or all of it if the marker is missing. Standard error replaces an error of the channel only when the output could not be parsed; a lost connection or a refused session is reported as it is, because standard error may then hold only what start-up files printed.

Timestamps: the GNU, BSD and BusyBox variants give precision `.second`. The plain variant gives `.minute` for the `HH:MM` form and `.day` for the year form; when the year is missing it is the latest year that does not put the date more than one day in the future, which is wrong for a BSD `ls`, where such a date can lie up to six months ahead. `zoneKnown` is true in every variant, because the script sets `TZ`. After an upload with a `T` record the modification time is exact on the server even though the listing shows it coarsely.

### 5.7 Options and out of scope

Options: the SSH options of section 3.7 (without `ssh.fallBackToSCP`). Keep-alive, pooling and reconnection are those of SSH.

Out of scope: resume; servers without a POSIX `sh`; servers without an `scp` binary (no `cat` fallback in v1); recursive `scp -r` (the transfer engine walks trees itself); server-side copy; non-UTF-8 display encodings.

## 6. FTP and FTPS (`FTPBackend`)

### 6.1 Scope

Our own client on SwiftNIO. Plain FTP, explicit FTPS (`AUTH TLS` on the normal port) and implicit FTPS (TLS from the first byte, port 990). TLS comes from our fork of swift-nio-ssl (`crusell/swift-nio-ssl`, [ADR 0007](adr/0007-ftp-own-client-nio-forked-nio-ssl.md)), which adds the ability to read the TLS session of one connection and set it on another, so the data connection resumes the control connection's session. vsftpd (`require_ssl_reuse`, default YES) and ProFTPD mod_tls (unless `NoSessionReuseRequired`) refuse data connections that do not do this. Binary transfers only.

The added surface, as in the patch of spike S3: `NIOSSLClientHandler.configureSessionResumption(offering:onNewSession:)` takes the `NIOSSLClientSession` to offer and reports each session the server issues, and `resumedSession` tells whether the server resumed. Internally these map to BoringSSL's new-session callback and `SSL_set_session`.

A session can only be offered with the `NIOSSLContext` it was received with; any other is a fatal error, because resumption skips certificate verification. The control connection and its data connections therefore share one context. `TLSSession` in `Sources/FTPBackend/TLS/` keeps to this: it builds that context, one per control connection, from the configuration it is given and raises its minimum version to TLS 1.2 (swift-nio-ssl's default is 1.0). It makes the TLS handlers of one control connection and its data connections, offers the newest session of the control connection to each data connection, does not hand the session out, and serves one control connection only. It keeps the leaf certificate of the control connection: a data connection with a full handshake must show the same one, or it fails with `certificateRejected(reason: "the data connection has another certificate")`.

### 6.2 Connection and authentication sequence

```mermaid
sequenceDiagram
  participant C as FTPBackend session
  participant S as Server (control port)
  participant D as Server (data port)
  C->>S: TCP connect
  Note over C,S: implicit FTPS: TLS handshake happens here instead of AUTH TLS
  S-->>C: 220 greeting
  C->>S: AUTH TLS
  S-->>C: 234
  C->>S: TLS handshake (certificate verified, see security.md)
  Note over C: keep the newest session the server issued (session id or ticket)
  C->>S: USER name
  S-->>C: 331
  C->>S: PASS secret
  S-->>C: 230
  C->>S: PBSZ 0
  S-->>C: 200
  C->>S: PROT P
  S-->>C: 200
  C->>S: FEAT, then OPTS UTF8 ON (if listed and ftp.encoding is utf8), TYPE I, SYST, PWD
  S-->>C: replies
  C->>S: EPSV
  S-->>C: 229 (port)
  C->>D: TCP connect to the control host, that port
  C->>S: MLSD path
  S-->>C: 150
  C->>D: TLS handshake offering the saved control session
  D-->>C: session resumed (abbreviated handshake)
  D-->>C: listing bytes, TLS close, TCP close
  S-->>C: 226
```

Details:

- A multi-line reply is read to its last line, the first one that starts with the reply's code and a space. Lines may end without a carriage return. A line that breaks a limit of [security.md](security.md) section 4.2, or that is no reply, is `protocolViolation` and ends the session. `120` at greeting means wait for `220`. `421` at greeting or login is `serverBusy`.
- The server owes one reply for the greeting, one for each command and one for each `NOOP` sent during a transfer; `1xx` replies come in between. Any other reply is `protocolViolation` and ends the session, or it would count as the answer to the next command. The exception is `500 OOPS: …`, with which vsftpd gives up, sometimes twice: unasked, it is `connectionLost`. When TLS starts, the session fails with `protocolViolation` if the server has sent anything that was not asked for, be it a part of a line: clear text is never read as part of the TLS session.
- Nothing is sent over TLS before the certificate was accepted, `USER` included. The time in which it is judged and the user is asked counts towards neither the connect nor the authentication limit; on a data connection, where nobody is asked, it counts.
- The password is asked for when the server answers `USER` with `331`, so with FTPS only after the certificate was accepted. If the refusal of a login repeats the password, its text is not shown.
- `ftpsExplicit` requires TLS: if `AUTH TLS` is refused the connection fails with `unsupported(operation: "AUTH TLS")`. There is no silent downgrade to plain FTP. If `PROT P` is refused the connection fails with `unsupported(operation: "PROT P")`.
- Anonymous login sends user `anonymous` and password `anonymous`. Reply `332` (account required) is `authenticationFailed(reason: "account required")`.
- `FEAT` is sent once, after login. A server without `FEAT` gets the conservative defaults: `LIST`, no `MLSD`, no `MFMT`, resume attempted with `REST`.
- **A new control connection** of the same backend session repeats the whole sequence: TLS with a context and a TLS session of its own, login, `PBSZ 0`, `PROT P`, `FEAT` and the commands after it. It logs in with the password that the session holds and asks nobody; if the server now wants one and none is held, that is `authenticationFailed`. A login that fails closes the backend session, and after `disconnect` nothing is opened (`connectionLost`). While there is no TLS session, an FTPS session opens no data connection (`connectionLost`), never one in clear text. The features, `SYST` and `PWD` replies of the first login stay, as does a refused `EPSV`; a refused `EPRT` is forgotten (section 6.3).
- Every data connection of an FTPS session offers the newest TLS session issued on its own control connection. A TLS session belongs to that one control connection and is never shared across the pool: ProFTPD refuses a session from another one. If the server issued no session (Pure-FTPd on TLS 1.3) or does not resume but still accepts the connection, the client performs a full handshake with the same certificate checks. The client starts the handshake as soon as TCP is open, but a server usually answers it only after the command, so the command is sent without waiting for it.
- **Refused session**: when the server refuses the data connection for its TLS session (`522`; `425` after the data connection's TCP connect succeeded; or a TLS alert), the session may have expired. The backend session then closes the old control connection at once, without waiting for the end of TLS (a server that limits the connections of a user would count both), opens a new one, logs in as in a reconnection (section 2.3, rule 4) and repeats the operation once. The refused attempt gives its turn back and the repeat takes a new one, so a waiting command can come in between. A server may say `150` first and refuse after the handshake; the first read, the first write or the `finish` of an empty file then starts the repeat, and that write sends its bytes again from the first one. `522` to `EPSV` or `EPRT` is about the kind of address (RFC 2428) and is no refused session. If the first attempt has already sent file data the operation fails with `connectionLost` instead, and `TransferEngine` retries it. Data counts as sent once a byte was handed over for sending, whether or not it left. That control connection is ended, or every retry would offer the same session; the backend session does not reconnect by itself, so the retry needs a new one. This is the usual result for an upload to a server that refuses after `150`, as vsftpd does: `upload` returns when the client's side of the handshake is done, and the first write then mostly comes before the refusal. A download that has already received data is an ordinary failure and is not repeated. A certificate that the client has rejected on the data connection is no refused session: the operation fails with `certificateRejected`, whatever the server replies (often `425`, `426` or `522`), and is not repeated. The reply can be read before the end of the handshake, because the two connections have no common order. So if the server has begun its part of the handshake, the client waits for the end of it, at most for the time limit of a connection, before it closes the data connection and decides. The refusal is the error if that time runs out. The wait does not hold the turn, there is none after a timeout, and `disconnect` ends it. If the server refuses the session before it begins, the client cannot know the certificate, and the operation is repeated like any refused session, without a byte of file data. A second refusal is `other(domain: "ftp", code: <reply code>, message:)`, also for `425` and also if the repeat has sent data; without a reply it is the error of the alert. There is no further reconnection: if the server also closes the control connection, as vsftpd 3.0.5 does, the error stays that of the refusal, and later commands give `connectionLost`. A `522` to `LIST -a` is this refusal too and no reason to try plain `LIST`. An alert with a reply other than `522` or `425` is recognised only if it arrives before that reply; once file data was sent it counts only without a reply or with `425`, `426` or `522`, because a server can also stop an upload with an alert for a full disk, and then its reply gives the error. **Untested**: S3 saw sessions resume after 330 s but never an expired one.
- Certificate verification and the handling of exceptions are specified in [security.md](security.md). By default swift-nio-ssl uses the system trust evaluation on macOS (verified in spike S3). On a resumed data connection the verification callback does not run: the connection inherits the control connection's result, including an accepted exception.

### 6.3 Data connections

- **Passive (default)**: `EPSV` first; the client connects to the control connection's host on the returned port. If `EPSV` is refused, `PASV`; the address in the reply is always ignored and the data connection goes to the control connection's peer address, and a port below 1024 is refused with `protocolViolation` ([security.md](security.md) section 4.2, which owns this rule: it removes PASV redirection and also covers servers behind NAT that announce a private address). Once `EPSV` has got any reply but `229` in a session, a temporary `4xx` included, it is not tried again.
- **Active** (`ftp.mode = active`): the client listens on an ephemeral port on the local address of the control connection and sends `EPRT`, or `PORT` if `EPRT` is refused. A refused `EPRT` is not tried again on that control connection. The listener accepts one connection, and only from the control connection's peer address; connections from elsewhere are closed and it goes on listening. The server has the connect limit (20 s) from its first reply to dial. In FTPS the client is still the TLS client on the accepted connection. In both modes the TLS handshake has to complete within the connect limit, counted from the first reply, and no file data is sent or handed out before that. No external-address setting exists in v1, so active mode does not work through NAT.
- One data connection carries one listing or one file. On an upload the client closes it only after the last write has been flushed to the socket, then sends the TLS close (close_notify) and closes its sending side of TCP; with TLS the socket itself closes when the server closes its side or has answered. Closing or cancelling earlier discards data in flight, and the server may still answer `226` (spike S3). Only `abort`, a cancelled call and a source or sink that is released without `close`, `finish` or `abort` close without waiting; `ABOR` is not sent. After the data connection closes, the client waits for the `226` reply; if none arrives within the reply timeout the session is dropped and the operation fails with `timedOut`. A success reply that comes before the client has closed an upload fails it with `connectionLost`. A failing reply ends an upload at once. On a download the data that the server had sent before it is still delivered, and then the reader gets the error of the reply; the client ends the data connection itself only when nothing has come for 10 s. Over plain FTP anyone on the way can close the data connection, so before a download the client asks for the size with `MLST` or `SIZE`, if the server has one of them: fewer bytes than that are `connectionLost`, and the transfer engine resumes the file. It asks before, because a log can grow while it is read. With TLS, close_notify shows the end, and the size is asked for only if no byte came. The wait for the final reply of an upload begins when the kernel has taken the last write, so on a very slow link a good upload can end with `timedOut`; the queue then resumes it. A download is complete only after the orderly end of the data and a success reply. With TLS the orderly end is close_notify: a server that closes TCP without it gives `connectionLost`, also when every byte has arrived, because anyone on the way can close TCP. After a transfer that was given up, the session waits up to 10 s for the final reply before the next command; without one it is dropped.

### 6.4 Operation mapping

| `FileSystem` operation | Commands |
|---|---|
| `list` | `MLSD <path>` when `FEAT` lists `MLSD` or `MLST`; only `MLST` stands for both. Otherwise `CWD <path>`, then `LIST -a` with no argument; if `LIST -a` is refused with a `5xx` before its data starts, or gives no line at all while `LIST` then gives some, the session uses plain `LIST` from then on. After a `5xx` that follows `150` without a line that listing is repeated with `LIST`, but `-a` stays, because the reply can have overtaken the lines. A `5xx` after the first line is an error of that listing. Parsed in batches of 1,000 lines. |
| `stat` | `MLST <path>` when available. Otherwise list the parent folder and pick the entry; for a file, `SIZE` and `MDTM` refine size and time when `FEAT` lists them. A name with a dot that is missing from the answer to plain `LIST` is asked for with `CWD` and `SIZE`, and without `SIZE` with an `RNFR` that no `RNTO` follows. |
| `openRead(offset:)` | Data connection, `REST <offset>` when offset is above 0, `RETR <path>`. A cancellation between the two ends the session, because the server can keep the offset for the next transfer. ProFTPD answers `554` at the end of the file; if the size confirms that, the source is empty. |
| `openWrite` | `.create`: `MLST` or `SIZE` to check that the path is absent, then `STOR`. `.truncate`: `STOR`. `.resume(at:)`: `SIZE` must equal `at`; then `REST <at>` and `STOR` when `FEAT` lists `REST STREAM`, else `APPE`; a `451`, `554` or "unknown command" is `unsupported(operation: "resume")` (ProFTPD without `AllowStoreRestart`). `ALLO <expectedSize>` is sent before `STOR` when the size is known; its reply is ignored. `finish`: flush and close the data connection (section 6.3), wait for `226`, compare the remote size (below the table), then `MFMT` for `modified` and `SITE CHMOD` for `permissions` when available. `abort`: close the data connection and wait up to 10 s for the server's reply; if none comes, drop the session. The partial file stays. |
| `createDirectory` | A check that the path is absent as for `.create`, because ProFTPD answers `257` for a folder that is there; then `MKD`. |
| `remove` | `DELE`; if it fails with `550`, `RMD`. If that fails too, the kind is read, and a folder is listed to tell `directoryNotEmpty`, because vsftpd and SFTPGo give no reason. |
| `rename` | `overwrite: false`: check that the target is absent, then `RNFR`, `RNTO` in one turn. `overwrite: true`: `RNFR`, `RNTO`; if `RNTO` fails with `550` or `553` and the target exists, the target is moved aside to a new name `.cfm-<UUID>`, the two commands are repeated, and the old file is removed with `DELE`; if the repeated ones fail, it goes back. A cancellation waits for the end of these steps; if the connection breaks between them, the old file stays under the new name. So a refusal for another reason costs no file. A folder as the target is `isADirectory`. Nothing is moved if the source is missing or a folder, if the text of the refusal gives another reason than "exists", or if both names differ in case only: that can be one file, also on a server that does not say so. |
| `setAttributes` | `MFMT <YYYYMMDDHHMMSS> <path>` when `FEAT` lists `MFMT`; `SITE CHMOD <octal> <path>`. Both would change the target of a symbolic link, so the entry is looked up first, and for a link nothing is sent and the change is `unsupported`. Owner changes are `unsupported`. |
| `checksum` | `HASH` (after `OPTS HASH <algorithm>`) when `FEAT` lists it, else `XSHA256`, `XSHA1`, `XMD5` or `XCRC` when listed. |
| `makeName` | Local: the NFC form encoded with the session's encoding (section 6.7); a character the encoding lacks, or a carriage return or line feed, is `nameInvalid`. No command. |
| `copyWithinFileSystem`, `freeSpace`, `trash`, `createSymlink`, `removeMany`, `resumableWriteOffset` | `unsupported`. FTP has no standard command for links or bulk deletion, and a partial upload is an ordinary file whose size `SIZE` or `MLST` shows. |

**Size check after an upload.** `226` does not prove that the file is complete: Pure-FTPd sent it for truncated files (spike S3). After every `STOR` or `APPE`, `finish` therefore reads the remote size in the way `stat` does and compares it with the resume offset plus the bytes sent. A difference is `connectionLost`, so that `TransferEngine` retries and resumes. If the server offers no way to read the size (no `MLST` or `SIZE`, and the listing is refused or shows no size), `finish` succeeds and the engine records the item as not verified ([transfers.md](transfers.md) section 10). A listing that fails for its data connection or its TLS tells nothing about the size, and then `finish` fails with that error.

### 6.5 Capabilities and errors

Capabilities: section 10; most values come from `FEAT`. `maxConcurrentOperations` is 1 because a control connection handles one command at a time.

| Reply | `VFSError` |
|---|---|
| `421` | `serverBusy` at greeting or login, `connectionLost` later |
| `425`, `426` | `connectionLost` (but see section 6.2 for TLS session refusal) |
| `522` to a transfer over TLS | Refused TLS session, section 6.2; `other` if the repeat is refused too |
| `530` at login whose text says that there are too many connections, users, clients or sessions | `serverBusy`, so that nobody is asked for another password and a reconnection goes on |
| `430`, any other `530` at login, `332`, `532` | `authenticationFailed` |
| `530` after login | `connectionLost` (the server ended the login session) |
| `450` | `serverBusy` |
| `452` | `insufficientSpace` |
| `451` | `other`, also when vsftpd reports a full disk with it |
| `500 OOPS: vsf_sysutil_bind` to `EPSV` or `PASV` (vsftpd: every passive port is in use) | `serverBusy`; the session ends |
| `500 OOPS: …` to anything else after the login (vsftpd has given up) | `connectionLost` |
| `500`, `501`, `502`, `504` | `unsupported(operation: <command>)` |
| `503` | `protocolViolation` |
| `550`, `553` | Classified by the reply text, case-insensitively: "no such file", "not found" give `notFound`; "permission", "access is denied" give `permissionDenied`; "exists" gives `alreadyExists`; "not empty" gives `directoryNotEmpty`; "is a directory", "not a plain file" give `isADirectory`; "not a directory" gives `notADirectory`. The path is taken out of the text first. A `553` whose text speaks of the name is `nameInvalid`. If no text matches, the backend looks at the path, without `MLST` first with `CWD` and `SIZE` (after a refused listing only with `CWD`, because some servers tell the size of a folder) and then in the way of `stat`: a missing path gives `notFound`, a folder where a file is meant `isADirectory`, otherwise `permissionDenied`. For a new file or folder, `notFound` means that the parent is missing, and `permissionDenied` that it is there. A refused listing is always looked at, because SFTPGo and ProFTPD say "no such file" of a file. |
| `552` | `quotaExceeded` |
| unparseable reply | `protocolViolation` |
| TLS verification failure, also on a data connection, where it wins over the reply once the server has begun the handshake (section 6.2) | `certificateRejected(reason:)` |
| anything else | `other(domain: "ftp", code: <reply code>, message:)` |

### 6.6 Pooling and keep-alive

Each session is its own control connection and logs in with the secret held in engine memory. There is one secret for each connection: it answers every further session and every reconnection, also when the server hung up or said `421` while the user typed it. The question about a certificate outlives the control connection in the same way: after an acceptance there is one more login. After a refusal the user is asked again, at most three times in one connect; in a reconnection a refusal is final. The secret is dropped when the link closes. A copy from one folder to another of the same connection opens a second session, also where `maxTransferSessions` is 1; that one is closed when it has been idle, and does not raise the limit. If the server refuses it beside the only transfer session, in whatever words, the connection stays and the copy fails with `unsupported`; for the next minute such a copy fails without another login. It sends one command at a time; the others wait. A command that runs out of time or is cancelled closes the control connection, because its late reply could not be told from the next one. A running transfer is the exception: cancelling it closes only the data connection, and the next command waits for its final reply (section 6.3). Commands behind a cancelled one fail with `connectionLost`. A command that is cancelled while it waits for its turn does not. `NOOP` is sent on a control connection every `keepAliveInterval` (30 s) while it is idle. During a transfer `NOOP` is also sent every 30 s when `ftp.keepAliveDuringTransfers` is on; some servers answer it only after the transfer, so the reply parser counts outstanding `NOOP` commands, accepts their `200` replies before or after the `226`, and stops sending when two are unanswered. TCP keep-alive is enabled on the control socket in all cases.

### 6.7 Names and timestamps

- **Encoding**: an `ftp.encoding` other than the default `utf8` was chosen by the user and wins over `UTF8` in `FEAT`: the client uses it and does not send `OPTS UTF8 ON`. With `utf8` the client sends `OPTS UTF8 ON` when `FEAT` lists `UTF8` (a failure is ignored) and uses UTF-8 in either case. Names are kept as raw bytes and sent back unchanged, so a wrong encoding setting affects display only, except for the dates of a Japanese or Chinese `LIST`, which are in the same encoding. The byte `0xFF` is sent once, not twice as in Telnet (RFC 959): vsftpd 3.0.5 and SFTPGo 2.8.0 take two for two, and ProFTPD 1.3.9g takes one for one.
- **`MLSD` and `MLST`**: the `modify` fact is UTC; precision `.second`, `zoneKnown` true. Facts `type`, `size`, `modify`, `create`, `UNIX.mode`, `UNIX.owner`, `UNIX.group` are read, and `type=OS.unix=slink:<target>` or `OS.unix=symlink` as a symbolic link; `cdir` and `pdir` entries are dropped. A `modify` that is no valid time leaves the time unknown.
- **`LIST`**: parsed by our own code with the rules of the Apache Commons Net parsers (Apache-2.0): the Unix parser (including numeric owners, a missing group column and the ACL `+` marker), the NT (DOS-style) parser and the timestamp parser. The first character of a line chooses the parser: a DOS-style line starts with a digit, a Unix line never does, so `SYST` is not needed for it. A symbolic link is split into name and target by the size field as in section 5.5, and at the first ` -> ` if the size fits no target. Month names are English, or numbers in Japanese and Chinese; a line with another month does not parse. `LIST` times are server-local with no zone: precision `.minute` for recent files (`Mon DD HH:MM`) and `.day` for older ones (`Mon DD YYYY`), `zoneKnown` false, interpreted with `ftp.serverTimeZone`. A date without a year is the last such date up to one day from now. The same half-of-lines rule as in section 5.5 decides between skipping lines and `protocolViolation`. SFTPGo writes the type of a link as `L`, the way Go prints a file mode. The rules have no such type, so the line is skipped; SFTPGo offers `MLSD`, where a link that resolves is listed as a file.
- **Dropped names**: names that [security.md](security.md) section 4.2 calls unsafe are dropped and counted. A folder `.` or `..` is the normal start of a listing: it is dropped and not counted.
- **`MDTM`** is UTC by specification; precision `.second`, `zoneKnown` true.

### 6.8 Known server quirks

| Quirk | Handling |
|---|---|
| Data connection refused without TLS session reuse (vsftpd, ProFTPD) | Session reuse through the forked swift-nio-ssl, confirmed on TLS 1.2 and 1.3. The newest ticket is offered; both servers also accepted the first one repeatedly. |
| No TLS session issued (Pure-FTPd 1.0.50 on TLS 1.3) | Full handshake; this server does not require reuse. |
| The control connection closes after a data connection was refused for its TLS session (vsftpd 3.0.5) | The operation reports the refusal; the session is lost, with no further reconnection (section 6.2). |
| `226` for a truncated upload (Pure-FTPd) | Size check after every upload (section 6.4). |
| `STOR` over a longer file leaves the end of the old one, and `226` follows (ProFTPD 1.3.9g of Alpine) | The size check makes it `connectionLost`, so `.truncate` over a longer file fails there each time. The backend does not remove the old file first, because it would be lost if the upload then failed. The transfer engine writes to a new name, which is not affected. |
| `\` in a name is taken for `/` (SFTPGo, Windows) | Such a name is `nameInvalid` if the greeting names SFTPGo or `SYST` reports `Windows_NT`. |
| `PASV` reply carries a private address behind NAT | The reply address is never used; the data connection goes to the control host (section 6.3). |
| `LIST` with a path argument fails on names with spaces | `CWD` first, `LIST` without a path. |
| The data connection of a refused transfer reaches the server late, through a proxy, and takes the place of the next one on the same port: an empty listing, and `226` | Seen with vsftpd behind toxiproxy, whose four ports repeat often; never without the proxy. Once a passive transfer has failed before it began, the session asks once more for each listing that ends in `226` without a line, to its end, because the connection can come later than the next listing. A download that ends in `226` without a byte is checked by its size, with TLS too, and is `connectionLost` if there was something to send. An upload has its size check anyway. To explain a refusal the backend asks `CWD` and `SIZE` first (section 6.5) and lists only if they do not tell. |
| `LIST -a` treated as a file name | Automatic fallback to `LIST`, or set `ftp.listCommand`. |
| `MDTM` returns local time on some servers | Not corrected in v1; `MLSD` is preferred when available. |
| `226` late or missing after a transfer | Reply timeout, then the session is dropped; the transfer engine verifies size on retry. |
| `NOOP` during a transfer answered late or out of order | Counting parser (section 6.6); the option can be turned off. |
| `550` used for every kind of failure | Text matching, then a probe (section 6.5). |
| Server limits connections per user or address | Rule 6 of section 2.3. |
| Windows servers are case-insensitive | `caseSensitive` is false when `SYST` reports `Windows_NT`. |

### 6.9 Options the connection editor exposes

| Name | Type | Default |
|---|---|---|
| `ftp.anonymous` | Bool | false |
| `ftp.mode` | enum `passive`, `active` | `passive` |
| `ftp.encoding` (a value other than `utf8` also wins over `UTF8` in `FEAT`, section 6.7) | enum `utf8`, `windows1252`, `iso8859_1`, `cp437`, `windows1251`, `shiftJIS`, `gbk`, `big5`, `eucKR` | `utf8` |
| `ftp.serverTimeZone` (for `LIST` times) | time zone identifier | `UTC` |
| `ftp.listCommand` | enum `automatic`, `listAll` (`LIST -a`), `list` | `automatic` |
| `ftp.keepAliveDuringTransfers` | Bool | true |

The minimum TLS version is 1.2 for FTPS, as for every backend, and no option lowers it in v1 ([security.md](security.md) sections 4.1 and 15); a server that offers only TLS 1.0 or 1.1 fails with `certificateRejected(reason: "TLS version")`.

### 6.10 Out of scope

ASCII mode; FXP (server-to-server transfers); `CCC` (clearing the control channel) and `PROT C` (unencrypted data connections on FTPS); client certificates; `ACCT`; proxies; an external address for active mode; listing parsers for VMS, MVS, OS/400, OS/2 and NetWare; `MFCT`; `SITE UTIME`; `AVBL`.

## 7. S3 (`S3Backend`)

### 7.1 Scope

A hand-written client on `HTTPTransport` for Amazon S3 and compatible stores. It signs requests with SigV4 and uses these operations: ListBuckets, ListObjectsV2, HeadObject, GetObject, PutObject, CreateMultipartUpload, UploadPart, CompleteMultipartUpload, AbortMultipartUpload, ListParts, CopyObject, UploadPartCopy, DeleteObject, DeleteObjects and GetBucketLocation.

Path model (architecture section 4.1): `/` lists buckets; the first path component is the bucket; the remaining components joined with `/` are the object key. A folder is a key prefix ending in `/`.

### 7.2 Connection and authentication

There is no login. A connection is ready after one signed request succeeds: ListBuckets, or ListObjectsV2 with `max-keys=1` on `s3.bucket` when that option is set (keys restricted to one bucket are often denied ListBuckets). Credentials are an access key id (in `ConnectionSpec.user`), a secret key (`needCredential(s3SecretKey)`) and, when `s3.useSessionToken` is on, a session token (`needCredential(s3SessionToken)`) entered in the same credential sheet and never stored ([security.md](security.md) section 9).

When a request is refused with `ExpiredToken`, `InvalidToken` or `InvalidAccessKeyId` after the connection is ready, the keys no longer work for any request: the backend says so through the `LoginRefusal` of its `HTTPConnection`, the link's `waitForLoss` returns `authenticationFailed` and drops the secrets, and the pool ends the connection as after a refused login, without a reconnection, so that the next connect asks again. `SignatureDoesNotMatch` can be about one request alone, and `AccessDenied` about one object, so neither ends the connection.

Signing, per request: the canonical request is built from the method, the path with each key segment percent-encoded exactly once, the sorted query, and the signed headers. Signed are `host`, `content-md5` when present, and every `x-amz-*` header that is sent: always `x-amz-content-sha256` and `x-amz-date`, and where they apply `x-amz-security-token`, `x-amz-acl`, `x-amz-copy-source` and `x-amz-copy-source-range`. SeaweedFS and Garage refuse a request whose `x-amz-copy-source` is not signed. Other headers (`Range`, `Content-Type`, `If-None-Match`) are sent unsigned, which both accept. A POST with a body carries `Content-Type: application/xml`: without it `URLSession` sends `application/x-www-form-urlencoded`, and AWS refuses CompleteMultipartUpload and DeleteObjects with `SignatureDoesNotMatch` (observed 2026-12-30). SeaweedFS and Garage accept either. The payload hash is the SHA-256 of the body; bodies are always buffered (section 7.3), so `UNSIGNED-PAYLOAD` and streaming signatures are not used. The signing key is derived from the secret, date, region and the service name `s3`. No `x-amz-checksum-*` headers are sent. `x-amz-acl` is sent on uploads only when `s3.sendACLHeaders` is on.

Two automatic corrections, each tried once per request:

- **Region**: on a response with `301` or `307` (Amazon sends the second for a new bucket, by its documentation), or `400` with code `AuthorizationHeaderMalformed`, the backend looks for the bucket's region in the `x-amz-bucket-region` header, then in `<Region>` in the error body, then with GetBucketLocation, whose own error body may also name it. ListBuckets belongs to no bucket, so there only the header and the error body count. It signs again and remembers the region for the bucket once that request is not refused for its region. Garage sends no header and refuses a GetBucketLocation signed with the wrong region, so there only the error body helps. A response to HEAD has no body, so after a `301`, `307` or `400` without the header the backend goes straight to GetBucketLocation. If that is refused too, its code tells why the HEAD was (an expired token). SeaweedFS accepts any region. A region name from a server is used only if it consists of lower-case letters, digits and hyphens, because it goes into a header and, for `s3.amazonaws.com` and `s3.<region>.amazonaws.com`, into the host name when it is not the configured region.
- **Clock skew**: on `RequestTimeTooSkewed` the backend computes the offset from the response's `Date` header, keeps it for the connection and signs again. A second failure is `authenticationFailed(reason: "clock skew")`. The answer to a HEAD has no code: there a `403` whose `Date` is more than 15 minutes from the time that was signed counts as this error, and the offset is kept only if it helped.

Provider presets fill in the defaults. The endpoint templates of R2, B2 and Wasabi, and the region `auto` of R2, agree with the providers' documentation (read 2026-12-28). The presets of Amazon and B2 work against the providers (`Cloud_S3_Signing`, `Cloud_S3_Backblaze`, 2026-12-30). Amazon answered a wrong region with `301 PermanentRedirect` and named the right one in the header only. Not tried: a session token, virtual-hosted addressing at B2, and R2 (`M9-T10`). Wasabi has no test account.

| Preset | Endpoint | Region default | Addressing | ACL headers |
|---|---|---|---|---|
| Amazon S3 | `https://s3.<region>.amazonaws.com` (derived, read-only) | `us-east-1` | virtual-hosted | off |
| Cloudflare R2 | `https://<account id>.r2.cloudflarestorage.com` | `auto` | path-style | off (R2 rejects them) |
| Backblaze B2 | `https://s3.<region>.backblazeb2.com` | none, required | path-style | off (object ACLs unsupported) |
| Wasabi | `https://s3.<region>.wasabisys.com` | `us-east-1` | path-style | off |
| Generic | entered by the user | `us-east-1` | path-style | off |

With virtual-hosted addressing, a bucket whose name contains a dot is addressed path-style, because the wildcard TLS certificate does not cover it. So is a name with anything but lower-case letters, digits and hyphens, which is no host name.

### 7.3 Operation mapping

| `FileSystem` operation | S3 operations |
|---|---|
| `list("/")` | ListBuckets; or a single entry for `s3.bucket` when set. |
| `list(folder)` | ListObjectsV2 with `prefix=<key>/`, `delimiter=/`, `max-keys=1000`, `encoding-type=url`, following continuation tokens. Each page is one batch. `CommonPrefixes` become directories (no size, no date); `Contents` become files; the entry whose key equals the prefix (the marker object) is dropped. An empty answer for a folder is followed by HeadObject: `notADirectory` if there is such an object, otherwise `notFound`. |
| `stat` | HeadObject, then ListObjectsV2 with `prefix=<key>/` and `max-keys=1`: any result means a directory; an empty page that names a next one is followed. For an object `a` beside keys below `a/` it reports the folder, as a listing does. So a file takes two requests and the right to list. A bucket is checked with ListObjectsV2 `max-keys=1`. |
| `openRead(offset:)` | GetObject with the query `response-content-encoding=identity`, and with `Range: bytes=<offset>-` when offset is above 0. See "Objects stored with a content coding" below. On `404` the folder check of `stat` tells `isADirectory` from `notFound`. `416` is the end of the object. |
| `openWrite` | `.create`: HeadObject first; `alreadyExists` if present. `If-None-Match: *` does not replace this check, because Garage ignores it and overwrites the object. In both modes the folder check of `stat` follows, with `isADirectory`, because an object beside a folder of its name is in no listing. With `.truncate` and an `uploadID` that upload is aborted before that (section 7.4), so that it goes also if the check fails. An object that is expected to fit in one part, or whose size is unknown and that ends before the first part is full: one PutObject. Otherwise multipart: CreateMultipartUpload on opening if the expected size is above one part, so that the caller can save the id before the first byte is sent, else with the first part, UploadPart as soon as a part is full, CompleteMultipartUpload on `finish`. Because an upload in parts can take hours, the checks from above are repeated just before that request; an object that appeared meanwhile is then `alreadyExists`, and the parts stay. If the request fails, HeadObject tells whether only its answer was lost: the object then has the ETag that follows from those of the parts (the MD5 of their digests, `-`, their number). `abort` keeps the multipart upload on the server so it can be resumed. `.resume(at:)`: see section 7.4. |
| `createDirectory` | HeadObject, then the folder check of `stat`; `alreadyExists` if either finds something. PutObject of a zero-byte object `<key>/`. At bucket level: `unsupported(operation: "create bucket")`. |
| `remove` | ListObjectsV2 `prefix=<key>/`, `max-keys=2`. If it gives anything other than the marker, `directoryNotEmpty`; if only the marker, DeleteObject on it. If nothing, HeadObject, then DeleteObject on the object, or `notFound`. The folder comes first so that an object of the same name, which no listing shows, is not deleted in its place. `remove(_:isDirectory:)` does only the half that its kind names, and gives `notFound` if that is not there; the engine always uses it. Removing a bucket is `unsupported`. |
| `rename` | The folder check of `stat` on the source comes first: with a folder of that name it is `unsupported(operation: "rename folder")`, also beside an object. For an object: copy as below, then DeleteObject on the source. `overwrite: false` does HeadObject on the target first; the folder check of `stat` on the target follows in both cases. If the DeleteObject fails, HeadObject on the source: if it is gone, only the answer was lost. If it is there, the server has refused (not `500` and the like) and `overwrite` is false, the copy is deleted again, because a repeat would fail on it. From a path onto itself only the source is checked, because the DeleteObject would remove it. For a folder, which CopyObject answers with `404`: `unsupported(operation: "rename folder")`; the transfer engine renames a folder by copying and deleting its objects. |
| `copyWithinFileSystem` | HeadObject on the source, for its size. CopyObject up to 5 GiB (31 to 36 s for nearly 5 GiB on SeaweedFS, with another such copy beside it). Larger: CreateMultipartUpload with the content type, the other describing headers and the `x-amz-meta-` headers of the source, which CopyObject takes over by itself; UploadPartCopy in 512 MiB ranges (larger ones above 5,000 GiB, because of the limit of 10,000 parts), with `x-amz-copy-source-if-match` so that the parts come from one version; the checks of `rename` or, for a copy, of `.create` on the target once more, because the copy can take hours; CompleteMultipartUpload. The tags of the source are read with GetObjectTagging and given to CreateMultipartUpload, because CopyObject keeps them too; a store that does not know the request (`404`, `405`, `501`, `NotImplemented` or another document) has none, and `AccessDenied` fails the copy with `permissionDenied`, because tags could be lost unseen. So at AWS a copy above 5 GiB needs `s3:GetObjectTagging`, also for an object without tags. If it fails the upload is aborted in the background, so parts can stay when the connection is lost, or when the server is still copying a range as the abort arrives. Works across buckets of the same connection. The target is not looked at, because the engine never calls it with one that exists; what another client puts there in the meantime is overwritten. A folder is `unsupported(operation: "copy folder")`. A folder marker is never copied with CopyObject, which SeaweedFS answers with `404 NoSuchKey`; a new marker is written with PutObject. |
| `makeName` | Local: UTF-8 bytes of the NFC form, checked as in section 2.6; a key that would exceed 1,024 bytes is rejected later by the server as `nameInvalid`. No request. |
| `removeMany` | DeleteObjects, at most 1,000 keys per request and one bucket per request; a call whose paths span buckets or exceed 1,000 is split by the backend. Keys the response lists under `Error` are returned as per-path failures mapped by section 7.5; keys of a request that failed as a whole all get that error. A missing key counts as removed. A path that names a folder is not looked at: the caller passes files and links only (transfers.md section 6.6), and for the key of a folder without its slash the server has nothing to delete. `Capabilities.bulkRemove` is true. |
| `resumableWriteOffset` | Section 7.4: the number of bytes held by the multipart upload `uploadID` of the key, or nil. |
| `setAttributes`, `checksum`, `freeSpace`, `trash`, `createSymlink` | `unsupported` |

`openWrite`, `createDirectory` and `copyWithinFileSystem` whose target path has a single component (an entry directly under `/`) throw `unsupported(operation: "create bucket")` before any request is sent; the engine's pre-flight check refuses a drop on the root before that, because the root is `readOnly` ([transfers.md](transfers.md) section 6.4).

Part size is 16 MiB, or `expectedSize / 10,000` rounded up to a whole MiB when that is larger, up to 64 MiB. An object therefore may be at most 625 GiB in v1 (156 GiB when the size is unknown in advance); beyond that `openWrite` throws `unsupported(operation: "object larger than 625 GiB")`, and a sink that would need another part than 10,000 throws `unsupported(operation: "upload in more than 10,000 parts")`. Each session buffers one part in memory at a time.

**Requests.** Every request says `Accept-Encoding: identity`, so that no server or proxy codes an object that is stored without a coding. The URL is built from the path that was encoded for signing, with `encodingInvalidCharacters: false`, so that the path sent is the path signed. S3 requests follow no redirect, not even one to the same origin: a redirected request would carry a signature for another URL. A `301` goes to the region rule of section 7.2.

**Objects stored with a content coding.** `URLSession` decompresses an object stored with `Content-Encoding: gzip`, even when the request says `Accept-Encoding: identity`, so a plain download delivers other bytes than the stored ones. A ranged read of such an object fails with `URLError` -1015 (`cannotDecodeRawData`). Whether it decodes also depends on the key's extension and the content type: a `.gz` object of type `application/x-gzip` arrives as stored. The rules are:

- The query `response-content-encoding=identity` asks the server to answer with `Content-Encoding: identity`, and the bytes then arrive as stored. For a full read this works on SeaweedFS and Garage. For a ranged read it works on SeaweedFS; Garage ignores it.
- When a ranged read fails with -1015, or its response still names a content coding other than `identity`, the backend reads the object from 0 and discards the bytes before the offset.
- When a read from 0 still names such a coding, `openRead` throws `unsupported(operation: "read object with a content encoding")` and delivers nothing. On Linux, where the transport makes a download of ranges, one read without ranges comes before that.

AWS and B2 honour the parameter for full and for ranged reads (seen 2026-12-30), although AWS documents it for `200` responses only. Cloudflare's compatibility page does not mention it, so R2 is **unverified**; roadmap section 9, item 14, lists what is open.

### 7.4 Multipart resume

`abort` on a sink leaves the upload id and its parts on the server. For `.resume(at: n)` the backend calls ListParts for the upload that `WriteOptions.uploadID` names. Without an id there is nothing to continue: which of the uploads of a key is the caller's own cannot be told, so they are never listed. If the parts are numbered 1 to k without gaps, all but possibly the last have the same size, and their sizes add up to exactly `n`, the upload continues with part k+1 and the recorded part size, which is that of part 1. Two more things must hold: no part is larger than 64 MiB, because the next one could not be held in memory, and the expected size can be reached: a short last part ends the object, and there are at most 10,000 parts. In every other case the backend throws `unsupported(operation: "resume")`; before a restart from zero that the engine opens with `.truncate` and the id, that upload is aborted with AbortMultipartUpload. `404 NoSuchUpload` from AbortMultipartUpload counts as success, because Garage drops the older uploads of a key when another one completes. A part that was cut off is not listed and is sent again in full.

The list of parts needs a right of its own. If the server refuses it (`403`, `404`, `405`, `501` or `NotImplemented`), or answers with another document because it does not know the request, there is nothing to continue, but the upload itself works. The same answers to AbortMultipartUpload leave the stale upload where it is. A refusal of the keys themselves (`authenticationFailed` in section 7.5) is an error, because there could be something to continue.

`TransferEngine` learns `n`, the number of bytes the server holds, from `resumableWriteOffset(path, uploadID:)` (architecture section 4.3). The backend answers it with ListParts; if the parts pass the checks above it returns the sum of their sizes, otherwise nil. The engine then opens the sink with `.resume(at: n)`. It drops an upload that it started by opening the key with `.truncate` and its id and calling `abort` before any byte is written; the published object stays. `.create` leaves every upload alone, and `.truncate` aborts only the one it is given. A sink that is given up before its first part is stored aborts its own upload.

### 7.5 Capabilities and errors

Capabilities: section 10. `maxConcurrentOperations` is 4 per session. The shared `URLSession` never keeps a request back for a free connection, because its reply limit would run out unsent: it allows 64 connections per host, and the sessions of one connection ask for at most 36 (8 transfer sessions and the browse session, 4 operations each).

| Response | `VFSError` |
|---|---|
| `404`, `NoSuchKey`, `NoSuchBucket` | `notFound` |
| `403`, `AccessDenied` | `permissionDenied` |
| `InvalidAccessKeyId`, `SignatureDoesNotMatch`, `ExpiredToken`, `InvalidToken` | `authenticationFailed(reason: <code>)` |
| `429`, `503`, `SlowDown`, `ServiceUnavailable`, `500`, `InternalError`, `502` and `504` (from a proxy) | `serverBusy`, with the time of `Retry-After` if there is one (below) |
| `408`, `RequestTimeout` | `timedOut` |
| `507` | `insufficientSpace` |
| `InvalidBucketName`, `KeyTooLongError` | `nameInvalid` |
| `405`, `501`, `NotImplemented` | `unsupported(operation:)` |
| `NoSuchUpload` for a part or the end of an upload | `unsupported(operation: "resume")` if it continues an earlier one, so that the engine starts over; otherwise `serverBusy`, so that it is tried again |
| code containing `Quota` **(unverified** across providers) | `quotaExceeded` |
| response body that is not the expected XML | `protocolViolation` |
| `URLError`: timed out / connection lost, not connected / cannot find host / cannot connect to host / certificate errors / cancelled | `timedOut` / `connectionLost` / `hostNotFound` / `connectionRefused` / `certificateRejected` / `cancelled` |
| anything else | `other(domain: "s3", code: <HTTP status>, message: <code>)` |

`Retry-After` (RFC 9110 section 10.2.3) is a number of seconds or an HTTP date. A date counts from the `Date` header of the same response, because the clock of the Mac can differ; without that header it is ignored. So are a date that has passed and any other text, a sign or a fraction included. What the engine does with the time: [transfers.md](transfers.md) section 8.

A failed HeadObject has no body and therefore no code: a `403` is always `permissionDenied`, even when the key is wrong. Garage answers `AccessDenied` for a wrong secret and for an unknown key id. The message for `permissionDenied` while connecting to S3 therefore names the access key and secret key as a possible cause.

### 7.6 Names, timestamps, quirks

- Keys are UTF-8. Listings are requested with `encoding-type=url`, so keys with control characters survive the XML. When the response contains `<EncodingType>url</EncodingType>`, the backend decodes names as form values into `FileName.raw`: `+` becomes a space, then percent-decoding. SeaweedFS writes a space as `+` in the last component and as `%20` in a folder component, Garage always as `%20`; both write a plus sign as `%2B`. Without that element names are taken as they are, or `a+b` would become `a b`. The rule covers `Key` and `Prefix`. `NextContinuationToken` is never decoded: SeaweedFS puts a plain key into it.
- A key with an empty component (`a//b`), or a component equal to `.` or `..`, cannot be expressed as a `VFSPath`. Neither can an object `a` beside keys below `a/`: the folder stays, because without it everything in it would be missing, and the object is left out. `ListObjectsV2` can give the two on different pages. Such objects are left out of listings and counted in one warning `logLine` per listing. `stat` reports the folder too, and the engine removes by kind, so the object stays. A move of such a folder that has no marker fails for the folder item with `sourceChanged` after its content is copied and removed, because `stat` then finds the object; nothing is lost.
- `LastModified` is reported with precision `.second`, `zoneKnown` true. S3 cannot set it, so `setModifiedOnWrite` and `setModified` are both false. `ETag` and storage class go into `Entry.backendSpecific`. HeadObject leaves out the storage class `STANDARD`, which the backend fills in.
- XML 1.0 cannot hold most control characters, not even escaped, so a key with one of them cannot be part of a DeleteObjects request and is deleted with DeleteObject. So is a key with a carriage return: Garage writes it unescaped in its answer, where every XML parser reads a line feed.
- DeleteObject succeeds for a missing key, so `remove` of a missing object after the HeadObject check is harmless.
- Newer AWS SDKs send CRC checksums by default, which broke several compatible stores (research note B); we never send them.
- SeaweedFS keeps listing a folder without a marker after its last object is deleted, in one case for more than 13 minutes and across a restart. The parent then still shows the folder; the backend does not hide it. `stat`, `list` and `remove` of it give `notFound` (measured with 4.59). Replace Folder and the expansion of a delete take that as removed.
- Orphaned multipart uploads cost storage. The engine drops its own upload on a restart or a cancel. One stays when the engine dies, or the answer is lost, before its id is in the journal, and when another item takes over the name of a failed one; no background sweep exists in v1.

### 7.7 Options the connection editor exposes

| Name | Type | Default |
|---|---|---|
| `s3.provider` | enum `aws`, `cloudflareR2`, `backblazeB2`, `wasabi`, `generic` | `aws` |
| `s3.endpoint` | URL | from preset |
| `s3.region` | String | from preset |
| `s3.bucket` | String | empty (list all buckets) |
| `s3.pathStyle` ("Path-style addressing") | Bool | from preset |
| `s3.sendACLHeaders` (sends `x-amz-acl: private` on uploads) | Bool | false |
| `s3.useSessionToken` | Bool | false |

There is no proxy option: S3 follows the system proxy settings (section 2.5).

### 7.8 Out of scope

Reading `~/.aws` profiles; SSO and IAM Identity Center; presigned URLs; bucket creation and deletion; versioning; storage-class changes and restore from archive tiers; ACL and policy editing; server-side encryption settings; object metadata editing (including storing modification times in metadata); checksums; objects larger than 625 GiB.

## 8. WebDAV (`WebDAVBackend`)

### 8.1 Scope

A hand-written client on `HTTPTransport`. Methods: `OPTIONS`, `PROPFIND` (depth 0 and 1), `MKCOL`, `MOVE`, `COPY`, `PUT`, `DELETE` and `GET` with `Range`. Authentication is Basic, Digest or NTLM, answered through `URLSession` authentication challenges. `LOCK` is not used.

### 8.2 Connection and authentication

The connection carries a base URL (`webdav.url`). Connecting means:

1. `OPTIONS <base>`; read the `DAV` and `Server` headers. A server that answers `405` or `501`, or sends no `DAV` header and an `Allow` header without `PROPFIND` (plain nginx `ngx_http_dav_module` without the dav-ext module) fails with `unsupported(operation: "PROPFIND")`.
2. `PROPFIND <base>` with `Depth: 0`, asking also for `quota-available-bytes`. A `401` raises an authentication challenge: the transport calls the backend's challenge hook, which sends `needCredential(password)` the first time and afterwards answers each challenge from engine memory, with credential persistence `forSession` on the connection's own ephemeral session ([security.md](security.md) section 5.5). A server that lets everybody read and wants a login only for changes (Apache `LimitExcept GET OPTIONS PROPFIND`) first challenges a later request: the link keeps the questions of the last connect that was not a reconnection for the first such password question, which the Keychain may answer, and which otherwise waits for Review like any question of work in the background; its sheet offers no Remember, because a secret is stored only when it has led to a connection. The password is then held by the file system alone, and dropped when the server refuses it, so a wrong one is not sent again; a further question, or one after a reconnection, asks nobody and fails with `authenticationFailed`. A certificate of a later handshake asks nobody either. Because of this request the first `PUT` of a session is not challenged. A server that lets everybody read challenges it all the same, and a streamed body cannot be sent again: the backend then sends `MKCOL` for the root, which exists, only to answer the challenge, and the upload fails with `serverBusy`, so that it is repeated, or with `authenticationFailed` if the `MKCOL` gets a `401` too. A Negotiate challenge is answered with `rejectProtectionSpace`, so that the server's NTLM offer is tried next. `webdav.authentication` restricts which challenge types are answered.
3. Choose the quirk profile (section 8.5).

A server-trust challenge that fails system evaluation becomes `confirmCertificate` ([security.md](security.md)). Redirects are followed only within the same scheme, host and port; any other redirect fails with `other(domain: "webdav", code: <status>, …)`.

### 8.3 Operation mapping

Collection URLs are sent with a trailing slash. Where the backend does not know the kind, the first `PROPFIND` goes without it, and once more with it after a redirect. Every path component is percent-encoded from `FileName.raw`. `Destination` headers are absolute URLs, except after a `502` (row `rename`).

| `FileSystem` operation | Requests |
|---|---|
| `list` | `PROPFIND` with `Depth: 1` and an explicit property list: `resourcetype`, `getcontentlength`, `getlastmodified`, `creationdate`, `getetag`. The 207 response is parsed as a stream with a namespace-aware parser (for truncated documents see section 8.6); the response whose href equals the request URL is dropped; entries are emitted in batches of 1,000. After an error a `PROPFIND` with `Depth: 0` tells whether the path is a file (`notADirectory`). |
| `stat` | `PROPFIND` with `Depth: 0`. |
| `openRead(offset:)` | `PROPFIND` with `Depth: 0`, because hacdias, SFTPGo and Nextcloud answer the `GET` of a folder with `200` and a page about it. Then `GET`, with `Range: bytes=<offset>-` when offset is above 0. A `200` reply to a ranged request means the server ignored the range: `unsupported(operation: "resume")`. |
| `openWrite` | `PUT` with a streamed body and `Content-Length` when `expectedSize` is known. `.create` adds `If-None-Match: *` (`412` is `alreadyExists`). nginx, rclone and SFTPGo ignore that header and replace the file (spike S11), so a `PROPFIND` with `Depth: 0` comes first, on every profile and also for `.truncate`, because it finds a folder of that name and answers a Digest challenge that is due; between the two requests another client can still create the file. From 1 MiB, `Expect: 100-continue` is set, so that a `401` or `413` arrives before the body is sent; a server that ignores it costs 5 s. `.resume` is `unsupported(operation: "resume")`. Nextcloud profile and a size of 64 MiB or more: chunked upload (section 8.5). `abort` cancels the request. After `.create` it then looks with `PROPFIND` and sends `DELETE` for a file that is not larger than what was sent, because some servers keep the part that arrived. A larger file is somebody else's: nginx and Nextcloud show an upload only when it is complete, so another client can have made one meanwhile. A smaller one of another client cannot be told from ours and goes. A `423` is tried up to five times, because SFTPGo locks the file until it has noticed the end of the upload. It does neither after `401`, `403`, `404`, `405`, `409`, `412`, `423`, `429` or `501`, which leave no part of it: a file there is somebody else's. For the answer after the last byte the server has the time that `COPY` has. |
| `createDirectory` | `MKCOL`. rclone answers `201` for a folder that exists already, so a `PROPFIND` with `Depth: 0` comes first. |
| `remove` | `PROPFIND` with `Depth: 1` on the path; if it is a collection with members, `directoryNotEmpty`; otherwise `DELETE`. A member that a listing leaves out counts too. The check exists because `DELETE` on a collection is recursive. The root cannot be removed. |
| `rename` | `MOVE` with `Overwrite: T` or `F` (`412` with `F` is `alreadyExists`), after a `PROPFIND` with `Depth: 0` on the source for its kind. With `overwrite` one on the target too: `Overwrite: T` would remove a folder with its content, so an existing folder is `isADirectory`, and a folder does not replace a file (`notADirectory`). `Overwrite: T` is sent only if that look finds a file. `Destination` leaves out the default port and has the host in lower case, like the `Host` header, because servers in Go compare the two. After a `502` the request is sent again with a `Destination` without scheme and host, and on `https` then with `http`: a proxy in front of the server can have changed the host or ended TLS. Apache refuses the first form with `400` and needs the second; hacdias and SFTPGo take the first. A form that has succeeded, or was answered with `412`, is the only one from then on. If the second request fails, the `502` counts, because the first one can have been carried out. After another answer than `400`, `412` and `502` the next request begins with that form and goes on to the others after a `400`: such an answer can come before the server looks at the header. |
| `copyWithinFileSystem` | `COPY` with `Overwrite: F`, after a `PROPFIND` with `Depth: 0`. A folder is `unsupported(operation: "copy folder")`, because the server would copy all that is in it. The server answers only at the end, so it has 120 s and one more for each 10 MB. |
| `freeSpace` | `PROPFIND` `Depth: 0` for `quota-available-bytes`. |
| `makeName` | Local: UTF-8 bytes of the NFC form, checked as in section 2.6. No request. |
| `setAttributes`, `checksum`, `trash`, `createSymlink`, `removeMany`, `resumableWriteOffset` | `unsupported`. `DELETE` on a collection is recursive on the server, but it is not offered as `removeMany`, because the engine must see every item; `bulkRemove` is false. An interrupted `PUT` leaves nothing to continue. |

If the server refuses to tell the `resourcetype` of the requested file (a `propstat` with a status other than 2xx or `404`), every operation fails with the mapping of that status. Taken for a file, a folder would be removed or replaced with its content. With `404` it counts as a file.

### 8.4 Capabilities and errors

Capabilities: section 10. `freeSpace` is true only if the connect probe returned `quota-available-bytes`. `maxConcurrentOperations` is 4 per session; connections per host as in section 7.5.

| Response | `VFSError` |
|---|---|
| `401` after the challenge was answered | `authenticationFailed` |
| `403` | `permissionDenied` |
| `200` without content on `PROPFIND` below the root | `permissionDenied`: `x/net/webdav` (hacdias) leaves out what it may not read, also if nothing else was asked for. For the root, which the connection asks for first, it is `unsupported`, as every other answer than `207` |
| `404` | `notFound` |
| `500` on `PUT` | `notFound` if a `PROPFIND` of the parent then answers `404` (nginx says no more), otherwise as in the last row |
| `405` on `MKCOL` | `alreadyExists` |
| `405`, `501` otherwise | `unsupported(operation: <method>)` |
| `409` | `notFound`, on `MOVE` and `COPY` with the target (a parent collection is missing; nginx and Apache can answer `500` instead, and rclone, hacdias and SFTPGo `403` on `MOVE`, which keep their own mapping) |
| `412` | `alreadyExists`, on `MOVE` and `COPY` with the target |
| `429`, `502`, `503`, `504` | `serverBusy`, with the time of `Retry-After` as in section 7.5 |
| `507` | `quotaExceeded` on the Nextcloud and ownCloud profiles, `insufficientSpace` otherwise |
| `207` on `DELETE`, `MOVE`, `COPY` | the mapping of the first failing status directly in a `response`; none is a success. The same in the `response` of the requested file on `PROPFIND` |
| malformed or truncated multistatus XML | `protocolViolation` |
| `URLError` values | as in section 7.5 |
| anything else, including `413`, `423` and a redirect that is not followed | `other(domain: "webdav", code: <status>, message:)` |

### 8.5 Quirk profiles

`webdav.profile` is `automatic` by default. Automatic detection, confirmed with eight servers (spike S11): a URL path containing `/remote.php/dav` or `/remote.php/webdav` selects Nextcloud/ownCloud, and `status.php` in the folder that holds `remote.php` tells the two apart (`"productname": "Nextcloud"`, or the key `extendedSupport`, which a server with a product name of its own keeps; anything else, and no answer, counts as ownCloud, which asks for less); otherwise an `X-Sabre-Version` header selects SabreDAV; otherwise a `Server` header starting with `Apache` or `nginx` selects that profile; otherwise generic (rclone, hacdias, SFTPGo). SabreDAV sends its own header only on authenticated replies and says `Server: Apache` behind Apache, so detection uses the authenticated `PROPFIND` reply, in this order.

| Profile | Behaviour that differs from generic |
|---|---|
| Generic | Whole-file `PUT`; no resume; no modification-time support. |
| Apache mod_dav | None in requests. Fixture-tested expectations: `MKCOL` on an existing collection returns `405`, a missing parent returns `409`. Bodies above 1 GiB get `413` unless `LimitRequestBody` is raised. |
| nginx (with dav-ext) | Collections must end in a slash in `MKCOL`, `DELETE`, `COPY` and `MOVE` (we always send it). `413` means the body exceeds the server's limit, 1 MiB by default. No quota properties, creation date or etag. Without dav-ext there is no `PROPFIND`, so the server cannot be browsed. |
| Nextcloud | Uploads of 64 MiB or more use chunked upload v2: `MKCOL` of an upload folder `<dav root>/uploads/<user>/<random id>`, numbered chunk `PUT`s of 32 MiB (or `size / 10,000` rounded up when larger), then `MOVE` of `.file` to the target, every request carrying the headers `Destination` and `OC-Total-Length`. With the size the server refuses a file that is over the quota at the `MKCOL`, and one with missing bytes at the `MOVE`. The user is the one in the path `remote.php/dav/files/<user>`; the older `remote.php/webdav` has no upload folder, so everything goes there in one `PUT`. With `.truncate` the target is looked at again before the `MOVE`, because a folder can have come to be there. If the answer to the `MOVE` is lost (a timeout, `502` or `504` of a proxy), the backend asks once a second whether the upload folder is gone, for as long as it would wait for the answer, and stops after 30 failed questions in a row: the server deletes it at the end, and the file is there if it has the size of the upload. After an error or `abort` the upload folder is deleted, and the target only if it is not known whether the `MOVE` made it, the mode is `.create` and it has the size of the upload. The header `X-OC-Mtime` on `PUT` and on the final `MOVE` sets the modification time; `X-OC-MTime: accepted` confirms it. A time up to the end of 1970-01-01 is not sent, because the server answers it with `500`. Without the time, or if the server does not confirm it, `finish` throws `attributesNotSet` when the file is complete, which the transfer engine turns into a warning. `507` means quota. A name that ends in `.part` is refused. The image's default limit refuses a single `PUT` above 1 GiB; chunks are not affected. |
| ownCloud | As Nextcloud but without chunked upload in v1 (its chunking variants differ). After a crash during an upload it answers `423` for that file for a while. |
| SabreDAV | None in requests. A name that is not UTF-8 is listed under the folder's own href, so a second response with that href is dropped. Its partial-update `PATCH` exists but is not used in v1. |

### 8.6 Names, timestamps, quirks

- An href in a multistatus response may be absolute or relative, and may or may not be percent-encoded or end in a slash. The backend resolves it against the request URL, percent-decodes the last path segment into `FileName.raw` and decodes that as UTF-8 for display.
- `getlastmodified` is an HTTP date in GMT: precision `.second`, `zoneKnown` true. `creationdate` is ISO 8601.
- `Depth: infinity` is never sent; many servers refuse it.
- **SFTPGo takes a backslash in a name for a slash**, so a `PUT` or `DELETE` of `a\b` works on the file `b` in the folder `a`. If the `Server` header of the first `PROPFIND` begins with `SFTPGo`, whatever the profile, every operation and `makeName` refuse such a name with `nameInvalid` before anything is sent, also as the target of `MOVE` and `COPY`. A proxy can hide or change that header, and then the danger stays.
- WebDAV has no links. nginx, hacdias and SFTPGo list a link to a file as a file, SFTPGo also a broken one and with the size of the link itself; `stat` gives the size of the target. Apache leaves links out.
- A folder that the user may not read cannot always be told from another failure: Apache closes the connection without an answer (`connectionLost`), nginx answers `500`, and SFTPGo sends the folder alone in a `207` with a text after the XML (`protocolViolation`). None of them looks like an empty folder.
- A streamed request body without a declared length is sent with chunked transfer encoding, which some servers and proxies reject or buffer. Setting `Content-Length` on a streamed `URLSession` upload avoids this on macOS: 5 GiB arrived intact on eight servers with the client at no more than 17 MiB (spike S11). On Linux `Transfer-Encoding` must also be set to a single blank, or both headers are sent (spike S8).
- `URLSession` decompresses a file that the server sends with `Content-Encoding: gzip` and fails a ranged read of it, as section 7.3 describes for S3. Every request therefore says `Accept-Encoding: identity`, and a server that compresses while it sends (`mod_deflate`) then does not. A file that is stored with a coding (`AddEncoding x-gzip .gz` in Apache) keeps the header all the same. Reading it fails with `unsupported(operation: "read file with a content encoding")`, because nothing tells whether the body was decoded: macOS leaves `application/x-tar` alone and Linux does not ([roadmap.md](roadmap.md) section 9, item 14). `COPY` and `MOVE` of such a file work.
- Parsing rules from the fixtures of spike S11: match elements by namespace and never by prefix (Apache binds `DAV:` to four); read properties only from a `propstat` with a 2xx status; accept percent-encoding in either case; treat a negative quota and the creation date 1970-01-01 as unknown (Nextcloud, ownCloud); expect folders without an etag and servers without a creation date or quota.
- An absolute href is compared by host, without regard to case; its scheme and port are ignored, because a server behind a proxy that ends TLS can write `http` or an explicit port. This is safe: only the path is used, and requests always go to the base URL. If no response matches the requested collection itself, the listing fails with `protocolViolation` instead of looking like an empty folder.
- **A `PUT` straight onto an existing file is not safe.** Refused with `413`, it empties the file on Nextcloud and SabreDAV; Nextcloud then still lists the old size. Cancelled, it leaves a partial file on SabreDAV, rclone and SFTPGo (spike S11). The engine writes to a temporary name and renames ([transfers.md](transfers.md) section 6.2), and `MOVE` behaves the same on all eight servers: `412` with `Overwrite: F`, `204` with `T`.
- On Linux only Basic is answered. FoundationNetworking never calls the challenge hook for Digest or NTLM and delivers the `401`, so both are tested on macOS only (spike S8, [testing.md](testing.md) section 20). On macOS Basic, Digest and NTLM work from inside an XPC service (spike S11; NTLM against `pyspnego` behind Apache, not a Windows server).
- A relative href is read against the request URL, as RFC 3986 says: against its parent if the URL does not end in a slash. A name that arrives unencoded is taken as it is, also with a space at the end, `?`, `#` or a `%` without two digits after it. An href on another host, outside the requested folder or without a usable name is dropped and counted, and so is a second one of the folder itself. A response without any readable property gives no entry and is counted apart.
- The properties `id`, `fileid`, `permissions` and `size` of ownCloud and Nextcloud go into `Entry.backendSpecific` as `oc:<name>`, beside `etag`.
- `XMLParser` on Linux returns `true` from `parse()` for a truncated document. The delegate's `parseErrorOccurred` and `parserError` do report it, so the WebDAV and S3 parsers treat either as failure and never rely on the return value (spike S8).

### 8.7 Options the connection editor exposes

| Name | Type | Default |
|---|---|---|
| `webdav.url` | URL, `https` or `http` | none |
| `webdav.authentication` | enum `automatic` (Basic, Digest or NTLM as the server asks), `basic`, `digest` | `automatic` |
| `webdav.profile` | enum `automatic`, `generic`, `apache`, `nginx`, `nextcloud`, `owncloud`, `sabredav` | `automatic` |

There is no proxy option: WebDAV follows the system proxy settings (section 2.5).

### 8.8 Out of scope

`LOCK` and `UNLOCK`; `PROPPATCH`; upload resume on every profile (including SabreDAV `PATCH` and resuming Nextcloud chunks); ownCloud chunking and TUS; Kerberos (Negotiate) as a supported method; client certificates; `Depth: infinity`; setting modification times after upload; checksums.

## 9. Archives (`ArchiveBackend`)

### 9.1 Scope

A read-only `FileSystem` over one archive file, using libarchive 3.8.x built as a static XCFramework with zlib, bzip2, xz and zstd ([ADR 0010](adr/0010-archives-bundled-libarchive.md)). Formats: zip, tar, tar.gz, tar.bz2, tar.xz, tar.zst and 7z; spike S9 extracted all of them byte-identically. Also RAR 4 and RAR 5, in one file or in volumes, 7z and zip in numbered parts (section 9.2, "Volumes"), ISO 9660 images and CAB. Not readable: images with UDF only, CAB split over several files, encrypted RAR, solid RAR 4, zip volumes named `.z01`, zip entries compressed with Deflate64, zstd archives made with `--long=31`, and any encrypted 7z. The module contains no archive writer: architecture.md sections 1 and 3 make archives read-only in v1, there is no "compress" `JobSpec` variant ([transfers.md](transfers.md) section 2.1), and the app has no Compress command ([ui.md](ui.md) section 14, D6). Its `FileSystemID` is `.archive(container:)`.

### 9.2 Opening

The container must be a local file. When the container `Location` is on a remote file system, the engine first downloads it into the remote cache (architecture section 7.4) and opens the cached copy. Requests and jobs share one download. While an archive is open, a listing that the app asks for looks at the container on the server and downloads it again if its size or date has changed; any other request uses the copy as it is, and downloads it only if it has gone. If the server cannot be asked, such a listing fails with that error, although the copy is there, while jobs and single entries are still served from the copy. An archive that is opened anew (the first use, after the pool has dropped it, after a restart) goes by the rules of the cache ([transfers.md](transfers.md) section 15): it is compared by size and date, and downloaded each time if the server gives no date. Opening builds an **index**: one record per entry with path bytes, kind, size, modification time, mode, owner and group, link target and the entry's ordinal position in the archive.

- zip and 7z keep a directory of their contents, so the index is built by reading headers only.
- tar formats are streams: the index requires decompressing the whole archive once. The index is therefore cached as one file per archive under `~/Library/Caches/org.crusell.cleanerfiles/ArchiveIndex/`, named with the SHA-256 of the container's absolute path, size, modification time and file number. The file is a version number followed by length-prefixed binary records. A cached index is used when its name matches; stale files are removed by the cache size cap. A file that is truncated or damaged is ignored and the index built again, and so is an index with converted local times (from a zip) that was made in another time zone. The index of an archive that changed while it was read is not saved.
- While a streaming index is being built, `list` of the browse session yields batches as entries are discovered, so the pane fills progressively: after 1,000 entries, or after 100 ms when they come slowly.
- An index is built once for all who need it. It is building, complete or failed, and everyone who waits learns of new entries and of the end: in the browse session `list` goes on from its last entry and `stat` answers as soon as the entry is there. `openRead`, and in the transfer session `list` and `stat` too, wait for the complete index, because a later entry can replace an earlier one: a job must get each name once, and as the complete archive has it. When the last one who waits is cancelled, the building stops. After a failure the next operation starts again.
- Every operation compares the container with the state that was indexed (path, size, modification time, file number), and a changed container is indexed again. A source that was opened before the change fails with `protocolViolation` when it next has to look for its entry.

Reaching one member costs time as well: the last member of a 10 GB tar.zst took up to 28 s, of a 2 GB zip 1 to 2 s (spike S9). Opening an archive and opening a member therefore show progress and can be cancelled. A cancelled caller goes on at once. The work behind it stops soon after, except in a solid 7z: there libarchive unpacks everything before the member in one call, and other reads of the same session wait for that. The other session has its own reader and would go on, but the engine reads only with the transfer session: a preview during an extraction waits for the item that runs.

**Locale**: the thread that calls libarchive has a UTF-8 character locale (`newlocale` with `LC_CTYPE_MASK`, then `uselocale`); in the default C locale non-ASCII names come back as `NULL` or damaged. The process locale stays unchanged.

Path handling: a leading `/` and `.` components are removed; an entry with a `..` component, or with a name that libarchive cannot give, is skipped and counted, and the number is logged; missing parent folders are synthesised; when a path occurs twice the later entry wins. A later file or link replaces a folder and what is in it, and an entry below a file or link replaces that by a folder. While the index is being built, `list` of the browse session can therefore give a name twice, and the later one counts. A pane keeps the first, because servers may repeat names: it shows the earlier entry until the next listing after the index is complete. A hard link is what its target was at that point of the archive, with the same size and content. libarchive gives names as C strings, so a name with a NUL byte is cut there and not skipped. The files in which macOS keeps attributes (`__MACOSX/`, `._name`) are listed like any other; libarchive would hide them.

**Volumes**: opening any file of a set opens the whole set, and its container is the first file. The sets are `name.part1.rar`, `name.part2.rar`… (any number of digits); `name.rar`, `name.r00` to `name.r99`, `name.s00`…; and `name.7z.001` or `name.zip.001`, `.002`…. The files are found by listing the container's folder, ignoring case, and passed to libarchive in order. A gap in the numbers, or a missing first file, gives `notFound` with the name of the missing file; a missing last file shows only when reading reaches it. A remote set is downloaded completely. The name of the cached index covers the size and modification time of every file in the set.

Encrypted RAR gives `unsupported(operation: "encrypted RAR")`. It is recognised from the entry's encryption flag, because an encrypted RAR 4 otherwise looks damaged ([ADR 0010](adr/0010-archives-bundled-libarchive.md)).

Encrypted zip: when libarchive asks for a passphrase the backend sends `needCredential(archivePassword)`, which names the archive's `FileSystemID`: an archive on the Mac has no connection. A wrong password is asked for again up to three times, then `authenticationFailed`. AES zip entries are decrypted with the system's CommonCrypto (spike S9). A wrong password can pass the first check and fail later: about 1 in 256 with ZipCrypto (`ZIP bad CRC`), very rarely with AES (`ZIP bad Authentication code`). On an encrypted entry both texts mean "probably the wrong password", not a damaged archive, and so does any other failure except a truncated archive or an unsupported method. When a part of the entry has been delivered already, the read cannot start again: it fails with `authenticationFailed` at once, and the password is forgotten; a source that has delivered something keeps the password it started with. The password is kept in memory as long as the archive's file system, for all its entries and both sessions. One question is open at a time: another read that needs the password waits for the answer, and asks itself when that question was cancelled. The target of an encrypted symbolic link is never used: with ZipCrypto libarchive returns ciphertext for it without an error, and with AES the entry fails. libarchive cannot read encrypted 7z; it gives `unsupported(operation: "encrypted 7z")`, recognised by the message text, because the error number is -1 for every such failure.

### 9.3 Operation mapping

| `FileSystem` operation | Behaviour |
|---|---|
| `list` | From the index, in archive order, in batches of 1,000. The transfer session waits for the complete index first. Of an archive that is damaged or cut off, the browse session gives the entries before the damage and then the error; reads and copies need the complete index and fail. |
| `stat` | From the index; the transfer session waits for the complete one. Symbolic links are followed inside the archive, also on the way to an entry; an absolute target, or one that leads out of the archive, is `notFound`. |
| `openRead(offset:)` | Each session keeps one libarchive reader, on a thread of its own. If the wanted entry's ordinal is at or after the reader's position, the reader skips forward to it; otherwise it reopens the archive and skips from the start. `offset` bytes of the entry are read and discarded. All of this happens at the first `read`, not in `openRead`. Several sources can be open; when they take turns, each turn may reopen the archive. More data than the declared size is `protocolViolation`, and nothing beyond that size is delivered. |
| `openWrite`, `createDirectory`, `remove`, `removeMany`, `rename`, `setAttributes`, `createSymlink`, `copyWithinFileSystem`, `trash` | `readOnly` |
| `makeName` | `readOnly`: no name is ever created inside an archive. |
| `checksum`, `freeSpace`, `resumableWriteOffset` | `unsupported` |

Because the reader only moves forward cheaply, extracting many entries from a tar stream is fast only in archive order. `list` yields archive order so that a tree walk requests entries mostly in that order.

### 9.4 Capabilities, errors, names, timestamps

Capabilities: section 10. The pool for an archive is one browse session, for the listings and single entries that the app shows, and one transfer session (`ArchiveFS.transferSession()`), for everything that reads, plans or counts. They share the index and the password, and each has its own reader. `ArchivePool` keeps open the archives that active jobs name and the four others that were used last; closing one forgets its password. A failure to open an archive on a server is remembered for the jobs that name it until a request opens the archive, the connection comes back, or no active job names it any more ([transfers.md](transfers.md) section 4.1). An archive inside an archive is refused.

| Condition | `VFSError` |
|---|---|
| any mutating operation | `readOnly` |
| `ARCHIVE_FAILED` for one entry | that entry is marked unreadable; the ones after it are still read |
| unrecognised or damaged archive (libarchive fatal error) | `protocolViolation(detail: <libarchive message>)` |
| wrong password three times, including the two late forms of section 9.2 | `authenticationFailed` |
| unsupported compression or encryption method; an archive inside an archive opened as a folder | `unsupported(operation:)` |
| path not in the index | `notFound` |
| container missing or unreadable | `notFound` / `permissionDenied` |
| anything else | `other(domain: "libarchive", code: <archive_errno>, message:)` |

Names: entry names are kept as raw bytes. On Apple platforms libarchive converts names declared as Unicode (flagged zip, 7z, pax tar) to decomposed form, and no public option turns this off; the build therefore applies the five-line patch `scripts/keep-names.patch` (from spike S9). Without it `raw` would not be the archive's bytes. A backslash in an ASCII zip name arrives as `/`. Display decoding is UTF-8 when the zip entry has the UTF-8 flag or the bytes are valid UTF-8; otherwise CP437 for zip and ISO 8859-1 for other formats. Timestamps: zip stores local time with 2-second resolution and no zone (precision `.second`, `zoneKnown` false) unless an extended timestamp field is present; tar and 7z give `.second`, `zoneKnown` true. libarchive does not say which of the two times of a zip entry it returns, so the index reads the extra fields of the zip's directory itself: the NTFS field first, else the last of the extended timestamp and the older Unix field, as libarchive does. A backslash is only turned into `/` in a zip name without `/`. A zip without owners has none in the index, although libarchive gives 0.

### 9.5 Options and out of scope

No connection editor options. Out of scope: creating archives in any format; writing into or modifying archives; nested archives; XAR and other formats libarchive can read; encrypted 7z and encrypted RAR; choosing the name encoding by hand; parallel extraction.

## 10. Capabilities matrix

"ext" means the value depends on a server extension or `FEAT` line named in the protocol section. The rows are every field of `Capabilities` in architecture section 4.4. Remote backends return the same value from `capabilities(at:)` for every path, except `readOnly` for the root of S3; the values for local volumes are in [local-files.md](local-files.md) section 12.

| Capability | SFTP | Legacy SCP | FTP/FTPS | S3 | WebDAV | Archive |
|---|---|---|---|---|---|---|
| `caseSensitive` | true | true | true (false for `Windows_NT`) | true | true | true |
| `resumeRead` | true | false | ext (`REST STREAM`) | true | true | true (by skipping) |
| `resumeWrite` | true | false | true | true (multipart) | false | false |
| `atomicRename` | ext (`posix-rename`) | false | false | false | false | false |
| `sinkPublishesAtomically` | false | false | false | true | false | false |
| `bulkRemove` | false | false | false | true (DeleteObjects) | false | false |
| `copyWithinFileSystem` | ext (`copy-data`) | false | false | true | true | false |
| `checksums` | none | none | ext: the algorithms of `HASH` that are `ChecksumAlgorithm` cases, `crc32` for `XCRC`, `md5` for `XMD5`, `sha1` for `XSHA1`, `sha256` for `XSHA256` | none | none | none |
| `setModifiedOnWrite` | true | true (`scp -p`) | ext (`MFMT`) | false | Nextcloud and ownCloud profiles (`X-OC-Mtime`) | false |
| `setModified` | true | true (`touch`) | ext (`MFMT`) | false | false | false |
| `posixPermissions` | true | true | if `UNIX.mode` is among the facts of `MLST`; for a server that lists no facts, if `SYST` says Unix. False for SFTPGo | false | false | false |
| `symlinks` | true (SFTPGo shows links and makes none, section 4.4) | true | false (links in Unix listings are shown as `Kind.symlink`, but FTP cannot create one) | false | false | true (read only) |
| `trash` | false | false | false | false | false | false |
| `freeSpace` | ext (`statvfs`) | if `df -Pk` works | false | false | if quota property present | false |
| `maxConcurrentOperations` | 8 | 1 | 1 | 4 | 4 | 1 |
| `readOnly` | false | false | false | false; true for the root, whose entries are buckets | false | true |
| `limited` | false | true | false | false | false | false |

## 11. Build versus bring

"Build" means code we write and maintain; "bring" means a dependency. Sandbox compatibility matters only if a Mac App Store build is ever wanted (it is out of scope for v1). Binary sizes are estimates from the research notes and were **not measured**, except for archives and FTP.

| Protocol | Decision | Maintenance | Sandbox compatibility | Performance | Licence | Binary size | Build complexity |
|---|---|---|---|---|---|---|---|
| SSH transport | Bring: system `/usr/bin/ssh` as a subprocess | Apple ships security fixes; we track behaviour changes per macOS release | Poor: a sandboxed process cannot usefully run system `ssh` or read `~/.ssh`. The libssh fallback would be compatible. | Native OpenSSH cryptography; one process per channel | Not linked, ships with macOS | none | none |
| SFTP | Build: own version 3 codec | Ours; the protocol is frozen and small (about 20 message types) | Good (pure Swift) | Pipelining under our control; target within 10% of `/usr/bin/sftp` (spike S4) | own | well under 1 MB | pure Swift |
| Legacy SCP | Build: scp records plus shell parsing | Ours; fragile by nature (shell output) | Same as SSH transport | One round trip per file; no pipelining | own | negligible | pure Swift |
| FTP/FTPS | Build the client; bring SwiftNIO and a fork of swift-nio-ssl | Ours, plus rebasing a small patch on each upstream swift-nio-ssl release | Good | Session-oriented, parallel control connections | Apache-2.0 | about 5 MB (NIO plus BoringSSL, stripped probe of S3) | SwiftPM only; BoringSSL compiles from source |
| S3 | Build: SigV4 and about 16 operations on `URLSession` | Ours; small, stable surface | Good | `URLSession`; parts buffered in memory | own | smallest | none |
| WebDAV | Build: on `URLSession` | Ours; quirk profiles grow with fixtures | Good | `URLSession` | own | none | none |
| Archives | Bring: libarchive 3.8.x with xz, zstd, zlib, bzip2 | Upstream releases; we rebuild and re-pin | Good (static library) | Native C; streaming formats cost a full pass to index | BSD-2-Clause (dependencies BSD, public domain, zlib) | under 0.5 MB linked (measured in S9) | script building a static XCFramework |

## 12. Per-protocol option index for the UI document

Sections 3.7, 4.7, 6.9, 7.7 and 8.7 hold the option tables. Common fields are in section 2.1. Legacy SCP and archives add no options of their own. SMB's one option is in section 2.1.

## 13. Spikes

Each spike is a throwaway experiment that answers one question before implementation depends on the answer. Identifiers are fixed and shared with [roadmap.md](roadmap.md). S1, S2, S3, S8, S9, S10 and S12 have run (2026-12-28): S1, S8 and S12 passed with changes, S2 is open, S3 confirmed the TLS stack, whose fork now exists, but its server tests must be repeated with the fork (`M5-T01`), S9 is partly done, and S10 passed on local servers but is open for R2 and for a session token at AWS (AWS and B2 were tried in `M6-T07`). The results are in ADRs [0005](adr/0005-ssh-system-openssh-own-sftp-codec.md), [0006](adr/0006-legacy-scp-reduced-mode.md), [0007](adr/0007-ftp-own-client-nio-forked-nio-ssl.md), [0008](adr/0008-s3-handwritten-sigv4.md), [0010](adr/0010-archives-bundled-libarchive.md) and [0014](adr/0014-test-infrastructure.md) under "Spike result", and the sections above already contain the corrections.

| ID | Question | Method | Pass criteria | If it fails |
|---|---|---|---|---|
| S1 | Can the hardened, Developer ID signed XPC engine drive `/usr/bin/ssh` entirely through `cfm-askpass`, and tell every failure apart? | Build the engine skeleton and `cfm-askpass`. Connect to five targets: password; encrypted Ed25519 key; agent selected by `IdentityAgent`; keyboard-interactive one-time code; `ProxyJump` with a FIDO key. Record prompt strings, `SSH_ASKPASS_PROMPT` values, standard error and exit status for wrong password, unknown and changed host key, timeout and network drop. Confirm: no `DISPLAY` needed, socket appears only after authentication, `RemoteCommand=none` behaviour, `~/.ssh/config` with `Include` is read, ControlMaster survives sleep and wake or fails cleanly. | All five connect with no terminal; each failure maps to one row of section 3.6; cancel reaches `ssh` within 1 s. | Adjust the tables of sections 3.3 and 3.6 for string differences. If prompts cannot be driven at all, switch `SSHChannelProvider` to libssh 0.12.x as an LGPL dylib with OpenSSL ([ADR 0005](adr/0005-ssh-system-openssh-own-sftp-codec.md)). |
| S2 | Can `ssh` started by the engine reach agent sockets inside another team's container on macOS 27 (1Password, Secretive)? | From the real XPC engine on macOS 27.0 and 27.2: log in with the 1Password agent and with Secretive, through `IdentityAgent` and through `ssh.agentSocketPath`. Note any prompt or silent denial. Also check that the app's `SSH_AUTH_SOCK` reaches the engine. | Both agents sign without the user granting extra access, or with one documented grant in Privacy & Security. | Document the required grant in the connection editor and in help; detect the denial (agent offers no keys, socket connect fails) and show that instruction. |
| S3 | Does the forked swift-nio-ssl resume the control connection's TLS session on data connections, and is a fork needed at all? | Patch swift-nio-ssl to expose session get and set. Against vsftpd (`require_ssl_reuse=YES`), ProFTPD (default) and Pure-FTPd in containers, with TLS 1.2 only and TLS 1.3 only: list, and upload and download 1 GB. Repeat with plain `NWConnection` (resumption and tickets enabled) and with libcurl built against OpenSSL. Check trust evaluation against the system store. | Forked swift-nio-ssl: no `425` or `522` on all three servers in both TLS versions. | If `NWConnection` also passes everywhere, reconsider dropping BoringSSL (new ADR). If the fork fails, fall back to libcurl with OpenSSL for FTPS transfers ([ADR 0007](adr/0007-ftp-own-client-nio-forked-nio-ssl.md)). |
| S4 | Is our SFTP codec over pipes as fast as `/usr/bin/sftp`, and correct across rekeying? | Minimal codec (init, open, read, write, close, readdir, limits) with 64 outstanding requests. Compare with `/usr/bin/sftp` on a 5 GB file on a LAN, the same with 80 ms added latency, 20,000 small files, and with server `RekeyLimit 1M`. | Within 10% of `/usr/bin/sftp` on the two large-file runs; checksums match on the rekey run. | Tune request size and outstanding window; move pipe I/O off actors. If the pipe or the `ssh` channel window is the limit, open several channels per file, or use the libssh fallback. |
| S8 | Do the portable modules build and pass unit tests on Linux arm64 with Swift 6.4? | Build every module that architecture section 3 marks portable (`VFS`, `Diagnostics`, the portable core of `LocalFS`, `SSHTransport`, `SFTPBackend`, `SCPBackend`, `FTPBackend`, `HTTPTransport`, `S3Backend`, `WebDAVBackend`, `TransferEngine`, `SyncEngine`, `EngineProtocol`, `TestSupport`) in a Linux container. Exercise on FoundationNetworking: streamed uploads with `Content-Length`, authentication challenges (Basic, Digest, NTLM), the XML parser, SQLite through the `CSQLite` system-library target, and spawning `ssh`. | All build; every feature either works or is recorded as a named macOS-only test. | Mark the failing feature macOS-only behind `#if`, run its tests on the macOS runner, and note the gap in [testing.md](testing.md). |
| S9 | Can we build, sign and notarise libarchive as a static XCFramework, and is browsing large streaming archives acceptable? | `scripts/build-libarchive.sh` producing arm64 libarchive 3.8.x with xz, zstd, zlib, bzip2; link into the engine; notarise. Index a 10 GB tar.zst and a 100,000-entry zip: measure index time, memory, index file size and single-entry extraction. Run a fixture set: CP437, Shift-JIS and GBK zips, an AES zip, a solid 7z, an encrypted 7z. | Notarisation passes; the tar.zst index builds in under 60 s with under 500 MB resident memory and reloads from cache in under 1 s; the zip lists in under 1 s; the AES zip opens with CommonCrypto only. | Over the memory limit: store the index in SQLite (needs an architecture change to `ArchiveBackend`'s imports). AES unavailable: document encrypted zip as unsupported or add a crypto library by ADR. Build trouble: evaluate a pinned third-party XCFramework. |
| S10 | Does the hand-written signer work everywhere, and is multipart resume correct? | Validate the signer against AWS's published SigV4 test suite; run every operation of section 7.1 against SeaweedFS, Cloudflare R2, Backblaze B2 and AWS, including keys with spaces, `+` and non-ASCII characters and a session token. Kill a 2 GB upload midway, resume through ListParts, compare size and content. Copy an object over 5 GiB with UploadPartCopy. | All operations pass on all four; the resumed object is identical; preset defaults of section 7.2 are confirmed or corrected. | Fix per-provider quirks in presets. If the signer or XML handling proves a lasting burden, adopt Soto for S3 ([ADR 0008](adr/0008-s3-handwritten-sigv4.md)). |
| S11 | Does one `PROPFIND` parser handle real servers, and do large uploads work? | Capture `PROPFIND` depth 0 and 1 responses as fixtures from Nextcloud, ownCloud, Apache mod_dav, nginx with dav-ext, SabreDAV and `rclone serve webdav`. `PUT` a 5 GB file to each with a streamed body; record whether `Content-Length` is sent and memory stays flat. Test Nextcloud chunked upload v2, `X-OC-Mtime`, profile detection, and Digest and NTLM challenges from inside the engine. | All six fixture sets parse to the same entries; 5 GB uploads succeed on all six with flat memory. | If a server does not accept a streamed body with `Content-Length` (`URLSession` can send one, spike S8), spool the upload to a temporary file in the engine cache and use a file upload task. Adjust profile detection rules. |
| S12 | Is `ls` output from small systems parseable enough to ship legacy SCP mode in v1? | Containers with BusyBox (ash, BusyBox `ls`) and Dropbear without `sftp-server`, plus a GNU and a BSD userland. Run the probe; list folders containing names with spaces, quotes, non-ASCII bytes, symbolic links and devices; upload and download with `scp -t` and `scp -f`; run every command of section 5.3. | Every entry except names with newlines is listed correctly on all four; transfers are byte-identical; each error maps to the right row of section 5.6. | Narrow the mode (for example require the GNU variant, or add a `cat` fallback when `scp` is missing) or move legacy SCP out of v1 ([ADR 0006](adr/0006-legacy-scp-reduced-mode.md)). |

## 14. Decisions made while writing

Approved by the product owner on 2026-12-28.

These choices were not settled by the approved decisions. Each takes the simplest option.

1. **ControlPath**: in the runtime directory of security.md section 5.6, file names of at most 16 characters; SSH connections are refused if the path would exceed 86 bytes. **Quick-connect URL schemes** map to protocols as in section 2.2 (`ftps://` is explicit unless the port is 990).
2. **Forced `ssh` options** beyond those security.md requires: `ControlMaster`, `ControlPath`, `BatchMode=no`, `ClearAllForwardings=yes`, `PermitLocalCommand=no`, `ConnectTimeout`, `NumberOfPasswordPrompts=3`, `ServerAliveInterval`, `ServerAliveCountMax`, `LogLevel=INFO`, `ForkAfterAuthentication=no`, `RemoteCommand=none` on the master and on channels, and `ProxyCommand=/usr/bin/false` on channels always override `~/.ssh/config`. They travel in a generated `-F` file so that they reach a jump host's `ssh` (section 3.2).
3. **User-typed names**: the backend encodes them (normalisation form C, backend encoding) in `makeName`. Resolved: see architecture.md section 4.3.
4. **Connection-phase failures**: host not found and connection refused map to `hostNotFound` and `connectionRefused`. Resolved: see architecture.md section 4.5. Network unreachable and no route to host still map to `other(domain: "network", …)`.
5. **Failed resume** is always `unsupported(operation: "resume")`, and a resume offset must equal the remote size exactly (SFTP, FTP) or the sum of complete parts (S3).
6. **S3 resume offset discovery** uses `resumableWriteOffset`. Resolved: see architecture.md section 4.3.
7. **Bulk delete**: S3 DeleteObjects is offered as `removeMany` behind `Capabilities.bulkRemove`. Resolved: see architecture.md sections 4.3 and 4.4. WebDAV's recursive `DELETE` is not offered as a bulk path.
8. **`remove` on WebDAV and S3** checks that a folder is empty first, at the cost of an extra request, because the native delete is recursive (WebDAV) or silent (S3).
9. **S3 folder rename** is `unsupported`; the transfer engine must copy and delete objects itself.
10. **S3 uploads** buffer each part in memory and sign the payload hash; part size 16 to 64 MiB; objects above 625 GiB are refused.
11. **S3 connection test** uses the optional `s3.bucket` instead of ListBuckets when set. All non-AWS presets default to path-style addressing. `s3.sendACLHeaders` sends `x-amz-acl: private`.
12. **WebDAV**: no upload resume on any profile; Nextcloud and ownCloud report `setModifiedOnWrite` true and `setModified` false, because only `WriteOptions.modified` is honoured (`setAttributes` cannot change times); redirects to another origin are refused; ownCloud gets no chunked upload.
13. **FTP**: `ftpsExplicit` never downgrades to plain FTP; `PROT P` only; `FEAT` once after login; `abort` closes the data connection instead of sending `ABOR`; active mode advertises the local address only; the `PASV` reply address is always ignored and TLS 1.2 is the fixed minimum, both as security.md requires; only the Unix, NT and MLSx parsers are ported; `LIST` times use a per-connection time zone defaulting to UTC.
14. **Proxies**: none for FTP; no editor field for SSH beyond a jump host; HTTP backends follow the system proxy settings and have no per-connection proxy in v1 (architecture section 3).
15. **Legacy SCP**: commands run under `sh -c`; uploads need a known size; no `cat` fallback when `scp` is missing; the listing variant is probed in the order GNU, BSD, BusyBox, plain (section 5.5); `ssh.fallBackToSCP` defaults to true.
16. **SFTP**: numeric owner ids only; `fsync` off by default; 64 requests or 8 MiB outstanding; `remove` tries `REMOVE` before `LSTAT`; `SYMLINK` backs `createSymlink`, with the argument order chosen by server family; `hardlink` exists in the codec but is unused.
17. **Archives**: remote containers are downloaded whole before opening; index cache is a flat binary file, loaded into memory; one transfer session; display encoding chosen automatically (CP437 for zip, ISO 8859-1 otherwise); the module has no archive writer, because archives are read-only in v1.
18. **Pool behaviour**: a connection with a terminal is exempt from idle disconnect between `terminalOpened` and `terminalClosed`; a reconnection attempt stops, instead of asking, when it needs a host-key or certificate decision; back-off 1, 2, 4, 8, 16, 30 s with 20% variation; a refused extra session lowers the cap for the connection's lifetime; idle disconnect after 30 minutes; one global keep-alive interval of 30 s for SSH and FTP.
19. **`ChecksumAlgorithm`** is `crc32`, `crc32c`, `md5`, `sha1`, `sha256` (architecture section 4.5); no remote backend offers `crc32c` in v1. **`Timestamp` precision** includes `.nanosecond`, but no remote protocol in v1 reports times finer than a second, so every remote backend reports `.second` or coarser.
20. **FTP reports `symlinks` false**, because `Capabilities.symlinks` gates `createSymlink` and FTP has no command for it; links in listings are still shown as links. **`listSSHConfigHosts`** returns only literal `Host` patterns (section 3.4).
