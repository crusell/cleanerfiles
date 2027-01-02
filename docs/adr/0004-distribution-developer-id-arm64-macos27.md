# 0004: Distribution: Developer ID, no App Sandbox, arm64, macOS 27

## Status

Accepted, 2026-12-28. Spikes S1 and S13 showed that the hardened engine works under a development signature; a Developer ID signature is untested. Pending: S5 (manual steps: Full Disk Access with a grant, Trash "Put Back") and S6 (CloudKit and synchronizable Keychain under Developer ID).

## Context

CleanerFiles is a dual-pane file manager with remote backends. Three facts shape how it can be shipped.

First, a file manager must reach any folder the user can reach, and it must do so from two processes: the app, which browses, and the engine (`CleanerFilesEngine.xpc`), which performs every mutating file operation and all network I/O ([architecture.md](../architecture.md) section 2).

Second, SSH transport is the system OpenSSH client, `/usr/bin/ssh`, run as a child process ([ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md)). That child must read `~/.ssh`, reach SSH agent sockets, and create a control socket.

Third, the product owner fixed the platform: macOS 27 or later, Apple silicon only, no Mac App Store build in v1.

Terms used below. **Developer ID** is Apple's programme for distributing Mac software outside the Mac App Store: the developer signs with a Developer ID certificate and Apple **notarizes** the build, meaning Apple scans it and issues a ticket that Gatekeeper checks on first launch. The **hardened runtime** is a set of code-signing protections (no code injection, no unsigned executable memory, library validation) that notarization requires. The **App Sandbox** is a separate, optional restriction that confines a process to its own container plus files the user hands it. A **provisioning profile** is a signed file embedded in the app that authorises restricted entitlements such as CloudKit and Keychain access groups.

Facts from research (checked 2026-12-27):

- macOS 27 runs only on Apple silicon; with a deployment target of 27.0, Xcode 27 builds arm64 only by default.
- Developer ID distribution does not require the App Sandbox; notarization requires the hardened runtime.
- CloudKit, push notifications, Keychain sharing and app groups are available to Developer ID builds, through a Developer ID provisioning profile.
- All macOS app extensions must be sandboxed, even inside a non-sandboxed app. The evidence is Apple Developer Forums search snippets only. [UNVERIFIED]
- A non-sandboxed app is still subject to the privacy system (TCC) and, on macOS 27, is silently denied access to other teams' app containers.

## Decision

1. Distribute outside the Mac App Store, signed with a Developer ID certificate, notarized, with the notarization ticket stapled to the app and to a signed disk image.
2. Enable the hardened runtime on every target (app, engine, `cfm-askpass`, both extensions) with no hardened-runtime exception entitlements. The full per-target table is in [security.md](../security.md) section 13.
3. Do not enable the App Sandbox for the app, the engine or `cfm-askpass`. Enable it for the Finder Sync and Share extensions, as the platform requires.
4. Build for arm64 only. Minimum deployment target macOS 27.0.
5. Do not produce a Mac App Store build. There is one build configuration for release.
6. Sign each nested item separately, from the inside out, without `codesign --deep`. Embed a Developer ID provisioning profile in the app. Since 2026-12-28 release builds are made, signed, notarized and verified on the product owner's Mac by `scripts/release.sh` from a tagged commit, as the sibling apps do ([RELEASING.md](../RELEASING.md)). That is the Mac with the Developer ID certificate in its login keychain, and no other Mac makes a release; CI holds no signing key and runs tests only. (This point used to say that CI made the releases.) The signing identity is "Developer ID Application: Cristoffer Crusell (W6GD3S4634)" in the login keychain, and notarisation uses the `notarytool` keychain profile `cshot-notary`, which the sibling apps share.
7. Superseded on 2026-12-28 by [ADR 0019](0019-auto-update-sparkle.md): v1 updates itself with Sparkle 2 and EdDSA-signed zip archives. (This point used to say that v1 had no automatic update mechanism.)
8. **Identity (decided 2026-12-28).** App name `CleanerFiles`; bundle identifier `org.crusell.cleanerfiles`; team `W6GD3S4634`; public repository `crusell/cleanerfiles` under the MIT licence. The full table is [architecture.md](../architecture.md) section 1.1. The bundle identifier deliberately differs from the siblings' pattern (`org.cleanerbar.CleanerBar`), by the product owner's choice. It must not change after the first release: Keychain items, CloudKit data and the update feed's bundle-identifier check all depend on it.
9. **Artefacts.** A release consists of `CleanerFiles-<version>.dmg` (the first download: a signed, notarized and stapled disk image with an Applications shortcut, built as the siblings build theirs) and `CleanerFiles-<version>.zip` (the stapled app, which is the Sparkle update archive), plus `appcast.xml`. They are attached to the GitHub release `v<version>` together with unversioned copies `CleanerFiles.dmg` and `CleanerFiles.zip`, so that `releases/latest/download/` addresses stay stable.

### What the system-OpenSSH decision would cost a future sandboxed build

A Mac App Store build must be sandboxed, and a sandboxed process passes its sandbox to its children. A sandboxed engine could still start `/usr/bin/ssh`, but that child could not read `~/.ssh/config`, private keys or `known_hosts` without the user granting each location, could not connect to agent sockets outside the container, and could not behave like the user's terminal `ssh`, which is the whole reason for choosing it. A sandboxed build would therefore need:

- a linked SSH library in place of the subprocess, behind the existing `SSHChannelProvider` seam (research names libssh as the candidate; it is LGPL and must be a dynamic library);
- its own handling of host keys, SSH config, jump hosts, agents and hardware keys, which system OpenSSH gives us for nothing today;
- a terminal that runs over a library channel instead of `ssh -tt` on a pseudo-terminal;
- security-scoped bookmarks for every local folder, and no Full Disk Access style browsing;
- a rewrite of the host-key and askpass parts of [ADR 0017](0017-host-key-and-certificate-trust.md) and [security.md](../security.md).

That is a second SSH stack and a different local file model. It is a new product variant, not a build flag.

## Alternatives rejected

| Alternative | Reason for rejection |
|---|---|
| Mac App Store build, alone or alongside Developer ID | Requires the App Sandbox, which breaks arbitrary-path file management and the system-OpenSSH transport as described above. Two variants would double the test matrix. The product owner ruled it out for v1. |
| App Sandbox with Developer ID (sandboxed, but sold directly) | Same technical costs as the Mac App Store build with none of its distribution benefit. |
| Sandbox only the engine | The engine is the process that needs arbitrary file access and starts ssh, so it is the one that cannot be sandboxed. It would, however, contain a parser bug; a narrower version of this idea (a sandboxed archive helper) is recorded in security.md section 18, item 6, and is not in v1. |
| Universal binary (arm64 and x86_64) | macOS 27 does not run on Intel Macs, so the x86_64 slice could never execute. It would add build time and a second libarchive build. The sibling apps build universal (`--arch arm64 --arch x86_64`); this app does not follow them here. |
| Releases made by a GitHub Actions workflow (the decision recorded earlier on 2026-12-28) | Reversed the same day to match the sibling apps: the Developer ID certificate, the notarisation profile and the update key stay in the product owner's login keychain and never enter a CI secret store. The cost is that a release depends on one Mac and one person. |
| Lower deployment target (macOS 26) | `XPCPeerRequirement` exists from macOS 26, but the design uses macOS 27 additions (file descriptors in the Swift XPC API, AppKit and SwiftUI changes) and the product owner fixed 27. Supporting 26 would add an Intel-capable OS and a second design language to test. |
| Unsigned or signed-but-not-notarized distribution | Gatekeeper blocks it by default, and CloudKit and the data protection keychain need entitlements that only a profile-backed signature provides. |
| Hardened-runtime exceptions (`disable-library-validation`, `allow-dyld-environment-variables`) for convenience | They let foreign code load into our processes. The engine accepts any peer signed by our team, so code injection into one of our processes would defeat that check. Nothing in the design needs them: all libraries are static or system-provided, except the Sparkle framework ([ADR 0019](0019-auto-update-sparkle.md)), which is signed by our team and therefore passes library validation. |

## Consequences

Positive:

- The app and engine reach every folder the user can, subject only to the system's privacy prompts. No bookmark bookkeeping.
- System OpenSSH can be used as designed, with the user's own configuration, agents and keys.
- One architecture and one OS version to build and test.

Negative, and how each is handled:

- Without a sandbox, a bug in a parser of hostile data (archives, TLS, protocol replies) is not contained. Mitigations are in security.md: the hardened runtime, Swift parsers, and the rule that only the app can reach the Keychain.
- The system privacy rules still apply and are less predictable for a helper process. Spike S5 showed that the engine's access is attributed to the app; the effect of a grant is still to be checked by hand.
- CloudKit and synchronizable Keychain items depend on a Developer ID provisioning profile, which has more moving parts than a plain signature. Spike S6 proves it end to end.
- No Mac App Store presence, so the app must update itself. Security fixes for bundled libraries reach users through the Sparkle update channel of [ADR 0019](0019-auto-update-sparkle.md).
- Users on Intel Macs or on macOS 26 and earlier cannot run the app.
- Extensions are sandboxed while the app is not, so they cannot share code paths that touch arbitrary files; they pass requests to the app ([ADR 0015](0015-finder-mounting-deferred-extensions-scope.md)).

## Spikes

- **S5: TCC attribution and Full Disk Access for the engine.** If the engine is not covered by a grant made to the app, either onboarding changes or local mutating operations move into the app, which reopens [ADR 0001](0001-process-model-xpc-engine.md). This ADR's "no sandbox" decision does not change.
- **S6: CloudKit and synchronizable Keychain under Developer ID.** If the profile-backed entitlements do not work in a notarized Developer ID build, [ADR 0012](0012-credentials-keychain-icloud-sync.md) falls back as described there. Distribution stays Developer ID.
- **S1: ssh subprocess and askpass from the hardened XPC engine** confirms that the hardened runtime does not prevent the engine from starting ssh and the askpass tool.

Method, pass criteria and consequences of failure for each are in [security.md](../security.md) section 17.

## Spike result

- **S1, 2026-12-28: passed with changes.** With the hardened runtime and a development signature the engine starts `/usr/bin/ssh` and the askpass tool, and the peer check on the askpass socket accepts only our helper. No Developer ID identity was on the test Mac, so a Developer ID or notarised build is **untested**. Details in [ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md).
- **S5, 2026-12-28: open for its manual steps.** The engine and its children are attributed to the app, and Full Disk Access is detected correctly as "not granted" without a prompt. No grant was tried. This ADR's "no sandbox" decision is unaffected. Details in [ADR 0018](0018-local-file-operations.md).
- **S6, 2027-01-01: the development round passed.** macOS accepted the script-assembled app with its profile at `Contents/embedded.provisionprofile`, and CloudKit, push and the data protection keychain worked with it. A Developer ID or notarised build is **untested**. Details in [ADR 0012](0012-credentials-keychain-icloud-sync.md).

## Sources

All checked 2026-12-27 unless noted; taken from [research/platform.md](../research/platform.md) and [research/ssh.md](../research/ssh.md).

- Supported capabilities for macOS, Developer ID column (App Sandbox optional, hardened runtime, CloudKit, Keychain sharing, app groups): https://developer.apple.com/help/account/reference/supported-capabilities-macos
- macOS 27 release notes (Apple silicon only; container access denied by default; TCC database no longer readable): https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes
- Xcode 27 release notes (Swift 6.4; arm64-only default at deployment target 27.0): https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes
- Security-scoped bookmarks are for sandboxed apps: https://developer.apple.com/documentation/foundation/nsurl/bookmarkcreationoptions/withsecurityscope
- Launch environment and library constraints: https://developer.apple.com/documentation/security/applying-launch-environment-and-library-constraints
- Extensions must be sandboxed in a non-sandboxed host; do not sign with `--deep`. [UNVERIFIED]: search snippets only, pages not opened. https://developer.apple.com/forums/thread/798886 , https://developer.apple.com/forums/thread/776568 , https://developer.apple.com/forums/thread/738407
- Exact CloudKit entitlement keys in a Developer ID profile. [UNVERIFIED]: from memory in the research note; https://developer.apple.com/forums/thread/44140 is a search snippet.
- Whether the XPC service inherits the app's privacy grants: attribution to the app measured in S5, the effect of a grant [UNVERIFIED].
- System OpenSSH on macOS 27.2.1 is `OpenSSH_10.5p1, LibreSSL 3.3.6` (observed locally); a sandboxed helper "cannot freely exec it or read ~/.ssh": research/ssh.md section 7 (judgement of the research note, not an Apple statement).
