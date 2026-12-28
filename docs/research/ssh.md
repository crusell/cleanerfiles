# SSH / SFTP / SCP / terminal: build-versus-bring research

Date: 2026-12-27. Target: macOS 27+, arm64, Swift 6, Developer ID, protocol engine in an XPC helper.
Licences allowed: MIT/BSD/Apache-2.0/ISC/curl, LGPL (dynamic). No GPL.

Method: GitHub REST API (unauthenticated), raw repository files, project web sites, and the local machine (`ssh -V`, man pages). Every claim has a URL. "NOT VERIFIED" marks what I could not confirm from a primary source. "From memory" marks general protocol knowledge that I did not re-check.

---

## 1. Candidate table

| Candidate | Latest | Licence | Last push | Verdict |
|---|---|---|---|---|
| apple/swift-nio-ssh | 0.15.5 (2026-12-16) | Apache-2.0 | 2026-12-25 | Transport only. No RSA, no agent, no SFTP/SCP. |
| orlandos-nl/Citadel | 0.12.1 (2026-04-04) | MIT | 2026-06-12 | Pins an old nio-ssh fork with an unpatched critical CVE. Not usable as is. |
| libssh2 | 1.11.1 (2024-10-16) | BSD-3-Clause | 2026-12-25 | Solid but no release for 26 months. No config, no ProxyJump. |
| libssh | 0.12.2 (date NOT VERIFIED, after 2026-02-10) | LGPL-2.1 | mirror 2026-12-23 | Most complete library. Needs own dylib build + OpenSSL. |
| russh (Rust) | v0.67.1 (2026-12-22) | Apache-2.0 | 2026-12-22 | Complete and modern, but adds a Rust toolchain and an FFI layer. |
| /usr/bin/ssh subprocess | OpenSSH_10.5p1, LibreSSL 3.3.6 on macOS 27.2.1 | system | Apple | All user-facing SSH features for free. Control via stdio + askpass. |

Sources: https://api.github.com/repos/apple/swift-nio-ssh , https://api.github.com/repos/orlandos-nl/Citadel , https://api.github.com/repos/libssh2/libssh2 , https://libssh2.org/ , https://www.libssh.org/ , https://api.github.com/repos/Eugeny/russh , local `ssh -V`.

---

## 2. apple/swift-nio-ssh

- Version 0.15.5, released 2026-12-16. https://github.com/apple/swift-nio-ssh/releases
- Still 0.x: no API stability promise. Releases in 2026: 0.14.0 (07-06), 0.14.1 (07-15), 0.15.0 (07-28), 0.15.1 to 0.15.5 (10-26 to 12-16).
- Package.swift: swift-tools-version 6.2, macOS 10.15+, depends on swift-nio (from 2.81.0), swift-crypto (1.0.0..<6.0.0), swift-atomics. https://raw.githubusercontent.com/apple/swift-nio-ssh/main/Package.swift
- README states the scope: "Modern cryptographic primitives only": Ed25519 and ECDSA P256/P384/P521, AES-GCM, x25519. https://github.com/apple/swift-nio-ssh/blob/main/README.md
- Key exchange (source): the implementations are elliptic-curve only (curve25519 and ECDH NIST curves). No DH groups, no ML-KEM, no sntrup. https://github.com/apple/swift-nio-ssh/blob/main/Sources/NIOSSH/Key%20Exchange/SSHKeyExchangeStateMachine.swift
- Ciphers (source): only `aes128-gcm@openssh.com` and `aes256-gcm@openssh.com`. No chacha20-poly1305, no AES-CTR. https://github.com/apple/swift-nio-ssh/blob/main/Sources/NIOSSH/TransportProtection/AESGCM.swift
- Compression: `none` only (same state machine file).
- Host key / user key types: ssh-ed25519, ecdsa-sha2-nistp256/384/521. https://github.com/apple/swift-nio-ssh/blob/main/Sources/NIOSSH/Keys%20And%20Signatures/NIOSSHPublicKey.swift
- RSA: not supported. PR #219 "Add RSA key support (ssh-rsa, rsa-sha2-256, rsa-sha2-512)" has been open since 2025-12-28. https://github.com/apple/swift-nio-ssh/pull/219
- Certificates: `NIOSSHCertifiedPublicKey` exists for ed25519 and ECDSA `-cert-v01@openssh.com` types. https://github.com/apple/swift-nio-ssh/blob/main/Sources/NIOSSH/Keys%20And%20Signatures/NIOSSHCertifiedPublicKey.swift . Open issue #225: it does not advertise certificate support in public key algorithms. https://github.com/apple/swift-nio-ssh/issues/225
- Agent: no agent client. Issue #189 open since 2025-02-03. PR #220 (external signers in NIOSSHPrivateKey, the hook an agent needs) is open, not merged, last updated 2026-11-26. https://github.com/apple/swift-nio-ssh/issues/189 , https://github.com/apple/swift-nio-ssh/pull/220
- Agent forwarding: channel types are `session`, `directTCPIP`, `forwardedTCPIP` only (README). No auth-agent channel.
- Private key file parsing: not included. Issue #66 "Support OpenSSH Keys" open since 2021. https://github.com/apple/swift-nio-ssh/issues/66
- Rekeying: state machine has rekey states, but issue #250 (open, 2026-10-06, re-confirmed on 0.15.5 on 2026-12-20 by a commenter) reports that channel data written during a peer-initiated rekey is silently dropped. That is silent corruption of a long transfer. https://github.com/apple/swift-nio-ssh/issues/250 . Related #256 / PR #257: child channel stalls when WINDOW_ADJUST is refused during key exchange. https://github.com/apple/swift-nio-ssh/issues/256
- Keepalive: NOT VERIFIED. I found no keepalive issue or API in the files I read.
- Security: one published advisory, GHSA-998x-vgvp-xwpc (critical): unauthenticated out-of-bounds stack write via oversized ECDSA signature. Fixed in 0.14.1 per the release note "Reject oversized ECDSA signature mpints". https://github.com/apple/swift-nio-ssh/security/advisories , https://github.com/apple/swift-nio-ssh/releases/tag/0.14.1 . The CVE number (CVE-2026-43798) comes from an issue comment only: NOT VERIFIED.
- SFTP / SCP: not implemented. The library gives channels; subsystems are the caller's job (README).
- Does not do: ssh_config, known_hosts, keyboard-interactive (NOT VERIFIED either way; README describes password and public key delegates), PPK, FIDO, jump hosts (possible by hand over directTCPIP).

Conclusion: choosing this means writing the SFTP client, key file parsers, agent client, known_hosts, config parser, and RSA + chacha20 + DH yourself, and living with open bug #250.

## 3. orlandos-nl/Citadel

- Version 0.12.1, 2026-04-04. Last push 2026-06-12. 41 open issues + PRs. MIT. https://github.com/orlandos-nl/Citadel/releases
- Package.swift: swift-tools-version 5.9 (Swift 5 language mode, so no Swift 6 strict-concurrency checking of the package itself), macOS 14+. https://raw.githubusercontent.com/orlandos-nl/Citadel/main/Package.swift
- Critical: it depends on `https://github.com/Wellz26/swift-nio-ssh.git` `"0.3.4" ..< "0.4.0"`, not on Apple's package (same file). Issue #141 (open, 2026-09-10) says this fork diverged from Apple's at 0.4.0 in April 2022. A comment of 2026-10-31 says the fork lacks the fix for the critical ECDSA advisory above. https://github.com/orlandos-nl/Citadel/issues/141 . I did not audit the fork myself: the dependency line is verified, the "lacks the fix" statement is NOT VERIFIED beyond the issue. Note the issue text says Apple is at "0.9.1" while Apple's releases page shows 0.15.x; I could not reconcile that.
- Adds on top of nio-ssh (source tree): RSA (`Insecure.RSA`), AES-CTR, diffie-hellman-group14-sha1/sha256, OpenSSH private key parsing with bcrypt, jump hosts (`jump(to:)`), PTY/TTY, exec, direct TCP/IP. https://github.com/orlandos-nl/Citadel/tree/main/Sources/Citadel , README.
- Auth methods: password, rsa, ed25519, p256/p384/p521, custom delegate. No agent, no keyboard-interactive helper. https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SSHAuthenticationMethod.swift . A `SSHCert.swift` file exists; I did not read it.
- SFTP client: v3 only. Message set: open, close, read, write, mkdir, stat, fstat, readdir, opendir, realpath, remove, rmdir, rename, setstat, fsetstat. https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SFTP/SFTPMessage.swift
  - Missing from that list: lstat, readlink, symlink, and every `extended` request (statvfs@openssh.com, posix-rename@openssh.com, fsync@openssh.com, hardlink, limits, copy-data).
  - Writes are cut into 32,000-byte slices sent one after another. https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SFTP/Client/SFTPFile.swift . No pipelined reads: issue #68 "SFTP file read very slow" open since 2024-08-22, maintainer agrees parallel reads are the fix, not done. https://github.com/orlandos-nl/Citadel/issues/68
  - Issue #73 "listDirectory returns only 100 files" open since 2024-10-17, cause unknown. https://github.com/orlandos-nl/Citadel/issues/73
  - Issue #118 segmentation fault, open. https://github.com/orlandos-nl/Citadel/issues/118
- SCP: none.
- known_hosts, ssh_config, PPK, FIDO: none found in the source tree.

Conclusion: do not adopt. Useful as reference code only.

## 4. libssh2

- Latest release 1.11.1, 2024-10-16. https://libssh2.org/ . Master is active (pushed 2026-12-25) and calls itself 1.11.2_DEV. https://github.com/libssh2/libssh2/blob/master/RELEASE-NOTES . So many fixes below are unreleased: you would ship a master snapshot or the 2024 release.
- Licence BSD-3-Clause. https://github.com/libssh2/libssh2/blob/master/README.md
- Crypto backends: OpenSSL (>=1.1.1), LibreSSL (>=3.7), mbedTLS (>=3.1.0), wolfSSL (>=5.4.0) per master release notes; libgcrypt and WinCNG exist too (from memory, NOT VERIFIED in this pass).
- Algorithms on master (string tables in source):
  - KEX: mlkem768x25519-sha256, mlkem768nistp256-sha256, mlkem1024nistp384-sha384, curve25519-sha256, ecdh-sha2-nistp256/384/521, DH group14-sha256/16/18, group-exchange-sha256, legacy SHA-1 groups (off by default on master), strict-kex. https://github.com/libssh2/libssh2/blob/master/src/kex.c
  - Ciphers: chacha20-poly1305@openssh.com, aes128/256-gcm@openssh.com, aes-ctr, aes-cbc, legacy ones. https://github.com/libssh2/libssh2/blob/master/src/crypt.c
  - Host keys: ssh-ed25519, ecdsa, rsa-sha2-256/512, ssh-rsa, plus cert variants. https://github.com/libssh2/libssh2/blob/master/src/hostkey.c
  - ML-KEM is master only; whether 1.11.1 has it: NOT VERIFIED (I believe not).
- API surface (header): agent (`libssh2_agent_init`, `libssh2_agent_set_identity_path`, `libssh2_agent_sign`), known_hosts read/write incl. hashed type (`LIBSSH2_KNOWNHOST_TYPE_SHA1`), keyboard-interactive, FIDO via callback (`libssh2_userauth_publickey_sk`), keepalive (`libssh2_keepalive_config`), keys from memory. https://github.com/libssh2/libssh2/blob/master/include/libssh2.h
- SFTP: v3, with statvfs, fstatvfs, fsync, posix-rename. https://github.com/libssh2/libssh2/blob/master/include/libssh2_sftp.h . SCP: legacy rcp-style `libssh2_scp_recv2` / `libssh2_scp_send64` (same header family; release notes mention scp_recv2).
- SFTP performance: packets capped at 30,000 bytes (`MAX_SFTP_OUTGOING_SIZE`, `MAX_SFTP_READ_SIZE`). https://github.com/libssh2/libssh2/blob/master/src/sftp.h . Pipelining is internal read-ahead / write-behind, not an API you control. History of slow SFTP: https://daniel.haxx.se/blog/2010/12/08 , https://daniel.haxx.se/blog/2014/05/14/ (old data).
- Not included: ssh_config parsing, ProxyJump (must be built with a direct-tcpip channel plus custom send/recv callbacks), PPK, agent forwarding helper. NOT VERIFIED for the negative on PPK.
- Security in the last two years: GitHub shows "There aren't any published security advisories". https://github.com/libssh2/libssh2/security/advisories . But master release notes list memory-safety fixes that are not in any release, e.g. "openssl: fix potential OOB read/write with AES-GCM in ssh2_cipher_crypt() (GHSA-c4f7-cvfc-33j7)", "session: fix heap-buffer-overflow in session_startup()", "knownhost: fix OOB reads", "sftp: cap readdir response size and fix window adjust overflow". https://github.com/libssh2/libssh2/blob/master/RELEASE-NOTES . CVE numbers for these: NOT VERIFIED (none found).
- SwiftPM / prebuilt: DimaRU/Libssh2Prebuild (MIT wrapper, last release 1.11.0 + OpenSSL 1.1.1w, 2024-01-10: stale, OpenSSL 1.1.1 is end of life). https://github.com/DimaRU/Libssh2Prebuild . cryptomator/libssh2-swiftpm (libssh2 with OpenSSL compiled from source, pushed 2026-12-25, iOS focus). https://github.com/cryptomator/libssh2-swiftpm . Wrappers: Shout (last push 2024-06, needs Homebrew libssh2) https://github.com/jakeheis/Shout ; NMSSH (last release 2018) https://github.com/NMSSH/NMSSH ; SwiftSH (last push 2021) https://github.com/Frugghi/SwiftSH . All three are dead for our purpose.

## 5. libssh (libssh.org)

- Latest 0.12.2, a security release (CVE-2026-59843, DoS via zero advertised channel packet size); 0.11.5 on the old branch. https://www.libssh.org/ . Exact date NOT VERIFIED (git.libssh.org sits behind a bot check which I did not bypass; the GitHub mirror CHANGELOG on master tops out at 0.12.0, 2026-02-10).
- Licence LGPL (README: "under the terms of the LGPL"; GitHub API reports NOASSERTION; mft, which bundles it, declares LGPL-2.1). https://github.com/libssh/libssh-mirror/blob/master/README . Must be shipped as a dylib/framework to meet your LGPL rule.
- Build: CMake >= 3.12, zlib, and one of OpenSSL >= 1.1.1, libgcrypt (LGPL), Mbed TLS. https://github.com/libssh/libssh-mirror/blob/master/INSTALL
- Features (doc/mainpage.dox on master and features page): ML-KEM and sntrup761 hybrids on all backends, curve25519, ECDH, DH; chacha20-poly1305, AES-GCM, AES-CTR; ed25519, ECDSA, RSA (rsa-sha2), sk-ssh-ed25519 and sk-ecdsa keys, all with certificate variants; password, publickey, keyboard-interactive, gssapi; agent client and agent forwarding; ssh_config parsing including ProxyJump; known_hosts; PKCS#11; keepalive@openssh.com; pty-req, shell, window-change. https://github.com/libssh/libssh-mirror/blob/master/doc/mainpage.dox , https://www.libssh.org/features/
- 0.12.0 added FIDO/U2F via libfido2 ("Compatible with OpenSSH: should work out of the box"), host-bound pubkey auth, ProxyJump stability fixes. https://github.com/libssh/libssh-mirror/blob/master/CHANGELOG . libfido2 is BSD-2-Clause (from memory) and is one more dependency (plus libcbor).
- SFTP: v3 with statvfs, fstatvfs, hardlink, posix-rename, fsync, `sftp_limits()` (0.11.0), users-groups-by-id (0.12.0). Async pipelined I/O API: `sftp_aio_begin_read/write` + `sftp_aio_wait_*`, documented as "significantly faster" than the sync API. https://github.com/libssh/libssh-mirror/blob/master/doc/sftp_aio.dox , https://github.com/libssh/libssh-mirror/blob/master/include/libssh/sftp.h
- SCP: API exists but was deprecated in 0.10.0 ("Deprecated the SCP API!"), and had a path traversal CVE in 2026 (CVE-2026-0964). Same CHANGELOG. Whether it is still present in 0.12.x headers: NOT VERIFIED.
- CVEs in the last two years (CHANGELOG): CVE-2025-14821, CVE-2026-0964 to -0968, an SFTP extensions overrun, CVE-2026-59843. Many, but disclosed and fixed quickly, with a named security process.
- Performance against libssh2: no current published head-to-head found. libssh ships `tests/benchmarks/bench_sftp.c` (https://sources.debian.org/src/libssh/0.12.0-2/tests/benchmarks/bench_sftp.c). One undated anecdote of slow libssh transfers: https://gitlab.com/libssh/libssh-mirror/-/issues/92 .
- macOS arm64: no official binaries. mplpl/mft (LGPL-2.1, v1.3 of 2026-09-11) builds an xcframework bundling libssh 0.12.2 and OpenSSL 3.6.4 for macOS arm64/x86 and iOS, which proves the build path. https://github.com/mplpl/mft . mft itself is too thin to adopt (password + pubkey, "simple" interactive auth, no agent, no config, no pipelining shown).
- PPK: NOT VERIFIED (I believe libssh does not read PuTTY keys).

## 6. Other options (brief)

- russh (Rust, Apache-2.0, v0.67.1, 2026-12-22). README lists: ML-KEM and sntrup hybrids, curve25519, ECDH, DH; chacha20-poly1305, AES-GCM/CTR/CBC; ed25519, RSA (rsa-sha2), ML-DSA hybrids; OpenSSH certificates; keyboard-interactive; agent forwarding channels; PuTTY PPK; hashed known_hosts; crypto backend aws-lc-rs or ring; SFTP via the separate russh-sftp crate. https://github.com/Eugeny/russh . Agent client and ssh_config parsing: NOT VERIFIED from the README excerpt (russh-config crate exists, from memory). Cost: Rust toolchain in the build, a C ABI or UniFFI layer you write, async bridging across FFI.
- gaetanzanella/swift-ssh-client: last push 2023-10. Dead. https://github.com/gaetanzanella/swift-ssh-client
- mft: see above.

## 7. Shelling out to /usr/bin/ssh, sftp, scp

- Shipped on this machine (macOS 27.2.1): `OpenSSH_10.5p1, LibreSSL 3.3.6` (local `ssh -V`). Upstream latest is 10.6 (2026-10-06), portable 10.6p2 (2026-11-05). https://www.openssh.com/releasenotes.html
- Local `ssh -Q` shows mlkem768x25519-sha256, sntrup761, chacha20-poly1305, sk-ssh-ed25519 and sk-ecdsa key types, ssh-mldsa44-ed25519. `/usr/libexec/ssh-sk-helper` and `/usr/lib/ssh-keychain.dylib` exist. `ssh -G` prints `securitykeyprovider $SSH_SK_PROVIDER`, so whether FIDO keys work with no extra provider library on Apple's build is NOT VERIFIED (needs a hardware test).
- `SSH_ASKPASS_REQUIRE=force` is documented in the local `man ssh`: every password, passphrase, keyboard-interactive prompt and host key confirmation goes to a helper program we supply.
- Pros: full ~/.ssh/config (Include, Match, ProxyJump, ProxyCommand, IdentityAgent, CertificateFile), agents (system, 1Password, Secretive) with zero code, FIDO, certificates, UseKeychain, post-quantum KEX, ControlMaster multiplexing, Apple ships security fixes. Behaviour is identical to the user's terminal, which is what users compare against.
- Cons: parsing `sftp` batch output is brittle (file names with newlines, locale, no structured errors); progress and cancel are coarse; version differs per macOS release; one process per connection; a sandboxed helper cannot freely exec it or read ~/.ssh (fine for an unsandboxed Developer ID helper; rules out a later Mac App Store build).
- Better variant: do not run `sftp` at all. Run `/usr/bin/ssh -s <host> sftp` and speak the binary SFTP protocol on its stdin/stdout. This is how OpenSSH's own `sftp` and `scp` work (from memory; see sftp(1) `-S` option). We then own an SFTP v3 codec in Swift (a small, stable, frozen protocol) and get exact control of pipelining, while OpenSSH owns crypto, auth, config and agents.

## 8. Question 1: what "SCP support" must mean

- OpenSSH 9.0 switched `scp` to the SFTP protocol by default; `-O` selects legacy scp/rcp. https://www.openssh.com/txt/release-9.0
- So for any server with an sftp subsystem, "SCP" in the UI should just be SFTP.
- "SCP support" is only meaningful for servers with no sftp subsystem (embedded devices, routers, locked-down hosts). There it means the rcp protocol over an exec channel: run `scp -t <path>` (upload) or `scp -f <path>` (download), with `-r` and `-p`, and speak the `C0644 <size> <name>` / `D` / `E` / `T` records with single-byte acks (from memory).
- That protocol cannot list, rename, delete or stat. WinSCP says so: "As a GUI client, WinSCP requires that the server provide more functionality than just SCP (which can only transfer files)". https://winscp.net/eng/docs/scp . WinSCP's default is SFTP with fallback to SCP. https://winscp.net/eng/docs/protocols
- A file manager therefore drives a remote shell over exec: `ls -la` (parsed), `mkdir`, `rm`, `mv`, `chmod`, `ln`, `cd`/`pwd`. Requirements: a POSIX-like shell, an `ls` with parseable output, `LC_ALL=C` / unaliased commands, careful quoting of every path. Device shells (BusyBox, Cisco, Dropbear without scp binary) vary. That ForkLift and Transmit do it exactly this way: NOT VERIFIED (their implementations are closed).
- Scope advice: ship SFTP first; make "SCP (legacy)" an explicit per-connection mode with reduced features, tested against BusyBox and Dropbear.

## 9. Question 2: user-expected features, per candidate

Y = out of the box, N = you build it, P = partial, ? = not verified.

| Feature | swift-nio-ssh | Citadel | libssh2 | libssh | russh | /usr/bin/ssh |
|---|---|---|---|---|---|---|
| ~/.ssh/config (Host, Port, User, IdentityFile) | N | N | N | Y | ? | Y |
| ProxyJump / jump hosts | N (manual) | P (API, no config) | N (manual) | Y | N (manual) ? | Y |
| known_hosts read/write, hashed | N | N | Y | Y | Y (hashed read; write ?) | Y |
| ssh-agent client (incl. 1Password, Secretive via socket) | N (PR #220 open) | N | Y | Y | ? | Y |
| IdentityAgent from config | N | N | N (set path by hand) | ? | ? | Y |
| keyboard-interactive / 2FA | ? | N | Y | Y | Y | Y (askpass) |
| Encrypted OpenSSH keys (bcrypt-pbkdf) | N | Y (bug #124 fixed 2026) | Y (backend dependent ?) | Y | Y | Y |
| PuTTY PPK | N | N | ? (believed N) | ? (believed N) | Y | N |
| FIDO / sk keys | N | N | P (callback, you do the token I/O) | Y (libfido2, 0.12) | ? | Y (Apple build: test) |
| Certificates | P (ed25519/ECDSA; issue #225) | ? | Y (master; release ?) | Y | Y | Y |
| RSA rsa-sha2-256/512 | N (PR #219 open) | P (ssh-rsa; sha2 ?) | Y | Y | Y | Y |
| chacha20-poly1305 | N | N | Y | Y | Y | Y |
| Post-quantum KEX | N | N | master only | Y | Y | Y |
| SFTP client | N | P (v3 core, no extensions) | Y | Y (aio) | Y (russh-sftp) | Y (as transport) |
| Legacy SCP | N | N | Y | P (deprecated API) | N ? | Y (`scp -O`, or exec) |
| Interactive shell + PTY | Y (channel) | Y | Y | Y | Y | Y (real pty) |

1Password agent: socket at `~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock`, selected by `IdentityAgent` in ssh_config or `SSH_AUTH_SOCK`; "For clients that support both, IdentityAgent usually takes precedence". GUI apps do not inherit a shell's SSH_AUTH_SOCK, so honouring IdentityAgent matters. ForkLift and Cyberduck are listed as compatible. https://developer.1password.com/docs/ssh/agent/compatibility/ . Secretive works the same way (own socket, from memory, NOT VERIFIED here).

Sources for the table are the per-candidate sections above.

## 10. Question 3: SFTP throughput

Techniques, in order of effect (protocol facts from memory unless a URL is given):
1. Pipelining: keep many READ/WRITE requests outstanding instead of one request per round trip. This is the one that matters on any link with latency. OpenSSH's sftp defaults to 64 outstanding requests of 32 KiB. curl/libssh2 history shows an 8x upload gain from pipelining alone. https://daniel.haxx.se/blog/2010/12/08
2. Request size: 32 KiB is the safe universal size; OpenSSH's server caps reads at about 256 KiB. Ask the server with `limits@openssh.com` and use what it returns (libssh `sftp_limits()`, 0.11.0: https://github.com/libssh/libssh-mirror/blob/master/CHANGELOG). libssh2 is fixed at 30,000 bytes: https://github.com/libssh2/libssh2/blob/master/src/sftp.h . Citadel: 32,000-byte serial writes: https://github.com/orlandos-nl/Citadel/blob/main/Sources/Citadel/SFTP/Client/SFTPFile.swift
3. Channel window: a large initial window (2 MiB or more) and early WINDOW_ADJUST, otherwise pipelining stalls on flow control.
4. Several files in parallel: several channels on one connection (bounded by server `MaxSessions`, default 10) or several connections. One file on several handles helps mainly with per-connection CPU limits.
5. Cipher: AES-GCM on Apple Silicon (hardware AES) is faster than chacha20-poly1305; a single SSH connection is single-threaded on crypto.
6. Avoid extra copies and per-request syscalls in the client; write to disk off the network thread.
7. Small files: latency is dominated by open/fstat/close round trips; pipeline those too, and reuse readdir attributes instead of stat-ing each entry.
8. Server-side copy (`copy-data` extension) and `posix-rename` avoid transfers entirely where supported.

Published benchmarks comparing these libraries: none current found. Only historical material: libssh2 at roughly 25% of OpenSSH speed in 2009-2010 and later fixes (https://daniel.haxx.se/blog/2010/12/05/ , https://daniel.haxx.se/blog/2014/05/14/ , https://libssh2.org/mail/libssh2-devel-archive-2015-03/0082.shtml), a libssh anecdote (https://gitlab.com/libssh/libssh-mirror/-/issues/92), and Citadel issue #68. No benchmark of swift-nio-ssh or Citadel against a C library exists that I could find. We must measure ourselves.

## 11. Question 4: terminal emulator

- migueldeicaza/SwiftTerm: v1.99.6 (2026-12-08), MIT, pushed 2026-12-24, 1,813 stars, 111 open issues + PRs. Package.swift: tools 6.2, Swift 6 language mode, macOS 11+. AppKit `TerminalView` (NSView) and `LocalProcessTerminalView`; optional Metal renderer; Sixel, Kitty and iTerm2 graphics; find bar; thread-safe Terminal instances. Used in shipping SSH clients (Secure Shellfish, La Terminal) and CodeEdit. Its own vtebench table (2026-11-18, M3 Ultra) puts it within 4% of Ghostty 1.4.1 overall. https://github.com/migueldeicaza/SwiftTerm , https://raw.githubusercontent.com/migueldeicaza/SwiftTerm/main/Package.swift . The benchmark is self-reported.
- libghostty: Ghostty is MIT; app 1.4.0 released 2026-10-27 (https://ghostty.org/docs/install/release-notes). `libghostty-vt` (parser + terminal state, no renderer, zero dependencies, C and Zig API) is released separately with `vt-X.Y.Z` tags; latest tag vt-1.1.0. The README calls libghostty-vt "extremely stable" and says the full libghostty is being split into separate libraries, starting with -vt. https://github.com/ghostty-org/ghostty , https://github.com/ghostty-org/ghostty/blob/main/PACKAGING-LIBGHOSTTY.md , https://lib.ghostty.org/vt/ . So a versioned C API exists for the VT core; a versioned, stable API for the full embeddable terminal (renderer + surface): NOT VERIFIED, and the README wording suggests not yet.
- Lakr233/libghostty-spm (MIT, pushed 2026-12-24, 134 stars): third-party SwiftPM package with a prebuilt libghostty static xcframework and Swift/AppKit/SwiftUI wrappers, macOS 13+, Swift 6 mode. https://github.com/Lakr233/libghostty-spm . It tracks the unversioned full library via date-stamped builds: a third-party binary we would have to trust or rebuild (needs Zig).
- Recommendation: SwiftTerm. Pure Swift, SwiftPM, AppKit view, no binary blob, no Zig. Revisit libghostty when the full library has versioned releases.

## 12. Question 5: binary size and build complexity

Sizes are estimates from experience, NOT MEASURED. Measure in the spikes.

| Option | Crypto it drags in | Build | Size (arm64, estimate) |
|---|---|---|---|
| /usr/bin/ssh + own Swift SFTP codec | none in our bundle (system LibreSSL inside ssh) | pure Swift | well under 1 MB |
| swift-nio-ssh (+ own SFTP) | swift-crypto: on Apple platforms it forwards to CryptoKit; `_CryptoExtras` (needed for RSA etc.) compiles vendored BoringSSL. swift-nio-ssl is not needed. | SwiftPM only | 3 to 6 MB (NIO + BoringSSL bits) |
| Citadel | same + BigInt + `_CryptoExtras` | SwiftPM only | similar, slightly more |
| libssh2 | OpenSSL 3 (Apache-2.0) or mbedTLS (Apache-2.0); system LibreSSL is not linkable (no public SDK headers) | CMake cross-build of crypto + libssh2 into an xcframework, in CI | 0.3 MB + 3 to 5 MB libcrypto (mbedTLS under 1 MB) |
| libssh | OpenSSL 3 or mbedTLS; zlib (system); libfido2 + libcbor for FIDO | same, as dylibs for LGPL; sign each dylib; hardened runtime library validation is fine with same Team ID | 0.6 MB + crypto + about 0.5 MB fido |
| russh | aws-lc-rs (needs CMake and a C compiler; Apache-2.0/ISC) or ring | cargo in Xcode build, cbindgen/UniFFI, tokio runtime inside the helper | 4 to 8 MB |

Sources for the dependency facts: Package.swift files and INSTALL / RELEASE-NOTES cited in the sections above; swift-crypto behaviour on Apple platforms is from memory of its README (https://github.com/apple/swift-crypto), not re-read today.

---

## 13. Recommendation

Bring OpenSSH for transport, build the thin layers on top.

1. Transport, auth, config, agents, jump hosts, FIDO, certificates: the system `/usr/bin/ssh`, spawned by the XPC helper, one ControlMaster per connection (private ControlPath in the helper's container), prompts through our own askpass helper (`SSH_ASKPASS_REQUIRE=force`), host key decisions surfaced in our UI.
2. SFTP: our own SFTP v3 client in Swift 6 (actor based) speaking over the stdio of `ssh -s host sftp`. Pipelined reads and writes, `limits@openssh.com`, `statvfs`, `posix-rename`, `fsync`, `hardlink`, `copy-data` when advertised. This is a frozen draft protocol of about 20 message types: a few weeks, fully unit-testable against a local `/usr/libexec/sftp-server` without any network.
3. Legacy SCP: `ssh host 'scp -f|-t'` for bytes plus `ls -la` and friends over exec for listing, as an explicit reduced-feature mode. Later than v1 if time is short.
4. Terminal: SwiftTerm `TerminalView` on a real pty running `/usr/bin/ssh -tt` through the same ControlMaster (no second authentication).
5. Fallback if spike 1 fails: libssh 0.12.x as a signed dylib with OpenSSL 3, built in CI the way mft does. It is the only library that covers config, ProxyJump, agent, FIDO, certificates and pipelined SFTP out of the box within the licence rules.

Why not the others: swift-nio-ssh lacks RSA, agent, chacha20 and has an open data-loss bug under rekey; Citadel pins a four-year-old fork with a known critical advisory; libssh2 has had no release since October 2024 and leaves config, ProxyJump and FIDO to us; russh is good but puts a second language and runtime into the helper.

What this deliberately leaves out: PuTTY PPK keys (convert on import or tell the user; OpenSSH does not read them), a Mac App Store build (sandbox cannot exec system ssh usefully), and independence from Apple's OpenSSH version.

## 14. Top three risks and the spike for each

1. Control and UX through a subprocess. Can we drive every prompt (password, passphrase, 2FA sequences, unknown or changed host key, FIDO touch), map failures to precise errors, cancel cleanly, and survive sleep/wake with ControlMaster? Spike (2 to 3 days): helper + askpass tool; connect to five targets: password, encrypted ed25519 key, 1Password agent via IdentityAgent, keyboard-interactive TOTP, ProxyJump with a FIDO key. Record what stderr and exit codes give us for wrong password, changed host key, timeout, and network drop. Pass = all five work with no terminal and each failure is distinguishable.
2. SFTP throughput and correctness of our own codec over pipes. Spike (2 days): minimal Swift codec (init, open, read, write, close, readdir, limits) with 64 outstanding requests; compare against `/usr/bin/sftp` and Transmit or ForkLift on (a) a 5 GB file on LAN, (b) the same over 80 ms added latency, (c) 20,000 small files, (d) with server `RekeyLimit 1M` to prove no corruption. Pass = within 10% of `/usr/bin/sftp` on (a) and (b), checksums match on (d).
3. Dependence on Apple's OpenSSH build and on helper entitlements. Version and patches vary per macOS release; FIDO needs `SecurityKeyProvider` to work on Apple's build; the helper must read ~/.ssh and reach agent sockets. Spike (1 day): on macOS 27.0 and the current 27.2, from the real XPC helper with hardened runtime and Developer ID signing: run `ssh -V`, a FIDO key login, 1Password and Secretive agent logins, and read of `~/.ssh/config` with `Include`. In the same day, build libssh 0.12.2 + OpenSSL 3 as arm64 dylibs and note build time and size, so the fallback is costed.

Extra item for the decision record: legacy SCP listing by parsing `ls -la` is inherently fragile; test against BusyBox and Dropbear before promising it in v1.
