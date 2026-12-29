# 0017: Host-key and TLS certificate trust

## Status

Accepted, 2026-12-28. Spike S1 confirmed the SSH part; the options now travel in a generated `-F` file ("Spike result").

## Context

Every remote backend must answer one question before it sends a credential: is this the server the user meant? The backends answer it in two different ways.

SSH (SFTP, legacy SCP, the terminal) uses **host keys**: the server presents a public key, and the client compares it with keys recorded in a **known_hosts file**. A key is identified to people by its **fingerprint**, the SHA-256 hash of the key. There is no authority that vouches for the key, so the usual model is **trust on first use** (TOFU): accept the key the first time, record it, and refuse if it ever changes.

TLS (FTPS, WebDAV over HTTPS, S3) uses **certificates** signed by authorities that the operating system trusts. Many private servers (NAS devices, internal WebDAV, S3-compatible stores) present a self-signed certificate or one for another name. The **leaf certificate** is the server's own certificate in the chain.

Constraints:

- SSH is carried by the system `/usr/bin/ssh` ([ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md)), which makes the host-key decision itself. We can only steer it through options and answer its questions through the askpass helper `cfm-askpass`.
- The app owns the user interface; the engine owns the connections. Trust questions travel from engine to app as `confirmHostKey` and `confirmCertificate` requests ([architecture.md](../architecture.md) section 5).
- Many users already have a populated `~/.ssh/known_hosts`. Asking them to re-approve those hosts would be noise, and noise weakens the warnings that matter.
- Plain FTP and `http://` WebDAV have no server authentication and no encryption at all.

The designed sheets are in design-spec section 11. Design open question 13 proposed "Trust and Connect" as the default button on first contact and "Disconnect" on a changed key.

## Decision

### SSH host keys

1. The app keeps its own known-hosts file at `~/Library/Application Support/org.crusell.cleanerfiles/known_hosts`. Every ssh child, a jump host's included, gets `UserKnownHostsFile` set to that file first and `~/.ssh/known_hosts` second. ssh writes new keys to the first and reads both. We never write to the user's file.
2. `StrictHostKeyChecking=ask`, so ssh asks about unknown keys through askpass and refuses changed keys by itself. `UpdateHostKeys=no`, `HashKnownHosts=no` and `FingerprintHash=sha256` are forced as well. So are `GlobalKnownHostsFile=/etc/ssh/ssh_known_hosts`, `KnownHostsCommand=none`, `VerifyHostKeyDNS=no`, `NoHostAuthenticationForLocalhost=no`, `CheckHostIP=no` and, on macOS, `NoHostAuthenticationForProxyCommand=no`, so that no source the app does not show can make a key trusted.
3. **First contact** shows the host, port, key type and SHA-256 fingerprint, with three choices: **Trust and Connect** (default, Return), **Connect Once**, **Cancel** (Esc).
4. **The default on first contact is Trust and Connect.** Saving the key is what makes a later substitution detectable, so the outcome that protects the user longest is the saved key. Most users cannot verify a fingerprint; a stricter default would add a click without adding verification and would teach people to dismiss trust sheets. To prevent an accidental Return typed while the sheet appears, every trust sheet ignores keyboard and mouse activation of its buttons for 0.75 seconds after it appears, and no trust sheet is raised for a connection started in the background (the pane shows a banner with a Review button).
5. "Trust and Connect" answers ssh with the fingerprint the user saw, which ssh accepts only if it matches the offered key. "Connect Once" refuses the first attempt and reconnects with an empty scratch known-hosts file placed first, approving only that same fingerprint; nothing is saved.
6. **A changed key blocks the connection** with a prominent warning that shows the trusted key and the offered key. **Disconnect** is the default and is bound to both Return and Esc. **Replace Trusted Key…** has no key equivalent and opens a second alert whose default is **Cancel**; **Replace and Connect** has no key equivalent either. No keyboard default leads towards replacement at any step. There is no "Connect Once" for a changed key.
7. If the conflicting key is in `~/.ssh/known_hosts` or the system file, replacement is not offered; the sheet names the file and line. Replaced entries come back unless the confirmed key was stored.
8. If the engine cannot parse ssh's prompt or error output, the connection fails. It never falls back to accepting.

### TLS certificates

9. Every TLS connection is checked by the system trust evaluation with the configured host name, in one shared place in the engine, including FTPS data connections. Minimum version TLS 1.2.
10. When evaluation fails because the issuer is untrusted, the certificate is self-signed, the name does not match, or the certificate is outside its validity dates, the app shows the certificate and the reason and offers a **per-connection exception pinned to the SHA-256 of the leaf certificate**. Default button **Cancel**. Revoked certificates, protocol failures and Amazon endpoints get no exception.
11. There is never a global "accept all certificates" setting, and no exception by host pattern. Pins are stored per connection, are not synced and are not exported.
12. A pinned certificate that later differs is treated like a changed host key: continuing needs a second confirmation whose default is **Cancel**.

### Unencrypted protocols

13. Plain FTP and `http://` WebDAV (and `http://` S3-compatible endpoints) show a persistent "Not encrypted" indicator that cannot be dismissed, and a warning before the first password is sent, once per saved connection on each Mac and every time for ad-hoc connections.
14. Explicit FTPS never continues without TLS on control and data channels. HTTP clients never follow a redirect to another scheme, host or port.

Details of every flow, button and failure case are in [security.md](../security.md) sections 6 and 7.

## Alternatives rejected

| Alternative | Reason for rejection |
|---|---|
| Use only `~/.ssh/known_hosts` and let the app write to it | The app would modify a file the user and other tools own, and "Forget" or "Replace" in our interface would silently change what Terminal trusts. |
| Use only the app's file and ignore `~/.ssh/known_hosts` | Users would be asked to re-approve every host they already trust, and `@cert-authority` and `@revoked` lines would stop working. |
| `StrictHostKeyChecking=accept-new` (accept unknown keys silently) | The user never sees a fingerprint, so there is no chance to verify even when they could. |
| `StrictHostKeyChecking=no` | Disables the protection against changed keys. |
| `StrictHostKeyChecking=yes` with the app fetching and writing keys itself | We would need our own key-fetching step (`ssh-keyscan`) and our own known-hosts writer, with a gap between what we showed and what ssh then sees. |
| First contact: no default button, or typing "yes" as in a terminal | More friction, no more verification, and habituation to dismissing trust sheets. The accidental-Return risk is handled by the input guard. |
| First contact: "Connect Once" or "Cancel" as the default | "Connect Once" by default means the key is never recorded, so every connection stays as exposed as the first and a later attacker is never detected. |
| Changed key: allow "Connect Once", or put replacement behind a single click | A changed key is the one signal of an active attack that this model gives. One extra deliberate step is cheap for the rare legitimate re-keying. |
| Honour the user's global file, key command or DNS records | A key would be trusted from a source that the app does not show. |
| `UpdateHostKeys=yes` | ssh would add keys to our file that the user never saw. |
| Syncing host keys and TLS pins through iCloud | A compromised iCloud account could then plant trust. Local-only trust also means a connection redirected through sync shows a first-contact sheet. |
| Global "ignore certificate errors" switch, or exceptions per host name | One click would disable authentication for every later connection or for any certificate on that host. A pin limits the exception to one certificate on one connection. |
| Pinning the public key instead of the leaf certificate | Survives certificate renewal with the same key, but is harder to explain and to show; the leaf hash is what certificate viewers display. Renewal of a self-signed certificate is rare and gets the changed-certificate flow. |
| Refusing plain FTP and HTTP entirely | Many devices and legacy hosts offer nothing else, and v1 lists FTP as a backend. Clear, permanent labelling is the honest alternative. |
| Allowing TLS 1.0 and 1.1 behind a setting | Both are obsolete; a setting invites enabling it globally. |

## Consequences

Positive:

- Hosts the user already trusts in Terminal connect without a prompt; hosts trusted in the app do not alter Terminal's behaviour.
- Return never weakens trust on a changed key or a certificate problem.
- Certificate exceptions are narrow and visible per connection.
- Trust data is local, so tampering with synced data cannot create trust.

Negative, and how each is handled:

- TOFU remains: a user who accepts an attacker's key on first contact is not protected. This is the accepted SSH model; the sheet makes the fingerprint easy to copy and compare.
- The flows depend on text that ssh prints (prompt wording, the changed-key error). A macOS update can change it; the design then fails closed and users cannot connect to new or changed hosts until we update. Fixture tests against each macOS release detect this early.
- A user's custom `UserKnownHostsFile`, `GlobalKnownHostsFile`, `KnownHostsCommand` and `VerifyHostKeyDNS` in `~/.ssh/config` are ignored because we force the options ([security.md](../security.md) section 18, item 7: decided, stays ignored in v1).
- "Connect Once" costs a second connection attempt.
- Trust is per Mac: a host approved on one Mac asks again on another.
- Servers that only speak TLS 1.0 or 1.1 cannot be used.
- Design-spec section 11.3 offers "Continue" only for self-signed and untrusted-issuer cases; this ADR also offers it for name mismatch and validity-date failures. The design spec should be updated to match.

## Spikes

- **S1: ssh subprocess and askpass from the hardened XPC engine.** Must confirm on Apple's OpenSSH build: that unknown-key prompts reach askpass and carry host, key type and fingerprint; that a fingerprint is accepted as the answer; that a changed key is refused without a prompt and that the error output identifies the offered key and the conflicting file and line; that the forced options override a conflicting `~/.ssh/config`. Pass criteria and method are in [security.md](../security.md) section 17. On failure of the changed-key parsing, the changed-key sheet loses "Replace Trusted Key…" and tells the user to use "Manage Known Hosts". On failure of the subprocess approach as a whole, the SSH part of this ADR is superseded together with ADR 0005.

## Spike result

**S1, 2026-12-28: confirmed, with one change.** On Apple's `OpenSSH_10.5p1`:

- The unknown-key question reaches askpass with host, key type and fingerprint. It has no hint, so it is recognised by its text; extra lines may stand between its parts.
- A fingerprint is accepted as the answer and the key is stored in the first known-hosts file. After a wrong fingerprint ssh asks once more with a short text, which the engine answers with `no`.
- A changed key is refused without a prompt; the output names the offered fingerprint and the file and line of the old key. A `@revoked` key has its own text and no prompt.
- The forced options override a conflicting `~/.ssh/config`, **except for the ssh that `ProxyJump` starts**, which receives none of our command-line options. With a generated `-F` file both hops used our known-hosts file, even with `StrictHostKeyChecking no` in the user's config.
- ssh connects even if it cannot write the known-hosts file and only prints a warning; the app must report that the key was not saved.

Decided in `M3-T07`: a key in a `GlobalKnownHostsFile` named by the user's config, or printed by a `KnownHostsCommand`, is trusted without a prompt, so these options and their relatives are forced (Decision 2). The cost is that a user who relies on one of them is asked once per host.

## Sources

Checked 2026-12-27 unless noted; taken from [research/ssh.md](../research/ssh.md) and [research/platform.md](../research/platform.md).

- System OpenSSH on macOS 27.2.1: `OpenSSH_10.5p1, LibreSSL 3.3.6` (local `ssh -V`); `SSH_ASKPASS_REQUIRE=force` routes passwords, passphrases, keyboard-interactive prompts and host-key confirmation to the helper (local `man ssh`).
- OpenSSH release notes (upstream 10.6 of 2026-10-06; 9.0 switched `scp` to the SFTP protocol): https://www.openssh.com/releasenotes.html , https://www.openssh.com/txt/release-9.0
- Network.framework and Security TLS options (minimum version, verify block): read from the macOS 27 SDK, `Network.swiftmodule` and `Security.framework/Headers/SecProtocolOptions.h`.
- macOS 27 release notes (the "stricter TLS" note applies to system management processes only): https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes
- FTPS servers that require TLS session reuse on the data connection (why the data connection is checked separately): https://security.appspot.com/vsftpd/vsftpd_conf.html , http://www.proftpd.org/docs/contrib/mod_tls.html
- Design of the sheets: [design-spec.md](../design/design-spec.md) section 11; [open-questions.md](../design/open-questions.md) question 13.
- Behaviour of `StrictHostKeyChecking=ask` on a changed key, a fingerprint as the answer, and precedence over `~/.ssh/config`: measured in S1. [UNVERIFIED] The default of `UpdateHostKeys` when `UserKnownHostsFile` is overridden; the option is forced, so nothing depends on it.
- [UNVERIFIED] How swift-nio-ssl uses the macOS trust store and Keychain identities: listed as not verified in research/ftp-s3-webdav-archives.md.
- [UNVERIFIED] Whether hardware (FIDO) keys work with Apple's ssh build without an extra provider library: research/ssh.md section 7.
