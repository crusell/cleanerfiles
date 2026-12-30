# 0007: Own FTP/FTPS client on SwiftNIO with forked swift-nio-ssl

## Status

Accepted, 2026-12-28, confirmed the same day by spike S3 with a locally patched swift-nio-ssl ("Spike result"). The fork was created the same day, with the product owner's approval ([roadmap.md](../roadmap.md) section 6, Q12).

## Context

The product supports FTP, explicit FTPS (`AUTH TLS` on the normal port) and implicit FTPS (TLS from the first byte, port 990).

FTP uses two kinds of TCP connection: one control connection for commands, and a new data connection for each listing or file.
In FTPS both are encrypted.
To stop an attacker from hijacking a data connection, common servers require the data connection to resume the TLS session of the control connection.
vsftpd's `require_ssl_reuse` defaults to YES, and ProFTPD's mod_tls requires reuse unless `NoSessionReuseRequired` is set.
A client that cannot do this gets `425` or `522` replies and cannot list or transfer.

Resuming a specific session on a second connection needs an API to take the session from one connection and give it to another.
Network.framework has no such public API: the macOS 27 SDK headers offer only on/off switches for resumption and tickets, and nothing that exports or injects a session.
Developer forum reports describe FTPS servers refusing Network.framework clients for this reason; those reports were read only as search snippets, but spike S3 measured the same refusal.

A file manager also needs a session-oriented client: a persistent control connection, capabilities driven by `FEAT`, `MLSD`, arbitrary commands, per-server quirk handling, cancellation and a keep-alive policy.

## Decision

1. `FTPBackend` is our own FTP client, built on SwiftNIO.
2. TLS comes from a fork of swift-nio-ssl (`crusell/swift-nio-ssl`, branch `session-resumption`) that adds reading a client session and setting it on a new connection. Every data connection offers the session of its own control connection; sessions are never shared between control connections. swift-nio-ssl bundles BoringSSL, where the needed functions already exist.
3. Explicit FTPS (`AUTH TLS`) and implicit FTPS (port 990) are both supported, with `PBSZ 0` and `PROT P`.
4. Passive mode first: `EPSV`, then `PASV`; the address in a `PASV` reply is always ignored and the control connection's peer address is used, which covers servers behind NAT and removes PASV redirection ([security.md](../security.md) section 4.2). Active mode (`EPRT`, then `PORT`) is a per-connection option.
5. `MLSD` is preferred for listings. The fallback is `LIST`, parsed with parsers ported from Apache Commons Net (Apache-2.0).
6. UTF-8 is negotiated through `FEAT` and `OPTS UTF8 ON`; a per-connection legacy encoding, when set, takes its place.
7. Resume uses `REST` and `APPE`. Times use `MDTM` and `MFMT`. Permissions use `SITE CHMOD`. Verification uses `HASH`, `XCRC`, `XMD5` or the `XSHA` commands when offered.
8. `NOOP` keep-alive runs on the control connection while idle and during long transfers.
9. Binary mode always; there is no ASCII mode in v1. FXP (server-to-server transfer) is out of scope for v1.

The command-level detail is in [protocols.md](../protocols.md) section 6.

## Alternatives rejected

- **Network.framework (`NWConnection`)**: it offers no TLS session to a different port, so strict servers refuse the data connection (measured in S3). `AUTH TLS` is possible with an `NWProtocolFramer` placed under TLS, so it is not a reason. A listener cannot act as TLS client on an accepted connection, which active-mode FTPS requires. Portable modules may not import it either ([architecture.md](../architecture.md) section 3).
- **libcurl (8.24.0)**: transfer-oriented rather than session-oriented. Listings come back as raw `LIST` text with no general parser and no `FEAT` API, so most of the client logic would still be ours. Since curl 8.15.0 removed Secure Transport it needs OpenSSL or a similar library, which means a C build pipeline for two libraries and a duty to track their vulnerabilities. A session-reuse regression specific to Apple trust verification was fixed only in December 2026, and the fix is not in 8.24.0; a fallback build needs a later release or that patch.
- **The system libcurl (8.7.1, Secure Transport)**: nearly three years old, patched by Apple, changing with OS updates, and the subject of a session-reuse failure report.
- **Existing Swift FTP libraries**: unmaintained. FileProvider's last release was in 2019 and rebekka's last push in 2021. swift-nio-ftp was one week old with three commits when checked.
- **Upstream swift-nio-ssl without a fork**: version 2.39.1 exposes no client session reuse, and no upstream issue or pull request about it was found.

## Consequences

Good:

- FTPS works against servers that require session reuse, which is the default for vsftpd and ProFTPD.
- The client is session-oriented and under our control: quirks, keep-alive, cancellation within one second, and several control connections for the transfer pool.
- Pure SwiftPM with Apache-2.0 dependencies and no separate C build; BoringSSL compiles as part of swift-nio-ssl.
- Upgrading a live connection to TLS and acting as TLS client on an accepted connection are natural in NIO pipelines.
- The module is portable, so protocol tests run against containers on Linux.

Bad:

- We carry a fork. Each upstream swift-nio-ssl release, including security releases, must be merged promptly. Offering the patch upstream is the way to end this. Upstream made 14 releases in 2026, and the patch would have needed at least one manual rebase in that year.
- The engine contains a second TLS stack (BoringSSL) beside the system one, about 5 MB with NIO (the stripped arm64 probe of S3 is 5.0 MB in total).
- Trust evaluation and certificate exceptions must be wired through swift-nio-ssl's verification callback, which does not run on a resumed connection ([security.md](../security.md) section 7.1). Without a callback it uses the system trust evaluation on macOS (verified in S3).
- Client certificates from the Keychain would need a custom key bridge; they are out of scope for v1.
- We own the listing parsers and every server quirk. `LIST` output has no standard.
- A download over TLS must end with close_notify, or it is `connectionLost`, also when every byte has arrived ([protocols.md](../protocols.md) section 6.3). A server that does not send it cannot be downloaded from over FTPS; vsftpd 3.0.5 sends it.
- `NOOP` during transfers confuses some servers; the reply parser must tolerate late replies, and the option can be turned off per connection.

## Spikes

- **S3**: patch swift-nio-ssl; test list plus 1 GB upload and download on vsftpd (`require_ssl_reuse=YES`), ProFTPD and Pure-FTPd, with TLS 1.2 only and TLS 1.3 only. Run the same matrix with plain `NWConnection` and with libcurl on OpenSSL. Pass is no `425` or `522` anywhere with the fork. If `NWConnection` also passes everywhere, dropping BoringSSL is reconsidered in a new ADR. If the fork fails, libcurl with OpenSSL becomes the FTPS transfer path.

Details: [protocols.md](../protocols.md) section 13.

## Spike result

**S3, 2026-12-28: the decision stands; the roadmap task is still open.** macOS 27.2, arm64, Swift 6.4; servers in containers on loopback. An independent second run from a clean folder again passed 18 of 18. Report: `spikes/S03-ftps-reuse/RESULT.md`.

Stack: swift-nio-ssl 2.39.1 (`9a4d939cb1e6870fcf16a0d447e243b0aaf9aa60`) plus a patch of +96/-1 lines in 5 files, with swift-nio 2.106.1. The fork is `crusell/swift-nio-ssl`, branch `session-resumption`, revision `81456e4407b53387452ae7e07fb82eb8c76fa587`. It differs from the patch that was measured in the session cache mode (below), refuses a session received with another `NIOSSLContext`, delivers sessions in their own event loop turn, releases the callback on close, and has unit tests; the FTPS server matrix has not been repeated with it.

List, upload 1 GiB and download 1 GiB over explicit FTPS with `EPSV`, on TLS 1.2 only and TLS 1.3 only:

| Server | Patched swift-nio-ssl | `NWConnection` | curl 8.24.0 with OpenSSL 3.6.0 | No session offered |
|---|---|---|---|---|
| vsftpd 3.0.5 (`require_ssl_reuse=YES`) | 6/6, resumed | 0/6, `522` | 6/6 | refused, `522` |
| ProFTPD 1.3.8c (default) | 6/6, resumed | 0/6, `425` | 6/6 | refused, `425` |
| Pure-FTPd 1.0.50 | 6/6; resumed on TLS 1.2, no session issued on TLS 1.3 | 6/6 after a fix to the probe | 6/6 | allowed |

Consequences:

- `NWConnection` is rejected because it offers no session to the data port. curl with OpenSSL (18/18) stays the fallback.
- A `226` reply does not prove a complete upload: Pure-FTPd sent it for files that were cut short. The cause was the probe, which cancelled the connection right after its last send. Our client never closes a data connection before the sent data is flushed, and it compares the remote size after every `STOR` ([protocols.md](../protocols.md) sections 6.3 and 6.4).
- ProFTPD refuses a session that came from another control connection; vsftpd accepts it, and so does Pure-FTPd on TLS 1.2.
- The first and the newest session of a control connection both worked for 50 listings in a row, and after 330 s kept alive with `NOOP`.
- The certificate callback runs on the control connection and not on a resumed data connection. It runs again when the server does not resume.
- The patch applies to 2.39.0 and 2.39.1 with `git apply`, to 2.38.0 only with `patch(1)`, and not to the tested releases 2.36.0 to 2.37.8.
- The measured patch set the client-only session cache mode on every context, server contexts included. The fork sets `SSL_SESS_CACHE_BOTH` instead: a context can serve both roles, "both" keeps the default server caching, and BoringSSL never stores client sessions itself. A unit test checks this.
- Four tests of `SecurityFrameworkVerificationTests` fail in the fork and equally in the unchanged release 2.39.1 (macOS 27.2.1). The cause was not looked into.

Open:

- The ProFTPD and Pure-FTPd columns have not been repeated with the fork's revision.
- Untested: active mode and `PASV` over TLS against a real server; FileZilla Server and IIS; real networks and NAT; sessions older than 330 s and expired ones; several control connections transferring at once; fault F12 with a reset; the curl failure with Apple trust verification itself.

**`M5-T08`, 2026-12-30**: `Integration_FTP_SessionReuse` listed, uploaded and downloaded 64 MiB with the fork's revision against vsftpd 3.0.5 through toxiproxy: with `require_ssl_reuse=YES` on TLS 1.2, TLS 1.3 and implicit FTPS (1.2 and 1.3), every data connection resumed; with `require_ssl_reuse=NO` and no session offered, after a full handshake. After it has refused a data connection for its session, vsftpd closes the control connection.

## Sources

All checked 2026-12-27 in [research/ftp-s3-webdav-archives.md](../research/ftp-s3-webdav-archives.md) (section A) and [research/platform.md](../research/platform.md) (section 8).

- vsftpd `require_ssl_reuse`: https://security.appspot.com/vsftpd/vsftpd_conf.html
- ProFTPD mod_tls `NoSessionReuseRequired`: http://www.proftpd.org/docs/contrib/mod_tls.html
- Network.framework TLS options: local macOS 27 SDK, `Security.framework/Headers/SecProtocolOptions.h`
- Apple Developer Forums reports (search snippets only): https://developer.apple.com/forums/thread/773401 , https://developer.apple.com/forums/thread/759316 , https://developer.apple.com/forums/thread/755795
- swift-nio-ssl 2.39.1 (2026-12-16): https://github.com/apple/swift-nio-ssl
- curl 8.24.0 (2026-12-09): https://github.com/curl/curl/releases
- curl removal of Secure Transport in 8.15.0: https://github.com/curl/curl/blob/master/docs/DEPRECATE.md
- curl session-reuse regression and fix: https://github.com/curl/curl/issues/24345 , https://github.com/curl/curl/pull/24387 (commit `80754b8c`, not in 8.24.0)
- curl listing parser limits: https://github.com/curl/curl/blob/master/lib/ftplistparser.c
- Apache Commons Net parsers (tags up to 3.13.0): https://github.com/apache/commons-net/tree/master/src/main/java/org/apache/commons/net/ftp/parser
- Swift libraries: https://github.com/amosavian/FileProvider , https://github.com/constantine-fry/rebekka , https://github.com/XY2006DATE/swift-nio-ftp
- Protocol references: https://www.rfc-editor.org/rfc/rfc959 , https://www.rfc-editor.org/rfc/rfc2389 , https://www.rfc-editor.org/rfc/rfc2428 , https://www.rfc-editor.org/rfc/rfc3659 , https://datatracker.ietf.org/doc/html/rfc4217 , https://www.rfc-editor.org/rfc/rfc2640
- **Unverified**: session-reuse requirements of FileZilla Server.
