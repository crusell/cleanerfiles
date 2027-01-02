# 0012: Credentials: Keychain for secrets, CloudKit for connection metadata, the app as sole Keychain owner

## Status

Accepted, 2026-12-28, pending spike S6 (CloudKit and synchronizable Keychain under Developer ID). Spike S1 (askpass prompt classification) passed with changes.

Amended 2027-01-02 (product owner): iCloud sync, that is CloudKit and synchronizable items, comes in release 2. Release 1 keeps secrets as local items in the data protection keychain (roadmap task `M8-T10`); the access group, service and account names do not change, so release 2 finds them.

## Context

The app stores connections to SFTP, legacy SCP, FTP, FTPS, S3 and WebDAV servers and can sync them between the user's Macs. A connection has two parts with very different sensitivity: **metadata** (name, protocol, host, port, user, paths, options) and **secrets** (password, key passphrase, S3 secret access key).

There are two processes that could hold secrets ([architecture.md](../architecture.md) section 2): the app, and the engine (`CleanerFilesEngine.xpc`), which performs all network I/O and therefore parses data from hostile servers. SSH authentication is done by `/usr/bin/ssh`, which asks for secrets through the helper `cfm-askpass`.

Terms. The **data protection keychain** is the modern macOS keychain; access to an item is decided by **access groups** that a program gets from entitlements, and those entitlements must be authorised by a provisioning profile. A **synchronizable item** (`kSecAttrSynchronizable = true`) is copied to the user's other devices by iCloud Keychain with end-to-end encryption. The **CloudKit private database** is per-user iCloud storage for an app's records; it is not end-to-end encrypted by default.

Facts from research (checked 2026-12-27):

- CloudKit and Keychain sharing are available to Developer ID builds through a provisioning profile.
- Synchronizable items live only in the data protection keychain. The older file-based keychain is, in Apple's words, "on the road to deprecation".
- Whether a bundled XPC service can use the data protection keychain (profile embedding, session membership) is not confirmed. [UNVERIFIED] The research note's fallback is exactly this decision: only the app reads the keychain.

## Decision

1. **The app is the only process that calls Keychain or CloudKit APIs.** The engine, `cfm-askpass` and the extensions have no Keychain access group and no iCloud entitlement.
2. **Secrets are Keychain items.** All are generic password items in the data protection keychain, in the access group `W6GD3S4634.org.crusell.cleanerfiles`. Service is `org.crusell.cleanerfiles.password`, `org.crusell.cleanerfiles.s3-secret` or `org.crusell.cleanerfiles.key-passphrase`; account is the connection's UUID, or the key file path for a passphrase. The full attribute table, lifecycle and deletion rules are in [security.md](../security.md) section 5.
3. **"Sync with iCloud" decides the item kind.** With it on, the connection's secret is a synchronizable item; with it off, a local item that never leaves the Mac. Key passphrases are always local.
4. **Metadata syncs through the CloudKit private database. Secrets never go into CloudKit records**, nor into the local JSON store, settings, journal, logs or exports.
5. **SSH private keys are never copied or synced.** A connection refers to a key file by path or relies on an agent. A passphrase may be stored in the Keychain.
6. **The engine asks the app for secrets** with the engine-initiated XPC request `needCredential`, and holds them in memory only while the connection is live: SSH secrets only until they are handed to askpass; FTP, WebDAV and S3 secrets until the connection is disconnected. Secret bytes are overwritten when released, as far as the platform allows.
7. **`cfm-askpass` relays ssh prompts to the engine** over a Unix domain socket in an engine-created directory with mode 0700, authenticated by a per-connection random token passed in the environment, and additionally by checking the code signature of the connecting process.
8. **Each stored secret is bound to its endpoint** (protocol, host, port, user). The app releases a secret only when the binding matches the connection as it is now, only for a connection it asked the engine to open, and once per attempt. A change that arrives through CloudKit never updates a binding.
9. One-time codes, keyboard-interactive answers and S3 session tokens are never stored. Secrets are stored only for saved connections and only after the server accepted them.
10. **CloudKit design for the metadata.** The full specification is [security.md](../security.md) section 12.1; the choices are:
    - Container `iCloud.org.crusell.cleanerfiles`, private database only, one custom record zone named `Connections`.
    - Record types `Connection`, `Group`, `Favourite` and `SyncPreset`, one record per item, record name equal to the item's UUID. Every record carries `schemaVersion`, `modifiedAt`, `modifiedBy` and `deleted`; the remaining fields mirror the non-secret fields of the local JSON store. No secret, host key, TLS exception or warning acknowledgement is ever a field.
    - The user's only control is the per-connection "Sync with iCloud" switch, off by default. Groups, favourite folders and sync presets sync when they belong to synced connections.
    - `CKSyncEngine` behind an internal seam in `ConnectionStore`, with an in-memory fake for tests. [UNVERIFIED] under Developer ID; spike S6 checks it, and the fallback is the operation-based API behind the same seam.
    - Conflicts: the last writer wins per record, decided by the `modifiedAt` field, with `modifiedBy` as the tie-break. Deletions are tombstone records (`deleted` = 1) that follow the same rule and are removed after 90 days.
    - A record that vanishes without a tombstone (sync turned off on another Mac), an iCloud account change, and a deleted zone never delete local data: the local items stay and are marked as not synced. While iCloud is unavailable the switch is disabled and queued changes wait.

Sketch of the request path (not code):

```
ssh needs a secret -> cfm-askpass -> engine (classifies prompt) -> needCredential -> app
app: checks connection state and binding -> Keychain lookup, else sheet -> reply
engine -> cfm-askpass -> ssh; engine forgets the SSH secret
```

## Alternatives rejected

| Alternative | Reason for rejection |
|---|---|
| Engine reads the Keychain directly (shared access group) | The engine parses hostile input and contains C libraries; giving it standing access to every stored secret makes any engine bug a full credential leak. It also depends on an unverified capability (data protection keychain from an XPC service). |
| Secrets inside CloudKit records, encrypted fields or not | CloudKit's private database is protected by the iCloud account, not end to end by default. iCloud Keychain already provides end-to-end encrypted sync with no key management of our own. |
| Our own encrypted file or database for secrets, synced through CloudKit | We would have to invent key storage and key exchange between devices. The Keychain solves both. |
| File-based (login) keychain items | Cannot sync. Access is governed by per-item access lists and user prompts, so another program can ask for our item. Apple is deprecating it. Kept only as the fallback if S6 fails. |
| Internet password items | Keyed by server, port and account, which duplicates connection fields and needs rewriting on every host edit. Lookup by connection UUID is simpler and exact. |
| Syncing SSH private keys | A private key should exist in as few places as possible, and users manage keys with their own tools and agents. Copying keys would also make us a key store, with the duties that brings. |
| Syncing key passphrases | The key file a passphrase unlocks is not synced, and a path on one Mac need not mean the same key on another. |
| Engine keeps secrets for the whole run, or caches them between connections | Widens the time window in which an engine compromise yields secrets. Asking the app again on reconnect is cheap. |
| Passing secrets to ssh on the command line or in the environment | Both are readable by other processes of the same user. Askpass delivers the secret through a pipe. |
| Askpass talks to the app directly | The engine owns the ssh child and knows which connection a prompt belongs to; a second path into the app would add a listener in the process that holds the Keychain. |
| Token only, no code-signature check on the askpass socket | A process of the same user can read the token from the environment of the ssh child. |
| `NSUbiquitousKeyValueStore` for the metadata | Limited to 1 MB and 1,024 keys in total, with whole-value conflicts and no change tokens or tombstones; connection lists with options would outgrow it. |
| Conflict resolution by the date CloudKit stored the record | A Mac that was offline uploads an old edit late; the server date would make that old edit win. The `modifiedAt` field records when the user made the change. |
| Field-by-field merging of conflicting records | A connection whose host comes from one edit and whose port or user comes from another may point somewhere neither user intended. Whole-record replacement is predictable. |
| Removing records outright when the user deletes an item | A Mac that was offline could not tell "deleted" from "sync was turned off" or "never uploaded", and would either resurrect the item or delete local data wrongly. Tombstones make deletion an ordinary, ordered change. |
| A separate "Sync with iCloud" switch for groups, favourites and presets | Three more switches for items that are meaningless on another Mac without their connections. They follow the connections instead. |
| Requiring Touch ID for every use of a stored secret | Background reconnection and queued transfers would prompt repeatedly. An optional setting for it is not in v1 ([security.md](../security.md) section 18, item 4). |

## Consequences

Positive:

- A compromised engine can obtain only the secrets of connections the user currently has open, not the stored set.
- Sync of secrets is end-to-end encrypted without any cryptography of our own.
- A tampered CloudKit record cannot redirect a stored password to another host, because of the endpoint binding.
- Keys stay where the user keeps them; agents and hardware keys work through system ssh.

Negative, and how each is handled:

- The app must be running and responsive for the engine to authenticate. This is already true: the engine's lifetime is tied to the app.
- The app needs a provisioning profile for the access group and CloudKit, which complicates signing. Spike S6 proves it.
- Turning sync off for a connection deletes the synchronizable secret everywhere, so the user's other Macs ask again. Connection sync matches this: the record is removed without a tombstone and the other Macs keep the connection as an unsynced one ([security.md](../security.md) section 12.1 and section 18, item 9, decided as designed on 2026-12-28).
- A secret item and its connection record travel by different services and can arrive in either order. Orphan clean-up therefore never deletes synchronizable items, and a binding mismatch produces a prompt, not an error.
- Stored secrets are auto-filled for ssh only when a prompt matches an exact expected text. If Apple's ssh changes a prompt, users are asked to type the secret until we update. This is the safe failure.
- Zeroing secrets in memory is best effort; temporary copies made by XPC decoding and by system APIs cannot be cleared.
- Stored secrets cannot be viewed in the app, only replaced. A user who forgets a password cannot recover it from us.
- Last-writer-wins by a client clock means a Mac with a wrong clock can make an older edit win. No data other than that edit is lost, and v1 accepts this.
- Favourite folders on local volumes and sync presets between two local folders do not sync in v1.

## Spikes

- **S6: CloudKit and synchronizable Keychain under Developer ID** (entitlements, provisioning profile, access from the app only). Pass: a notarized Developer ID build reads and writes CloudKit records and local and synchronizable items; the item appears on a second Mac; the XPC service cannot read the items. On failure of the Keychain part: secrets become local login-keychain items and only metadata syncs. S6 also checks `CKSyncEngine` with a custom zone of the private database (send, receive after a push notification, resume from serialised state, account-change event). On failure of `CKSyncEngine` alone: the operation-based API behind the same seam. On failure of the CloudKit part: connection sync leaves v1 and export/import is the transfer path.
- **S1: ssh subprocess and askpass from the hardened XPC engine.** Confirms the prompt texts used for classification, the `SSH_ASKPASS_PROMPT` hints and the code-signature check on the socket. On failure of classification: stored secrets are not auto-filled for SSH.

Full method and pass criteria: [security.md](../security.md) section 17.

## Spike result

**S1, 2026-12-28: prompts can be classified, so stored secrets may be filled in for SSH.** The texts for passwords, passphrases and keyboard-interactive prompts match the expected forms, and a server that imitates a password prompt is defeated by the `(user@host) ` prefix that `ssh` adds. Changes: the host-key question has no hint and is recognised by its text; prompts show the resolved host name, so the expected text is built from `ssh -G`; nothing is filled in when a jump host has the same `user@host` as the target. The code-signature check on the socket rejected impostors. The hint for notices needs a hardware key and is still open. Details in [ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md) and [security.md](../security.md) section 5.7.

**S6, 2027-01-01: passed with a development signature on two Macs; the Developer ID round is open.** An app that a script assembled and signed, with an embedded development profile, saved and fetched records of the private database. `CKSyncEngine` sent to the custom zone `Connections` and delivered on the second Mac. Local and synchronizable items of the data protection keychain could be added, read, changed and deleted without a prompt (accessibility classes `aku` and `ak`), and the synchronizable item was on the second Mac when it was first looked for. The XPC service, which has no entitlements, found neither (-34018 with the access group named, -25300 without).

- **A push can be very late.** Records arrived 257 s and 509 s after the server had stored them. The engine fetched within 2 s of the push both times, so the delay lies before the push reaches the app; its cause is unknown. In a third test, with a zone subscription of our own, no push came within 10 minutes. The app must not depend on pushes ([security.md](../security.md) section 12.1).
- **Own records come back once.** A Mac that has only sent receives its own records at its next launch, and after that none. Applying a record that is already known must change nothing.
- **Open**: everything with Developer ID, which needs the schema in the production environment first (deploying it cannot be undone); notarisation; the account-change event after signing out of iCloud.

## Sources

All checked 2026-12-27; taken from [research/platform.md](../research/platform.md) sections 4, 7 and 9 and [research/ssh.md](../research/ssh.md) section 7.

- TN3137, On Mac keychains (data protection keychain, access groups, file-based keychain "on the road to deprecation"): https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains
- `kSecAttrSynchronizable`: https://developer.apple.com/documentation/security/ksecattrsynchronizable
- Sharing access to keychain items among a collection of apps: https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps
- Supported capabilities for macOS (CloudKit, push, Keychain sharing under Developer ID): https://developer.apple.com/help/account/reference/supported-capabilities-macos
- XPC peer requirements (`XPCPeerRequirement`, macOS 26+): read from the macOS 27 SDK, `XPC.swiftmodule`; overview at https://developer.apple.com/documentation/xpc
- `SSH_ASKPASS_REQUIRE=force` sends every prompt to the helper: local `man ssh` on macOS 27.2.1 (OpenSSH_10.5p1).
- 1Password agent socket location and `IdentityAgent` precedence: https://developer.1password.com/docs/ssh/agent/compatibility/
- [UNVERIFIED] Data protection keychain access from a bundled XPC service, where S1 and S13 showed no effect of `JoinExistingSession` on ssh and agents: research/platform.md, unverified item 6.
- [UNVERIFIED] `CKSyncEngine` (macOS 14 and later) in a Developer ID build, and its behaviour with a custom zone, serialised state and account changes: not covered by the research notes; stated from general knowledge and fixed by S6.
- [UNVERIFIED] The 1 MB and 1,024-key limits of `NSUbiquitousKeyValueStore`: stated from general knowledge; they only support a rejected alternative.
- [UNVERIFIED] Exact CloudKit entitlement keys in a Developer ID profile: research/platform.md, unverified item 7; https://developer.apple.com/forums/thread/44140 is a search snippet.
- Askpass prompt texts: measured in S1. [UNVERIFIED] The `SSH_ASKPASS_PROMPT` value `none` for notices, and how macOS enforces `kSecAttrAccessible` classes (S6).
