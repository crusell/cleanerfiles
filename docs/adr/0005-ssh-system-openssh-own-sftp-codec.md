# 0005: System OpenSSH as SSH transport, own SFTP codec

## Status

Accepted, 2026-12-28, amended the same day after spikes S1 and S8 (both passed with changes) and S4 (passed except for one large-file case that is still open). S2 (agent sockets) is open.

## Context

CleanerFiles needs SSH for three things: SFTP file access, legacy SCP for servers without SFTP, and a built-in terminal.

Users compare an SSH client with the `ssh` command in their terminal.
They expect their `~/.ssh/config` to apply (host aliases, `Include`, `Match`, `ProxyJump`, `ProxyCommand`, `IdentityAgent`, `CertificateFile`), their agent to be used (the system agent, 1Password, Secretive), and hardware keys, certificates and current algorithms to work.

The engine is a bundled XPC service distributed with Developer ID and without App Sandbox ([architecture.md](../architecture.md) sections 1 and 2), so it may start system binaries and read `~/.ssh`.
The licence policy allows MIT, BSD, Apache-2.0, ISC and the curl licence, and LGPL only when dynamically linked.

On macOS 27.2.1 the system client is `OpenSSH_10.5p1, LibreSSL 3.3.6`.
It offers post-quantum key exchange, chacha20-poly1305 and security-key (FIDO) key types.
The `SSH_ASKPASS_REQUIRE=force` setting, documented in the local `man ssh`, sends every password, passphrase, keyboard-interactive prompt and host-key confirmation to a helper program.

SFTP version 3, the version OpenSSH speaks, is a frozen draft protocol with about 20 message types.
Throughput depends mostly on pipelining, which means keeping many read or write requests outstanding; OpenSSH's own client keeps 64 requests of 32 KiB outstanding.

## Decision

1. **Transport**: the engine starts the system `/usr/bin/ssh`. One ControlMaster process per connection holds the authenticated link. It is not started with `-N`: it carries one idle channel on a pipe of the engine, so that it ends when the engine dies; its ControlPath socket lives in an app-owned directory with mode 0700 and a short path. Sessions and the terminal are further `ssh` processes that open channels through that socket without authenticating again. Each of them gets `ProxyCommand=/usr/bin/false`, so that it cannot log in by itself when the master has gone.
2. **Prompts**: every `ssh` process runs with `SSH_ASKPASS` pointing to the bundled `cfm-askpass` and `SSH_ASKPASS_REQUIRE=force`. `ssh` is started with a generated `-F` file, because options on the command line do not reach a jump host's `ssh`. The helper forwards each prompt to the engine over a Unix socket; the engine turns it into a credential or host-key request to the app.
3. **SFTP**: our own SFTP version 3 codec in Swift speaks over the standard input and output of `ssh -s <host> sftp`. It pipelines reads and writes and uses the OpenSSH extensions `posix-rename`, `statvfs`, `fsync`, `hardlink`, `limits` and `copy-data` where the server offers them.
4. **Configuration**: `~/.ssh/config` is honoured by default because `ssh` reads it. The generated file includes it after our forced options; a per-connection option leaves it out.
5. **Host keys**: an app-owned known-hosts file is passed with `UserKnownHostsFile`, and `StrictHostKeyChecking=ask` questions are answered through askpass. The trust policy is in [security.md](../security.md) and [ADR 0017](0017-host-key-and-certificate-trust.md).
6. **Agents**: whatever `IdentityAgent` or `SSH_AUTH_SOCK` resolves to, with a per-connection override of the agent socket path.
7. **Fallback**: `SSHTransport` hides the subprocess behind the `SSHChannelProvider` protocol. If spike S1 fails, the documented replacement is libssh 0.12.x built as an LGPL dylib with OpenSSL.
8. **PuTTY PPK keys** are not supported in v1.

The wire-level detail is in [protocols.md](../protocols.md) sections 3 and 4.

## Alternatives rejected

- **apple/swift-nio-ssh (0.15.5)**: transport only. It has no RSA keys (pull request open since 2025-12-28), no chacha20-poly1305, no Diffie-Hellman groups, no agent client, no key-file parsing, no `ssh_config`, no known-hosts handling and no SFTP. Open issue #250 reports channel data silently dropped during a peer-initiated rekey, which would corrupt long transfers. We would have to write everything users expect.
- **Citadel (0.12.1)**: depends on a fork of swift-nio-ssh pinned to versions from 2022. An issue states that the fork lacks the fix for a critical advisory; the dependency line is verified, the missing fix is **unverified** beyond that issue. Its SFTP client has no extensions, no pipelined reads and open bugs (100-entry listings, a crash).
- **libssh2 (1.11.1)**: no release since 2024-10-16, while the development branch lists memory-safety fixes that are in no release. It leaves `ssh_config`, `ProxyJump` and FIDO token handling to us, and caps SFTP packets at 30,000 bytes.
- **russh (0.67.1)**: complete and modern, but it adds a Rust toolchain, a foreign-function layer that we would write, and a second asynchronous runtime inside the engine.
- **libssh (0.12.2) as the primary choice**: the most complete library, kept as the fallback. As the first choice it would cost a CI build of two dylibs (libssh and OpenSSL, plus libfido2 for hardware keys), a duty to track its security releases, and behaviour that differs from the user's terminal.
- **Running `/usr/bin/sftp` in batch mode**: its text output is brittle to parse (file names with newlines, no structured errors) and gives coarse progress and cancellation. Speaking the binary protocol over `ssh -s` avoids this.

## Consequences

Good:

- Every user-facing SSH feature works as it does in the user's terminal, with no code of ours: configuration, jump hosts, agents, certificates, FIDO keys, post-quantum key exchange.
- Apple ships the security fixes for the cryptography. Our bundle contains no SSH cryptography and no additional binary size.
- ControlMaster multiplexing gives extra transfer sessions and the terminal without a second authentication.
- The codec is small, pure Swift, portable to Linux, and testable against a local `sftp-server` without a network.
- We control pipelining, request size and cancellation exactly.

Bad:

- We depend on Apple's OpenSSH build. Its version, prompt texts and error texts can change with any macOS release; the engine classifies those texts, so each release needs a regression run.
- Errors arrive as text on standard error and an exit status of 255, which is less precise than a library's error codes.
- One process per channel, and pipes between `ssh` and the engine; the SSH channel window is outside our control.
- A sandboxed build (Mac App Store) is ruled out for as long as the subprocess provider is the only one.
- PuTTY PPK keys must be converted by the user.
- Agent sockets of 1Password and Secretive live in another team's container, which macOS 27 protects; the 1Password socket was reachable in S2, signing and Secretive are unverified.

## Spikes

- **S1**: drive five login types through `cfm-askpass` from the signed, hardened XPC engine and record prompts, errors and exit codes. Failing it switches the provider to libssh.
- **S2**: reach the 1Password and Secretive agent sockets under macOS 27 container protection. Failing it adds user guidance, not a design change.
- **S4**: compare codec throughput with `/usr/bin/sftp` (5 GB on a LAN, with 80 ms latency, 20,000 small files, forced rekeying). Pass is within 10% and matching checksums.

Details: [protocols.md](../protocols.md) section 13.

## Spike result

**S1, 2026-12-28: passed with changes; open for manual steps.** Hardened engine and askpass tool with a development signature, macOS 27.2.1, `OpenSSH_10.5p1`, server OpenSSH 10.0p2 in a container; 53 of 53 checks passed with `JoinExistingSession` true and with false. Report: `spikes/S01-ssh-askpass/RESULT.md`.

- Password, encrypted Ed25519 key, private agent (three ways of naming it), password plus one-time code, and `ProxyJump` with passwords all work, with no terminal and no `DISPLAY`.
- The host-key question carries no hint and is recognised by its text. Answering with the fingerprint works. A changed key gives no prompt and a parseable error; a revoked key has its own text.
- Prompts name the resolved host, never the port; a jump host with the same `user@host` as the target gives identical prompts.
- The exit status is always 255, so failures are told apart by standard error ([protocols.md](../protocols.md) section 3.6).
- Command-line options do not reach the jump host's `ssh`. Hence the generated `-F` file, with `ControlMaster no` and `ControlPath none` in it and the system-wide file included last.
- Mux clients log in by themselves when the master has gone or refuses a session, also with `BatchMode=yes`; `ProxyCommand=/usr/bin/false` stops this.
- `IdentityFile` adds to the user's list, so "SSH Key" is not "only that key" while `~/.ssh/config` applies.
- Cancelling must signal the process group. A master started with `-N` survives a killed engine and ends on `ssh -O exit`; S8 changed how it is started.
- The control socket appears only after authentication; a ControlPath of 86 bytes works and 87 fails.
- `ControlMaster=ask` costs 2 to 41 ms per session.
- The peer check on the askpass socket rejects impostors with a valid token.

Open: FIDO keys, directly and as a jump hop, and the `none` hint; Developer ID and notarised build; sleep and wake; macOS 27.0; a real `~/.ssh/config`; the forced values of `PasswordAuthentication` and `KbdInteractiveAuthentication`. The fixture file of prompts, the container images and the test suite were not moved into the repository; roadmap tasks `M3-T01`, `M3-T05` and `M3-T06` create them.

**S2, 2026-12-28: open.** From the engine, the 1Password agent accepted a connection and listed two identities. No signature was requested, so a login with a 1Password key is **not shown**, nor is it shown that no grant is needed. Secretive was not installed; the system agent and Full Disk Access on and off were not tested. An unreachable agent and "no key accepted" look the same in `ssh`'s output; the engine tells them apart by connecting to the socket first.

**S8, 2026-12-28: two changes to the transport.** macOS with `OpenSSH_10.5p1` and Linux with `OpenSSH_9.6p1`. Report: `spikes/S08-linux-portability/RESULT.md`; the rest is in [ADR 0014](0014-test-infrastructure.md).

- `ssh -M -N` outlives an engine that exits or is killed, on both platforms. A master that carries `sftp` or `cat` on an engine pipe was gone within 15 ms. It still stays while another channel is open whose remote command ignores end of input, so exec channels need a kill path.
- Foundation `Process` cannot supervise a ControlMaster on Linux; `posix_spawn` works on both platforms and is used on both.
- Prompts, SFTP and exec channels, cancelling and the removal of the control socket work with such a master as with `-N`. On `SIGTERM` it ends with status 255 instead of 0.

Open: servers that refuse SFTP or `cat` on the master's channel, a network that is blackholed when the engine dies, and the real XPC engine.

**S4, 2026-12-28: passed for the codec, rekeying, small files and 80 ms of latency; large files without latency are open.** Our codec over the pipes of an `ssh` child against `/usr/bin/sftp` (`OpenSSH_10.5p1`), server OpenSSH 10.0p2 in a container on the same M1 Mac. The Mac was busy, so nearly all timings were taken under load. A second, independent run checked the results. Report: `spikes/S04-sftp-throughput/RESULT.md`.

| Run | Time compared with `sftp` | Limit |
|---|---|---|
| 5 GiB, no added latency | download 0.84, second run 0.90; upload 1.01, second run **1.11** (medians of 3) | 1.10 |
| 1 GiB with 80 ms | download 1.01, upload 0.95 (medians of 3) | 1.10 |
| 5 GiB with 80 ms | download 1.00, upload 0.95 (one run) | 1.10 |
| 20,000 files of 4 KiB, 4 at a time | download 0.58, upload with the engine's steps 0.66 | 1.20 |
| The same, one at a time | download 0.72, upload with the engine's steps **1.60** | 1.20 |

- Without latency the test cannot decide. Three earlier download sessions under more load gave 1.95, 1.58 and 1.12, and the container's disk limits uploads for both clients. Nothing points to a slow codec: it used 19 to 27% less CPU time than `sftp` for 5 GiB, and without `ssh` in between it was faster. Repeat it on a quiet Mac against a server on a LAN.
- 12 of 12 transfers of 1 GiB matched by SHA-256 with server `RekeyLimit 1M`. In memory the codec encodes 37 to 56 GiB/s and decodes 15 to 21 GiB/s in packets of the full size.
- **Chosen**: the request size of `limits@openssh.com` (261,120 bytes with OpenSSH), at most 64 requests or 8 MiB outstanding, which makes 32 requests of that size. Large requests are clearly faster than 32 KiB. The number of outstanding requests was not settled by measurement.
- Pipe I/O runs on two threads of its own, not on actors. Pipes were faster than a socket pair.
- One channel per file is enough. Two channels were faster at 80 ms (18.1 s against 24.3 s for 512 MiB); that is an option for later.
- The `ssh` child was seen at 152 MB while our process stayed at 8 MB, so memory tests measure the engine without its children.
- The small-file runs used 4 files at a time on one SFTP session; the design gives each running item a session of its own, which was not measured.

Open: a real LAN, small files with latency, packet loss, and the signed engine.

## Result of M3-T06

On macOS the behaviour measured in S1 and S8 holds in `SSHProcessTransport`: no `ssh` is left within 1 s after `SIGKILL` of the process that holds a connection, a jump host's included, and a master kept alive by `sleep 60` ends with `ssh -O exit`. Linux was not run.

## Result of M3-T15

File data is read and written through our codec with pipelining ([protocols.md](../protocols.md) sections 4.2 and 4.3). Decided here:

- A refused `WRITE` is repaired before the error is thrown: the file is cut at the start of the first refused `WRITE`, or removed. Where that is not possible, the path is kept in `SFTPGapRecord`, in the memory of the engine, and `.resume(at:)` is refused, so the item starts from zero.
- `abort` waits at most 500 ms and keeps the session. The clean-up goes on in the background, waits for the replies and sends `CLOSE`, without changing the file.
- `fsync@openssh.com` has 120 s instead of 30 s.

Rejected: ending the session when the clean-up of an abort takes longer than 500 ms (it would end the session's other transfers); waiting for every reply in `abort` (a cancellation returns within 1 s); a mark in the journal within `M3-T15` (it came with `M2-T18`: `ByteSink.leavesGap` and the column `distrusts_partial_data`).

The record ends with the engine process. After an unclean end the journal therefore marks every remote temporary file that was being written, and it starts from zero (`M2-T18`). `SFTPFileSink` reports a known gap through `leavesGap` (`M3-T22`); a quit while replies are missing is open ([protocols.md](../protocols.md) section 4.3).

## Result of M3-T17

The backend passes the conformance suite against OpenSSH, with and without a chroot, and SFTPGo 2.8.0 (macOS; Linux has not run). Decided here:

- What a server does differently is learnt from its answers and never from its name. At the start of a session one `REALPATH` of `/\` shows if the server takes a backslash for a slash; names with a backslash are then refused. Cost: one round trip for each session. Risk: a server that answers `/` for another reason loses those names.
- `symlinks` stays true for a server that shows links and refuses to make one; `createSymlink` is `unsupported` for that call. Rejected: a capability of its own, which would change the contract for one server.
- A `BAD_MESSAGE` status is an error of one item and does not end the session.
- `SETSTAT` is never sent to a link, at the cost of one `LSTAT` for each `setAttributes`.

## Sources

All checked 2026-12-27 in [research/ssh.md](../research/ssh.md) and [research/platform.md](../research/platform.md).

- System client: local `ssh -V` on macOS 27.2.1, `OpenSSH_10.5p1, LibreSSL 3.3.6`; local `man ssh` for `SSH_ASKPASS_REQUIRE`.
- OpenSSH release notes (upstream 10.6, 2026-10-06): https://www.openssh.com/releasenotes.html
- swift-nio-ssh 0.15.5 (2026-12-16): https://github.com/apple/swift-nio-ssh/releases , https://github.com/apple/swift-nio-ssh/pull/219 , https://github.com/apple/swift-nio-ssh/issues/250 , https://github.com/apple/swift-nio-ssh/issues/189
- swift-nio-ssh advisory GHSA-998x-vgvp-xwpc: https://github.com/apple/swift-nio-ssh/security/advisories (the CVE number CVE-2026-43798 is **unverified**)
- Citadel 0.12.1 (2026-04-04): https://github.com/orlandos-nl/Citadel/releases , https://github.com/orlandos-nl/Citadel/issues/141 (fork lacking the fix: **unverified**), https://github.com/orlandos-nl/Citadel/issues/68
- libssh2 1.11.1 (2024-10-16): https://libssh2.org/ , https://github.com/libssh2/libssh2/blob/master/RELEASE-NOTES , https://github.com/libssh2/libssh2/blob/master/src/sftp.h
- libssh 0.12.2 (release date **unverified**): https://www.libssh.org/ , https://github.com/libssh/libssh-mirror/blob/master/CHANGELOG , https://github.com/libssh/libssh-mirror/blob/master/doc/sftp_aio.dox
- Build path for libssh on macOS arm64, mft 1.3 (2026-09-11): https://github.com/mplpl/mft
- russh 0.67.1 (2026-12-22): https://github.com/Eugeny/russh
- 1Password agent socket and `IdentityAgent`: https://developer.1password.com/docs/ssh/agent/compatibility/
- Secretive: https://github.com/maxgoedjen/secretive/blob/main/FAQ.md (socket file name **unverified**)
- Pipelining history: https://daniel.haxx.se/blog/2010/12/08
- **Unverified**: FIDO keys on Apple's OpenSSH build without an extra provider; signing through the 1Password agent, and Secretive, under macOS 27 container protection; binary-size estimates.
