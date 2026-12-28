# 0007: Own FTP/FTPS client on SwiftNIO with forked swift-nio-ssl

## Status

Accepted, 2026-12-28, pending spike S3 (FTPS TLS session reuse: forked swift-nio-ssl against plain `NWConnection` and curl, on vsftpd, ProFTPD and Pure-FTPd).

## Context

The product supports FTP, explicit FTPS (`AUTH TLS` on the normal port) and implicit FTPS (TLS from the first byte, port 990).

FTP uses two kinds of TCP connection: one control connection for commands, and a new data connection for each listing or file.
In FTPS both are encrypted.
To stop an attacker from hijacking a data connection, common servers require the data connection to resume the TLS session of the control connection.
vsftpd's `require_ssl_reuse` defaults to YES, and ProFTPD's mod_tls requires reuse unless `NoSessionReuseRequired` is set.
A client that cannot do this gets `425` or `522` replies and cannot list or transfer.

Resuming a specific session on a second connection needs an API to take the session from one connection and give it to another.
Network.framework has no such public API: the macOS 27 SDK headers offer only on/off switches for resumption and tickets, and nothing that exports or injects a session.
Developer forum reports describe FTPS servers refusing Network.framework clients for this reason; those reports were read only as search snippets and are **unverified**.

A file manager also needs a session-oriented client: a persistent control connection, capabilities driven by `FEAT`, `MLSD`, arbitrary commands, per-server quirk handling, cancellation and a keep-alive policy.

## Decision

1. `FTPBackend` is our own FTP client, built on SwiftNIO.
2. TLS comes from a fork of swift-nio-ssl, kept at `crusell/swift-nio-ssl`, that adds reading a client session and setting it on a new connection. Every data connection offers the control connection's session. swift-nio-ssl bundles BoringSSL, where the needed functions already exist.
3. Explicit FTPS (`AUTH TLS`) and implicit FTPS (port 990) are both supported, with `PBSZ 0` and `PROT P`.
4. Passive mode first: `EPSV`, then `PASV`; the address in a `PASV` reply is always ignored and the control connection's peer address is used, which covers servers behind NAT and removes PASV redirection ([security.md](../security.md) section 4.2). Active mode (`EPRT`, then `PORT`) is a per-connection option.
5. `MLSD` is preferred for listings. The fallback is `LIST`, parsed with parsers ported from Apache Commons Net (Apache-2.0).
6. UTF-8 is negotiated through `FEAT` and `OPTS UTF8 ON`, with a per-connection legacy encoding as fallback.
7. Resume uses `REST` and `APPE`. Times use `MDTM` and `MFMT`. Permissions use `SITE CHMOD`. Verification uses `HASH`, `XCRC`, `XMD5` or the `XSHA` commands when offered.
8. `NOOP` keep-alive runs on the control connection while idle and during long transfers.
9. Binary mode always; there is no ASCII mode in v1. FXP (server-to-server transfer) is out of scope for v1.

The command-level detail is in [protocols.md](../protocols.md) section 6.

## Alternatives rejected

- **Network.framework (`NWConnection`)**: no control over TLS session carry-over between two connections, so strict servers refuse the data connection. It also has no in-place upgrade for `AUTH TLS`, and a listener cannot act as TLS client on an accepted connection, which active-mode FTPS requires. Portable modules may not import it either ([architecture.md](../architecture.md) section 3).
- **libcurl (8.24.0)**: transfer-oriented rather than session-oriented. Listings come back as raw `LIST` text with no general parser and no `FEAT` API, so most of the client logic would still be ours. Since curl 8.15.0 removed Secure Transport it needs OpenSSL or a similar library, which means a C build pipeline for two libraries and a duty to track their vulnerabilities. A session-reuse regression specific to Apple trust verification was fixed only in December 2026; whether the fix is in the 8.24.0 tag is **unverified**.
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

- We carry a fork. Each upstream swift-nio-ssl release, including security releases, must be merged promptly. Offering the patch upstream is the way to end this.
- The engine contains a second TLS stack (BoringSSL) beside the system one, estimated at 3 to 6 MB with NIO; the size is **not measured**.
- Trust evaluation and certificate exceptions must be wired through swift-nio-ssl's verification callback. That it uses the system trust store on Apple platforms is **unverified**.
- Client certificates from the Keychain would need a custom key bridge; they are out of scope for v1.
- We own the listing parsers and every server quirk. `LIST` output has no standard.
- `NOOP` during transfers confuses some servers; the reply parser must tolerate late replies, and the option can be turned off per connection.

## Spikes

- **S3**: patch swift-nio-ssl; test list plus 1 GB upload and download on vsftpd (`require_ssl_reuse=YES`), ProFTPD and Pure-FTPd, with TLS 1.2 only and TLS 1.3 only. Run the same matrix with plain `NWConnection` and with libcurl on OpenSSL. Pass is no `425` or `522` anywhere with the fork. If `NWConnection` also passes everywhere, dropping BoringSSL is reconsidered in a new ADR. If the fork fails, libcurl with OpenSSL becomes the FTPS transfer path.

Details: [protocols.md](../protocols.md) section 13.

## Sources

All checked 2026-12-27 in [research/ftp-s3-webdav-archives.md](../research/ftp-s3-webdav-archives.md) (section A) and [research/platform.md](../research/platform.md) (section 8).

- vsftpd `require_ssl_reuse`: https://security.appspot.com/vsftpd/vsftpd_conf.html
- ProFTPD mod_tls `NoSessionReuseRequired`: http://www.proftpd.org/docs/contrib/mod_tls.html
- Network.framework TLS options: local macOS 27 SDK, `Security.framework/Headers/SecProtocolOptions.h`
- Apple Developer Forums reports (search snippets only, **unverified**): https://developer.apple.com/forums/thread/773401 , https://developer.apple.com/forums/thread/759316 , https://developer.apple.com/forums/thread/755795
- swift-nio-ssl 2.39.1 (2026-12-16): https://github.com/apple/swift-nio-ssl
- curl 8.24.0 (2026-12-09): https://github.com/curl/curl/releases
- curl removal of Secure Transport in 8.15.0: https://github.com/curl/curl/blob/master/docs/DEPRECATE.md
- curl session-reuse regression and fix: https://github.com/curl/curl/issues/24345 , https://github.com/curl/curl/pull/24387 (presence in the 8.24.0 tag **unverified**)
- curl listing parser limits: https://github.com/curl/curl/blob/master/lib/ftplistparser.c
- Apache Commons Net parsers (tags up to 3.13.0): https://github.com/apache/commons-net/tree/master/src/main/java/org/apache/commons/net/ftp/parser
- Swift libraries: https://github.com/amosavian/FileProvider , https://github.com/constantine-fry/rebekka , https://github.com/XY2006DATE/swift-nio-ftp
- Protocol references: https://www.rfc-editor.org/rfc/rfc959 , https://www.rfc-editor.org/rfc/rfc2389 , https://www.rfc-editor.org/rfc/rfc2428 , https://www.rfc-editor.org/rfc/rfc3659 , https://datatracker.ietf.org/doc/html/rfc4217 , https://www.rfc-editor.org/rfc/rfc2640
- **Unverified**: session-reuse requirements of Pure-FTPd and FileZilla Server; binary-size estimates.
