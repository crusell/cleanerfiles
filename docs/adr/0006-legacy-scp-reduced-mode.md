# 0006: Legacy SCP as a reduced-capability mode

## Status

Accepted, 2026-12-28, amended the same day after spike S12 (passed with changes): the listing commands, the quoting and the detection are corrected below.

## Context

The product lists SCP among its v1 backends ([architecture.md](../architecture.md) section 1).

"SCP" has two meanings.
Since OpenSSH 9.0 the `scp` command uses the SFTP protocol by default, and the option `-O` selects the old protocol.
For any server that has an SFTP subsystem, an "SCP" connection is therefore best served by SFTP.

The old protocol, also called rcp, runs `scp -t <path>` (receive) or `scp -f <path>` (send) on the server through an exec channel and exchanges simple records.
It can only transfer files.
It cannot list a folder, rename, delete or read attributes.
WinSCP states the same: a graphical client needs more from the server than SCP provides.

The servers that still need it are those without an SFTP subsystem: embedded devices, routers, BusyBox systems, and Dropbear installations without `sftp-server`.
A file manager on such a server must run shell commands and parse their output, which depends on the server's shell and its `ls`.

## Decision

1. Legacy SCP is a separate, reduced mode implemented by `SCPBackend` on top of `SSHTransport` ([ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md)).
2. It is used only when the server has no SFTP subsystem. This is detected automatically when the SFTP channel ends before the server's `VERSION` packet while a ControlMaster that carries `cat` is alive ([protocols.md](../protocols.md) section 4.2), or forced by choosing the SCP protocol for the connection.
3. File bytes travel with `scp -t` and `scp -f` over an exec channel.
4. Listing parses the output of an `ls -lan` variant chosen by a probe, in the order GNU, BSD, BusyBox, plain, run with `LC_ALL=C` and `TZ=UTC0` so that messages, dates and the time zone are fixed. The first three variants keep every name intact.
5. Other operations are shell commands (`mkdir`, `rmdir`, `rm`, `mv`, `chmod`, `touch`, `df`) with strict quoting: every path is absolute and inside single quotes with embedded quotes escaped, and the whole script is quoted a second time for the login shell by a rule that also protects `\` and `!`.
6. The backend reports `Capabilities.limited = true`, so the UI shows a "limited" badge.
7. There is no resume, in either direction.

The commands, the record format, the parser and the error mapping are in [protocols.md](../protocols.md) section 5.

## Alternatives rejected

- **Treat SCP as an alias for SFTP only**: simplest, and correct for most servers, but it leaves servers without an SFTP subsystem unreachable. Those servers are the only reason a user selects SCP today.
- **Transfers only, with no browsing**: this is all the protocol itself offers. A dual-pane file manager whose remote pane cannot list a folder is not usable.
- **Run the system `/usr/bin/scp -O`**: it gives no listing either, its progress output is meant for a terminal, and cancellation and error reporting would be coarser than speaking the records ourselves over a channel we already have.
- **Require the user to install `sftp-server`**: not possible on many devices, and not ours to demand.
- **A `cat`-based transfer fallback for servers without an `scp` binary**: more shell variants to test for a rare case. Left out of v1; spike S12 gave no reason to bring it back.
- **Full feature parity through more shell commands** (server-side copy with `cp`, checksums with `sha256sum`, resume with `dd`): each added command multiplies the server variants to test. The mode is deliberately small.

## Consequences

Good:

- Servers without SFTP can be browsed and used, which matches what ForkLift, Transmit and WinSCP offer. That the first two work this way internally is **unverified**; their implementations are closed.
- It reuses the SSH transport: the same authentication, host-key handling, ControlMaster and terminal.
- The reduced feature set is explicit in `Capabilities`, so the UI disables what does not work without knowing the backend.
- The backend is pure Swift and portable, and its parser can be unit-tested with captured output.

Bad:

- Parsing `ls` output is fragile by nature. BusyBox needs a second pass for names it cannot print. Where only plain `ls -lan` works, a name with a newline can forge an entry, and modification times have minute or day precision.
- Operations on names with control characters, newlines included, are refused although such names are listed.
- One exec channel and one shell start per operation makes small operations slow.
- Uploads need the size in advance; there is no resume, no checksum and no server-side copy.
- A server whose login shell is not POSIX-like, or that has no `scp` binary, is not supported.
- Check-then-act shell sequences (for example "target must not exist" before `mv`) are not atomic.
- Shell commands built from file names are a command-injection risk if the quoting rule is ever broken. The rule is one function, covered by tests with hostile names.

## Spikes

- **S12**: run the probe, listing, transfers and every command against BusyBox, Dropbear without `sftp-server`, a GNU userland and a BSD userland, with names containing spaces, quotes and non-ASCII bytes. Pass means every entry except names with newlines is listed correctly and transfers are byte-identical. If it fails, the mode is narrowed or moved out of v1.

Details: [protocols.md](../protocols.md) section 13.

## Spike result

**S12, 2026-12-28: passed with changes.** Targets: Alpine with Dropbear, OpenWrt with Dropbear, Debian with OpenSSH, Chimera Linux with a FreeBSD userland, all over a ControlMaster, and macOS locally. Report: `spikes/S12-scp-listing/RESULT.md`.

- **Listing.** The commands first documented failed on every userland: 48 to 58 of 59 names correct, and forged entries from names with newlines. The four variants of [protocols.md](../protocols.md) section 5.5 listed 65 of 65 entries on the four servers and 60 of 60 on macOS, names with newlines included.
- **Quoting.** With the first rule, a hostile name ran a command when the login shell was fish, and names with `!` broke under tcsh. With the separate outer rule nothing was injected and all 243 test names passed under bash, fish and tcsh. `--` must stand before the first operand and never inside `[ ]`.
- **Length.** Dropbear closes the whole connection on a command longer than 9,000 bytes, so the engine refuses those.
- **Transfers.** The record format is confirmed. Byte-identical both ways, up to 4 GiB + 1 byte on Alpine and Debian. `scp -t` on an existing folder writes into it and reports success, so the target is checked first.
- **Rename.** The overwrite guard let a link to a folder through, and `mv -f` then moved the file into that folder; the guard now stops at such a link.
- **Missing SFTP.** The text `subsystem request failed` never appears through a ControlMaster; the rule in decision 2 replaces it. The behaviour was measured, the detector is not built.
- **Errors.** Matching ignores case, and scp's `not a regular file` is added.

Open: a real BSD, macOS over SSH, older or vendor-built BusyBox, quota errors, ksh as login shell, zsh as login shell on a server (`Unit_SCP_Quoting` covers it locally), races around rename; other locales were tried with GNU `ls` only. `M7-T08` copied the listing captures to `Sources/TestSupport/Fixtures/shell-ls/`. `M7-T09` copied `scp-transcript.txt` to `Sources/TestSupport/Fixtures/scp/transcript.txt`. The error and `r`-without-`x` captures and the probe output stay in `spikes/S12-scp-listing/fixtures/` until `M7-T10` takes them.

## Sources

All checked 2026-12-27 in [research/ssh.md](../research/ssh.md) (section 8) and [research/testing.md](../research/testing.md).

- OpenSSH 9.0 release notes, `scp` switches to SFTP by default: https://www.openssh.com/txt/release-9.0
- WinSCP on the limits of SCP: https://winscp.net/eng/docs/scp
- WinSCP protocol fallback from SFTP to SCP: https://winscp.net/eng/docs/protocols
- Dropbear 2026.95 (2026-12-09): https://matt.ucc.asn.au/dropbear/dropbear.html , https://github.com/mkj/dropbear
- The scp record format (`C` and `T` records, single-byte acknowledgements) was confirmed by S12.
- Dropbear needs an external `sftp-server`: S12 saw it try to start one and fail.
- **Unverified**: that ForkLift and Transmit implement SCP browsing with shell commands.
