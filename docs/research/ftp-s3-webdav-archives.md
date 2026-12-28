# Build-vs-bring research: FTP/FTPS, S3, WebDAV, archives

Date: 2026-12-27. Target: macOS 27+, arm64, Swift 6, Developer ID, protocol engine in XPC helper.
Licences allowed: MIT/BSD/Apache-2.0/ISC/curl, LGPL (dynamic only). No GPL.

Legend: **[V]** verified today against repo/docs/local SDK; **[S]** seen only via search-engine snippet (page itself not readable); **[K]** from prior knowledge, not re-verified today.

Local machine facts were read from this Mac (macOS 27.2.1, build 26B131, Xcode MacOSX.sdk).

---

## A. FTP / FTPS

### A1. Hand-written client on Network.framework

**TLS session reuse (the deciding issue)**

- Servers that demand it: vsftpd `require_ssl_reuse` defaults to YES — "all SSL data connections are required to exhibit SSL session reuse ... it may break many FTP clients" [V] https://security.appspot.com/vsftpd/vsftpd_conf.html . ProFTPD mod_tls requires reuse unless `TLSOptions NoSessionReuseRequired` is set [V] http://www.proftpd.org/docs/contrib/mod_tls.html . FileZilla Server / pure-ftpd: [K]/[S].
- Public API surface in the current SDK `Security.framework/Headers/SecProtocolOptions.h` [V, local grep]:
  - `sec_protocol_options_set_tls_tickets_enabled(options, bool)`
  - `sec_protocol_options_set_tls_resumption_enabled(options, bool)`
  - `sec_protocol_options_add_pre_shared_key(options, psk, psk_identity)` + PSK selection block (external PSK, not session state)
  - There is **no** public call to export a session from one connection and inject it into another, and no peer-ID / session-cache-key setter (the Secure Transport `SSLSetPeerID` equivalent). `SecProtocolMetadata.h` exposes nothing session-related [V, local grep].
  - Private header `SecProtocolPriv.h` has session-update/session-state functions [S] https://opensource.apple.com/source/Security/Security-59754.41.1/protocol/SecProtocolPriv.h.auto.html — private API, not shippable-safe.
- Developer reports:
  - "libncftp v. macOS Native curl with Secure Transport APIs and Session Reuse" — author says vsftpd/pure-ftpd/proftpd mandate reuse, Network.framework lacks an `SSLSetPeerID` equivalent, and they fell back to deprecated Secure Transport [S] https://developer.apple.com/forums/thread/773401
  - "Network Framework" thread: user set `sec_protocol_options_set_tls_resumption_enabled(..., true)` and still got `425 ... TLS session resumption required`; reply points at Secure Transport's session cache keyed by `SSLSetPeerID` (QA1727) [S] https://developer.apple.com/forums/thread/759316
  - TLS 1.3 resumption via URLSession/Network.framework reported not working / ticket reused only once [S] https://developer.apple.com/forums/thread/766391 , https://developer.apple.com/forums/thread/796184
  - **Could not verify directly**: Apple forums serve a bot-verification wall to automated clients; the above is from search snippets only. No evidence found that macOS 27 added a public session-sharing API.
- Conclusion: on Network.framework, session reuse depends on the system's implicit per-endpoint cache; the data connection goes to a different port (and for PASV possibly a different IP), and there is no public knob to tie it to the control session. Treat as **not reliably achievable** with public API.

**Other FTPS features on NWConnection**

- Implicit FTPS (port 990): fine — TLS from connect. [K]
- Explicit `AUTH TLS`: needs STARTTLS-style upgrade on a live NWConnection. Network.framework has no in-place upgrade; the workaround is a custom `NWProtocolFramer` or tearing down — see "nw_connection_t and STARTTLS for SMTP connections" [S] https://developer.apple.com/forums/thread/755795 . Awkward.
- CCC (drop TLS on control channel after auth): effectively impossible on NWConnection (cannot remove TLS from a running connection). [K, inference]
- PROT P / PROT C: per-data-connection choice of TLS vs. TCP parameters — fine. [K]
- Client certificates: `sec_protocol_options_set_local_identity` — fine. [K]
- Active mode (PORT/EPRT): needs `NWListener`; also needs TLS-client role on an accepted connection (FTPS active mode: the FTP client is still the TLS client) — not supported by NWListener semantics. [K, inference]

### A2. libcurl

- Latest release **8.24.0** (2026-12-09); master is 8.25.0-DEV [V] https://github.com/curl/curl/releases , https://raw.githubusercontent.com/curl/curl/master/RELEASE-NOTES
- Licence: "curl" licence, MIT/X-inspired (SPDX `curl`) [V] https://curl.se/docs/copyright.html
- FTP coverage (all [V] from docs in repo `docs/libcurl/opts/`):
  - EPSV/PASV: `CURLOPT_FTP_USE_EPSV`; active PORT/EPRT: `CURLOPT_FTPPORT`, `CURLOPT_FTP_USE_EPRT` https://curl.se/libcurl/c/CURLOPT_FTPPORT.html
  - NAT/private PASV IP: `CURLOPT_FTP_SKIP_PASV_IP` https://curl.se/libcurl/c/CURLOPT_FTP_SKIP_PASV_IP.html
  - Explicit FTPS: `CURLOPT_USE_SSL` (`CURLUSESSL_ALL`/`CONTROL`); implicit: `ftps://` scheme https://curl.se/libcurl/c/CURLOPT_USE_SSL.html
  - CCC: `CURLOPT_FTP_SSL_CCC` https://curl.se/libcurl/c/CURLOPT_FTP_SSL_CCC.html
  - Resume: `CURLOPT_RESUME_FROM_LARGE` (REST for download, upload resume), `CURLOPT_APPEND` https://curl.se/libcurl/c/CURLOPT_RESUME_FROM_LARGE.html
  - Arbitrary commands: `CURLOPT_QUOTE`/`PREQUOTE`/`POSTQUOTE` (MKD, RNFR/RNTO, DELE, SITE CHMOD, MFMT...) https://curl.se/libcurl/c/CURLOPT_QUOTE.html
  - Listing: LIST by default, NLST with `CURLOPT_DIRLISTONLY`; MLSD by `CURLOPT_CUSTOMREQUEST "MLSD"` https://curl.se/libcurl/c/CURLOPT_DIRLISTONLY.html , https://curl.se/libcurl/c/CURLOPT_CUSTOMREQUEST.html . Output is raw text — **you parse it**.
  - Built-in LIST parser exists only for wildcard matching (`CURLOPT_WILDCARDMATCH` + `CURLOPT_CHUNK_BGN_FUNCTION`), handles only 3 Unix variants + symlink + DOS style [V] https://github.com/curl/curl/blob/master/lib/ftplistparser.c (SPDX: curl). Not a general parser.
  - Client certs: `CURLOPT_SSLCERT`/`SSLKEY` (file or blob; with OpenSSL-family backends no Keychain identities — need export or own engine) [K].
- **FTPS session reuse**: libcurl reuses the control session for the data connection with OpenSSL-family backends, but note live breakage:
  - curl#24345 (2026-12-09, closed, fix PR #24387): "openssl: with Apple SecTrust, TLS 1.2 sessions are never reused (breaks FTPS data connections)"; reproduced on 8.23.0 and 8.24.0-DEV; TLS 1.3 unaffected [V] https://github.com/curl/curl/issues/24345 , https://github.com/curl/curl/pull/24387 . Whether the fix is in the 8.24.0 tag or only 8.25.0: **not verified** — pin ≥ the fixing commit `80754b8`.
  - curl#23756 (2026-11): OCSP-stapling bypass if FTPS data session not resumed [V] https://github.com/curl/curl/issues/23756
- Limits for a file manager:
  - URL/transfer oriented, not session oriented: one easy handle per "operation"; connection reuse is implicit via the handle/multi connection cache; CWD state is managed by curl (`CURLOPT_FTP_FILEMETHOD`). [K] https://curl.se/libcurl/c/CURLOPT_FTP_FILEMETHOD.html
  - No listing parser, no FEAT result API (must send `FEAT` via quote + header callback), no structured reply codes beyond `CURLINFO_RESPONSE_CODE`. [K]
  - Keepalive: no documented NOOP on the control channel during transfers or idle. `CURLOPT_UPKEEP_INTERVAL_MS`/`curl_easy_upkeep` is documented generically ("some protocols") [V] https://curl.se/libcurl/c/CURLOPT_UPKEEP_INTERVAL_MS.html — FTP coverage **not verified**; only TCP keepalive (`CURLOPT_TCP_KEEPALIVE`) is certain.
  - FXP: `CURLOPT_FTPPORT`-level only; third-party transfer support was removed years ago [K].
  - Known bug: ACCT-on-operation unsupported [V] https://github.com/curl/curl/blob/master/docs/KNOWN_BUGS.md
- TLS backends on macOS:
  - **Secure Transport removed in 8.15.0** (BearSSL too) [V] https://github.com/curl/curl/blob/master/docs/DEPRECATE.md , background https://daniel.haxx.se/blog/2025/06/11/
  - Current choices: OpenSSL (also AWS-LC/BoringSSL/LibreSSL/quictls), wolfSSL, mbedTLS, GnuTLS, Rustls [V] https://github.com/curl/curl/blob/master/docs/INSTALL.md
  - `--with-apple-sectrust` (8.17.0+) uses the system trust store for verification with those backends [V] same INSTALL.md, https://github.com/curl/curl/blob/master/docs/SSLCERTS.md
  - Licences [K]: OpenSSL 3.x Apache-2.0; LibreSSL OpenSSL/ISC-style (legacy OpenSSL licence has advertising clause — check); BoringSSL ISC/Apache-2.0; AWS-LC Apache-2.0/ISC; mbedTLS Apache-2.0; **wolfSSL GPL (commercial otherwise) — exclude**; GnuTLS LGPL-2.1 (dynamic only).
  - Also relevant: NTLM became opt-in in 8.20.0, SMB removed later [V] DEPRECATE.md (matters if curl were used for WebDAV NTLM).
- System libcurl [V, local]:
  - SDK ships headers (`usr/include/curl/*.h`, `LIBCURL_VERSION "8.7.1"`) and `usr/lib/libcurl.tbd`/`libcurl.4.tbd`. So linking `/usr/lib/libcurl.4.dylib` is a supported, public configuration.
  - `/usr/bin/curl --version`: `curl 8.7.1 ... libcurl/8.7.1 (SecureTransport) LibreSSL/3.3.6 zlib/1.2.12 nghttp2/1.69.0`, release date 2024-03-27, protocols include ftp/ftps.
  - Problems: nearly 3 years old, Apple-patched, version changes with OS updates, and the thread title above (773401) is precisely about native curl + Secure Transport failing FTPS session reuse [S]. Acceptable for a spike; not for shipping FTPS.
- SwiftPM packaging: no official curl SwiftPM package. Options: (a) build libcurl + TLS lib as static/dynamic XCFramework in CI and wrap with a `binaryTarget` + thin C module; (b) vendor curl sources as a C target with a hand-written `curl_config.h` (curl supports CMake/autotools only, so this is on you). No maintained third-party Swift curl package was verified today.

### A3. Swift alternatives

- **swift-nio-ssl** 2.39.1 (2026-12-16), Apache-2.0, active [V] https://github.com/apple/swift-nio-ssl . Grep of `Sources/NIOSSL` at 2.39.1 finds **no** `SSL_set_session`/`SSL_get1_session`/new-session callback usage, and no issues/PRs about client session resumption [V, tarball grep + issue search]. The only "session resumption" text is in the TLS 1.3 PSK doc (server side, says tickets are not issued with PSK callback) https://github.com/apple/swift-nio-ssl/blob/main/Sources/NIOSSL/Docs.docc/tls13-pre-shared-keys.md . So NIOSSL does **not** currently expose explicit client session reuse; you would need a fork/patch (it vendors BoringSSL as `CNIOBoringSSL`, so `SSL_set_session` is reachable from a fork) or an upstream PR.
- **XY2006DATE/swift-nio-ftp** — Apache-2.0, FTP+FTPS on NIO + NIOSSL, async client, MLSD listing. Created 2026-12-19, 3 commits, 1 star, v0.1.1 [V] https://github.com/XY2006DATE/swift-nio-ftp . One week old; treat as reading material, not a dependency. Session reuse handling not verified.
- **amosavian/FileProvider** — MIT, FTP/WebDAV; last release 0.26.0 in 2019, last push 2023 [V] https://github.com/amosavian/FileProvider . Dead.
- **constantine-fry/rebekka** — BSD-2, last push 2021 [V] https://github.com/constantine-fry/rebekka . Dead (CFNetwork FTP streams).
- Recent Swift FTP *apps* on GitHub (Teleport, MacZilla: GPL-3; Driftline, FileBullet, MaxFTP: MIT/Apache) are apps, not libraries; GPL ones are excluded as code sources [V] GitHub search 2026-12-27.
- No maintained pure-Swift FTP **library** found.

### A4. FTP quirks to design for

| Topic | Reference | Design note |
|---|---|---|
| Base protocol, ASCII/Image TYPE, PORT/PASV, REST/APPE/STOU | RFC 959 https://www.rfc-editor.org/rfc/rfc959 | Always `TYPE I`; offer ASCII only as explicit option. |
| FEAT/OPTS | RFC 2389 https://www.rfc-editor.org/rfc/rfc2389 | Drive capability flags from FEAT; re-issue FEAT after AUTH TLS and after login. |
| MLSD/MLST, MDTM, SIZE, REST STREAM | RFC 3659 https://www.rfc-editor.org/rfc/rfc3659 | Prefer MLSD (UTC timestamps, typed facts); fall back to LIST. MDTM is UTC by spec but some servers return local time. |
| EPSV/EPRT | RFC 2428 https://www.rfc-editor.org/rfc/rfc2428 | Try EPSV first (also avoids the PASV-IP problem); fall back to PASV; `EPSV ALL` optional. |
| PASV returns private/unroutable IP behind NAT | curl `CURLOPT_FTP_SKIP_PASV_IP` doc https://curl.se/libcurl/c/CURLOPT_FTP_SKIP_PASV_IP.html | If PASV IP is RFC1918/loopback and control peer is public, substitute control peer address. |
| FTPS: AUTH TLS, PBSZ, PROT, CCC | RFC 4217 https://datatracker.ietf.org/doc/html/rfc4217 , RFC 2228 https://www.rfc-editor.org/rfc/rfc2228 | `PBSZ 0` + `PROT P`; expose PROT C fallback; implicit on 990. |
| TLS session reuse on data channel | vsftpd/ProFTPD docs above | Must-have; see A1/A2. Also TLS 1.3 tickets are single-use by default — test both 1.2 and 1.3. |
| UTF-8 | RFC 2640 https://www.rfc-editor.org/rfc/rfc2640 | If FEAT lists UTF8 send `OPTS UTF8 ON` (ignore failure); otherwise per-connection legacy encoding setting (CP1252, CP437, Shift-JIS, GBK...), keep raw bytes for round-tripping names. |
| LIST formats | no standard; see parsers below | Unix `ls -l` (several variants, numeric uid/gid, missing group, ACL `+`), DOS/IIS (`MM-DD-YY HH:MMAM <DIR>`), plus VMS/MVS/OS400/Netware/EPLF if you care. |
| LIST timestamp ambiguity | RFC 3659 §2 rationale | `ls` gives server-local time, no zone, year omitted for recent files, minute precision. Mark as approximate; refine with MDTM/MLST on demand; per-connection timezone offset setting. |
| Keepalive during long transfers | [K] common NAT idle timeout problem | NOOP on control channel while data flows is risky (some servers mis-order replies); prefer TCP keepalive on control socket + tolerate missing/late 226; reconnect + REST on failure. |
| MFMT / MFCT (set mtime) | draft-somers-ftp-mfxx https://datatracker.ietf.org/doc/html/draft-somers-ftp-mfxx | Use when FEAT lists MFMT; else `MDTM <time> <file>` non-standard variant; else skip. |
| SITE CHMOD / SITE UTIME | non-standard; ProFTPD/vsftpd docs | Capability-probe; show Unix perms editor only when LIST/MLSD (`UNIX.mode`) supplies them. |
| HASH / XCRC / XMD5 / XSHA1 / XSHA256 | draft-bryan-ftpext-hash https://datatracker.ietf.org/doc/html/draft-bryan-ftpext-hash ; X* are vendor commands | Optional post-transfer verify when FEAT advertises one. |
| FXP (server-to-server) | RFC 959 §5.2; security: RFC 2577 https://www.rfc-editor.org/rfc/rfc2577 | Usually disabled server-side; with PROT P needs SSCN/CPSV. Defer past v1. |
| Resume | RFC 3659 REST; RFC 959 APPE | Download: `REST n` + RETR. Upload: `SIZE` then `REST n` + STOR (or APPE if REST STOR unsupported); verify remote size first. |

Permissive listing parsers worth porting:
- **Apache Commons Net** (Apache-2.0; tags up to 3.13.0, repo active 2026-12) — parsers: Unix, NT, VMS (+versioning), MVS, OS/2, OS/400, Netware, MacOsPeter, EnterpriseUnix, MLSx, plus `FTPTimestampParserImpl` (recent-date/year inference) [V] https://github.com/apache/commons-net/tree/master/src/main/java/org/apache/commons/net/ftp/parser . Best source to port; also its test corpus.
- **curl ftplistparser.c** (curl licence) — small state machine, Unix + DOS only [V] https://github.com/curl/curl/blob/master/lib/ftplistparser.c
- **ftpparse** (D. J. Bernstein) — covers EPLF, Unix, VMS, MSDOS, etc.; licence is a non-standard "commercial use is fine if you let me know" notice [K] — https://cr.yp.to/ftpparse.html **could not be fetched today**; treat as licence-unclear → do not copy, use only as format reference.
- **ftputil** (Python) — BSD-3-Clause [K]; site reachable https://ftputil.sschwarzer.net/ but licence text **not verified today**. Useful for its time-shift handling ideas.
- FileZilla's `directorylistingparser.cpp` is GPL — excluded.

---

## B. S3

| | aws-sdk-swift | Soto | Hand-written SigV4 |
|---|---|---|---|
| Version | 1.8.55 (2026-12-23) [V] https://github.com/awslabs/aws-sdk-swift/releases | 7.18.1 (2026-12-09) [V] https://github.com/soto-project/soto/releases | — |
| Licence | Apache-2.0 [V] | Apache-2.0 [V] | own |
| Maintenance | AWS, near-daily releases | community (Adam Fowler et al.), pushed 2026-12-21, swift-tools 6.0 | you |
| Deps | smithy-swift 0.280.0 + **aws-crt-swift 0.64.x** (C: aws-c-*, s2n not used on Apple) + swift-log (+ async-http-client on non-Apple) [V] Package.swift of both repos | soto-core → swift-nio, swift-nio-ssl, swift-nio-transport-services, async-http-client, swift-crypto, swift-log, metrics, tracing, service-lifecycle, jmespath [V] https://github.com/soto-project/soto-core/blob/main/Package.swift | none (URLSession + CryptoKit) |
| HTTP stack on macOS | `URLSessionHTTPClient` exists in smithy-swift (default on Apple platforms [K]); CRT still linked for signing/checksums/config [V tree listing] https://github.com/smithy-lang/smithy-swift/tree/main/Sources/ClientRuntime/Networking/Http | AsyncHTTPClient on NIO (NIOTransportServices available) | URLSession (system proxy, VPN, ATS behaviours for free) |
| Binary size | AWS's own comparison: single-service app smaller than Soto because low-level lib is smaller, but per-service model code 20–200% larger (+0.5–4 MB each) [V] https://github.com/awslabs/aws-sdk-swift/issues/1510#issuecomment-2125020538 ; follow-ups #1519, #1538. Also open: Xcode indexing stalls with the package (#2218) [V]. Absolute MB for S3-only on arm64: **not verified — measure**. | "Soto is a very large package"; SotoCodeGenerator build plugin generates only needed services/operations [V] https://github.com/soto-project/soto#build-plugin | smallest |
| Multipart | Low-level ops; an S3 Transfer Manager was not found in a (grep-limited) tree listing — **not verified either way** | `multipartUpload` (concurrent, `abortOnFail: false` → `resumeMultipartUpload`), `multipartDownload` [V] https://github.com/soto-project/soto/blob/main/Sources/Soto/Extensions/S3/S3%2Bmultipart.swift ; guide https://soto.codes/user-guides/s3-multipart-upload.html ; folder sync lib soto-s3-file-transfer 2.3.0 (2025-10) [V] https://github.com/soto-project/soto-s3-file-transfer | write it (CreateMultipartUpload/UploadPart/ListParts/Complete/Abort) |
| Custom endpoints | `endpoint` + `forcePathStyle` in S3 client config [K] | `S3(client:, region:, endpoint:)`; path-style chosen automatically for custom endpoints, virtual-host option flag [K — verify in spike] | trivial |
| Presigned URLs | yes (presign APIs) [K; doc page did not render for fetch] https://docs.aws.amazon.com/sdk-for-swift/latest/developer-guide/using-presigned-urls.html | `signURL`, presigned POST (`S3+presignedPost.swift`) [V file exists] | write it (query-string SigV4) |
| Credentials | static, shared config/profile, SSO resolver all present [V tree: `SharedConfigStaticAWSCredentialIdentityResolver`, `SSOAWSCredentialIdentityResolver`] | static, `~/.aws` config file, env, STS etc. [K] | static keys from Keychain; parse `~/.aws/credentials` yourself (INI) |
| Toolchain | Xcode 16+/Swift 6.0 [V] https://docs.aws.amazon.com/sdk-for-swift/latest/developer-guide/setting-up.html | swift-tools 6.0, macOS 10.15+ [V] | — |

What a file manager needs, and where it bites:
- ListObjectsV2 with `delimiter=/`, `prefix`, continuation tokens, `encoding-type=url` (keys with control chars). R2 supports all of these params [V] https://developers.cloudflare.com/r2/api/s3/api/
- HeadObject/GetObject with `Range`; CopyObject and UploadPartCopy (>5 GB server-side copy); DeleteObjects batch; "folders" = zero-byte `key/` markers + common prefixes; rename = copy + delete.
- Multipart resume: persist `uploadId` + part size; on resume `ListParts` and skip matching ETags; abort orphaned uploads (`ListMultipartUploads`).
- Storage class / ACL: show when present; compat stores vary — R2 rejects ACL headers and many x-amz-* extras [V] R2 page above; B2: "object-level ACLs are not supported", Get ACL returns bucket ACL [V] https://www.backblaze.com/docs/cloud-storage-s3-compatible-api
- Addressing: virtual-hosted default on AWS, path-style still needed for MinIO/custom hosts, dotted bucket names over TLS [V] https://docs.aws.amazon.com/AmazonS3/latest/userguide/VirtualHosting.html . Per-connection toggle.
- Region: auto-discover via `x-amz-bucket-region` on HEAD/redirect; R2 uses `auto`.
- Newer AWS SDKs default to CRC-based integrity checksums (`x-amz-checksum-*`, trailing-checksum chunked uploads), which broke several S3-compatible stores in 2025 [K] — with an SDK you need the "when_required" setting; with hand-written code you simply do not send them.
- Credentials: static access key/secret (Keychain) + optional session token; import from `~/.aws/credentials`/`config` profiles (the unsandboxed XPC helper can read them; Developer ID without sandbox makes this easy). SSO/IAM Identity Center: recommend out of scope for v1.

---

## C. WebDAV

Protocol refs: RFC 4918 https://www.rfc-editor.org/rfc/rfc4918 ; partial PUT is discouraged: RFC 9110 §14.5 [V section exists] https://www.rfc-editor.org/rfc/rfc9110.html#name-partial-put

Hand-written on URLSession:
- Custom methods (PROPFIND, PROPPATCH, MKCOL, MOVE, COPY, LOCK, UNLOCK) work via `URLRequest.httpMethod`; streaming upload via `uploadTask(withStreamedRequest:)` / file upload tasks; download tasks with Range resume. [K]
- PROPFIND: always send `Depth: 1` (never rely on default `infinity`; many servers refuse it); request explicit props (`resourcetype`, `getcontentlength`, `getlastmodified`, `getetag`, `creationdate`, `quota-*`), parse 207 Multi-Status with `XMLParser` (namespace-aware; servers differ in prefixes, href percent-encoding, absolute vs. relative hrefs, trailing slashes).
- Auth: URLSession handles Basic, Digest and NTLM/Negotiate through the authentication challenge delegate [K — Apple doc lists `NSURLAuthenticationMethodHTTPBasic/HTTPDigest/NTLM/Negotiate`] https://developer.apple.com/documentation/foundation/urlprotectionspace . This is a real advantage over libcurl, where NTLM became opt-in in 8.20.0 [V] DEPRECATE.md.
- Self-signed/private CA and client-certificate servers: handle `serverTrust` / `clientCertificate` challenges.
- Chunked/streamed upload quirks: streamed bodies go out as `Transfer-Encoding: chunked` without Content-Length; some servers/proxies (older nginx, some SabreDAV/ownCloud front-ends) reject or buffer that → prefer file-based upload tasks (known length); send `Expect: 100-continue` is not controllable in URLSession. [K] **Corrected by spikes S8 and S11:** a `Content-Length` set by hand is sent, so no file is needed, and `Expect: 100-continue` set by hand is honoured.
- Server differences:
  - nginx `ngx_http_dav_module`: only PUT, DELETE, MKCOL, COPY, MOVE — **no PROPFIND/OPTIONS/LOCK** without the third-party dav-ext module [V] https://nginx.org/en/docs/http/ngx_http_dav_module.html
  - Apache mod_dav: class 1 and 2 (locking) [V] https://httpd.apache.org/docs/2.4/mod/mod_dav.html ; accepts `Content-Range` on PUT historically [K].
  - Nextcloud: chunked upload v2 — MKCOL upload dir, numbered chunk PUTs (1–10000, 5 MB–5 GB each), final MOVE, all with `Destination` header [V] https://docs.nextcloud.com/server/latest/developer_manual/client_apis/WebDAV/chunking.html ; ownCloud has its own (older NG / TUS) variants [K].
  - SabreDAV partial update: `PATCH` with `Content-Type: application/x-sabredav-partialupdate` and `X-Update-Range` [V] https://sabre.io/dav/http-patch/
  - So upload resume is server-specific; baseline is "restart the PUT".
- LOCK: only needed for remote-editing safety with class-2 servers; many clients skip it. Use `If-Match` ETag on PUT for lost-update protection instead, and LOCK opportunistically.
- MOVE/COPY: `Destination` must be absolute URL, properly percent-encoded; `Overwrite: T/F`.

Libraries:
- Swift: `skjiisa/WebDAV-Swift` BSD-2, last release 2021, last push 2022 — dead [V] https://github.com/skjiisa/WebDAV-Swift . `amosavian/FileProvider` MIT — dead (2019/2023) [V]. `nextcloud/NextcloudKit` 7.8.3, active, but **GPL-3.0 — excluded** [V] https://github.com/nextcloud/NextcloudKit . GitHub search for maintained Swift WebDAV client libraries returned nothing usable [V 2026-12-27].
- neon 0.37.1 (tags; repo active 2026-12) — LGPL [K; GitHub reports no SPDX id; **licence text not re-read today**] https://github.com/notroj/neon . C, needs OpenSSL/GnuTLS + expat/libxml2; dynamic-link only. Not worth it.
- libcurl: can send the methods (`CURLOPT_CUSTOMREQUEST`) but gives no XML/WebDAV help, loses system proxy/Keychain/NTLM integration. No gain over URLSession.

---

## D. Archives

- **libarchive**: latest v3.8.12 (2026-12-22) [V] https://github.com/libarchive/libarchive/releases . Licence: BSD 2-clause overall, a few files 3-clause UC Regents / public domain / CC0-Apache [V] https://github.com/libarchive/libarchive/blob/master/COPYING
- Formats read: tar variants, cpio, ISO9660, ZIP (deflate, encrypted), ZIPX (bzip2/zstd/ppmd8/lzma/xz), 7-Zip (incl. zstd), RAR/RAR5 (limited), XAR, CAB, LHA...; filters gzip, bzip2, lzma/lzip/xz, zstd, lz4. Write: tar, cpio, ZIP, 7-Zip, ISO, XAR... [V] https://github.com/libarchive/libarchive/blob/master/README.md
- Random access: README states the library is "heavily stream-oriented" and has no in-place modification / random access to contents [V]. ZIP and 7-Zip readers have seeking modes (read central directory / header at end when the source is seekable) [V] https://github.com/libarchive/libarchive/blob/master/libarchive/archive_read_support_format_zip.c ; open issues #3068, #3688 discuss seek-dependent bidders [V]. Practical model:
  - zip: listing is cheap (central directory); extracting one entry = re-open and skip headers to the entry (libarchive seeks over data when it can).
  - tar.gz/.bz2/.xz/.zst: listing requires decompressing the whole stream once; extracting entry N requires decompressing everything before it. Cache the index (path, size, mtime, ordinal) per archive.
  - 7z: header listing cheap; solid blocks mean extracting one file may decompress its whole folder/block.
- **System libarchive** [V, local]:
  - SDK contains `usr/lib/libarchive.tbd` and `libarchive.2.tbd` (install-name `/usr/lib/libarchive.2.dylib`, arm64e), but **no `archive.h`/`archive_entry.h`** in `usr/include` (only `bzlib.h`, `zlib.h`, `compression.h`, `AppleArchive/`). No `lzma.h` either, though `liblzma.tbd` exists. So: linkable, headers not shipped → not a supported public API; you would vendor matching headers and hope the ABI holds.
  - `bsdtar --version`: `bsdtar 3.5.3 - libarchive 3.7.4 zlib/1.2.12 liblzma/5.4.3 bz2lib/1.0.8` — system build is old (3.7.4) and lists **no zstd**.
  - Recommendation: do not link the system one.
- Bundling via SwiftPM: no official package. Community wrappers (all small, [V] GitHub 2026-12-27):
  - `Lakr233/libarchive.xcframework` — static xcframework, liblzma + libzstd + lz4 compiled in, rebuilt daily from upstream; licence field "NOASSERTION" (check) https://github.com/Lakr233/libarchive.xcframework
  - `kmworks/libarchive-swift` — BSD-2, zlib only by default (no lzma/zstd) https://github.com/kmworks/libarchive-swift
  - `matteo-pacini/libarchive-for-swift` — MIT, static XCFramework.
  - Better: own CI script building libarchive + xz (0BSD) + zstd (BSD-3 option; v1.6.0 current [V]) + bzip2/zlib from SDK, into one XCFramework; pin versions. Avoids a third-party binary supply chain.
- **AppleArchive**: "multithreaded lossless compression of directories, files, and data" [V] https://developer.apple.com/documentation/applearchive — its own `.aar` container (+ encrypted `.aea`); does not read zip/tar/7z as a general tool [K]. **Compression framework**: raw codecs LZFSE, LZ4, ZLIB (raw deflate), LZMA, LZBITMAP, Brotli [V names in doc JSON] https://developer.apple.com/documentation/compression/compression_algorithm — no container parsing, no zstd, no bzip2. Neither solves the requirement.
- **ZIPFoundation** 0.9.21 (2026-11-21), MIT, active; requires Swift 6.4 toolchain for SwiftPM, macOS 12+ [V] https://github.com/weichsel/ZIPFoundation . Random-access entry iteration, closure-based streaming extract/add, in-memory archives, large-file (Zip64) support, progress/cancel. README has no mention of encryption/password support [V grep] → no AES/ZipCrypto.
- **SWCompression** 4.9.1 (2026-06), MIT, pure Swift: reads ZIP/TAR/7-Zip/XZ/GZip/BZip2/LZ4, writes TAR/GZip/BZip2 only; Data-in-memory oriented (poor for multi-GB archives) [V] https://github.com/tsolomko/SWCompression
- `marmelroy/Zip` MIT — stale (2022) [V].

---

## E. Recommendations

### A. FTP/FTPS — hand-written Swift protocol layer, own TLS via BoringSSL-family (not Network.framework TLS); libcurl as fallback plan

Why: a file manager needs a session-oriented client (persistent control connection, FEAT-driven capabilities, MLSD, quote commands, per-server quirk flags, cancellation, keepalive policy). libcurl's model is transfer-oriented and gives no listing parser, so you write most of the logic anyway and add a C build + TLS library on top. Network.framework alone cannot guarantee FTPS session reuse.

Options ranked:
1. **Own FTP state machine in Swift on swift-nio + swift-nio-ssl fork/patch** exposing client session get/set (BoringSSL `SSL_get1_session`/`SSL_set_session`). Apache-2.0, pure SwiftPM, no extra binary builds; active mode and STARTTLS upgrade are natural in NIO pipelines; CCC feasible (remove handler). Cost: carry a small NIOSSL patch (or upstream it); BoringSSL does not use the system trust store by default — NIOSSL on Apple platforms verifies via Security.framework [K, verify]; Keychain client identities need a custom-key bridge (`NIOSSLCustomPrivateKey` exists [V file present]).
2. **libcurl 8.25+ with OpenSSL 3.x (or AWS-LC) + `--with-apple-sectrust`**, built as XCFramework. Mature FTPS incl. session reuse, CCC, active mode. Cost: C build pipeline for two libs, ~3–5 MB (estimate, not measured), CVE-tracking duty (curl shipped FTP-related vuln fixes in Nov–Dec 2026), Apple-specific session-reuse regression fixed only this month (#24345), plus you still write listing parsers, FEAT logic and all UI-facing session semantics around easy handles.
3. Network.framework only — plain FTP and implicit/explicit FTPS against lenient servers; fails strict servers. Not acceptable as the only path.

Top risks and spikes:
- R1: NIOSSL cannot be made to resume the control session on the data connection (TLS 1.2 session ID and TLS 1.3 ticket). Spike (1–2 days): patch NIOSSL to expose session set/get; connect to vsftpd (`require_ssl_reuse=YES`), ProFTPD (default), FileZilla Server, pure-ftpd in Docker, with TLS 1.2-only and TLS 1.3-only; list + 1 GB upload/download. Pass = no 425/522 errors on all four.
- R2: Maybe Network.framework is enough on macOS 27. Spike (half day, same servers): NWConnection control + data with `sec_protocol_options_set_tls_resumption_enabled/tickets_enabled`, same host. If it passes all four in both TLS versions, option 3 becomes viable and removes BoringSSL.
- R3: libcurl fallback viability. Spike (1 day): build curl master + OpenSSL 3.5 + SecTrust as arm64 XCFramework, run the same matrix, measure binary size, confirm MLSD via `CUSTOMREQUEST` and connection reuse across 100 small ops.
- R4: Listing parser coverage. Spike: port Commons Net Unix/NT/MLSx parsers + timestamp logic to Swift, run against Commons Net's test fixtures.

### B. S3 — hand-written SigV4 client on URLSession (about 15 operations); Soto as the fallback

Why: needed surface is small and stable (ListObjectsV2, Head/Get/Put/Delete(s)/CopyObject, multipart set, ListBuckets, GetBucketLocation, presign). URLSession gives system proxy/VPN/trust behaviour and background-friendly upload tasks; no NIO or CRT in the helper; full control over quirks of R2/B2/MinIO/Wasabi (no forced checksums, ACL omitted, path-style toggle). Cost: you own XML parsing, SigV4 (header + query presign, `UNSIGNED-PAYLOAD`/streaming), retries, clock-skew handling, multipart resume logic.
- If you prefer bring: **Soto** (SotoS3 only, or SotoCodeGenerator plugin) — has multipart upload/resume/download helpers and custom endpoints today; brings the NIO stack (shared with FTP option 1, which lowers its marginal cost).
- aws-sdk-swift: heaviest build (CRT C code, big generated models, Xcode indexing issue #2218), tuned for AWS proper; only worth it if SSO/IAM Identity Center becomes a requirement.

Risks and spikes:
- R1: SigV4 edge cases (key encoding, `+`/space/unicode keys, presign expiry, session tokens). Spike: implement signer, validate against AWS's published SigV4 test suite and live against AWS, MinIO (Docker), R2, B2.
- R2: Multipart resume correctness. Spike: 2 GB upload killed mid-way, resume via ListParts, verify ETag/size; verify UploadPartCopy for >5 GB copy.
- R3: Size/complexity if Soto is chosen. Spike: link SotoS3 into an empty helper, record arm64 binary delta and clean build time; same for aws-sdk-swift AWSS3 for comparison.

### C. WebDAV — hand-written on URLSession

Why: no maintained permissive Swift library exists; URLSession covers methods, auth (Basic/Digest/NTLM/Negotiate), proxies, client certs. Work is XML multistatus parsing and server quirks. Zero dependencies, zero binary cost.

Risks and spikes:
- R1: Server variance in PROPFIND responses and href encoding. Spike: PROPFIND Depth 1 parser against Nextcloud, ownCloud, Apache mod_dav, nginx+dav-ext, SabreDAV, Synology/rclone-serve in Docker; fixture corpus from real responses.
- R2: Large uploads (chunked encoding rejected, proxies' body limits, no resume). Spike: 5 GB PUT via file upload task to each server; implement Nextcloud chunking v2 behind capability detection (`/status.php` or `DAV` header); decide baseline = restart PUT.
- R3: Auth matrix. Spike: Digest and NTLM (IIS WebDAV) round-trip through the challenge delegate inside the XPC helper, credentials from Keychain.

### D. Archives — bundle libarchive (static XCFramework from own CI) for everything; ZIPFoundation optional

- libarchive alone covers browse/extract for zip, tar(.gz/.bz2/.xz/.zst), 7z, plus zip creation; BSD-2; needs xz + zstd built in (system build lacks zstd and has no public headers). One C dependency, roughly 1–2 MB (estimate, not measured).
- ZIPFoundation (MIT, pure Swift) is a good choice if you want zip create/update/in-place edit with a nicer API or want zip to work before the C build exists — but it is a second code path and has no encryption. Minimum solution: libarchive only.
- Do not use the system `/usr/lib/libarchive.2.dylib`; AppleArchive/Compression do not cover the formats.

Risks and spikes:
- R1: Browsing large tar.zst/tar.xz is slow (full decompress to list; O(n) to reach an entry). Spike: index a 10 GB tar.zst and a 100k-entry zip; measure list time and single-entry extract; decide on index cache + "extract-through" strategy.
- R2: Build/packaging. Spike: CI script producing arm64 XCFramework (libarchive 3.8.x + xz + zstd), SwiftPM `binaryTarget`, hardened-runtime/notarisation pass with the helper.
- R3: Filename encodings in zip (non-UTF-8 legacy names) and 7z solid-block extraction cost; encrypted zip/7z prompts. Spike: fixture set (CP437/Shift-JIS/GBK zips, AES zip, solid 7z) through `archive_read_set_options("hdrcharset=...")` and passphrase callback.

---

## Not verified / caveats

- Apple Developer Forums threads (773401, 759316, 766391, 796184, 755795): bot-verification wall; content known only from search snippets.
- Whether curl 8.24.0 (tag) already contains the #24345 fix.
- libcurl FTP NOOP/upkeep behaviour.
- ftpparse and ftputil licence texts; neon licence text.
- aws-sdk-swift: absolute binary size, transfer-manager availability, presigned-URL doc page (did not render).
- Soto custom-endpoint/path-style specifics; NIOSSL trust-store and Keychain-identity behaviour on macOS.
- All binary-size numbers marked "estimate".
- Local oddity: `/usr/bin/curl --version` reported an `x86_64-apple-darwin26.0` build string on this machine (possibly a translated shell); version/backends are still as quoted.
