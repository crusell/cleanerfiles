# 0009: Hand-written WebDAV client on URLSession

## Status

Accepted, 2026-12-28. Spike S11 confirmed it with eight servers.

## Context

The product supports WebDAV, an extension of HTTP (RFC 4918) that adds methods for listing collections (`PROPFIND`), creating them (`MKCOL`), and moving and copying resources (`MOVE`, `COPY`).
A collection is WebDAV's word for a folder.

The protocol is simple, but servers differ:

- A `PROPFIND` reply is an XML "multistatus" document. Servers differ in namespace prefixes, in whether hrefs are absolute or relative, percent-encoded or not, and with or without a trailing slash.
- nginx's built-in module has no `PROPFIND` at all without the third-party dav-ext module.
- Upload resume is not standardised. Nextcloud has its own chunked upload (version 2), SabreDAV has a partial-update `PATCH`, and partial `PUT` is discouraged by RFC 9110.
- Some servers and proxies reject or buffer request bodies sent with chunked transfer encoding.

Authentication in the field is Basic, Digest and, on Windows servers, NTLM.

The engine already has `HTTPTransport`, a wrapper over `URLSession` ([architecture.md](../architecture.md) section 3).
`URLSession` accepts custom HTTP methods, streams uploads and downloads, and answers Basic, Digest and NTLM through its authentication-challenge delegate; the list of challenge types comes from Apple's documentation as recalled in the research note, not re-read, and is **unverified**.

No maintained Swift WebDAV library with an acceptable licence was found.

## Decision

1. `WebDAVBackend` is hand-written on `HTTPTransport`.
2. It uses `PROPFIND` with `Depth: 1` (and `Depth: 0` for a single resource), `MKCOL`, `MOVE`, `COPY`, `PUT`, `DELETE` and `GET` with `Range`.
3. Basic, Digest and NTLM authentication go through `URLSession` authentication challenges; the secret comes from the app through the engine's credential request.
4. Server differences are handled by quirk profiles: Apache mod_dav, nginx, Nextcloud and ownCloud (with Nextcloud chunked upload version 2), and SabreDAV, plus a generic profile. The profile is detected automatically and can be set per connection.
5. `LOCK` is not used in v1.

The request-level detail is in [protocols.md](../protocols.md) section 8.

## Alternatives rejected

- **NextcloudKit (7.8.3)**: active, but licensed GPL-3.0, which the licence policy excludes.
- **WebDAV-Swift and FileProvider**: unmaintained. WebDAV-Swift's last release was in 2021; FileProvider's was in 2019.
- **neon (0.37.1)**: a C library believed to be LGPL (licence text **unverified**), which would have to be dynamically linked, and which needs OpenSSL or GnuTLS and an XML library. That is a C build pipeline for something `URLSession` already does.
- **libcurl**: it can send the methods but offers no help with XML or WebDAV semantics. It would lose the system proxy, Keychain and NTLM integration; NTLM became opt-in in curl 8.20.0.
- **Using `LOCK` for safe remote editing**: only class 2 servers support it, many clients skip it, and stale locks left by a crash block other users. Lost-update protection, where needed, can use the entity tag (`If-Match`) later.

## Consequences

Good:

- No new dependency and no binary cost.
- The system proxy, VPN, certificate trust and NTLM come with `URLSession`.
- Quirk profiles are data plus a few branches, and each is pinned by fixtures captured from the real server.
- The module is portable; the parser is tested on Linux against the fixtures.
- Server-side `MOVE` and `COPY` make rename and duplicate cheap.

Bad:

- We own the multistatus parser and every difference in href form and property set.
- There is no upload resume in v1 on any server. A failed upload restarts from the beginning. Nextcloud chunking is used to get large files through, not to resume them.
- Modification times cannot be set on most servers, so sync must compare by size or content there.
- `DELETE` on a collection is recursive by definition. To honour the `FileSystem` contract ("file or empty directory") the backend checks emptiness first, which costs a request per delete.
- Without `LOCK`, two clients editing the same file can overwrite each other.
- `URLSession` gives little control over the upload wire form. A streamed body can carry `Content-Length` (verified on macOS and Linux in spike S8), so no spool file is needed.
- Digest and NTLM through FoundationNetworking do not work on Linux (verified in spike S8), so both are tested on macOS only.
- Profile detection relies on headers and URL shapes that servers may change.

## Spikes

- **S11**: capture `PROPFIND` fixtures (depth 0 and 1) from Nextcloud, ownCloud, Apache mod_dav, nginx with dav-ext, SabreDAV and `rclone serve webdav`; upload 5 GB to each with a streamed body; test Nextcloud chunked upload version 2, profile detection, and Digest and NTLM challenges from inside the engine. Pass is one parser producing the same entries from all six and flat memory during uploads. If a server does not accept a streamed upload with a declared length, uploads are spooled to a temporary file and sent with a file upload task.

Details: [protocols.md](../protocols.md) section 13.

## Spike result

**S11, 2026-12-28: the decision stands, with changes.** Apache httpd 2.4.72, nginx 1.31.11 with dav-ext, SabreDAV 4.7.0, rclone 1.76.1, hacdias/webdav 6.0.2, SFTPGo 2.8.0, Nextcloud 35.0.4 and ownCloud 10.16.8, in containers on one Mac. Report: `spikes/S11-webdav-fixtures/RESULT.md`; an independent check repeated the main results.

- One parser gives the same 18 entries for all eight fixture sets.
- A streamed `PUT` of 5 GiB with `Content-Length` arrived intact 3 of 3 times on every server, with the client at 12 to 17 MiB, so no spool file is needed. Nextcloud accepted it only after its limit of 1 GiB was lifted; its chunked upload version 2 works with the default limit (at most 22 MiB). The Mac was busy, so the times say nothing about speed.
- Changed: credential persistence is `forSession` and not `none`; `Expect: 100-continue` is set on uploads; a `PROPFIND` comes before `.create` where the server ignores `If-None-Match`; hrefs are compared by host only.
- Confirmed: writing to a temporary name. A `PUT` onto an existing file can destroy it on four of the eight servers.
- Profile detection, `X-OC-Mtime` and, from inside an XPC service, Basic, Digest and NTLM work.
- Not tested: a Windows NTLM server, HTTPS and HTTP/2, a real reverse proxy, files sent with `Content-Encoding: gzip`, and why 3 of 33 parallel Digest uploads with persistence `none` failed.

**S8, 2026-12-28: the decision stands.** `URLSession` on macOS and FoundationNetworking on Linux (Swift 6.4.4), against Apache httpd and stub servers. Report: `spikes/S08-linux-portability/RESULT.md`.

- A streamed `PUT` carries `Content-Length` on both platforms. Linux also sends `Transfer-Encoding: chunked` unless that header is set to a single blank.
- Basic works on both platforms, also during a streamed 8 MiB `PUT`, whose content arrived intact. Digest and NTLM are answered on macOS only; on Linux the hook is never called and the `401` is delivered. NTLM was tried against a stub, not a real server.
- `XMLParser` gives the same events on both platforms. For a truncated document `parse()` returns `true` on Linux, while `parseErrorOccurred` and `parserError` report the error. The parser therefore treats either of these as failure; checking that the root element was closed is a useful extra.

## Sources

All checked 2026-12-27 in [research/ftp-s3-webdav-archives.md](../research/ftp-s3-webdav-archives.md) (section C).

- WebDAV: https://www.rfc-editor.org/rfc/rfc4918
- Partial `PUT` discouraged, RFC 9110 section 14.5: https://www.rfc-editor.org/rfc/rfc9110.html#name-partial-put
- nginx `ngx_http_dav_module` method list: https://nginx.org/en/docs/http/ngx_http_dav_module.html
- Apache mod_dav: https://httpd.apache.org/docs/2.4/mod/mod_dav.html
- Nextcloud chunked upload version 2: https://docs.nextcloud.com/server/latest/developer_manual/client_apis/WebDAV/chunking.html
- SabreDAV partial update: https://sabre.io/dav/http-patch/
- `URLProtectionSpace` authentication methods: https://developer.apple.com/documentation/foundation/urlprotectionspace (**unverified**, from prior knowledge)
- NextcloudKit 7.8.3, GPL-3.0: https://github.com/nextcloud/NextcloudKit
- WebDAV-Swift: https://github.com/skjiisa/WebDAV-Swift
- FileProvider: https://github.com/amosavian/FileProvider
- neon 0.37.1: https://github.com/notroj/neon (licence text **unverified**)
- curl NTLM opt-in: https://github.com/curl/curl/blob/master/docs/DEPRECATE.md
- **Unverified**: ownCloud's chunking variants; rejection of chunked bodies by specific servers.
