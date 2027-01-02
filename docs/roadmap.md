# CleanerFiles: Implementation Roadmap

Status: approved plan, 2026-12-28. Done: `M1-T01` to `M1-T20` (one manual check of `M1-T12`, gap 18, and those of `M1-T16` to `M1-T20` open), `M3-T01`, `M3-T02` (its first criterion is open until the native servers have run on their own ports), `M3-T03`, `M3-T04`, `M3-T05`, `M3-T06`, `M3-T07`, `M3-T08`, `M3-T09`, `M3-T10`, `M3-T11` (its manual step is open), `M3-T12`, `M3-T13`, `M3-T14`, `M3-T15`, `M3-T16`, `M3-T17`, `M3-T18`, `M3-T19` (its manual step is open), `M3-T20` (its manual step is open), `M3-T21` (journey 7 is open and direct mode is `M3-T28`), `M3-T22`, `M3-T23`, `M3-T24` (its manual check is open), `M3-T25` (its manual check is open), `M3-T26` (its steps at the screen are open), `M3-T29` and `M3-T30`; `M7-T01` to `M7-T03`, `M7-T04`, `M7-T06` (its manual check is open), `M7-T07` (its manual check is open; the start folder and "Follow active pane" were checked on a server with bash), `M7-T08`, `M7-T09` (its fish tests were skipped), `M7-T10` (its manual check is open) and `M7-T11`; `M2-T01` to `M2-T05`, `M2-T24`, `M2-T25`, `M2-T26` and `M2-T29` (their steps at the screen are open), `M2-T09` to `M2-T20` (`M2-T17` to `M2-T19` have not run on Linux; the time limit of `M2-T20` for the transfers table and its manual steps are open), `M2-T21` (its manual steps are open), `M2-T22` (its manual steps are open; Move to Other Pane works within one volume only), `M2-T23` (its manual checks are open), `M2-T27`, `M2-T28`, `M5-T01`, `M5-T02`, `M5-T03`, `M5-T04`, `M5-T05`, `M5-T06`, `M5-T08`, `M5-T09`, `M5-T10` (its steps at the screen are open), `M5-T11`, `M5-T12` (the fault tier has not run on Linux), `M5-T13` (`Integration_FTP_Pool` has not run against the servers, the port 990 rule of quick connect comes with `M3-T20`, and its manual check is open) and `M5-T07` (a `curl` check by hand is open, and the script has not run on a Linux host); `M2-T06` to `M2-T08`; `M4-T08` (its manual check is open); `M4-T09` (its measurement on the reference Mac and its manual check are open); `M4-T01`; `M4-T02` (it has not run on Linux); `M4-T03`; `M4-T04` (the time limit for scrolling its preview and its manual check are open); `M4-T05` (its manual check is open); `M4-T06` (it has not run on Linux); `M4-T07` (its manual check and the offline banner of DS 14 are open); `M4-T10` (its manual check is open); `M4-T11` (its manual check is open); `M4-T12` (its manual check is open; each setting without a reader comes with its feature); `M4-T13` (its manual check is open); `M4-T14` (its manual check is open); `M4-T15` (its manual check is open); `M4-T16` (its manual check is open); `M6-T01`, `M6-T02` (its script has not run on a Linux host or with Colima); `M6-T03` to `M6-T08`, `M6-T09`, `M6-T10`, `M6-T11`, `M6-T12` and `M6-T14` (S3 and WebDAV are registered in the engine; its manual check is open); `M8-T10` (its manual checks are open). The whole package builds on Linux arm64 (Swift 6.4.2) and `swift test` passes there, last checked with `M3-T26`; the SSH and SFTP integration tests pass there in a container of Docker Desktop, but for the one that needs `docker`. The fault tests were not run there. Spikes S1 to S5 and S8 to S14 have results (milestone 0); one criterion of S4 is open.
Audience: an engineer or agent who implements one task per working session and has seen no other project material.

This document slices the approved design into tasks. [architecture.md](architecture.md) is the contract. Where this roadmap or any other document disagrees with architecture.md, architecture.md wins and the disagreement is recorded in section 9, "Gaps found while slicing".

Notation used in every task:

- The app's identity is fixed (`architecture.md` section 1.1): name `CleanerFiles`, bundle identifier `org.crusell.cleanerfiles`, team `W6GD3S4634`, repository `crusell/cleanerfiles`. The update feed is `https://github.com/crusell/cleanerfiles/releases/latest/download/appcast.xml`. The build setup and the release process follow the sibling apps CleanerBar and CleanerSnapTool: one SwiftPM package, `scripts/bundle.sh`, local releases (ADR 0016, ADR 0004, ADR 0019).
- "The debug bundle" means `build/CleanerFiles.app` as built by `BUNDLE_CONFIG=debug scripts/bundle.sh` (`testing.md` section 18). The XPC tier and every manual check run against it unless the task says otherwise.
- "`transfers.md` section 14" means section 14 of `docs/transfers.md` with all of its subsections. "ADR 0005" means the file in `docs/adr/` whose name starts with `0005`. "DS 12.2" means section 12.2 of `docs/design/design-spec.md`. Mockups are in `docs/design/mockups/`.
- Suite names follow `<Tier>_<Area>_<Subject>` from `testing.md` section 3.2. The area `App` covers the app-side modules (`AppCore`, `PaneUI`, `AppUI`, `ConnectionStore`, `Credentials`, `TerminalUI`).
- "Journey n" means item n of the list of ten user journeys in `testing.md` section 13. The XCUITest smoke tier that automates them exists only from milestone 8 (`M8-T09`), because the only Xcode project appears there. A task before that checks a journey in two parts, both named in its acceptance criteria: a unit-level suite on the `AppCore` model (or a `PaneUI` controller test under `swift test`), and a manual step on the debug bundle, opened with `open build/CleanerFiles.app --args` followed by the launch arguments for the two pane folders that `M1-T16` defines. "Smoke test n" means the XCUITest for journey n.

## 1. How to use this roadmap

### 1.1 Task lifecycle

1. Pick a task whose "Depends on" entries are all done. Tasks inside a milestone are listed in an order that works; tasks of different milestones may run in parallel when the milestone graph in section 2 allows it.
2. Read the root `CLAUDE.md`, the task, and every section listed under "Read first". Do not rely on anything else. If a "Read first" section contradicts architecture.md, follow architecture.md and record the contradiction in the pull request.
3. Establish the check first: write the tests named in the acceptance criteria so that they fail, then implement until they pass.
4. Run the definition of done (section 1.2).
5. Tick the task's acceptance criteria in this file in the same change. A task is done only when every box is ticked.
6. If the task cannot be completed as written (a document is wrong, a spike result changed the design, an acceptance criterion cannot be met), stop and write down what blocks it under "Gaps found while slicing" instead of inventing a design.

One task is sized for one implementation session: one module slice with its tests, typically 300 to 1,200 lines including tests. If a task grows beyond that, split it and record the split here.

### 1.2 Definition of done (applies to every task)

Every task must satisfy all of the following in addition to its own acceptance criteria. All commands run from the repository root and are defined in `testing.md` section 18.

- [ ] `CFM_WARNINGS_AS_ERRORS=1 swift build --explicit-target-dependency-import-check error` succeeds with no warning. If imports or `Package.swift` changed, build on macOS from a clean `.build`: an incremental build can miss an undeclared import, and Linux never reports one (spike S8). When the task touches an executable target, `scripts/` or anything `scripts/bundle.sh` packages, `CODESIGN_IDENTITY=- scripts/bundle.sh` also succeeds.
- [ ] `swift format lint --strict --recursive Sources Tests Package.swift` reports nothing.
- [ ] `swift test` (the plain command, no filter) passes.
- [ ] Every new top-level suite is named `<Tier>_<Area>_<Subject>` (`testing.md` section 3.2) and carries the matching tags; a suite that needs a server declares it with the `.requires(...)` trait.
- [ ] No dependency was added to `Package.swift` or to the extensions' Xcode project unless an ADR in `docs/adr/` names it (ADR 0016).
- [ ] The module import rules of `architecture.md` section 3 hold: portable modules import nothing that is macOS-only, UI modules import no backend, and backends import neither each other nor XPC.
- [ ] Nothing that `security.md` section 11.1 forbids can reach a log line, an error value or an event. Values from the network or from the user are logged only through the redacting wrapper of `Diagnostics`.
- [ ] Where the implementation deviates from a document, that document is updated in the same change (or the deviation is added to section 9 of this file when the owning document needs a product decision).
- [ ] The documentation is part of the change: the owning document in `docs/`, `README.md` when the status, features, requirements or commands change, and from `M1-T20` on the Help topic for anything a user would notice (`ui.md` section 9.12).
- [ ] No test sleeps as a way of synchronising, and no test starts or stops a server (`testing.md` sections 2 and 17).
- [ ] For a spike task only: the code is under `spikes/` and is not imported by any production target.

### 1.3 Spikes

A spike is throwaway code that answers one question before the design depends on the answer. Spike code lives in `spikes/S<nn>-<name>/` (two digits) and its report in `RESULT.md` in that folder. A spike is complete when:

1. its runner script prints one `PASS` or `FAIL` line for each pass criterion of the owning document;
2. the named ADR has its "Status" line updated (for example "Accepted, confirmed by spike S1 on 2027-01-10" or "Superseded by ADR 00xx") and a new section "## Spike result" with the measured values, the macOS and tool versions, and the fallback taken, if any;
3. the reusable artefact listed in `testing.md` section 20 ("What every other spike leaves behind") is checked in at its final location.

If a spike fails, the fallback named in the task is taken, the owning document is corrected in the same change, and any roadmap task that the fallback changes is rewritten before it is started.

## 2. Milestone overview

| Milestone | Outcome that can be observed | Tasks |
|---|---|---|
| M0 Spikes | Fourteen recorded answers to the open technical questions; every affected ADR has a "Spike result" section. | 14 |
| M1 Foundation and local browsing | The app launches with two panes, lists local folders (100,000 entries without stalls), navigates by keyboard, restores its windows and previews local files with Quick Look. | 20 |
| M2 Engine and local operations | Copy, move, trash, delete, rename, new folder, new file and attribute changes run as journalled jobs in `CleanerFilesEngine.xpc`, with a transfer panel, a conflict sheet, drag and drop, the pasteboard and undo. | 24 |
| M3 SSH and SFTP | A user saves an SFTP connection, connects with password, key, agent or one-time code, accepts a host key, browses, transfers with resume, previews remote files and drags them to Finder. SMB shares open through the macOS mount. | 27 |
| M4 Productivity features | Folder sync, remote editing, batch rename, column and icon views, inspector, command palette, settings and shortcut presets work on local and SFTP locations. | 15 |
| M5 FTP and FTPS | FTP, explicit FTPS and implicit FTPS connections browse and transfer, with TLS session reuse on data connections and the certificate trust sheet. | 13 |
| M6 S3 and WebDAV | S3 (AWS and compatibles) and WebDAV connections browse and transfer; S3 multipart uploads resume. | 14 |
| M7 Archives, terminal, legacy SCP | Archives open as read-only folders; an SSH terminal opens in the bottom panel; servers without SFTP work in limited SCP mode. | 11 |
| M8 iCloud sync and extensions | Release 1: passwords are kept in the Keychain; the ten UI smoke tests run (`M8-T08` to `M8-T10`). Release 2: connections and their secrets sync between two Macs; the Share extension and the Finder Sync extension hand work to the app (`M8-T01` to `M8-T07`). | 10 |
| M9 Hardening and release | A signed, notarised zip and disk image made by `scripts/release.sh` on the product owner's Mac pass the release checklist, the benchmarks and the per-backend security checklist, and the app updates itself from a signed appcast. | 13 |
| Total | | 160 |

```mermaid
flowchart TD
  S14S13S5["M0: S5, S8, S13, S14"] --> M1["M1 Foundation and local browsing"]
  S14S13S5 --> M2["M2 Engine and local operations"]
  M1 --> M2
  S1S2S4["M0: S1, S2, S4"] --> M3["M3 SSH and SFTP"]
  M2 --> M3
  M3 --> M4["M4 Productivity features"]
  S3["M0: S3"] --> M5["M5 FTP and FTPS"]
  M3 --> M5
  S10S11["M0: S10, S11"] --> M6["M6 S3 and WebDAV"]
  M3 --> M6
  S9S12["M0: S9, S12"] --> M7["M7 Archives, terminal, legacy SCP"]
  M3 --> M7
  S6S7["M0: S6, S7"] --> M8["M8 iCloud sync and extensions"]
  M3 --> M8
  M5 --> M6
  M4 --> M8
  M4 --> M9["M9 Hardening and release"]
  M5 --> M9
  M6 --> M9
  M7 --> M9
  M8 --> M9
```

Milestones 4, 5 and 7 do not depend on each other and may be built in any order or in parallel after milestone 3. Milestone 6 reuses the transcript server and the certificate trust logic of milestone 5 (`M5-T02`, `M5-T10`, `M5-T13`), and milestone 8 reuses the sync presets and the Settings window of milestone 4 (`M4-T04`, `M4-T12`). The approved order when work is serial is 0, 1, 2, 3, 4, 5, 6, 7, 8, 9.

Which spike gates what (a gated task lists the spike under "Depends on"):

| Spike | Gates | May run while | State on 2026-12-28 |
|---|---|---|---|
| S14 | M1 from `M1-T13` (the pane UI) | `M1-T01` to `M1-T12` are built | Failed against its criteria, changes decided; `M1-T13` may start |
| S8 | `M1-T01` (Linux handling in the package manifest) and `M3-T01` (the Linux tier) | nothing; it is first | Passed with changes: the Linux tier stays; `M3-T01` may start |
| S13 | `M1-T02` (the bundle script) and M2 from `M2-T02` (XPC) | `M1-T01` and `M1-T03` to `M1-T15` are built | Passed with changes; `M2-T02` may start |
| S5 | `M2-T07` (trash), `M9-T01` (Full Disk Access guide) | milestone 1 is built | Open for manual steps. `M2-T07` is done on the working assumption that local changes run in the engine; `M9-T01` waits |
| S1, S2, S4 | M3 from `M3-T03` | milestones 1 and 2 are built | S1 passed with changes; S2 open (`M3-T18` is built on its result so far); S4 passed except for large files without latency |
| S3 | M5 | milestones 1 to 3 are built | TLS stack confirmed; the fork exists; open for the vsftpd image and the reuse suite |
| S10, S11 | M6 | milestones 1 to 3 are built | S10 passed on SeaweedFS and Garage; `M6-T07` tried AWS and B2; open for R2 and a session token at AWS. S11 passed |
| S9, S12 | M7 (archive tasks and SCP tasks respectively) | milestones 1 to 3 are built | S9 partly done (notarisation open); S12 passed with changes. Neither blocks milestone 7 |
| S6, S7 | `M8-T01` to `M8-T07` (release 2) | release 1 is built | S6: the development round passed, the Developer ID round is open. S7 not started |

## 3. Task template

Every task in section 4 has exactly these six fields. Spikes are numbered `M0-S<n>`; all other tasks are numbered `M<milestone>-T<nn>`.

- **Goal**: one sentence that states what exists when the task is done.
- **Modules and files**: the modules and the files or folders to create or change, in the repository layout `Sources/<Module>/`, `Tests/<Module>Tests/`, `scripts/`, `Extensions/` (from milestone 8), `Tests/Servers/` and `spikes/`.
- **Depends on**: the task IDs that must be complete first, and any open question that blocks the task.
- **Read first**: the exact documents and sections the implementer reads before writing code. Nothing else needs to be read, apart from root `CLAUDE.md` and sections 1 and 3 of this roadmap.
- **Acceptance criteria**: a checklist. Each item is checked by a named command or test filter, by a named smoke test (from `M8-T09` on), or by a manual step that is described precisely. Where a criterion names a suite that does not exist yet, the task creates it.
- **Out of scope**: what the task must not build, with the task that does build it where one exists.

A task is sized for one working session: about half a day and 300 to 1,200 changed lines including tests. If a task turns out to be larger, the implementer splits it, finishes the first part, and records the split in this file.

## 4. Milestones and tasks

## Milestone 0: Spikes

**Goal.** Answer the fourteen questions the documents mark as unverified, with throwaway code, before the milestones that depend on them start. Each spike records its result in the ADRs named in the task, and leaves behind the reusable test or fixture that `testing.md` section 20 lists for it.

**Exit criteria.**

- [ ] `ls spikes` shows the directories `S01-…` to `S14-…` (S2 shares `S01-ssh-askpass`), and each contains an executable `run.sh` (or, for spikes that need hardware or a second Mac, a `RESULT.md` with the recorded manual steps and outcomes).
- [ ] `grep -L '^## Spike result' docs/adr/*.md` lists no ADR that a spike task names.
- [ ] `grep -rn 'import ' Sources | grep -i spike` prints nothing: no production target imports spike code.

All spike tasks share these rules: the build under test is Developer ID signed, hardened and notarised where the owning document says so, and installed outside the build folder; tests run on macOS 27.0 and the current 27.x where both are named; the definition of done of section 1.2 applies with the spike exemptions of section 1.3.

#### M0-S1: ssh subprocess and askpass from the hardened XPC engine

- **Goal**: Show that a hardened, Developer ID signed XPC service can drive `/usr/bin/ssh` entirely through a bundled `cfm-askpass` tool, tell every failure apart, and share its ControlMaster with a terminal started by the app.
- **Modules and files**: `spikes/S01-ssh-askpass/` (minimal app, XPC service, askpass tool, `run.sh`); `Sources/TestSupport/Fixtures/askpass/prompts.tsv`; `Tests/Servers/images/sshd/` with the `main` and `totp` configurations; a first `Integration_SSH_Auth` suite kept under the spike until `M3-T06` adopts it.
- **Depends on**: none. The product owner provides the FIDO key for the manual variant (section 6, Q8).
- **Read first**: `protocols.md` sections 3.2, 3.3, 3.4, 3.6 and 13 (row S1); `security.md` sections 5.6, 5.7, 6.1 and 17 (S1); ADR 0005; ADR 0011 (its Spikes section); ADR 0017; ADR 0004 and ADR 0012 (their Spikes sections); `testing.md` sections 6 (SSH family table) and 20.
- **Acceptance criteria**:
  - [x] `spikes/S01-ssh-askpass/run.sh` prints `PASS` for each of the five targets (password; encrypted ed25519 key; agent through `IdentityAgent`; keyboard-interactive one-time code; `ProxyJump`) with no terminal attached. The FIDO-key variant is recorded in `RESULT.md` as a manual step. (The FIDO step itself is open, also as a jump hop.)
  - [x] The script prints `PASS` for: unknown host key, changed host key, wrong password, timeout and network drop each produce a distinguishable combination of prompt, standard error and exit status; `ssh -G` shows every forced option winning over a conflicting `~/.ssh/config`; a process that is not `cfm-askpass` is rejected by the socket even with a valid token; cancellation reaches `ssh` within 1 s; `ssh -tt` through the ControlPath opens from the app without a prompt. (The exit status is always 255, so standard error tells the failures apart. A jump host's `ssh` receives forced options only through a generated `-F` file.)
  - [ ] `prompts.tsv` contains every prompt text observed, with OpenSSH version and expected class, and each row falls into exactly one row of `security.md` section 5.7. Not met: the file is still `spikes/S01-ssh-askpass/prompts.tsv`; `M3-T05` moves it. The FIDO and `none` prompts were not seen.
  - [x] ADR 0005, ADR 0011, ADR 0017, ADR 0004 and ADR 0012 each have a "Spike result" section for S1; the result records whether the ControlPath socket appears only after authentication, the behaviour of `StrictHostKeyChecking=ask` with a changed key, and the `JoinExistingSession` setting that works. (Both values work.)
- **Still open**: Developer ID and notarised build, FIDO keys, sleep and wake, macOS 27.0, a real `~/.ssh/config`. The `sshd` images and the `Integration_SSH_Auth` suite were not left in the repository; `M3-T01` and `M3-T06` create them.
- **Out of scope**: Production `SSHTransport` code. Fallback if prompts cannot be classified reliably: stored secrets are never auto-answered for SSH. Fallback if the subprocess approach fails as a whole: libssh 0.12.x as an LGPL dynamic library behind `SSHChannelProvider`; ADR 0005 and ADR 0017 are superseded and milestone 3 is re-sliced before it starts.

#### M0-S2: Agent sockets under macOS 27 container protection

- **Goal**: Establish whether `ssh` started by the engine can use the system agent, the 1Password agent and the Secretive agent, and what the user must grant.
- **Modules and files**: `spikes/S01-ssh-askpass/` (`agents.sh`, `RESULT.md`; shared with S1); a script `Tests/Servers/scripts/private-agent.sh` that starts a private `ssh-agent` on a temporary socket with a test key.
- **Depends on**: M0-S1 (reuses its engine skeleton). The product owner provides 1Password and Secretive (section 6, Q8).
- **Read first**: `protocols.md` sections 3.4 and 13 (row S2); `security.md` sections 8 and 17 (S2); ADR 0005; `testing.md` sections 16 and 20.
- **Acceptance criteria**:
  - [x] `spikes/S01-ssh-askpass/agents.sh` prints `PASS` for a login with a key held only in the private `ssh-agent`, reached (a) through the `SSH_AUTH_SOCK` value passed from the app, (b) through `IdentityAgent` in a config file and (c) through a per-connection socket path.
  - [ ] `RESULT.md` records, for 1Password and for Secretive on macOS 27.0 and the current 27.x, with and without Full Disk Access: whether signing worked, any prompt shown, and the error output on denial; and whether the engine process itself inherits `SSH_AUTH_SOCK`. Not met: the engine inherits the variable and listed the identities of the 1Password agent, but no signature was requested, nobody watched for dialogs, Full Disk Access was not varied, and Secretive was not installed.
  - [ ] The 1Password and Secretive rows of the manual checklist in `testing.md` section 16 contain the exact steps found. Not met: follows from the criterion above.
  - [ ] ADR 0005 has a "Spike result" section for S2 that states whether a grant is needed and how the engine tells "agent unreachable" from "no key accepted". Partly met: the section exists and the engine connects to the socket first to tell the two apart; whether a grant is needed is open.
- **Still open**: the system agent.
- **Out of scope**: UI for the agent option. Fallback: the connection editor and help explain the required grant and the "agent unreachable" error links to it; if no grant works, third-party agents are documented as unsupported except through a symbolic link on the system socket path.

#### M0-S3: FTPS TLS session reuse

- **Goal**: Decide the TLS stack for FTPS by measuring session reuse on data connections with a forked swift-nio-ssl, plain `NWConnection` and libcurl.
- **Modules and files**: `spikes/S03-ftps-reuse/`; the fork of swift-nio-ssl, the public repository `crusell/swift-nio-ssl` (branch `session-resumption`; approved in section 6, Q12); `Tests/Servers/images/vsftpd/` with the `tls12`, `tls13` and `noreuse` configurations and their toxiproxy entries; a first `Integration_FTP_SessionReuse` suite kept under the spike until `M5-T08` adopts it.
- **Depends on**: none.
- **Read first**: `protocols.md` sections 6.1, 6.2 and 13 (row S3); ADR 0007; `security.md` section 7.1; `testing.md` sections 6 (FTP family table), 8.2 (F12) and 20.
- **Acceptance criteria**:
  - [x] `spikes/S03-ftps-reuse/run.sh` prints one `PASS` or `FAIL` line per combination of client (forked swift-nio-ssl, `NWConnection`, libcurl with OpenSSL), server (vsftpd with `require_ssl_reuse=YES`, ProFTPD, Pure-FTPd) and TLS version (1.2 only, 1.3 only) for: list, upload 1 GB, download 1 GB, with no `425` or `522` reply.
  - [x] The forked swift-nio-ssl column is `PASS` in every row, or the fallback is recorded. (18 of 18 with a locally patched 2.39.1, confirmed by a second clean run.)
  - [ ] The script reports whether swift-nio-ssl verifies the server certificate against the system trust store on macOS. Partly met: it does, but `probes.sh` reports it, not `run.sh`.
  - [x] ADR 0007 has a "Spike result" section naming the chosen stack and the fork's revision.
  - [x] The fork carries the patch with unit tests, and one of them shows that server caching keeps its default (the measured patch changed it).
- **Still open**: a repeat of the ProFTPD and Pure-FTPd rows with the fork's revision (`Integration_FTP_SessionReuse` repeats vsftpd). Untested: active mode and `PASV` over TLS against a real server; FileZilla Server and IIS; real networks and NAT; sessions older than 330 s and expired ones; several control connections transferring at once; fault F12 with a reset. `M5-T11` and `M5-T12` cover these, except the two servers (transcripts only), real networks and TLS sessions that a server lets expire.
- **Out of scope**: The FTP client itself. Fallbacks: if `NWConnection` also passes everywhere, a new ADR reconsiders dropping BoringSSL before milestone 5 starts; if the fork fails, FTPS transfers use libcurl with OpenSSL (ADR 0007).

#### M0-S4: SFTP codec throughput against /usr/bin/sftp

- **Goal**: Show that a minimal pipelined SFTP codec over the pipes of an `ssh` child is as fast as `/usr/bin/sftp` and correct across rekeying.
- **Modules and files**: `spikes/S04-sftp-throughput/`; `Sources/TestSupport/Fixtures/sftp/` (captured packets and hand-written vectors); `Tests/Perf/baseline.json` (first two SFTP values).
- **Depends on**: none.
- **Read first**: `protocols.md` sections 4.2 and 13 (row S4); `transfers.md` sections 6.1 and 21 (P2, P3); ADR 0005; ADR 0013 (its Spikes section); `testing.md` sections 14 and 20.
- **Acceptance criteria**:
  - [ ] `spikes/S04-sftp-throughput/run.sh` prints the throughput of the spike codec and of `/usr/bin/sftp` for: one 5 GB file on a LAN; the same with 80 ms added latency; 20,000 files of 4 KiB; and one run with server `RekeyLimit 1M`. Partly met: the server was a container on the same Mac, not on a LAN. `M9-T05` repeats the runs against the finished backend.
  - [ ] (With latency met and the checksums match; without latency open, see ADR 0005.) The two large-file runs are within 10% of `/usr/bin/sftp` and the rekey run's SHA-256 matches (`PASS` lines), or the tuning that was needed is recorded.
  - [x] An in-memory encode and decode of data packets reaches at least 1 GiB/s (`testing.md` section 14).
  - [x] ADR 0005 and ADR 0013 have "Spike result" sections with the chosen request size and outstanding window.
- **Out of scope**: A complete codec. Fallback: tune request size and window, move pipe I/O off actors; if the pipe or channel window is the limit, open several channels per file or take the libssh fallback of ADR 0005.

#### M0-S5: TCC attribution, Full Disk Access and Trash "Put Back" for the engine

- **Goal**: Learn which process macOS holds responsible when the engine touches protected folders, find a Full Disk Access probe that works on macOS 27, and check whether Finder offers "Put Back" for items the engine trashes.
- **Modules and files**: `spikes/S05-tcc/` (`run.sh`, `RESULT.md`); a probe function with a unit test behind a seam, kept under the spike until `M9-T01` adopts it.
- **Depends on**: none.
- **Read first**: `local-files.md` sections 5.6, 11.1, 11.2, 11.3 and 11.4; `security.md` sections 10 and 17 (S5); ADR 0001 (its Spikes section); ADR 0018; ADR 0004 and ADR 0013 (their Spikes sections); `testing.md` sections 16 and 20.
- **Acceptance criteria**:
  - [ ] `RESULT.md` records, for list and copy from the engine in Desktop, Documents, Downloads, a removable volume, a network volume and `~/Library/Mail`: the app name each prompt shows, what System Settings lists, and whether a grant to the app covers the engine and its `ssh` children. Not met: only attribution (to the app, for the engine and its children) and one prompt for a cloud-managed folder were seen.
  - [ ] `spikes/S05-tcc/run.sh` prints `PASS` when the probe of `local-files.md` section 11.2 (or its replacement) reports "granted" with the grant and "not granted" without it, with no prompt, from the app and from the engine. Half met: "not granted" is right in both processes, without a prompt; "granted" needs the manual steps.
  - [ ] `RESULT.md` records whether Finder shows "Put Back" for an item trashed by `FileManager.trashItem` in the engine, and the working `x-apple.systempreferences:` URL for the Full Disk Access pane. Not met: the records for "Put Back" are written, the menu was not seen; the URL is a candidate that was not opened.
  - [ ] ADR 0001, ADR 0018, ADR 0004 and ADR 0013 have "Spike result" sections for S5; `local-files.md` section 11.2 lists the probe paths that worked; the Full Disk Access and privacy-prompt rows of `testing.md` section 16 contain the observed prompt texts. Partly met: the sections and the paths are there, the prompt texts are not.
- **Manual steps still to do** (this is the only list of them). They need a person at the screen, a spike build that targets macOS 27.0 (change `.v26` in its `Package.swift`), and run in `spikes/S05-tcc/`:
  1. Open `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`. Note whether the Full Disk Access list opens and whether the spike's app is in it, switched off.
  2. Switch the app on. Note whether the engine is listed separately.
  3. Run `scripts/run.sh granted app fda - engine fda - engine childprobe ~/Library/Safari`. Expected: granted, granted, `exit=0`.
  4. Switch the app off and run the same command. Expected: not granted twice, `exit=1`.
  5. Run `echo x > build/putback.txt; scripts/run.sh putback engine trash "$PWD/build/putback.txt"`. In Finder's Trash choose Put Back. Expected: the file is back in `build/`.
  6. With Full Disk Access off, run `scripts/run.sh documents engine probe ~/Documents`. Note the name and text of the dialog and choose Allow. Then run `scripts/run.sh documents2 app probe ~/Documents engine probe ~/Documents`. Expected: no second dialog. Repeat with Desktop, Downloads, a removable volume and a network volume; use folders that no cloud service manages.
  7. With Full Disk Access on, list `~/Library/Mail` and copy a file out of it from the engine; let `ssh` read an `Include` file and a key from Documents.
  8. Remove the app from the list. Repeat steps 3 and 6 with a Developer ID build, on macOS 27.0 and with a fresh account when those are available.
- **Working assumption until then**: local changes run in the engine. If step 3 or 6 fails, they move into the app (the fallback below).
- **Out of scope**: Onboarding UI. Fallbacks: if the engine is a separate TCC client, either onboarding directs the user to a grant that covers it or local mutations move into the app process, which reopens ADR 0001 before `M2-T06` starts; if no probe works, onboarding shows no "granted" check mark; if "Put Back" does not work, the alternatives of ADR 0018 are evaluated and `local-files.md` section 14 keeps "no guarantee".

#### M0-S6: CloudKit and synchronizable Keychain under Developer ID

- **Goal**: Confirm that a Developer ID build with an embedded provisioning profile can use the CloudKit private database and synchronizable data-protection Keychain items from the app only.
- **Modules and files**: `spikes/S06-cloudkit-keychain/` (`run.sh`, `RESULT.md`, signing checklist; the test app is assembled and signed by a script that embeds the provisioning profile as `Contents/embedded.provisionprofile`, the way `scripts/bundle.sh` will); a `ConnectionStore` sync test against an in-memory fake of the CloudKit interface, kept under the spike until `M8-T01` adopts it.
- **Depends on**: none. It uses the real identifiers of `architecture.md` section 1.1 (team `W6GD3S4634`, bundle identifier `org.crusell.cleanerfiles`, container `iCloud.org.crusell.cleanerfiles`), and the product owner creates the Developer ID provisioning profile. It also needs two Macs on one Apple Account; the product owner provides the second Mac (section 6, Q8).
- **Read first**: `security.md` sections 5.1, 5.2, 12.1, 13 and 17 (S6); ADR 0012; ADR 0004; `testing.md` sections 16 and 20.
- **Acceptance criteria**:
  - [ ] `spikes/S06-cloudkit-keychain/run.sh` on a clean Mac after a Gatekeeper first launch prints `PASS` for: save and fetch a private-database record; receive its change notification; add, read, update and delete a local and a synchronizable generic password with the attributes of `security.md` section 5.2; every Keychain query from the XPC service fails or finds nothing; no Keychain prompt appears.
  - [ ] `run.sh` prints `PASS` for `CKSyncEngine` with the custom zone `Connections` of the private database: a record sent from one Mac arrives on the other within 1 minute after its push notification, and a relaunch resumes from the serialised engine state without a full fetch. `RESULT.md` records what the account-change event delivers after signing out of iCloud.
  - [ ] `RESULT.md` records that the synchronizable item appeared on the second Mac, the accessibility classes observed, the exact entitlement keys in the provisioning profile, and the `codesign` commands with which the script-assembled bundle and its embedded profile were accepted by notarisation and by the system at launch.
  - [ ] ADR 0012 and ADR 0004 have "Spike result" sections; `security.md` section 13 lists the verified entitlement keys.
- **Done, 2027-01-01**: the development round on two Macs (ADR 0012, "Spike result"). `M8-T01` can start on it.
- **Open**: the Developer ID round on the Mac that has the certificate, for which the product owner first has to deploy the schema to production in the CloudKit Console (this cannot be undone); the account-change event after signing out; notarisation.
- **Out of scope**: The production sync code. Fallbacks: if only `CKSyncEngine` fails, `M8-T01` uses the operation-based implementation of `security.md` section 12.1; if the data protection keychain is unusable, secrets become local login-keychain items and "Sync with iCloud" syncs metadata only; if CloudKit is unusable, connection sync leaves v1 and connections move by export and import; ADR 0012 is revised either way and milestone 8 is re-sliced.

#### M0-S7: Finder Sync reliability and the extension sandbox requirement

- **Goal**: Decide whether the Finder Sync extension ships, whether extensions must be sandboxed, and how extensions hand off to the app.
- **Modules and files**: `spikes/S07-finder-sync/` (minimal script-assembled app; both extensions built by `xcodebuild` from a small Xcode project, copied into `Contents/PlugIns/` and signed by the script; `RESULT.md`); a launch-argument hook design note for the UI smoke tier.
- **Depends on**: none. It uses team `W6GD3S4634` and the identifiers of `architecture.md` section 1.1.
- **Read first**: `ui.md` sections 12 and 15 (S7); ADR 0015; `security.md` section 13; `testing.md` sections 16 and 20.
- **Acceptance criteria**:
  - [ ] `RESULT.md` records 20 logins and 20 Finder relaunches on a clean macOS 27.2 account with the outcome of each trial (toolbar and context items visible within 10 s). Pass is 40 of 40.
  - [ ] `RESULT.md` records what signing, notarisation, `pluginkit` and Finder do when the sandbox entitlement is removed from the extensions.
  - [ ] `RESULT.md` records both handoffs (URL scheme plus app-group file) for paths on the boot volume, an external volume and inside Desktop, with any prompt or log denial, for the app group written `group.org.crusell.cleanerfiles` and written `W6GD3S4634.org.crusell.cleanerfiles`, and states which form works.
  - [ ] `RESULT.md` records whether the extensions, built by `xcodebuild` and copied into the script-assembled and script-signed app, appear in `pluginkit -m` and load, with Developer ID signing and notarisation.
  - [ ] ADR 0015 has a "Spike result" section stating: ship or cut the Finder Sync extension; sandbox required or not; app group or URL-only handoff; the app group identifier form; and whether extensions copied in by the bundle script load. `architecture.md` section 1.1, `ui.md` section 12 and `security.md` section 13 are corrected if the team-prefixed form is the one that works. The Finder Sync row of `testing.md` section 16 lists the observed failure cases.
- **Out of scope**: The real extensions. Fallbacks: if loading is unreliable, cut the extension and declare a Finder Services item through `NSServices` in the main app (`M8-T07` is then rewritten); if the app group fails, pass percent-encoded paths in the URL; if script-embedded extensions do not load, take the fallback of ADR 0015 (a thin host target in the extensions' project) and rewrite `M8-T08` first.

#### M0-S8: Linux portability of the portable modules

- **Goal**: Confirm that `URLSession` streaming from FoundationNetworking and supervising OpenSSH with Foundation `Process` work on Linux arm64 with Swift 6.4, and record how Swift 6.4 is installed on `ubuntu-24.04-arm`.
- **Modules and files**: `spikes/S08-linux-portability/` (skeleton package with `VFS`, a minimal `HTTPTransport` and a minimal `SSHTransport`; `run.sh`).
- **Depends on**: none.
- **Read first**: `testing.md` sections 19 and 20 (S8); `protocols.md` sections 2.5 and 13 (row S8); ADR 0014; ADR 0016; `architecture.md` section 3 (dependency rules).
- **Acceptance criteria**:
  - [ ] `spikes/S08-linux-portability/run.sh` builds the skeleton with zero warnings in Swift 6 language mode on macOS and on Linux arm64, and builds the forked swift-nio-ssl on Linux. Partly met: the skeleton passes on both. Release 2.39.1 was built with and without the S3 patch, not the fork `crusell/swift-nio-ssl` itself; `M5-T01` builds that on Linux.
  - [x] It prints `PASS` or `FAIL` for each pass criterion of `testing.md` section 20 (S8): 1 GiB streamed upload and download with peak memory within 64 MiB of baseline and at least 50 MiB/s on loopback; body read at most 1 MiB ahead; cancellation within 1 s; Basic and Digest challenges answered; ControlMaster, SFTP subsystem over pipes and askpass round trip with the Ubuntu 24.04 OpenSSH client; no child left after the parent exits. (Printed, not all `PASS`: `testing.md` section 20 has the result. The speed figures were taken under heavy load and establish nothing.)
  - [x] It prints the result for NTLM challenges and the XML parser on Linux (no proxy configuration is exercised, `testing.md` section 20); each failing feature is recorded as a named macOS-only test. (Names and tasks are in `testing.md` section 20; the suites are not written yet.)
  - [x] ADR 0014 and ADR 0016 have "Spike result" sections; `testing.md` section 19 states how Swift 6.4 is installed on the runner.
- **Still open**: nothing ran on a real `ubuntu-24.04-arm` runner (`M9-T09`), and speed and memory were not measured at a load below 6.
- **Out of scope**: Real modules. Fallbacks: a failing feature becomes macOS-only behind `#if`; if `Process` fails, use `posix_spawn` behind `SSHChannelProvider`; if both building blocks fail, the Linux tier is dropped and `M1-T01` omits the Linux conditions in `Package.swift`.

#### M0-S9: libarchive XCFramework build, notarisation and large archives

- **Goal**: Build libarchive 3.8.x with xz, zstd, zlib and bzip2 as a static arm64 XCFramework, notarise an app that links it, and measure indexing of large archives.
- **Modules and files**: `spikes/S09-libarchive/`; `scripts/build-libarchive.sh` (kept as the production script); `Sources/TestSupport/Fixtures/archives/` (one fixture per supported format built from the seed tree, plus the hostile archives of `Unit_Security_ArchiveTraversal`).
- **Depends on**: none.
- **Read first**: `protocols.md` sections 9.1, 9.2 and 13 (row S9); ADR 0010; ADR 0016 (decision 9); `testing.md` sections 15 and 20.
- **Acceptance criteria**:
  - [x] `scripts/build-libarchive.sh` produces the XCFramework from pinned source releases with recorded checksums, and a second run produces a byte-identical library or the differences are explained. Met by `M7-T01`: the script is in `scripts/`, and repeated builds on one Mac and Xcode were byte-identical.
  - [ ] `spikes/S09-libarchive/run.sh` prints `PASS` or `FAIL` for: notarisation of a test app that links the library; index of a 10 GB tar.zst in under 60 s with under 500 MB resident memory; reload of that index from cache in under 1 s; listing of a 100,000-entry zip in under 1 s; the AES zip opens with CommonCrypto only. Not met: notarisation was not run. The rest passed: 12 to 57 s and at most 69 MB depending on how compressible the data is, reload under 0.02 s, zip listing 0.6 to 1.06 s (thin margin), AES with CommonCrypto.
  - [x] It reports the behaviour for CP437, Shift-JIS and GBK zips, a solid 7z and an encrypted 7z.
  - [x] ADR 0010 and ADR 0016 have "Spike result" sections for S9, including the answer on encrypted 7z.
- **Still open**: notarisation and Developer ID (`M9-T08`), the fixtures in the repository (`M7-T02`).
- **Out of scope**: `ArchiveBackend`. Fallbacks: over the memory limit, store the index in SQLite (an architecture change to the module's imports); AES unavailable, document encrypted zip as unsupported or propose a crypto library by ADR; build trouble, evaluate a pinned third-party XCFramework.

#### M0-S10: S3 signer and multipart resume

- **Goal**: Validate a hand-written SigV4 signer and multipart resume through ListParts against SeaweedFS, Cloudflare R2, Backblaze B2 and AWS.
- **Modules and files**: `spikes/S10-s3-signer/`; `Sources/TestSupport/Fixtures/sigv4/` (vector files with their licence files); `Sources/TestSupport/Fixtures/s3/` (recorded XML); `Tests/Servers/config/seaweedfs/` and `config/garage/`.
- **Depends on**: none. The R2, B2 and AWS runs need test credentials supplied through the environment. The product owner provides the AWS test bucket and an R2 account, a B2 account or both (section 6, Q8); a provider for which no account was provided is recorded in `RESULT.md` as not run.
- **Read first**: `protocols.md` sections 7.1, 7.2, 7.3, 7.4 and 13 (row S10); ADR 0008; `testing.md` sections 5 (row `Unit_S3_SigV4`), 6 (S3 table) and 20.
- **Acceptance criteria**:
  - [x] `spikes/S10-s3-signer/run.sh` prints `PASS` for every vector of the AWS SigV4 test suite, after the licence of the vector files has been checked and recorded beside them (the files themselves stay unmodified).
  - [ ] It prints `PASS` or `FAIL` per provider for each operation of `protocols.md` section 7.1, including keys with spaces, `+` and non-ASCII characters, and a session token. Not met: everything passes on SeaweedFS, and on Garage without a session token; AWS, R2 and B2 were not run.
  - [x] A 2 GB upload killed midway and resumed through ListParts yields an identical object; an object over 5 GiB is copied with UploadPartCopy. Run on SeaweedFS only.
  - [x] It reports whether `<bucket>.s3.localhost` resolves on macOS 27 and Ubuntu 24.04 without configuration. The answer is in `testing.md` section 6; Ubuntu was checked by hand in a container.
  - [ ] ADR 0008 has a "Spike result" section; the preset table of `protocols.md` section 7.2 is confirmed or corrected. Partly met: the section exists; the endpoint templates agree with the providers' documentation, but no provider was contacted.
- **Still open**: R2 and a session token at AWS. `M6-T07` tried the other operations at AWS and B2 with its cloud suites, not with the script of the spike; `M9-T10` covers R2. `M6-T02` has moved `config/seaweedfs/` and `config/garage/` and recorded 15 S3 documents of each server into `Sources/TestSupport/Fixtures/s3/`. The other fixtures are in the spike folder only: `M6-T03` moves `fixtures/sigv4/`, and `M6-T04` moves the other documents of `fixtures/s3/` and does not overwrite those that `M6-T02` recorded. There is no `Integration_S3_Multipart` suite; `M6-T06` writes it.
- **Out of scope**: `S3Backend`. Fallback: fix provider quirks in presets; if the signer or XML handling proves a lasting burden, adopt Soto by a new ADR and re-slice the S3 tasks of milestone 6.

#### M0-S11: WebDAV fixtures and 5 GB PUT

- **Goal**: Capture `PROPFIND` responses from real servers as fixtures, and check that a streamed 5 GB `PUT` works with flat memory.
- **Modules and files**: `spikes/S11-webdav-fixtures/`; `Sources/TestSupport/Fixtures/webdav/<server>-<version>/`; `Tests/Servers/config/httpd/`, `config/nginx/`, `config/hacdias/`.
- **Depends on**: none.
- **Read first**: `protocols.md` sections 8.2, 8.3, 8.5 and 13 (row S11); ADR 0009; `testing.md` sections 5 (row `Unit_WebDAV_Multistatus`), 6 (WebDAV table) and 20.
- **Result**: passed with changes (ADR 0009, "Spike result").
- **Note**: not done, moved to `M6-T10`: also check a full and a ranged `GET` of a file that the server sends with `Content-Encoding: gzip`. `URLSession` decompresses it (S10, `protocols.md` section 8.6); section 9, item 14, needs the answer.
- **Acceptance criteria**:
  - [x] `Fixtures/webdav/` holds depth 0 and depth 1 responses from Nextcloud, ownCloud, Apache mod_dav, nginx with dav-ext, SabreDAV and `rclone serve webdav` (and from `hacdias/webdav` and SFTPGo, which the test stack uses).
  - [x] `spikes/S11-webdav-fixtures/run.sh` prints `PASS` when one parser turns all fixture sets into the same entries, and lists the quirks found per server.
  - [x] It prints, per server, whether a 5 GB streamed `PUT` succeeded, whether `Content-Length` was sent and the peak memory; and the results for Nextcloud chunked upload v2, `X-OC-Mtime`, profile detection, and Digest and NTLM challenges from inside an XPC service.
  - [x] ADR 0009 has a "Spike result" section; `protocols.md` section 8.5 detection rules are confirmed or corrected.
- **Out of scope**: `WebDAVBackend`. Fallback: if a server does not accept a streamed body with `Content-Length` (`URLSession` can send one, S8), uploads are spooled to a temporary file in the engine cache and sent with a file upload task.

#### M0-S12: Legacy SCP `ls` parsing against BusyBox and Dropbear

- **Goal**: Decide whether shell listing output from small systems is parseable enough to ship legacy SCP mode in v1.
- **Modules and files**: `spikes/S12-scp-listing/`; `Sources/TestSupport/Fixtures/shell-ls/` (GNU coreutils, BusyBox and macOS output in several locales); `Tests/Servers/images/dropbear/` and the `nosftp` configuration of `images/sshd/`; a first `Integration_SCP_ShellInjection` suite kept under the spike until `M7-T10` adopts it.
- **Depends on**: none.
- **Read first**: `protocols.md` sections 5.2, 5.3, 5.4, 5.5, 5.6 and 13 (row S12); ADR 0006; `testing.md` sections 6 (rows `sshd-nosftp`, `dropbear`), 15 and 20.
- **Acceptance criteria**:
  - [ ] `spikes/S12-scp-listing/run.sh` prints `PASS` or `FAIL` per userland (BusyBox with Dropbear, GNU, BSD, macOS) for: every entry except names with newlines is listed correctly, including names with spaces, quotes, non-ASCII bytes, symbolic links and devices; uploads and downloads with `scp -t` and `scp -f` are byte-identical; each command of `protocols.md` section 5.3 runs; each error maps to its row in section 5.6. Not met in full: macOS was tested without ssh and without the permission and disk-full errors, no real BSD was used (a FreeBSD userland on Linux was), and quota errors were not tested. Everything that was run passes with the corrected commands, names with newlines included.
  - [x] After the injection names of `testing.md` section 15 are listed, uploaded, downloaded and deleted, no file named `pwned` exists on the server.
  - [x] ADR 0006 has a "Spike result" section stating whether legacy SCP stays in v1 and in which shape.
- **Still open**: the first test suite (shell injection) is in the spike folder only; `M7-T10` brings it in. `M7-T08` brought in the listing fixtures and the images.
- **Out of scope**: `SCPBackend`. Fallback: narrow the mode (for example require the GNU variant, or add a `cat` fallback) or move legacy SCP out of v1, in which case tasks `M7-T08` to `M7-T11` move to section 5, "Deferred".

#### M0-S13: XPCSession bidirectional requests, event throughput, crash recovery, and the script-assembled bundle

- **Goal**: Show that one `XPCSession` with Codable messages carries app requests, engine-initiated requests and a steady event stream, that the client recovers when the service is killed, and that an app bundle assembled by a script from SwiftPM executables (no Xcode project) works as the host of an XPC service, a helper executable, resources and an embedded framework.
- **Modules and files**: `spikes/S13-xpc-session/` (a SwiftPM package with an app executable, an XPC service executable and a probe executable; `bundle.sh`, which assembles and signs the app in the layout of `architecture.md` section 3 and is the first version of `scripts/bundle.sh`; `run.sh`).
- **Depends on**: none.
- **Read first**: `architecture.md` sections 2, 3 and 5; ADR 0001; ADR 0016 (decision 4); `testing.md` sections 12, 13, 14 and 20 (S13); the sibling script `scripts/bundle.sh` of CleanerBar, as a model; `transfers.md` section 21 (P10, P11).
- **Acceptance criteria**:
  - [x] `spikes/S13-xpc-session/run.sh` prints `PASS` or `FAIL` for each pass criterion of `testing.md` section 20 (S13): no deadlock, loss or reordering with 1,000 engine-initiated requests interleaved with 1,000 app requests; a 100,000-entry listing in batches of 1,000 within 1 s; no lost event, memory growth under 10 MiB and at most 5% main-thread time with 20 and with 50 jobs at 10 events per second for 60 s; a burst of 5,000 events per second for 10 s without a main-thread stall above 100 ms; interruption reported within 1 s and a reply within 2 s after relaunch in 20 `SIGKILL` cycles; a client not signed by the team is refused. (The 2 s hold for an engine that ran for at least 10 s; a younger one takes up to about 11 s. The criterion was changed accordingly, `architecture.md` section 5.1.)
  - [x] It records what happens to the service after 10 minutes of app idleness.
  - [ ] `run.sh` prints `PASS` or `FAIL` for the bundle checks of `testing.md` section 20 (S13): the service launches from the script-assembled bundle when signed ad hoc, with a development identity, and with Developer ID plus the hardened runtime; a helper executable in `Contents/Helpers/` opens an `XPCSession` to the service by name; a string from a String Catalog compiled by the script is shown in its localised form; the embedded `Sparkle.framework` loads; an XCUITest bundle without a host app launches this bundle by bundle identifier after `lsregister -f`. Not met: Developer ID and the XCUITest launch were not tested, and the helper cannot open a session from `Contents/Helpers/` (it can from `Contents/MacOS/`, where `EngineProbe` now goes). The other checks pass.
  - [x] ADR 0001, ADR 0013 and ADR 0016 have "Spike result" sections; the fallback taken for any failed bundle check is written into `architecture.md` section 3 and `testing.md` sections 12 and 13 in the same change.
- **Still open**: Developer ID and notarised launch (`M9-T08`), launch by XCUITest (`M8-T09`), behaviour under memory pressure.
- **Out of scope**: `EngineProtocol`. Fallbacks, in order: a second reverse session through an anonymous `XPCEndpoint`; a lower per-job event rate; `NSXPCConnection` carrying the same messages as encoded `Data`. In each case the public interface of `EngineClient` stays as in `architecture.md` section 5. Bundle fallbacks: the probe becomes the debug-only mode `CleanerFiles --engine-probe`; the smoke tests launch by path; if a SwiftPM executable cannot be an XPC service at all, the engine gets a minimal Xcode target, ADR 0016 is amended and `M1-T02` is rewritten before it starts.

#### M0-S14: AppKit table performance in the SwiftUI shell, shortcuts, symbols and metrics

- **Goal**: Show that a view-based `NSTableView` hosted in the SwiftUI shell meets the 100,000-row targets, and verify shortcuts, SF Symbol names and system metrics on the macOS 27 SDK.
- **Modules and files**: `spikes/S14-table-performance/` (prototype with the hierarchy of `ui.md` section 1.3, `run.sh`); a generator for a 100,000-entry folder at `scripts/make-large-folder`; the pane benchmark with signposts.
- **Depends on**: none.
- **Read first**: `ui.md` sections 1.3, 2.6, 2.7, 3.1, 3.2, 6 and 15 (S14); ADR 0003; DS 6.3; `testing.md` sections 14 and 20.
- **Acceptance criteria**:
  - [ ] `spikes/S14-table-performance/run.sh` prints `PASS` or `FAIL` for each target of `ui.md` section 2.7 (batch applied in at most 8 ms on the main actor; at most 1% dropped frames while scrolling 100,000 rows; re-sort within 300 ms; Select All within 50 ms; no main-thread block above 100 ms), measured on the slowest supported Mac available, with Reduce Transparency and Increase Contrast on and off. Not met: no variant applied a batch within 8 ms, resizing blocks for 115 to 134 ms, and the accessibility settings, 60 and 120 Hz and a Retina display were not tested. The batch budget is relaxed to p95 33 ms and maximum 50 ms (`ui.md` section 2.7).
  - [x] It prints the result for the icon view with 100,000 items and for a SwiftUI `Table` of 5,000 transfer rows updating at 10 per second (under 8 ms per update). (The `Table` failed with 17 to 22 ms; an `NSTableView` updated in place takes 5.9 to 7.4 ms and replaces it.)
  - [x] It prints every SF Symbol name of DS 6.3 that fails `NSImage(systemSymbolName:)`, and every API name or metric the design spec marks as unverified that is absent from the SDK, each with a recorded substitute.
  - [ ] `RESULT.md` lists every shortcut of `ui.md` section 3.1 that collides with a system shortcut on a fresh macOS 27 install, and whether a view can be installed over `QLPreviewPanel` content. Not met in full: checked with a US keyboard layout and not on a fresh account; the view can be installed, its look and events were not checked.
  - [x] ADR 0003 has a "Spike result" section; substitutes and shortcut changes are written into `ui.md` sections 3.1, 3.2 and 6.
- **Done since**: `M1-T13` added `scripts/make-large-folder` and the benchmark `Perf_App_PaneLoad`.
- **Out of scope**: Production UI. Fallbacks: simplify cells; if hosting is the cost, make the main window an AppKit `NSWindowController` with `NSSplitViewController` and amend ADR 0003 (then `M1-T16` is rewritten); grid layout for the icon view; `NSOutlineView` for the transfer and sync tables; the static Quick Look placeholder of `ui.md` section 6.

## Milestone 1: Foundation and local browsing

**Goal.** Create the repository skeleton, the portable core (`Diagnostics`, `VFS`, `TestSupport`), the read side of `LocalFS`, the `AppCore` models and a first runnable app: one window with two panes that list local folders through AppKit list views inside the SwiftUI shell, with toolbar, sidebar, path bar, tabs, keyboard navigation, sorting, type-select, hidden files, state restoration and Quick Look for local files. Nothing in this milestone changes a file on disk.

**Exit criteria.**

- [ ] `CFM_WARNINGS_AS_ERRORS=1 swift build --explicit-target-dependency-import-check error` and `CODESIGN_IDENTITY=- scripts/bundle.sh` succeed, and `ci.yml` is green on the main branch.
- [ ] `swift test --filter 'Unit_|LocalDisk_'` passes, including `Unit_VFS_InMemoryConformance`.
- [ ] `swift test --filter 'Unit_App_(WindowLaunch|PaneKeyboard|QuickLookItems)'` passes, and the manual steps for journeys 1, 2 and 8 in `M1-T16` and `M1-T19` pass on the debug bundle.
- [x] `CFM_PERF=1 swift test -c release --filter 'Perf_Local_Listing'` reports first rows of a 100,000-entry folder within 100 ms and the complete listing within 2 s.

#### M1-T01: Repository, package scaffold, tooling and commands

- **Goal**: A Git repository, laid out like the sibling apps, in which `swift build`, `swift test` and the lint command run and pass on an empty skeleton that already has every module and every executable of the architecture as a stub target.
- **Modules and files**: `git init` if the directory is not yet a Git repository (default branch `main`; the remote `crusell/cleanerfiles` is added by the product owner); `LICENSE` (MIT, "Copyright (c) 2026 Cristoffer Crusell", the text of the siblings' file); `.gitignore` (the siblings' entries `primer.md`, `.cctop-ignore`, `.build/`, `build/`, `.DS_Store`, `*.xcodeproj/xcuserdata/`, plus `Tests/Servers/.generated/` and `Tests/Servers/.env.generated`); `Package.swift` (`swift-tools-version: 6.4`, `.macOS("27.0")`, Swift 6 language mode, one library target per module of `architecture.md` section 3 and one test target `<Module>Tests` per module, the executable targets `CleanerFiles`, `CleanerFilesEngine`, `cfm-askpass` and `EngineProbe` with a `main.swift` that only exits, the `CSQLite` system-library target for Linux, macOS-only targets excluded on Linux, the `CFM_WARNINGS_AS_ERRORS` switch); `Sources/<Module>/` and `Tests/<Module>Tests/` with one placeholder file each; `.swift-format` (line length 120, indentation 4); `scripts/lint` (runs the lint command); `README.md` (title, one paragraph, "Build from source" and "Licence", the first sections of the siblings' README structure; `M9-T10` completes it); root `CLAUDE.md` (its "Commands" section already exists: make it equal to the command block of `testing.md` section 18 if the two differ, and change nothing below the heading `# context-mode — MANDATORY routing rules`).
- **Depends on**: M0-S8 (decides whether the manifest carries Linux conditions).
- **Read first**: `architecture.md` sections 1, 1.1 and 3; ADR 0016; `testing.md` sections 3.2 and 18; the sibling files `Package.swift`, `.gitignore` and `LICENSE` of CleanerBar, as models.
- **Acceptance criteria**:
  - [x] `CFM_WARNINGS_AS_ERRORS=1 swift build --explicit-target-dependency-import-check error` succeeds and `swift package describe` lists the 23 library modules of `architecture.md` section 3 with exactly the dependencies of its module graph, and the four executable targets (no third-party dependency is declared yet).
  - [x] `swift test` runs one placeholder test per test target and passes.
  - [x] `swift format lint --strict --recursive Sources Tests Package.swift` reports nothing.
  - [x] A temporary file that makes `PaneUI` import `SFTPBackend` fails to build (checked once by hand and described in the pull request), which shows that the package graph enforces the dependency rules. (It fails only with `--explicit-target-dependency-import-check error`, which CI uses; a plain `swift build` does not enforce the rules.)
  - [x] `grep -n 'CFM_TEST_FAULT=1 swift test' CLAUDE.md` finds the commands, `scripts/lint` exits 0, and `git status` works in the repository root and does not list `primer.md`, `.build` or `build`.
  - [x] `head -1 LICENSE` prints `MIT License`, and `git ls-files` lists no `.xcodeproj`.
- **Out of scope**: Any real type; third-party dependencies (each is added by the task that first needs it); the bundle script, the `Info.plist` files and `ci.yml` (`M1-T02`); the extensions' Xcode project (`M8-T08`).

#### M1-T02: Bundle script, Info.plist files, entitlements and the first CI workflow

- **Goal**: `scripts/bundle.sh` assembles and signs `build/CleanerFiles.app` from `swift build` products, with the engine as a bundled XPC service and the askpass tool as a helper, and `ci.yml` builds, tests and bundles on every push.
- **Modules and files**: `scripts/bundle.sh` (the layout and the environment variables of `architecture.md` section 3: `BUNDLE_APP`, `CODESIGN_IDENTITY`, `BUILD_FLAGS`, `SIGN_FLAGS`, `BUNDLE_CONFIG`; resource bundles, String Catalog and asset catalogue compilation; inside-out signing with one entitlements file per item and no `--deep`; `EngineProbe` in debug bundles only; `build/bundle.env`; `codesign --verify --strict` at the end); `scripts/Info.plist` (the app: `CFBundleIdentifier` `org.crusell.cleanerfiles`, `CFBundleName` `CleanerFiles`, `CFBundleShortVersionString` `0.1.0`, `CFBundleVersion` `1`, `LSMinimumSystemVersion` `27.0`, no `LSUIElement`); `scripts/Engine-Info.plist` (the XPC service: identifier `org.crusell.cleanerfiles.Engine`, package type `XPC!`, the `XPCService` dictionary, and the App Transport Security exception of `architecture.md` section 8); `scripts/Askpass-Info.plist` (identifier `org.crusell.cleanerfiles.askpass`, embedded into the `cfm-askpass` binary as its `__info_plist` section through the target's linker settings); `scripts/Entitlements/` with one entitlements file per signed item and the allow-list file `scripts/Entitlements/allowlist.json` (one entry per signed item); `scripts/check-entitlements` (`testing.md` section 18); `Sources/CleanerFiles/`, `Sources/CleanerFilesEngine/`, `Sources/cfm-askpass/`, `Sources/EngineProbe/` (entry points only); a placeholder icon `design/icon/AppIcon.icns` (the siblings' location); `Tests/EngineClientTests/` (`XPC_Engine_BundleLayout`); `.github/workflows/ci.yml` in the shape of the siblings' workflow (one job on the macOS 27 image, `permissions: contents: read`, select the newest Xcode, `swift build`, `swift test`, `CODESIGN_IDENTITY=- scripts/bundle.sh`).
- **Depends on**: M1-T01, M0-S13 (its `bundle.sh` and its "Spike result" in ADR 0016 fix the layout and any fallback).
- **Read first**: `architecture.md` sections 1.1, 2, 3 and 8; ADR 0004; ADR 0016 (decisions 2, 4, 7, 8, with "Spike result"); ADR 0001 ("Spike result"); `security.md` section 13; `testing.md` sections 12, 18 and 19; the sibling files `scripts/bundle.sh`, `scripts/Info.plist` and `.github/workflows/ci.yml` of CleanerBar, as models.
- **Acceptance criteria**:
  - [x] `scripts/bundle.sh` succeeds with the default identity on a Mac that has an Apple Development certificate, and `CODESIGN_IDENTITY=- scripts/bundle.sh` succeeds without one; `lipo -archs` on each executable in the bundle prints `arm64` only.
  - [x] `find build/CleanerFiles.app -name 'CleanerFilesEngine.xpc' -o -name 'cfm-askpass' -o -name 'EngineProbe'` lists the engine under `Contents/XPCServices/` and the askpass tool under `Contents/Helpers/`; `EngineProbe` is listed only after `BUNDLE_CONFIG=debug scripts/bundle.sh`.
  - [x] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_Engine_BundleLayout'` passes: the suite finds the bundle through `build/bundle.env`, checks the three paths above and the bundle identifiers `org.crusell.cleanerfiles` and `org.crusell.cleanerfiles.Engine` in the two `Info.plist` files; without a bundle it is reported as skipped, and with `CFM_TEST_REQUIRE_BUNDLE=1` it fails instead.
  - [x] `scripts/check-entitlements build/CleanerFiles.app` passes: `codesign -d --entitlements -` shows no entitlement outside each item's entry in `scripts/Entitlements/allowlist.json`.
  - [x] Manual check: `open build/CleanerFiles.app` starts the (empty) app without a Gatekeeper or launch error in Console.
  - [x] `ci.yml` is green on the main branch (shown by a linked workflow run); the runner label that worked (`xcode-27` or `macos-27`) is written into `testing.md` section 19.
- **Left for later tasks**: the script copies no resource bundle and compiles no asset catalogue yet. `M1-T13` added the first resource (`CleanerFiles_PaneUI.bundle`); `M1-T16`, which makes the app launchable, adds the copy. It also copies the resource bundles of the packages: `swift-nio_NIOPosix.bundle` and `swift-nio-ssl_NIOSSL.bundle` (at least the second holds a privacy manifest). `M2-T02` moved `EngineProbe` from `Contents/Helpers/` to `Contents/MacOS/`, which spike S13 showed to be necessary.
- **Out of scope**: Any logic in executable targets; the XPC connection itself and the `EngineProbe` scenarios (`M2-T02`); Sparkle (`M9-T11`); the provisioning profile (`M8-T04`); the extensions and their Xcode project (`M8-T08`); Developer ID signing, notarisation and `scripts/release.sh` (`M9-T08`); the jobs `lint` and `linux-portable` of `ci.yml` (`M9-T09`).

#### M1-T03: `Diagnostics`: logging facade and redaction types

- **Goal**: Every module can log through one facade that redacts by construction, on macOS and on Linux.
- **Modules and files**: `Sources/Diagnostics/` (`Log` facade with one category per module, `LogValue` with the classes host, user, path, serverText and public, `Secret`, the text clean-up for server-supplied text); `Tests/DiagnosticsTests/`.
- **Depends on**: M1-T01.
- **Read first**: `architecture.md` section 10; `security.md` sections 11.1 and 11.2 and 19 (decision 18: the types live in `Diagnostics`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Security_Redaction'` passes and shows: `Secret` prints `<redacted>` through `description`, `debugDescription`, string interpolation and `Mirror`; `Secret` does not conform to `Codable`; its buffer is overwritten on release (checked through a test hook).
  - [x] The same suite shows that the logging call accepts only literals and `LogValue`s (a compile-time property, demonstrated by a commented negative example), that each class maps to the privacy option of the table in `security.md` section 11.2 through an injected sink, and that server text is escaped and cut to 512 bytes.
  - [x] `grep -rn 'os.Logger\|print(' Sources --include='*.swift' | grep -v '^Sources/Diagnostics/'` prints nothing.
- **Out of scope**: The Activity log and `logLine` forwarding (`M9-T04`); diagnostics export.

#### M1-T04: `VFS`: core types and the `FileSystem` protocol

- **Goal**: The contract types of the virtual file system exist exactly as architecture.md defines them, with their Codable and path behaviour tested.
- **Modules and files**: `Sources/VFS/` (`FileSystemID`, `FileName`, `VFSPath`, `Location`, `Entry`, `Timestamp`, `POSIXPermissions`, `Capabilities`, `WriteOptions`, `AttributeChanges`, `ChecksumAlgorithm`, `VFSError`, `FileSystem`, `ByteSource`, `ByteSink`, default implementations of the optional operations that throw `VFSError.unsupported`); `Tests/VFSTests/`.
- **Depends on**: M1-T03.
- **Read first**: `architecture.md` sections 4.1, 4.2, 4.3, 4.4 and 4.5; ADR 0002; `protocols.md` sections 2.6, 2.7 and 2.8.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_VFS_Types'` passes: every public type round-trips through `JSONEncoder` and `PropertyListEncoder`; `VFSPath` rejects (it never normalises, also when decoding) `.`, `..`, empty components, `/` and NUL inside a component; `FileName.display` replaces undecodable bytes with U+FFFD while `raw` is unchanged; names compare by `raw`.
  - [x] `swift test --filter 'Unit_VFS_Errors'` passes: `isRetryable` is true exactly for `connectionLost`, `timedOut` and `serverBusy`; every case round-trips through Codable; server text carried by an error is cleaned through `Diagnostics`.
  - [x] The public declarations match the code blocks of `architecture.md` section 4 signature for signature (reviewed with `swift package dump-symbol-graph` or by reading; differences are listed in the pull request and fixed in one of the two places).
- **Out of scope**: Any I/O; any `FileSystem` implementation.

#### M1-T05: `TestSupport`: in-memory and synthetic file systems, tree builder

- **Goal**: Tests can run against a complete in-memory `FileSystem` with configurable capabilities and can generate trees and very large files without disk.
- **Modules and files**: `Sources/TestSupport/` (`InMemoryFileSystem`, `SyntheticFileSystem`, `TreeBuilder`); `Tests/TestSupportTests/`.
- **Depends on**: M1-T04.
- **Read first**: `testing.md` sections 4.1 and 4.5; `architecture.md` sections 4.3 and 4.4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_VFS_InMemoryFileSystem'` passes: every `FileSystem` operation, with capability flags (case-insensitive, no resume, read-only, day-precision timestamps) changing behaviour as the flag says; `list` yields batches; concurrent access is safe under the thread sanitiser (`swift test --sanitize=thread --filter 'Unit_VFS_InMemoryFileSystem'`).
  - [x] `swift test --filter 'Unit_VFS_SyntheticFileSystem'` passes: a 5 GiB read yields bytes that depend only on seed and offset, and a 5 GiB write is hashed and counted with resident memory growth under 16 MiB. (Met on macOS. Without CryptoKit, so on Linux, the write test uses 32 MiB; `testing.md` section 4.1.)
  - [x] `swift test --filter 'Unit_VFS_TreeBuilder'` passes: the same seed builds the same tree twice, and a failing property prints its seed.
- **Out of scope**: The conformance suite (`M1-T06`); fault injection (`M1-T07`).

#### M1-T06: `TestSupport`: the `FileSystem` conformance suite

- **Goal**: One reusable suite, checks C01 to C46, that any backend test target runs by supplying a subject; it passes against `InMemoryFileSystem` for every capability combination a real backend uses.
- **Modules and files**: `Sources/TestSupport/Conformance/` (the subject type, one function per check, the seed-tree description); `Tests/TestSupportTests/` (`Unit_VFS_InMemoryConformance`, and `Unit_VFS_ConformanceProof` for the broken and lying subjects).
- **Depends on**: M1-T05.
- **Read first**: `testing.md` section 4.2 (the whole table and "Special subjects"); `protocols.md` section 10 (capability combinations per backend); `architecture.md` section 4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_VFS_InMemoryConformance'` passes for one subject per column of the capabilities matrix in `protocols.md` section 10, plus a local-like subject with `trash`, `copyWithinFileSystem` and `caseSensitive` false.
  - [x] Each check reports its ID (C01 to C46) in the failure message; a deliberately broken in-memory variant (for example one that ignores `overwrite: false`) makes exactly the expected check fail (a test in the same target).
  - [x] For each optional behaviour the suite chooses between the "supported" check and the "must throw `unsupported`" check from `capabilities`, so a subject cannot pass by claiming a capability it lacks (shown by a test with a lying subject).
- **Out of scope**: Running the suite against real backends (each backend milestone has its own task).

#### M1-T07: `TestSupport`: fault-injecting wrapper, fixtures, endpoints and traits

- **Goal**: Engine tests can inject every error path without a network, and server-dependent suites skip cleanly when their server is absent.
- **Modules and files**: `Sources/TestSupport/` (`FaultyFileSystem`, `Fixtures` accessor over `Sources/TestSupport/Fixtures/`, `TestEndpoints`, the `.requires(...)` trait, the scratch-directory scoping trait); `Tests/TestSupportTests/`.
- **Depends on**: M1-T05.
- **Read first**: `testing.md` sections 3.3, 3.4, 4.4, 4.5 and 17.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_VFS_FaultyFileSystem'` passes: fail the n-th call of an operation with a given `VFSError`; fail a read or write after a byte count; delay; short reads; a hook at a byte count.
  - [x] `swift test --filter 'Unit_VFS_TestEndpoints'` passes: a key is read from the environment first and then from a `.env.generated` file located relative to the package root; a suite with `.requires(.sshMain)` is skipped with the reason "server sshMain not running" when the key is absent, and fails when `CFM_TEST_REQUIRE_SERVERS=1` is set.
  - [x] The scoping trait creates and deletes a scratch directory on an `InMemoryFileSystem` around a test, also when the test throws.
- **Out of scope**: The transcript server (`M5-T02`); the toxiproxy client and compose helper (`M3-T02`).

#### M1-T08: `LocalFS`: listing, stat, capabilities and reading

- **Goal**: `LocalFS` lists and reads local folders fast and correctly, with per-volume capabilities, on macOS and (portable core) on Linux.
- **Modules and files**: `Sources/LocalFS/` (portable core for `list`, `stat`, `openRead`, `makeName`, `capabilities(at:)`; Darwin code behind `#if canImport(Darwin)` for `getattrlistbulk`, lazy `URLResourceKey` attributes, packages, the `isPackage`, `isLocked` and `isDataless` keys, privacy-denial detection); the usage description strings of `local-files.md` section 11.1 in `scripts/Info.plist` and `scripts/Engine-Info.plist`; `Tests/LocalFSTests/`.
- **Depends on**: M1-T06.
- **Read first**: `local-files.md` sections 1, 2.1, 2.2, 2.3, 2.4, 11.1, 11.3 and 16; `architecture.md` sections 4.3 and 9; ADR 0018; `testing.md` section 11.
- **Acceptance criteria**:
  - [x] `swift test --filter 'LocalDisk_Local_Listing'` passes on sparse disk images (APFS, case-sensitive APFS, HFS+, exFAT): entries, kinds, sizes, timestamps, hidden flag, symlink targets, packages; `capabilities(at:)` differs per volume as `testing.md` section 11 describes; a 255-byte name and NFC and NFD variants lead back to their file; a name that is not valid UTF-8 does so where the volume accepts it, and elsewhere gives the typed error of the system. (Checked on macOS 27.2: APFS and exFAT refuse such names, HFS+ stores them escaped.)
  - [x] The read-only checks of the conformance suite (C01 to C14, C31 to C33, C35, C38 to C40) pass for a `LocalFS` subject in a temporary directory (`swift test --filter 'LocalDisk_Local_PortableConformance'`; until `M2-T08` this was `LocalDisk_Local_ReadConformance`, which also ran the bulk lister, now covered by `LocalDisk_Local_Conformance` on disk images).
  - [x] Listing a directory with mode `000` fails with `permissionDenied`; symlink loops, dangling links and a FIFO never hang the listing.
  - [x] `swift test --filter 'Unit_Security_InfoPlists'` passes and checks that both `Info.plist` files contain every usage description key of `local-files.md` section 11.1, `NSFileProviderDomainUsageDescription` included.
  - [x] A blocking read does not run on an actor or on the shared concurrency pool: with a reader that blocks (as a privacy prompt does), a second listing still completes (`Unit_Local_BlockingReads`).
  - [x] `swift test --filter 'Unit_Local_ErrorMapping'` passes: each POSIX error maps as `local-files.md` section 5.1 lists.
- **Note**: `LocalFS` cannot write yet, but C31 to C33 prepare their files through the file system under test. Let the conformance subject supply that preparation first.
- **Still open**: nothing for Linux: all unit tests pass there (Swift 6.4.2 on arm64, as root in a container, where the two permission tests are left out). Smaller open points are in `local-files.md` sections 11.3 and 12 and `testing.md` section 11.
- **Out of scope**: Mutations (`M2-T06`, `M2-T07`); FSEvents (`M1-T09`); search (`M4-T14`); the performance benchmark (`M1-T19`).

#### M1-T09: `LocalFS`: file system events and the volume list

- **Goal**: The app can watch a local directory for changes and enumerate mounted volumes.
- **Modules and files**: `Sources/LocalFS/` (`DirectoryWatcher` over FSEvents with dispatch-queue scheduling, coalescing at 0.25 s, "root changed" handling, polling for non-local volumes; `VolumeList` with mount and unmount notifications and eject); `Tests/LocalFSTests/`.
- **Depends on**: M1-T08.
- **Read first**: `local-files.md` sections 4, 10 and 12; `testing.md` section 11 (FSEvents rule).
- **Acceptance criteria**:
  - [x] `swift test --filter 'LocalDisk_Local_Events'` passes (`.serialized`, on a mounted image): after creating, renaming and deleting files the watcher delivers at least one change notification and a fresh listing equals the directory state; changes in deeper directories produce no notification; renaming the watched directory reports "root changed"; at most one notification is delivered per 0.25 s under a burst of 1,000 changes.
  - [x] `swift test --filter 'LocalDisk_Local_Volumes'` passes: attaching and detaching a disk image adds and removes a volume entry with name, capacity and the "local" flag.
- **Out of scope**: The incremental refresh diff in the pane (`M1-T11`); bookmarks beyond what "root changed" needs.

#### M1-T10: `AppCore`: window, pane, tab, history and selection models

- **Goal**: The UI-independent state of a main window exists as observable models with tested navigation and selection rules.
- **Modules and files**: `Sources/AppCore/Models/` (`WindowModel`, `PaneModel`, `TabModel`, `NavigationHistory`, `Selection`, `PaneLayout`, `ViewMode`, `SortDescriptor`, `ColumnSpec`, `AppCore.Entitlements` with its always-allowed implementation); `Tests/AppCoreTests/`.
- **Depends on**: M1-T05.
- **Read first**: `ui.md` sections 1.4, 2.1, 2.5 (selection and focus row only) and 3.4; `architecture.md` sections 9 and 11.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_WindowModel'` passes: two panes; active pane switching; layouts side by side, stacked and single (Switch Pane shows the hidden pane in single layout); tabs can be added, closed, reordered and moved to the other pane; closing a pane's last tab asks the window to close.
  - [x] `swift test --filter 'Unit_App_NavigationHistory'` passes: `navigate(to:)` pushes location, scroll anchor and selection, clears the forward stack and caps each stack at 100; Back and Forward restore all three; going to the enclosing folder selects the folder just left.
  - [x] `swift test --filter 'Unit_App_Selection'` passes: selection is stored as names; anchor and focus row behave as `ui.md` section 2.5 describes for extend, toggle and non-contiguous keyboard selection.
  - [x] The observable model classes are `@MainActor`, and the value types they hold are `Sendable`; the test target builds with strict concurrency and no `@unchecked Sendable`.
- **Out of scope**: Listing (`M1-T11`); commands (`M1-T12`); persistence (`M1-T18`).

#### M1-T11: `AppCore`: `ListingModel` with sorting, filtering and refresh

- **Goal**: A tab's listing consumes a `FileSystem.list` stream, keeps a sorted display order off the main actor, and publishes exact insert, remove and update changes.
- **Modules and files**: `Sources/AppCore/Listing/` (`ListingModel`, `ListingState`, `ListingChange`, sort-key computation, natural name order, folders first, hidden-file filtering, text filter, batch coalescing at 50 ms, refresh by name-keyed diff, the designed pane state function of `ui.md` section 2.2); `Sources/AppCore/Models/` (`TabModel.listing`, `TabModel.filter`, `TabModel.foldersFirst`); `Tests/AppCoreTests/`.
- **Depends on**: M1-T10.
- **Read first**: `ui.md` sections 2.2, 2.4 and 2.6; `local-files.md` section 3; `architecture.md` sections 7.1 and 9.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ListingModel'` passes against `InMemoryFileSystem`: state transitions of the table in `ui.md` section 2.2; the first batch is applied at once and later batches at most every 50 ms (injected clock); each `.inserted(IndexSet)` applied to a mirror array reproduces `order` exactly; toggling hidden files does not re-list; a refresh emits one grouped change, or `.reset` above 5,000 changed rows; navigation cancels the stream in flight.
  - [x] `swift test --filter 'Unit_App_Sorting'` passes: natural order (numbers by value, case and diacritics ignored first), total and stable order with ties broken by `raw`, missing sizes and dates last when ascending, folders first.
  - [x] `swift test --filter 'Unit_App_PaneState'` passes: one case per row of the designed-state table in `ui.md` section 2.2.
  - [x] Sorting 100,000 entries by name completes within 300 ms in a release build (`CFM_PERF=1 swift test -c release --filter 'Perf_Local_Sorting'`), off the main actor.
- **Out of scope**: The table view (`M1-T13`); FSEvents-triggered refresh wiring (`M1-T14`); search results (`M4-T14`).

#### M1-T12: `AppCore`: commands, command state and the key binding table

- **Goal**: Every user action is a `Command` value dispatched through `WindowModel.perform`, with one function that decides enabling, check marks and the "why disabled" text, and a binding table for the default preset.
- **Modules and files**: `Sources/AppCore/Commands/` (`Command` with one case per row of `ui.md` section 3.1 and stable `id`s, `CommandState`, dispatch in `WindowModel`, `KeyBindingTable` with the Cleaner preset, chord parsing); `Sources/AppCore/Models/` (`WindowModel.showsHiddenFiles`, `perform(_:)`, `state(of:)`); `Tests/AppCoreTests/`.
- **Depends on**: M1-T11.
- **Read first**: `ui.md` sections 1.5, 3.1, 3.2 and 3.3 (storage and "how bindings reach commands" only); `architecture.md` section 4.4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Commands'` passes: every row of `ui.md` section 3.1 has a `Command` with a unique `id`; navigation commands (open, enclosing folder, back, forward, switch pane, reload, new tab, close tab, set view mode, sort by, show hidden files, go) change the models as specified; `state(of:)` disables file-changing commands when `Capabilities.readOnly` is true and gives a reason string; it never inspects the backend type (the test uses two in-memory file systems with different capabilities).
  - [x] `swift test --filter 'Unit_App_KeyBindings'` passes: the Cleaner preset matches the table in `ui.md` section 3.1 chord for chord; no chord is bound twice within one focus context; chords reserved by the system cannot be recorded.
  - [x] Commands that change files are present and return "not available yet" as their disabled reason until milestone 2 wires them.
  - [ ] Manual check on a **Swedish keyboard layout** (the product owner's; spike S14 checked a US layout only): every shortcut of `ui.md` section 3.1 can be typed and collides with no system shortcut. A shortcut that fails is changed in `ui.md` sections 3.1 and 3.2 in the same change. Until `M1-T16` makes the app launchable, a small key logger or the menu bar of any test app will do. Partly done with synthetic events; the rest is gap 18 and a criterion of `M1-T16`.
- **Out of scope**: File-changing commands (`M2-T22`); the Finder-like and Commander-like presets and the recording UI (`M4-T13`); the menu bar (`M1-T16`).

#### M1-T13: `PaneUI`: list view with the 100,000-row data source

- **Goal**: An AppKit list view shows a `ListingModel` with a manual data source that inserts batches without `reloadData`, keeps selection by name and keeps the scroll position.
- **Modules and files**: `Sources/PaneUI/List/` (`ListViewController` with its own scroll view, `ListingDataSource`, self-drawn cell views per column, icon cache by content type, asynchronous local icons for visible rows, column set of DS 9.1, sort by header click); `Sources/AppCore/Models/` (`WindowModel.density`, `WindowModel.listTextSize`); `scripts/make-large-folder` (from `spikes/S14-table-performance/`); `Perf_App_PaneLoad` with signposts; `Tests/PaneUITests/`.
- **Depends on**: M1-T11, M0-S14.
- **Read first**: `ui.md` sections 1.3, 2.3, 2.4, 2.5, 2.6 and 2.7; ADR 0003 (including its "Spike result"); DS 8.1, 8.2, 8.4 and 9.1; mockup `01-main-window.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ListDataSource'` passes with an off-screen `NSTableView`: after any sequence of `.inserted`, `.refreshed(removed:inserted:updated:)` and `.reset` changes (each applied with the rows of its own `ListingUpdate`) the table's row count and the names in rows equal the model's `order`; `reloadData` is not called for an insert (counted through a subclass); selection set by name survives inserts above it, a re-sort and a refresh; the top visible row keeps its on-screen offset when rows are inserted above the viewport.
  - [x] Cell configuration performs no file or network I/O (a test file system that traps on any call after the listing has finished is used while scrolling through every row).
  - [x] With a folder from `scripts/make-large-folder`, the pane benchmark with signposts shows no main-thread block longer than 100 ms while 100,000 rows load, and applies batches of 1,000 rows, with the list scrolled away from the top, in at most 33 ms (p95) and never more than 50 ms. (The first target was 8 ms; no variant met it in spike S14, `ui.md` section 2.7.) (Run as `CFM_PERF=1 swift test -c release --filter 'Perf_App_PaneLoad'`, which hosts the pane in an off-screen window and times the intervals of its signposts with `ContinuousClock`, because `OSLogStore` does not return the signposts of its own process; recorded in `Tests/Perf/baseline.json`).
  - [x] `indexByName`, `order` and the sort keys are built off the main actor (asserted in `Unit_App_ListDataSource`).
  - [x] File views never offer plain text to the Services menu: `validRequestor(forSendType:returnType:)` returns nil for text types (`Unit_App_ListServices`), so that ⇧⌘M cannot start "Open man Page in Terminal".
  - [x] The time for a window resize with 100,000 rows is recorded; spike S14 measured 115 to 134 ms against the limit of 100 ms. If it stays above, it is listed in section 9. (Real view: median 4.5 ms, at most 38 ms.)
  - [x] Every row and header has an `accessibilityIdentifier`.
- **Out of scope**: Column and icon views (`M4-T08`, `M4-T09`); drag and drop (`M2-T23`); inline rename (`M2-T22`); type-select and key handling (`M1-T15`).
- **Note**: on ⇧-click `NSTableView` replaces only the run that holds the anchor and keeps the other selected rows. `Selection.extend` does the same now. The table keeps its anchor as a row number; the list view overrides that for the mouse, so that ⇧-click and ⇧-drag start at the model's anchor (`ui.md` section 2.5).
- **Note**: the limits hold on a fairly quiet Mac. Next to other builds, single blocks reached 293 ms, mostly waiting for the window server; run the strict benchmark on an idle Mac.
- **Left for other tasks**: nothing supplies the data of the Tags column yet; columns are not remembered per location type and there are no columns for backend extras (`ui.md` section 2.4); the only row states of DS 8.2 are hidden files and selection. No task owns the first two (section 9, gap 21).

#### M1-T14: `PaneUI`: pane chrome (tab strip, path bar, status bar, state views)

- **Goal**: A complete pane: tab strip, path bar with breadcrumb and Go to Folder field, banner slot, file view container, state view slot and status bar, driven by the models and refreshed by file system events.
- **Modules and files**: `Sources/PaneUI/Pane/` (`PaneViewController`, `TabStripView`, `PathBarViewController`, `StatusBarView`, the `PaneChromeProvider` protocol for SwiftUI-supplied banner and state views); `Sources/AppCore/` (wiring of `DirectoryWatcher` and the refresh triggers to `ListingModel`); `Tests/PaneUITests/`.
- **Depends on**: M1-T13, M1-T09.
- **Read first**: `ui.md` sections 1.3, 2.1, 2.2, 3.4, 5 and 17 (decision 1); `local-files.md` sections 4 and 11.3; DS 2.3, 6.2, 7 and 9.2; mockup `03-pane-states.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_PaneChrome'` passes: the tab strip is hidden with one tab unless "Show Tab Bar" is on; the path bar shows one crumb per path component and navigates on click; Go to Folder replaces the breadcrumb with a text field, Return navigates and Esc cancels; the status bar shows "Loading… N items so far" during `partial`.
  - [x] The same suite shows that each designed pane state of `ui.md` section 2.2 that can occur locally (Loading, Content, Refreshing, Empty folder, No results, Access needed, Error) asks the `PaneChromeProvider` for the matching state view.
  - [x] `swift test --filter 'LocalDisk_Local_PaneRefresh'` passes: a file created in a visible folder by a second process appears in the `ListingModel` within 500 ms; a background tab has no watcher and refreshes when it becomes visible.
  - [x] Only one file view controller exists per pane at a time (asserted in the test). The container adds and removes a controller together with its scroll view and never sets the `documentView` of an existing scroll view.
- **Out of scope**: The SwiftUI views that fill the slots (`M1-T16`); the connection badge states (`M3-T20`); search (`M4-T14`).
- **Left for later tasks**: Esc and ⌘. while a folder loads (`M1-T15`); the menu item for Go to Folder (`M1-T17`). No task owns path completion in the Go to Folder field.

#### M1-T15: `PaneUI`: keyboard navigation, type-select and focus row

- **Goal**: A user can drive a pane entirely from the keyboard with the default preset.
- **Modules and files**: `Sources/PaneUI/Keyboard/` (`keyDown` lookup in `KeyBindingTable` for bare keys and ⌥-arrow chords, type-select with a 1 s buffer over folded names, focus row drawing and movement, responder-chain Edit actions translated to commands, Esc and ⌘. cancelling a load); `Tests/PaneUITests/`.
- **Depends on**: M1-T14, M1-T12.
- **Read first**: `ui.md` sections 2.5, 3.1, 3.3 ("How bindings reach commands"), 3.4 and 17 (decision 6); DS 8.1 and 23.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_TypeSelect'` passes: typed characters select the first entry in display order whose folded name starts with the buffer; the buffer resets after 1 s (by the timestamps of the key events, which the tests set, so that a busy main thread does not tear a word apart); it works during `partial`.
  - [x] `swift test --filter 'Unit_App_PaneKeyboard'` passes with synthetic key events: arrows, ⇧-arrows (they extend from `Selection.anchor`, also after a batch was inserted above; the table's own anchor is a row number and is then another row), ⌘A, ⌥↑ and ⌥↓ (focus row), ⌥↩ (toggle), ⌘↓ (open), ⌘↑ (enclosing folder), ⇥ (switch pane) only while a file view is first responder; bare keys never fire while a text field has focus.
  - [x] Journey 2 (keyboard navigation) is covered here by `Unit_App_PaneKeyboard`; its manual step is run in `M1-T16`, which first makes the app launchable.
- **Out of scope**: Commander-like bindings (`M4-T13`); context menus (`M2-T22`).
- **Left for later tasks**: real key presses in the app's window, dead keys and input methods, Esc in full screen and VoiceOver were not tried (`M1-T16` opens the first window). On a selected row the focus ring is hard to see, because the focus colour of the system is close to the selection colour: a question for the design. At the end of a folder with 100,000 rows one ⇧-arrow takes about 50 ms, so a held key can lag.

#### M1-T16: `AppUI`: application shell with two panes, toolbar and menu bar

- **Goal**: The app launches and shows a main window with a SwiftUI shell around two AppKit panes; menus and toolbar send commands.
- **Modules and files**: `Sources/AppUI/` (`CleanerApp` entry used by the `CleanerFiles` executable target, `MainWindowView` with `NavigationSplitView`, `ContentAreaRepresentable`, `AppCommands`, the customisable `.toolbar(id:)`, SwiftUI banner and state views that implement `PaneChromeProvider`, the application delegate adaptor); `Sources/PaneUI/` (`ContentSplitViewController`, `PaneAreaViewController`); `Sources/CleanerFiles/main.swift` (calls into `AppUI`); `scripts/bundle.sh` (copies the resource bundles of the modules from the build products to where `Bundle.module` finds them, first `CleanerFiles_PaneUI.bundle`: without it the app stops at the first `PaneUI` string; and compiles the asset catalogue); `Sources/AppCore/Launch/` (the two launch arguments that set the left and right pane folders, used by manual checks now and by the smoke tests of `M8-T09`); `Sources/AppCore/Models/` (`WindowModel.sidebarVisible` and the split positions that `M1-T18` stores); `Tests/AppCoreTests/`.
- **Depends on**: M1-T15, M1-T02.
- **Read first**: `ui.md` sections 1.1, 1.2, 1.3, 1.5, 5, 9.10 (menu bar paragraph), 10 and 14 (D1); ADR 0003; DS 2, 2.1, 3, 19.1; mockups `01-main-window.html` and `13-command-palette-and-menus.html`.
- **Acceptance criteria**:
  - [ ] Journey 1: `swift test --filter 'Unit_App_WindowLaunch'` passes: given the two launch arguments, `AppCore` creates one window model with two pane models located at those folders, and both listings reach `loaded`; without the arguments both panes show the home folder. Manual step: create two temporary folders with three files each, build the debug bundle and open it with the two launch arguments; expected: one window with two panes appears within 5 s (stopwatch), the left pane lists the first folder's three files and the right pane the second folder's.
  - [ ] Journey 2: `swift test --filter 'Unit_App_PaneKeyboard'` passes (from `M1-T15`). Manual step, in the window of the step above, with a subfolder added to the left folder: press ↓ twice, expected: the third row is selected; select the subfolder and press ⌘↓, expected: the pane shows the subfolder and the path bar ends with its name; press ⌘↑, expected: the parent is shown with the subfolder selected; press ⇥, expected: the right pane becomes the active pane and arrow keys now move its selection.
  - [ ] Manual check: open each menu of `ui.md` section 3.1; every listed item is present; items whose command is not implemented yet are disabled, not hidden.
  - [x] `swift test --filter 'Unit_App_MenuBar'` passes: every `Command` row of `ui.md` section 3.1 appears in exactly one menu and its key equivalent equals the `KeyBindingTable` entry.
  - [x] Open on a selected local file or package opens it in its default app; with several items selected it opens each file, as Finder does (`M1-T12` left Open enabled without effect for them). Open on a symbolic link to a folder, local or on a server, enters it and keeps the link's path (`local-files.md` section 2); `stat` with `followSymlinks` decides, and `M1-T12` does nothing for a link. A unit test checks both with a fake opener.
  - [x] Swedish keyboard layout (gap 18): the keys for Back, Forward and Show Terminal in the real menu bar are recorded in `ui.md` section 3.2.
  - [x] `TextEditingCommands` and `InspectorCommands` of SwiftUI are not adopted, because they bring shortcuts of their own (`ui.md` section 3.2).
  - [x] A string from `AppUI`'s String Catalog appears in the app opened from `build/CleanerFiles.app`, not its key.
  - [ ] Manual check: with View, Show Hidden Files toggled, dot-files appear and disappear without a new listing (the status bar item count changes at once).
- **Out of scope**: Sidebar content (`M1-T17`); inspector (`M4-T10`); bottom panel (`M2-T20`); settings (`M4-T12`); command palette (`M4-T11`).
- **Note**: set `WindowModel.onCloseRequest` without a retain cycle; while it is nil, closing a pane's only tab does nothing.
- **Result**: both suites of the first two criteria pass. Their manual steps, the look at each menu and the check of Show Hidden Files have not been done by a person. A copy of the app with extra code, not in the repository, sent itself the keys and got the expected folders, selection and item counts, but it gave the menus their window directly. So the first thing to try by hand is whether the menus follow the window in front.
- **Left for later tasks**: as Icons and as Columns are disabled until `M4-T09` and `M4-T08`; there is no asset catalogue yet, so `scripts/bundle.sh` compiles none; windows are not restored until `M1-T18`; the state views of a connection and all banners are `M3-T20`; New Window works from the menu only, and the command palette (`M4-T11`) needs it from `WindowModel.perform`; Open on a very large selection opens every file without asking.

#### M1-T17: Sidebar and Go commands

- **Goal**: The sidebar lists favourite folders, mounted volumes and Finder tags, and the Go menu navigates the active pane.
- **Modules and files**: `Sources/AppCore/Sidebar/` (`SidebarModel` merging local favourites, `VolumeList` and tags; default favourites); `Sources/AppUI/Sidebar/` (`SidebarView`); Go commands (Home, Desktop, Documents, Downloads, Go to Folder, Recent Folders, Same Folder in Other Pane); `Tests/AppCoreTests/`.
- **Depends on**: M1-T16.
- **Read first**: `ui.md` sections 3.4 (sidebar rule) and 5; `local-files.md` sections 7, 10 and 12; DS 2.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Sidebar'` passes: sections and order of DS 2.2; a volume appears and disappears with mount events; favourites can be added, removed and reordered and are stored as bookmarks that follow a renamed folder (`local-files.md` section 10).
  - [ ] Manual check: move focus to the sidebar with ⌥⇥, select a favourite with the arrow keys and press Return; the active pane shows that folder and the file view has keyboard focus again.
  - [x] `swift test --filter 'Unit_App_GoCommands'` passes for each Go command, including Same Folder in Other Pane.
- **Out of scope**: The Servers section (`M3-T20`); dropping files on the sidebar (`M2-T23`); eject UI beyond a context-menu item that calls `VolumeList`.
- **Result**: the manual check has not been done by a person. In a copy of the app with extra code, not in the repository, sent keys moved through the sidebar and Return, ⌘Return and ⌥Return opened the right folder, but the ⌥⇥ key itself was not tested. Also open: dragging a favourite to another place (sent events could not start a drag), ⌘-click and ⌥-click, the context menus and the remove button of a favourite that is not found.

#### M1-T18: Window state restoration

- **Goal**: Quitting and relaunching restores every main window with its layout, tabs, locations, view settings, scroll anchors and selections.
- **Modules and files**: `Sources/AppCore/Restoration/` (`WindowSnapshot`, writer with a 1 s debounce to `UserDefaults` key `window.<WindowID>`, restore on launch); `Sources/AppUI/` (scene value `WindowID`); `Tests/AppCoreTests/`.
- **Depends on**: M1-T17.
- **Read first**: `ui.md` sections 1.2, 1.6 and 17 (decision 3).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Restoration'` passes: a snapshot round-trips layout, active pane, split positions, sidebar visibility and, per tab, `Location`, view mode, sort, columns, the last 20 history entries, the scroll anchor and up to 1,000 selected names; a snapshot is deleted when its window is closed by the user and kept on quit; a tab whose folder no longer exists restores to the nearest existing parent.
  - [ ] Manual check: navigate both panes to different folders, select two files in each, quit with ⌘Q and relaunch; both panes show the same folders, the same selection and the same scroll position. With two windows, the one that was used last is in front again.
  - [x] Restoring never calls `list` for a tab that is not visible (asserted with a counting file system).
  - [ ] Manual check of two windows, which no test covers because SwiftUI adds the sidebar button only to windows that it opens itself: choose File › New Window, expected: a second window opens and the app keeps running; click the sidebar button in each window, expected: only that window's sidebar hides and comes back; close one window and choose New Window again, expected: two windows. Remove a toolbar item with View › Customise Toolbar… or the toolbar's context menu, quit and open the app, expected: the item is still gone in every window.
- **Result**: Tried in a copy of the app with code that opens and closes the windows, over several relaunches: two windows came back with frame, layout, split, tabs, active pane, selection and scroll position, one that was closed stayed closed, and a removed toolbar item stayed removed. Not tried: a click on the sidebar button, whether the window that was used last is in front, full screen, and a real share that is not mounted. The width of the sidebar is not stored.
- **Out of scope**: Remote tabs (`M3-T20` adds the "Not connected" restore rule); transfer queue restore (the engine's journal, `M2-T19`).

#### M1-T19: Quick Look for local files, manual journey checks and the listing benchmark

- **Goal**: Space previews the selected local files, and the milestone's performance target is measured.
- **Modules and files**: `Sources/PaneUI/QuickLook/` (`QLPreviewPanel` control through the responder chain, data source over the selection); `Tests/LocalFSTests/` (`Perf_Local_Listing`); `Tests/Perf/baseline.json`.
- **Depends on**: M1-T16.
- **Read first**: `ui.md` section 6 (local files and panel control only); `local-files.md` sections 9 and 13; `testing.md` sections 13 and 14; DS 17.
- **Acceptance criteria**:
  - [ ] Journey 8: `Unit_App_QuickLookItems` (next item) is the unit-level check. Manual step on the debug bundle opened on a folder with two text files: select the first file and press Space, expected: the Quick Look panel opens and shows that file's text; press ↓, expected: the panel shows the second file; press Space, expected: the panel closes and the pane keeps keyboard focus. Then, which no test covers because the panel looks for its pane only when a window is active: ⌘Y and F3 open and close it too; with the panel open, move the focus to the sidebar with ⌥⇥ and click the panel, expected: it still shows the file; change and save the file in another app, expected: the panel shows the new text.
  - [x] `swift test --filter 'Unit_App_QuickLookItems'` passes: one preview item per selected entry in display order; with nothing selected, one item for the current folder; changing the selection updates the panel's items.
  - [x] `CFM_PERF=1 CFM_PERF_STRICT=1 swift test -c release --filter 'Perf_Local_Listing'` passes on the reference Mac: first batch of a 100,000-entry APFS folder within 100 ms, stream finished within 2 s, memory for the listing at most 60 MB; the medians are written to `.build/perf/` and the accepted values to `Tests/Perf/baseline.json`.
- **Result** (2026-12-29, Mac mini M1, while other builds ran): first batch 2.6 ms, complete 0.27 s, 35 MB. Right after the volume was attached the first batch took 114 ms and the listing 1.2 s; the limits apply to the medians of the five runs after that. Measure the baseline again on a quiet Mac in `M9`. The manual step (journey 8) is open.
- **Out of scope**: Remote previews and the placeholder view (`M3-T23`); thumbnails in icon view (`M4-T09`).

#### M1-T20: In-app Help

- **Goal**: The Help menu opens a Help window that covers what the app can do so far.
- **Modules and files**: `Sources/AppUI/Help/` (`HelpWindow`, the Markdown block renderer); `Sources/AppCore/Help/` (`HelpModel`: topics, search); `Sources/AppUI/Resources/Help/en-GB.lproj/*.md`.
- **Depends on**: M1-T16.
- **Read first**: `ui.md` sections 3.1 and 9.12; DS 19.1.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Help'` passes: every topic file loads, has a title and uses only the supported Markdown; search finds a topic by a word in its text; the Keyboard Shortcuts topic contains every row of `KeyBindingTable`, including a changed one.
  - [x] There are topics for browsing with two panes, tabs, the sidebar, hidden files, Full Disk Access and keyboard shortcuts, and none for a feature that does not exist yet. The one for Quick Look comes with `M1-T19`.
  - [ ] Manual check on `build/CleanerFiles.app`: Help › CleanerFiles Help and Help › Keyboard Shortcuts open the window at the right topic, with networking off.
- **Notes from `M1-T14`** for the topics: "Click anywhere in a pane to make it the active pane." "Choose View › Show Tab Bar (⇧⌘T) to keep the tab bar visible with one tab." "Go to Folder (⇧⌘G) lets you type a path; Return goes there and Esc cancels." "Local folders update by themselves. Folders on network volumes are checked every 10 seconds while CleanerFiles is active, and once more when you return to the app."
- **Note from `M2-T13`**: for the topics, once transfers have an interface: a folder cannot be copied or moved into itself; copying into an existing folder merges the two; the original of a move stays if it has changed or could not be removed.
- **Out of scope**: Onboarding (`M9-T01`); translations (`M9-T03`).
- **Result**: both menu items opened the right topic in a copy of the app with extra code, not in the repository, also with every window closed. The items were chosen from code. Not done by a person: the manual check, the look of the window, typing in the search field and VoiceOver.

## Milestone 2: Engine and local operations

**Goal.** Bring up the `CleanerFilesEngine.xpc` process with its protocol, service and client; give `LocalFS` its mutating operations; build the `TransferEngine` core (job model, journal, expansion, scheduling, data path, resume, conflicts, verification, retry, recovery); and put the user-facing operations on top: copy, move, trash, delete, rename, new folder, new file, attribute changes, the transfer panel, the conflict sheet, drag and drop, the pasteboard and undo. At the end, every change to a local file is a journalled job executed by the engine.

**Exit criteria.**

- [ ] `swift test --filter 'Unit_Transfer_|Unit_Engine_|LocalDisk_'` passes, including `LocalDisk_Local_Conformance` on all four volume formats.
- [ ] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_'` passes `XPC_Engine_RoundTrip`, `XPC_Engine_EngineRequests`, `XPC_Engine_CrashRelaunch`, `XPC_Engine_EventCoalescing` and `XPC_Engine_PeerRequirement` (the last one on a Mac with a signing identity; it is skipped on an ad hoc bundle).
- [ ] `swift test --filter 'Unit_App_(TransferQueueModel|QuitGate|ConflictModel|FileCommands)'` passes, and the manual steps for journeys 3, 4, 5 and 9 in `M2-T20`, `M2-T21` and `M2-T22` pass on the debug bundle.
- [ ] Manual check: copy a 2 GB folder between two local volumes, kill `CleanerFilesEngine` in Activity Monitor at about half way; the transfer panel shows the job waiting, then resuming, and the copy completes with identical content (`diff -r` prints nothing).

#### M2-T01: `EngineProtocol`: message types and versioning

- **Goal**: The Codable request, reply, event and engine-initiated request types shared by app and engine exist and round-trip.
- **Modules and files**: `Sources/EngineProtocol/` (`protocolVersion`, `hello`, the request and reply types for every message named in `architecture.md` section 5, the event types, the engine-initiated requests with `requestCancelled`, `JobSpec` and `Operation` with exactly the variants of `transfers.md` section 2.1, `ConnectionState`, `EngineSettings`, the credential reply); `Sources/VFS/Prompts.swift` (the trust prompts and credential requests with the credential kind enum, which backends also use); `Tests/EngineProtocolTests/`. The request names are exactly those of `architecture.md` section 5, including `makeName(FileSystemID, String)`, `listKnownHosts`, `forgetKnownHost(entry)` and `recentLog(limit)`.
- **Depends on**: M1-T04.
- **Read first**: `architecture.md` sections 4.4, 5, 6 and 7.2; `transfers.md` sections 2.1, 2.2, 2.3 and 23; `protocols.md` sections 2.1 and 2.2; `testing.md` section 12 (first paragraph).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Engine_Messages'` passes: every message type round-trips through the encoder used on the wire; a message with a different `protocolVersion` is rejected with a typed error; unknown enum cases in events decode to a typed "unknown" value instead of throwing, so that a stale engine during development cannot crash the app.
  - [x] The suite contains one test per row of the three message-family tables in `architecture.md` section 5 (a list of names in the test is compared with the cases of the request, event and engine-request enums).
  - [x] No type in the module can carry a `Secret` except the dedicated credential reply (checked by a test that walks the request and event enums with `Mirror`).
  - [x] The module builds on Linux (`swift build --target EngineProtocol` in the Linux environment of `M0-S8`, or recorded as not applicable if S8 took the "drop Linux" fallback).
- **Out of scope**: Transport (`M2-T02`, `M2-T03`); the payloads of sync messages beyond placeholders that `M4-T01` and `M4-T03` fill in.

#### M2-T02: `EngineService` skeleton and the XPC service bundle

- **Goal**: `CleanerFilesEngine.xpc` starts, accepts only same-team clients, answers `hello`, and serves `list`, `stat` and `capabilities` for the local file system and for a debug-only in-memory connection.
- **Modules and files**: `Sources/EngineService/` (`XPCListener` setup with `XPCPeerRequirement.isFromSameTeam` on the listener and on each accepted session, one session owner that cancels a session before releasing it, exit 2 s after the last session has gone, session registry, `hello` handling with support and cache directory paths, `SSH_AUTH_SOCK` and `EngineSettings`, `updateSettings`, `cancelRequest`, the backend registry, message routing, listing batches of up to 1,000 entries tied to a request id, the runtime directory with mode 0700, a debug-only connection type that registers an `InMemoryFileSystem`); `Sources/CleanerFilesEngine/main.swift`; `Sources/InMemoryFS/` (`InMemoryFileSystem`, `InMemoryStore` and `Digest`, moved out of `TestSupport` so that the debug engine does not link Testing); `Sources/EngineProtocol/DebugConnection.swift`; `Sources/EngineProbe/` (argument parsing, the JSON-lines reporter, the first scenarios); `scripts/bundle.sh`, `scripts/Entitlements/allowlist.json` and `XPC_Engine_BundleLayout` (`EngineProbe` moves to `Contents/MacOS/`; the flag `CFM_ADHOC_PEERS`); `.github/workflows/ci.yml` (a debug bundle for the XPC tier); `Tests/EngineClientTests/` (the `XPC_` suites and the helper that finds the bundle and runs the probe, `testing.md` section 12).
- **Depends on**: M2-T01, M1-T08, M1-T02, M0-S13.
- **Read first**: `architecture.md` sections 2, 5 and 8; ADR 0001 (including its "Spike result"); `security.md` sections 3, 5.6 (runtime directory only) and 13.1; `testing.md` section 12.
- **Acceptance criteria**:
  - [x] After `BUNDLE_CONFIG=debug scripts/bundle.sh` with a real signing identity, `swift test --filter 'XPC_Engine_PeerRequirement'` passes: a copy of `EngineProbe` re-signed ad hoc by the test is refused; on an ad hoc bundle the test is skipped with that reason.
  - [x] `isFromSameTeam` refuses ad hoc peers, and CI signs ad hoc. `CFM_ADHOC_PEERS` drops the requirement, and only `scripts/bundle.sh` sets it, only for a debug bundle signed ad hoc. `Unit_Security_BundleScript` shows that a release configuration and a debug bundle with a real identity do not contain the marker text, and that an ad hoc debug bundle does.
  - [x] `CODESIGN_IDENTITY=- BUNDLE_CONFIG=debug scripts/bundle.sh` followed by `CFM_TEST_REQUIRE_BUNDLE=1 swift test --filter 'XPC_'` passes, locally and in `ci.yml`.
  - [x] The engine exits 2 s after its last session has gone and not before: four sessions opened one after another reach the same process, and no engine process is left 5 s after the probe has quit.
  - [x] `swift test --filter 'Unit_Engine_Routing'` passes with an in-process transport double: a request before `hello` is rejected; `list` of 2,500 entries produces three `listingBatch` events in order followed by the reply; cancelling a `list` request stops the batches within 1 s.
  - [x] The engine process does not read its own environment for `SSH_AUTH_SOCK` or directory paths (a unit test constructs the service with only the `hello` values).
  - [x] The runtime directory has mode 0700 and is removed on clean exit (`swift test --filter 'Unit_Engine_RuntimeDirectory'`).
- **Out of scope**: Jobs (`M2-T19`); connections and the pool (`M3-T10`); engine-initiated requests (`M2-T04`).

#### M2-T03: `EngineClient` and the `RemoteFileSystem` proxy

- **Goal**: The app talks to the engine through an async API, and `AppCore` can hold `any FileSystem` backed by the engine.
- **Modules and files**: `Sources/EngineClient/` (one owner type that keeps a single `XPCSession` for the app's lifetime and cancels it before releasing it; a wrapper turning completion handlers into async functions; `hello` with a timeout of 15 s; request ids, the `AsyncThrowingStream` built from `listingBatch` events, `RemoteFileSystem` implementing `FileSystem` with `openRead` and `openWrite` unsupported, `makeName` forwarded to the engine); `Sources/EngineProbe/` (scenarios) and `Tests/EngineClientTests/`.
- **Depends on**: M2-T02.
- **Read first**: `architecture.md` sections 5 and 7.1; `testing.md` sections 4.2 ("Special subjects", `RemoteFileSystem`) and 12.
- **Acceptance criteria**:
  - [x] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_'` passes `XPC_Engine_RoundTrip`: `list` and `stat` through `EngineClient` against the real `CleanerFilesEngine.xpc` with the debug in-memory connection; a listing of 100,000 entries arrives as 100 batches of 1,000 in order; the final reply carries the batch count and the proxy waits for that many batches (the reply can overtake the last batch, spike S13); the `RemoteFileSystem` proxy passes its conformance profile (C10 to C22 replaced by the "both calls fail with `unsupported`" check). (Passed with an ad hoc debug bundle; not run with a team-signed one.)
  - [x] Cancelling the task that consumes a proxied `list` ends the stream within 1 s and the engine stops sending batches (asserted by a counter in the debug connection).
  - [x] `swift test --filter 'Unit_Engine_ClientRequestIDs'` passes: replies and events are matched to requests by id when they arrive out of order; a listing whose final reply arrives before its last batches is complete.
- **Note**: the proxy has no `openRead` or `openWrite`, so the conformance suite must be able to select the checks that need neither.
- **Note**: XPC ends a session only when its outstanding replies have arrived. To close a connection with a request under way, send `cancelRequest` first: `EngineConnection.cancel()` alone does not fail a waiting `send`, and the engine does not see the session end until then.
- **Out of scope**: `submit` and job events (`M2-T19`); restart handling (`M2-T05`).

#### M2-T04: Engine-initiated requests

- **Goal**: The engine can ask the app for a credential or a trust decision while app requests are outstanding, and both sides handle cancellation and time-outs.
- **Modules and files**: `Sources/EngineService/Prompts/` (a request broker that backends call: `needCredential`, `confirmHostKey`, `confirmCertificate`, with `requestCancelled` events and a time-out); `Sources/EngineClient/` (a handler protocol the app implements; replies); `Sources/AppCore/Prompts/` (`PromptCoordinator` skeleton that replies "cancel" to everything); `Sources/EngineProbe/` (scenarios) and `Tests/EngineClientTests/`.
- **Depends on**: M2-T03.
- **Read first**: `architecture.md` sections 5 (engine-initiated requests) and 7.3; `protocols.md` section 2.2; `security.md` section 5.5; `testing.md` section 12 (row `XPC_Engine_EngineRequests`).
- **Acceptance criteria**:
  - [x] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_'` passes `XPC_Engine_EngineRequests`: the engine sends each of the three requests, a test handler replies, and the engine continues; an engine-initiated request is answered while an app request is still outstanding; a reply that never comes times out in the engine and fails the debug connection with `authenticationFailed`; a dropped connection produces `requestCancelled` for its pending request.
  - [x] A secret travels only inside the credential reply and arrives in the engine as a `Secret` (`swift test --filter 'Unit_Engine_CredentialReply'`).
- **Out of scope**: Keychain lookup and sheets (`M3-T08`, `M3-T11`); prompt queueing rules (`M2-T21`).

#### M2-T05: Engine crash detection, relaunch and the event router

- **Goal**: When the engine dies, the app notices within 1 s, marks engine-backed panes as disconnected, relaunches the engine on the next request and replays `hello`.
- **Modules and files**: `Sources/EngineClient/` (interruption handling, a new session on the next request, `hello` replay, the state "waiting for the background service", the rule "three crashes within 60 s stop automatic relaunch"); `Sources/AppCore/Engine/` (`EngineEventRouter` forwarding each event to the model that owns the state; connection state for panes); `Sources/EngineProbe/` (scenarios) and `Tests/EngineClientTests/`.
- **Depends on**: M2-T03.
- **Read first**: `architecture.md` sections 2 (rules 5 and 6), 5 and 5.1; `transfers.md` sections 16 and 24 (decision 18); `ui.md` sections 1.4 (event router) and 2.2 (Reconnecting row); `testing.md` section 12.
- **Acceptance criteria**:
  - [x] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_'` passes the listing part of `XPC_Engine_CrashRelaunch`: after `SIGKILL` of the engine the client reports the interruption within 1 s, a `ListingModel` on the debug connection moves to `disconnected`, and the next `list` relaunches the engine and returns entries within 2 s, for an engine that had run for at least 10 s. For an engine killed right after its start the request is held and answered within 15 s, and the pane shows the waiting state meanwhile.
  - [x] `swift test --filter 'Unit_Engine_RelaunchPolicy'` passes with an injected clock: the third crash within 60 s stops automatic relaunch and surfaces one error; a crash after 60 s resets the count.
  - [x] `swift test --filter 'Unit_App_EventRouter'` passes: each event type reaches exactly one model; events for an unknown job or connection are dropped without a crash; an `unknown` event is logged as a warning with its name and dropped.
- **Note**: `EngineClient.init` throws `XPCRichError`, not a `VFSError`, when the service is not found; map it here. A client whose `hello` timed out is closed, so make a new one. `RemoteFileSystem` holds its `EngineClient`, so for panes to survive a relaunch the channel and its `RequestTable` have to become one object per session, which the client replaces.
- **Out of scope**: Restoring the transfer queue after a crash (`M2-T19`); the reconnect banner view for remote panes (`M3-T20`).

#### M2-T06: `LocalFS`: writing, directories, remove, rename, attributes and links

- **Goal**: `LocalFS` implements every mutating `FileSystem` operation except copy and trash.
- **Modules and files**: `Sources/LocalFS/` (`openWrite` with `.create`, `.truncate` and `.resume(at:)`, descriptor-relative no-follow opens, `createDirectory`, `remove`, `rename` with `overwrite` and the cross-volume `unsupported` signal, `setAttributes` for modification and creation date, mode bits, locked flag and Finder tags, `createSymlink`, `freeSpace`, `checksum`, file coordination for File Provider locations); `Tests/LocalFSTests/`.
- **Depends on**: M1-T08, M0-S5 (confirms that mutations stay in the engine).
- **Read first**: `local-files.md` sections 5.1, 5.4, 5.5, 5.7, 6, 7 and 16 (decisions 5, 7, 8, 11); `architecture.md` section 4.3; ADR 0018; `security.md` section 4.4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'LocalDisk_Local_Mutations'` passes on an APFS image: each operation and each error of conformance checks C15 to C29; `rename` across two images throws `unsupported`; set-user-ID and set-group-ID bits are cleared on write; a locked item fails with `permissionDenied` and is not unlocked; tags and the locked flag round-trip through `setAttributes` and `list` (tags through `lazyAttributes` of the listed item; a folder on exFAT cannot be locked, so `setAttributes` refuses it).
  - [x] A write through a symbolic link that was swapped in for a directory component is refused (the no-follow rule; test in the same suite).
  - [x] `swift test --filter 'Unit_Local_Checksum'` passes for SHA-256, SHA-1, MD5 and CRC-32 against known values.
  - [x] The portable core passes the write checks of the conformance suite in a temporary directory on Linux, or the gap is recorded as S8 decided.
  - [x] Every capability that `LocalFS` has claimed since `M1-T08` for the operations of this task now holds (`local-files.md` section 12).
- **Out of scope**: `copyWithinFileSystem` and `trash` (`M2-T07`); ACL editing and owner changes (deferred).

#### M2-T07: `LocalFS`: copy with clone and progress, and Move to Trash

- **Goal**: Local copies use a clone where the volume supports it and report progress; trashing returns the item's location in the Trash.
- **Modules and files**: `Sources/LocalFS/` (`copyWithinFileSystem` through `fclonefileat`, else `fcopyfile` (ADR 0018, amendment for `M2-T07`), the progress callback, pause by blocking in the callback, cancellation, extended attributes and resource forks, the `.cfmpart` rule left to the engine; `trash` through `FileManager.trashItem` returning the resulting path; the trash alternative chosen by S5 if "Put Back" needs it); `Tests/LocalFSTests/`.
- **Depends on**: M2-T06, M0-S5.
- **Read first**: `local-files.md` sections 5.2, 5.3, 5.6 and 16 (decisions 4, 6, 9); ADR 0018 (including its "Spike result"); `architecture.md` section 4.3; `testing.md` section 11 (clone verification).
- **Acceptance criteria**:
  - [x] `swift test --filter 'LocalDisk_Local_Clone'` passes: copying a 32 MiB file within the APFS image changes free space by less than 1 MiB and the files share content; copying to a second image lowers free space there by about 32 MiB and reports increasing progress; changing the copy leaves the source unchanged; on HFS+ the copy falls back to a byte copy; extended attributes and Finder tags are preserved.
  - [x] Cancelling the task during a cross-volume copy returns within 1 s with `cancelled` and leaves no destination file.
  - [x] `swift test --filter 'LocalDisk_Local_Trash'` passes: a trashed item is gone from its directory and exists at the returned path; a volume without a Trash yields `unsupported(operation: "trash")`; a locked item yields `permissionDenied`.
  - [x] Every capability that `LocalFS` has claimed since `M1-T08` for the operations of this task now holds (`local-files.md` section 12).
- **Notes from `M2-T06`**: (1) `FileManager.trashItem` takes only a URL: reuse the safe way from an `OpenItem` to a URL in `setTags`, moved out of it; whether a `/.vol` URL can be trashed is not tried. (2) A copy needs an access that reads one item and writes another, and a helper for two items like the one in `rename`. (3) The check for File Provider places costs about 0.1 ms per path and asks the same folder twice for a rename within one directory: ask each folder once, and measure against L-P5.
- **Out of scope**: The job-level rules (temporary names, conflict handling, undo) that the transfer engine applies (`M2-T13`, `M2-T24`).

#### M2-T08: `LocalFS` passes the `FileSystem` conformance suite; edge cases

- **Goal**: `LocalFS` passes the full conformance suite on every volume format and behaves as specified at the edges.
- **Modules and files**: `Tests/LocalFSTests/` (`LocalDisk_Local_Conformance`, `LocalDisk_Local_EdgeCases`, the suite-level sparse-image fixture); fixes in `Sources/LocalFS/` that the suite uncovers.
- **Depends on**: M2-T07.
- **Read first**: `testing.md` sections 4.2 and 11; `local-files.md` sections 5.8 and 11.4.
- **Notes from `M2-T07`**: a test that trashes an item in the temporary directory puts it into the user's own Trash. Run C30 on disk images only, behind the device check that the Trash tests use.
- **Acceptance criteria**:
  - [x] `swift test --filter 'LocalDisk_Local_Conformance'` passes with one subject each for APFS, case-sensitive APFS, HFS+ and exFAT; the subject for HFS+ declares the decomposed-name normalisation for C32.
  - [x] `swift test --filter 'LocalDisk_Local_EdgeCases|LocalDisk_Local_Clone|LocalDisk_Local_Mutations|LocalDisk_Local_Trash'` passes: read-only image (`readOnly` capability, every mutation fails with `readOnly`); full 8 MB image (`insufficientSpace`, partial file removed); mode `000` directory, missing execute bit, `uchg` file and a deny-delete ACL each give `permissionDenied`; a path longer than 1,024 bytes; names with a trailing dot or space; hard links, a FIFO and a sparse file (copy never reads a FIFO); `hdiutil detach -force` during a copy gives `connectionLost` or `other` with the system code, never a crash. The sparse file and the FIFO on APFS are in `LocalDisk_Local_Clone`, rename of hard links in `LocalDisk_Local_Mutations`, trash of hard links and of a `uchg` file in `LocalDisk_Local_Trash`, and the rest in `LocalDisk_Local_EdgeCases`. The copy of a file with a deny-delete ACL is left to `M2-T13`.
  - [x] The suite creates and detaches its disk images itself and leaves none attached (`hdiutil info | grep cfm-` prints nothing after the run).
- **Out of scope**: Performance benchmarks L-P4 to L-P8 (`M9-T05`).

#### M2-T09: `TransferEngine`: job and item model with state machines

- **Goal**: Jobs and items exist as value types with the documented fields and legal state transitions.
- **Modules and files**: `Sources/TransferEngine/Model/` (`TransferJob` and `TransferItem`, which wrap `Job` and `JobItem` of `EngineProtocol` and add the engine-only fields; job and item state machines, priority class derivation, counters). `Snapshot`, the state enums and `JobCounters` with `totalsAreEstimates` are re-used, not defined here; `Tests/TransferEngineTests/`.
- **Depends on**: M2-T01.
- **Read first**: `transfers.md` sections 1, 2.1, 2.2, 2.3, 2.4 and 2.5; ADR 0013; `architecture.md` section 3 (rules for `TransferEngine`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_StateMachine'` passes: every transition drawn in `transfers.md` sections 2.4 and 2.5 is accepted; every other pair of states is rejected with a typed error (the test enumerates all pairs); terminal states have no exits except the drawn Retry arrows.
  - [x] `swift test --filter 'Unit_Transfer_JobModel'` passes: the priority class is derived from the operation as `transfers.md` section 2.1 states; counters stay consistent under any accepted transition sequence generated from 500 seeds.
  - [x] The module imports only Foundation, `VFS`, `Diagnostics`, `EngineProtocol` types it re-uses, and SQLite (checked by `swift package describe`); it builds on Linux.
- **Out of scope**: Persistence (`M2-T10`); execution.

#### M2-T10: `TransferEngine`: the journal

- **Goal**: Jobs and items are recorded in SQLite before they are acted on, survive truncation, and can be reloaded.
- **Modules and files**: `Sources/TransferEngine/Journal/` (schema of `transfers.md` section 14.2, write-ahead configuration, batched item writes, retention rules, schema version); `Sources/CSQLite/` (system-library target for Linux); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T09.
- **Read first**: `transfers.md` sections 14.1, 14.2, 14.3 and 24 (decision 16); `architecture.md` section 8; `security.md` section 5.1 (rule 2).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Journal'` passes: every state transition is written before the caller is told to act on it (a hook between write and act is used); a journal file cut off at every byte position of its last transaction opens without error and yields a consistent queue; retention keeps at most 1,000 terminal jobs and reduces item rows to failures after 7 days (injected clock).
  - [x] No column can hold a secret: the schema stores `ConnectionID`s and `Location`s only (a test greps the schema text for the words of `security.md` section 11.1).
  - [x] `CFM_PERF=1 swift test -c release --filter 'Perf_Transfer_Journal'` reports at least 5,000 item state changes per second (target P6).
- **Note**: a journalled job needs its own initialiser of `TransferJob`, and recovery (`M2-T18`) rewrites the stored rows in the transaction that opens the journal. `running > queued`, `waitingForConnection > queued` and `verifying > pending` therefore exist only there, and the state machine refuses them in a running engine.
- **Out of scope**: Recovery procedure after a crash (`M2-T18`).

#### M2-T11: `TransferEngine`: expansion of directory trees

- **Goal**: The sources of a job become items by walking trees with back-pressure, while execution of already-discovered items can start.
- **Modules and files**: `Sources/TransferEngine/Expansion/` (the lister, snapshots at discovery, parent links, symbolic-link handling, the 10,000 and 5,000 pending-item thresholds, estimate counters); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T10.
- **Read first**: `transfers.md` sections 3, 9.6 and 24 (decisions 3, 12); `architecture.md` section 4.3 (the paragraph on recursive operations).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Expansion'` passes against `InMemoryFileSystem`: one item per file, directory and symbolic link; links are never followed; the lister stops at 10,000 pending items and continues below 5,000 (injected consumer); `expansionComplete` and `totalsAreEstimates` flip when listing ends; a directory that disappears during expansion fails only its own subtree.
  - [x] For a 500,000-file synthetic tree, the first item is available to the scheduler within 200 ms of `submit` (target P1, measured in `Perf_Transfer_FirstByte` with `CFM_PERF=1 CFM_PERF_STRICT=1`; without the second variable the suite reports only). 15.8 ms to the first file in a release build.
  - [x] Delete jobs order a directory after its children. (Shown with a test consumer; `M2-T12` enforces it in the queue.)
- **Out of scope**: Scheduling (`M2-T12`); conflict detection (`M2-T15`).

#### M2-T12: `TransferEngine`: scheduler, priorities, pause, resume and cancel

- **Goal**: Items run in slots limited globally and per connection, in priority order, and jobs can be paused, resumed, cancelled and reordered.
- **Modules and files**: `Sources/TransferEngine/Scheduler/` (the queue actor, slot accounting, priority classes with the reserved interactive slot, small-file batching, the speed limit, pause, resume, cancel and reorder, a `SessionProvider` seam through which the pool will supply transfer sessions); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T11.
- **Read first**: `transfers.md` sections 4.1, 4.2, 4.3, 4.4, 5 and 24 (decisions 1, 2); `architecture.md` sections 6 and 9.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Scheduler'` passes with an injected clock and a fake `SessionProvider`: never more than the allowed slots globally or per connection; interactive jobs use the reserved slot and may pre-empt a resumable item on their connection; queue order within a class follows `queuePosition` and `reorder`; small files are batched at most 64 items or 16 MiB.
  - [x] Pause, resume and cancel are honoured in every job state (one test per state of `transfers.md` section 2.4), and a cancelled running item's task is cancelled within 1 s.
  - [x] The speed limit holds measured throughput within 10% of the configured value over 5 s of injected time.
- **Notes from `M2-T11`**: The queue actor implements `ExpansionOwner`, owns the journal, keeps `Expansion.pendingItems` current and uses `mayStart(under:)` and `DirectoryOrder`. It runs `Expansion.run` again after a retryable, connection-level or cancellation error; any other error ends the job's expansion. A directory can arrive as `failed` while it is `running` or `awaitingChildren`: cancel its work and ignore a late result. When a directory is ended, end its known descendants too. The sources of a job are asked for several at a time since `M2-T12`.
- **Out of scope**: The byte copy itself (`M2-T13`); retries (`M2-T17`).

#### M2-T13: `TransferEngine`: data path for copy, move, delete, trash and single-entry jobs

- **Goal**: Items execute: bytes stream from source to sink through a temporary name and a rename, directories are created, moves, deletes and trashes run, and the small single-entry operations work.
- **Modules and files**: `Sources/TransferEngine/Execution/` (the chunked copy loop with back-pressure and a 256 KiB default chunk, `.cfmpart` temporary names and the `.cfmold` replacement rule, `sinkPublishesAtomically` handling, same-file-system copies through `copyWithinFileSystem`, destination directory creation, move by rename and by copy then remove, delete with `removeMany` when offered, trash, `makeDirectory`, `createFile`, `createSymlink`, `setAttributes`, `resultPath` and `wasServerSide`); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T12.
- **Read first**: `transfers.md` sections 6.1, 6.2, 6.3, 6.4, 6.5, 6.6 and 24 (decisions 6, 7); `architecture.md` sections 4.3, 4.4 and 9; `local-files.md` section 16 (decisions 4, 7); `security.md` sections 4.4 and 15 (rows on symbolic links, permission bits and quarantine).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_DataPath'` passes: byte-exact copies for sizes 0, 1, 256 KiB minus 1, 256 KiB, 256 KiB plus 1 and 10 MiB plus 3 between in-memory file systems; with `FaultyFileSystem` failing at every chunk boundary, the final name holds either the complete old file or the complete new file at every failure point; no `.cfmpart` or `.cfmold` name remains after success.
  - [x] The same suite covers: move on one file system is one `rename`; a `rename` that throws `unsupported` becomes copy, verify, remove; a sink with `sinkPublishesAtomically` gets no temporary name; delete uses `removeMany` when `bulkRemove` is true and per-path failures are reported per item; `makeDirectory` on an existing name fails with `alreadyExists`; `createFile`, `createSymlink` and `setAttributes` items run and report `unsupported` naming the field when the backend refuses.
  - [x] Memory ceiling: a 5 GiB copy from `SyntheticFileSystem` to a sink that delays each write by 1 ms keeps peak resident memory within 64 MiB of the baseline (`swift test --filter 'Unit_Transfer_BackPressure'`).
- **Notes from `M2-T11`**: `Expansion` refuses the single-entry operations and `renameBatch`; they need their own way to make items. A rename that falls back to copy and remove needs its directory expanded, for which `expansionComplete` must be set back. Refuse a copy or move of a folder into itself or its own subfolder before expansion starts (`local-files.md` the row on copying a directory into itself, `nameInvalid`): the lister would find the new copies and never end.
- **Notes from `M2-T07`**: (1) An item is complete when `copyWithinFileSystem` returns, not when `progress` reaches the size: a clone and an empty file give no call, and the holes of a sparse file are not counted. (2) A copy that is paused inside `progress` cannot notice cancellation, so the engine must release the blocked call when it cancels. (3) The copy of a locked file is not locked; locking it after the rename is `M2-T16`. An append-only flag is lost, because `AttributeChanges` has no field for it. (4) `copyWithinFileSystem` copies regular files only. A directory's own metadata (`local-files.md` section 5.2) has no `FileSystem` operation yet; see the notes of `M2-T16`. (5) `notFound` for the target means that another program replaced the unfinished copy. (6) An access-control entry that denies delete is copied with the file, and the rename from `.cfmpart` then fails with `permissionDenied`; the item fails with it (`local-files.md` section 5.2, step 9).
- **Notes from `M2-T12`**: The queue calls an `ItemPerformer` for one phase of one item: `start`, and `finish` for a directory whose children have all ended. Call `control.willWrite` before each chunk and set `control.bytesDone`. `willWrite` throws `CancellationError` for a pause too, and a pause that is not honoured within 1 s cancels the task while `control.stop` is `.pause`. Decide between keeping and deleting partial data by `control.stop`, never by `Task.isCancelled`. Call `holdWhilePaused` only from the `copyfile` progress callback of a local-to-local copy, on a thread of its own; for a run with a connection it returns at once. `TransferQueue.cancel` calls nobody for an item without a run (paused, waiting for a connection, or stopped to make way): its partial data stays. Add a clean-up for those items, and keep their destination claimed until it has returned.
- **Out of scope**: Resume (`M2-T14`); conflicts (`M2-T15`); verification and attributes (`M2-T16`).

#### M2-T14: `TransferEngine`: resume and its validation

- **Goal**: An interrupted item continues from its partial data when the backend allows it and the source is unchanged, and restarts from zero otherwise.
- **Modules and files**: `Sources/TransferEngine/Execution/Resume.swift` (per-backend resume decision from `Capabilities`, `resumableWriteOffset`, snapshot comparison, dropping the item's own upload); `Execution/ItemCopy.swift` (the `unsupported(operation: "resume")` restart rule); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T13.
- **Read first**: `transfers.md` sections 7.1, 7.2 and 24 (decision 8); `protocols.md` section 2.8; `architecture.md` section 4.3 (`resumableWriteOffset`); `testing.md` section 9 (resume correctness).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Resume'` passes: for sizes 0, 1, 256 KiB and 10 MiB plus 3, with a failure injected after every chunk boundary and at three offsets inside a chunk, the resumed destination's SHA-256 and length equal the source's and no more than one chunk is written twice (counted by the recording wrapper around the in-memory sink).
  - [x] A source whose snapshot changed between attempts restarts from zero; a backend with `resumeWrite` false restarts from zero; a backend that answers `unsupported(operation: "resume")` restarts from zero without consuming an extra attempt; a backend that reports an offset through `resumableWriteOffset` (in-memory imitation of S3 multipart) resumes at that offset.
- **Notes from `M2-T13`**: (1) Resume goes where `ItemCopy` removes its own temporary file today (`removeOwnTemporary` before the copy). (2) On a sink that publishes on finish, `ItemCopy.discard` drops any resumable upload for the key of a cancelled item, also one that the item did not start. Record on the item that it started the upload, and drop only that: `isDirectPartial` exists for this in the model and the journal, but nothing sets it, and the queue takes `bytesDone` above 0 as the sign of partial data. (Settled before S3 is registered: the journal has the id of the upload, `uploadID`, and only that one is continued or dropped.)
- **Out of scope**: Resume across an engine restart (`M2-T18`); backend-specific resume mechanics (each backend's tasks).

#### M2-T15: `TransferEngine`: conflict resolution

- **Goal**: Existing destinations are handled by the chosen policy or raised to the user, including "apply to all", directory merging, case collisions and the "newer" rule.
- **Modules and files**: `Sources/TransferEngine/Conflicts/` (policies, conflict kinds, `needsDecision` item state, remembered choices per job and kind, keep-both naming, timestamp comparison with precision and unknown zones, the `resolveConflict` entry point); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T13.
- **Read first**: `transfers.md` sections 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 9.7 and 24 (decisions 9, 10, 11); `architecture.md` section 4.2 (timestamp precision).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Conflicts'` passes: each policy of `transfers.md` section 9.1 against each combination of source kind and existing target kind, with newer, older and equal timestamps at each precision; the test asserts the resulting tree and the raised conflicts.
  - [x] "Apply to all" is remembered per job and per conflict kind; type mismatches and case collisions are never resolved by an overwrite policy; keep-both produces `name 2.ext`, `name 3.ext` and keeps the listed double extensions together.
  - [x] An unknown time zone makes differences up to 14 hours undetermined, and undetermined counts as "not newer".
  - [x] A job with a pending decision keeps running its other items (asserted with the scheduler).
- **Notes from `M2-T11`**: A merging move must expand its directory. The destinations of children are fixed when they are found and must follow a keep-both name of their directory. The lister does not detect `caseCollision`.
- **Notes from `M2-T13`**: (1) A move by rename uses `overwrite` false under every policy; Replace needs a rename with `overwrite`, or copy and remove. (2) Replace on a move goes through the same-folder check of `transfers.md` section 6.3; keep it, and explain in the conflict that both sides are the same file. (3) `partialExists`: a foreign `.cfmpart` or `.cfmold` fails with `alreadyExists` until this task. A creating call that lost its connection can leave a `.cfmpart` that no item knows. The kind also covers a leftover `.X.cfmpart` that is a source beside `X` in one job: it is normally published first, and `X` then fails with `alreadyExists` for that name. Nothing is lost, but the user needs a way out. (4) Only `overwrite` replaces, and a copy merges folders under every policy. (5) The lister skips links by asking the job's destination directory once; the links that it cannot judge (`transfers.md` section 9.6) still fail with `unsupported`. (6) The notes of `M2-T17` on a repeated move and on the temporary name of a failed item concern conflicts too.
- **Note from `M2-T13`, before `M2-T22` offers copies (settled in the engine by a marker, for two connections too, `transfers.md` section 3)**: a folder that is copied into itself by a second route is not recognised, and the lister then follows its own copies until the path is too long or the disk is full. Routes: two connections to one server, two mount points of one share, a firmlink such as `/System/Volumes/Data/Users`. The check compares paths of one file system only. Device and file number answer it for local folders. For two connections, look in the source for a folder with the end of the destination's path, and only if it is there, make a marker in the destination and look for it through the source.
- **Notes from `M2-T14`**: (1) and (2) asked for a question about a foreign resumable upload for the final name. That is gone again: such an upload is known by its id to be foreign and is left alone (`transfers.md` section 6.3). (3) The setting "Resume interrupted transfers automatically" is not read, and a changed source under the policy `ask` restarts from zero without a question. This third point is now `M2-T27`.
- **Done differently**: that both sides are one file is told by the warning `sameFile` after the answer, not in the question, because `Entry` has no file id.
- **Out of scope**: The conflict sheet (`M2-T21`); sync-specific comparison (`M4-T01`).

#### M2-T16: `TransferEngine`: verification and attribute preservation

- **Goal**: Completed items are verified at the requested level, and modification times and permissions are preserved as specified.
- **Modules and files**: `Sources/TransferEngine/Execution/` (`VerificationLevel` handling, checksum selection from both sides' `Capabilities.checksums`, downgrade with reason, the single retry on mismatch, `WriteOptions.modified` and `permissions`, `setAttributes` after write where needed, warnings such as `attributesDropped`); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T13.
- **Read first**: `transfers.md` sections 10, 11 and 24 (decisions 13, 14); `architecture.md` section 4.4; `security.md` section 15 (permission bits, quarantine).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Verification'` passes: size verification by default; checksum verification picks an algorithm both sides declare and is recorded as `downgraded(reason)` when none is shared; a mismatch triggers one retry from zero and then failure, with the mismatching data deleted; when the destination cannot report the size, a copy is `done` with `downgraded(reason)`, and a move fails and keeps its source.
  - [x] `swift test --filter 'Unit_Transfer_Attributes'` passes: modification time is applied through `WriteOptions.modified` when `setModifiedOnWrite` is true, through `setAttributes` when only `setModified` is true, and dropped with the warning `attributesDropped` otherwise; permissions are preserved by default only between local volumes; downloaded mode bits are masked with `0777`.
  - [x] `swift test --filter 'LocalDisk_Local_Quarantine'` passes: a download from a non-local file system to a local folder carries the quarantine attribute unless the setting is off.
- **Notes from `M2-T12`**: Two folders with the same destination are filled at the same time, so the first can be finished while the second still writes into it. Its final permissions must not stop that (a read-only folder would): apply them when the last item with that destination is finished.
- **Notes from `M2-T13`**: (1) The locked flag, permissions, dates, quarantine and the metadata of folders are open. Extended attributes, ACL and creation date of a folder need a new `FileSystem` operation (`architecture.md` section 4.3); without it a move across volumes loses them, so `M2-T22` offers Move on one volume only. (2) On a sink that publishes on finish, one object reached through two connections is recognised only by size and date (`transfers.md` section 6.3). If the two report clearly different dates for it, for example through a wrong clock or zone that is marked as known, the move goes on, and only the changed date after publishing protects the source. Setting the source's date on the copy would take that protection away and could let a move delete the only copy, so add another check first. A write within the same second is not noticed at a precision of one second. (3) A folder that is moved into itself through two connections is recognised only at the end: `DataPath.finish` has removed it as the source and creates it again, empty and without its metadata. Find this out before the first child moves.
- **Out of scope**: The settings UI for these options (`M4-T12`).
- **What is left**: Extended attributes, ACL, tags and creation date of folders, and the warning when a copy to another file system loses those of a file, need a new operation in the contract. `M2-T22` therefore refuses a move across volumes with an alert; `M4-T10` has the note. The origin in the quarantine attribute waits for the host of the connection, and files copied out of a quarantined local archive do not inherit its mark yet, although the engine opens archives since `M7-T04` (`M7-T05`). The repeat after a mismatch is part of the run; the journal does not record `verifying`, and recovery does not need it: a check before publishing is repeated, and a copy with step `published` is verified again. For the move see section 9, issue 24.

#### M2-T17: `TransferEngine`: retry policy, error reporting and progress

- **Goal**: Retryable errors are retried with back-off, failures are summarised per job, and progress and throughput are reported at the documented rates.
- **Modules and files**: `Sources/TransferEngine/Retry/`, `Sources/TransferEngine/Progress/` (attempt counting, back-off 1, 2, 4, 8 s with jitter, the reset after 8 MiB of progress, the 120 s stall watchdog, pausing the job on `insufficientSpace` and `quotaExceeded`, the job summary, speed over 5 s and time left over 20 s, the event coalescer at 10 per second per job, changed directories in `jobStateChanged`); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T14, M2-T15, M2-T16.
- **Read first**: `transfers.md` sections 8, 12, 13 and 24 (decisions 4, 5, 15); `architecture.md` sections 4.5 and 9; `protocols.md` section 2.3 (rule 7).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Retry'` passes with an injected clock: an item with a retryable error is performed at most 5 times, with the 4 stated delays between; the counter resets after 8 MiB of progress; a non-retryable error is not retried; waiting for a connection consumes no attempt; `insufficientSpace` pauses the job with `pauseReason` `destinationFull`.
  - [x] `swift test --filter 'Unit_Engine_EventCoalescer'` passes: 1,000 progress updates per second for 3 s yield at most 10 `jobProgress` events in any 1 s window and the last event carries the final byte count; with 50 jobs the limit holds for each job, and there is no event for the aggregate; `jobStateChanged` events are never dropped or reordered.
  - [x] `swift test --filter 'Unit_Transfer_Summary'` passes: failed, skipped and warned items are grouped as `transfers.md` section 13 describes, and `retryFailed` re-queues only failed items.
- **Note**: `TransferJob.move` must take the `JobSummary` together with the terminal state and clear it on Retry, as it does with `pauseReason` and `finishedAt`; Retry also sets `attempts` to 0. Retry of a directory whose listing failed puts it back in `pending_dirs`, sets `expansionComplete` back to false and rebuilds `DirectoryOrder`, which forgets a directory that has ended.
- **Notes from `M2-T12`**: (1) If the lister ends with a final error before a source has become an item, the job ends `failed` or `completedWithErrors` with `itemsFailed` 0 and without an error; the job summary must carry that error, and Retry must run the expansion again. (2) Until this task, the lister tries again every second without end after a retryable or connection-level error while the connection is reported as connected, also after `authenticationFailed` and `hostKeyRejected`; it needs the attempt limit and back-off. (3) `failExpansion` writes to the journal once per directory that is not listed yet.
- **Notes from `M2-T13`**: (1) A failed item keeps its `tempName` but not its claim, and can leave its `.cfmpart`. If another item then puts a file under that name, a retry of the first would delete it as its own (`removeOwnTemporary`). Before a retry deletes or continues that file, make sure that it is still its own. (2) If a move to a publishing sink has published and fails before the step `copied` is saved, a repeated run finds its own file and fails with `alreadyExists`; with `overwrite` it does so when the copy has the source's size and a date within about a second. Both files stay. (3) An item with step `copied` whose source has changed or whose copy is gone fails on every retry. (4) A rename or trash that succeeded but reported an interruption fails with `notFound` when it is repeated. (5) Trash and delete count in `bytesTotal`, but their `bytesDone` stays 0.
- **Note from `M2-T15`**: a keep-both item that is repeated after a lost answer finds its own `name 2` and takes `name 3`, which leaves an empty folder or a second copy.
- **Outcome of the notes**: All are done except note (2) of `M2-T13` and, for a move, the note from `M2-T15`; in both cases both files stay. They are open issue 24.
- **Out of scope**: Pool-level reconnection (`M3-T10`).

#### M2-T18: `TransferEngine`: recovery after a crash

- **Goal**: After an unclean stop, a new engine instance reloads the journal, cleans up or continues partial work, and finishes every job exactly once.
- **Modules and files**: `Sources/TransferEngine/Recovery/` (the procedure of `transfers.md` section 14.3: items found `running`, the `step` field, temporary names, restored-paused jobs, `queueProblem` when the journal was replaced or is unavailable); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T17.
- **Read first**: `transfers.md` sections 14.3, 16 and 24 (decision 8); `testing.md` section 9 (crash recovery); `local-files.md` section 16 (decision 6).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_Recovery'` passes: for an interruption injected at every `step` value of every action, a new engine instance on the same journal completes the job; the journal shows the job completed once; no `.cfmpart` or `.cfmold` name remains. A moved symbolic link is the exception: the user is asked, or both links stay (issue 24).
  - [x] `swift test --filter 'LocalDisk_Transfer_CrashRecovery'` passes: an exit test (`#expect(processExitsWith:)`) transfers a 64 MiB synthetic file to a temporary directory through `LocalFS` in a child process that is killed with `SIGKILL` after 20 MiB; the parent opens the journal in a new engine instance and the result is byte-exact.
  - [x] A queue of 100,000 pending items is scheduling again within 2 s of opening the journal (target P10; `CFM_PERF=1 swift test -c release --filter 'Perf_Transfer_Recovery'`). Medians of 5 runs on a Mac that was not quiet: 1.08 to 1.65 s. At a load of about 17 one case took 2.24 s. A run on a quiet Mac belongs to `M9-T05`.
- **Outcome of the notes**: All are done except these. A moved symbolic link can still ask or leave a second copy (issue 24). `SFTPFileSink` does not report `leavesGap` yet (`M3-T22`). A halted queue is opened again by the next `hello` or an engine restart (`M2-T19`).
- **What is left**: It has not run on Linux. A marker folder or partial data of a removed job stays if its connection is not there. A clean-up that was given up is forgotten after 7 days. After a restart of the engine, the policy `resume` asks about each smaller file at the destination that the item had not begun to write (`M2-T27`).
- **Out of scope**: Process-level recovery through XPC (`M2-T19`).

#### M2-T19: Jobs through the engine: messages, events and queue restore

- **Goal**: The app can submit and control jobs over XPC, receives coalesced events, and gets its queue back after an engine restart.
- **Modules and files**: `Sources/EngineService/Jobs/` (routing of `submit`, `pause`, `resume`, `cancel`, `resolveConflict`, `listJobs`, `jobItems`, `retryFailed`, `removeJobs`, `reorder`, `prepareShutdown`, `measureTree`; the job settings of `updateSettings`; hosting `TransferEngine` with the journal path from `hello`; event forwarding); `Sources/EngineClient/` (matching async calls and event streams); `Sources/EngineProbe/` (scenarios) and `Tests/EngineClientTests/`.
- **Depends on**: M2-T18, M2-T05, M2-T08.
- **Read first**: `architecture.md` sections 5 and 7.2; `transfers.md` sections 12, 16 and 23 (the message table in 23.1); `testing.md` section 12.
- **Acceptance criteria**:
  - [x] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_'` passes `XPC_Engine_RoundTrip` extended with `submit`: a copy between two temporary local folders completes and the files are identical.
  - [x] `XPC_Engine_EventCoalescing` passes as specified in `testing.md` section 12. The engine coalesces before it sends, because `XPCSession.send` gives no backpressure and a burst would otherwise pile up in the engine's memory. Three runs made 1,091 to 1,171 updates per second for more than 5 s, with at most 10 `jobProgress` in 1 s. The runs on a busier Mac made 468 to 971, with at most 10, and once 11 when the probe itself was 31 ms late. With 50 jobs: at most 9 for each.
  - [x] `XPC_Engine_CrashRelaunch` passes in full: `SIGKILL` during an active transfer, with an engine that has run for at least 10 s; the next request makes a new session and is answered within 2 s; `listJobs` returns the job; the transfer completes byte-exact. All runs: 583 to 1,197 ms. The crash comes at about 1% of the job (about 200 of 20,000 files); a late one has not been tried.
  - [x] `prepareShutdown` pauses running items within 1 s, flushes the journal and replies; after relaunch, with automatic resume off, those jobs are `paused` with `pauseReason` `restoredPaused` (`XPC_Engine_Shutdown`). All runs: 37 to 80 ms, with small local files, which are cloned; the pause of a long streamed copy has not been tried over XPC.
  - [x] `measureTree` streams progress and then a total for a local tree and stops within 1 s when cancelled (`XPC_Engine_MeasureTree`). Six runs: the engine began no further batch in the second after the cancel.
- **Note**: the reply to `listJobs` sends the full `JobSpec` of each job, with every source. Measure its size and time with many jobs and with a job of many sources before the format is relied on.
- **Note**: cancelling the task that sends `submit` gives `cancelled`, although the engine may have accepted the job; decide how the app learns of it.
- **Note from `M2-T17`**: `retryFailed` replaces a source that could not be looked at by a new item with a new id. The app's list must drop the old one.
- **Notes from `M2-T18`**: (1) Call `TransferQueue.open` once, before any other command, with the system boot time; nil counts as restarted. (2) After `queueProblem` (journal unavailable) from a halt, await `waitUntilStopped()`, then call `open` again; decide when. (3) Apply the setting for completed transfers (`transfers.md` section 14.2). (4) `removeJobs` silently leaves out unknown jobs and jobs whose clean-up still waits. (5) The app gets no event for jobs that the limit of 1,000 removes.
- **Outcome of the notes**: `listJobs` was measured with a debug build (medians of 5, `EngineProbe list-jobs`): 100 jobs of one source 84 KB and 11 ms, 1,000 of one 0.84 MB and 134 ms, 100 of 100 2.1 MB and 340 to 483 ms, one of 10,000 2.0 MB and 0.4 s, one of 100,000 20.2 MB and 4.2 to 4.7 s (12.4 s on a busier Mac). XPC refused none. The app learns of a cancelled `submit` that was accepted from the job's first event and from `listJobs`. The notes 1 to 3 of `M2-T18` are done; the next `hello` or an engine restart opens a halted queue again.
- **What is left**: The notes under `M2-T20`. For `M4-T10`: folder sizes come from `EngineClient.measureTree`; `EngineEventRouter.folderSizes`, its route and its test go. For `M9-T09`: repeat `XPC_Engine_CrashRelaunch` nightly.
- **Out of scope**: UI (`M2-T20`); remote connections (`M3-T10`).

#### M2-T20: Transfer queue model, transfer panel, toolbar item and quit prompt

- **Goal**: The user sees jobs, progress and failures in a bottom panel and a toolbar popover, can pause, resume, cancel, retry, reorder and clear them, and is asked before quitting with active transfers.
- **Modules and files**: `Sources/AppCore/Transfers/` (`TransferQueueModel` built only from events and `listJobs`, totals added up from the `jobProgress` of each job, paging of `jobItems`, `removeJobs` for Clear Completed and for one finished job); `Sources/AppCore/Models/` (`WindowModel.bottomPanel`); `Sources/AppUI/Transfers/` (bottom panel that wraps the transfers table, popover, toolbar item with attention dot, Dock progress, the quit confirmation with "Quit When Transfers Finish"); `Sources/PaneUI/` (bottom panel slot in `ContentSplitViewController`; `TransfersTableController`, an `NSTableView` whose visible cells are updated in place); `Tests/AppCoreTests/`.
- **Depends on**: M2-T19, M1-T16.
- **Read first**: `ui.md` sections 1.2 (application delegate adaptor), 3.1 (focus-dependent keys), 2.7, 9 (table of surfaces) and 9.1; ADR 0003 ("Spike result"); `transfers.md` sections 12, 13 and 16; DS 2.5, 12.1 and 12.2; mockup `06-transfers.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_TransferQueueModel'` passes: the model mirrors a scripted event sequence exactly and never changes state without an event; totals are flagged as estimates while `totalsAreEstimates` is true; fetch-to-cache jobs with `showInQueue` false are filtered out; after an engine restart the model is rebuilt from `listJobs`.
  - [ ] One update of the transfers table takes at most 8 ms on the main actor with 5,000 rows, 10 updates per second and the panel at its default height and at twice that height (`CFM_PERF=1 swift test -c release --filter 'Perf_App_TransfersTable'`). Spike S14 measured 5.9 to 7.4 ms with 7 visible rows, so the margin is thin. (Not met. Three runs on 2026-12-30 with little else running: 8 rows median 8.2 to 9.4 ms, p95 10.7 to 11.7 ms; 16 rows median 12.1 to 14.2 ms, p95 16.0 to 17.8 ms. A Mac under heavy load gave lower figures, 3.4 and 5.5 ms median for the version before the last clean-up, probably because the processor runs at a lower clock when only 10 short updates a second keep it busy; that was not examined. So a quieter Mac will not meet the target: the update has to become cheaper, or the target has to change.) No `reloadData` is called for a progress event.
  - [ ] Journey 3: `Unit_App_TransferQueueModel` (above) is the unit-level check. Manual step on the debug bundle with two temporary folders: press ⇧⌘J to show the transfer panel, which F5 does not open, select a file in the left pane and press F5 (Copy to Other Pane), expected: the transfer panel shows one job that reaches "Completed", and the file appears in the right pane without a manual refresh.
  - [ ] Journey 9: `swift test --filter 'Unit_App_QuitGate'` passes with a fake engine: with an active job, `applicationShouldTerminate` is answered "later" and the confirmation model offers Quit When Transfers Finish, Quit Now and Cancel; with no active job the app quits without a question, after `prepareShutdown` is answered or 5 s have passed; Quit When Transfers Finish quits exactly once when the queue becomes idle. Manual step: copy a file large enough to take 30 s to a slow second volume (a USB stick) and press ⌘Q (the speed limit does not count for a local copy, and a copy on one volume is a clone), expected: the "transfers are active" prompt appears and Cancel leaves the transfer running.
  - [x] `swift test --filter 'Unit_App_Eject'` passes with a fake engine and a fake volume list: with an active job on the volume the question is asked first, and Cancel leaves the job and the volume alone; a volume in use gives the alert, and Try Again ejects it once it is free.
  - [ ] Manual check: with a job running, Space on its row pauses and resumes it, ⌫ cancels it, and ⇧⌘J hides the panel and returns focus to the active pane.
- **Note from `M1-T17`**: Eject in the sidebar only calls `VolumeList.eject` and logs a failure. The rest of `local-files.md` section 12 belongs here: the question "Cancel N transfers and eject?" while a job uses the volume, panes and tabs on it going home first, and the alert with Try Again when the volume is in use.
- **Notes from `M2-T13`**: The English texts of the six `VFSError.other` errors in `Sources/TransferEngine/Execution/ExecutionErrors.swift` (domain `TransferEngine`, codes 1 to 6) are not in a String Catalog. Map them by domain and code before a view shows them. The warnings `sourceNotRemoved` and `replacedFileNotRemoved` need entries too.
- **Note from `M2-T17`**: the app Help needs the automatic retries, Retry Failed Items, and that a full disk pauses the job and starts that file from zero.
- **Notes from `M2-T19`**:
  - `listJobs`: ask at launch, after an engine restart and after jobs were removed, never on a timer. The queue reads and decodes every source on its own actor, so a large reply holds up scheduling and events too, for seconds with a job of 100,000 sources. Decide whether the reply leaves out the sources.
  - Order of events: those of a job can arrive before the reply to its `submit`, and those older than a `listJobs` reply after it.
  - `prepareShutdown`: today the app never sends it, so each quit is recorded as unclean. Send it only when the quit can no longer be cancelled: afterwards every job request fails with `other("EngineService", 1)` until the next `hello`, and `EngineClient` sends that only with a new session. It waits for the commands before it and for a journal that is still being opened, so the quit needs a limit of its own.
  - After a halt only `hello` opens the queue again, so the app needs a way to a new session. `journalReplaced` can be followed by `journalUnavailable`.
  - Questions: each `hello` raises every open question again, in all sessions. Replace a question by its item id (also for `M2-T21`).
  - `retryFailed` gives a new item id, so reload `jobItems`. `removeJobs` leaves some jobs out without a word, and no event tells of jobs that the limit or the one-hour setting has removed.
- **Out of scope**: Conflict sheet (`M2-T21`); the terminal tab of the bottom panel (`M7-T06`).
- **Outcome of the notes**: eject, the error and warning texts, the app Help and the notes from `M2-T19` are built. `listJobs` still carries every source (`TransferJob.uses` needs them). Jobs removed by the limit or the one-hour setting leave the panel only with the next `listJobs`.
- **What is left**: the time limit of 8 ms; the manual steps of journeys 3 and 9, of Space, ⌫ and ⇧⌘J, and ⌘Q with no active transfer (quits without a question or visible delay). No task yet: jobs on other partitions of a disk are not counted at eject; Reveal opens the folder without selecting the item.

#### M2-T21: Prompt coordinator and the conflict sheet

- **Goal**: Conflicts raised by the engine appear as a sheet on the right window, one at a time, and the answer flows back with "apply to all".
- **Modules and files**: `Sources/AppCore/Prompts/` (`PromptCoordinator` queueing rules: one sheet per window, arrival order, identical requests share one answer, background requests cancelled after 2 minutes, loss of connection cancels the open prompt; `ConflictModel`); `Sources/AppUI/Sheets/` (conflict sheet and resume sheet); `Tests/AppCoreTests/`.
- **Depends on**: M2-T20, M2-T04, M2-T27.
- **Read first**: `ui.md` sections 8 (queueing, which window, time-outs), 9.2 and 17 (decision 11); `transfers.md` sections 9.1, 9.2 and 9.3; DS 12.3 and 12.4; mockup `06-transfers.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_PromptQueue'` passes with an injected clock: one prompt per window at a time; per-window arrival order; two identical requests are shown once and both receive the answer; a background request ends after 2 minutes, which the engine gets as "cancel"; the end of the task in which the engine asked closes its prompt; on quit every outstanding request is answered "cancel".
  - [x] `swift test --filter 'Unit_App_ConflictModel'` passes: a conflict goes to the window that submitted the job, or the frontmost main window if that one is closed; with no window open the attention state is set and the sheet appears when a window opens.
  - [ ] Journey 4: `Unit_App_ConflictModel` (above) is the unit-level check. Manual step, directly after the manual step of journey 3 in `M2-T20`: copy the same file again, expected: the conflict sheet appears and names the file; choose Skip, expected: the job completes with one skipped item and the target file's modification date is unchanged (`stat` before and after).
- **Note from `M2-T27`**: one item can ask twice, about partial data and about what has the final name. `Conflict.canResume` says whether the Resume button is enabled; if the server refuses to go on after that answer, the question comes back without Resume.
- **Note from `M2-T15`**: the warnings `sameFile`, `dateUnclear` and `symlinkSkipped` and the refusals `replacedHoldsSource` and `replacedIsInUse` need user-visible text. The app's Help gets a page on Replace, Keep Both, Merge, Replace Folder and "Apply to all".
- **Note from `M2-T20`**: a "Needs decision" row has no action yet; add "Resolve…". The texts for `TransferEngine` codes 7 and 8 and for `sameFile`, `dateUnclear`, `symlinkSkipped` and `attributesDropped` exist in `PaneUI/Transfers/TransferTexts.swift`. Replace a question by its item id; `TransferJob.question` can be out of date after one of several is answered. The app Help says that the question cannot be answered yet.
- **Out of scope**: Credential and trust sheets (`M3-T11`), which reuse this queue.
- **What is left**: The manual step of journey 4, and at the screen: ⌘Q and Quit When Transfers Finish with the sheet open, a question for a window behind another one, Return and Esc, the sheet while the app is not active, the button row of the folder sheet, VoiceOver and Reduce Motion. No task yet: Compare… (DS 12.3), the "Resolve…" line in the toolbar popover (mockup 06) and a system notification for a question while no window is open. Credential and host-key sheets came with `M3-T11`; the certificate sheet came with `M5-T10`.

#### M2-T22: File commands: copy, move, trash, delete, rename, new folder, new file, duplicate

- **Goal**: The file-changing commands of the File and Edit menus work on local folders by submitting jobs, including inline rename and the context menu.
- **Modules and files**: `Sources/AppCore/Commands/` (job builders for Copy to Other Pane, Move to Other Pane, Move to Trash or Delete with the "cannot be trashed, delete immediately?" follow-up, Rename, New Folder, New File, Duplicate; command state from capabilities; refresh of panes after a job that touched their folder); `Sources/PaneUI/` (inline rename editor, context menu, row spinner accessory); `Tests/AppCoreTests/`.
- **Depends on**: M2-T21, M2-T28.
- **Read first**: `ui.md` sections 1.5, 2.5 (inline rename), 3.1 and 4.4 (operation and validity rules); `transfers.md` section 2.1; `local-files.md` sections 5.5, 5.6 and 5.7; `architecture.md` sections 4.4 and 7.2; DS 8.2 and 9.1 (context menu); `design/open-questions.md` ("Smaller items").
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_FileCommands'` passes against a fake engine client: each command submits exactly one `JobSpec` with the expected operation, sources, destination and conflict policy; rename rejects an empty name, a name with `/` or NUL and a name that exists (compared with `Capabilities.caseSensitive`) before submitting; local delete submits `trash` without confirmation; a remote-capable (non-trash) file system gets `delete` after confirmation; the commands are disabled with a reason on a read-only file system.
  - [ ] Journey 5: `Unit_App_FileCommands` (above) is the unit-level check. Manual step on the debug bundle: select a file, press ↩, type a new name and press ↩, expected: the row shows the new name and `ls` in Terminal agrees; press ⌘⌫, expected: the row disappears and the file is in the Trash (visible in Finder's Trash).
  - [ ] Manual check: New Folder (⇧⌘N) creates "untitled folder" and starts inline rename; New File (⌃⌘N) creates an empty file; Duplicate (⌘D) creates "name 2"; the context menu (⌃↩) lists the same commands in the order of DS 9.1.
  - [x] After each job the affected pane shows the new state without a manual reload (asserted in the unit suite through the refresh trigger).
- **Note from `M2-T20`**: Copy to Other Pane (F5) exists for two local folders: one `copy` job with policy `ask`, submitted from `WindowModel`. It lacks servers, the other file commands, undo and an alert when `submit` fails (it is only logged). The panel has its own banner when the engine cannot be started; the alert is needed for F5 as well. Done in `M2-T22` for the file commands between local folders; servers came with `M4-T15` and undo is `M2-T24`.
- **What is left**: The manual steps, and at the screen: Return and Esc in the delete confirmation, a real right click, Control-click and VoiceOver's show-menu action, an input method in the rename editor, light and dark, Reduce Motion, the second line of a long name under the editor in icon view. Move to Other Pane between two volumes is refused with an alert (`M4-T10`). Copy and Move to Other Pane work between local folders only; the other commands follow `Capabilities` alone and have been tested for servers only with a fake engine. An item that goes before its folder is listed again stays remembered until the tab navigates, so that New Folder can skip a number. On HFS+ the selection does not follow an accented name. `Perf_App_PaneLoad` fails its two expectations about cell contents in a debug build, with and without this task.
- **Out of scope**: Batch rename (`M4-T06`, `M4-T07`); attribute changes from the inspector (`M4-T10`); undo (`M2-T24`).

#### M2-T23: Drag and drop and the pasteboard for local items

- **Goal**: Files can be dragged between panes, windows, the sidebar and other apps, and copied, cut and pasted; every drop or paste becomes exactly one job.
- **Modules and files**: `Sources/PaneUI/DragAndDrop/` (pasteboard writers with the private `org.crusell.cleanerfiles.location` type and `public.file-url`, drop targets on rows, background, tabs and path bar crumbs, operation selection with ⌥ and ⌘, ⌃⌥ for a symbolic link, spring-loading, `NSFilePromiseReceiver` called synchronously inside `performDragOperation`, staging folder `Drops/<UUID>/`); `Sources/AppCore/Pasteboard/` (Copy, Cut with `changeCount`, Paste, Move Item Here, Copy Path); `Sources/AppUI/Sidebar/` (drops on favourites); `Tests/AppCoreTests/`, `Tests/PaneUITests/`.
- **Depends on**: M2-T22.
- **Read first**: `ui.md` sections 4.1, 4.3, 4.4, 4.5, 4.6, 14 (D9) and 17 (decisions 7, 8); DS 8.3; `testing.md` section 16 (drag and drop row).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_DropToJob'` passes: move when source and target are on the same volume, copy otherwise; ⌥ forces copy and ⌘ forces move; ⌃⌥ between local locations submits `createSymlink`; a target is refused when read-only, not connected, or one of the dragged items or inside one; each accepted drop yields exactly one `JobSpec`.
  - [x] `swift test --filter 'Unit_App_Pasteboard'` passes: Cut followed by any other pasteboard change pastes as copy; Paste is disabled for text or image content; Move Item Here always moves.
  - [x] `swift test --filter 'Unit_App_PromiseStaging'` passes: promised files are received into the staging folder and one move job is submitted when every receiver has reported; a staging folder whose job never started is removed at launch.
  - [ ] Manual checks from `testing.md` section 16: drag between panes (move within a volume, copy across volumes), drag to and from Finder, drop on a folder row after spring-loading, drop a promised file from Mail or Photos into a pane.
- **Note from `M2-T20`**: the empty text of the transfers panel names F5 and dragging (DS 12.2). Done.
- **What is left**:
  - The manual checks above, and at the screen: the drag image and its count, the drop highlights in light and dark, scrolling at the edges of the list and the icons during a drag, a modifier key pressed while the pointer rests, ⌘-drag from several selected icons, Esc during a drag, and VoiceOver on cut items.
  - The sidebar has been tested with plain values only. To check at the screen: that a favourite answers and highlights while a drag hovers, that it springs open, and that reordering favourites, adding a folder between them and dropping on one work side by side.
  - A forced move (⌘, Cut and Paste, Move Item Here) between two volumes is refused with the alert of Move to Other Pane.
  - Promised files: a receiver that reports fewer files than it has named, or never, gives no job and no alert, and the next launch deletes its staging folder. There is no time limit, because a download by the other app can take long. Files whose job the engine refuses are deleted with the folder. Files whose job failed, or whose reply was lost, stay in `Drops` for good, and nothing tells the user where they are. No task owns this yet.
  - A paste in which one of the items is in the folder already uses "keep both" for the whole job, because a drop or paste is one job with one conflict policy. This can happen only with items from several folders.
  - The setting that turns spring-loading off or changes its delay (ui.md section 4.5) does not exist yet.
  - Every location inside an archive counts as not connected (`MainWindow`), so archive members cannot be dragged or pasted until `M7-T05`.
- **Out of scope**: Dragging remote entries out with `NSFilePromiseProvider` (`M3-T24`).

#### M2-T24: Undo

- **Goal**: Local move, local rename and Move to Trash can be undone and redone from the Edit menu.
- **Modules and files**: `Sources/AppCore/Undo/` (one `UndoManager` per main window with 20 levels, registration when an undoable job completes, reverse `JobSpec` construction with origin `.undo`, disabling when the reverse is no longer possible); `Tests/AppCoreTests/`.
- **Depends on**: M2-T22.
- **Read first**: `transfers.md` sections 17, 20.4 and 24 (decision 19); `ui.md` section 1.5 (Undo paragraph); `local-files.md` section 5.6 (Put Back note).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Undo'` passes against a fake engine: after a completed local move, rename or trash, Undo submits the reverse job built from `resultPath`; Redo re-submits the original; copies, permanent deletes and jobs with a remote end register nothing; the stack holds 20 levels and is cleared when its window closes.
  - [x] `swift test --filter 'LocalDisk_Transfer_UndoTrash'` passes: trash a file, undo, and the file is back at its original path with identical content; when the original folder no longer exists, Undo is disabled with a reason.
  - [ ] Manual check: Edit, Undo shows the action name (for example "Undo Move of 3 Items").
- **Notes from `M2-T13`**: (1) `previousAttributes` cannot hold `locked` and `tags`, because `Entry` does not have them, so a change of these cannot be undone yet. (2) `InMemoryFileSystem.setAttributes` follows links and `LocalFS` does not; check C29 does not test links.
- **What was done with them**: Nothing, as both are about undoing a change of attributes, which is not in the goal. New folder, new file, new symbolic link and attribute change (`transfers.md` section 17) still leave no step; whoever adds them meets both notes.
- **Note for later tasks**: A job can be undone only if its `submit` names the window. `UndoNeeds` and `areOnOneVolume` in `LocalFS` both look up the volume of a path; they can share it when `M4-T10` lifts the limit to one volume.
- **Out of scope**: Undo for batch rename (`M4-T06`) and for anything remote (deferred).

#### M2-T25: Prepared transfers

- **Goal**: The user collects copies and moves to several folders, reviews them and starts them all with Go.
- **Modules and files**: `Sources/AppCore/Transfers/` (`PreparedTransfersModel`, job building at Go); `Sources/AppCore/Commands/` (Prepare Copy to Other Pane, Prepare Move to Other Pane, Start Prepared Transfers); `Sources/ConnectionStore/` (`transfer-lists.json`); `Sources/AppUI/Transfers/` and `Sources/PaneUI/` (Prepared section, count in the popover); `Tests/AppCoreTests/`, `Tests/ConnectionStoreTests/`; the app's Help.
- **Depends on**: M2-T20, M2-T22, M3-T09.
- **Read first**: `transfers.md` sections 2.1, 5.1 and 9.1; `ui.md` sections 3.1 and 9.1; DS 12.2; `architecture.md` section 8.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_PreparedTransfers'` passes against a fake engine: preparing submits nothing; entries for three folders and both operations become exactly one `JobSpec` per operation and folder at Go, with the chosen conflict policy; the same entry twice is kept once; an entry with a missing source or a deleted connection stays with its reason while the others start; an entry whose `submit` fails stays; pressing Go twice submits each job once.
  - [x] `swift test --filter 'Unit_App_TransferListStore'` passes: prepared entries are back after a restart, and a damaged file is set aside and reported instead of overwritten.
  - [ ] Manual step on the debug bundle: press ⇧F5 for files to two different folders, expected: nothing is copied and the Prepared section shows two groups; quit and reopen, expected: they are still there; press Go, expected: both jobs complete and the section disappears.
- **Note for later tasks**: `Prepare Copy` and `Prepare Move` are available between two local folders only, like F5 and F6; the model and the file take any `Location`. "Change Destination…" opens the panel of macOS and so offers local folders only. Servers came with the first part of `M4-T15`, also for F5 and F6. A build of `M2-T25` that saves `transfer-lists.json` drops the lists of `M2-T26`, as both write version 1; that matters only if one was released.
- **Out of scope**: Saved lists (`M2-T26`); dragging onto the Prepared section.

#### M2-T26: Saved transfer lists

- **Goal**: The user saves the prepared transfers under a name and opens them again later to send the same files.
- **Modules and files**: `Sources/AppCore/Transfers/`, `Sources/ConnectionStore/` (`transfer-lists.json`), `Sources/AppUI/Transfers/` (Lists menu, Manage Lists sheet), the Server menu; `Tests/AppCoreTests/`; the app's Help.
- **Depends on**: M2-T25.
- **Read first**: `transfers.md` section 5.1; DS 12.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_TransferLists'` passes: a saved list returns its entries and conflict policy after a restart; opening it twice adds each entry once; opening it leaves the list unchanged; saving is refused with a reason while a move is prepared; saving under an existing name asks first; rename and delete work.
  - [ ] Manual step on the debug bundle: save a list with "Replace", start it, change a source file, open the list again and press Go, expected: the destination has the changed file and no question is asked. Look also at the questions before a list is replaced and before one is deleted, and choose Manage Lists while an eject alert is open, expected: the sheet comes when the alert has closed. With a file selected in the pane, press ⌘⌫ in the field of Save as List and in a password sheet, expected: only the text changes.
- **Out of scope**: iCloud sync of lists; starting lists at a set time.

#### M2-T27: `TransferEngine`: resume as a choice

- **Goal**: The user decides about partial data where the documents say so, instead of the engine always resuming or starting over.
- **Modules and files**: `Sources/TransferEngine/Conflicts/`, `Sources/TransferEngine/Execution/Resume.swift`; `Tests/TransferEngineTests/`.
- **Depends on**: M2-T15.
- **Read first**: `transfers.md` sections 7.2, 9.1 and 9.2; DS 12.4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_ConflictsResume'` passes: with "Resume interrupted transfers automatically" off, an interrupted item raises `partialExists` and keeps its partial data until the answer; Resume continues at its end and Start Over begins at zero; under the policy `ask` a changed source raises the same conflict, for which `resume` is refused; the policy `resume` continues an existing smaller file and asks otherwise; a foreign partial file can be resumed only under check 3 and if it is newer than the source.
  - [x] The conflict carries whether Resume is possible, so that the sheet of `M2-T21` can disable the button.
- **Done differently, or narrower than the text above**: (1) With the setting off, an item that the queue itself stopped goes on without a question, after a pause or when an interactive transfer took its slot (`transfers.md` section 7.2). (2) A move is never offered Resume for a partial file of somebody else, and never goes on under the policy `resume`. (3) Resume is not offered for a foreign partial file that others can read who could not read a new one, nor for the parts of a foreign upload. (4) The policy `resume` asks for a file that another item of the same job can have written, and in a job from the journal always, except for an item that knows it was writing there. (5) The new step `continuing` in the journal.
- **Not tested**: a real server, and a conflict in the journal of an earlier version.
- **Note from `M2-T18`**: an item whose partial data is in doubt after a crash (`distrustsPartialData`) is never offered Resume and does not go on under the policy `resume`: it asks.
- **Out of scope**: The resume sheet (`M2-T21`).

#### M2-T28: Stored spelling of a name in `LocalFS.stat`

- **Goal**: On a volume that ignores case, `stat` of a local path returns the stored spelling of the name, so that Replace gives the result the incoming spelling and the conflict sheet shows the existing one.
- **Modules and files**: `Sources/LocalFS/`; `Tests/LocalFSTests/`.
- **Depends on**: M1-T08, M2-T15.
- **Read first**: `transfers.md` section 9.5; `architecture.md` section 4.3; section 9 of this file, gap 23.
- **Acceptance criteria**:
  - [x] A `LocalDisk_Local_` test on a volume that ignores case: `stat` of `readme.md` where `README.md` is stored returns `README.md`; with two hard links to one file, each path returns its own name (the system's name attribute can name the other link).
  - [x] A `LocalDisk_` test: Replace of `README.md` by `Readme.md` leaves `Readme.md`.
- **Out of scope**: Normalisation forms of remote backends.

#### M2-T29: "Open in CleanerFiles" in Finder's context menu

- **Goal**: A right click on a folder in Finder offers "Open in CleanerFiles", without an extension (wish of the product owner, 2027-01-01).
- **Modules and files**: `scripts/Info.plist` (an `NSServices` entry for files and folders); `Sources/AppCore/Launch/` and `Sources/AppUI/` (the service provider, `Command.go` in the active pane of the frontmost main window, or a new window); `Tests/AppCoreTests/`, `Tests/ScriptsTests/`; the app's Help.
- **Depends on**: M1-T16, M2-T22.
- **Read first**: `ui.md` sections 12 and 15 (S7); ADR 0015; `security.md` section 4.3.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_OpenFromFinder'` passes: a folder opens in the active pane, or in a new window when none exists; a file opens the folder that contains it; of several items the first folder opens and the others are ignored; a path that is not absolute, is gone or is no file URL changes nothing.
  - [x] `swift test --filter 'Unit_Security_InfoPlists|Unit_App_ServicesEntry'` passes: the entry takes files only, returns nothing and has its title in the base language, and the app has the method that it names.
  - [ ] Manual check on the bundle: right-click a folder in Finder, choose "Open in CleanerFiles", expected: the app comes forward with that folder; the same with the app not running.
- **Out of scope**: The Finder Sync extension (`M8-T07`), which adds the toolbar item and a click on a window's background. Once it ships, decide whether this entry stays, so that the menu does not show the command twice.

## Milestone 3: SSH and SFTP

**Goal.** Add the first remote protocol end to end: the test server stack, `SSHTransport` over system OpenSSH with `cfm-askpass`, credential and host-key prompts through `Credentials` and the prompt sheets, the SFTP codec and `SFTPBackend`, the connection pool with keep-alive and reconnection, `ConnectionStore` with the connection manager and editor, quick connect, the fault tier, resume, remote Quick Look, file promises and remote-to-remote transfers. SMB shares are here too, although macOS does the protocol work, because they need the connection editor and quick connect and nothing from later milestones.

**Exit criteria.**

- [ ] `scripts/test-servers up` then `swift test --filter 'Integration_(SSH|SFTP|Transfer)_'` passes, including `Integration_SFTP_Conformance` against `sshd-main`, `sshd-chroot` and `sftpgo`.
- [ ] `scripts/test-fault` passes every `Fault_SFTP_` and `Fault_Transfer_` suite.
- [ ] `swift test --filter 'Unit_(SSH|SFTP)_|Unit_Security_AskpassSocket'` passes on macOS and on Linux.
- [ ] `swift test --filter 'Unit_App_(CredentialPrompts|TrustPrompts|PaneState)'` passes, and after `scripts/test-servers up --native` the manual steps for journeys 6, 7 and 10 in `M3-T11`, `M3-T20` and `M3-T21` pass on the debug bundle. (All ten journeys become XCUITests in `M8-T09`.)
- [ ] The manual checks of `M3-T27` pass: an SMB share opens from a saved connection and from `smb://`, and is ejected.

#### M3-T01: Test server stack: compose file, PKI, SSH servers, toxiproxy and `scripts/test-servers`

- **Goal**: One command starts the SSH part of the test stack behind toxiproxy and writes the endpoint file that tests discover.
- **Modules and files**: `Tests/Servers/compose.yaml`, `toxiproxy.json`, `images/pki/`, `images/sshd/` (configurations `main`, `totp`, `chroot`, `bastion`, `bastion-noforward`, `inner`, `altkey`), `config/sftpgo/`, `seed/` (with a file and a directory outside the seed tree that the test user may not access, for C35); `scripts/test-servers` (subcommands `up`, `down`, `status`, `reset`; `up --profile nightly` accepted but with no nightly service yet). The server set-up of `M0-S1` is in `spikes/S01-ssh-askpass/` and is moved here.
- **Depends on**: M1-T07, M0-S1, M0-S8.
- **Read first**: `testing.md` sections 3.4, 6 (SSH family table and "Other keys"), 7 and 17; ADR 0014.
- **Acceptance criteria**:
  - [x] `scripts/test-servers up` returns within 60 s with cached images and `scripts/test-servers status` lists `sshd-main`, `sshd-totp`, `sshd-chroot`, `sshd-bastion`, `sshd-bastion-noforward`, `ssh-swap` and `sftpgo` as healthy with the ports of `testing.md` section 6.
  - [x] `Tests/Servers/.env.generated` contains `CFM_TEST_SSH_MAIN`, `_TOTP`, `_CHROOT`, `_BASTION`, `_BASTION_NOFWD`, `_SWAP`, `_SFTPGO`, `CFM_TEST_TOXIPROXY`, `CFM_TEST_RUNTIME=compose`, `CFM_TEST_USER`, `CFM_TEST_PASSWORD`, `CFM_TEST_TOTP_SECRET`, `CFM_TEST_KEY_DIR` and `CFM_TEST_PKI_DIR`.
  - [x] `ssh -F /dev/null -p 2201 -o UserKnownHostsFile=/dev/null -o StrictHostKeyChecking=no -o IdentitiesOnly=yes -o IdentityAgent=none -i "$CFM_TEST_KEY_DIR/id_ed25519" "$CFM_TEST_USER"@127.0.0.1 ls seed` lists the seed tree; the same through port 2209 works against SFTPGo with `sftp`. (The seed tree is in `seed`, not in the login directory itself, because C35 and the full file system need places beside it.)
  - [x] `scripts/test-servers reset` restores the seed tree and clears all toxics; `scripts/test-servers down` removes every container and `.env.generated`.
  - [x] Every upstream image in `compose.yaml` is pinned by tag and digest (`grep -c '@sha256:' Tests/Servers/compose.yaml` equals the number of upstream images).
- **Note**: a container that stores files of 1 GiB needs more than 512 MB of memory (S8). The notes on `httpd` are in `M6-T02`.
- **Out of scope**: FTP, S3 and WebDAV services (`M5-T07`, `M6-T02`); `sshd-nosftp` and `dropbear` (`M7-T08`); the `record` and `hosts` subcommands (`M5-T07`, `M6-T02`).

#### M3-T02: Native smoke servers, toxiproxy client and `scripts/test-fault`

- **Goal**: The macOS smoke tier runs without containers, and fault tests can drive toxiproxy and the compose stack from Swift.
- **Modules and files**: `scripts/test-servers` (`up --native`), `Tests/Servers/native/` (`sftpgo.json`, `sshd_config`, `toxiproxy.json`, `versions.txt` with pinned versions and SHA-256); `Sources/TestSupport/` (toxiproxy HTTP client, compose helper for pause, unpause, restart and exec, the fault-tier reset in the scoping trait, injected short time-outs); `scripts/test-fault`. The fault-tier reset must remove netem rules itself (`tc qdisc del`): `scripts/test-servers reset` leaves them.
- **Depends on**: M3-T01.
- **Read first**: `testing.md` sections 7 (`up --native` row), 8.1, 17 and 18.
- **Acceptance criteria**:
  - [ ] `scripts/test-servers up --native` starts SFTPGo, toxiproxy and a private `sshd` on port 2201 from binaries whose SHA-256 matches `versions.txt`, and writes `.env.generated` with `CFM_TEST_RUNTIME=native` and only the keys those servers provide.
  - [x] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_SSH_Harness'` passes against the compose stack: add and remove each toxic type on the `sshd-main` proxy and observe its effect on a plain TCP connection; `pause` and `unpause` a service; the scoping trait leaves no toxic behind.
  - [x] `scripts/test-fault` runs the `Fault_` filter, reruns failed tests once, and prints "flaky" for a test that passed on the second attempt (checked with a deliberately flaky sample test that is deleted afterwards).
  - [x] If `--no-parallel` does not serialise Swift Testing suites, all `Fault_` suites are nested under one `.serialized` parent and `testing.md` section 8.1 is updated.
- **Note**: the product owner agreed to the download on 2027-01-01. SFTPGo is 2.7.6, the newest release with a file for macOS. Criterion 1 passed with a copy of the files on other ports, because the containers held the real ones; it is open until `up --native` has run unchanged. `--no-parallel` serialises the suites, so no common `.serialized` parent is needed.
- **Out of scope**: Protocol fault suites (`M3-T22` and the fault tasks of later milestones).

#### M3-T03: `SSHTransport`: argument construction and `ssh_config` host discovery

- **Goal**: The argument list and environment for every `ssh` invocation are built by one validated function, and host aliases can be listed for the connection editor.
- **Modules and files**: `Sources/SSHTransport/Arguments/` (ControlMaster, channel and terminal invocations; the generated `-F` file with the forced options first, `ControlMaster no` and `ControlPath none` included, then the user's config and the system-wide file; `ProxyCommand=/usr/bin/false` for every mux client; forced options; authentication options; jump host; validation that no element derived from user input begins with `-`; ControlPath naming and the 86-byte limit; the constructed environment), `Sources/SSHTransport/Config/` (alias discovery from `~/.ssh/config` with `Include`, without wildcards); `Tests/SSHTransportTests/`.
- **Depends on**: M1-T04, M0-S1.
- **Read first**: `protocols.md` sections 3.1, 3.2, 3.4, 3.7 and 14 (decisions 1, 2); `security.md` sections 4.5, 5.6 (environment), 6.1 and 8; ADR 0005 (including "Spike result"); `testing.md` section 15 (row `Unit_SSH_Arguments`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SSH_Arguments'` passes: for a host, user, port, jump host, identity path or remote path that starts with `-`, contains spaces, `%` tokens, quotes, a newline or `ProxyCommand=`, either the specification is rejected with `nameInvalid` or the value appears as one element: after `--`, as the value of an explicit `-o Key=value`, or as the argument of `-l`, `-p` or `-J`.
  - [x] The same suite compares the ControlMaster invocation, the SFTP channel invocation and the terminal invocation (with `BatchMode=yes` and `StrictHostKeyChecking=yes`) with the templates of `protocols.md` section 3.2 for each authentication choice of section 3.4, and `ssh -G` with the generated file shows every forced option winning over a conflicting user config, for the target and for a jump host.
  - [x] The environment contains exactly the variables of `security.md` section 5.6 and nothing inherited.
  - [x] `swift test --filter 'Unit_SSH_ConfigHosts'` passes on fixture config files: aliases from the main file and from included files are returned; patterns with `*` or `?` and negations are left out.
- **Note**: `M3-T06` changed the ControlMaster to the template of `protocols.md` section 3.2; `controlMaster(_:)` and `resolve(_:)` take the channel, `sftp` or `cat`.
- **Out of scope**: Spawning processes (`M3-T06`); the askpass server (`M3-T04`).

#### M3-T04: Runtime sockets, the askpass server and `cfm-askpass`

- **Goal**: `ssh` prompts reach the engine through a per-attempt Unix socket that accepts only our askpass tool with the right token.
- **Modules and files**: `Sources/SSHTransport/Askpass/` (listening socket in the runtime directory with mode 0600, 32-byte hex token, constant-time comparison, peer code-signature check through the audit token on macOS, wire format of token, hint and prompt, reply or refusal); `Sources/cfm-askpass/main.swift` (reads the two `CFM_` variables, the prompt argument and `SSH_ASKPASS_PROMPT`; prints the answer and exits 0, or exits 1); `Tests/SSHTransportTests/`.
- **Depends on**: M3-T03, M2-T02.
- **Read first**: `security.md` sections 5.6 and 4.3; `architecture.md` sections 7.3 and 8 (runtime sockets); `protocols.md` section 3.2; `testing.md` section 15 (row `Unit_Security_AskpassSocket`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Security_AskpassSocket'` passes: a prompt with a wrong or missing token is refused; the socket file has mode `0600`; the socket path is at most 104 bytes; a token is valid for one connection attempt only; the handler receives prompt and hint unchanged, including non-UTF-8 bytes.
  - [x] A test in the `XPC` plan (`XPC_Engine_AskpassPeer`) shows that a process that is not the bundled `cfm-askpass` is rejected even with a valid token. (Skipped on an ad hoc bundle, like `XPC_Engine_PeerRequirement`.)
  - [x] `cfm-askpass` run by hand with no `CFM_` variables exits 1 and prints nothing to standard output.
  - [x] The secret written to the socket is taken from a `Secret` and the engine's copy is released immediately afterwards (test hook on `Secret`).
- **Out of scope**: Deciding what to answer (`M3-T05`, `M3-T11`).

#### M3-T05: `SSHTransport`: prompt classification

- **Goal**: Every prompt from `ssh` is classified exactly, so that a stored secret can only ever answer the prompt it belongs to.
- **Modules and files**: `Sources/SSHTransport/Askpass/PromptClassifier.swift` (anchored patterns built from the engine's own user, host and key path values; classes password, key passphrase, one-time code, host-key confirmation with fingerprint extraction, security-key PIN, notice, unknown; the resolved host from `ssh -G`); `Sources/TestSupport/Fixtures/askpass/prompts.tsv` (moved from `spikes/S01-ssh-askpass/`); `Tests/SSHTransportTests/`.
- **Depends on**: M3-T04.
- **Read first**: `security.md` sections 5.5, 5.7 and 6.2; `protocols.md` section 3.3; `testing.md` section 5 (row `Unit_SSH_AskpassClassifier`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SSH_AskpassClassifier'` passes: every row of `Fixtures/askpass/prompts.tsv` is classified as its expected class, one parameterised test per row.
  - [x] Hostile variants are classified as unknown: a keyboard-interactive prompt whose text imitates the password prompt for another host; a password-style prompt that is not the first prompt of an attempt; a prompt for a jump host; text with trailing content after the anchored form; a password prompt while a jump host has the same `user@host` as the target.
  - [x] The host-key question is recognised by its text, because it carries no hint, and the short question after a wrong fingerprint is answered with `no`.
  - [x] Only the classes marked "Yes" in the table of `security.md` section 5.7 report `mayAnswerFromKeychain`; hint `none` is always a notice.
- **Out of scope**: The UI for prompts (`M3-T11`).

#### M3-T06: `SSHTransport`: ControlMaster supervision and channels

- **Goal**: The engine can open an authenticated ControlMaster for a `ConnectionSpec`, open subsystem and exec channels over it as child processes, map failures, and shut everything down within 1 s.
- **Modules and files**: `Sources/SSHTransport/` (the new ControlMaster template, see the note in `M3-T03`; `SSHChannelProvider` and `SSHChannel` as in `protocols.md` section 3.1, the subprocess provider on `posix_spawn` as in section 3.2, the master's idle channel, the kill path for exec channels, readiness polling and `-O check`, standard-error capture and the error table, `SIGTERM` then `SIGKILL` after 500 ms to the process group, `connectionNotice` for notices, loss detection); `Tests/SSHTransportTests/` (`Integration_SSH_Auth`; the spike `M0-S1` left scripts, not a suite; `Unit_SSH_ChildProcess`, `Integration_SSH_MasterLifetime`).
- **Depends on**: M3-T05, M3-T01.
- **Read first**: `protocols.md` sections 2.3, 2.4, 3.2, 3.3, 3.5 and 3.6; `architecture.md` sections 6 and 9; ADR 0005 (including "Spike result", S1 and S8).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SSH_Arguments'` passes with the new ControlMaster template for both channels, `sftp` and `cat`.
  - [x] `swift test --filter 'Unit_SSH_ChildProcess'` passes on macOS and Linux: the end of a child is reported while another child that has closed all its descriptors still runs; `SIGTERM` ends a child that does not handle it; a child inherits no descriptor above 2.
  - [x] `swift test --filter 'Integration_SSH_Auth'` passes against `sshd-main` with a scripted prompt handler: password; ed25519, ECDSA and RSA keys; the same keys with a passphrase; a wrong password gives `authenticationFailed`; an unreachable port gives `connectionRefused`; an unknown name gives `hostNotFound`.
  - [x] The same suite opens the `sftp` subsystem and an exec channel, exchanges 1 GiB over the exec channel (`cat`) with matching SHA-256, and reads the remote exit status.
  - [x] Cancelling during connect, during authentication and during a read terminates the `ssh` children within 1 s (`kill -0` fails), and no child remains after `disconnect` or after the test process exits, a jump host's `ssh` included. Closing an exec channel whose remote command ignores end of input (`sleep 60`) ends its `ssh` within 1 s.
  - [x] (Linux: Ubuntu 26.04 in Docker Desktop's machine) `swift test --filter 'Integration_SSH_MasterLifetime'` passes on macOS and Linux: after `SIGKILL` of a process that holds a connection with an open SFTP channel, no `ssh` is left within 1 s, a jump host's included. With an exec channel that runs `sleep 60` the master stays, and the next start ends it with `ssh -O exit`.
  - [x] `swift test --filter 'Unit_SSH_ErrorMapping'` passes: each row of the table in `protocols.md` section 3.6 maps from recorded standard-error text and exit status to its `VFSError`.
  - [x] The askpass server answers only a peer in the process group of the `ssh` that this connection attempt started. A test runs the bundled `cfm-askpass` from outside that group with the right token and socket, and it is refused; the askpass of a jump host's `ssh` is answered.
- **Note from `M3-T04`**: Another program of the same user can read the token from the environment of a waiting `cfm-askpass` and run our signed `cfm-askpass` itself (`security.md` section 4.3). The peer check of `M3-T04` does not stop that; the check of the process group above does. `ssh` must be the leader of a session of its own, because a process can join a group of its own session only.
- **Notes from `M3-T04` for this task**: Call `AskpassServer.close()` on every way out, also after an error, because an open question keeps the server alive. For a notice (hint `none`) the handler waits until it is cancelled, because an answer or nil ends `cfm-askpass`. `AskpassPeerCheck.none` is only for a build with `CFM_ADHOC_PEERS`.
- **Notes from `M3-T05`**: Make one `PromptClassifier` per attempt and give it the prompts one at a time, in order. Resolve the target and every jump host with `ssh -G` first; a jump host left out means that no password comes from the Keychain.
- **Left for later tasks**: the engine calls `SSHStaleMasters.end(in:)` for the runtime directory of an earlier run before it removes it, and `SSHLink` chooses the peer check (both done in `M3-T10`). Eight error texts are from memory, not recorded. No task owns the sentence of `protocols.md` section 3.4 that the engine tries the agent's socket first and reports that it is unreachable.
- **Out of scope**: Host-key decisions (`M3-T07`); pooling (`M3-T10`).

#### M3-T07: Host-key trust: known-hosts files, first contact and changed keys

- **Goal**: Unknown and changed host keys are detected and raised as `confirmHostKey`, and the app-owned known-hosts file is managed by the engine.
- **Modules and files**: `Sources/SSHTransport/KnownHosts/` (app-owned file with mode 0600 and its `known_hosts.meta.json` sidecar, the single editing actor, answering `ssh` with the displayed fingerprint, "Connect Once" through a scratch file, changed-key detection and the rule for keys found in `~/.ssh/known_hosts`, Forget); `Sources/EngineService/` and `Sources/EngineProtocol/` (the handlers of the requests `listKnownHosts` and `forgetKnownHost(entry)` of `architecture.md` section 5, with the reply fields of `security.md` section 6.3); `Sources/TestSupport/` (`ComposeStack`: reading the log of a service; `Toxiproxy`: switching the upstream of a proxy); `Tests/SSHTransportTests/`.
- **Depends on**: M3-T06, M2-T04.
- **Read first**: `security.md` sections 6.1, 6.2, 6.3 and 19 (decisions 1 to 4); ADR 0017; `architecture.md` section 8; `testing.md` section 8.2 (F14).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_SSH_HostKey'` passes: first contact raises `confirmHostKey` with state "unknown" and the SHA-256 fingerprint; "trust" appends the key to the app-owned file and connects; "connect once" connects and leaves the file unchanged; "cancel" gives `hostKeyRejected` and no authentication attempt reaches the server (checked in the `sshd` log through the compose helper).
  - [x] Through the `ssh-swap` proxy, a second connection after the upstream is switched raises `confirmHostKey` with state "changed"; refusal gives `hostKeyRejected`; replacing the key works only for a key in the app-owned file.
  - [x] `swift test --filter 'Unit_SSH_KnownHosts'` passes: the file is created with mode 0600 in a 0700 directory; concurrent edits are serialised; Forget removes entries from the app-owned file only; `~/.ssh/known_hosts` is never written; `listKnownHosts` returns host, key type, SHA-256 fingerprint and trust date for each entry of the app-owned file and nothing from `~/.ssh/known_hosts`.
  - [x] Decided and tested here (was open since spike S1): whether `GlobalKnownHostsFile`, `KnownHostsCommand` and `VerifyHostKeyDNS` are forced. All are. `security.md` section 6.1 and ADR 0017 are updated with the answer.
  - [x] A known-hosts file that cannot be written gives a notice that the key was not saved; ssh itself connects and only prints a warning.
  - [x] A failed integration or fault test attaches the toxiproxy state and the last 200 lines of the server's log (`testing.md` section 17).
- **Still open**: nothing has been built or run on Linux; its `ssh` can print the changed-key text in another form. Before a release, check that the `ssh` of macOS 27.0 knows `NoHostAuthenticationForProxyCommand`: with an option that it does not know it refuses the whole file. A chain of jump hosts still has `ConnectTimeout 20` in the middle.
- **Out of scope**: The sheets (`M3-T11`); the "Manage Known Hosts" table (`M4-T12`).

#### M3-T08: `Credentials`: Keychain wrapper with endpoint binding

- **Goal**: The app stores and retrieves connection secrets in the data protection keychain, bound to their endpoint, with the documented lifecycle.
- **Modules and files**: `Sources/Credentials/` (generic password items with the attributes of `security.md` section 5.2, the binding of section 5.3, add, read, update, delete, the launch sweep of orphaned local items, a protocol seam with an in-memory implementation for tests); `Tests/CredentialsTests/`.
- **Depends on**: M1-T03. The keychain access group is `W6GD3S4634.org.crusell.cleanerfiles` (`architecture.md` section 1.1). It works only in a bundle signed with a provisioning profile (`M8-T10`); under `swift test` the tests use the in-memory seam only, and a keychain call in the app is expected to end in `CredentialError.missingEntitlement`.
- **Read first**: `security.md` sections 5.1, 5.2, 5.3, 5.4 and 19 (decisions 5 to 9); ADR 0012; `architecture.md` sections 2 (rule 3) and 8.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Credentials'` passes against the in-memory seam: a secret is returned only when the stored binding equals the binding computed from the connection; each lifecycle row of `security.md` section 5.4 that does not involve sync; queries always state `kSecAttrSynchronizable` (asserted on the query dictionaries).
  - [x] A test in the `XPC` plan (`XPC_Engine_KeychainIsolation`) adds, reads, updates and deletes a real local item from the app and shows that the same query from the engine process finds nothing. (Written and passed with `M8-T10`. `EngineProbe`, which has no entitlements either, stands for the engine.)
  - [x] The module exposes secrets only as `Secret` values; `grep -n 'String' Sources/Credentials/*.swift | grep -i 'password\|secret'` shows no public API that returns a secret as `String`.
- **Out of scope**: Synchronizable items and the sync on/off transitions (`M8-T03`).

#### M3-T09: `ConnectionStore`: models and local persistence

- **Goal**: Connections, groups, favourites and TLS exceptions are stored as JSON files without secrets and can be exported and imported.
- **Modules and files**: `Sources/VFS/` (`ConnectionSpec` with the common fields, the app-only fields `groupID`, `sortIndex`, `isFavourite`, `localFolder` and `syncWithICloud`, the per-protocol option records of `protocols.md`, and validation); `Sources/ConnectionStore/` (groups, favourite folders and servers, per-connection TLS pins and the unencrypted-warning acknowledgement, atomic JSON persistence under `Store/`, change notifications, `.cfmconnections` export and import, import of hosts from `ssh_config` aliases, a sync-interface seam left unimplemented); `Tests/VFSTests/`, `Tests/ConnectionStoreTests/`.
- **Depends on**: M1-T04.
- **Read first**: `protocols.md` sections 2.1, 3.7, 4.7 and 12; `architecture.md` sections 6 and 8; `ui.md` section 7 (Duplicate, Import and export); `security.md` sections 5.1 and 7.2 (pins).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ConnectionStore|Unit_VFS_Connection'` passes: create, edit, delete, reorder and regroup round-trip through a reload from disk; files are written atomically (a crash hook between write and rename leaves the old file intact); defaults equal the tables in `protocols.md` sections 2.1, 3.7 and 4.7.
  - [x] No secret can be stored: `ConnectionSpec` has no field for one, and an export file contains none (the test greps the export for a planted marker). There is no editor draft yet, so the marker is planted under unknown keys of the stored record; `M3-T19` repeats the test through the draft.
  - [x] Duplicate creates a new `ConnectionID` with " copy" appended and the same non-secret fields; an imported file with an unknown protocol or a malformed record skips that record and reports it.
  - [x] `ConnectionSpec` validation rejects the hostile values of `testing.md` section 15 (`Unit_SSH_Arguments` row) before they reach a backend (`Unit_VFS_ConnectionValidation`).
- **Out of scope**: CloudKit (`M8-T01`); sync presets (`M4-T04`); option records for FTP, S3 and WebDAV (added by `M5-T13` and `M6-T14`); the SMB type (`M3-T26`).

#### M3-T10: Connection pool, `connect` and `disconnect` in the engine

- **Goal**: The engine keeps one browse session and up to N transfer sessions per connection, reports one state per connection, and reconnects with back-off.
- **Modules and files**: `Sources/EngineService/Pool/` (per-`ConnectionID` pool, browse and transfer sessions, 60 s idle close of transfer sessions, `idleDisconnect`, reconnection with 1, 2, 4, 8, 16, 30 s and 20% variation, errors that stop reconnection, session-limit lowering, `terminalOpened` and `terminalClosed` exemption, the `SessionProvider` implementation for `TransferEngine`, `SSHStaleMasters.end(in:)` before a stale runtime directory is removed, `connectionStateChanged` events, a backend factory keyed by protocol); `Tests/EngineServiceTests/`.
- **Depends on**: M2-T19, M3-T07.
- **Read first**: `architecture.md` section 6; `protocols.md` sections 2.3, 2.4 and 14 (decision 18); `transfers.md` section 4.1.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Engine_Pool'` passes with a fake backend factory and an injected clock: state sequence `connecting`, `connected`, `reconnecting(attempt)`, `disconnected(reason)`; transfer sessions open on demand up to `maxTransferSessions` and close after 60 s idle; reconnection delays and the stop after `reconnectAttempts`; `authenticationFailed`, `hostKeyRejected`, `certificateRejected` and `cancelled` stop reconnection at once; a reconnection that would need a trust decision stops instead of asking; a refused extra session lowers the cap and yields `serverBusy`; a connection with an open terminal is not idle-disconnected.
  - [x] `swift test --filter 'Integration_SSH_Pool'` passes against `sshd-main`: four transfer sessions share one ControlMaster (one authentication in the `sshd` log); killing the ControlMaster moves the connection to `reconnecting` and back to `connected`.
  - [x] `disconnect` closes every session and child process within 1 s. Shown with fake sessions (up to 76 ms) and with `ssh` in a login that hangs (42 to 73 ms until no process was left). With a standing ControlMaster, a browse session and four transfer sessions it took 24 to 39 ms (`Integration_SSH_Pool`).
- **Outcome of the notes**: `SessionStatus.canRemoveMany` comes from `Capabilities.bulkRemove`. The pool passes the known-hosts store to `ssh`, answers its host-key question and sends `connectionNotice` of the kind `hostKeyNotSaved` after the state `connected`. `JobSessions` is gone, the queue gets its sessions from the pools and hears of status changes, and `prepareShutdown` closes them after the queue has ended.
- **What is left**: SFTP has had a backend factory since `M3-T16`; FTP and FTPS have had one since `M5-T13`; the other protocols have none yet. The capability look-ups of `M2-T13` are noted under `M3-T16`. Since `M4-T03` a sync job holds the connections of both its sides open.
- **Out of scope**: SFTP itself (the pool is tested with a fake backend and with raw exec channels).

#### M3-T11: Credential and host-key prompts end to end

- **Goal**: A connection attempt that needs a password, passphrase, one-time code or host-key decision shows the right sheet on the right window, answers from the Keychain when allowed, and stores a secret only after success.
- **Modules and files**: `Sources/AppCore/Prompts/` (`PromptCoordinator` handling of `needCredential` and `confirmHostKey`: the three checks of `security.md` section 5.5, one Keychain answer per kind per attempt, foreground and background origins, "Remember in Keychain" stored after `connected`); `Sources/AppUI/Sheets/` (first-use and changed-key sheets with the 0.75 s input guard, credential sheets per kind, the "needs your attention" banner); `Tests/AppCoreTests/`.
- **Depends on**: M3-T10, M3-T08, M2-T21.
- **Note from `M3-T10`**: The app shows its own text for `ConnectionNotice.Kind.hostKeyNotSaved`, whose `text` is empty; `AppCore` still shows `notice.text` only. `CredentialRequest` has no field for the path of a key: it is in the prompt text of `ssh`. The questions of a connection go to the app session of its last explicit `connect`, also in a reconnection and when a request or a job connects it again after an idle disconnect. If the app opens a new session to an engine that still runs, it must send `connect` again for its connections, or such a question gets no answer and the connection ends with `authenticationFailed`. A `connect` with another value in a field that the engine uses, or another certificate pin, first disconnects: running transfers lose their sessions and wait. Fields that only the app reads, and the name, do not count.
- **Note from `M3-T16`**: SFTP connects through the engine. Still missing for the app: the text for `hostKeyNotSaved`, the connection editor, and the home folder of the session for a pane when `initialPath` is nil. With a wrong passphrase `authenticationFailed(reason:)` carries the cleaned line of `ssh`, which holds the user and host: do not log it, and do not show it as it is.
- **Read first**: `ui.md` section 8; `security.md` sections 5.4, 5.5, 5.7, 6.2, 6.3 and 19 (decisions 1, 2, 8, 9); ADR 0017; DS 11.1, 11.2 and 11.4; mockup `05-trust-and-credentials.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_CredentialPrompts'` passes with fakes for engine and Keychain: a request for a connection the app did not open is answered "cancel"; the Keychain answers at most once per kind per attempt and the second request shows the sheet; a one-time code is never offered "Remember"; "Remember" is hidden for ad-hoc connections and "Ask Each Time"; the secret is stored only after `connectionStateChanged(connected)`.
  - [x] `swift test --filter 'Unit_App_TrustPrompts'` passes: the first-use default is Trust and Connect; on a changed key Return and Esc disconnect and no key equivalent replaces the key; buttons are inactive for 0.75 s after the sheet appears (injected clock); server-supplied prompt text is shown as quoted plain text.
  - [x] A background-origin request raises no sheet and sets the banner; Review starts a foreground attempt (`swift test --filter 'Unit_App_PromptSheets|Unit_App_PromptBanner'`).
  - [ ] Journey 6: `Unit_App_CredentialPrompts` and `Unit_App_TrustPrompts` (above) are the unit-level checks. Manual step after `scripts/test-servers up --native`: open Connect to Server, enter the SFTPGo address and user from `Tests/Servers/.env.generated`, expected: the first-use host-key sheet appears with the server's fingerprint; choose Trust and Connect and enter the password from the same file, expected: the pane reaches "connected" (and shows the remote listing once `M3-T16` is done).
- **Note from `M3-T07`**: Connect Once can end in `hostKeyRejected` for a host that a `ProxyCommand` of the user reaches with an `ssh` of its own (`security.md` section 6.2).
- **Note from `M3-T08`**: `Credentials` does not import `VFS`, so the app maps `ConnectionProtocol` to `CredentialProtocol` by raw value (a test in `CredentialsTests` keeps the two equal, `smb` aside). A nil `CredentialReference` means no stored secret and no "Remember". Until `M8-T04` every keychain call is expected to end in `missingEntitlement`: show the sheet as if nothing were stored, and no error. The closure given to `sweepOrphans` must throw when the connections could not be read. `rebind` takes the reference from before the edit, and is called only for an edit in the editor on this Mac, never for a change from CloudKit. "Forget Password" and the deletion of a connection both call `forgetPassword(forConnection:)`. This task also stores `credentialsSchemaVersion` (`security.md` section 5.4).
- **Note from `M2-T20`**: define what `EngineClient.renewSession()` means for the connections and remote listings of the old session. `Job` and `JobStateChange` carry `revision`, counted per engine process.
- **What is left**: The manual step of journey 6, which needs the native SFTPGo. At the screen: both host-key sheets, the credential sheets and the banner in light and dark, VoiceOver, Increase Contrast, Reduce Motion, and whether the 0.75 s, which begin with the slide-in of the sheet, are long enough. The Transfers popover names a connection that needs attention and has Review (`M3-T20`). `rebind` and the Forget commands are done (`M3-T19`); real Keychain storage comes with `M8-T04`.
- **Out of scope**: Certificate sheets (`M5-T10`); S3 key and archive password sheets (`M6-T14`, `M7-T05`).

#### M3-T12: SFTP codec: packet framing and version 3 packet types

- **Goal**: Every SFTP version 3 packet encodes and decodes exactly, from whole or fragmented input, with size limits.
- **Modules and files**: `Sources/SFTPBackend/Codec/` (framing with the 4-byte length, type and request id; all version 3 requests and replies; attribute structures; status codes; the 256 KiB plus 1 KiB packet limit; an incremental decoder); `Tests/SFTPBackendTests/`; fixtures from `M0-S4` in `Sources/TestSupport/Fixtures/sftp/`.
- **Depends on**: M1-T07, M0-S4.
- **Read first**: `protocols.md` sections 4.1, 4.2 (framing) and 4.5; `security.md` section 4.2 (limits); `testing.md` section 5 (row `Unit_SFTP_Codec`); ADR 0005.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SFTP_Codec'` passes: every packet type round-trips to an equal value; packets split at every byte boundary decode to the same result; the captured packets from `sshd-main` and SFTPGo decode and re-encode to identical bytes. The captures are those of spike S4 (OpenSSH 10.0p2 on Debian 13, SFTPGo 2.7.6), not of `sshd-main`.
  - [x] A packet longer than the limit, a string length that exceeds the packet, and an unknown packet type each yield `protocolViolation` without allocating more than the limit (asserted with a counting allocator hook or by input size). Met by input size: each hostile input is at most 32 bytes, and the decoder reserves nothing from a length or count on the wire.
  - [x] Encode and decode of data packets reach at least 1 GiB/s in memory (`CFM_PERF=1 swift test -c release --filter 'Perf_SFTP_Codec'`). Measured: encode 6.0 to 6.7 GiB/s, decode 16.9 to 23.9 GiB/s.
- **Out of scope**: Extensions (`M3-T13`); request matching and pipelining (`M3-T14`).

#### M3-T13: SFTP codec: OpenSSH extensions and decoder fuzzing

- **Goal**: The supported OpenSSH extensions encode and decode, and the decoder is robust against malformed input.
- **Modules and files**: `Sources/SFTPBackend/Codec/Extensions.swift` (`posix-rename@openssh.com`, `statvfs@openssh.com`, `fsync@openssh.com`, `limits@openssh.com`, `copy-data`, `hardlink@openssh.com`, and `SSH_FXP_SYMLINK` with the argument order chosen by server family as the `createSymlink` row of `protocols.md` section 4.3 states (the OpenSSH order agrees with the packets captured in spike S4; other servers are unverified; section 7, risk R20), negotiation from the `VERSION` packet); `Tests/SFTPBackendTests/`.
- **Depends on**: M3-T12.
- **Read first**: `protocols.md` sections 4.1, 4.2, 4.3 (row `createSymlink` and the last paragraph), 4.6 and 14 (decision 16); `testing.md` section 5 (row `Unit_SFTP_DecoderFuzz`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SFTP_Codec'` now also round-trips every supported extension request and reply, and decodes a `VERSION` packet with extension pairs into the negotiated set.
  - [x] `swift test --filter 'Unit_SFTP_DecoderFuzz'` passes: 100,000 mutations of the captured packets from a fixed seed never crash, never read out of bounds (run once with `--sanitize=address`), never buffer or reserve more than the packet limit because of a length or count on the wire (the decoded values of a valid packet may take a small multiple of its size), and report malformed input as `protocolViolation`. (Shown on 2026-12-28, also with `--sanitize=address`. The plain run does not assert the bound on reserved memory; only a manual sanitiser run with an allocation cap did.)
  - [x] With `CFM_TEST_NIGHTLY=1` the suite runs 10,000,000 mutations from a random seed that is printed.
- **Out of scope**: Using the extensions in `FileSystem` operations (`M3-T16`).

#### M3-T14: SFTP request pipeline and session establishment

- **Goal**: A session actor sends requests over a byte channel, matches out-of-order replies by id, bounds outstanding work, and performs the opening handshake.
- **Modules and files**: `Sources/SFTPBackend/Session/` (request ids, reply matching, the window of 64 requests or 8 MiB, reply time-out, cancellation of one request without breaking the session, `INIT` and `VERSION`, `limits`, `REALPATH "."`, the "subsystem request failed" detection for the SCP fallback). The session takes all whole packets from the decoder after each `append`, and drops the decoder and the channel after a failure, because the decoder does not bound its input itself. The encoder does not check the packet limit, so a `WRITE` payload is kept within 256 KiB here and in `M3-T15`; `Tests/SFTPBackendTests/` (an in-memory `SSHChannel` double with scripted replies). The version check and the negotiated set exist as `SFTPServerExtensions(version:extensions:serverVersion:)` in the codec; the session makes it from the `VERSION` packet and the SSH version string of the server (nil if unknown) and keeps it. The decoder does not bound its own input, so the session takes all whole packets after each append.
- **Depends on**: M3-T13, M3-T06.
- **Read first**: `protocols.md` sections 2.4, 4.2 and 4.5; `architecture.md` section 9.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SFTP_Pipeline'` passes with the channel double: replies arriving in any order reach the right callers; never more than 64 requests or 8 MiB outstanding; a reply time-out yields `timedOut`; a cancelled caller frees its slot and a late reply for it is discarded; end of file on the channel fails every pending request with `connectionLost`.
  - [x] Session establishment: a version other than 3 is `protocolViolation`; request sizes follow `limits@openssh.com` capped at 256 KiB, or 32 KiB without it; the home folder comes from `REALPATH`.
  - [x] `swift test --filter 'Integration_SFTP_Session'` passes against `sshd-main` and `sftpgo`: handshake, negotiated extensions recorded, 1,000 concurrent `LSTAT` requests complete.
- **Result**: `sshd-main` gives 261,120 bytes for `READ` and `WRITE`; SFTPGo 2.8.0 has no `limits@openssh.com`, so 32 KiB. The two unit suites also pass 20 times in a row and under the thread sanitiser. The unit suites pass on Linux arm64. The integration suite passes there too, in a container of Docker Desktop. It was not run with `up --native` or against a server without SFTP.
- **Out of scope**: File data (`M3-T15`); `FileSystem` mapping (`M3-T16`).

#### M3-T15: SFTP file handles: pipelined reads and writes

- **Goal**: `ByteSource` and `ByteSink` over SFTP handles read and write with pipelining, at explicit offsets, with resume.
- **Modules and files**: `Sources/SFTPBackend/Session/` (`FileIO.swift`, `FileSource.swift`, `FileSink.swift`, and started and slow requests in `Pipeline.swift`: `OPEN` flags per write mode, `FSTAT`, pipelined `READ` with short-read handling and reordering, pipelined `WRITE`, `finish` waiting for every status then optional `fsync` and `CLOSE`, `abort`, `FSETSTAT` for modification time and permissions on finish); `Tests/SFTPBackendTests/`.
- **Note from `M3-T14`**: a control request without any byte from the server for 30 s ends the whole session, so `fsync@openssh.com` after a large upload needs a longer limit of its own; decide it here and record it in `protocols.md` section 2.4. A cancelled task can send nothing, and a handle that arrived before the cancellation is returned to it, so `CLOSE` has to come from another task. A payload of more than 256 KiB stops the process (precondition): use `SFTPSession.readLength` and `writeLength`.
- **Depends on**: M3-T14.
- **Read first**: `protocols.md` sections 2.4, 4.2, 4.3 (rows `openRead` and `openWrite`), 4.4 and 4.6; `architecture.md` sections 4.3 (`ByteSource`, `ByteSink`, `WriteOptions`) and 9; `transfers.md` section 6.1.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SFTP_FileIO'` passes with the channel double: bytes are delivered in order although `READ` replies arrive out of order; a short read is completed by a follow-up request; `read(upTo:)` never returns more than asked; a failed `WRITE` status surfaces from `write` or `finish`; `.resume(at:)` fails with `unsupported(operation: "resume")` when `FSTAT` shows another size.
  - [x] A `WRITE` that the server refuses while later ones succeed leaves no gap: after `abort` the file ends where the refused `WRITE` began, or is gone (`Unit_SFTP_FileIO`). `M2-T14` continues a partial file by its length and would publish the gap as zeros. Decide what happens if the connection is lost between the refusal and the cut. (Decided: the error is that of the session, `SFTPGapRecord` keeps the path, and the next `.resume(at:)` is refused, so the item starts from zero.)
  - [x] `swift test --filter 'Integration_SFTP_FileIO'` passes against `sshd-main`: upload and download of 0 bytes, 1 byte and 64 MiB with matching SHA-256; resume of a 64 MiB upload at 20 MiB; cancellation during read and during write returns within 1 s and the session stays usable.
  - [x] With the `latency` toxic of 300 ms, pipelining gives at least 5 times the throughput of a window of one request on a 64 MiB file (part of `M3-T22`, written here as a disabled test with that reference). (`Fault_SFTP_Latency`. Measured once by hand with 64 MiB: upload 10.9 s against 80.9 s, download 10.9 s against 81.8 s, 7.4 and 7.5 times.)
- **Not covered**: the record of damaged partial files is in memory (risk R25). Not built or run on Linux.
- **Out of scope**: Listing and metadata operations (`M3-T16`).

#### M3-T16: `SFTPBackend`: the `FileSystem` mapping

- **Goal**: `SFTPBackend` implements `FileSystem` over a session, with capabilities from the negotiated extensions and the documented error mapping.
- **Modules and files**: `Sources/SFTPBackend/` (`list` with two outstanding `READDIR`s and dropped unsafe names, `stat`, `makeName`, `createDirectory`, `remove`, `rename` with and without `posix-rename`, `setAttributes`, `copyWithinFileSystem` through `copy-data`, `freeSpace`, `createSymlink`, capabilities, status-to-`VFSError` table, registration in the engine's backend factory); `Tests/SFTPBackendTests/`.
- **Note from `M3-T15`**: (1) Keep one `SFTPGapRecord` per connection for the life of the engine process, across reconnections, and pass it to every `openWrite`; one per session would let a resume after a lost connection publish a gap. `syncsOnFinish` is `sftp.fsyncAfterUpload`. (2) An `OPEN` that fails with `FAILURE` gives `other(domain: "sftp", code: 4)`: `LSTAT` the path to report `alreadyExists` or `isADirectory`. (3) `copy-data` answers only after the copy and can take longer than 30 s: use `request(isSlow: true)`, whose limit is 120 s, or copy in ranges. (4) A refused `FSETSTAT`, or a date outside 1970 to 2106, gives `attributesNotSet` once the file is closed. Status `OP_UNSUPPORTED` for `WRITE` or `fsync` still becomes `unsupported`, which the engine reads as "cannot resume" while it continues a copy: it deletes the partial file and uploads all again before it fails. (5) One `openRead` can fill the session's window of 64 requests, so other requests on the session wait for the next reply.
- **Note from `M3-T10`**: (1) From `M2-T13`, done: capabilities are answered from memory. P3 was measured with `Perf_Transfer_SmallFiles` (`transfers.md` section 21). Looking up the final name and the source at the same time was tried and dropped: for an upload or a download one of the two is local, so it saves nothing; only a copy between two servers would gain a round trip per file. The temporary name of a new file is not looked at under the default policy. Open: uploads of small files without delay miss P3 (section 9, gap 28; `M9-T05`). (2) From `M2-T19`, done: `TransferQueue.removeJobsAfterCleanUp` waits for the clean-up and has replaced the 200 ms poll of `JobHost.startRemoval`.
- **Depends on**: M3-T15, M3-T10.
- **Read first**: `protocols.md` sections 2.4, 4.2, 4.3, 4.4, 4.5, 4.6, 4.7 and 10; `security.md` sections 4.2 and 16 (names and paths; parsing and limits); `testing.md` section 15 (row `Unit_Security_ListingTraversal`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SFTP_Mapping'` passes with the channel double: each row of the operation table in `protocols.md` section 4.3 sends the listed wire operations; each row of the error table in section 4.5 maps as listed; capabilities follow the offered extensions.
  - [x] `swift test --filter 'Unit_Security_ListingTraversal'` passes for SFTP: `READDIR` names that are empty, `.`, `..`, contain `/` or a zero byte are dropped and counted, and no `VFSPath` outside the listed directory is produced.
  - [x] An end-to-end check without the UI: after `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_'` passes `XPC_Engine_SFTPListing`, which connects to the native `sshd` through `EngineClient`, answers the prompts in the test, and lists the seed tree. (Passes with an `sshd` of macOS that the test starts itself, `LoopbackSSHServer`, because `up --native` stops until `native/versions.txt` is complete.)
- **Out of scope**: Conformance against all servers (`M3-T17`).
- **Result** (2026-12-30): the engine registers SFTP (`SFTPLinks`, `Unit_Engine_SFTPLink`). `ssh.fallBackToSCP` has no effect yet. Not run: Linux, any server other than the `sshd` of macOS. P3 is missed without delay (`transfers.md` section 21). Open: notes under `M3-T11`, `M3-T17`, `M3-T20`, `M3-T22` and `M9-T05`.

#### M3-T17: `SFTPBackend` passes the `FileSystem` conformance suite

- **Goal**: The SFTP backend passes the conformance suite against three server configurations.
- **Modules and files**: `Tests/SFTPBackendTests/` (`Integration_SFTP_Conformance` with subjects for `sshd-main`, `sshd-chroot` and `sftpgo`); fixes in `Sources/SFTPBackend/`.
- **Depends on**: M3-T16.
- **Read first**: `testing.md` sections 4.2, 6 (SSH family) and 17; `protocols.md` sections 4.4 and 10.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_SFTP_Conformance'` passes for all three subjects with the compose stack up, and for `sshd` and SFTPGo with `up --native`. The compose half passes for all three subjects (macOS, 2027-01-01). The native half passes for both (2027-01-01) without C33, and for SFTPGo 2.7.6 without C09 (`testing.md` section 6).
  - [x] `CFM_TEST_REQUIRE_SERVERS=1 swift test --filter 'Integration_SFTP_'` fails when the stack is down (shows that a missing server cannot produce a green run).
  - [x] The same filter passes on Linux arm64 (or the gap recorded by `M0-S8` applies). Run on 2027-01-01 with the nightly servers: 18 of 18 tests of `Integration_SFTP_`.
  - [x] Each test has `.timeLimit(.minutes(1))` and uses its own scratch directory.
- **Note from `M3-T16`**: (1) Check on the other servers the argument order of `SYMLINK` (C42), how SFTPGo answers `RENAME` onto an existing file and `READLINK`, and whether `SETSTAT` on a link changes its target. (2) OpenSSH (`sftp-server` of macOS, checked) answers `BAD_MESSAGE` to a name that is too long, to a `RENAME` of a folder into itself and to `READLINK` of a non-link, and the session stays usable. By `protocols.md` section 4.5 that is a `protocolViolation`, so the user sees a protocol error and the pool opens a new session for each such item. Decide whether a `BAD_MESSAGE` status gets another case.
- **Note from `M5-T11`**: write `Integration_Transfer_FTPToSFTP` here, its last open criterion: a tree copied from `vsftpd-tls12` to `sshd-main` and back is identical. `Integration_Transfer_FTPToWebDAV` is the model.
- **Settled**: (1) `SYMLINK`: both OpenSSH servers take the target first; SFTPGo 2.8.0 refuses the request in either order with `OP_UNSUPPORTED`. (2) SFTPGo's `RENAME` replaces an existing file, and its `READLINK` gives the target as an absolute path from its root. (3) `SETSTAT` on a link changes the target on all three servers and never the link, so it is never sent to a link. (4) A `BAD_MESSAGE` status is the answer to one request: `other(domain: "sftp", code: 5)`, and the session goes on. A frame that cannot be read stays a `protocolViolation`. (5) `ConformanceSubject` got `refusesToMakeLinks` and `seedLinkTarget` for SFTPGo (`testing.md` section 4.2). (6) Fixed for SFTPGo: names with a backslash, a file opened as a folder, `OPEN` and `RMDIR` of the wrong kind, a loop of links. `Integration_Transfer_FTPToSFTP` and `Integration_Transfer_SFTPToS3` are in `Tests/SFTPBackendTests/`, because the SSH login helper is there.
- **Open**: a copy of a link to a server that makes none is expected to fail with `unsupported` instead of being skipped with a warning, because `symlinks` is true there (not tested). `M3-T22` settles it in the transfer engine.
- **Out of scope**: Fault behaviour (`M3-T22`).

#### M3-T18: SSH authentication matrix: agent, one-time codes, jump hosts and certificates

- **Goal**: The authentication paths beyond password and key file work and report clear errors.
- **Modules and files**: `Tests/SSHTransportTests/` (`Integration_SSH_Agent` with `Tests/Servers/scripts/private-agent.sh`, written here after `spikes/S01-ssh-askpass/agents.sh`; `Integration_SSH_TOTP`, `Integration_SSH_Jump`, `Integration_SSH_Certificates`); fixes in `Sources/SSHTransport/`; the agent-unreachable detection chosen by S2 (the engine connects to the socket before it starts `ssh`).
- **Depends on**: M3-T11, M0-S2.
- **Read first**: `protocols.md` sections 3.3, 3.4 and 3.6; `security.md` sections 5.7 and 8; ADR 0005 ("Spike result" for S2); `testing.md` section 6 (rows `sshd-totp`, `sshd-bastion`, `sshd-bastion-noforward`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_SSH_Agent'` passes: login with a key held only in a private agent through `SSH_AUTH_SOCK` from `hello` and through the per-connection agent socket option; an unreachable agent socket yields the distinguishable error S2 defined.
  - [x] `swift test --filter 'Integration_SSH_TOTP'` passes against `sshd-totp` and `sftpgo`: the code prompt is classified as one-time code, raised as `needCredential(oneTimeCode)`, and never answered from storage.
  - [x] `swift test --filter 'Integration_SSH_Jump'` passes: `sshd-inner` is reached through `sshd-bastion` with the jump host option; through `sshd-bastion-noforward` the error is the row of `protocols.md` section 3.6 for a refused forward; a prompt for the jump host is shown to the user and not answered from the Keychain.
  - [x] `swift test --filter 'Integration_SSH_Certificates'` passes: a user certificate signed by the test CA logs in; a host certificate trusted through `@cert-authority` raises no `confirmHostKey`.
- **How it was run** (2027-01-01): on a Mac and on Linux arm64 against the compose stack. Two links are shown in pieces, not by a login through the engine: that `hello` fills `SSH_AUTH_SOCK` (`Unit_Engine_PoolRouting`), and that a one-time code becomes `needCredential(oneTimeCode)` (`Unit_Engine_SSHPrompts`).
- **Settled**: an agent that the connection names and that does not answer ends the attempt before any question. One from the environment or the user's config can be a leftover, so the login goes on and only a refusal names it (`protocols.md` section 3.4).
- **Open**: the agent of a jump host is not checked, and a `connect()` that hangs while macOS asks for access is only simulated.
- **Out of scope**: FIDO keys, 1Password and Secretive (manual checklist, `M9-T10`).

#### M3-T19: Connections window and connection editor

- **Goal**: The user can create, edit, group, duplicate, test, import and export SFTP connections.
- **Modules and files**: `Sources/AppCore/Connections/` (`ConnectionListModel`, `ConnectionEditorModel` with validation on commit and automatic saving, Test Connection through `connect`, `stat`, `disconnect` on an ad-hoc `ConnectionID`, `listSSHConfigHosts` for import); `Sources/AppUI/Connections/` (the `Window("Connections")` scene, list with groups and search, the grouped `Form` rendered from the option tables, secret fields that write straight to `Credentials`); `Tests/AppCoreTests/`.
- **Depends on**: M3-T11, M3-T09, M3-T16.
- **Read first**: `ui.md` sections 1.2, 7 and 17 (decision 10); `protocols.md` sections 2.1, 3.7, 4.7 and 12; `security.md` sections 5.1 and 5.4 ("Forget Password"); DS 10.1, 10.2 and 10.3; mockup `04-connections.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ConnectionEditor'` passes: every common field and every SFTP option of `protocols.md` sections 2.1, 3.7 and 4.7 has a control of the mapped type with the documented default; the "Local Folder" field is stored as `ConnectionSpec.localFolder` (`protocols.md` section 2.1) and the other pane navigates to it on connect, or stays unchanged when the folder is missing; an invalid value is not saved and reports its message; changing Protocol keeps values whose option exists in both; a typed secret goes to `Credentials` and is not present in the draft afterwards; a marker typed as a secret in the draft is absent from the store files and from an export.
  - [x] `swift test --filter 'Unit_App_TestConnection'` passes against a fake engine: the sequence `connect`, `stat`, `disconnect`; cancellation by an edit; failure after 30 s (injected clock); the result never navigates a pane.
  - [ ] Manual check against `scripts/test-servers up --native`: create an SFTP connection to `127.0.0.1:2201`, press Test Connection, accept the host key in the sheet attached to the Connections window, see "Connection succeeded"; Export, delete, Import restores the connection without a password.
- **Note from `M1-T17`**: `FolderServices.library` opens a new `ConnectionLibrary` on each call, and two of them overwrite each other's changes. The Connections window and, in `M3-T20`, the Servers section must use the one that `SidebarModel` has.
- **Note from `M3-T11`**: When the editor offers Ask Each Time, add to the Help page `58-passwords-and-host-keys.md` that Remember in Keychain is not shown for such a connection. `PromptCoordinator` already follows the option. Settled in `M3-T18`: the engine passes a fixed `NumberOfPasswordPrompts` of 3 to `ssh`. With a lower number in the user's own configuration, `ssh` can give up on a wrong passphrase, log in another way, and the app would have stored the wrong one.
- **Note from `M5-T10`**: Test Connection uses an ad-hoc `ConnectionID`, so it passes no certificate pin and stores none. If the window connects a saved connection, it passes the stored pin as noted under `M3-T20`. `MainWindows.init` sets `PromptCoordinator.certificatePins`.
- **Out of scope**: Editor forms for other protocols (`M3-T27`, `M5-T13`, `M6-T14`); the iCloud section (`M8-T04`).
- **What is left**: The manual check, and at the screen: drag and drop and collapsing in the list, double-click, Return and Delete, the alerts, file panels and import sheet, Connect with its sheet on the main window, reopening the window, light and dark, VoiceOver, Increase Contrast and Reduce Motion. Import from `~/.ssh/config` and the completion of Server work since `M3-T20`. An SCP connection has a form but cannot be tested or opened, because the engine registers SFTP only. With no Initial Folder the test and the pane use the root, which the field calls "Top folder of the server"; the home folder would need the engine to report it. A question that comes after `connected` counts as a background one for one turn of the main actor, so the attention mark can flicker in the main windows; the fix belongs in `Sources/AppCore/Prompts`. Storing a password for real comes with `M8-T04`.

#### M3-T20: Quick connect, remote pane states and sidebar servers

- **Goal**: The user connects from the Connect to Server sheet, the sidebar or a restored tab, and panes show the connection's state truthfully.
- **Modules and files**: `Sources/AppCore/Connections/` (quick-connect URL parsing to an ad-hoc `ConnectionSpec`, `Command.connect`, Disconnect and Reconnect, restore rule for remote tabs, refresh when a pane regains focus after 30 s); `Sources/AppUI/` (Connect to Server sheet, reconnect and "needs your attention" banners, Servers section of the sidebar); `Sources/PaneUI/` (connection badge button with its menu, dimmed last listing); `Tests/AppCoreTests/`.
- **Depends on**: M3-T19.
- **Read first**: `ui.md` sections 1.6 (remote tabs), 2.2, 5, 7 (Quick connect) and 8; `protocols.md` section 2.2 (URL scheme table); `architecture.md` sections 6 and 7.1; DS 9.2 and 2.2; mockup `03-pane-states.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_QuickConnect'` passes: one case per row of the URL scheme table in `protocols.md` section 2.2 (the `smb://` row is added by `M3-T27`); user, port and path are taken from the URL; a password inside a typed URL is discarded; text that is not a URL filters saved connections.
  - [x] `swift test --filter 'Unit_App_PaneState'` now covers the remote rows of the designed-state table in `ui.md` section 2.2 (Not connected, Connecting, Reconnecting, Offline, Disconnected) from scripted `connectionStateChanged` events.
  - [x] A restored remote tab stays in "Not connected" and connects only when first shown and "Reconnect automatically" is on; restoring raises no sheet (unit test with a fake engine).
  - [ ] Journey 10: `Unit_App_PaneState` (above) covers the Disconnected and Reconnecting rows from scripted events, including `disconnected(.engineRestarted)`. Manual step with a pane connected to the native SFTPGo: run `pkill -KILL CleanerFilesEngine` in Terminal, expected: within 2 s the remote pane shows the reconnect banner; choose Reconnect, expected: the listing returns without a host-key sheet. The unit part passes (2027-01-01); the manual step waits for the native SFTPGo.
- **Notes from `M2-T05`**: The app creates one `EngineClient` with its `PromptCoordinator` as handler (`M2-T04`), reads its `updates` for as long as it runs and passes each to the `EngineEventRouter`. The relaunched engine knows no connection, so Reconnect calls `ConnectionStates.add`, sends `connect`, and the listings of that connection start again at `connected`. `stopped` needs the banner with Try Again (`allowRelaunch()`; transfers.md section 16). A connection added in the instant after a crash can show Reconnecting until its next state event.
- **Note from `M4-T08`**: the `listings` closure of the `EngineEventRouter` has to return every element of `TabModel.listings` for each tab, not only `TabModel.listing`: in column view each column has a listing of its own, and all of them lose the connection.
- **Note from `M3-T16`**: the pane text "N items with unsafe names hidden" (`security.md` section 4.2) has no channel from a backend: `SFTPBackend` only logs the count.
- **Note from `M2-T20`**: the end of the engine does not touch listings of local folders. A listing under way in an archive on the Mac fails and starts again at `running`; after `stopped`, or after a crash without unfinished jobs, that waits until something launches the engine.
- **Note from `M3-T11`**: Connect through `PromptCoordinator.connect(_:isSaved:certificatePin:origin:)`. Send an explicit foreground one before navigating on a disconnected connection, idle included; otherwise a question is a background one and the user gets only the banner. A second call while the connection is connecting belongs to the same attempt, and its window gets the later questions. `connect` does not bring a waiting background question to its window: call `review` when `needsAttention(id)` is true.
- **Note from `M3-T19`**: `EngineSession` must answer `listSSHConfigHosts` from `SSHConfigHosts.aliases`, with a test; then the Help page `56-connections.md` and the message `connections.import.failure.hostsUnavailable` change.
- **Note from `M3-T19`**: The offline banner of DS 10.3 in the Connections window is not built.
- **Note from `M3-T19`**: `FolderServices` now gives a `RemoteFileSystem` for connections, so a restored remote tab sends `list` to the engine at launch until the "Not connected" rule stops it. `ConnectionsModel.connect` shows how a connection is opened in both panes (`MainWindow.show`).
- **Note from `M5-T10`**: before every connect of a saved connection, Reconnect included, read `certificatePin(for:)` from `PromptCoordinator.certificatePins` (the library that `SidebarModel` has) and pass it as `certificatePin`; pass nil for an ad-hoc connection. Without this the user is asked about the certificate again after a relaunch. Pass what is stored also while the connection is open: the coordinator then keeps the pin that the engine has. `review` reads it by itself.
- **Note from `M5-T13`**: `ftps://` with port 990 makes a connection with the protocol `ftpsImplicit`. Plain FTP asks for its warning inside `PromptCoordinator`, so quick connect needs nothing of its own; an ad-hoc connection (`isSaved` false) is asked each time, and the sheet shows the host when the connection has no name.
- **Result** (2027-01-01): `RemoteConnections` connects for the sheet, the sidebar, the panes and restored tabs, and reads spec and pin from the library each time. The engine answers `listSSHConfigHosts`. A pane whose server could not be reached and that has no rows shows Not Connected with Connect under the banner. Esc out of a connect never connects the folder it goes back to; Back does. An FTP address without a user is an anonymous login, and `ftps://` with port 990 is implicit FTPS.
- **What is left**: The manual step of journey 10, and at the screen: the sheet, state views, banners, badge and Servers section in light and dark, VoiceOver, Increase Contrast, Reduce Motion and Differentiate Without Colour. A typed password with an "@" followed by a "/" cannot be told from a path, so a part of it stays in the address; text after the ":" that is no number, with a later "@", is taken for a password. The badge and the sidebar say Offline for every failed connection. Cancel in a certificate sheet was not checked. Not built and without a task: the count of items with unsafe names, reconnecting when the network returns, the offline banner of DS 10.3 in the Connections window, the number of paused transfers in the offline banner, the connecting step, and the total of attempts and the time of the next try.
- **Out of scope**: Dropping files on a sidebar server (works through `M2-T23` once the pane is connected; the "connect first" path is checked manually here).

#### M3-T21: Remote transfers with resume

- **Goal**: Copy and move between local folders and an SFTP connection run through pooled transfer sessions, resume after interruption and preserve attributes.
- **Modules and files**: `Sources/EngineService/` (job routing to pooled sessions, waiting for a connection without consuming attempts); `Tests/EngineServiceTests/` (`Integration_Transfer_LocalToSFTP`, `Unit_Engine_PoolWaiting`) and `Tests/SFTPBackendTests/` (`Integration_Transfer_Resume`), because `TransferEngine` must not import a backend. The direct-mode option is `M3-T28`.
- **Depends on**: M3-T17.
- **Read first**: `transfers.md` sections 4.1, 6.3, 7.1, 7.2, 8 and 11; `architecture.md` sections 6 and 7.2; `testing.md` section 9 (integration paragraph).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_Transfer_LocalToSFTP'` passes on macOS: a tree of 2,000 small files and one 256 MiB file is uploaded to `sshd-main` and downloaded again; `diff -r` equivalent comparison by SHA-256 is clean; at most `maxTransferSessions` sessions are open at once (counted at the pool's link, from the start of the opening of a session to the end of its closing, and against the limit that the pool reports); modification times are preserved; no `.cfmpart` name remains on either side.
  - [x] `swift test --filter 'Integration_Transfer_Resume'` passes on Linux and macOS: a transfer between `sshd-main` and a second file system is stopped at 40%, by a pause and by the end of the queue, and resumed; the bytes written after resume equal the remainder plus at most one chunk. A cancel is final: it removes the partial file and leaves an older file at the destination as it was. Passed on macOS and, once, on Linux arm64 (2027-01-01).
  - [ ] Journey 7: `Integration_Transfer_LocalToSFTP` (above) is the automated check below the UI. Manual step with the left pane on a temporary folder and the right pane connected to the native SFTPGo: copy a file to the right pane, delete the local file, and copy it back, expected: both jobs reach "Completed" in the transfer panel and `shasum -a 256` of the returned file equals the original's.
- **Out of scope**: Fault injection (`M3-T22`); remote-to-remote (`M3-T25`).
- **Result** (2027-01-01): the routing and the waiting existed since `M3-T10` and `M3-T16`; this task added tests only. For an upload, 40% is what the sink has accepted: the server then has about 20%, because the SFTP sink queues a window of data, and the transfer goes on from what the server has. So the progress can step back by several MiB after a pause. Counted at the SSH channel, a resumed upload sends the remainder and a few KB of requests. Open: journey 7, which needs the native SFTPGo.

#### M3-T22: Fault tier for SSH, SFTP and transfers

- **Goal**: The SSH transport, the SFTP backend, the pool and the transfer engine behave as specified when the network or the server fails.
- **Modules and files**: `Tests/SFTPBackendTests/` (`Fault_SFTP_Latency`, `Fault_SFTP_Reset`, `Fault_SFTP_Blackhole`, `Fault_SFTP_Stall`, `Fault_SFTP_DiskFull`); `Tests/SSHTransportTests/` (`Fault_SSH_HostKeyChange`, `Fault_SSH_AuthExpiry`, `Fault_SSH_HalfOpen`); `Tests/TransferEngineTests/` (`Fault_Transfer_Cancellation`, `Fault_Transfer_ServerRestart`).
- **Depends on**: M3-T21, M3-T02.
- **Note from `M3-T16`**: (1) Status `OP_UNSUPPORTED` for `WRITE` or `fsync` is read by the engine as "cannot resume". (2) One `openRead` can fill the session's window of 64 requests. (3) A `copy-data` without a reply for 120 s ends the session; each asks for at most 64 MiB. (4) A server-side copy that fails on a full disk gives `other(sftp, 4)`, not `insufficientSpace`, so the job is not paused.
- **Read first**: `testing.md` sections 8.1, 8.2 (F01, F02, F03, F04, F06, F09, F10, F11, F14, F15, F16), 9 (cancellation latency) and 17; `protocols.md` sections 2.3 and 2.4; `transfers.md` section 8.
- **Acceptance criteria**:
  - [x] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_SFTP_'` passes: F01 (pipelining at least 5 times faster than a window of one), F02, F03 on SSH stdio, F04 at bytes 0, 1, 262,144 and size minus 1 for read and write (final SHA-256 equal, at most one chunk sent twice by the toxiproxy counters, no partial file under the final name), F06 with the injected time-outs, F09, and F16 with the mapping `protocols.md` section 4.5 specifies for a generic failure on a full disk.
  - [x] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_SSH_'` passes: F10 (where `netem` or `iptables` is available, otherwise skipped with a message), F14 and F15.
  - [x] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_Transfer_'` passes: cancel during healthy, bandwidth-capped, blackholed and paused-server transfers closes the child process within 1 s; F11 restart of `sshd-main` at 50% reconnects and resumes without reporting already-done `createDirectory` or `rename` steps as errors.
  - [x] `scripts/test-fault` reports no flaky test in three consecutive runs.
- **Note from `M2-T18`**: let `SFTPFileSink` answer `leavesGap` from `SFTPGapRecord`, also while its ending still waits for replies. The engine then saves the mark in the journal. (Changed in this task: only a gap that is known is reported. The mark outlives the missing replies, so every pause on a slow uplink would have started the upload again from zero; see `protocols.md` section 4.3 and issue 29.)
- **Note from `M3-T15`**: enable `Fault_SFTP_Latency`, which exists as a disabled test and takes about 3 minutes. Add a connection lost after a refused `WRITE` and before the cut (the retry gets `unsupported(operation: "resume")` and ends with an equal SHA-256), and an abort on a slow uplink with a second transfer on the same session, which must survive.
- **Note from `M3-T17`**: a copy of a link to a server that refuses to make links (SFTPGo) has to end as the warning `symlinkSkipped`, as for a file system without links, and not as a failed item. `Capabilities.symlinks` is true there, so `ItemCopy` has to take `unsupported` from `createSymlink` for it. Test it with a fake file system.
- **Out of scope**: Faults of other protocols (their milestones).
- **Result** (2027-01-01): all four criteria pass on macOS with the container servers. F01 is 7.4 and 7.9 times faster than a window of one; a cancel ended the child process within 0.006 to 0.515 s in all eight cases; three runs of `scripts/test-fault` in a row ended without a flaky or skipped test (before the last changes, which touch test helpers and documents only). F14 is `Fault_SSH_HostKey`. `Fault_SSH_AuthExpiry` and `Fault_Transfer_ServerRestart` are in `Tests/EngineServiceTests/`, and `Fault_Transfer_Cancellation` in `Tests/SFTPBackendTests/`, because `TransferEngineTests` must not import a backend. Not covered: F16 with a quota in SFTPGo. The fault suites did not run on Linux. Open: issue 29.

#### M3-T23: Remote Quick Look and the cache directory

- **Goal**: Space on a remote file downloads it to the engine cache as a high-priority job and previews it, with progress, a size threshold and clean-up.
- **Modules and files**: `Sources/EngineService/Cache/` (`fetchToCache` and `removeFromCache` requests, `queueProblem` when the cache is unavailable, cache layout with `entry.json`, modes 0700 and 0600, reuse by snapshot, 2 GiB cap with least-recently-used eviction, 7-day clean-up at start, quarantine always on for the cache); `Sources/AppCore/QuickLook/` (`QuickLookCache` with the 150 ms settle delay, threshold, cancellation, deletion when the panel closes); `Sources/PaneUI/QuickLook/` (`PreviewPlaceholderView` or the static fallback chosen by S14); `Tests/EngineServiceTests/`, `Tests/AppCoreTests/`.
- **Depends on**: M3-T21, M1-T19.
- **Read first**: `ui.md` sections 6 and 14 (D5, D11); `transfers.md` sections 15 and 24 (decision 17); `architecture.md` sections 7.4 and 8; `security.md` sections 4.4 and 15 (quarantine row); DS 17; mockup `10-quick-look.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_Transfer_FetchToCache'` passes against `sshd-main`: the file lands at `Remote/<ConnectionID>/<32 hex digits>/<filename>` with mode 0600 and the quarantine attribute; a second fetch with an unchanged remote snapshot does not download; a changed remote file downloads again.
  - [x] `swift test --filter 'Unit_Engine_Cache'` passes: eviction keeps the cache under the cap, never evicts an entry with the edit purpose that has unsent changes, and removes entries older than 7 days at start (injected clock).
  - [x] `swift test --filter 'Unit_App_QuickLookCache'` passes with a fake engine: a fetch starts 150 ms after the selection settles; `jobProgress` is matched by the request's id, which is the `JobID`; a selection change sends `cancelRequest` with that id; an entry above the threshold or of unknown size is not fetched until "Download and Preview"; the fetch job is not shown in the transfer queue; closing the panel sends `removeFromCache` for each preview file.
  - [x] Manual check: select a 20 MB image on the SFTP server and press Space; a placeholder with a progress bar appears, then the preview.
- **What was built**: `FileCache` in the engine, one for all sessions; `fetchToCache` runs as the job of its request, and `JobStateChange.showInQueue` tells the app that a job is hidden, which answers the note of `M2-T20`.
- **Fixed after the first try by hand** (2027-01-02): the app ended when the file of a server had come, because Quick Look asks for its URL on a thread of its own. The product owner has confirmed the fix with the file of a server that had ended the app. No test opens the real panel.
- **What is left**: a look by hand at "Open with" in the panel (closing the panel removes the file) and at the buttons of the placeholder. The threshold of 50 MB is fixed; Settings has no field for it. The engine fetches an archive member to the cache like any other file (`M7-T04`); Quick Look on members in the app comes with `M7-T05`.
- **Out of scope**: Remote editing (`M4-T05`); remote thumbnails (deferred).

#### M3-T24: Dragging remote files out with file promises

- **Goal**: A remote entry dragged to Finder or another app arrives there through an `NSFilePromiseProvider` backed by a download job.
- **Modules and files**: `Sources/PaneUI/DragAndDrop/` (promise provider per remote entry, `fileType` from the extension, copy-only source mask for external drops); `Sources/AppCore/DragAndDrop/` (provider delegate that submits one copy job per promised top-level item on a background operation queue and completes when `jobStateChanged` reports the end); `Tests/AppCoreTests/`.
- **Depends on**: M3-T21, M2-T23.
- **Read first**: `ui.md` sections 4.1, 4.2, 4.6 and 17 (decision 7); `testing.md` section 16 (drag and drop row).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_FilePromises'` passes with a fake engine: `writePromiseTo` submits a copy `JobSpec` from the entry's `Location` to the given folder and name; the completion handler is called with nil on success and with an error on failure or cancellation; the operation queue is never the main queue; a remote entry copied to the general pasteboard carries the private type and plain-text names but no promise.
  - [x] Drags between two panes of the app use the private type and create no promise job (unit test on the drop path).
  - [ ] Manual check: drag a remote folder with 50 files from an SFTP pane to the Desktop; one job appears in the transfer panel and the folder appears on the Desktop when it completes; dragging the same folder to the Dock's Trash does nothing.
- **Note from `M2-T23`**: `FileViewController.dragOperations` offers copy, move and link for every entry, to other apps too. A remote entry writes only the private type now, so no other app can take it; with a promise the mask has to be copy only outside the app (ui.md section 4.1). Copy and Copy Path are not available on servers yet.
- **Result** (2027-01-01): `PromisedItemWriter` in `PaneUI` is the provider, because `AppCore` has no AppKit, and `FileCommandsModel.fulfilPromise` runs the job. The source mask follows the folder in which the drag began. Copy works on servers. The receiver of a promise holds a coordinated access to the destination, so the `JobSpec` has `destinationIsHeld` (`local-files.md` section 5.1). Limit: a job that goes on after the app was quit, or whose submit got no reply, keeps it, so its last steps are not coordinated. Open: each dragged item is a job, and the journal keeps 1,000 ended jobs, so a drag of more removes older ones from the history, also failed ones that wait for Retry (`M3-T29`); a receiver in a sandbox may name a folder in its container, which the engine may not write to (`local-files.md` section 11.4), not tried. Open, for the check at the screen: the drags to the Desktop, into an app in a sandbox and to the Dock's Trash; whether the Finder itself holds the access, which was measured only with the same file coordinator calls; what the Finder does with a promised folder that fails halfway.
- **Out of scope**: Promises for archive members (`M7-T05` reuses this code).

#### M3-T25: Remote-to-remote transfers and crash recovery with a server

- **Goal**: Transfers between two remote connections stream through the engine, and an engine crash during a remote transfer recovers from the journal.
- **Modules and files**: `Tests/TransferEngineTests/` (`Integration_Transfer_RemoteToRemote`, `Integration_Transfer_CrashRecovery`); fixes in `Sources/EngineService/` and `Sources/TransferEngine/`.
- **Depends on**: M3-T22.
- **Read first**: `transfers.md` sections 6.1, 14.3, 16 and 22 (first item); `testing.md` section 9 (crash recovery; back-pressure); `architecture.md` section 2 (rules 1 and 6).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_Transfer_RemoteToRemote'` passes: a tree is copied from `sshd-main` to `sftpgo` and back with both connections at their session limits; content is identical; with a 512 KiB/s `bandwidth` toxic on the destination the engine's resident memory stays within 64 MiB of baseline for 60 s (nightly variant of the same suite with `CFM_TEST_NIGHTLY=1`).
  - [x] `swift test --filter 'Integration_Transfer_CrashRecovery'` passes on Linux: the exit test kills the child engine after 20 MiB of a 64 MiB upload to `sshd-main`; a new engine instance on the same journal finishes the job once, byte-exact, with no temporary file left on the server.
  - [ ] Manual check with two SFTP connections in the two panes: F5 copies a folder from one server to the other and the transfer panel shows one job whose source and destination are both remote.
- **Out of scope**: Server-to-server transfers that bypass the Mac (deferred).
- **Result** (2027-01-01): tests only; the product needed no change. Both directions, and two jobs in opposite directions at once, use all 4 sessions of both connections. With the 512 KiB/s cap memory grew by 20 to 37 MiB in 60 s, and by 161 MiB with the window of the SFTP session removed. After the kill the new engine starts the upload from zero, as `transfers.md` section 7.2, check 4 says for a remote file that was being written. `Integration_Transfer_RemoteToRemote` is in `Tests/EngineServiceTests/` (macOS only) and `Integration_Transfer_CrashRecovery` in `Tests/SFTPBackendTests/`, because `TransferEngineTests` must not import a backend. Open: the manual check.

#### M3-T26: SMB connection type and mounting

- **Goal**: `ConnectionSpec` can describe an SMB share, and the app process can mount it, find it again and report errors; the open questions of ADR 0020 are answered.
- **Modules and files**: `Sources/VFS/` (`ConnectionProtocol.smb`, `isMountedBySystem`, the option record with `smb.share`, validation); `Sources/LocalFS/` (`NetworkShareMounter` behind a protocol, so that `AppCore` can be tested with a fake; address building, matching of mounted volumes, error mapping); `Sources/EngineService/` (`connect` refuses SMB with `unsupported` since `M3-T10`); `Tests/Servers/` (service `samba`, `CFM_TEST_SMB_MAIN`) and `scripts/test-servers`; `Tests/VFSTests/`, `Tests/ConnectionStoreTests/`, `Tests/LocalFSTests/`.
- **Depends on**: M1-T09, M3-T01, M3-T09.
- **Read first**: ADR 0020; `local-files.md` sections 12 and 12.1; `protocols.md` section 2.1; `architecture.md` sections 3 and 6; `testing.md` sections 6 (SMB table), 7 and 11; `NetFS.h` in the macOS SDK.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_VFS_Connection|Unit_App_ConnectionStore'` passes on macOS, and the `Unit_VFS_` part on Linux: an SMB connection round-trips through the store and an export; a share name with `/`, a control character, `.` or `..` is refused; an empty share name is accepted; the default port is nil.
  - [x] `swift test --filter 'Unit_Local_ShareMounter'` passes with a fake NetFS: the address is right for a port, an IPv6 literal and a share name with a space and `%`, and never holds a user name or password; a mounted volume is matched by host, port, share and user as in `local-files.md` section 12.1; every row of its error table is mapped; cancelling ends the wait once with `cancelled`, also when the completion arrives at the same time; the call does not run on the main thread.
  - [x] `scripts/test-servers up`, then `swift test --filter 'Integration_Local_SMBMount'` passes on a Mac: mount, list the seed tree, mount again without a second volume, wrong password, missing share, eject. If ADR 0020 records that a mount cannot run unattended, the suite is removed and the manual step below replaces it.
  - [ ] Manual step, with a small signed test app or the debug bundle: mount `smb://127.0.0.1:4450/cfmtest` without a password. ADR 0020 has a section "Measured results" with an answer to each of its eight questions and the macOS version. `local-files.md` section 12.1 has no **[unverified]** mark left, and `NSLocalNetworkUsageDescription` is in `scripts/Info.plist` if question 3 needs it.
  - [x] On the mounted share, in `Integration_Local_SMBMount` or in the manual step: `VolumeList` lists it as not local, a `DirectoryWatcher` made with the public initialiser reports a change after about 10 s without a local event, and `VolumeList.eject` unmounts it. With the server stopped while the share is mounted, attaching a disk image still updates the list within 1 s; if the share blocks it (`VolumeList` reads the facts of all volumes in one pass), read the volumes apart from each other. `local-files.md` section 12 has no **[unverified]** mark left.
  - [x] `grep -rln 'import NetFS' Sources` lists files of `Sources/LocalFS/` only.
- **What is left**: The questions 1 to 3 of ADR 0020 and the manual step need a person at the screen; question 3 also a server on the local network, because one on `127.0.0.1` needs no permission.
- **Out of scope**: Anything the user sees (`M3-T27`); a password field or Keychain item for SMB; mount options; NFS, AFP and Bonjour (deferred).

#### M3-T27: SMB in the editor, quick connect and the sidebar

- **Goal**: The user saves an SMB connection or types an `smb://` address, and the pane opens the share.
- **Modules and files**: `Sources/AppCore/Connections/` (the `smb://` address, opening through the mounter, state of a server row from the mounted volumes, Disconnect as Eject); `Sources/AppUI/Connections/` (the SMB fields and info banner); `Sources/AppUI/` (server row in the sidebar); the String Catalogs; the Help topic on connections; `Tests/AppCoreTests/`.
- **Depends on**: M3-T26, M3-T20, M1-T17.
- **Read first**: `ui.md` sections 2.2 and 7 (the SMB item); `local-files.md` sections 10, 12 and 12.1; `protocols.md` sections 2.1 (SMB) and 2.2; `security.md` section 7.5; DS 10.2 (row SMB).
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_QuickConnect'` covers `smb://`: host only, with share, with share and folder, with user and port, with percent-encoding; a typed password is discarded.
  - [ ] `swift test --filter 'Unit_App_ConnectionEditor'` covers the SMB fields: Share and User are optional; the controls that `ui.md` section 7 hides are absent; changing Protocol to SMB and back keeps Server and User.
  - [ ] `swift test --filter 'Unit_App_SMBConnection'` passes with a fake mounter and a fake engine: the pane goes to the initial folder in the mount, or to the top of the share when it is missing; the other pane goes to Local Folder; a cancelled sign-in keeps the location and shows no error; another error shows its message; a restored tab and a launch never call the mounter; the engine receives no `connect`; the row's state follows mount and unmount events; Disconnect uses the eject path with its queue check.
  - [ ] Manual check: the item "SMB share" of `testing.md` section 16 on the debug bundle, with the `samba` service.
- **Note from `M3-T19`**: The editor lists all common fields for SMB; `ui.md` section 7 hides "Reconnect automatically" and the session count. Test Connection is already hidden. Every provider of the pane must answer `PaneChromeProvider.isUnencrypted`; an SMB share is not marked.
- **Out of scope**: Bonjour browsing of servers; automatic reconnection of a share; Test Connection for SMB.
- **Note from `M3-T20`**: `QuickConnect` gives `unsupportedScheme` for `smb://`; `Unit_App_QuickConnect` has a case for that which changes here, and Help page `54-connect-to-a-server.md` lists the schemes. The password of an `smb://` address is removed already. `ServerStatusMark` and `RemoteConnections.state(of:)` know only the states of the engine, so a mounted share needs its own.

#### M3-T28: Direct mode

- **Goal**: A connection can be told to write to the final name, for servers that forbid temporary names or renames (`transfers.md` section 6.3).
- **Modules and files**: `Sources/VFS/` (the connection option), `Sources/TransferEngine/`, `Sources/AppUI/` (the editor and the offer); `Tests/TransferEngineTests/`; the app's Help.
- **Depends on**: M3-T20, M3-T21.
- **Read first**: `transfers.md` sections 6.3, 7.2 and 20.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_Transfer_DirectMode'` passes: the option is off by default and never set by the engine; an item that fails because of the temporary name or the last rename offers "Retry writing directly"; the journal marks the item as a direct partial; after a cancel no incomplete file stays; the user is told before accepting that an existing file can be lost.
- **Note from `M5-T13`**: `FTPOptions` shows the form of an option record: a missing key takes its default when decoded, and `ConnectionSpec.validate` checks the values.
- **Out of scope**: Turning the option on by itself after a failure.

#### M3-T29: Completed jobs leave the history before failed ones

- **Goal**: Many small completed jobs, such as those of a large drag to another app, do not push a failed job with its partial data out of the history.
- **Modules and files**: `Sources/TransferEngine/Journal/` (`jobsOverLimit`); `Tests/TransferEngineTests/`; `docs/transfers.md` (the retention rule).
- **Depends on**: M3-T24.
- **Read first**: `transfers.md` sections 14.2 and 24 (decision 16).
- **Acceptance criteria**:
  - [x] `swift test --filter TransferEngineTests` passes with a test in which a job that failed first is followed by 1,200 completed ones: 1,000 terminal jobs are left, the failed one is among them with its partial data, and Retry resumes it.
  - [x] With more than 1,000 jobs that did not complete, the oldest of them leave, so the limit holds.
- **Result**: Done on 2027-01-02. The 100 jobs that ended last are kept in any state, because Undo reads the items of a job that has just completed.
- **Out of scope**: Another limit; one job for all items of a drag.

#### M3-T30: What the fault tests of FTP have shown about the queue and the pool

- **Goal**: A copy that is shorter than its source is found on every backend, and a lost connection costs no needless attempt.
- **Modules and files**: `Sources/TransferEngine/Execution/`; `Sources/EngineService/Pool/`; `Tests/TransferEngineTests/`, `Tests/EngineServiceTests/`; `docs/transfers.md`, `docs/protocols.md` section 2.3.
- **Depends on**: M5-T12.
- **Read first**: `transfers.md` sections 5, 8 and 9; `protocols.md` section 2.3.
- **Acceptance criteria**:
  - [x] The verification level `size` compares the finished file also with the size that the source reported, not only with the bytes read: a source that ends early fails the item, and a source that has grown or has no known size does not.
  - [x] The pool does not give out an FTP session again that is known to be lost, as after a `522` or after `serverBusy` for a passive port. `Fault_FTP_Pool` then counts one failed attempt instead of two.
- **Out of scope**: Watching an idle session for its loss.
- **Result** (2027-01-02): the size is compared before `finish()`, so a source that ends early leaves a file that was to be replaced. A move is checked also at the level `none`. `BackendSession.isLost` tells the pool when it takes a session back; only FTP gives an answer.

## Milestone 4: Productivity features

**Goal.** Add the features that make the app a daily tool, on top of local and SFTP locations: folder sync (engine and UI), remote editing, batch rename, column and icon views, the inspector, the command palette, settings, shortcut presets including the Commander-like preset, search and the remaining menu commands.

**Exit criteria.**

- [ ] `swift test --filter 'Unit_Sync_|Unit_Transfer_RenameBatch|Unit_App_'` passes.
- [ ] `scripts/test-servers up` then `swift test --filter 'Integration_Sync_'` passes.
- [ ] Manual check: synchronise a local folder with an SFTP folder (one-way), change one file on each side, compare again; the preview shows exactly those two differences; run it; a third compare shows no differences.
- [ ] Manual check: every row of the shortcut table in `ui.md` section 3.1 has an enabled or correctly disabled menu item, and the Commander-like preset can be selected in Settings.

#### M4-T01: `SyncEngine`: plan model and comparison

- **Goal**: Two trees are compared into a plan of per-entry actions, honouring timestamp precision, case rules and name normalisation.
- **Modules and files**: `Sources/SyncEngine/` (`SyncSpec`, `SyncPlan` with header and entries, the comparison algorithm with matching by raw bytes, then case-folded, then NFC-normalised names; comparison by size and time, size only, or checksum; progress and cancellation); the sync payload types in `Sources/EngineProtocol/`; `Tests/SyncEngineTests/`.
- **Depends on**: M2-T15.
- **Read first**: `transfers.md` sections 18.1, 18.2, 18.3, 9.7 and 24 (decision 20); `architecture.md` sections 3 (rules for `SyncEngine`) and 4.2; `testing.md` section 10.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Sync_Compare'` passes against `InMemoryFileSystem` pairs: identical trees give an empty plan for every capability combination; each difference kind of `transfers.md` section 18.2 is produced by a minimal example; the timestamp cases of `testing.md` section 10 (seconds against minutes or days, 2 s granularity, no year, exactly six months old) are treated as unchanged when sizes match.
  - [x] Case-insensitive against case-sensitive sides and NFC against NFD names are matched as `transfers.md` section 18.3 specifies, and a pair that differs only by case is reported as a conflict, never as two files.
  - [x] Cancelling a comparison of two 100,000-entry trees returns within 1 s; the plan never contains a path outside the two roots.
  - [ ] `CFM_PERF=1 swift test -c release --filter 'Perf_Sync_Compare'` compares two in-memory trees of 100,000 files within the P12 budget scaled for memory-only I/O (the value is recorded in `Tests/Perf/baseline.json`).
- **What is left**: Pausing, `reconnectedDuringCompare` and the retries came with `M4-T03`. A name that a server stores in another encoding than UTF-8 does not match the same name in UTF-8; no task has this yet (proposed under `M4-T03`).
- **Out of scope**: Modes and exclusions (`M4-T02`); execution (`M4-T03`).

#### M4-T02: `SyncEngine`: modes, exclusions, edge cases and properties

- **Goal**: One-way, mirror and two-way modes, exclusions and the documented edge cases produce correct plans, shown by property tests.
- **Modules and files**: `Sources/SyncEngine/` (mode rules, the default and fixed exclusion lists, `includeHidden`, destinations that cannot set modification times, the 60 s rule, the daylight-saving rule for zone-less times, refined `stat` for coarse times, symbolic links); `Tests/SyncEngineTests/`.
- **Depends on**: M4-T01.
- **Read first**: `transfers.md` sections 18.1, 18.4, 18.5 and 22 (sync items); `testing.md` section 10.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Sync_Properties'` passes with 500 seeds per property (seed printed on failure): the six properties of `testing.md` section 10, with plan execution simulated by applying the plan to the in-memory trees.
  - [x] `swift test --filter 'Unit_Sync_EdgeCases'` passes: clock skew of 5 minutes either way and of exactly 1 hour never deletes a file, and never overwrites a file that is newer by more than the skew, except in Mirror, where the source wins; a destination that cannot set times treats an equal-size pair with a later destination time as identical; excluded entries appear in no count and are never deleted by Mirror; a file replaced by a directory; symbolic links on one side only.
  - [x] With `CFM_TEST_NIGHTLY=1` each property runs 20,000 seeds.
- **Decided by the product owner (2027-01-01)**: the newer time wins, also when a server's clock may be wrong; sync does not ask. The second criterion was reworded for that: a file that was changed on a server carries the clock of the server, so a file that is newer by less than the skew looks older, and nothing in two listings can tell. The tests pin both sides of that limit.
- **What was built**: the modes, the exclusions, the reasons (`PlanReason`) and the counts. `M4-T03` carries a plan out.
- **Out of scope**: Scheduling or remembering earlier runs (deferred).

#### M4-T03: Sync execution and engine messages

- **Goal**: A reviewed plan runs as one job group through `TransferEngine`, revalidated item by item, and the app can start comparisons and page through plans over XPC.
- **Modules and files**: `Sources/SyncEngine/Execution.swift` (the `syncExecution` operation, overrides, per-item revalidation, deletions through trash where available); `Sources/EngineService/Sync/` (`syncCompare` with `syncCompareProgress` events and `cancelRequest`, `syncPlanPage` with pages of 500, `discardSyncPlan`, plan storage and expiry); `Sources/EngineClient/`; `Tests/SyncEngineTests/`.
- **Depends on**: M4-T02, M3-T21.
- **Notes from `M4-T02`**: (1) A `typeMismatch` with a copy action means: delete the item on the destination, then copy. (2) An override must never delete an entry with the reason `containsExcluded` or `nameEncoding`. (3) Copying or deleting a folder that is one entry must apply the exclusions again, and must stop if an excluded item has appeared in it since the comparison. (4) Links that the destination cannot hold are left out of a copied folder.
- **Read first**: `transfers.md` sections 2.1 (`syncExecution`), 18.2, 18.5, 18.6 and 23; `architecture.md` section 5.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Sync_Execution'` passes (the dry run is the comparison with its plan; there is no other): executing a one-way plan and comparing again yields an empty plan; executing the same plan twice equals executing it once; an entry that changed or disappeared between compare and execute is skipped with a reason and nothing else is affected; a dry run changes nothing.
  - [x] `swift test --filter 'Integration_Sync_LocalToSFTP'` passes against `sshd-main` on macOS and `Integration_Sync_SFTPToSFTP` against `sshd-main` and `sftpgo` on Linux: one-way, mirror and two-way runs on a seeded tree end with an empty plan. (Both suites pass on macOS, 2027-01-01, and the second on Linux arm64, 2027-01-02.)
  - [x] A test in the `XPC` plan (`XPC_Engine_SyncPlan`) starts `syncCompare` on two debug in-memory connections, pages a 2,000-entry plan in four pages, and frees it with `discardSyncPlan`.
- **What was built**: `SyncPerformer` looks at each item again just before it acts; the journal (schema 4) keeps what the comparison found, so a sync goes on after a crash. A comparison waits while its pool connects again. The engine holds a plan until it is discarded, has become a job or its session ends; a cancel that crosses the finished plan frees it too. The queue refuses an item of a sync that carries nothing to compare with.
- **What is left**: SFTPGo makes no links although `symlinks` is true for it, so a sync that copies a link there fails that item with `unsupported`. Sync has run with local folders and SFTP only. On an FTP server without `MLST` a listing has the time of `LIST` in a zone that it does not name, and `stat` that of `MDTM` in UTC; the look before each action accepts a difference that can only be a zone offset (`transfers.md` section 18.6). Integration tests with FTP are noted under `M5-T13` and `M6-T14`. The XPC part of `XPC_Engine_CrashRelaunch` takes more than its 2 s when the Mac is busy (2.0 to 5.5 s seen), also on branches without this task; alone it passes in most runs. One measurement in a debug build, 100,000 items: 7.3 s from the plan to a saved job, 3.8 s to open the journal again; there is no gate for it. A name in another encoding than UTF-8 does not match the same name in UTF-8, and no task has this. Proposed: "M4: match names in another encoding" (the comparison matches by decoded text when a connection has a set encoding; Mirror then needs the reason `nameEncoding` only for names that cannot be decoded; it follows the work that first reads the encoding option of a connection).
- **Out of scope**: The UI (`M4-T04`).

#### M4-T04: Folder sync window and presets

- **Goal**: The user sets up, compares, reviews and runs a sync in its own window, and can save and rerun presets.
- **Modules and files**: `Sources/AppCore/Sync/` (`SyncSessionModel` with the three steps, per-row overrides, the "may have changed" rule after 10 minutes or a reconnect); `Sources/ConnectionStore/` (sync preset model and persistence); `Sources/AppUI/Sync/` (the `WindowGroup(id: "sync")` scene, setup form, progress, preview `Table`, Save as Preset, the Server, Sync Presets submenu); `Tests/AppCoreTests/`.
- **Depends on**: M4-T03.
- **Note from `M4-T02`**: the preview needs a text for every `PlanReason`. For `containsExcluded` it says that the folder stays because it holds excluded items, for example a `.DS_Store`; no count shows it. An empty source folder makes Mirror delete everything on the destination, so the confirmation must say so.
- **Notes from `M4-T03`**: (1) A skipped item carries `changedSinceComparison`, `excludedItemAppeared` or `overrideRefused` in its warnings; each needs a text. (2) Done: `Job.syncFolders` names the two folders of a sync, so eject asks about it. (3) A plan can be read, discarded and submitted by whoever knows its id, which is random and goes only to the session that asked; a second window of the app needs nothing more.
- **Read first**: `ui.md` sections 1.2, 9.3, 13 (question 7) and 14 (D3); `transfers.md` sections 18.1, 18.2 and 18.6; DS 13.1, 13.2 and 13.3; mockup `07-folder-sync.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_SyncSession'` passes with a fake engine: Setup builds the `SyncSpec` from two `Location`s and the options of DS 13.1; Compare sends `syncCompare` and Stop sends `cancelRequest`; Run is impossible without a preview; overrides edit only the model's copy and are sent with the job; a preview older than 10 minutes or made before a reconnect sets the "may have changed" flag; running a preset starts at Compare.
  - [x] `swift test --filter 'Unit_App_SyncPresets'` passes: presets round-trip through `ConnectionStore` and contain no secret.
  - [ ] Manual check (the milestone's first exit check): the run appears in the transfer panel as one group.
  - [ ] The preview of a plan with 10,000 rows scrolls and changes a row's action without a main-thread block above 100 ms. The SwiftUI `Table` failed this, so it is an `NSTableView` (`ui.md` section 14, D3). Changing an action meets it (10 ms at most). Scrolling is open: in a debug build on a busy Mac (2027-01-02) the slowest jump of one page took 94 to 193 ms, of which at most 74 ms were CPU time, and 3 of 7 strict runs of `Perf_App_SyncPreview` passed. To be repeated as a release build on an idle Mac.
- **What is left**: The manual check; the time limit on an idle Mac. A preset cannot be renamed. The paused comparison shows the number of the attempt without "of 5" (DS 13.3).
- **Out of scope**: Scheduled or background sync (deferred); CloudKit sync of presets (`M8-T01`).

#### M4-T05: Remote editing

- **Goal**: "Edit in External Editor" downloads a remote file to the cache, opens it in the chosen app, uploads on every save, and handles remote changes and crashes.
- **Modules and files**: `Sources/AppCore/RemoteEdit/` (`RemoteEditRegistry`, `RemoteEditSession` states, folder watching of the cached file, `uploadEditedFile` submission with the item's `resultSnapshot` as the next baseline, session end when the editor quits with `removeFromCache`, `edit-sessions.json` mirror, quit confirmation for pending uploads); `Sources/TransferEngine/` (the `uploadEditedFile` item with its remote-change check against the baseline snapshot); `Sources/AppUI/` (editing indicator and conflict banner); `Tests/AppCoreTests/`, `Tests/TransferEngineTests/`.
- **Depends on**: M3-T23.
- **Read first**: `transfers.md` sections 19, 15 and 24 (decision 21); `ui.md` sections 9.6 and 14 (D5); `architecture.md` section 7.4; DS 16.1; mockup `09-terminal-archive-remote-edit.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_UploadEditedFile'` passes: with an unchanged remote baseline the upload replaces the file; with a changed remote file and policy `.ask` the item enters `needsDecision`; with `.overwrite` it uploads.
  - [x] `swift test --filter 'Unit_App_RemoteEdit'` passes with a fake engine and a temporary folder: a save of the cached file submits exactly one upload job (rapid saves are coalesced as `transfers.md` section 19 states); the session moves through downloading, watching, uploading and back; a vanished cache entry ends the session with the documented error; sessions are restored from `edit-sessions.json` after a simulated crash; an edit copy with unsent changes is not deleted at quit.
  - [ ] Manual check: press F4 on a text file on the SFTP server, change and save it in TextEdit twice; the transfer panel shows two uploads and `ssh … cat` shows the final content.
- **Note from `M3-T23`**: the cache knows one purpose for each file, and `removeFromCache` does not say whose end it is, so closing Quick Look on a file that is also open in an editor would delete the unchanged edit copy. Settle it like this: the record of an entry holds the set of its purposes, a fetch adds its own, and `removeFromCache(Location, purpose:, discardingChanges:)` takes one away. The folder goes when none is left and the copy has no unsent changes, or the request says that they are to be discarded. A fetch for editing is shown in the queue: when it ends early, wait for the clean-up of its job before the folder is removed (`JobHost.download` waits only for the cancel there), and remove its failed job, or Try Again in the panel would write into the cache when nobody waits for the file.
- **What is left**: Compare in the conflict banner; the Remote Edits group of the Transfers panel; a notification when an upload fails while the app is in the background; an editor for a type of file (one for all types can be chosen in Settings); who changed the file on the server.
- **Out of scope**: Text diff for conflicts, locks and conditional writes (deferred).

#### M4-T06: Batch rename in the engine

- **Goal**: A `renameBatch` job renames many entries in one directory safely, including swaps and chains, with undo for local folders.
- **Modules and files**: `Sources/TransferEngine/Execution/RenameBatch.swift` (ordering, two-phase renames through temporary names for cycles, the `renamedToTemp` step for recovery, partial-failure reporting); `Sources/AppCore/Undo/` (reverse batch for local folders); `Tests/TransferEngineTests/`.
- **Depends on**: M2-T24.
- **Read first**: `transfers.md` sections 20.1, 20.2, 20.3, 20.4 and 24 (decision 22); `architecture.md` section 4.4 (`atomicRename`, `caseSensitive`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Transfer_RenameBatch'` passes: a swap (a to b, b to a) and a chain (a to b, b to c, c to a) complete with one temporary name per cycle; a case-only rename on a case-insensitive file system works; a failure in the middle leaves every entry under its old name, its new name or a `.cfm-` temporary name that recovery resolves; recovery from an interruption at every step ends with either all planned names or the journal's record of which pairs were done.
  - [x] `swift test --filter 'LocalDisk_Transfer_RenameBatch'` passes on case-sensitive and case-insensitive APFS images with 10,000 entries, and Undo restores every original name.
- **Notes**: `plannedItems` still makes one rename item per pair. `RenamePlan` (`Sources/TransferEngine/Scheduler/`) gives their order and `RenameBatch` carries one out. Undo needed no change in `Sources/AppCore/Undo/`. Open: not run on Linux or against a real server; after a cancel that takes a cycle back, items already renamed still read `done` in the journal.
- **Out of scope**: The rule editor and preview (`M4-T07`).

#### M4-T07: Batch rename UI

- **Goal**: "Rename Items…" shows a rule list and a live preview, flags problems, and submits one job.
- **Modules and files**: `Sources/AppCore/BatchRename/` (`BatchRenameModel`, the rule types of DS 14 as pure functions, problem detection: duplicate, exists in folder, invalid character, too long); `Sources/AppUI/BatchRename/` (the sheet); `Tests/AppCoreTests/`.
- **Depends on**: M4-T06.
- **Read first**: `ui.md` section 9.4; `transfers.md` sections 20.1 and 24 (decision 22); DS 14; mockup `08-batch-rename.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_BatchRename'` passes: each rule of DS 14 with the examples the design spec gives; rules compose in list order; numbering follows the pane's current sort order; problems are detected with `Capabilities.caseSensitive` and disable the default button; Apply submits one `renameBatch` job with every pair.
  - [x] The preview for 10,000 selected items computes visible rows first, runs off the main actor and finishes within 1 s (`CFM_PERF=1 swift test -c release --filter 'Perf_Local_BatchRenamePreview'`).
  - [ ] Manual check: select 5 files, open Rename Items… (⌃⌘R), add a "Replace Text" rule and a "Number" rule, apply; the pane shows the new names and Undo restores them.
- **Notes**: Open: the offline banner of DS 14. While the sheet is up no question of a server can be shown, so a rename that needs a new login waits until Cancel or Stop.
- **Out of scope**: A pattern language (not in v1).

#### M4-T08: Column view

- **Goal**: View as Columns shows one table per folder level with a preview column, each column loading and failing independently.
- **Modules and files**: `Sources/PaneUI/Columns/` (`ColumnViewController` with its own horizontal scroll view of single-column `NSTableView`s, one `ListingModel` per column, the preview column); `Sources/AppCore/` (column chain in `TabModel`); `Tests/PaneUITests/`.
- **Depends on**: M1-T15.
- **Read first**: `ui.md` sections 2.3, 2.6 and 14 (D2); DS 9.1; mockup `02-views-and-inspector.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ColumnView'` passes with off-screen views: selecting a folder appends a column with its own listing; selecting a file shows the preview column; ← and → move between columns; an error in one column leaves the others usable; switching to list view and back keeps location and selection.
  - [x] `swift test --filter 'Unit_App_ViewModeSwitch'` passes: with 100,000 rows loaded, each view mode is switched to and back 20 times in a child process whose memory is capped at 1 GB and whose time is capped at 60 s. Replacing the `documentView` of a populated table twice hung and grew to 9.4 GB in spike S14; each view mode therefore has its own scroll view, which is removed as a whole. `M4-T09` adds the icon view to this test.
  - [x] Selection, type-select, drag and drop, context menu and Quick Look behave as in list view (the shared tests of `M1-T15` and `M2-T23` are parameterised over the view mode, `fileViewModes` in `Tests/PaneUITests/`).
  - [ ] Manual check: ⌘3 switches to columns in a folder four levels deep; the scroll view shows the last columns and resizing a column divider works. Then: click a file, expected: a preview with its thumbnail; click a folder in the first column, expected: the columns after it go and the path bar follows; scroll sideways with two fingers over a column, expected: the columns move, and up and down only that column.
- **Out of scope**: Tree expansion in list view (deferred).

#### M4-T09: Icon view

- **Goal**: View as Icons shows entries in a collection view with thumbnails for local items and type icons for remote items.
- **Modules and files**: `Sources/PaneUI/Icons/` (`IconViewController` with `NSCollectionView`, fixed item size, its own scroll view, the flow layout (kept after S14), thumbnails generated for visible local items only, `insertItems` in `performBatchUpdates`); `Tests/PaneUITests/`.
- **Depends on**: M1-T15, M0-S14.
- **Read first**: `ui.md` sections 2.3, 2.6 (last bullet) and 6 (thumbnails); ADR 0003 ("Spike result"); DS 9.1 and 8.4; mockup `02-views-and-inspector.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_IconView'` passes with an off-screen collection view: after any sequence of listing changes the item count and names equal the model's `order`; selection by name survives inserts and re-sorts; a remote entry never triggers a fetch for a thumbnail (asserted with a fake engine).
  - [ ] `CFM_PERF=1 swift test -c release --filter 'Perf_App_IconView'` passes: with the 100,000-entry generator folder and an off-screen collection view, loading and a scripted scroll through the whole folder show no main-thread block longer than 100 ms (the median is recorded in `Tests/Perf/baseline.json`). Inserting 1,000 items at scattered places took 38 to 139 ms in spike S14; if a batch exceeds 100 ms, batches are split. (On an M3 six of seven strict runs passed, and one had a single block of 101.6 ms while the Mac was busy. The medians are not in `baseline.json` yet: they wait for a quiet reference Mac.)
  - [x] `Unit_App_ViewModeSwitch` covers the icon view.
  - [ ] Manual check: ⌘1 switches to icons; ⌘+ and ⌘− change the icon size; image files in a local folder show thumbnails within 1 s of becoming visible.
- **Differs from the text above**: a batch of more than 100 items reloads the view and is not split. Splitting would only spread the time, up to 259 ms for 14,000 items, and a reload takes at most 16 ms.
- **Done in `M2-T23`**: drag and drop, as for `M4-T08`. A click that would take items out of the selection (on one of several selected items, or ⌘-click on a selected one) acts when the mouse goes up, so that all of them can be dragged.
- **More manual steps**: draw a frame with the mouse from an empty place, also with ⇧ and ⌘; make the window narrower while scrolled down, expected: the same items stay in view; choose ⌘+ in list view, expected: larger text.
- **Out of scope**: Remote thumbnails (deferred).

#### M4-T10: Inspector, folder sizes and attribute changes

- **Goal**: The inspector shows details of the selection, calculates folder sizes on request, and changes permissions, the locked flag and tags through jobs.
- **Modules and files**: `Sources/AppCore/Inspector/` (`InspectorModel`: none, one or many selected; lazy `stat`; `measureTree` with cancellation and per-session cache; attribute edits as `setAttributes` jobs with revert on failure); `Sources/AppCore/Models/` (`WindowModel.inspectorVisible`); `Sources/AppUI/Inspector/` (`InspectorView` in `.inspector`); Get Info and Calculate Size commands; `Tests/AppCoreTests/`.
- **Depends on**: M2-T22.
- **Read first**: `ui.md` sections 2.4 (folder sizes), 9.8 and 17 (decision 12); `local-files.md` sections 6, 7 and 16 (decision 11); `architecture.md` sections 4.3 (`AttributeChanges`), 4.4 and 5 (`measureTree`); DS 2.4; mockup `02-views-and-inspector.html`.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_Inspector'` passes with a fake engine: no selection shows the current folder, one item its details, several a summary; values in the `Entry` show at once and `stat` values fill in later; permission controls are enabled only when `Capabilities.posixPermissions` is true and the connection is connected; a change submits one `setAttributes` job and the control reverts with an inline reason when the job fails; Calculate Size sends `measureTree`, shows the total, keeps it for the session and drops it on refresh.
  - [ ] `swift test --filter 'LocalDisk_Transfer_SetAttributes'` passes: mode bits, the locked flag and tags change on disk through a job; `owner` yields `unsupported`.
  - [ ] Manual check: ⌥⌘I opens the inspector; changing "Others: Read" on an SFTP file changes the mode shown by `ls -l` on the server.
- **Differs from the text above**: Calculate Size opens the inspector, which shows the total. The Size column (`ui.md` section 2.4) does not show it yet.
- **What is left**: changing the Modified date (`ui.md` section 9.8); undo of attribute changes, because `previousAttributes` does not record the locked flag and tags (`transfers.md` section 6.7).
- **More manual steps**: change a tag and the locked flag of a local file, expected: Finder shows the same; make the window narrower, expected: first the inspector goes, then the sidebar, and both come back; choose File › Calculate Size for a large folder and press Esc, expected: the count stops.
- **Note from `M2-T22`**: Move to Other Pane refuses a move between two volumes, because a folder would lose its extended attributes, ACL, tags and creation date. When the contract has an operation for them, remove the check in `FileCommandsModel`.
- **Out of scope**: Editing ACLs, owner or group, and applying to enclosed items (deferred).

#### M4-T11: Command palette

- **Goal**: ⇧⌘P opens a palette that finds commands, connections, favourites, recent folders and open tabs, and completes paths.
- **Modules and files**: `Sources/AppCore/Palette/` (`PaletteModel` with ranking over the three sources, path mode with a 150 ms debounce and cancellation of the previous `list`); `Sources/AppUI/Palette/` (borderless child `NSPanel` with glass background and a hosting view); `Tests/AppCoreTests/`.
- **Depends on**: M3-T20.
- **Read first**: `ui.md` sections 9.10 and 13 (question 10); DS 19.2; mockup `13-command-palette-and-menus.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Palette'` passes: every `Command` is listed with title, binding and state, disabled ones with their reason; typing `/` or `~` switches to path mode, which lists the parent folder 150 ms after the last keystroke (injected clock) and cancels the previous call; running a result performs the same `Command` as the menu item; ⌘↩ runs it in the other pane.
  - [ ] Manual check: ⇧⌘P, type "hid", Return toggles hidden files; ⇧⌘P, type `~/Doc`, Return navigates to Documents; Esc closes the palette and focus returns to the file view.
- **Out of scope**: Searching file contents or remote trees.
- **Note from `M3-T20`**: `Command.connect(id)` opens a saved connection in the active pane, and `RemoteConnections.saved` lists them in the order of the Connections window. Path completion on a server that is not connected must not ask the engine: check `FileSystemID.isReachable(through:)`.
- **Left**: the manual check, and a look at the glass, at Reduce Transparency and at VoiceOver, have not been done by a person; the tests never put the panel on the screen.

#### M4-T12: Settings window

- **Goal**: The Settings scene exposes every v1 setting, each applied immediately, including the known-hosts manager.
- **Modules and files**: `Sources/AppCore/Settings/` (`SettingsModel` over `UserDefaults` with typed keys and defaults, which sends `updateSettings(EngineSettings)` when a setting of the engine changes); `Sources/AppUI/Settings/` (tabs and contents of DS 18.1 with the differences of `ui.md` section 14; the "Manage Known Hosts…" button in the Connections tab and its sheet, with `KnownHostsModel` in `Sources/AppCore/Settings/` backed by `listKnownHosts` and `forgetKnownHost(entry)`, as `ui.md` section 9.11 specifies); wiring of existing consumers (conflict default, transfer sessions default, speed limit, quarantine switch, spring-loading delay, preview threshold, "New windows open with", density, active-pane emphasis); `Tests/AppCoreTests/`.
- **Depends on**: M3-T20.
- **Read first**: `ui.md` sections 9.9, 9.11 (Manage Known Hosts), 13 (questions 1, 3, 11, 14) and 14 (D4, D5); `security.md` sections 6.3 (Forget) and 15; `protocols.md` section 2.1 (the three application-wide settings); DS 18.1; mockup `11-settings.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_Settings'` passes: every setting of DS 18.1 that `ui.md` section 14 keeps has a typed key with the documented default; the removed "keep local copies for" setting does not exist; settings the "Secure defaults" table of `security.md` section 15 marks as not changeable are shown read-only or absent; a change is observed by its consumer without relaunch (one test per consumer listed above, using fakes); a change of any field of `EngineSettings` sends one `updateSettings` with all of them. `swift test --filter 'Unit_App_KnownHosts'` passes with a fake engine: opening the sheet sends `listKnownHosts`; Forget sends one `forgetKnownHost(entry)` per selected row and reloads.
  - [ ] Manual check: Settings (⌘,) shows the tabs of DS 18.1; changing "When a file exists" to Skip makes the next conflicting copy skip without a sheet; Settings, Connections, Manage Known Hosts… lists `127.0.0.1` with port 2201 after an SFTP connection to the native server of `scripts/test-servers up --native` was trusted, and Forget removes the row; the next connection shows the host-key sheet again.
- **Note from `M3-T07`**: The engine answers `listKnownHosts` and `forgetKnownHost(entry)` already.
- **Note from `M4-T16`**: Settings › Appearance has a switch for the parent folder row, for the value that View › Show Parent Folder Row changes.
- **Note from `M5-T13`**: the setting "warn before unencrypted FTP and HTTP" does not exist yet and the app always warns; `PromptCoordinator` is the place that has to read it. The engine raises `keepAliveSeconds` below 1 to 1, because 0 would send `NOOP` without a pause; the Settings window should not offer such a value.
- **Out of scope**: The Shortcuts tab's recording UI (`M4-T13`); onboarding (`M9-T01`).
- **What is left**: the settings of DS 18.1 without a reader, which `ui.md` section 9.9 lists; each comes with the feature that reads it. The window has the tabs General, Appearance, Panes, Transfers, Connections, Editing and Shortcuts; Terminal comes with the terminal tasks.
- **Note from `M3-T20`**: the 30 s after which a pane that becomes active is read again is the constant `PaneFolder.longInactivity`. It is no setting. The reconnect banner shows the attempt number without a total, so a changed `reconnectAttempts` needs no change in it.

#### M4-T13: Shortcut presets and customisation

- **Goal**: The user can choose the CleanerFiles, Finder-like or Commander-like preset and rebind any command.
- **Modules and files**: `Sources/AppCore/Commands/` (the two additional presets, overrides stored under `shortcuts.preset` and `shortcuts.overrides`, conflict detection, Restore Defaults, the Commander-like Space and Insert behaviour); `Sources/AppUI/Settings/Shortcuts/` (list, chord recorder, inline conflict message); `Tests/AppCoreTests/`.
- **Depends on**: M4-T12.
- **Read first**: `ui.md` sections 3.1, 3.2, 3.3 and 13 (question 2); DS 18.1 (Shortcuts); `design/open-questions.md` section 2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_KeyBindings'` passes for all three presets: Finder-like equals Cleaner without the bare function keys F2 to F8; Commander-like applies each row of the table in `ui.md` section 3.3; the effective table is preset overlaid with overrides; an empty override array unbinds; recording a used chord reports the conflict and replaces on confirmation; reserved system chords are refused.
  - [x] `swift test --filter 'Unit_App_PaneKeyboard'` passes with the Commander-like preset: Space toggles the row at the focus row and moves the focus row down; Insert does the same; a plain arrow still replaces the selection.
  - [ ] Manual check: select Commander-like, press F3 on a file (Quick Look opens), press Space on three rows (three rows are selected), then Restore Defaults returns Space to Quick Look. The shortcuts of all three presets can be typed on a Swedish keyboard layout.
- **Out of scope**: A cursor-and-marks selection mode (deferred).
- **Note**: `Selection.toggleFocusRow` does nothing until the focus row has been used, so without a change the first Space in the Commander-like preset would mark nothing.
- **Note from `M1-T20`**: the Keyboard Shortcuts topic of the Help is built from the default table when the Help is first opened. It has to be built again when the shortcuts change.
- **What is left**: the manual check. The shortcuts of the commands whose menu items macOS provides (Copy, Undo, Quit and others, `ui.md` section 3.3) cannot be changed.

#### M4-T14: Search and Filter in Pane

- **Goal**: ⌘F searches by name in the current local folder and below; ⌥⌘F filters the current listing.
- **Modules and files**: `Sources/AppCore/Search/` (`NSMetadataQuery` search scoped to the pane's directory, the enumeration fallback with its limits, results as a flat listing with a Path column, the 10,000-result cap; the filter on `order`); `Sources/AppUI/` (toolbar search field, scope bar with "This Folder"; a tag chosen in the sidebar, which `M1-T17` only lists, shows the items with that tag, `local-files.md` section 7); `Sources/PaneUI/` (filter field); `Tests/AppCoreTests/`.
- **Depends on**: M1-T16.
- **Read first**: `local-files.md` section 8; `ui.md` sections 2.4, 3.4 (search and filter fields) and 5 (search bullet; follow `local-files.md` and `architecture.md` section 4.4: there is no engine search request in v1); DS 9.1.
- **Acceptance criteria**:
  - [x] `swift test --filter 'LocalDisk_Local_Search'` passes: in a folder Spotlight does not index (a disk image with indexing off) the fallback finds names ignoring case and diacritics, skips package contents and hidden entries unless shown, and stops after 200,000 entries or 10 s with "Search incomplete" (injected limits).
  - [x] `swift test --filter 'Unit_App_Filter'` passes: the filter changes `order` only, causes no listing, and "No results" is reported when nothing matches; Esc clears it.
  - [x] ⌘F is disabled with a reason in a remote pane (`Unit_App_Commands`).
  - [x] Choosing a tag in the sidebar shows the items with that tag as a flat listing with a Path column (`local-files.md` section 7).
  - [ ] Manual check: ⌘F in the home folder, type "readme"; results appear within 500 ms with a Path column and update while the query gathers. Also open for a person: a text with no match in the home folder; a real tag, also on a Mac that is not in English; real keys in both fields; ⌘F in a narrow window and around the customise-toolbar sheet.
- **Out of scope**: Content search, "This Mac" scope, saved searches, remote search (deferred).

#### M4-T15: Remaining menu commands

- **Goal**: Every command of the default shortcut table that no earlier task implemented works or is disabled with a reason.
- **Modules and files**: `Sources/AppCore/Commands/` (Select by Pattern, Invert Selection, Deselect All, Copy URL, Open With, Share…, Swap Panes, Equalise Panes, Move Tab to Other Pane, Move Tab to New Window, Show Previous and Next Tab, Focus Next and Previous Region, Pause All and Resume All Transfers, Clear Completed, Bigger and Smaller, Customise Toolbar); `Sources/AppUI/`, `Sources/PaneUI/` as needed; `Tests/AppCoreTests/`.
- **Depends on**: M4-T13.
- **Read first**: `ui.md` sections 2.1, 3.1, 3.4 and 9.10; DS 19.1 and 6.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_CommandCoverage'` passes: for every `Command` case, `perform` has an implementation that changes a model or submits a request (a table in the test lists each case and its observable effect), except the cases owned by later milestones (Extract Here, Extract to Other Pane, Open Terminal Here), which return a disabled state with a reason.
  - [x] `swift test --filter 'Unit_App_SelectByPattern'` and `swift test --filter 'Unit_App_FocusRegions'` pass: Select by Pattern supports `*` and `?` and reports the number of matches; Focus Next Region cycles sidebar, first pane, second pane, bottom panel and inspector, skipping hidden regions (`M1-T17` builds it for the sidebar and the two panes).
  - [ ] Manual check: drag a tab out of a pane to create a new window; ⌘U swaps the panes' contents; Share… opens the system share picker for a local file.
- **Out of scope**: Commands of milestones 7 and 8.
- **Note from `M3-T20`**: Copy URL joins the menu of the badge (`PathBarViewController.showConnectionMenu`).
- **Done first** (2027-01-02): Copy, Move and Prepare to Other Pane, Cut, Paste and Move Item Here with folders on servers, which `M2-T22` left to milestone 3 and no task there had. Not tried in the app with a real server.
- **Left**: the manual check has not been done by a person; the tests open no share picker and drag no tab with a real mouse, and cannot tell whether a click on an empty part of the inspector leaves the keyboard with the files, as it should. Synchronise Folders… and Sync Presets wait for `M4-T04`, and Show Terminal for milestone 8; the test expects them disabled until then.

#### M4-T16: Parent folder row

- **Goal**: A setting, off by default, puts a row named ".." at the top of each pane that is not at the root (product owner, 2026-12-29).
- **Modules and files**: `Sources/AppCore/Settings/` (one app-wide `UserDefaults` value, observed by every window); `Sources/AppCore/Commands/` (View › Show Parent Folder Row, with a tick and no default shortcut); `Sources/PaneUI/FileView/`, `Sources/PaneUI/` for the icon view; the Help; `Tests/AppCoreTests/`, `Tests/PaneUITests/`.
- **Depends on**: M1-T16, M4-T09, M4-T14.
- **Read first**: `ui.md` sections 4, 5 and 9.9; DS 8, 18.1 and 19.1.
- **Rules**:
  - The row is there in list and icon view, also in an empty folder, on local disks and on servers. It is not there at the root of the location, in search and tag results, and in column view, where the parent is the column to the left.
  - It is no entry of the listing: it always comes first whatever the sort and the filter, it is in no item count, and Select All, type to select, dragging, Quick Look and every file command leave it out.
  - A double-click on it, or Return or ⌘↓ while it has the focus, does what Enclosing Folder does. ↑ from the first item reaches it, and the selection is then empty.
  - VoiceOver reads it as "Enclosing folder" with the name of that folder.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ParentRow'` passes: the rules above for the root, a folder, an empty folder, a search and each view mode; a change of the setting reaches every open pane at once, causes no listing and keeps the selection and the scroll position; the value is still there after a relaunch.
  - [x] Going up through the row selects the folder that was left, as Enclosing Folder does.
  - [ ] Manual check: turn it on in the View menu; both panes show ".." at once; use it with the mouse and with the keyboard in list and icon view; at the root of the startup disk it is gone (at the top of another disk it leads to `/Volumes`, as Enclosing Folder does); four quick clicks on it go up two folders.
- **Out of scope**: Dropping items on the row (done in `M2-T23`, with the same check for one volume as Move to Other Pane); the switch in Settings › Appearance, which `M4-T12` adds for the same value.

#### M4-T17: One way to follow a submitted job

- **Goal**: One helper in `TransferQueueModel` tells whoever has submitted a job how it ended. `FileCommandsModel`, `InspectorModel`, `UndoModel` and `BatchRenameModel` each do this themselves now.
- **Modules and files**: `Sources/AppCore/Transfers/TransferQueueModel.swift` and the four models; `Tests/AppCoreTests/`.
- **Depends on**: M4-T07.
- **Acceptance criteria**:
  - [ ] The helper reports an end exactly once: the job's state, or "unknown" for a job that left the queue before anybody saw its row, also when the end comes before the reply to the submit.
  - [ ] While the queue is out of reach (`isOutOfReach`) it reports nothing and goes on once the queue can be read again. Rename Items… then stays open, where it closes without a word today.
  - [ ] The existing tests of the four models pass unchanged.
- **Out of scope**: Any change of what the user sees, apart from the sheet that stays open.

## Milestone 5: FTP and FTPS

**Goal.** Add `FTPBackend`: plain FTP, explicit FTPS and implicit FTPS on SwiftNIO with the forked swift-nio-ssl, including reply parsing, the control state machine, listing parsers with their corpus, passive and active data connections, TLS session reuse, the `FileSystem` mapping, the certificate trust flow shared by all TLS backends, and the FTP test servers.

**Exit criteria.**

- [ ] `swift test --filter 'Unit_FTP_|Transcript_FTP_'` passes on macOS and Linux.
- [ ] `scripts/test-servers up` then `swift test --filter 'Integration_FTP_'` passes, including `Integration_FTP_Conformance` and `Integration_FTP_SessionReuse`.
- [ ] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_FTP_'` passes.
- [ ] Manual check: connect to `ftpes://127.0.0.1:2127` (self-signed); the certificate sheet appears with Cancel as default; after Continue the listing appears and a 100 MB upload and download complete.

#### M5-T01: Add SwiftNIO and the forked swift-nio-ssl

- **Goal**: `FTPBackend` builds against pinned SwiftNIO and our swift-nio-ssl fork, and the fork's session API works.
- **Modules and files**: `Package.swift` (apple/swift-nio pinned with `exact:`, the fork pinned to a revision; both used by `FTPBackend` only); `Package.resolved`; `Sources/FTPBackend/TLS/` (a thin wrapper around `configureSessionResumption(offering:onNewSession:)` and `resumedSession`); `Tests/FTPBackendTests/`.
- **Depends on**: M0-S3 (the fork), M1-T01.
- **Read first**: ADR 0007 (including "Spike result"); ADR 0016 (decision 9 and the result of S8); `protocols.md` section 6.1; `architecture.md` section 3 (third-party dependencies).
- **Acceptance criteria**:
  - [x] `swift package show-dependencies` lists exactly swift-nio, the fork and their transitive packages; `git diff --exit-code Package.resolved` is clean after `swift package resolve`.
  - [x] `swift test --filter 'Unit_FTP_TLSSession'` passes: two in-process NIO TLS connections to a local NIO TLS server, the second offering the first one's session, complete with an abbreviated handshake (TLS 1.2) and with a resumed session (TLS 1.3).
  - [x] The same suite checks the in-process TLS server: its context keeps the default server caching, and the resumptions above work in that mode.
  - [x] No module other than `FTPBackend` imports NIO (`grep -rln 'import NIO' Sources | grep -v '^Sources/FTPBackend/'` prints nothing).
  - [x] The package builds on Linux arm64. This is the first Linux build of the fork; S8 built only release 2.39.1 with the S3 patch.
- **Out of scope**: Any FTP logic. If S3 chose another stack, this task is rewritten from the new ADR before it starts.

#### M5-T02: `TestSupport`: scripted transcript server

- **Goal**: Protocol clients can be tested against scripted dialogues on loopback sockets, including FTP data connections in both directions.
- **Modules and files**: `Sources/TestSupport/Transcript/` (`TranscriptServer` on POSIX sockets, the transcript file format, steps that expect a line, send bytes, delay, fragment or close abruptly; a second listener for data connections, including the case in which the fake server dials the client); `Sources/TestSupport/Fixtures/transcripts/`; `Tests/TestSupportTests/`.
- **Depends on**: M1-T07.
- **Read first**: `testing.md` sections 4.3 and 5 (rows `Transcript_FTP_Dialects`, `Transcript_HTTP_Errors`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Transcript_FTP_Harness'` passes with a plain socket client: a transcript is replayed in order; an unexpected client line fails with the transcript position; fragmentation into 1-byte pieces, a delay step and an abrupt close behave as scripted; the data listener serves one passive transfer and dials out for one active transfer.
  - [ ] The server uses no third-party package and builds on Linux.
  - [x] The transcript format is documented by one annotated example file, `Fixtures/transcripts/ftp/example.transcript`.
- **Out of scope**: TLS in the transcript server (it carries plain TCP only).

#### M5-T03: FTP reply parser

- **Goal**: Control-channel replies are parsed from a byte stream into typed values.
- **Modules and files**: `Sources/FTPBackend/Control/ReplyParser.swift` (single-line and multi-line replies, `227` and `229` parsing including IPv6, `FEAT` and `MLST` fact lists, line-length limits, a NIO `ByteToMessageDecoder`); `Tests/FTPBackendTests/`.
- **Depends on**: M5-T01.
- **Read first**: `protocols.md` sections 6.2 (details list) and 6.5; `security.md` section 4.2; `testing.md` section 5 (row `Unit_FTP_ReplyParser`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_FTP_ReplyParser'` passes: single-line and multi-line replies; replies split across reads at every byte; a `226` that arrives before the `150`; `227` and `229` with IPv4 and IPv6; `FEAT` and `MLST` fact lists; an over-long line is rejected with `protocolViolation`.
  - [x] A fuzz test in the same target mutates the vectors 100,000 times from a fixed seed without a crash.
- **Out of scope**: Sending commands (`M5-T04`).

#### M5-T04: FTP control connection state machine

- **Goal**: A session connects, optionally secures the control channel, logs in, negotiates features and keeps the connection alive.
- **Modules and files**: `Sources/FTPBackend/Control/` (the session actor on a NIO channel; greeting; `AUTH TLS` or implicit TLS; `USER`, `PASS`; `PBSZ 0`, `PROT P`; `FEAT`, `OPTS UTF8 ON`, `TYPE I`, `SYST`, `PWD`; one command at a time with the reply time-out; `NOOP` keep-alive; rejection of paths containing CR or LF; credential requests through the engine broker; the engine keeps the password as a `Secret` for the life of the connection); `Tests/FTPBackendTests/`.
- **Depends on**: M5-T03, M5-T02, M3-T10.
- **Read first**: `protocols.md` sections 2.2, 2.4, 6.2, 6.5, 6.6 and 14 (decision 13); `security.md` sections 5.5, 7.1 and 15 (explicit FTPS row).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Transcript_FTP_Login'` passes: the sequence of `protocols.md` section 6.2 for plain FTP; `120` then `220`; `421` at greeting or login is `serverBusy`; `332` is `authenticationFailed(reason: "account required")`; anonymous login; a server without `FEAT` gets the conservative defaults.
  - [x] `ftpsExplicit` fails with `unsupported(operation: "AUTH TLS")` when `AUTH TLS` is refused and never sends `USER` in clear (asserted from the transcript); a refused `PROT P` fails the connection.
  - [x] A path with CR or LF is rejected with `nameInvalid` before anything is sent; the reply time-out yields `timedOut`; cancellation closes the socket within 1 s.
  - [x] After `disconnect` the session holds no `Secret` (test hook).
  - [x] Bytes that arrive in clear text after the `234` reply are never read as part of the TLS session: when TLS starts, the connection fails with `protocolViolation` if the parser holds input or half a reply (asserted from a transcript).
- **What is left**: Nothing. Since `M5-T13` `FTPLink` makes one `FTPSession` per pooled session: it answers `needCredential` from one `Secret` per connection, so that a second session or a reconnection does not ask again, also when the server hung up while the user typed the password, and it calls `disconnect` on every session. A session that is lost while idle shows it with the next command only; the pool can be told through `BackendLink.waitForLoss()`. The link is what holds the one `Secret`. `NOOP` during a transfer and the use of `1xx` replies came with the data connections (`M5-T06`).
- **Checked by hand only**: a login to `vsftpd` (TLS 1.2, TLS 1.3, implicit, plain) and to SFTPGo (plain, TLS), and the refusal of `vsftpd-selfsigned`, `vsftpd-wronghost` and `vsftpd-expired`, on a version of the code before its last fixes. `M5-T09` tests the logins for good, and `Integration_FTP_Certificates` (`M5-T10`) the three certificates. Not tested: a host name that does not resolve, an unreachable network, and the loss of an idle connection to a real server.
- **Out of scope**: Data connections (`M5-T06`); TLS certificate decisions (`M5-T10`).

#### M5-T05: FTP listing parsers and the listing corpus

- **Goal**: `MLSD` facts and `LIST` output in Unix and Windows styles parse into entries with correct names, kinds, sizes and timestamp precision.
- **Modules and files**: `Sources/FTPBackend/Listing/` (MLSx fact parser, Unix parser, NT parser, parser selection, name bytes kept raw, per-connection encoding and time zone, dropping of unsafe names); `Sources/TestSupport/Fixtures/listings/` (corpus files with source, licence and date headers); `Tests/FTPBackendTests/`.
- **Depends on**: M5-T01.
- **Read first**: `protocols.md` sections 6.4, 6.7, 6.8 and 14 (decision 13); `testing.md` section 5 (row `Unit_FTP_ListParser` and the corpus table with its licence rules); ADR 0007 (decision 5); `architecture.md` section 4.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_FTP_ListParser'` passes with one parameterised test per corpus file; each line parses to the expected name bytes, kind, size, timestamp with precision and `zoneKnown`, and symlink target.
  - [x] The corpus contains lines taken from the Apache-2.0, MIT, ISC and curl-licensed sources named in `testing.md` section 5, each file with its header; nothing is copied from GPL sources (`grep -L 'Licence:' Sources/TestSupport/Fixtures/listings/*` prints nothing).
  - [x] Listings without a year, exactly six months old, and with a day-precision date carry the documented precision; names in ISO-8859-1, Windows-1251 and Shift_JIS bytes keep their `raw` bytes.
  - [x] `swift test --filter 'Unit_Security_ListingTraversal'` passes for FTP `LIST` and `MLSD`.
- **Out of scope**: Parsers for VMS, MVS, OS/400, OS/2 and NetWare (deferred).

#### M5-T06: FTP data connections: passive and active

- **Goal**: Listings and file transfers run over data connections opened in passive or active mode, with the address rules that protect against hostile replies.
- **Modules and files**: `Sources/FTPBackend/Data/` (`EPSV` then `PASV` with the reply-address rule, active mode with `EPRT` then `PORT` on the control connection's local address, one transfer per connection, waiting for `226`, `abort` by closing the data connection, data-stall time-out); `Tests/FTPBackendTests/`; `Sources/TestSupport/Transcript/` (a placeholder for the data port as `p1,p2` alone, so that a `PASV` reply can name another host, and a step that receives data from the client, slowly if asked).
- **Depends on**: M5-T04.
- **Read first**: `protocols.md` sections 2.4, 6.3, 6.8 and 14 (decision 13); `security.md` section 15 (FTP data connections row); `testing.md` section 5 (row `Transcript_FTP_Dialects`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Transcript_FTP_PassiveMode'` passes: `EPSV` is tried first; after a refused `EPSV` a `PASV` reply with a private or unroutable address makes the client connect to the control host instead; the upload is reported complete only after `226`; a missing `226` within the reply time-out drops the session with `timedOut`.
  - [x] The same suite shows that an upload to a fake server that reads slowly arrives complete: `finish` closes the data connection only after the last write is flushed (`protocols.md` section 6.3).
  - [x] `swift test --filter 'Transcript_FTP_ActiveMode'` passes: `EPRT` then `PORT` fallback; the fake server dials the client and the transfer completes.
  - [x] Cancelling during a transfer closes the data connection within 1 s and leaves the control connection usable or reports `connectionLost`.
- **What is left**: `FTPSession.download` and `upload` give a `ByteSource` and a `ByteSink`; nothing uses them yet (`M5-T09`). An FTPS session refuses them with `unsupported` until `M5-T08` adds TLS at the guard in `Data/Transfer.swift`. The 30 s wait for the final reply starts when the kernel has taken the last write, so on a slow link a good upload can end with `timedOut`: check it in `M5-T12`. A server that sends two final replies after a transfer that was given up (`426`, then `226`) is not ruled out: the second one ends the session, or is taken for the reply to a command that is already on its way. Not tested: Linux, IPv6 end to end, real servers.
- **Out of scope**: TLS on data connections (`M5-T08`).

#### M5-T07: FTP test servers

- **Goal**: The compose stack provides every FTP configuration of the server matrix behind toxiproxy, and recorded listings feed the corpus.
- **Modules and files**: `Tests/Servers/images/vsftpd/` (configurations `tls12`, `tls13`, `noreuse`, `implicit`, `legacy`, `badpasv`, `active`, `selfsigned`, `wronghost`, `expired`), `images/proftpd/` (nightly profile), SFTPGo FTP settings, `toxiproxy.json` entries for control and passive ports, `compose.yaml`; `scripts/test-servers` (`record` for `LIST`, `MLSD`, `FEAT` and `SYST`; new keys in `.env.generated`; `--profile nightly` services).
- **Depends on**: M3-T02, M0-S3.
- **Read first**: `testing.md` sections 6 (FTP family table), 7 and 8.1 (FTP data connections paragraph).
- **Acceptance criteria**:
  - [ ] `scripts/test-servers up` then `scripts/test-servers status` lists the eleven core FTP services healthy, and `.env.generated` has `CFM_TEST_FTP_MAIN`, `_TLS13`, `_NOREUSE`, `CFM_TEST_FTPS_IMPLICIT`, `CFM_TEST_FTP_LEGACY`, `_BADPASV`, `_SELFSIGNED`, `_WRONGHOST`, `_EXPIRED`, `_SFTPGO` (and `_ACTIVE` on Linux only). Met on macOS for the ten services that run there. With Docker Desktop's Linux machine and a stand-in for `uname`, all eleven were healthy, `_ACTIVE` was written, and `curl` in a container listed `vsftpd-active` over TLS in active mode. The script has not run on a Linux host.
  - [ ] `curl --ssl-reqd --cacert "$CFM_TEST_PKI_DIR/ca.pem" -u "$CFM_TEST_USER:$CFM_TEST_PASSWORD" ftp://127.0.0.1:2121/` (run by hand in a terminal, not through an agent's HTTP-blocked shell) lists the seed tree through the proxy and its passive ports. Not run yet; a Python FTPS client, and `curl` in a Linux container, listed the login directory through the proxy and a passive port.
  - [x] `scripts/test-servers record` writes `listings/<server>-<version>.txt` files with headers for every running FTP server.
  - [x] Each passive port has a proxy with the same number, so a `bandwidth` toxic on `21100` slows a listing while the control connection stays fast (checked by `Fault_FTP_Harness`).
- **What is left**: `Integration_FTP_SessionReuse` (`M5-T08`) tests the TLS versions and required session reuse, implicit FTPS with TLS 1.2 included; `Integration_FTP_Certificates` (`M5-T10`) tests the bad certificates. vsftpd lists `UTF8` in `FEAT` also for names that are not UTF-8; `M5-T08` decided that a set `ftp.encoding` goes first (`protocols.md` section 6.7).
- **Out of scope**: IIS, FileZilla Server, VMS and z/OS, which exist only as transcripts (`M5-T11`).

#### M5-T08: FTPS data connections with TLS session reuse

- **Goal**: Every FTPS data connection offers the newest session of the control connection and is checked against the same certificate.
- **Modules and files**: `Sources/FTPBackend/TLS/` (session capture on the control channel, session offer on data channels, full-handshake fallback with the same certificate checks, the same-leaf rule, TLS 1.2 minimum, the test hook that disables reuse); `Tests/FTPBackendTests/` (`Integration_FTP_SessionReuse`, taken from `M0-S3` if it was written there; the spike has not left one).
- **Depends on**: M5-T06, M5-T07.
- **Read first**: `protocols.md` sections 6.1, 6.2 (last four details) and 6.5; `security.md` sections 7.1 and 7.2 (FTPS bullet); ADR 0007; `testing.md` section 8.2 (F12).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_FTP_SessionReuse'` passes: against `vsftpd-tls12` and `vsftpd-tls13` (both `require_ssl_reuse=YES`) list, upload and download 64 MiB succeed with no `425` or `522`; against `vsftpd-noreuse` they succeed through a full handshake; implicit FTPS against `vsftpd-implicit` works.
  - [x] `swift test --filter 'Unit_FTP_SessionOwnership'` passes with local NIO TLS servers: two control connections to one server each offer only their own TLS session; a refused session leads to exactly one new control connection and one repeat; a second refusal gives the error of `protocols.md` section 6.2; an upload that has already sent data fails with `connectionLost` instead.
  - [x] A data connection with a full handshake that presents a different leaf certificate from the control connection fails the transfer (transcript-independent unit test with two local NIO TLS servers, `Unit_FTP_DataCertificate`).
  - [x] A server that offers only TLS 1.1 is refused (local NIO TLS server in `Unit_FTP_TLSMinimum`).
- **What is left**: `FTPSession` transfers over explicit and implicit FTPS with the TLS configuration that the caller gives; the certificate check of `EngineService` came with `M5-T10`, and `FTPLink` passes it in since `M5-T13`. `Integration_FTP_SessionReuse` covers passive mode against vsftpd 3.0.5 only; after it has refused a data connection for its session, vsftpd closes the control connection. A refused upload is repeated only if the refusal arrives before the first write; against vsftpd (`150`, then `522`) the write mostly comes first and the result is `connectionLost`. Not tested: Linux, IPv6 end to end, active FTPS against a real server on macOS (`vsftpd-active` runs on Linux hosts only), sessions that a server lets expire, ProFTPD and Pure-FTPd.
- **Out of scope**: The trust sheet and pins (`M5-T10`).

#### M5-T09: `FTPBackend`: the `FileSystem` mapping

- **Goal**: `FTPBackend` implements `FileSystem` with capabilities derived from `FEAT`, `SYST` and listing style, and the documented error mapping.
- **Modules and files**: `Sources/FTPBackend/` (`list` with `MLSD` or `LIST` and the `LIST -a` fallback, `stat` through `MLST` or `SIZE` and `MDTM`, `openRead` with `REST`, `openWrite` with `STOR`, `APPE` or `REST` plus `STOR` and `ALLO`, `MKD`, `RMD`, `DELE`, `RNFR` and `RNTO`, `MFMT`, `SITE CHMOD`, checksum commands, `makeName` with the negotiated or legacy encoding, reply-to-`VFSError` table, capabilities, backend factory registration); `Tests/FTPBackendTests/`.
- **Depends on**: M5-T05, M5-T06, M5-T07.
- **Read first**: `protocols.md` sections 6.4, 6.5, 6.7, 6.8, 6.9 and 10; `transfers.md` section 10; `security.md` section 16; `architecture.md` section 4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_FTP_Mapping'` passes with a scripted control double: each row of the operation table in `protocols.md` section 6.4 sends the listed commands; each row of the error table in section 6.5 maps as listed (including `452` and `552`); capabilities follow `FEAT` lines (`REST STREAM`, `MFMT`, `HASH` and the `X…` checksum commands, `MLSD`) and `SYST`.
  - [x] Upload size check, in the same suite: after every `STOR` or `APPE` the remote size is read and compared before `finish` returns; `226` with a smaller remote size gives `connectionLost`; when the server offers no `MLST`, no `SIZE` and no size in its listing, `finish` succeeds and `stat` reports no size, so that the engine records the item as downgraded (`M2-T16`).
  - [x] Resume: `.resume(at:)` requires the remote size to equal the offset, otherwise `unsupported(operation: "resume")`.
  - [x] A name the legacy encoding cannot represent yields `nameInvalid` from `makeName`.
  - [x] `swift test --filter 'Integration_FTP_Basics'` passes against `vsftpd-tls12` and `vsftpd-legacy`: list, upload, download, rename, delete, with names in the legacy encodings round-tripping by `raw`.
- **Note from `M5-T04`**: a command sends the bytes of a name as they are. RFC 959 wants the byte `0xFF` (`я` in windows-1251, `ÿ` in windows-1252) sent twice, as in Telnet, but a server that does not follow Telnet would then look for another name. Try it against `vsftpd-legacy`, SFTPGo and `proftpd` before choosing.
- **Notes from `M5-T05`**: `ListingParser` needs a way in for the one line of an `MLST` reply, which can carry a full path, `type=cdir` and a leading space. `MDTM` can use `utc()` in `ListingLine.swift`. The parser gives the entries of each piece of input; the caller makes the batches of 1,000 and must not collect a whole listing, because 1,000,000 names of 8 KiB are several gigabytes.
- **Notes from `M5-T06`**: `download` and `upload` take the turn of the session themselves. `REST`, `ALLO` and the `CWD` before a bare `LIST` must be sent in that same turn, or another command can come between: give the two functions the commands to send first.
- **Settled**: `0xFF` is sent once (`protocols.md` section 6.7), tried on `vsftpd-legacy`, SFTPGo and `proftpd`. `download` and `upload` take the commands that go first in the same turn (`after:`), and a repeat after a refused TLS session sends them again. An `ftp.encoding` other than `utf8` goes before `UTF8` in `FEAT` (`protocols.md` section 6.7). `Integration_FTP_Basics` also runs against SFTPGo and, with the nightly servers, ProFTPD.
- **Settled in `M5-T13`**: the FTP backend factory is registered, the options come from the connection, and a session is made with `asksForUTF8` false when `ftp.encoding` is not `utf8`. IIS and Pure-FTPd were not tried.
- **Limit**: without `MLST`, the check whether a name is free asks with `SIZE` and `CWD`, so a link that leads nowhere counts as free: vsftpd then writes through it, or replaces it in a rename. Listing the folder before each upload would cost too much.
- **For `M5-T11`**: ProFTPD 1.3.9g of Alpine does not shorten a file on `STOR`, so `.truncate` over a longer file ends with `connectionLost` there each time. Decide whether the backend removes the file first. A `CWD` that is refused with `5xx` before `LIST -a` is tried once more before `LIST`, because the error does not tell which of the two was refused.
- **Out of scope**: Conformance and dialect coverage (`M5-T11`).

#### M5-T10: TLS certificate trust: evaluation, exceptions and the certificate sheet

- **Goal**: A certificate that fails system evaluation is raised as `confirmCertificate`; the user's decision is honoured and stored as a per-connection pin; the same logic serves every TLS backend.
- **Modules and files**: `Sources/EngineService/Trust/` (shared evaluation result handling, the exception table, pin comparison, "certificate has changed", no exception for revoked certificates, protocol failures or Amazon endpoints, session-only exceptions for ad-hoc connections); `Sources/FTPBackend/TLS/` (hook into the shared logic for control and data connections); `Sources/ConnectionStore/` (pin storage, not exported); `Sources/AppCore/Prompts/` and `Sources/AppUI/Sheets/` (certificate sheet with Cancel as default and no key equivalent on Continue); `Tests/EngineServiceTests/`, `Tests/AppCoreTests/`.
- **Depends on**: M5-T08, M3-T11.
- **Read first**: `security.md` sections 7.1, 7.2, 7.3 and 19 (decision 12); ADR 0017; `ui.md` section 8; DS 11.3; `testing.md` section 8.2 (F13).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Engine_CertificateTrust|Unit_App_CertificatePrompts'` passes. `Unit_Engine_CertificateTrust`: one case per row of the exception table in `security.md` section 7.2, except the row for the protocol and the handshake, which `Unit_FTP_TLSMinimum` and `Unit_FTP_CertificateCheck` show (the check is never called); a stored pin that matches connects without a prompt; the pin is the one sent with `connect`; when the system evaluation succeeds although a pin was sent, the engine sends `certificatePinIsStale`; a differing pin produces the "changed" variant. `Unit_App_CertificatePrompts`: the app deletes the pin after that event; an ad-hoc connection stores nothing.
  - [x] `swift test --filter 'Unit_FTP_DataCertificate'` also covers exceptions: one accepted on the control connection covers its data connections without a second prompt, both when the TLS session is resumed (the callback does not run) and after a full handshake (it runs again).
  - [x] `swift test --filter 'Integration_FTP_Certificates'` passes against `vsftpd-selfsigned`, `vsftpd-wronghost` and `vsftpd-expired`: `confirmCertificate` carries the right reason and leaf SHA-256; refusal gives `certificateRejected`; no `USER` or `PASS` is sent before the decision (checked in the server log).
  - [x] `swift test --filter 'Unit_App_TrustPrompts'` covers the certificate sheet: Return and Esc cancel; Continue has no key equivalent; the input guard applies.
  - [ ] Manual check at the screen, possible since `M5-T13` opens FTPS connections: the sheet for a new and for a changed certificate with its second step, in light and dark and with Increase Contrast; Return and Esc; VoiceOver; Show Certificate with a long chain.
- **Done**: `CertificateTrust` and `SystemTrust` in `EngineService`, `CertificateVerifier` in `FTPBackend`, `ftpVerifier(prompts:)` between them, the pin in `ConnectionLibrary`, the answers of `PromptCoordinator` and the sheet.
- **What is left**: FTPS connections use the check since `M5-T13`. `M6-T13` uses the same check for HTTPS, and `M3-T20` reads the stored pin before each connect. A certificate that is really revoked was tried by hand only; the tests inject that result. The pool keeps the pin of its last `connect`: when it makes a link anew after an idle disconnect, the engine asks again and `PromptCoordinator` answers from its memory. This was tested with a double of the engine, not with the real pool. Since `M5-T13` the pool forgets a pin when it reports it as stale, so that it no longer excuses a certificate after an idle disconnect, and a `connect` without the pin keeps the connection. Linux has not run.
- **Note from `M5-T08`**: `TLSSession` raises the lowest version to TLS 1.2 itself (`Unit_FTP_TLSMinimum`). It is made from a `TLSConfiguration` alone. NIOSSL takes a verification callback for each handler, not in the configuration, so `TLSSession.init` needs a parameter for it, and both `controlHandler()` and `dataHandler()` must pass it on.
- **Out of scope**: HTTPS wiring (`M6-T01` calls the same shared logic).

#### M5-T11: `FTPBackend` passes the `FileSystem` conformance suite; dialect transcripts

- **Goal**: The FTP backend passes the conformance suite against real servers and behaves correctly against recorded dialects that no container provides.
- **Modules and files**: `Tests/FTPBackendTests/` (`Integration_FTP_Conformance` with subjects for `vsftpd-tls12`, `vsftpd-tls13`, `vsftpd-implicit`, `vsftpd-legacy`, `vsftpd-badpasv` and `sftpgo`; `Transcript_FTP_Dialects`); `Sources/TestSupport/Fixtures/transcripts/ftp/`; fixes in `Sources/FTPBackend/`.
- **Depends on**: M5-T09, M5-T08.
- **Read first**: `testing.md` sections 4.2, 5 (row `Transcript_FTP_Dialects`), 6 (FTP family) and 8.1 (`.serialized` rule); `protocols.md` sections 6.8 and 10.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_FTP_Conformance'` passes for all six subjects; suites that share one server's passive ports are `.serialized`.
  - [x] `swift test --filter 'Transcript_FTP_Dialects'` passes with one session transcript each for: a server without `FEAT`; without `MLSD`; without `SIZE`; without `REST`; IIS in MS-DOS and in UNIX listing style; a `421` in the middle of a transfer; active mode with `PORT` and with `EPRT`.
  - [x] `Integration_FTP_Active` passes on Linux against `vsftpd-active`, or is recorded as transcript-only if the server cannot dial the test process there.
  - [x] `swift test --filter 'Integration_Transfer_FTPToSFTP'` passes on Linux: a tree copied from `vsftpd-tls12` to `sshd-main` and back is identical.
- **Done**: `Integration_FTP_Conformance` for all six subjects, `vsftpd-tls13` and `vsftpd-implicit` over TLS, and all of `Transcript_FTP_Dialects`, with Pure-FTPd besides. C07 now lets `stat` be finer than the listing: `LIST` gives a day or a minute, `MDTM` a second.
- **What is compared**: `Integration_Transfer_FTPToSFTP` (in `Tests/SFTPBackendTests/`) passes on macOS and Linux: names, kinds, content and permissions both ways, and modification times on the way to SFTP, because `vsftpd` cannot set them.
- **Active mode is transcript-only**: `CFM_TEST_FTP_ACTIVE` leads through toxiproxy at `127.0.0.1`. The client announces the local address of its control connection, so the server would dial itself. Tried once by hand from a container in the compose network, straight to `vsftpd-active`: listing, upload and download worked. An `Integration_FTP_Active` would need an endpoint without the proxy.
- **Found**: after a refused transfer the next listing can come back empty with `226`, if a proxy passes the unused data connection on late and the server gives the same passive port again (`protocols.md` section 6.8). An empty listing after a refusal is therefore asked for once more, and an empty download is checked by its size. Measured against `vsftpd-tls12`: 61 of 10,356 listings were empty, and 2 of 4,166 that came second after the refusal; one repeat gave the lines in all 29 cases where it was tried. Of 6,594 downloads 35 were empty, and `SIZE` told each of them.
- **Sources of the dialects**: the head of each transcript names them. The IIS replies come from public client logs; its reply to `REST` and its listing in the UNIX style were not found there. The Pure-FTPd replies come from its source, not from a running server.
- **Out of scope**: Fault behaviour (`M5-T12`).

#### M5-T12: Fault tier for FTP

- **Goal**: The FTP client, the pool and transfers over FTP behave as specified under network and server faults.
- **Modules and files**: `Tests/FTPBackendTests/` (`Fault_FTP_Fragments`, `Fault_FTP_Resume`, `Fault_FTP_Blackhole`, `Fault_FTP_SlowClose`, `Fault_FTP_Truncation`, `Fault_FTP_DataTLS`, `Fault_FTP_PassivePorts`, `Fault_FTP_DiskFull`, `Fault_FTP_Bandwidth`, `Fault_FTP_Stall`, `Fault_FTP_ServerRestart`, `Fault_FTP_AuthExpiry`); `Tests/EngineServiceTests/` (`Fault_FTP_Certificates`, `Fault_FTP_RateLimit`, `Fault_FTP_Pool`); `Sources/TestSupport/SFTPGoAdmin.swift`; `Sources/FTPBackend/`; `Tests/Servers/`.
- **Depends on**: M5-T11, M5-T10.
- **Note from `M5-T10`**: `Integration_FTP_Certificates` covers `vsftpd-selfsigned`, `vsftpd-wronghost` and `vsftpd-expired` through `ftpVerifier(prompts:)`. `Fault_FTP_Certificates` adds the rest of F13: the TLS 1.2 and 1.3 endpoints, and the same through the pool.
- **Read first**: `testing.md` sections 8.1 and 8.2 (F02, F03, F04, F06, F07, F08, F09, F11, F12, F13, F15, F16, F17, F18); `protocols.md` sections 2.3, 6.5 and 6.6; `transfers.md` section 8.
- **Acceptance criteria**:
  - [x] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_FTP_'` passes with the expected behaviour of each listed catalogue row: F04 resumes with `REST` and sends at most one chunk twice; F06 "data stalls while control stays healthy" fires the data-stall time-out; F07 reports completion only after `226`; F08 detects truncation by size; F12 gives one reconnect and repeat, then the typed error, and leaves the session usable; F17 lowers the transfer session cap after `421`; F18 waits or fails with `serverBusy` without deadlock.
  - [x] Every suite that uses one FTP server is `.serialized` and resets toxiproxy through the scoping trait.
  - [x] `scripts/test-fault` reports no flaky FTP test in three consecutive runs.
- **Notes from `M5-T08`**: vsftpd 3.0.5 closes the control connection after it has refused a data connection for its TLS session, so in F12 "leaves the session usable" can only mean that the pool opens a new one; there is no second reconnection in the backend session. Check what vsftpd replies when a data connection is reset during the handshake: if it is `522`, the reset cannot be told from a refused session, the transfer is repeated once, and a second reset gives `other(domain: "ftp", code: 522, …)`, not `connectionLost`; `testing.md` section 8.2 then has to say so.
- **Done**: the suites above, those of `Tests/EngineServiceTests/` with the real pool, `FTPLink` and queue (`FTPFaultHarness`). Rows F02, F04, F09, F12, F16, F17 and F18 of `testing.md` section 8.2 now say what vsftpd and SFTPGo do. In the product: a plain FTP download that ends early is found by its size, a server without a free passive port is `serverBusy`, a `522` to `LIST` is reported as such, and the data before a failing reply is kept.
- **Answers to the notes**: vsftpd answers a data connection that is reset with `426` and closes the control connection, so the error is `connectionLost` and the pool opens a new session. vsftpd sends one final reply after an aborted upload, so the session stays in step. On a slow link an upload can outlast the wait for the final reply; the queue resumes it.
- **What is left**: the speed reported for an upload is not held to the cap (F02). ProFTPD has not run, nor the fault tier on Linux. `M3-T30` has the follow-ups.
- **Out of scope**: ProFTPD variants (nightly tier, run with `--profile nightly`).

#### M5-T13: FTP in the editor, the pane and the pool

- **Goal**: A user can create FTP and FTPS connections with their options, sees the "Not encrypted" indicator and warning for plain FTP, and the pool keeps FTP sessions alive.
- **Modules and files**: `Sources/VFS/` (FTP option record); `Sources/AppCore/Connections/` and `Sources/AppUI/Connections/` (FTP fields and warnings banner); `Sources/AppUI/Sheets/` (unencrypted-protocol warning with Cancel as default, acknowledgement stored per connection on this Mac); `Sources/PaneUI/` (open-lock indicator in the path bar); `Sources/EngineService/Pool/` (FTP session factory: one control connection per session, re-login with the held secret, `NOOP` keep-alive); `Tests/AppCoreTests/`, `Tests/EngineServiceTests/`.
- **Depends on**: M5-T09, M3-T19.
- **Read first**: `protocols.md` sections 2.2 (URL schemes), 6.6 and 6.9; `security.md` sections 5.5, 7.4 and 15; `ui.md` sections 7 and 8; DS 10.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ConnectionEditor'` covers every FTP option of `protocols.md` section 6.9 with its default; `ftps://` with port 990 selects implicit FTPS in quick connect.
  - [x] `swift test --filter 'Unit_App_UnencryptedWarning'` passes: the warning precedes the first password for plain FTP; the acknowledgement is stored with the connection and is not exported; anonymous FTP shows only the indicator; the indicator cannot be dismissed.
  - [x] `swift test --filter 'Integration_FTP_Pool'` passes: three transfer sessions log in without a new `needCredential`; idle sessions send `NOOP` at the injected keep-alive interval; after `disconnected` the engine holds no password (test hook).
  - [ ] Manual check: the milestone's exit check with `ftpes://127.0.0.1:2127`.
- **Note from `M3-T10`**: The pool gives its one browse session to all requests at the same time and does not look at `maxConcurrentOperations`. For FTP that relies on `FTPSession`, which queues commands and sends one at a time, so a long listing holds up a `stat`. Test it through the pool with a listing and a `stat` at once.
- **Note from `M5-T05`**: the listing parser takes a `String.Encoding` and a `TimeZone`; map the values of `ftp.encoding` and `ftp.serverTimeZone` to them.
- **Note from `M5-T08`**: an upload whose TLS session is refused after data was sent fails with `connectionLost` and closes its control connection (`protocols.md` section 6.2). `FTPSession` does not reconnect by itself after that, nor after a second refusal by vsftpd, so the pool must drop the session and open a new one before the retry.
- **Note from `M5-T10`**: the FTP link makes one `CertificateTrust` from the connection, host and port of its `ConnectionSpec` and the `certificatePin` of `BackendContext`, and keeps it over its reconnections. It passes `ftpVerifier(prompts:)` with the prompts of the attempt to `FTPSession.connect` in `connect(prompts:)`, and `ftpVerifier(prompts: nil)` in `openSession()`, where nobody may be asked. `FTPSession` and its `connect` are still `internal` and need `package` access for this. Test an accepted exception through the real pool: after an idle disconnect no second sheet appears.
- **Note from `M2-T13`**: a copy from one folder to another of the same connection fails with `unsupported`, because a run opens one session per file system and an FTP session cannot read and write at the same time. Open a second session for it and count a second transfer slot, also where the connection has only one slot. The same holds for legacy SCP.
- **Note from `M3-T19`**: Test Connection is offered only for protocols with a form (`ConnectionProtocol.hasForm` in `Sources/AppCore/Connections/ConnectionEditorField.swift`), because the editor cannot show the options of any other. The Connections window shows the certificate question of its own test, in the sheet that the main windows use (`PromptSheetPresenter`), so FTPS needs only its form and its value in `hasForm`. The port placeholder 22 is for SFTP and SCP only; FTP and FTPS have none yet.
- **Done**: `FTPOptions` in `VFS`, the FTP form with its banner, the warning sheet, the indicator in the path bar, `FTPLinks` and `FTPLink` in the pool, and a second session for a copy within one connection. The indicator gets its fact from `ConnectionSpec.isUnencrypted` of the spec that the app asked the engine to connect; the engine does not report it.
- **What is left**: `ftps://` with port 990 is chosen by the URL parser of quick connect and tested in `Unit_App_QuickConnect` (`M3-T20`). At the screen nothing was looked at: the sheet, the banner and the indicator in light, dark and with Increase Contrast, and VoiceOver. Linux has not run.
- **Limit**: a server that allows a user only two control connections refuses the second session of a copy within the connection, and the copy fails at once with `unsupported`. For the next minute no further login is tried for such a copy.
- **Note from `M4-T03`**: a sync looks at each item again with `stat` and compares it with the listing. Without `MLST` the listing has the time of `LIST` without a zone and `stat` that of `MDTM` in UTC, so on a server that does not list in UTC every file is skipped as `changedSinceComparison` unless `ftp.serverTimeZone` is right. Settle this, and add an integration test of a one-way sync from and to a server with `MLSD` and one with only `LIST`. Done (2027-01-02): `Timestamp.isSame` accepts a difference that a time zone can make when one zone is unknown, and `Integration_Sync_FTP` syncs both ways with SFTPGo (`MLSD`) and vsftpd (only `LIST`, which the test server writes in UTC).
- **Out of scope**: Client certificates, proxies, ASCII mode, FXP (deferred).

## Milestone 6: S3 and WebDAV

**Goal.** Add the two HTTP backends on a shared `HTTPTransport`: S3 with a hand-written SigV4 signer, object operations, multipart upload with resume and provider presets; and WebDAV with its operations, authentication and server quirk profiles; with their test servers, conformance and fault suites, and editor forms.

**Exit criteria.**

- [ ] `swift test --filter 'Unit_(HTTP|S3|WebDAV)_|Transcript_HTTP_'` passes on macOS and Linux (on Linux without the macOS-only suites of `testing.md` section 20).
- [ ] `scripts/test-servers up` then `swift test --filter 'Integration_(S3|WebDAV)_'` passes, including both conformance suites and `Integration_S3_Multipart`.
- [ ] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_(S3|WebDAV)_'` passes.
- [ ] With AWS test credentials in the environment, `CFM_TEST_AWS_BUCKET=<bucket> CFM_TEST_AWS_REGION=<region> swift test --filter 'Cloud_'` passes.

#### M6-T01: `HTTPTransport`

- **Goal**: A small async HTTP client over `URLSession` with streamed request and response bodies, an authentication hook, a server-trust hook and strict redirect rules.
- **Modules and files**: `Sources/HTTPTransport/` (request and response types, streamed upload from a `ByteSource`-like producer with back-pressure and optional `Content-Length`, streamed download with back-pressure (see the note), ephemeral session configuration with no credential storage, cookies or disk cache, the challenge hook, the server-trust hook that reports to the shared trust logic of `M5-T10`, same-origin redirect rule, no proxy configuration of its own (the system proxy settings apply, `protocols.md` section 2.5), TLS 1.2 minimum, `URLError` mapping, header CR and LF rejection, time-outs, `#if canImport(FoundationNetworking)`); `Tests/HTTPTransportTests/`; `Sources/TestSupport/Transcript/` (the HTTP mode of the transcript server, `testing.md` section 4.3).
- **Depends on**: M5-T02, M5-T10, M0-S8.
- **Read first**: `architecture.md` sections 3 (`HTTPTransport` row) and 8 (App Transport Security note); `protocols.md` sections 2.4, 2.5 and 7.5; `security.md` sections 5.5 (WebDAV row), 7.1, 7.3 and 16; ADR 0008; ADR 0009; `testing.md` section 20 (S8 result).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_HTTP_Transport'` passes against the transcript server: a 64 MiB streamed upload to a server that stops reading takes no more than 1 MiB from the producer beyond what the server has read (on Linux not counting the send buffer of the kernel, up to 2.9 MB there; the client itself holds 32 KiB); a streamed download delivers chunks as they arrive; cancellation closes the socket within 1 s; a redirect to another scheme, host or port is refused; header values with CR or LF are rejected; each `URLError` code of the table in `protocols.md` section 7.5 maps to its `VFSError`.
  - [x] On macOS `swift test --filter 'Transcript_HTTP_(DigestChallenge|NTLMChallenge|DownloadBackPressure|DownloadCancel|SlowSourceRelay)'` passes (`testing.md` section 20). `DownloadBackPressure` also shows that one slow reader does not stall another request of the same session.
  - [x] The challenge hook is called for Basic challenges, and on macOS for Digest challenges, and its credential is used with persistence `forSession` (a second request of the session does not trigger the hook, a new session does; S11).
  - [x] A body shorter than `Content-Length` is reported as `connectionLost` (`Transcript_HTTP_Errors`, truncated-body case).
  - [x] The module builds and `Unit_HTTP_Transport` passes on Linux, where downloads use bounded `Range` requests. The macOS-only features are those of `testing.md` section 20.
- **Note** (spike S8): download back-pressure must not use `URLSessionTask.suspend()`. On macOS block the delegate callback; on Linux use bounded `Range` requests (8 MiB was tested). S8 blocked the callback with one download per session only. Upload progress counts the bytes taken from the source, not `didSendBodyData`, which lags. On Linux: set `Transfer-Encoding` to a single blank for a streamed upload with `Content-Length`, ignore interim 1xx responses, and hold back a `401` until the challenge is decided.
- **Note**: S3 needs three things from this module (`protocols.md` sections 2.4 and 7.3): a URL built from an already encoded path without a second encoding, a per-request switch that refuses every redirect, and a per-request reply time-out. `URLSession` decompresses gzip-encoded responses; section 9, item 14, is open on whether downloads need another client.
- **What is left**: `M6-T13` gives the trust hook, from `CertificateTrust` of `M5-T10`: the hook gets the host, the port and the chain as DER, does the whole evaluation itself, and throws the error of a refusal. Without a hook the evaluation of the system stands. `M6-T13` also checks that Continue leads to a connection under App Transport Security in the bundled engine, because the tests run without a bundle. The backends turn a refused redirect into an error that names the new address.
- **Behaviour of `URLSession` that the backends meet**: On macOS a body with `Transfer-Encoding: chunked` that ends too early looks complete, so a backend that needs the whole body has to check it (an XML parser does; a download compares the size). A response without a `Content-Type` is held back until 512 bytes or its end have come. A `401` that nobody answers comes without its body on macOS, because `URLSession` would send the request a second time and cannot repeat a streamed one. For the same reason the hook is not asked for a streamed upload: the caller gets the `401`, so a backend sends a small request first and is ready to send the upload again. An upload without a length that is given up never gets its last chunk, so the server can tell that it is not whole. `HTTPResponse.url` is the address after redirects, and each request has its own `dataStall`. On Linux a download runs in `Range` requests that carry the headers of the first, so `M6-T05` must leave `Range` out of the signature, and a signature that expires ends a long download; a source that waits for data stops all sessions of the process.
- **Not tested**: real HTTP servers other than `openssl s_server`; App Transport Security in the bundled engine; a TLS proxy; HTTP/2, where requests share a connection while the trust hook is asked; a body with `Content-Encoding: gzip` (section 9, item 14).
- **Out of scope**: S3 and WebDAV logic; any per-connection proxy setting (deferred).

#### M6-T02: S3 and WebDAV test servers

- **Goal**: The compose stack provides SeaweedFS and the WebDAV and HTTPS servers of the matrix, with buckets, users and recorded responses.
- **Modules and files**: `Tests/Servers/compose.yaml` and `toxiproxy.json` (services `seaweedfs`, `httpd` with all its ports, `nginx-dav`, `hacdias`, SFTPGo WebDAV; nightly `garage` and `nextcloud`), `config/seaweedfs/`, `config/httpd/`, `config/nginx/`, `config/hacdias/`, `config/garage/`, `config/nextcloud/`; `scripts/test-servers` (bucket and key creation, new `.env.generated` keys, `record` for `PROPFIND` and S3 XML, `hosts`).
- **Depends on**: M3-T02, M0-S10, M0-S11.
- **Read first**: `testing.md` sections 6 (S3 table, WebDAV and HTTPS table, licence note) and 7.
- **Acceptance criteria**:
  - [x] `scripts/test-servers up` then `status` lists `seaweedfs`, `httpd`, `nginx-dav`, `hacdias` healthy; `.env.generated` has `CFM_TEST_S3_MAIN`, `CFM_TEST_S3_ACCESS_KEY`, `CFM_TEST_S3_SECRET_KEY`, `CFM_TEST_DAV_APACHE`, `_APACHE_DIGEST`, `_APACHE_TLS`, `CFM_TEST_TLS_SELFSIGNED`, `_WRONGHOST`, `_EXPIRED`, `_12ONLY`, `_13ONLY`, `CFM_TEST_DAV_NGINX`, `_HACDIAS` and `_SFTPGO`.
  - [x] `scripts/test-servers status` prints, for each new endpoint, the result of one request made by the script itself (an S3 ListBuckets signed with the generated key; a `PROPFIND` depth 0), all successful.
  - [x] `scripts/test-servers hosts` checks whether `s3.localhost` and `<bucket>.s3.localhost` resolve to `127.0.0.1`, prints the two `/etc/hosts` lines when they do not, and otherwise states that none are needed.
  - [x] `scripts/test-servers up --profile nightly` additionally starts `garage` and `nextcloud` and writes `CFM_TEST_S3_SECOND` and `CFM_TEST_DAV_NEXTCLOUD`.
- **Note**: start from `config/` and `up.sh` in `spikes/S10-s3-signer/`; the server options are in `testing.md` section 6. Use the Debian image `httpd:2.4`: `httpd:2.4-alpine` answered `PUT` and `COPY` with `500` under `mod_dav`. Give `httpd` 1,500 MB of memory if it stores files of 1 GiB; with 512 MB it was killed (S8). HTTPS tests on Linux need the test CA installed (`testing.md` section 6). `up` took 19 to 43 s with cached images, with the nightly profile 37 to 53 s.
- **Still open**: `hosts` was run where the names resolve; the other case is covered by `Unit_VFS_TestServersScript`. From a Linux container `curl` got the expected answer of every server, the nightly ones included, and refused the three bad certificates. `up`, `status` and `hosts` were not run on a Linux host or with Colima. Virtual-hosted requests against Garage were not tested.
- **Out of scope**: A native S3 server for the macOS smoke tier (none exists in v1).

#### M6-T03: S3 SigV4 signer

- **Goal**: Requests are signed with AWS Signature Version 4 exactly as the published vectors require.
- **Modules and files**: `Sources/S3Backend/Signing/` (canonical request, string to sign, signing key derivation, header signing with `x-amz-content-sha256`, session token, clock offset; HMAC over `Digest` of `VFS`); `Tests/S3BackendTests/`.
- **Depends on**: M0-S10. (M6-T01 is needed from `M6-T05` on: the signer takes the parts of a request.)
- **Read first**: `protocols.md` sections 7.2 (signing paragraph) and 14 (decision 10); ADR 0008 (including "Spike result"); `security.md` sections 9 and 11.1; `testing.md` section 5 (row `Unit_S3_SigV4`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_S3_SigV4'` passes: canonical request, string to sign and signature equal the published values for every vector in `Fixtures/sigv4/`, plus the header-signing examples from the S3 documentation; keys with spaces, `+` and non-ASCII characters are percent-encoded exactly once; a session token and every other `x-amz-*` header that is sent are signed; a clock offset yields the expected signature.
  - [x] The signing key, the signature and the secret never appear in a log line or error (the suite runs with an injected log sink and searches it for the planted secret and for the computed signature).
  - [x] The suite passes on Linux.
- **Note**: move the vectors from `spikes/S10-s3-signer/fixtures/sigv4/` with their `LICENSE`, `NOTICE` and `README.md`. Compare the signatures of the documentation examples with the AWS page first; the spike typed them from memory. (Done on 2026-12-29.) For `M6-T05`: the path and query that the signer returns are both the ones signed and the ones to send, and its headers replace those of an earlier signature.
- **Out of scope**: Presigned URLs and chunked payload signing (not used in v1; `protocols.md` section 7.8).

#### M6-T04: S3 XML documents

- **Goal**: S3 response and request documents are parsed and produced safely.
- **Modules and files**: `Sources/S3Backend/XML/` (parsers for ListBuckets, ListObjectsV2 with `encoding-type=url`, errors, InitiateMultipartUpload, ListParts, CompleteMultipartUpload result, CopyObject result, DeleteObjects result; builders for CompleteMultipartUpload and DeleteObjects; abort on entity and notation declarations; size limits); `Tests/S3BackendTests/`.
- **Depends on**: M0-S10. (M6-T01 is needed from `M6-T05` on: the parsers take whole documents.)
- **Read first**: `protocols.md` sections 7.3, 7.5 and 7.6; `security.md` sections 4.2 and 16 (parsing and limits); `testing.md` section 5 (row `Unit_S3_XML`).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_S3_XML'` passes on the fixtures recorded from SeaweedFS and Garage (by `scripts/test-servers record`, the others moved from `spikes/S10-s3-signer/fixtures/s3/`; AWS recordings follow in `M6-T07`): list documents with continuation tokens and URL-encoded keys, where `+` is a space only when the document names `EncodingType` `url`; an error body delivered with status 200; multipart documents.
  - [x] A document with a `DOCTYPE`, an entity declaration or more than the limit of elements is rejected with `protocolViolation`; a fuzz test mutates the fixtures 100,000 times from a fixed seed without a crash.
  - [x] `swift test --filter 'Unit_Security_ListingTraversal'` passes for S3 keys (`..` segments, empty segments, absolute forms).
- **Note**: the date parser of S3 and WebDAV is shared, in `Sources/VFS/GregorianDate.swift` (`Unit_VFS_Dates`). For `M6-T05`: GetBucketLocation has no parser yet, and an object is left out beside a folder of the same name only when one page has both.
- **Out of scope**: HTTP requests (`M6-T05`).

#### M6-T05: `S3Backend`: object operations

- **Goal**: `S3Backend` implements `FileSystem` for listing, reading, simple uploads, folders, removal, rename and server-side copy, with the region and clock-skew corrections.
- **Modules and files**: `Sources/S3Backend/` (path model with the bucket as first component, connect check, `list`, `stat`, `openRead` with `Range`, `openWrite` up to 16 MiB with a known size through one PutObject, `createDirectory`, `remove` with the emptiness check, `removeMany` through DeleteObjects, `rename` for objects, `copyWithinFileSystem` through CopyObject up to 5 GiB, virtual-hosted and path-style addressing, the two automatic corrections, error table, capabilities, backend factory registration, the `s3SecretKey` and `s3SessionToken` credential requests); `Tests/S3BackendTests/`.
- **Depends on**: M6-T03, M6-T04, M3-T10.
- **Read first**: `protocols.md` sections 7.1, 7.2, 7.3, 7.5, 7.6, 10 and 14 (decisions 8, 9, 11); `security.md` sections 5.5, 9 and 16; `architecture.md` sections 4.1, 4.3 and 4.4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Transcript_S3_Operations'` passes: each row of the operation table in `protocols.md` section 7.3 (except multipart) sends the listed requests; a `301` or `AuthorizationHeaderMalformed` is retried once in the region given by `x-amz-bucket-region`, by `<Region>` in the error body or by GetBucketLocation, also when the failed request was a HEAD; an object stored with a content coding is read as `protocols.md` section 7.3 states; `RequestTimeTooSkewed` is retried once with the computed offset and a second failure is `authenticationFailed(reason: "clock skew")`; each row of the error table in section 7.5 maps as listed.
  - [x] Creating an entry at the root yields `unsupported(operation: "create bucket")`; renaming a folder yields `unsupported(operation: "rename folder")`.
  - [x] `swift test --filter 'Integration_S3_Basics'` passes against `seaweedfs` with path-style addressing, and with virtual-hosted addressing when the host names resolve: list with more than 1,000 keys across pages, upload, ranged download, CopyObject, DeleteObjects of 1,500 keys in two requests.
  - [x] A bucket name containing a dot is addressed path-style even with virtual-hosted addressing selected.
- **Out of scope**: Multipart (`M6-T06`); presets and editor (`M6-T14`).
- **Settled**: conformance check C43 changed. A missing path in `removeMany` comes back as `notFound` or counts as removed, on every backend; no caller relies on the first.
- **Was open before the backend is registered** (all in the engine):
  - Settled: delete and move of a bucket are refused before the expansion, because the root of S3 is read-only (`Unit_Transfer_DataPathReadOnlyRoot` and `aFolderThatCannotGoItselfIsRefusedBeforeItIsListed`).
  - Settled: a folder `a` beside an object `a`. `stat` reports the folder, and `remove` gets the kind of the item, so the object stays (`Unit_Transfer_RemovalByKind`). A move of such a folder without a marker object can end with a failed folder item; nothing is lost.
  - Settled: a finished rename on S3 is also known without the date of the source, which a copy there does not keep (`aRenameThatKeptNoDateIsDone`). One that ended between the copy and the delete is section 9, issue 24.
  - Settled: the expansion of a delete goes on when a folder is gone by the time it is listed (`aFolderThatIsGoneWhenItIsListed`).
- **Settled in `M6-T14`**: the backend factory is registered (`HTTPLinks`, `S3Connection`). No request has gone to AWS, R2 or B2 (section 9).
- **Note from `M2-T15`**: Replace Folder on a destination without a Trash removes the old folder entry by entry (`ReplacedEntry`). Where `bulkRemove` is true it should use `removeMany` in batches of 1,000, with a test here.

#### M6-T06: `S3Backend`: multipart upload with resume

- **Goal**: Large uploads use multipart upload with bounded memory, can be resumed from the parts the server holds, and large copies use UploadPartCopy.
- **Modules and files**: `Sources/S3Backend/Multipart/` (part size rule, one buffered part at a time per sink, CreateMultipartUpload, UploadPart, CompleteMultipartUpload on `finish`, `abort` keeping the upload, `resumableWriteOffset` through ListParts, `.resume(at:)` validation, UploadPartCopy in 512 MiB ranges above 5 GiB, the 625 GiB limit); `Tests/S3BackendTests/` (writes `Integration_S3_Multipart`; `M0-S10` left the command line tool and `resume.sh`, not a suite).
- **Depends on**: M6-T05, M6-T02.
- **Read first**: `protocols.md` sections 7.3 (rows `openWrite`, `copyWithinFileSystem`, part-size paragraph), 7.4 and 14 (decisions 5, 6, 10); `architecture.md` section 4.3 (`resumableWriteOffset`, `ByteSink`); `transfers.md` sections 6.3 and 7.1 (S3 rows).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_S3_PartSize'` passes: 16 MiB by default, `expectedSize / 10,000` rounded up to a whole MiB when larger, at most 64 MiB; an expected size above 625 GiB throws `unsupported`.
  - [x] `swift test --filter 'Integration_S3_Multipart'` passes against `seaweedfs`: an upload with three 5 MiB-class parts plus a short last part (test part size injected) completes and matches by SHA-256; `abort` then `resumableWriteOffset` returns the sum of complete contiguous parts; `.resume(at:)` at that offset uploads only the remaining parts (request count asserted); a resume offset that differs throws `unsupported(operation: "resume")`.
  - [x] Peak resident memory during a 1 GiB upload from `SyntheticFileSystem` stays within 64 MiB plus one part of the baseline.
  - [x] `CFM_TEST_NIGHTLY=1 swift test --filter 'Nightly_S3_LargeCopy'` copies an object over 5 GiB with UploadPartCopy against `seaweedfs`.
- **Out of scope**: Aborting stale uploads on the server automatically (not in v1).
- **Notes from `M2-T14`**: (1) The journal has the id of the upload that an item has started. `.create` aborts none, and `.truncate` only the one whose id it is given. (2) `Entry` has no ETag, so the engine's snapshot never has one. S3 and WebDAV (`M6-T10`) need a field in `VFS` for the comparison.
- **Note**: `.resume(at:)` on a complete object throws `unsupported(operation: "resume")` (`protocols.md` section 7.4); conformance check C17 expects this from every sink that publishes atomically. A single CopyObject reports no progress and may take 120 s (`protocols.md` section 2.4); time one of nearly 5 GiB, and lower the size from which UploadPartCopy is used if it comes close.
- **Measured**: a 1 GiB upload to SeaweedFS lets resident memory grow by about 48 MB on macOS. On Linux it grows further, because glibc keeps freed blocks for each thread (with `MALLOC_MMAP_THRESHOLD_` set it stays below 40 MB), so the memory test runs on macOS only.
- **Settled**: the size from which UploadPartCopy is used stays 5 GiB. One CopyObject of nearly 5 GiB took 31 to 36 s on SeaweedFS with another such copy beside it; AWS was not timed.
- **Was open before the backend is registered** (in the engine):
  - Settled: which upload is ours. Its id is in the journal and is given to `resumableWriteOffset` and `.resume(at:)` (`Unit_Transfer_UploadOwnership`).
  - Settled: an object that `finish` or a copy by the server made without an answer. The step `published` is saved before the call, and the next run looks (`transfers.md` section 14.3, `Unit_Transfer_UnansweredPublication`).
  - The stall watchdog sees a sign of life only between two writes, and a write that fills a part returns when the whole part is sent. A part of 16 MiB needs 1.1 Mbit/s to pass within 120 s, one of 64 MiB (objects near 625 GiB) 4.5 Mbit/s. On a slower line each attempt ended as `timedOut` at the same part. Settled: the watchdog leaves the writes of an upload in parts to the limits of the transport (`aSinkWithItsOwnLimitsIsNotWatchedWhileItWrites`).
- **Not tested**: AWS, R2, B2, S3 over TLS, an upload near 625 GiB and a copy near 5 TiB. SeaweedFS keeps the tags of a copy in ranges; Garage has no tags.

#### M6-T07: `S3Backend` passes the `FileSystem` conformance suite; real AWS

- **Goal**: The S3 backend passes the conformance suite against SeaweedFS and its signing and redirects work against real AWS.
- **Modules and files**: `Tests/S3BackendTests/` (`Integration_S3_Conformance`, `Cloud_S3_Signing`, `Cloud_S3_Backblaze`, `Integration_S3_CloudBodies`, `Integration_Transfer_SFTPToS3`), `scripts/test-cloud`; fixes in `Sources/S3Backend/`.
- **Depends on**: M6-T06. The product owner provides the AWS test bucket for the `Cloud_` suite (section 6, Q8).
- **Read first**: `testing.md` sections 2 (L9 row), 3.3, 4.2, 6 (S3 table) and 19 (cloud-weekly row); `protocols.md` section 10.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_S3_Conformance'` passes against `seaweedfs` (and against `garage` with `--profile nightly`), with the subject declaring `sinkPublishesAtomically`, `bulkRemove`, `resumeWrite` and no `setModified`.
  - [x] `swift test --filter 'Integration_Transfer_SFTPToS3'` passes on Linux: a tree copied from `sshd-main` to a bucket and back is identical; the upload uses no temporary name; folder delete uses DeleteObjects.
  - [x] With the four AWS variables set, `swift test --filter 'Cloud_S3_'` passes: signing, a region redirect from a wrong configured region, and a multipart upload of 20 MiB against a real bucket; without the variables the suite is skipped.
- **Settled**: `ConformanceSubject` got `hasImpliedFolders`, because in S3 a write needs no parent folder and a folder cannot be renamed (`protocols.md` section 7.3); C22, C23 and C26 check that instead (`testing.md` section 4.2). The conformance suite needed no change in `Sources/S3Backend`. AWS refused every POST with a document (`SignatureDoesNotMatch`), because `URLSession` calls a body without a type a form and AWS signs its fields; such requests now say `Content-Type: application/xml`.
- **Cloud runs** (2026-12-30): `Cloud_S3_Signing` 8 of 8 and `Cloud_S3_Backblaze` 7 of 7 passed: files and names, a full and a ranged read of a gzip-coded object, DeleteObjects, 20 MiB in parts, resume, a copy in ranges, and at AWS the correction of a wrong region. Their XML is in `Fixtures/s3/aws-2026-12-30/` and `b2-2026-12-30/`.
- **Open**: `Integration_Transfer_SFTPToS3` (in `Tests/SFTPBackendTests/`) passes on macOS and Linux. It records the calls to the bucket: six `openWrite` at the final paths, no `rename`, and `removeMany` for the six files; `manyAreRemovedAThousandAtATime` in `Tests/S3BackendTests/OperationsTests.swift` shows that this is DeleteObjects on the wire. Not run: a session token at AWS, virtual-hosted addressing at B2, and R2. With a key that lacks `s3:GetObjectTagging`, a copy above 5 GiB fails with a permission error (`protocols.md` section 7.3); whether it should go on without the tags and say so is undecided. The cloud suites run with `scripts/test-cloud` (`testing.md` section 18).
- **Note**: this task closes the AWS part of `M0-S10`: all operations, a session token, a full and a ranged read of an object stored with `Content-Encoding: gzip`, and recorded XML for `Fixtures/s3/`.
- **Out of scope**: R2, and the manual checklist for B2 (`M9-T10`).

#### M6-T08: Fault tier for S3

- **Goal**: The S3 client and transfers to S3 behave as specified under network and server faults.
- **Modules and files**: `Tests/S3BackendTests/` (`Fault_S3_Resume`, `Fault_S3_Blackhole`, `Fault_S3_Stall`, `Fault_S3_ServerRestart`, `Fault_S3_AuthExpiry`, `Fault_S3_RateLimit`).
- **Depends on**: M6-T07.
- **Read first**: `testing.md` sections 8.1 and 8.2 (F02, F04, F06, F09, F11, F15, F17); `protocols.md` sections 2.3 and 7.5; `transfers.md` sections 7.1 and 8.
- **Acceptance criteria**:
  - [x] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_S3_'` passes: F04 on `GET` resumes with `Range`, and on a multipart `PUT` re-sends only the remaining parts; F06 fires the reply or data-stall time-out; F09 resumes after unpause; F11 reuses the upload id when the server still knows it and restarts the upload when it does not; F15 with a revoked key gives `authenticationFailed` and with a 20-minute clock offset follows the clock-skew rule; F17 (`503 SlowDown` with `Retry-After: 2` from the transcript server) yields `serverBusy` and a retry after at least 2 s.
  - [x] No object exists under the final key at any time before `finish` succeeds (asserted by listing during the fault).
- **Settled**: `serverBusy` carries the delay of `Retry-After` for S3 and WebDAV. The queue adds it to its own back-off, and only 300 s of it count (`transfers.md` section 8).
- **Not run**: the fault tests on Linux and with `garage`, a `Retry-After` from a real store, and F17 through the whole queue for WebDAV.
- **Out of scope**: WebDAV faults (`M6-T13`).

#### M6-T09: WebDAV multistatus parser

- **Goal**: `PROPFIND` responses from every server in the fixture set parse into the same entries.
- **Modules and files**: `Sources/WebDAVBackend/XML/` (namespace-aware streaming parser for 207 documents: `resourcetype`, `getcontentlength`, `getlastmodified`, `creationdate`, `getetag`, quota properties, Nextcloud `oc:` properties; `href` resolution with percent-decoding to raw bytes; skipping the collection's own response; abort on entity declarations; limits); `Tests/WebDAVBackendTests/`.
- **Depends on**: M0-S11. (M6-T01 is needed from `M6-T10` on: the parser takes its bytes from a closure.)
- **Read first**: `protocols.md` sections 8.3 (rows `list`, `stat`), 8.5 and 8.6; `security.md` sections 4.2 and 16; `testing.md` section 5 (row `Unit_WebDAV_Multistatus`); ADR 0009 (including "Spike result").
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_WebDAV_Multistatus'` passes with one parameterised test per directory under `Fixtures/webdav/`: differing namespace prefixes, absolute and relative `href` values, percent-encoding, missing `getcontentlength`, each server's date format and Nextcloud `oc:` properties all yield the expected entries; the quirk list from `M0-S11` is asserted.
  - [x] `swift test --filter 'Unit_Security_ListingTraversal'` passes for WebDAV: an `href` on another host, with `..`, or outside the requested collection is dropped and counted.
  - [x] Malformed XML yields `protocolViolation`, and so does a multistatus cut off at any byte before the end of its root element, on macOS and Linux. `parse()` returns `true` for a truncated document on Linux, so the parser fails on `parseErrorOccurred` or a non-nil `parserError` (S8); a fuzz test mutates the fixtures 100,000 times from a fixed seed without a crash.
- **Out of scope**: Requests (`M6-T10`).

#### M6-T10: `WebDAVBackend`: operations and authentication

- **Goal**: `WebDAVBackend` implements `FileSystem` with the generic profile and Basic, Digest and NTLM authentication.
- **Modules and files**: `Sources/WebDAVBackend/` (connect with `OPTIONS` and `PROPFIND` depth 0, the challenge hook raising `needCredential(password)` once and reusing the held secret afterwards, `list`, `stat`, `openRead` with `Range`, `openWrite` with a streamed `PUT`, `If-None-Match: *` for `.create`, `MKCOL`, `remove` with the emptiness check, `MOVE`, `COPY`, `freeSpace`, trailing slashes on collections, per-component percent-encoding from `raw`, absolute `Destination` headers, the response table, capabilities, backend factory registration); `Tests/WebDAVBackendTests/`.
- **Depends on**: M6-T09, M3-T10.
- **Read first**: `protocols.md` sections 8.1, 8.2, 8.3, 8.4, 8.6, 10 and 14 (decisions 8, 12); `security.md` sections 5.5, 7.3 and 16.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Transcript_WebDAV_Operations'` passes: each row of the operation table in `protocols.md` section 8.3 sends the listed requests with the listed headers; each row of the response table in section 8.4 maps as listed, including `207` on `DELETE`, `405` on `MKCOL` and `409`; a `200` reply to a ranged `GET` yields `unsupported(operation: "resume")`; a server without `PROPFIND` fails with `unsupported(operation: "PROPFIND")`.
  - [x] `swift test --filter 'Integration_WebDAV_Auth'` passes against `httpd`: no authentication, and Basic over HTTP and HTTPS; a wrong password gives `authenticationFailed` after one challenge round. On macOS `Integration_WebDAV_DigestAuth` does the same with Digest (`testing.md` section 20).
  - [x] A redirect to another origin fails and the credential is not sent to the new origin (transcript test).
  - [x] A full and a ranged `GET` of a file that the server sends with `Content-Encoding: gzip` give the file's own bytes or a clear error, never wrong content; the choice is recorded in section 9, item 14.
- **Out of scope**: Quirk profiles and Nextcloud chunking (`M6-T11`); NTLM beyond the macOS-only transcript test of `M6-T01` if S11 records it as unsupported in the engine.
- **Settled**: every read asks for the kind first, one round trip more, because three of the five servers answer the `GET` of a folder with a page. A file that is stored with a content coding is refused (section 9, item 14).
- **Settled in `M6-T14`**: the backend factory is registered, as for S3 (`HTTPLinks`, `WebDAVConnection`).
- **Open, before the backend is registered** (found by reading, not reproduced):
  - In the engine: the space check before a file of 64 MiB or more has to go on after `unsupported`. A server can tell the free space of the root and not that of a folder in it (external storage in Nextcloud), and the upload into that folder now fails.
- **In the engine, no change needed**: the upload id and the kind of the item in `remove`, which `M6-T05` and `M6-T06` ask for, are not needed here. Two limits stay (found by reading, not reproduced). `DELETE` is recursive: a file that another client adds to a folder between the look and the `DELETE` goes too. A `MOVE` that the server makes by copying has 120 s; after that it is `timedOut`, although the server goes on.
- **Note for `M6-T12`** (the conformance checks were run once by hand on five servers): nginx answers `500` to a `PUT` into a missing folder (C22, C38); SFTPGo does not find a name with a backslash again and Nextcloud refuses it with `400` (C32, C41); `makeName` gives NFC, which the subject has to declare (C41); the links of the seed tree are listed as files, on SFTPGo also broken ones (C03, C07). `C04` was left out on Nextcloud.

#### M6-T11: WebDAV quirk profiles and Nextcloud chunked upload

- **Goal**: The backend detects the server family and applies its profile, including Nextcloud chunked upload version 2 and upload modification times.
- **Modules and files**: `Sources/WebDAVBackend/Profiles/` (automatic detection, profiles Generic, Apache, nginx, Nextcloud, ownCloud, SabreDAV; `X-OC-Mtime` on upload; chunked upload v2 for 64 MiB and more; `507` mapping per profile; `setModified` capability per profile); `Tests/WebDAVBackendTests/`.
- **Depends on**: M6-T10.
- **Read first**: `protocols.md` sections 8.3 (row `openWrite`), 8.5, 8.6 and 14 (decision 12); ADR 0009 ("Spike result").
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_WebDAV_Profiles'` passes: detection picks the expected profile for each recorded `OPTIONS` and status response in the fixtures; a manual `webdav.profile` overrides detection.
  - [x] `swift test --filter 'Transcript_WebDAV_NextcloudChunks'` passes: an upload of 64 MiB or more sends `MKCOL` of the upload folder, numbered chunk `PUT`s of the documented size and the final `MOVE`; `abort` deletes the upload folder; `.resume` stays `unsupported`.
  - [x] `CFM_TEST_NIGHTLY=1 swift test --filter 'Integration_WebDAV_Nextcloud'` passes against the nightly `nextcloud` service: app password login, chunked upload of 80 MiB, `X-OC-Mtime` honoured, quota mapped to `quotaExceeded`.
- **Out of scope**: ownCloud chunking, TUS, SabreDAV `PATCH`, `LOCK` (deferred).
- **Settled**: `502` to `MOVE` and `COPY` can mean that the server does not accept the `Destination` behind a proxy. The request is then sent again with other forms of it (`protocols.md` section 8.3). Tried on `httpd` behind a proxy that ends TLS and on `hacdias` behind one that changes the host.
- **Limit**: Nextcloud takes no time up to the end of 1970-01-01. Such a file gets the time of the upload and the warning `attributesDropped`, and a mirror by date uploads it again each time (found by reading).
- **Not tested**: ownCloud, SabreDAV and rclone are known from the recorded answers only, because the test servers do not have them.

#### M6-T12: `WebDAVBackend` passes the `FileSystem` conformance suite

- **Goal**: The WebDAV backend passes the conformance suite against four server implementations.
- **Modules and files**: `Tests/WebDAVBackendTests/` (`Integration_WebDAV_Conformance` with subjects for `httpd`, `nginx-dav`, `hacdias` and `sftpgo`; `Integration_Transfer_FTPToWebDAV`); fixes in `Sources/WebDAVBackend/`.
- **Depends on**: M6-T11, M6-T02.
- **Read first**: `testing.md` sections 4.2 and 6 (WebDAV table); `protocols.md` section 10.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_WebDAV_Conformance'` passes for all four subjects, each declaring `resumeWrite` false and its profile's `setModified` and `freeSpace` values.
  - [x] `swift test --filter 'Integration_Transfer_FTPToWebDAV'` passes on Linux (needs milestone 5; skipped with a reason when `FTPBackend` is not yet built): a tree copied from `vsftpd-tls12` to `httpd` and back is identical.
  - [x] The SFTPGo subject also passes with `scripts/test-servers up --native` on macOS.
- **Out of scope**: Fault behaviour (`M6-T13`).
- **Settled**: what each server does differently is declared in its subject, with the reasons in `testing.md` section 4.2. `ConformanceSubject` got `refusedNames`, because SFTPGo takes a backslash for a slash.
- **Transfer between servers**: `Integration_Transfer_FTPToWebDAV` copies with the transfer queue over plain FTP and HTTP. It compares names, kinds and content; `httpd` does not keep dates.
- **Native SFTPGo** (2027-01-01): 2.7.6, without C33, because the volume of the Mac does not tell names apart by their case.
- **Limit**: Apache closes the connection without an answer when it is to list a folder that the user may not read. That is `connectionLost`, which is retryable, so a caller that retries does it in vain.

#### M6-T13: Fault tier for WebDAV and HTTP error transcripts

- **Goal**: The WebDAV client behaves as specified under faults, and both HTTP backends handle the error replies real servers will not produce on demand.
- **Modules and files**: `Tests/WebDAVBackendTests/` (`Fault_WebDAV_Reset`, `Fault_WebDAV_Blackhole`, `Fault_WebDAV_SlowClose`, `Fault_WebDAV_Truncation`, `Fault_WebDAV_Certificates`, `Fault_WebDAV_DiskFull`); `Tests/HTTPTransportTests/` (`Transcript_HTTP_Errors` completed); `Sources/TestSupport/Fixtures/transcripts/http/`.
- **Depends on**: M6-T12, M6-T08.
- **Read first**: `testing.md` sections 5 (row `Transcript_HTTP_Errors`), 8.1 and 8.2 (F04, F05, F06, F07, F08, F11, F13, F15, F16, F17); `protocols.md` sections 7.5 and 8.4.
- **Acceptance criteria**:
  - [ ] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_WebDAV_'` passes: F04 on `GET` resumes with `Range`; F05 on `PUT` restarts from byte 0 under the retry policy and the result is byte-exact; F07 reports completion only after the HTTP response; F08 detects a short body; F13 against the `*_SELFSIGNED`, `*_WRONGHOST`, `*_EXPIRED`, `CFM_TEST_TLS_12ONLY` and `_13ONLY` endpoints raises `confirmCertificate` with the right reason and sends no credential before the decision (`Fault_WebDAV_Certificates`, on macOS only, because Linux has no server-trust hook; S8); F16 maps `507`.
  - [x] `swift test --filter 'Transcript_HTTP_Errors'` passes for both backends: `503 SlowDown`, `Retry-After`, a redirect to another region, `507 Insufficient Storage`, a truncated body, and a server without a `DAV:` header.
  - [x] A TLS 1.1-only listener (transcript-independent local server) is refused by `HTTPTransport` (`Unit_HTTP_ServerTrust`, macOS only).
- **Note from `M5-T13`**: `FTPLinks` and `FTPLink` show how a link keeps one `CertificateTrust` and one `Secret` over its sessions and reconnections; the pool forgets a pin that the trust reports as stale.
- **Out of scope**: Nextcloud-specific faults (nightly).
- **Done, the WebDAV part**: the six `Fault_WebDAV_` suites against `httpd` and the WebDAV suite of `Transcript_HTTP_Errors`. F04, F05, F11 and F16 go through the real transfer queue, between memory and `httpd`. The fault tests take shorter time limits (`WebDAVTimeLimits`); those of the app are unchanged.
- **Test server**: `httpd` got a tmpfs of 16 MB at `/full/`. It answers `507` there and keeps nothing.
- **Open**: `confirmCertificate` and its reason wait until this task gives `HTTPTransport` a hook on the shared trust logic (`CertificateTrust`, `M5-T10`): it calls `verify(identity.certificates, prompts:)`, with the prompts only while `connect(prompts:)` runs, because `URLSession` makes new connections at any time. `CertificateTrust` is bound to one host and port, and the app refuses a question about another one, so the host of an S3 bucket address needs a decision here. Then check App Transport Security (note under `M6-T01`). Until then `Fault_WebDAV_Certificates` shows that a refused certificate ends the connection before the password is asked for. `httpd` writes no access log, so the server log cannot prove it.
- **`Retry-After`**: settled by `M6-T08` for both backends: `serverBusy` carries the delay, and the queue waits at least that long.
- **Not tested**: `reconnecting(attempt)` of F06, which needs the pool (`M3-T10`); F15; the count of bytes at the proxy of F04, in whose place the test counts what was read of the source.

#### M6-T14: S3 and WebDAV in the editor: presets, options, key sheet and HTTP warning

- **Goal**: A user can create S3 and WebDAV connections with provider presets and options, enter S3 keys, and is warned before credentials travel over plain HTTP.
- **Modules and files**: `Sources/VFS/` (S3 and WebDAV option records); `Sources/ConnectionStore/` (a changed WebDAV URL or S3 endpoint also forgets the pin and the unencrypted acknowledgement in `ConnectionLibrary`; presets Amazon S3, Cloudflare R2, Backblaze B2, Wasabi and Generic); `Sources/AppCore/Connections/`, `Sources/AppUI/Connections/` (fields, preset pop-up); `Sources/AppUI/Sheets/` (S3 key sheet); `Sources/Credentials/` (`s3-secret` items with the S3 binding); reuse of the unencrypted warning and indicator of `M5-T13` for `http://`; `Tests/AppCoreTests/`.
- **Depends on**: M6-T07, M6-T12, M5-T13.
- **Read first**: `protocols.md` sections 2.2 (URL schemes), 2.5, 7.2 (preset table), 7.7, 8.7 and 12; `security.md` sections 5.2, 5.3, 7.4 and 9; `ui.md` sections 7 and 8; DS 10.2 and 11.4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_ConnectionEditor'` covers every option of `protocols.md` sections 7.7 and 8.7 with its default; choosing a preset fills endpoint template, region default, addressing and ACL header setting as the preset table states (corrected by S10).
  - [x] `swift test --filter 'Unit_App_Credentials'` covers the `s3-secret` item: binding `v1|s3|<endpoint host>|<port>|<access key ID>`; a session token is never stored.
  - [x] `swift test --filter 'Unit_App_QuickConnect'` covers `s3://bucket/prefix`, `https://`, `http://`, `davs://` and `dav://`.
  - [ ] Manual check against the compose stack: create a Generic S3 connection to `http://127.0.0.1:9001`; the "Not encrypted" warning appears before the keys are sent; the bucket lists; upload a 100 MiB file and see it complete as multipart.
- **Note**: a wrong S3 key can arrive as `permissionDenied` (Garage), so the message shown when an S3 connection fails that way names the keys as a possible cause (`protocols.md` section 7.5).
- **Note from `M3-T08`**: pass the host and port parsed from the endpoint URL to `CredentialReference.connection`, because `ConnectionSpec.host` may be empty here.
- **Note from `M3-T19`**: `ConnectionProtocol.hasForm` decides which protocols the editor offers and tests; add S3 and WebDAV there. The Connections window already shows the certificate question of a test. Since `M5-T13` the banner, the indicator and the warning follow `ConnectionSpec.isUnencrypted` and `sendsPasswordUnencrypted`: extend these two for `http://`. `hasAcknowledgedUnencrypted` and `acknowledgeUnencrypted(acceptedFor:)` compare protocol, host and port, which is not enough for a WebDAV URL or an S3 endpoint.
- **Note from `M4-T03`**: add an integration test of a one-way sync from and to S3 and WebDAV, for the same reason as under `M5-T13`: a listing and a `stat` must agree on the size, the time and the ETag of a file.
- **Out of scope**: `~/.aws` profiles and SSO, proxy fields, client certificates (deferred).
- **Note from `M3-T20`**: until the options of S3 and WebDAV exist, `QuickConnect` puts the bucket or server into `host`, the key prefix or path into `initialPath`, and tells `http://` and `dav://` only by port 80. Move these to `s3.bucket`, provider `aws` and the WebDAV URL here, with the tests of `Unit_App_QuickConnect`, and change the sentence on what can be opened today in Help page `54-connect-to-a-server.md`.

## Milestone 7: Archives, terminal, legacy SCP

**Goal.** Add the three remaining v1 capabilities that build on earlier milestones: read-only archive browsing through bundled libarchive, the built-in SSH terminal on SwiftTerm, and legacy SCP in limited mode for servers without SFTP. architecture.md keeps archives read-only and `ArchiveBackend` has no writer, and `protocols.md` section 9.5 puts creating archives out of scope, so zip creation is not built.

**Exit criteria.**

- [x] `swift test --filter 'Unit_Archive_|Unit_SCP_|Unit_Security_ArchiveTraversal'` passes.
- [ ] `scripts/test-servers up` then `swift test --filter 'Integration_(SCP|Archive)_'` passes, including `Integration_SCP_Conformance`, `Integration_SCP_ShellInjection` and `Integration_Archive_Conformance`.
- [ ] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_SCP_'` passes.
- [ ] Manual check: open a `.tar.zst` in a pane (it lists as a folder and files copy out); open a terminal on an SFTP connection with ⌃` (a shell prompt appears in the pane's folder with no password prompt); connect to `127.0.0.1:2208` (Dropbear) and see the "limited" badge.

#### M7-T01: libarchive XCFramework and the `CArchive` target

- **Goal**: The package links a reproducibly built static libarchive through a `CArchive` binary target.
- **Modules and files**: `scripts/build-libarchive.sh` and `keep-names.patch` (moved from `spikes/S09-libarchive/`: pinned libarchive 3.8.x, xz, zstd, zlib and bzip2 sources with checksums, arm64, static XCFramework); `Vendor/CArchive.xcframework` or the documented artefact location; `Package.swift` (`CArchive` binary target used by `ArchiveBackend` only); `Sources/ArchiveBackend/` (a smoke call); `Tests/ArchiveBackendTests/`.
- **Depends on**: M0-S9, M1-T01.
- **Read first**: ADR 0010 (including "Spike result"); ADR 0016 (decision 9); `architecture.md` section 3 (dependencies table); `protocols.md` section 9.1.
- **Acceptance criteria**:
  - [x] `scripts/build-libarchive.sh` runs from a clean checkout, verifies every source checksum, and produces the XCFramework; `scripts/build-libarchive.sh --verify` confirms the committed artefact matches the script's output or its recorded hash. It also fails when the script, the patch or the minimum macOS version changed without a new build; `Unit_Security_CommittedLibarchive` runs it.
  - [x] `swift test --filter 'Unit_Archive_Link'` passes: `archive_version_string()` reports 3.8.x and the zip, tar, 7z, gzip, bzip2, xz and zstd readers are available.
  - [x] `otool -L` on the built engine shows no dynamic libarchive, liblzma or libzstd dependency; the system's `libiconv` is expected.
  - [x] The link is into the engine itself, not only a test program, and the bundle still launches (open since spike S9). Notarisation of that bundle is checked by `M9-T08`. Shown with ad hoc signatures: the app stays running, and launchd starts the engine. A real session follows in `M2-T02`.
  - [x] No program-running filter is linked: `nm` on the engine shows no `posix_spawn` that comes from libarchive. The library no longer contains the objects that start programs.
  - [x] With the patch, NFC, NFD and Latin-1 entry names come back byte for byte.
  - [x] No GPL or LGPL component is linked (the licence of each source archive is recorded next to its checksum). The product owner added bzip2-1.0.6, 0BSD, Unicode-3.0 and CC0 to the allowed licences of ADR 0016 on 2026-12-28.
- **Out of scope**: Reading archives (`M7-T02`).

#### M7-T02: `ArchiveBackend`: index building and the index cache

- **Goal**: Opening an archive builds an index of its entries, progressively for stream formats, and caches it on disk.
- **Modules and files**: `Sources/ArchiveBackend/Index/` (index records with path bytes, kind, size, modification time, mode, owner, group, link target and ordinal; header-only indexing for zip and 7z; full-pass indexing for tar formats with progressive batches; path sanitising; synthesised parents; later-entry-wins; the cache file format and its name from the SHA-256 of path, size, modification time and file number; display-name decoding rules); `Sources/ArchiveBackend/LibArchive.swift` (remove `keepReaders` once real code calls the library); `Sources/TestSupport/Fixtures/archives/` (one fixture per supported format built from the seed tree; moved here from `M0-S9`); `Tests/ArchiveBackendTests/`.
- **Depends on**: M7-T01.
- **Read first**: `protocols.md` sections 9.2, 9.4 and 14 (decision 17); `security.md` section 4.4; `architecture.md` section 8 (cache row).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Archive_Index'` passes on the fixture archives of every supported format: the index equals the seed tree; a leading `/` and `.` components are removed; an entry with `..` is skipped and counted; missing parents are synthesised; a duplicated path keeps the later entry; CP437 and UTF-8-flagged zip names decode as specified; zip timestamps without the extended field have `zoneKnown` false.
  - [x] A cached index is reused when its name matches and rebuilt when the container's size or modification time changes; a truncated cache file is ignored and rebuilt.
  - [x] Indexing a streaming archive yields the first batch before the last entry is read (asserted with a throttled reader).
  - [x] `CFM_PERF=1 swift test -c release --filter 'Perf_Archive_Index'` meets the budgets on generated archives. The tar.zst budget is set here per gigabyte of **uncompressed** data and measured with compressible data, because decompression is the limit (spike S9: 1.2 to 1.9 s per gigabyte; 57 s for an 11 GB archive of 30 GB of data); memory under 500 MB; reload under 1 s; 100,000-entry zip under 1 s (0.6 to 1.06 s in the spike, so the margin is thin).
  - [x] The thread that calls libarchive has a UTF-8 character locale (a test with non-ASCII names in a process started with `LC_ALL=C`).
- **Out of scope**: Reading entry content (`M7-T03`).

#### M7-T03: `ArchiveBackend`: the `FileSystem` mapping and encrypted zip

- **Goal**: `ArchiveBackend` implements the read-only `FileSystem` over an indexed archive, including forward-skipping reads and password prompts.
- **Modules and files**: `Sources/ArchiveBackend/` (`list` in archive order in batches of 1,000, `stat`, `openRead(offset:)` with the single forward-moving reader and reopen rule, every mutation `readOnly`, optional operations `unsupported`, `needCredential(archivePassword)` with three attempts, error table, capabilities, declared-size enforcement on read); `Tests/ArchiveBackendTests/`.
- **Depends on**: M7-T02.
- **Read first**: `protocols.md` sections 9.3, 9.4, 9.5 and 10; `security.md` sections 4.4 and 16 (declared sizes); `architecture.md` section 4.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_Archive_Read'` passes: entries read byte-exact in and out of archive order; a non-zero `offset` returns the exact remainder; an entry whose data exceeds its declared size fails instead of delivering extra bytes; an AES zip opens after a correct password, asks again up to three times, then fails with `authenticationFailed`; a wrong password that is only found out at the end (`ZIP bad CRC` for ZipCrypto, `ZIP bad Authentication code` for AES) counts as a wrong password, not as damage; the target of an encrypted symbolic link is never used; an encrypted 7z yields `unsupported(operation: "encrypted 7z")`; a damaged archive yields `protocolViolation`.
  - [x] Every mutating call fails with `readOnly`, `copyWithinFileSystem` and `trash` included; `checksum`, `freeSpace` and `resumableWriteOffset` fail with `unsupported`.
  - [x] Cancelling a read of a large entry returns within 1 s.
- **Out of scope**: RAR, volumes, ISO and CAB (`M7-T12`); nested archives, other formats, writing (deferred).

#### M7-T04: `ArchiveBackend` passes the conformance suite; hostile archives

- **Goal**: The archive backend passes its conformance profile, and hostile archives can neither confuse browsing nor write outside a destination when copied out.
- **Modules and files**: `Tests/ArchiveBackendTests/` (`Integration_Archive_Conformance` with one subject per fixture format, `Unit_Security_ArchiveTraversal`); `Sources/EngineService/` (registration of `.archive(container:)` file systems, download of a remote container to the cache before opening, the one-browse-one-transfer pool); fixes in `Sources/ArchiveBackend/` and `Sources/TransferEngine/`.
- **Depends on**: M7-T03, M3-T23.
- **Read first**: `testing.md` sections 4.2 ("Special subjects", `ArchiveBackend`) and 15 (row `Unit_Security_ArchiveTraversal`); `security.md` section 4.4; `protocols.md` section 9.2 (first paragraph).
- **Acceptance criteria**:
  - [x] `swift test --filter 'Integration_Archive_Conformance'` passes for zip, tar, tar.gz, tar.bz2, tar.xz, tar.zst and 7z fixtures: C02 to C14, C31, C32, C38 and C39 pass; the write checks, C33 included, are replaced by C34; C35 is skipped with "no permissions".
  - [x] `swift test --filter 'Unit_Security_ArchiveTraversal'` passes: archives with `../../evil`, `/etc/evil`, a symlink pointing outside followed by a file written through it, a hard link to an outside path, duplicate names and a 4 GiB entry that claims to be 1 KiB are browsed as specified, and a copy job from each archive into a temporary folder writes nothing outside that folder.
  - [x] `swift test --filter 'Integration_Archive_RemoteContainer'` passes against `sshd-main`: an archive on the server is fetched to the cache once and then listed.
- **Out of scope**: UI (`M7-T05`).
- **What was built**: the engine opens `.archive(container:)` file systems. `ArchivePool` keeps the open archives and `EngineSessions` routes the transfer queue to them. An archive on a server is fetched into the file cache first, once for all who need it, and a listing of the app fetches it again when its size or date has changed. `ArchiveFS.transferSession()` is the second session of the pool: it shares the index and the password, has its own reader, and gives each name once. One password question is open for an archive at a time. Members are fetched to the cache like other files. Tests: `Integration_Archive_Conformance` (seven formats, both sessions), `Unit_Security_ArchiveTraversal` (real copy jobs, archives built in code), `Unit_Archive_HostileBuilders`, `Unit_Archive_Sessions`, `Unit_Engine_Archives` and `Integration_Archive_RemoteContainer`. No hostile archive of the suite could write outside its destination. A fetch that the user cancels in the queue now ends with `cancelled`; it used to end with "The transfer queue is not open."
- **What is left**: The reserve of 1 GiB during an extraction (`security.md` section 4.2) is not built. A copy out of an archive does not take over the permission bits, because `ArchiveBackend` reports `posixPermissions` false (`transfers.md` section 11). A job whose archive cannot be opened while the job is being listed ends `failed` with the error and no items.

#### M7-T05: Archive browsing in the UI

- **Goal**: Return on an archive opens it as a read-only folder; files can be copied or extracted out; remote and encrypted archives are handled.
- **Modules and files**: `Sources/AppCore/` (navigation to `Location(fileSystem: .archive(container:), path: /)`, the 100 MB question for remote archives, Extract Here and Extract to Other Pane as copy jobs, command state from `Capabilities.readOnly`, archive password prompt); `Sources/AppUI/` (archive banner with Extract All…, archive password sheet); `Sources/PaneUI/` (path bar crumbs across the archive boundary, promises for archive members); `Tests/AppCoreTests/`.
- **Depends on**: M7-T04, M3-T24.
- **Read first**: `ui.md` sections 9.5, 13 (question 8), 14 (D6) and 4.1 (archive member row); `protocols.md` section 9.1 (formats); DS 15; mockup `09-terminal-archive-remote-edit.html`.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_ArchiveBrowsing'` passes with a fake engine: opening an archive entry navigates into the archive `Location`; the enclosing-folder command at the archive root returns to the container's folder with the archive selected; writing commands are disabled with the reason "read-only"; drops are refused; Extract Here submits one copy job with archive sources; a remote archive above 100 MB asks before the first `list`; indexing and reading one late member of a large tar show progress and can be cancelled (up to 28 s for a 10 GB archive in spike S9).
  - [ ] There is no Compress command in any menu (`Unit_App_MenuBar`).
  - [ ] Manual check: the first part of the milestone's exit check, plus an encrypted zip that prompts for its password and a drag of one archive member to the Desktop.
- **Out of scope**: Creating archives; formats beyond what `M7-T03` and `M7-T12` read.
- **Notes from `M7-T04`**: (1) `PromptCoordinator` still answers `archivePassword` with `cancelled`, so encrypted entries cannot be opened in the app until the sheet is built. One archive has one open question at a time, but different archives can ask at the same time, so merged prompts must go by archive. The 120 s stall watchdog (`transfers.md` section 8) goes on while a read waits for the password, because the first read asks for it (`ItemCopy.stream`, from reading the code, not tested): a question that is open for longer is taken back, the attempt ends as `timedOut`, and the retry asks again, so that an item fails after 5 attempts. The sheet needs a wait that is not watched. Waiting for the index is not concerned: the `stat` before the copy has waited for it. (2) The download of a remote container is a job of its own, with the purpose `archive` and an id that is not that of the `list` request; it is shown in the queue, and cancelling the last `list` that waits ends it. If the user cancels it in the queue, a `list` that waits ends with `cancelled`, and a job that waits fails with `cancelled` on each of its items; Retry downloads the archive again. The text for that error must say that the download was cancelled, not the job. A job that waits for a container is shown as waiting for its connection, because the archive counts as not connected. (3) Quick Look on members needs only the UI: `fetchToCache` takes a member, and the app still disables the command in an archive. A cached member is compared with the size and date of the member only, not of the container, and a member without a date is fetched each time. (4) Files copied out of a quarantined local archive do not inherit its mark yet (`security.md` section 4.4). (5) When the last tab of a remote archive closes, send `removeFromCache` with the location of the container, which also closes the archive; not while jobs use it. The copy of an archive that only a job has opened has no owner: nothing sends `removeFromCache` for it, and the cap never evicts the purpose `archive`, so it stays until an engine starts after 7 days without use. Decide who removes it. (6) The engine downloads a remote container for the first request of any kind, without a limit: `list`, `stat`, `capabilities`, `makeName`, `measureTree`, `syncCompare`, `fetchToCache` of a member, and a job. The 100 MB question must therefore come before all of them, not only before the first `list`. (7) Without the connection a listing of an open remote archive fails, although its copy is there (`protocols.md` section 9.2). Keep that, if a pane in such an archive counts as offline, or have `ArchivePool.browseSession` fall back to the open copy. (8) Decide whether extraction keeps permission bits, and build the reserve of 1 GiB or give it a task. (9) A cancelled password question fails only its item, and the next encrypted item of the job asks again. Cancel in the sheet must end the questions for the whole job, for example by cancelling the job.

#### M7-T06: `TerminalUI`: SwiftTerm view, pty and the terminal panel

- **Goal**: "Open Terminal Here" opens an SSH shell in the bottom panel over the connection's ControlMaster with no second authentication.
- **Modules and files**: `Package.swift` (migueldeicaza/SwiftTerm pinned, used by `TerminalUI` only); `Sources/TerminalUI/` (SwiftTerm view wrapper, a pty that is the child's controlling terminal through `forkpty`, running the argument list returned by `openTerminalInfo`, resize, process end handling); `Sources/EngineService/` (`openTerminalInfo` returning the terminal invocation, `terminalOpened` and `terminalClosed`); `Sources/AppCore/Terminal/` (`TerminalSessionModel` keyed by `ConnectionID`); `Sources/AppUI/` (Terminal tab of the bottom panel through `TerminalRepresentable`); `Tests/TerminalUITests/`, `Tests/AppCoreTests/`, `Tests/EngineServiceTests/` (`Integration_SSH_Terminal`, which needs the real pools).
- **Depends on**: M3-T20, M2-T20.
- **Read first**: `architecture.md` sections 7.5 and 5 (`openTerminalInfo`, `terminalOpened`); ADR 0011 (including "Spike result"); `ui.md` sections 9.7, 3.1 (terminal keys) and 3.4 (terminal focus rule); `security.md` sections 6.1 (terminal options) and 15 (terminal rows); `protocols.md` sections 3.1 and 3.5; DS 16.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_TerminalSessions'` passes with a fake engine: the command is enabled only when the active pane's `ConnectionSpec` uses an SSH protocol; opening sends `openTerminalInfo` then `terminalOpened`; closing the last session of a connection sends `terminalClosed`; a lost connection ends the session and keeps the scrollback read-only; Reconnect starts a new session.
  - [x] `swift test --filter 'Integration_SSH_Terminal'` passes against `sshd-main`: the invocation from `openTerminalInfo` runs on a pty, prints the output of `pwd` equal to the requested folder, follows a window-size change (`stty size`), and exits with a non-zero status without prompting when the ControlMaster is gone or refuses the session, also when a usable key exists (`ProxyCommand=/usr/bin/false`; `BatchMode=yes` alone does not prevent a separate login).
  - [x] `swift package show-dependencies` shows SwiftTerm, and no module other than `TerminalUI` imports it.
  - [ ] Manual check: the terminal part of the milestone's exit check; ⌘K clears the scrollback while the terminal has focus.
- **Out of scope**: A local shell (deferred); paste and escape-sequence policy (`M7-T07`).
- **Note from `M3-T20`**: the connection of the active pane is `PaneFolder.connection`, and its spec `RemoteConnections.connection(_:)`, ad-hoc ones included. The terminal needs the state `connected`. Open Terminal Here joins the menu of the badge (`PathBarViewController.showConnectionMenu`).

#### M7-T07: Terminal behaviour: sessions, paste safety, escape-sequence policy and "Follow active pane"

- **Goal**: The terminal is safe by default and comfortable: several sessions, find in scrollback, paste confirmation, no image escape sequences, no clipboard escape sequences unless the user allows writing, and optional following of the active pane.
- **Modules and files**: `Sources/TerminalUI/` (session switching with ⌃⇥, find in scrollback, paste confirmation for text with a newline, disabling of clipboard-access and inline-image sequences, shell-integration detection for "Follow active pane"); `Sources/AppUI/` (session list, empty state without a local-shell button); `Tests/TerminalUITests/`.
- **Depends on**: M7-T06.
- **Read first**: `ui.md` sections 9.7, 14 (D13) and 17 (decision 15); `security.md` sections 4.2 and 15 (terminal rows); DS 16.2; mockup `09-terminal-archive-remote-edit.html`.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_App_TerminalPolicy'` passes by feeding bytes to the terminal view: an OSC 52 and an OSC 5522 (Kitty) clipboard sequence change neither the pasteboard nor return its content; with the setting "Allow servers to write to the clipboard", which is off by default, they write text to it and still return nothing (the test uses a pasteboard of its own); an inline-image sequence renders nothing; pasting text with a newline asks first and the setting turns the question off.
  - [x] "Follow active pane" is enabled only when shell integration was detected in the session, and then sends a `cd` with the quoted pane path when the pane navigates (unit test with a scripted session).
  - [ ] Manual check: open two terminal sessions on two connections and switch with ⌃⇥; ⌘F finds text in the scrollback; the empty state offers no local shell.
- **Out of scope**: Splitting the bottom panel to show transfers and terminal together (deferred).

#### M7-T08: Legacy SCP: test servers and the shell listing parser

- **Goal**: The stack provides servers without SFTP, and `ls` output from GNU, BusyBox and macOS userlands parses into entries.
- **Modules and files**: `Tests/Servers/images/dropbear/`, the `nosftp` configuration of `images/sshd/`, `compose.yaml` and `toxiproxy.json` entries, `.env.generated` keys `CFM_TEST_SSH_NOSFTP` and `CFM_TEST_SSH_DROPBEAR`; `Sources/SCPBackend/Listing/` (the probe result model, parsers for the listing variants of `protocols.md` section 5.5 in the order GNU, BSD, BusyBox with its recovery pass, plain; raw name bytes, dropping of unsafe names, timestamp precision); `Sources/TestSupport/Fixtures/shell-ls/` (copied from `spikes/S12-scp-listing/fixtures/`); `Tests/SCPBackendTests/`.
- **Depends on**: M0-S12, M3-T06.
- **Read first**: `protocols.md` sections 5.1, 5.2, 5.5, 5.6 and 14 (decision 15); ADR 0006 (including "Spike result"); `testing.md` sections 5 (row `Unit_SCP_ShellListing`) and 6 (rows `sshd-nosftp`, `dropbear`).
- **Acceptance criteria**:
  - [x] `scripts/test-servers up` lists `sshd-nosftp` (port 2204) and `dropbear` (port 2208) as healthy, and `sftp -P 2204 …` fails while `scp -O -P 2204 …` works. (Through a ControlMaster the text "subsystem request failed" never appears; `protocols.md` section 4.2 step 1.)
  - [x] `swift test --filter 'Unit_SCP_ShellListing'` passes with one parameterised test per file in `Fixtures/shell-ls/` (GNU coreutils in several locales, BusyBox, a FreeBSD userland and macOS): names with newlines, spaces, quotes and non-ASCII bytes, symbolic links with targets, devices, sizes and timestamps with the documented precision.
  - [x] `swift test --filter 'Unit_Security_ListingTraversal'` passes for legacy SCP `ls` output; a name with a newline is one entry in the GNU, BSD and BusyBox variants, and entries of a failed BusyBox recovery pass are kept and marked, never dropped silently.
- **Still open**: the parser has not been built on Linux.
- **Out of scope**: Running commands (`M7-T09`).

#### M7-T09: Legacy SCP: wire protocol and shell command construction

- **Goal**: Files transfer with `scp -t` and `scp -f` over an exec channel, and every remote shell command comes from one quoting function.
- **Modules and files**: `Sources/SCPBackend/Wire/` (the scp record protocol: `C`, `T`, `D`, `E` lines, acknowledgements, warnings and fatal errors, known-size uploads), `Sources/SCPBackend/Shell/` (the single template function that builds `sh -c` commands with quoted absolute paths and quotes the whole script a second time for the login shell; commands of `protocols.md` section 5.3); `Tests/SCPBackendTests/`.
- **Depends on**: M7-T08.
- **Read first**: `protocols.md` sections 5.3, 5.4 and 5.6; `security.md` sections 4.5 and 16 (command and argument construction); ADR 0006.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SCP_Wire'` passes with a scripted channel double: upload and download records for files of 0 bytes, 1 byte and 10 MiB; a warning record and a fatal record map to the rows of `protocols.md` section 5.6; an upload without a known size is refused; modification times travel in `T` records.
  - [x] `swift test --filter 'Unit_SCP_Quoting'` passes: for names containing `$( )`, backticks, `;`, spaces, single and double quotes, a leading dash and non-UTF-8 bytes, the built command, when evaluated by a local `/bin/sh -c` with `echo` substituted for the real program, prints exactly the original bytes; the same names pass through fish and tcsh as the outer shell where these are installed (spike S12 injected a command through fish with a single quoting rule); a name with a control character or NUL is rejected with `nameInvalid`. (Run under sh, bash, dash, zsh and tcsh. The two fish tests were skipped, because fish is not installed on the reference Mac.)
  - [x] A finished command longer than 9,000 bytes is refused before it is sent, because Dropbear then closes the whole connection.
  - [x] No code path builds a shell command outside the template function (`grep -rn '"sh -c' Sources/SCPBackend | wc -l` shows one definition site).
- **Note from `M3-T06`**: On an exec channel a remote command that ends with 255 and writes to standard error makes `read` throw `other(domain: "ssh", code: 255)`: take the status from `close()`. `read` can wait up to 1 s at the end of the output. `SSHChannel` cannot close only its input, and `close()` ends a command that needs more than 500 ms after the end of its input, which matters for uploads.
- **Note from `M7-T08`**: `scp-transcript.txt` is still only in `spikes/S12-scp-listing/fixtures/<server>/`; copy it for `Unit_SCP_Wire`. `probe.txt` there has an older probe format: capture a new one when the probe command is settled, with its fixed string, which `ServerProbe` takes as a parameter until then. The caller strips the output markers before `ServerProbe` and `ShellListingParser` read: everything after the `df=` line is taken as the home folder. The recovery script prints a record exactly for links and for names with `?` or a byte outside 0x20 to 0x7E, as `ShellListingLine.isListedAgain` assumes; otherwise entries appear twice. It ends with a status other than 0 when it fails: the script of spike S12 ends with `true` and never does.
- **Out of scope**: The `FileSystem` mapping (`M7-T10`).

#### M7-T10: `SCPBackend`: `FileSystem` mapping, conformance and shell-injection tests

- **Goal**: `SCPBackend` implements `FileSystem` in limited mode, the engine falls back to it when a server has no SFTP subsystem, and hostile names cannot inject commands.
- **Modules and files**: `Sources/SCPBackend/` (probe at session start, `list`, `stat`, `openRead`, `openWrite`, `createDirectory`, `remove`, `rename`, `setAttributes`, `freeSpace` through `df -Pk`, fixed capabilities with `limited: true`, error table, backend factory registration, the `ssh.fallBackToSCP` switch from SFTP); `Sources/PaneUI/` and `Sources/AppUI/` ("limited" badge and its explanation, SCP as a protocol choice in the editor); `Tests/SCPBackendTests/` (`Integration_SCP_ShellInjection`; `spikes/S12-scp-listing/` has the names and scripts).
- **Depends on**: M7-T09, M3-T19.
- **Read first**: `protocols.md` sections 4.2 (step 1), 5.2, 5.3, 5.6, 5.7 and 10; `architecture.md` sections 4.4 (`limited`) and 13 (limited mode); `testing.md` sections 4.2 ("Special subjects", legacy SCP) and 15 (row `Integration_SCP_ShellInjection`); DS 9.2.
- **Acceptance criteria**:
  - [x] `swift test --filter 'Unit_SCP_Capabilities'` passes: the capability set equals the Legacy SCP column of `protocols.md` section 10 as a fixed expected value.
  - [x] `swift test --filter 'Integration_SCP_Conformance'` passes against `sshd-nosftp` and `dropbear` for the checks the capabilities allow.
  - [x] `swift test --filter 'Integration_SCP_ShellInjection'` passes against both servers, with login shells bash, fish and tcsh and with a user whose start-up file prints text: after listing, uploading, downloading and deleting the names of `testing.md` section 15, no file named `pwned` exists on the server and each file round-trips or is rejected with `nameInvalid`.
  - [x] `swift test --filter 'Integration_SCP_Fallback'` passes: an SFTP connection to `sshd-nosftp` with `ssh.fallBackToSCP` true becomes a limited-mode session, detected as `protocols.md` section 4.2 step 1 says (section 14, decision 15, is settled here); with it false the connection fails with `unsupported`.
  - [x] An overwriting rename onto a symbolic link to a folder fails and moves nothing into that folder.
  - [ ] Manual check: the SCP part of the milestone's exit check.
- **Note from `M7-T08`**: `errors.txt` and `r-without-x.txt`, for the error table of `protocols.md` section 5.6, are still only in `spikes/S12-scp-listing/fixtures/<server>/`. Read standard error before trusting a listing: a folder without `x` gives `protocolViolation` from the GNU parser and an empty listing from the others. The recovery script must print the target or at least a newline after every `ls` line that starts with `l`, also when the link has vanished, or the next record is read as its target. Pass `succeeded: false` to `RecoveryPass.finish` if the end marker is missing. The `dropbear` test server allows 5 connections at a time from one address that have not logged in, and all tests share one address. Remove an entry of the first pass when a record of the recovery pass has the same name, because `Entry.id` must be unique in a folder. After `parse` has thrown, the listing has failed: do not call `finish`. The two rules for the script in the note of `M7-T09` apply here too.
- **Note from `M7-T09`**: Pass `settingPermissions: options.permissions != nil` to `ShellCommand.upload`, and check on a server that overwriting a file of mode 0600 with `modified` set keeps its mode. `SSHChannelProvider.openExec` takes a `String`, which cannot carry a path that is not UTF-8: settle this first. Build every command with `ShellCommand` and give its `startMarker` to `SCPDownload.start` or `SCPUpload.start`, which own the channel from the call on. Pass `ShellCommand.probeString` to `ServerProbe`, and capture a new `probe.txt` with the settled probe command. For the other commands strip the text up to the start marker and from the end marker on, take the status from `close()` before `readError()`, and map it with `SCPFailure`. A download is proven complete only when `read` has returned nil, because the last status byte of the server is checked there: read to the end also after `size` bytes. `remove` of a missing path succeeds, because `rm -f` ends with 0. Pass `preservingTime` exactly when `SCPUploadHeader.modified` is not nil. The wire code has no time-outs of its own. BusyBox ash and fish have not run the settled commands yet.
- **Note from `M5-T13`**: a copy within one connection with `maxConcurrentOperations` 1 takes two transfer slots and a second session. `slots(for:)` in `TransferQueue+Runs.swift` does not look at `copyWithinFileSystem`, so a backend that copies on the server would take the second slot for nothing.
- **Out of scope**: Resume, a `cat` fallback, servers without POSIX `sh` (deferred).

#### M7-T11: Fault tier for legacy SCP and damaged archives

- **Goal**: Legacy SCP restarts cleanly after a broken connection, and damaged or truncated archives fail with typed errors.
- **Modules and files**: `Tests/SCPBackendTests/` (`Fault_SCP_Reset`, `Fault_SCP_Blackhole`); `Tests/ArchiveBackendTests/` (`Unit_Archive_Damaged`).
- **Depends on**: M7-T10, M7-T04.
- **Read first**: `testing.md` sections 8.1 and 8.2 (F05, F06); `protocols.md` sections 5.6 and 9.4; `transfers.md` sections 7.1 (SCP row) and 8.
- **Acceptance criteria**:
  - [x] `CFM_TEST_FAULT=1 swift test --no-parallel --filter 'Fault_SCP_'` passes: F05 (`reset_peer` during upload and download) restarts the item from byte 0 under the retry policy and the result is byte-exact, with nothing left under the final name in between; F06 fires the reply time-out for a silent shell command and cancellation takes effect within 1 s.
  - [x] `swift test --filter 'Unit_Archive_Damaged'` passes: each fixture archive truncated at 25%, 50% and 75% and with 1,000 seeded bit flips either lists the readable prefix and fails later reads with `protocolViolation`, or fails to open with `protocolViolation`; none crashes (run once with `--sanitize=address`).
  - [x] A copy job out of a truncated archive reports the failed items and leaves no partial file under a final name.
- **Result (2027-01-02)**: legacy SCP had no time limits of its own; it has now (`protocols.md` section 2.4). A flipped bit has more outcomes than the second criterion names: some go unnoticed, because a tar has no checksum over its content, and some give another name, a password question or `unsupported`. The flips of the seven seed fixtures are 100 each without `CFM_TEST_FAULT=1`. libarchive itself is not built with the address sanitizer. No fault run against `dropbear`.
- **Out of scope**: Sandboxing the archive parser in a helper process (`security.md` section 18, item 6: decided, not in v1).
- **Notes from `M7-T04`**: `Tests/ArchiveBackendTests/HostileArchives.swift` builds zip, tar and 7z archives in code (`hostileArchive`, `ustar` for hard links, `forgedSizeZip`), and `TraversalTests.swift` runs real copy jobs out of them. For the third criterion: a job whose archive cannot be opened while it is being listed ends `failed` with no items, and an entry that fails gives a failed item and leaves its `.cfmpart` file. From reading the code, not reproduced: a caller that is cancelled while `ArchiveFS.open()` runs can leave its watcher registered, so the index is built although nobody waits.

#### M7-T12: `ArchiveBackend`: RAR, volumes, ISO and CAB

- **Goal**: RAR archives, ISO images and CAB files open like zip archives, and any file of a set of volumes opens the whole set.
- **Modules and files**: `Sources/ArchiveBackend/` (RAR, ISO 9660 and CAB readers, `VolumeSet`, index name over all volumes, encryption from the entry's flag); `Sources/EngineService/` (download of every file of a remote set); `Sources/AppCore/` (which files open as archives, messages for a missing volume and for encrypted RAR); `Tests/ArchiveBackendTests/`; `Sources/TestSupport/Fixtures/archives/` (RAR files from libarchive's test suite, with its licence, because no free program writes RAR); the app's Help.
- **Depends on**: M7-T04, M7-T05.
- **Read first**: `protocols.md` sections 9.1, 9.2 and 9.4; ADR 0010 ("RAR and split archives", "ISO and CAB"); `security.md` section 4.4.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_Archive_Volumes'` passes: the set and its first file are found from any member for `.partN.rar`, `.rar` with `.r00`, `.7z.001` and `.zip.001`, in mixed case and with unrelated files beside them; a gap or a missing first file names the missing file.
  - [ ] `swift test --filter 'Unit_Archive_RAR'` passes: RAR 4, RAR 5, RAR 5 solid and the volumes of both read with the expected names, sizes and content; encrypted RAR 4 and 5, with and without encrypted names, give `unsupported(operation: "encrypted RAR")` and never "damaged"; solid RAR 4 gives `unsupported`; a missing last volume fails with a typed error after the entries before it.
  - [ ] `swift test --filter 'Unit_Archive_ISOAndCAB'` passes: images with Joliet, Rock Ridge and both give the long names, sizes and content; CAB files without compression, with MSZIP and with LZX read byte-exact; a UDF-only image and a CAB split over several files give `unsupported`, not "damaged"; an entry without a usable name is skipped and counted.
  - [ ] The damaged and hostile RAR, ISO and CAB files of libarchive's test suite neither crash nor hang the reader (run once with `--sanitize=address`), and `Integration_Archive_Conformance` has subjects for RAR 5, ISO and CAB.
  - [ ] Changing any file of a set makes the cached index invalid.
  - [ ] Manual check: open the `.r00` file of a set, copy one file out of it, and compare it with the original.
- **Out of scope**: Encrypted RAR and 7z, zip volumes named `.z01`, creating archives.
- **Notes from `M7-T04`**: `Integration_Archive_Conformance` takes its subjects from the list `formats` of the archive tests. `ArchivePool` fetches only the container of a remote archive, and the cache keeps one file in a folder: a set of volumes needs all its files side by side.

## Milestone 8: iCloud sync and extensions

**Two releases (product owner, 2027-01-02; section 6, Q17).** `M8-T01` to `M8-T07` belong to release 2 and block nothing in release 1. Release 1 has `M8-T08` without the extensions, `M8-T09` and `M8-T10`. Of the exit criteria below, release 1 needs the UI smoke tests only.

**Goal.** Synchronise connections, favourites and sync presets through the user's CloudKit private database and their secrets through iCloud Keychain, and add the `cleanerfiles` URL scheme with the Share extension and, if spike S7 passed, the Finder Sync extension. This milestone uses the identifiers of `architecture.md` section 1.1 and needs a Developer ID provisioning profile, which the product owner creates for team `W6GD3S4634`. It also introduces the only Xcode project, `Extensions/CleanerFilesExtensions.xcodeproj` (`M8-T08`, which is built before `M8-T06` and `M8-T07` although it is numbered after them), and with it the ten UI smoke tests (`M8-T09`). Its two-Mac checks use the second Mac that the product owner provides (section 6, Q8).

**Exit criteria.**

- [ ] `swift test --filter 'Unit_App_(CloudSync|Credentials|URLScheme|Handoff)'` passes.
- [ ] `scripts/bundle.sh` builds the app with both extensions in `Contents/PlugIns/`, and `scripts/check-entitlements build/CleanerFiles.app` passes.
- [ ] After `BUNDLE_CONFIG=debug scripts/bundle.sh` and `scripts/test-servers up --native`, the UI smoke command of `testing.md` section 18 passes all ten smoke tests.
- [ ] Manual check on two Macs with one Apple Account (manual checklist item "iCloud sync"): a connection created on one appears on the other within 1 minute, with its password when "Sync with iCloud" is on.
- [ ] Manual check: sharing a file from Finder's share sheet to "Send to CleanerFiles" opens the Send sheet in the app.

#### M8-T01: CloudKit synchronisation of the connection store

**Release 2** (section 6, Q17).

- **Goal**: Connections with "Sync with iCloud" on, and the groups, favourite folders and sync presets that belong to them, are mirrored to the CloudKit private database and back.
- **Modules and files**: `Sources/ConnectionStore/Sync/` (the sync interface left by `M3-T09`; its CloudKit implementation with `CKSyncEngine`, or the operation-based fallback if S6 chose it, the custom zone `Connections`, the four record types with the fields of `security.md` section 12.1, `cloud-state.json`, sending 2 s after the last edit, fetch on launch, on wake, on activation and on push; the fake backend from `M0-S6` behind the same interface; the rule that decides which groups, favourites and presets sync); `Tests/ConnectionStoreTests/` (adopts the CloudKit fake test from `M0-S6`).
- **Depends on**: M0-S6, M3-T09, M4-T04.
- **Read first**: ADR 0012 (including "Spike result"); `security.md` sections 4.6, 5.1 and 12 (what is synced and what never is); `security.md` section 12.1 (the specification this task implements, except its conflict, tombstone and account paragraphs, which are `M8-T02`); `architecture.md` section 8; `protocols.md` section 2.1; `transfers.md` section 18.2 (`SyncSpec`).
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_CloudSync'` passes against the fake backend: a local create, edit and delete of a synced item produces the matching record change; a remote change is applied to the local store and raises one change notification; a connection with the switch off never produces a record, nor does a local favourite folder or a preset between two local folders; turning the switch off removes the connection's record and the records of groups, favourites and presets that no longer qualify.
  - [ ] The records never contain host keys, TLS pins, warning acknowledgements or any secret (the test encodes a fully populated connection and compares the field names of each record type with the table in `security.md` section 12.1).
  - [ ] An interrupted upload is retried from the stored change token after a restart of the store (fake backend with an injected failure).
  - [ ] Manual check with the signed build from `M8-T04`: the first exit check of this milestone, without the password part.
- **Note from `M4-T04`**: Sync presets are in `LibraryContents.syncPresets`, have `sortIndex`, and `spec` is the JSON of `SyncSpec`. While `ConnectionLibrary.syncPresetsProblem` is not nil the list is empty; that must not be taken as deletions.
- **Out of scope**: Conflict rules and account changes (`M8-T02`); secrets (`M8-T03`).

#### M8-T02: Sync conflicts, deletions and account changes

**Release 2** (section 6, Q17).

- **Goal**: Concurrent edits, deletions and iCloud account changes are handled predictably and without data loss on the local Mac.
- **Modules and files**: `Sources/ConnectionStore/Sync/` (conflict rule, tombstones, zone-deleted and account-changed handling, quota and network errors as a visible sync state); `Tests/ConnectionStoreTests/`.
- **Depends on**: M8-T01.
- **Read first**: `security.md` sections 12.1 (conflict rule, tombstones, a record that vanishes, iCloud unavailable, account changes, states), 4.6 and 18 (question 9); ADR 0012; `testing.md` section 16 (row "iCloud sync").
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_CloudSyncConflicts'` passes against the fake backend with an injected clock: edits on two devices while one is offline resolve on both to the version with the later `modifiedAt`, and equal dates resolve by `modifiedBy`; a delete on one device and an older edit on the other end deleted on both; a delete and a newer edit end with the edited record on both; a tombstone older than 90 days is removed; a record that vanishes without a tombstone leaves the local item in place with its switch off.
  - [ ] Signing out of iCloud, switching account or a deleted zone stops sync, keeps every local connection, turns every switch off and discards queued changes; signing in to another account uploads nothing until the user turns a switch on again. While the account state is not `available`, edits are queued in `cloud-state.json` and sent when it is (fake backend with an injected account state).
  - [ ] An imported or synced record with an unknown protocol or a field that fails `ConnectionSpec` validation is ignored and counted, never applied (hostile-record cases of `security.md` section 4.6).
  - [ ] The account state (`available`, `noAccount`, `restricted`, `temporarilyUnavailable`) and the sync state (`idle`, `syncing`, `error` with a message) are published for `M8-T04` to display; a quota or network error changes no local data.
- **Out of scope**: Field-level merging (not in v1).

#### M8-T03: Synchronizable Keychain items

**Release 2** (section 6, Q17).

- **Goal**: Secrets of synced connections are stored as synchronizable Keychain items and follow the documented lifecycle when sync is turned on or off.
- **Modules and files**: `Sources/Credentials/` (synchronizable variants of the item operations, conversion between local and synchronizable items, the rules for sync on, sync off and connection deletion); `Tests/CredentialsTests/`.
- **Depends on**: M3-T08, M8-T01.
- **Read first**: `security.md` sections 5.2, 5.3, 5.4, 18 (question 9) and 19 (decisions 5 to 9); ADR 0012 ("Spike result").
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_Credentials'` passes for every row of the lifecycle table in `security.md` section 5.4, including turning "Sync with iCloud" on (the local item becomes synchronizable) and off (as the table states), against the in-memory seam; every query states `kSecAttrSynchronizable` explicitly.
  - [ ] Key passphrases are never made synchronizable (asserted for the passphrase kind).
  - [ ] A test in the `XPC` plan (`XPC_Engine_KeychainIsolation`) repeats the engine-cannot-read check for a synchronizable item on a signed build. (It needs the entitlement, so it is run with `M8-T04`.)
  - [ ] Manual check on two Macs: the password part of the milestone's first exit check; with sync off the second Mac asks for the password once.
- **Out of scope**: A Touch ID gate (not in v1).

#### M8-T04: iCloud settings, entitlements and provisioning

**Release 2** (section 6, Q17).

- **Goal**: The app is signed with the iCloud, push and keychain entitlements, and the user can turn sync on per connection and see its state.
- **Modules and files**: `scripts/Entitlements/` (entitlement files per signed item as in `security.md` section 13, with the CloudKit container `iCloud.org.crusell.cleanerfiles` and the keychain access group `W6GD3S4634.org.crusell.cleanerfiles`; push registration); `scripts/embedded.provisionprofile` (the Developer ID provisioning profile) and the step in `scripts/bundle.sh` that copies it to `Contents/embedded.provisionprofile` when the file is present and the identity is not ad hoc; `scripts/check-entitlements` and `scripts/Entitlements/allowlist.json` from `M1-T02`, extended with the iCloud, push and keychain entries; `Sources/AppUI/` ("Sync with iCloud" switch in the editor's iCloud section, the iCloud group in the Connections tab of Settings with account state and sync state, `ui.md` sections 7 and 9.9); `Tests/AppCoreTests/`; `Tests/EngineClientTests/` and `Sources/EngineProbe/` (the keychain test).
- **Depends on**: M8-T02, M8-T03, M4-T12, M0-S6 (its signing checklist says how the script embeds the profile). The product owner provides the provisioning profile.
- **Read first**: `security.md` sections 13 and 14; ADR 0004 and ADR 0012 ("Spike result" for S6); `security.md` section 12.1 (container, "What the user sees"); `ui.md` sections 7, 9.9 and 14 (D17); `testing.md` section 18 (`scripts/check-entitlements`); DS 10.2 and 18.1.
- **Acceptance criteria**:
  - [ ] `scripts/check-entitlements` passes on a bundle built by `scripts/bundle.sh` with a real identity: the app has exactly the entitlements of the table in `security.md` section 13; the engine has no keychain access group and no iCloud entitlement; `cfm-askpass` has none; no target has any of the forbidden hardened-runtime exceptions.
  - [ ] `CFM_TEST_REQUIRE_BUNDLE=1 swift test --filter 'XPC_Engine_KeychainIsolation'` passes on a bundle with the entitlement (left over from `M3-T08`): a process with the app's entitlement adds, reads, updates and deletes a local item with a unique test account; the same query from the engine process gets no item; the item is removed also when the test fails. Without the entitlement the test is skipped with that reason. `errSecItemNotFound` and `errSecMissingEntitlement` are told apart. macOS may refuse to launch `EngineProbe` with this entitlement, because the profile is for the app; a debug-only mode of the app itself is the alternative.
  - [ ] `swift test --filter 'Unit_App_Settings'` covers the iCloud section: the switch is off for a new connection and is disabled with a reason when the account state is not `available`; the sync state from `M8-T02` is shown.
  - [ ] Manual check: on a clean user account a notarised build (or a development-signed build with the same entitlements) launches, and turning on "Sync with iCloud" for one connection creates one record visible in the CloudKit console's private database for the test account.
- **Out of scope**: The release signing pipeline (`M9-T08`).

#### M8-T05: The `cleanerfiles` URL scheme and handoff files

**Release 2** (section 6, Q17).

- **Goal**: The app handles `cleanerfiles://open` and `cleanerfiles://send`, and reads handoff files from the app group container safely.
- **Modules and files**: `Sources/AppCore/URLScheme/` (URL parsing and validation, `Command.go` for `open`, the handoff file type and reader, deletion after reading, removal of handoff files older than 1 hour at launch); `Sources/AppUI/` (`onOpenURL` wiring, window selection or creation); `scripts/Info.plist` (the URL type `cleanerfiles`) and `scripts/Entitlements/` (the app group entitlement, in the identifier form that S7 found to work); `Tests/AppCoreTests/`.
- **Depends on**: M3-T20.
- **Read first**: `ui.md` sections 12 and 1.2; ADR 0015; `security.md` sections 4.3 and 13 (app group row).
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_URLScheme'` passes: `open?path=` with a percent-encoded absolute path navigates the active pane of the frontmost main window, or opens a window when none exists; a relative path, a path with a NUL byte, an unknown action and an unknown parameter are ignored; no URL can start a transfer, a connection or a deletion without a sheet.
  - [ ] `swift test --filter 'Unit_App_Handoff'` passes: a handoff file is read once and deleted; an identifier that is not a UUID or a file that does not decode is ignored; files older than 1 hour are removed at launch; listed paths that do not exist are dropped.
  - [ ] Manual check: `open 'cleanerfiles://open?path=/Applications'` in Terminal brings the app forward showing `/Applications` in the active pane.
- **Out of scope**: The extensions themselves (`M8-T06`, `M8-T07`).
- **Note from `M3-T20`**: reuse `QuickConnect` for addresses and `MainWindow.open(_:isSaved:in:saves:)` to open a connection; only local paths go through `Command.go`.

#### M8-T06: Share extension and the Send sheet

**Release 2** (section 6, Q17).

- **Goal**: "Send to CleanerFiles" in the system share sheet hands files to the app, which asks for a destination and uploads them.
- **Modules and files**: `Extensions/ShareExtension/` (sandboxed extension target `org.crusell.cleanerfiles.ShareExtension` in `Extensions/CleanerFilesExtensions.xcodeproj`, that writes the handoff file and opens `cleanerfiles://send?id=<UUID>`; contains only the shared handoff type); `Sources/AppCore/Send/` (`SendModel`: destination from saved connections, favourites and recent folders; one copy job on confirm); `Sources/AppUI/Send/` (the Send sheet); the extension's String Catalog; `Tests/AppCoreTests/`.
- **Depends on**: M8-T05, M3-T21, M8-T08.
- **Read first**: `ui.md` sections 12 and 11.2; ADR 0015; `security.md` section 13 (Share extension row); DS 18.3.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_Send'` passes with a fake engine: the sheet lists the handed-over files; choosing a saved connection and folder and confirming connects if needed and submits one copy job with those sources; Cancel submits nothing and deletes the handoff file.
  - [ ] `scripts/check-entitlements` passes for the extension: sandbox and the app group only; `otool -L` on the extension binary shows no link to `EngineClient`, `Credentials` or `ConnectionStore`.
  - [ ] Manual check: the milestone's last exit check, then confirm an upload to the native SFTPGo server and see the job complete in the transfer panel.
- **Out of scope**: A connection list or remote browser inside the extension (not in v1).

#### M8-T07: Finder Sync extension, or its replacement

**Release 2** (section 6, Q17).

- **Goal**: "Open in CleanerFiles" is available from Finder's toolbar and context menu if spike S7 passed; otherwise the documented replacement is built.
- **Modules and files**: `Extensions/FinderSyncExtension/` (sandboxed `FIFinderSync` target `org.crusell.cleanerfiles.FinderSync` in `Extensions/CleanerFilesExtensions.xcodeproj`, with one toolbar item and one context-menu item that opens `cleanerfiles://open?path=`; monitored directories `/` and mounted volumes); or, if S7 failed, the fallback named in ADR 0015's "Spike result" (a Services menu entry declared in the app's Info.plist that calls the same URL handler); the extension's String Catalog.
- **Depends on**: M0-S7, M8-T05, M8-T08.
- **Read first**: ADR 0015 (including "Spike result"); `ui.md` sections 12 and 15 (S7); `security.md` section 13 (Finder Sync row).
- **Acceptance criteria**:
  - [ ] `scripts/bundle.sh` puts the extension into `Contents/PlugIns/` (or the Services entry into the app's `Info.plist`), `pluginkit -m -i org.crusell.cleanerfiles.FinderSync` lists it after the app has been opened once, and `scripts/check-entitlements` passes for it.
  - [ ] Manual check on macOS 27 after enabling the extension in System Settings: the context menu of a folder in Finder shows "Open in CleanerFiles"; choosing it shows that folder in the app's active pane; with a file selected the containing folder opens; with nothing selected the window's folder opens.
  - [ ] Manual check: with the extension disabled or absent, the app, the URL scheme and the Share extension still work.
  - [ ] Manual check, only if S7 failed: the same three selections work through the Services menu, and `ui.md` section 12 and ADR 0015 state that the Finder Sync extension is not shipped.
- **Out of scope**: Badges, sync status icons and Finder mounting (deferred).

#### M8-T08: The extensions' Xcode project and its place in the bundle script

- **Goal**: `Extensions/CleanerFilesExtensions.xcodeproj` exists with the two extensions as empty sandboxed shells and the UI smoke test bundle, and `scripts/bundle.sh` builds the extensions, copies them into the app and signs them. This task is built before `M8-T06` and `M8-T07`.
- **Release 1** (section 6, Q17): only the project with the target and scheme `UISmokeTests`, its set-up and the placeholder test, that is, the fourth criterion and the fifth with one target. The two extension targets, the steps of `scripts/bundle.sh` for them and the other criteria come with release 2.
- **Modules and files**: `Extensions/CleanerFilesExtensions.xcodeproj` (targets `ShareExtension`, `FinderSyncExtension` and the XCUITest bundle `UISmokeTests` with no host app; no app target; `SWIFT_VERSION = 6`, arm64 only, deployment target 27.0, warnings as errors; a local package reference to the root package for the shared handoff type only; schemes `Extensions` and `UISmokeTests`); `Extensions/ShareExtension/`, `Extensions/FinderSyncExtension/` (an `Info.plist` and a principal class that does nothing yet); `Extensions/UISmokeTests/` (the set-up that reads `build/bundle.env`, registers the bundle with `lsregister -f` and launches it by bundle identifier, and one placeholder test that asserts the main window exists); `scripts/bundle.sh` (when `Extensions/CleanerFilesExtensions.xcodeproj` exists: `xcodebuild build -scheme Extensions` into `.build/extensions`, copy the two `.appex` bundles to `Contents/PlugIns/`, sign each with its entitlements file before the app); `scripts/Entitlements/` (one file per extension: sandbox and the app group) and `allowlist.json`; `.gitignore` already covers `xcuserdata`.
- **Depends on**: M0-S13 for release 1. For release 2 also M8-T05, M0-S7 (its "Spike result" in ADR 0015 says whether script-embedded extensions load and which fallback applies), M0-S13 (launch of the script-built bundle from XCUITest).
- **Read first**: `architecture.md` section 3; ADR 0015 (decision 6 and "Spike result"); ADR 0016 (decision 4); `ui.md` section 12; `security.md` section 13 (extension rows); `testing.md` sections 13 and 18.
- **Acceptance criteria**:
  - [ ] `scripts/bundle.sh` succeeds and `find build/CleanerFiles.app/Contents/PlugIns -name '*.appex'` lists two extensions; `codesign --verify --strict` passes for each and for the app.
  - [ ] `scripts/check-entitlements build/CleanerFiles.app` passes: each extension has the sandbox entitlement and the app group and nothing else.
  - [ ] After the app has been opened once, `pluginkit -m -i org.crusell.cleanerfiles.ShareExtension` and `pluginkit -m -i org.crusell.cleanerfiles.FinderSync` each list the extension (the second only if S7 passed).
  - [ ] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, the UI smoke command of `testing.md` section 18 runs the placeholder test and passes; with a second copy of the app in `/Applications`, the test still drives the copy in `build/` (checked once by hand: the window title shows the debug build's version).
  - [ ] `git ls-files | grep -c xcodeproj/project.pbxproj` prints 1: there is exactly one Xcode project, and it has no app, engine or askpass target (`xcodebuild -list -project Extensions/CleanerFilesExtensions.xcodeproj` shows three targets).
- **Out of scope**: Extension behaviour (`M8-T06`, `M8-T07`); the ten smoke tests (`M8-T09`); moving any app code into the Xcode project.

#### M8-T09: The ten UI smoke tests

- **Goal**: The ten user journeys of `testing.md` section 13 run as XCUITests against the script-built app, and replace the manual journey steps of milestones 1 to 3 as the regular check.
- **Modules and files**: `Extensions/UISmokeTests/` (ten tests, one per journey: 1 launch, 2 keyboard navigation, 3 local copy between panes, 4 conflict and Skip, 5 inline rename and delete to the Trash, 6 SFTP connect with host-key sheet, 7 upload and download, 8 Quick Look, 9 quit prompt during a speed-limited transfer, 10 engine kill and reconnect; shared helpers that create the two temporary folders, pass them as the launch arguments of `M1-T16`, read `Tests/Servers/.env.generated` and find elements by `accessibilityIdentifier`); `testing.md` section 19 (the `macos` job runs the command on merge to main).
- **Depends on**: M8-T08, M1-T16, M1-T19, M2-T20, M2-T21, M2-T22, M3-T11, M3-T20, M3-T21. If S7 left a Finder Sync registration hook, test 1 also asserts it (`testing.md` section 20).
- **Read first**: `testing.md` sections 13, 17 and 18; `ui.md` sections 2.5, 8 and 9.1; the manual journey steps in the tasks named under "Depends on", which state the expected result of each journey.
- **Acceptance criteria**:
  - [ ] After `BUNDLE_CONFIG=debug scripts/bundle.sh` and `scripts/test-servers up --native`, `xcodebuild test -project Extensions/CleanerFilesExtensions.xcodeproj -scheme UISmokeTests -destination 'platform=macOS,arch=arm64'` runs exactly ten tests and all pass, three times in a row, in at most 10 minutes per run.
  - [ ] Each test asserts the expected result written in the manual step of its journey (the tasks listed under "Depends on"); no view needed a new `accessibilityIdentifier` (if one did, the owning view's task is named in the pull request).
  - [ ] No test sleeps for a fixed time; each waits for an element or a state (`testing.md` section 17). Test 10 lets the engine run for at least 10 s before it kills it.
  - [ ] Without the native servers, tests 6, 7 and 10 are skipped with that reason and the other seven pass.
  - [ ] The manual journey steps in `M1-T16`, `M1-T19`, `M2-T20`, `M2-T21`, `M2-T22`, `M3-T11`, `M3-T20` and `M3-T21` are marked in this file as "automated by `M8-T09`".
- **Out of scope**: An eleventh test; drag and drop, context menus and the extensions under XCUITest (manual checklist, `testing.md` section 13). Fallback (risk R20): a test that cannot be made stable keeps its `Unit_App_` suite and manual step, and `testing.md` section 13 is corrected.

#### M8-T10: Saved passwords: Keychain entitlement and provisioning profile

- **Goal**: The app can store secrets in the data protection keychain, as `M3-T08` built it. Without the entitlement macOS refuses every item, so this part of `M8-T04` stays in release 1; iCloud and push do not.
- **Modules and files**: `scripts/Entitlements/` (`com.apple.application-identifier`, `com.apple.developer.team-identifier` and `keychain-access-groups` with `W6GD3S4634.org.crusell.cleanerfiles`, for the app only, used when a profile is embedded; no iCloud and no push entitlement); `scripts/bundle.sh` (copies the provisioning profile to `Contents/embedded.provisionprofile`; its path comes from the environment, because a development profile names devices and is never in the repository; without a profile or with an ad hoc signature the bundle is as before); `scripts/check-entitlements` and `scripts/Entitlements/allowlist.json`; `Tests/EngineClientTests/` and `Sources/EngineProbe/` (the keychain test).
- **Depends on**: M3-T08, M0-S6 (development round). The product owner creates the Developer ID profile for the last criterion; the development profile exists.
- **Read first**: `security.md` sections 5.2, 13 and 14; ADR 0012 and ADR 0004 ("Spike result" for S6); `testing.md` section 18.
- **Acceptance criteria**:
  - [x] `scripts/check-entitlements` passes on a bundle with a profile: the app has the three entitlements above and nothing else, the engine and `cfm-askpass` have none. It passes on an ad hoc bundle without a profile as well.
  - [x] `CFM_TEST_REQUIRE_BUNDLE=1 swift test --filter 'XPC_Engine_KeychainIsolation'` passes on a bundle with the entitlement, as described in `M8-T04`: local items only, each with a unique test account, removed also when the test fails; the engine process gets none of them.
  - [ ] Manual check: a password saved with a connection is used after the app has been quit and opened again, without a question.
  - [ ] Manual check on the notarised build, with `M9-T08`: the same with the Developer ID profile.
- **Out of scope**: Synchronizable items, CloudKit, push and the iCloud settings (`M8-T01` to `M8-T04`, release 2).

## Milestone 9: Hardening and release

**Goal.** Make the app shippable: onboarding with the Full Disk Access guide, the accessibility and localisation passes, complete error presentation with the Activity log and diagnostics export, the performance benchmarks, the security suites and per-backend review, signing, notarisation and packaging with the local release script, the GitHub Actions test workflows, automatic updates with Sparkle 2 (ADR 0019), and the release checklist.

**Exit criteria.**

- [ ] `scripts/test-servers up` then `swift test` passes with every suite of tiers L0 to L4 enabled, and `scripts/test-fault` passes.
- [ ] After `BUNDLE_CONFIG=debug scripts/bundle.sh`, `swift test --filter 'XPC_'` passes, and after `scripts/test-servers up --native` the UI smoke command of `testing.md` section 18 passes.
- [ ] `CFM_PERF=1 CFM_PERF_STRICT=1 swift test -c release --filter 'Perf_'` passes on the reference Mac.
- [ ] On the product owner's Mac, `scripts/release.sh` run on a tagged commit produces a notarised, stapled `CleanerFiles-<version>.zip` and `CleanerFiles-<version>.dmg` and a signed `appcast.xml` in `build/release/`, and its verification steps pass.
- [ ] Manual checklist item "Automatic update" of `testing.md` section 16 passes: build N updates itself to build N+1 from a local appcast.
- [ ] Every row of the manual test checklist in `testing.md` section 16 is recorded as passed in `docs/release-checklist.md`.

#### M9-T01: Onboarding and the Full Disk Access guide

- **Goal**: First launch offers a short, skippable onboarding, and panes that hit a privacy restriction explain how to grant access.
- **Modules and files**: `Sources/AppCore/Onboarding/` (`OnboardingModel`, first-run flag, the access probe chosen by `M0-S5`); `Sources/AppUI/Onboarding/` (the onboarding sheet with the steps of DS 18.2, "Open System Settings" deep link); `Sources/PaneUI/` ("access needed" state action); `Tests/AppCoreTests/`.
- **Depends on**: M0-S5, M4-T12.
- **Read first**: `local-files.md` sections 11.1, 11.2, 11.3 and 11.4; `security.md` section 10; `ui.md` sections 2.2 ("access needed" row) and 13 (question 12); ADR 0018 ("Spike result" for S5); `ui.md` section 9.9; DS 18.2; mockup `12-onboarding.html`.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_Onboarding'` passes: onboarding shows once, can be skipped at every step, can be reopened from the Help menu, and never blocks the main window; choosing the Commander-like preset there sets `shortcuts.preset`.
  - [ ] `swift test --filter 'Unit_App_PaneState'` covers "access needed": `permissionDenied` on a path under the protected locations listed in `local-files.md` section 11 shows the state with the "Open System Settings" action; other `permissionDenied` errors show the ordinary error state.
  - [ ] The manual steps of `M0-S5` have been done and their answers are in ADR 0018; the address of the Full Disk Access pane was opened successfully.
  - [ ] Manual checklist items "Full Disk Access" and "Privacy prompts" of `testing.md` section 16 pass, including a copy out of `~/Library/Mail` performed by the engine after the grant.
- **Out of scope**: Requiring Full Disk Access; detecting the grant by reading the TCC database.

#### M9-T02: Accessibility pass

- **Goal**: The app is fully usable with VoiceOver and the keyboard, and honours the system display settings.
- **Modules and files**: `Sources/AppCore/Accessibility/` (announcements produced from model changes); `Sources/PaneUI/`, `Sources/AppUI/`, `Sources/TerminalUI/` (labels, values, row state words, custom actions, tab-group roles, reduced transparency, increased contrast and reduced motion variants); `Tests/AppCoreTests/`, `Tests/PaneUITests/`.
- **Depends on**: M7-T07, M8-T09.
- **Read first**: `ui.md` sections 10, 11.1 and 3.4; DS 23.1, 23.2, 23.3 and 23.4; mockup `14-appearances-and-states.html`.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_Announcements'` passes: folder loaded (final count only), pane switched, transfer finished, connection lost and restored, and conflict raised each produce exactly one announcement with the DS 23.1 priority.
  - [ ] `swift test --filter 'Unit_App_AccessibilityAudit'` passes with off-screen views: every icon-only control has a label equal to its tooltip; rows expose the state words of `ui.md` section 11.1; each pane container's label contains position, folder, location kind, connection state and "active".
  - [ ] One `performAccessibilityAudit()` call is added to an existing smoke test for the main window and passes (no new smoke test is added).
  - [ ] Manual checklist item "Visual review" passes: light, dark, increased contrast and reduced transparency against the mockups; VoiceOver reads pane rows and transfer state; every command is reachable without a pointer.
- **Out of scope**: Additional languages.

#### M9-T03: Localisation audit

- **Goal**: Every user-visible string comes from a String Catalog in British English, with stable keys, comments and plural variants.
- **Modules and files**: `Sources/AppCore/Resources/Localizable.xcstrings`, and the catalogues of `PaneUI`, `AppUI`, `TerminalUI` and each extension; `scripts/lint-strings` (fails on string literals passed to UI text APIs outside catalogues, on keys without a comment, and on keys that do not match `area.element.purpose`); the six usage descriptions in `scripts/Info.plist` and `scripts/Engine-Info.plist`, which are plain values until then, moved into a String Catalog; fixes across UI modules.
- **Depends on**: M9-T02. The base language is British English (`en-GB`), confirmed by the product owner on 2026-12-28 (section 6, Q1).
- **Read first**: `ui.md` section 11.2; `architecture.md` section 1 (Language row); DS 24.
- **Acceptance criteria**:
  - [ ] `scripts/lint-strings` passes and is added to the lint step of the definition of done in root `CLAUDE.md`.
  - [ ] `swift test --filter 'Unit_App_Strings'` passes: every key resolves in `en-GB`; every key with a count has plural variations; no catalogue entry is marked stale or untranslated; protocol names appear unlocalised.
  - [ ] A pseudo-language run (double-length strings through the scheme's application-language option) of the main window, Settings, Connections and the transfer panel shows no clipped or overlapping text (manual check with four screenshots attached to the task's pull request).
  - [ ] `scripts/lint-strings` also fails on the US spellings "color", "center", "favorite", "canceled" and "synchronize" inside catalogue values (keys and code identifiers are exempt), and reports none.
- **Note from `M3-T08`**: the lint needs an exception for the label and description of keychain items in `Sources/Credentials`, which `security.md` section 5.2 prescribes.
- **Out of scope**: Translations.

#### M9-T04: Error presentation, Activity log and diagnostics export

- **Goal**: Every error is presented through `ErrorPresenter` with the documented text rules, and the user can inspect recent activity and export diagnostics.
- **Modules and files**: `Sources/AppCore/Errors/` (`ErrorPresenter` completed for every `VFSError` case with recovery actions); `Sources/AppCore/Diagnostics/` (`ActivityLogModel` fed by the app's warnings and errors and by `logLine` events, and refilled with `recentLog(2000)` after launch and after an engine restart; `DiagnosticsExportModel`, the export archive builder with the content and rendering rules of the diagnostics column); `Sources/EngineService/` (the 2,000-line in-memory buffer and the handler of `recentLog(limit)`, which returns lines as literal text plus `LogValue`s, not rendered text); `Sources/AppUI/` (Show Details disclosure, the Activity window and its Window › Activity menu item, the Help › Export Diagnostics… item and sheet with the content preview); `Tests/AppCoreTests/`.
- **Depends on**: M7-T10, M6-T14.
- **Read first**: `ui.md` section 11.3; `security.md` sections 11.1, 11.2, 11.3 and 11.4; `ui.md` sections 1.2 (Activity scene) and 9.11; `architecture.md` sections 5 (`recentLog`, `logLine`) and 10; DS 24.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_ErrorPresenter'` passes: one case per row of the table in `ui.md` section 11.3 with its message content and actions; raw server text appears only in the details value and only after redaction; `cancelled` produces nothing; the status-bar detail is built from the case name and numeric codes only.
  - [ ] `swift test --filter 'Unit_App_DiagnosticsExport'` passes: the archive contains exactly the items of `security.md` section 11.4; hosts are hashed; a planted password, S3 secret, one-time code and passphrase that passed through connections during the test appear nowhere in the archive; crash reports are included only when the option is on. `swift test --filter 'Unit_App_ActivityLog'` passes with a fake engine: the model keeps at most 2,000 lines, sends `recentLog(2000)` at start and after an engine restart, and merges the reply without duplicates.
  - [ ] Manual check: disconnect the network during a listing; the banner text follows the table; Show Details reveals the redacted server text; Window, Activity shows the connection error with the host name in clear; Help, Export Diagnostics… writes an archive whose file list matches the sheet's preview.
- **Note from `M2-T22`**: `FileCommandAlerts` makes its title from `FileCommandFailure` and its sentence from `VFSError.transferReason`; replace both with `ErrorPresenter`.
- **Out of scope**: Uploading diagnostics anywhere; a crash reporter.
- **Note from `M3-T20`**: the offline banner of DS 10.3 in the Connections window and the unsafe-name count of `security.md` section 4.2 are not built.

#### M9-T05: Performance benchmarks and baseline

- **Goal**: Every performance target has a benchmark, and the accepted values are recorded as the baseline.
- **Modules and files**: `Tests/*Tests/` (`Perf_Local_Listing`, `Perf_Engine_Events`, `Perf_Engine_RemoteListing`, `Perf_Transfer_*` one per target P1 to P11, `Perf_Sync_Compare` for P12, `Perf_SFTP_Codec`, the cancellation-latency benchmark); `Tests/Perf/baseline.json`; `Sources/TestSupport/` (the result writer to `.build/perf/<date>-<commit>.json`, the strict comparison); `scripts/measure.sh` and `scripts/perf-gate.sh` with `scripts/tools/perf_gate.py` (the siblings' names and roles: `measure.sh <CleanerFiles.app>` prints JSON lines with the newest `Perf_` medians, the bundle size and the launch time; `perf-gate.sh` builds a rehearsal release once `scripts/release.sh` exists, or a plain `scripts/bundle.sh` bundle before that, runs `measure.sh`, compares with `Tests/Perf/baseline.json` and writes `docs/perf-results.md`).
- **Depends on**: M6-T13, M7-T11. The reference Mac is the product owner's development Mac, which the product owner provides for the baseline run (section 6, Q8).
- **Read first**: `testing.md` section 14; `transfers.md` section 21; `local-files.md` section 13; `architecture.md` section 9.
- **Acceptance criteria**:
  - [ ] `CFM_PERF=1 swift test -c release --filter 'Perf_'` runs one benchmark per row of the table in `testing.md` section 14 and per target P1 to P12, each five times, and writes the JSON file with machine model, OS version and medians.
  - [ ] `CFM_PERF=1 CFM_PERF_STRICT=1 swift test -c release --filter 'Perf_'` passes on the reference Mac; any target that cannot be met is listed in the task's pull request with its measured value and a proposed change to the owning document, and the product owner decides before the task closes.
  - [ ] `Tests/Perf/baseline.json` is committed with the reference Mac's model recorded.
  - [ ] Without `CFM_PERF=1` no `Perf_` suite runs (`swift test --filter 'Perf_'` reports all skipped).
  - [ ] `scripts/perf-gate.sh` exits 0 on the reference Mac and writes `docs/perf-results.md` with one row per benchmark, the machine model, the macOS version, the load average at the start and how the measured bundle was signed. A measurement that needs the engine requires a bundle with a real identity (`security.md` section 13.1).
- **Note from `M3-T16`**: P3 is missed for uploads without delay (section 9, gap 28). Until that is fixed or the target changes, `CFM_PERF_STRICT=1` fails in `Perf_Transfer_SmallFiles`. Profile the queue, the journal and the data path first. Downloads are not measured. The case without delay runs three times, not five.
- **Out of scope**: Performance work beyond fixing misses found here.

#### M9-T06: Security test suites

- **Goal**: The cross-cutting security tests of `testing.md` section 15 exist and pass for every backend.
- **Modules and files**: `Tests/EngineServiceTests/` (`Integration_Security_LogRedaction`), `Tests/VFSTests/` (`Unit_Security_HostileNames` completed for every backend's `makeName` and display path), `Tests/TransferEngineTests/` (`Unit_Security_LocalWriteRule`), completion of `Unit_Security_ListingTraversal` for any backend that lacks it; fixes wherever a test fails.
- **Depends on**: M7-T10, M6-T14.
- **Read first**: `testing.md` section 15; `security.md` sections 4.2, 4.5, 11.1, 11.2 and 16.
- **Acceptance criteria**:
  - [ ] `scripts/test-servers up` then `swift test --filter 'Integration_Security_LogRedaction'` passes: after connecting to one server of each protocol with planted secrets (password, key passphrase, one-time code, S3 secret key, session token, archive password), performing a transfer and forcing one error per connection, no planted value appears in the captured log of app-side modules, of the engine, in any `VFSError` description, or in the journal database file.
  - [ ] `swift test --filter 'Unit_Security_'` passes and contains every suite named in `testing.md` section 15 (a test compares the list of registered suite names with a list in the test).
  - [ ] `swift test --filter 'Unit_Security_LocalWriteRule'` passes: a job whose source names contain `..`, `/`, a leading `~` or a symbolic-link parent created during the job writes nothing outside the chosen destination, for sources from every backend's test double.
- **Out of scope**: Penetration testing by a third party.

#### M9-T07: Security review per backend

- **Goal**: Each backend is reviewed against the checklist, and every finding is fixed or recorded.
- **Modules and files**: `docs/security-review.md` (one filled checklist per backend: Local, SFTP, SCP, FTP and FTPS, S3, WebDAV, Archive; each item marked pass with the test or file that proves it, or fail with the fix); fixes in the affected modules.
- **Depends on**: M9-T06.
- **Read first**: `security.md` sections 15 and 16 in full, and 18 (items 2, 5, 7 and 10, whose decided follow-up is carried out or recorded in the review document).
- **Acceptance criteria**:
  - [ ] `docs/security-review.md` contains every checklist item of `security.md` section 16 for each of the seven backends, and no item is left blank (`grep -c 'TODO\|\[ \]' docs/security-review.md` prints 0).
  - [ ] Every "pass" names a test suite that exists (`swift test --filter '<name>'` finds at least one test for each name; a script in the task's pull request checks this).
  - [ ] Every row of the "Secure defaults" table in `security.md` section 15 is confirmed by a named unit test or a line of `Unit_App_Settings`.
  - [ ] Items 2, 5, 7 and 10 of `security.md` section 18 each have a one-line outcome in the review document: whether the launch constraint was added, the cost of `ControlMaster=ask` (2 to 41 ms per session in spike S1) and whether it was adopted, that a custom `UserKnownHostsFile` stays ignored, and whether an HTML preview can make network requests.
- **Out of scope**: Changing approved security decisions; that needs the product owner and an ADR.

#### M9-T08: Signing, notarisation and packaging

- **Goal**: One script, run on the product owner's Mac as the sibling apps' releases are, produces a signed, notarised, stapled zip and disk image from a tagged commit and verifies them.
- **Modules and files**: `scripts/release.sh` (modelled on the siblings' script: calls `scripts/bundle.sh` with `BUNDLE_APP=build/release/CleanerFiles.app`, the identity "Developer ID Application: Cristoffer Crusell (W6GD3S4634)" and `SIGN_FLAGS="-o runtime --timestamp"`, without the siblings' universal `BUILD_FLAGS`; fails on `get-task-allow`, on `EngineProbe` in the bundle and on the marker text `CFM_ADHOC_PEERS` in the app or engine executable; `notarytool submit --wait` with the keychain profile `cshot-notary`; `stapler staple`; `ditto -c -k --keepParent` to `CleanerFiles-<version>.zip`; a disk image `CleanerFiles-<version>.dmg` with an Applications shortcut that opens its window on mount, built, signed, notarised and stapled as in the siblings' script; verification with `codesign --verify --strict` on every nested item, `spctl`, `stapler validate` and `scripts/check-entitlements`; unversioned copies `CleanerFiles.dmg` and `CleanerFiles.zip`; `--no-notarize` for a rehearsal that signs ad hoc when the identity is missing; `CODESIGN_IDENTITY` as an override); `docs/RELEASING.md` (the siblings' structure: one-time setup with the certificate, `xcrun notarytool store-credentials cshot-notary --apple-id <apple-id> --team-id W6GD3S4634` and the Sparkle key; the steps of each release, ending with the tag `v<version>` and the GitHub release assets).
- **Depends on**: M8-T10. Releases are made only on the product owner's Mac (section 6, Q3 and Q9): the Developer ID certificate and the notarisation profile are in its login keychain, and there is no release workflow.
- **Read first**: `security.md` sections 13, 13.1 and 14; ADR 0004 (decisions 6, 8 and 9); ADR 0016; `testing.md` sections 16 (row "Notarized build") and 18; the sibling files `scripts/release.sh` and `docs/RELEASING.md` of CleanerBar, as models.
- **Acceptance criteria**:
  - [ ] `scripts/release.sh --no-notarize` on a Mac without the Developer ID identity performs every step except notarisation with an ad hoc signature and writes the zip and the disk image into `build/release/`; the script reads no credential from the environment, names the notarisation profile only by its keychain profile name and prints no secret.
  - [ ] The script stops with an error when an executable contains `CFM_ADHOC_PEERS`, the flag that drops the XPC peer requirement (shown once by building with the flag by hand). An ad hoc rehearsal bundle keeps the requirement, so it starts but cannot talk to its engine; anything that needs the engine is checked on a build with a real identity.
  - [ ] On the product owner's Mac, `scripts/release.sh` on a tagged commit exits 0 and every verification step passes (shown by the script's output attached to the pull request); `lipo -archs` on each executable prints `arm64` only; the app's minimum system version is 27.0; `spctl -a -vv -t install` accepts the disk image and `spctl -a -vv` accepts the app unpacked from the zip.
  - [ ] The script refuses a full release on a working tree with uncommitted changes or on a commit without a tag `v<version>` that matches `CFBundleShortVersionString`; `--no-notarize` skips this check.
  - [ ] `ls .github/workflows` shows no release workflow, and `grep -rn 'contents: write\|secrets\.' .github/workflows` finds nothing except the AWS test variables of `cloud-weekly.yml` once that file exists.
  - [ ] Open since the spikes and checked here on the notarised build: the engine starts (S13), `ssh` and `cfm-askpass` work (S1), an archive opens (S9), and a Full Disk Access grant covers the engine (S5).
  - [ ] Manual checklist item "Notarized build" passes on a clean user account, with the disk image from `build/release/` copied to that account through a download (so that it carries the quarantine attribute).
- **Out of scope**: The Sparkle integration in the app (`M9-T11`); the EdDSA key, the appcast and the GitHub release (`M9-T12`); a release workflow in CI (rejected, ADR 0004); a universal build; a Mac App Store build (deferred).

#### M9-T09: Continuous integration workflows

- **Goal**: The GitHub Actions test workflows of `testing.md` section 19 exist in full and call only the documented commands. They run tests only; no workflow signs, notarises or publishes.
- **Modules and files**: `.github/workflows/ci.yml` (jobs `lint`, `linux-portable`, `macos`), `nightly.yml` (jobs `matrix`, `perf-report`), `cloud-weekly.yml` (job `aws`); image caching for the compose stack. `ci.yml` already exists from `M1-T02` in the siblings' one-job shape; this task extends it to the three jobs first, alone; the other two files are added only after the extended `ci.yml` is green on the main branch. Every workflow keeps `permissions: contents: read`.
- **Depends on**: M9-T05, M8-T09 (the UI smoke command on merge to main). The GitHub repository is `crusell/cleanerfiles`; the product owner stores the AWS test variables as repository secrets (section 6, Q3 and Q8).
- **Read first**: `testing.md` sections 18, 19 and 17; ADR 0014; ADR 0016; `testing.md` section 20 (S8 result). The commands that install Swift on the Linux runner are in section 19; S8 did not try them on a real runner.
- **Acceptance criteria**:
  - [ ] Every `run:` step in the three workflow files is a command that appears in `testing.md` section 6, 18 or 19 or a script under `scripts/` (checked by reading; the pull request lists each step with its source line).
  - [ ] A pull request that breaks a unit test turns `ci.yml` red in `linux-portable` and `macos`; reverting turns it green (shown by two workflow runs linked in the pull request).
  - [ ] `cloud-weekly.yml` has no `pull_request` trigger and reads the AWS variables from repository secrets only.
  - [ ] `ci.yml` was merged and green on the main branch before `nightly.yml` and `cloud-weekly.yml` were added (shown by the linked workflow runs).
  - [ ] No signing key, notarisation credential or EdDSA key is referenced by any workflow, and no workflow has `contents: write` (`grep` over `.github/workflows`, shown in the pull request).
- **Out of scope**: Any release workflow: releases are made locally with `scripts/release.sh` (`M9-T08`, `M9-T12`).

#### M9-T10: Release checklist and manual test run

- **Goal**: The manual checklist is run on a release candidate and the result, with known issues, is recorded.
- **Modules and files**: `docs/release-checklist.md` (the rows of `testing.md` section 16 as a checklist with date, build number, tester and result; third-party licence notices; the statement of what the update check sends, copied from `security.md` section 12; the procedure for a lost or leaked EdDSA key from ADR 0019); `Sources/AppUI/Resources/Acknowledgements` (licence texts of SwiftNIO, the swift-nio-ssl fork, SwiftTerm, Sparkle with its bundled bsdiff, sais-lite and ed25519 code, libarchive, xz, zstd, zlib, bzip2, whose texts are in `Vendor/CArchive-LICENCES.txt`); the app icon `design/icon/AppIcon.icns`, which `scripts/bundle.sh` copies into `Contents/Resources/` (a placeholder icon: no icon is commissioned for v1, section 6, Q6); `README.md` completed in the siblings' structure (what the app does, Install, Privacy, Size and speed with a link to `docs/perf-results.md`, Left out on purpose, Limits, Build from source, Licence).
- **Depends on**: M9-T01, M9-T03, M9-T04, M9-T07, M9-T08, M9-T11, M9-T12. The product owner provides what the manual rows need (section 6, Q8): the second Mac on the same Apple Account, the AWS test bucket, an R2 account, a B2 account or both, the FIDO key, 1Password and Secretive.
- **Read first**: `testing.md` sections 16 and 17; `security.md` sections 12 and 14; `architecture.md` sections 1 (Licences row) and 3 (dependencies table); ADR 0016; ADR 0019; `ui.md` section 13 (question 16).
- **Acceptance criteria**:
  - [ ] Every row of `testing.md` section 16 has a recorded result in `docs/release-checklist.md` for the release-candidate build; a failed row has a linked fix or an explicit product-owner waiver.
  - [ ] The acknowledgements list equals the output of `swift package show-dependencies`, plus the libraries in `scripts/build-libarchive.sh` (a script in the pull request compares the lists), and none has a licence outside the allowed list of `architecture.md` section 1.
  - [ ] The licence and NOTICE texts of every linked package (since `M5-T01` SwiftNIO, its dependencies and BoringSSL in our fork) are inside the app, not only linked from the README.
  - [ ] All exit criteria of milestones 1 to 9 are re-run on the release-candidate commit and pass.
  - [ ] The About window shows the version and build number of the tagged commit (manual check).
  - [ ] The placeholder icon file holds every size `iconutil` expects (`iconutil -c iconset design/icon/AppIcon.icns` lists them) and appears in the Dock, the About window and on the disk image (manual check).
  - [ ] The row "Real providers" is recorded for AWS S3 and for each of R2 and B2 for which an account was provided, at least one of the two; the row "Automatic update" is recorded with the two builds of `M9-T12`.
- **Out of scope**: Marketing material and a website; designing or commissioning an app icon.

#### M9-T11: Sparkle integration in the app

- **Goal**: The app checks for updates with Sparkle 2, offers them through Sparkle's standard windows, has its update setting and menu item, and never installs an update while transfers are running.
- **Modules and files**: `Package.swift` (Sparkle 2 as a dependency pinned with `exact:`, declared only when the manifest is evaluated on macOS, and a product dependency of the `CleanerFiles` executable target only; `Package.resolved` committed); `scripts/bundle.sh` (embeds `Sparkle.framework` from `.build/artifacts/sparkle/Sparkle/Sparkle.xcframework` with `ditto`, adds the run path `@executable_path/../Frameworks`, removes Sparkle's XPC services from the embedded framework, signs `Autoupdate`, `Updater.app` and the framework before the app); `scripts/Info.plist` (the keys `SUFeedURL` with the value `https://github.com/crusell/cleanerfiles/releases/latest/download/appcast.xml`, `SUPublicEDKey`, `SUVerifyUpdateBeforeExtraction`, `SURequireSignedFeed`, `SURequireFeedBundleIdentifier` and `SUScheduledCheckInterval` 86400, with `SUEnableAutomaticChecks`, `SUAutomaticallyUpdate` and `SUEnableSystemProfiling` absent); `Sources/CleanerFiles/Updater/UpdaterController.swift` (the only file that imports Sparkle: an adapter around `SPUStandardUpdaterController` and its delegate); `Sources/AppCore/Updates/` (`UpdateControlling`, `UpdateInstallGate`); `Sources/AppUI/` (CleanerFiles › Check for Updates…, the Updates group in the General tab of Settings, the install confirmation that reuses the quit confirmation); `scripts/Entitlements/allowlist.json` (entries for `Sparkle.framework`, `Autoupdate` and `Updater.app`, each with no entitlements); `Tests/AppCoreTests/`.
- **Depends on**: M2-T20, M4-T05, M4-T12. Until `M9-T12` stores the real public key, `SUPublicEDKey` holds the siblings' placeholder `REPLACE_WITH_SPARKLE_PUBLIC_KEY`; the manual check below writes the public half of a throwaway key pair and the local feed address into the built bundle's `Info.plist` with `plutil`, re-signs the bundle, and commits nothing.
- **Read first**: ADR 0019; `ui.md` sections 9 (row Updates), 9.9, 9.10 and 14 (D18); `security.md` sections 4.7, 12, 13 and 15; `architecture.md` sections 2 (rule 5) and 3 (dependency table); `transfers.md` section 16; `testing.md` sections 15 (`Unit_App_UpdateInstallGate`) and 16 (row "Automatic update"); ADR 0016.
- **Acceptance criteria**:
  - [ ] `swift test --filter 'Unit_App_UpdateInstallGate'` passes with a fake transfer queue and a fake remote-edit registry: with no active job and no upload pending the gate allows the install at once; with an active job or a pending upload it defers; "install when transfers finish" calls the install handler exactly once when the queue becomes idle; "install now" sends `prepareShutdown` and then calls the handler; "cancel" never calls it; a job that starts while the gate waits keeps it waiting.
  - [ ] `swift test --filter 'Unit_App_Settings'` covers the update controls with a fake `UpdateControlling`: "Check for updates automatically" reads and writes the fake's setting and creates no `UserDefaults` key of `SettingsModel`; "Check Now" and the menu item are disabled while the fake reports that no check can start.
  - [ ] `grep -rl 'import Sparkle' Sources Tests Extensions` prints only `Sources/CleanerFiles/Updater/UpdaterController.swift`; in `swift package describe` only the target `CleanerFiles` depends on the Sparkle product; and the Linux job of `ci.yml` (or, before `M9-T09`, a `swift build` in the Linux environment of spike S8) still resolves and builds without fetching Sparkle.
  - [ ] After `scripts/bundle.sh`, the built app contains `Sparkle.framework` without an `XPCServices` directory, and `scripts/check-entitlements` passes on it.
  - [ ] Manual check with a local HTTPS server as the feed address: the first launch makes no request; the second launch shows Sparkle's question about automatic checks and no request arrives before it is answered; CleanerFiles › Check for Updates… then makes one request and reports that the app is up to date; Settings, General shows the switch and the Check Now button, and the switch matches the answer given.
- **Out of scope**: Signing Sparkle's helpers for release, the EdDSA key, the appcast and the GitHub release (`M9-T12`); delta updates, beta channels and a custom update interface (deferred, ADR 0019); updating anything from the engine.

#### M9-T12: Appcast generation and EdDSA signing in the release script, and the GitHub release

- **Goal**: A release made with `scripts/release.sh` yields an EdDSA-signed zip archive and a signed appcast, and attaching them to the GitHub release makes installed copies update. (The title used to end "and the release workflow"; there is no release workflow.)
- **Modules and files**: `scripts/release.sh` (after stapling: copies the zip into a fresh folder and runs `.build/artifacts/sparkle/Sparkle/bin/generate_appcast --account cleanerfiles`, or `--ed-key-file "$SPARKLE_KEY_FILE"` when that variable is set, with `--download-url-prefix https://github.com/crusell/cleanerfiles/releases/download/v<version>/`, `--full-release-notes-url` and `--link` as in the siblings' script, writing `build/release/appcast.xml`; stops if the appcast has no `sparkle:edSignature`; `sign_update --verify` on the zip; refuses a full release while `scripts/Info.plist` holds `REPLACE_WITH_SPARKLE_PUBLIC_KEY`; refuses a build number that is not higher than the newest one in the published appcast at `SUFeedURL`; `SKIP_APPCAST=1` leaves the feed out; the mode `--update-test <feed URL>`, which builds two consecutive build numbers with that `SUFeedURL` and download prefix and publishes nothing); `scripts/Info.plist` (the real `SUPublicEDKey`); `docs/RELEASING.md` (the Sparkle key in the one-time setup; the step "tag `v<version>`, push the tag, create the GitHub release marked latest and attach the versioned and unversioned zip and disk image and `appcast.xml`").
- **Depends on**: M9-T08, M9-T11. The product owner generates the EdDSA key pair once on the release Mac with `.build/artifacts/sparkle/Sparkle/bin/generate_keys --account cleanerfiles`, which stores the private key in the login keychain and prints the public key, and keeps one offline backup made with `generate_keys -x` (ADR 0019, decision 3).
- **Read first**: ADR 0019; `security.md` sections 4.7, 13 and 14; `testing.md` sections 16 (row "Automatic update") and 18; ADR 0004 (decision 9); the sibling files `scripts/release.sh` and `docs/RELEASING.md` of CleanerBar, as models.
- **Acceptance criteria**:
  - [ ] `SPARKLE_KEY_FILE=<throwaway key> scripts/release.sh --no-notarize`, with the matching public key set temporarily in `scripts/Info.plist` (not committed), writes an `appcast.xml` whose single item has a `sparkle:edSignature` and an enclosure address ending `/v<version>/CleanerFiles-<version>.zip`; with a public key that does not match, the rehearsal reports the missing signature and a full release would stop.
  - [ ] The script never takes the EdDSA key as an argument or an environment variable: the release path names only the keychain account, and no log line or file written by the script contains the planted throwaway key (checked with `grep`).
  - [ ] On the product owner's Mac, the full `scripts/release.sh` exits 0: `codesign --verify --strict` passes for `Autoupdate`, `Updater.app`, `Sparkle.framework` and the app; notarisation accepts the app and the disk image; `sign_update --verify` accepts the zip's signature; the appcast carries a feed signature, the bundle identifier `org.crusell.cleanerfiles`, a `sparkle:version` equal to the build's `CFBundleVersion` and a minimum system version of 27.0; no delta file is produced (shown by the script's output and the contents of `build/release/`).
  - [ ] Running the script for a build number that is not higher than the newest one in the published appcast fails before anything is signed; when no appcast is published yet the check is skipped with a message.
  - [ ] `grep -rn 'cleanerfiles\b.*ed\|SPARKLE\|generate_appcast' .github/workflows` finds nothing: no workflow touches the update key.
  - [ ] After the first real release: `curl -sIL https://github.com/crusell/cleanerfiles/releases/latest/download/appcast.xml` ends in status 200, and the body equals `build/release/appcast.xml`.
  - [ ] Manual checklist item "Automatic update" of `testing.md` section 16 passes with the two builds of the test mode, including the wait during a transfer and the three refusals (changed appcast, changed zip archive, lower version).
- **Decided by the product owner (2027-01-01)**: the first releases are a beta for a while. The app, its Help and the release notes say so. Before the first release, settle how the version number shows it.
- **Out of scope**: A release workflow in CI, or the EdDSA key anywhere but the login keychain and its offline backup; delta updates, beta channels and phased roll-outs (deferred, ADR 0019); release notes beyond a plain list embedded in the appcast.

#### M9-T13: Send Feedback, with an optional picture of the app

- **Goal**: Help › Send Feedback… turns what the user writes, and a picture of CleanerFiles if they want one, into a GitHub issue, or into an email for what should not be public.
- **Modules and files**: `Sources/AppCore/Feedback/` (what is sent, the address of the new issue, its length limit); `Sources/AppUI/` (the sheet, the picture with areas that the user blacks out, the menu command); Help, `README.md`, `ui.md` sections 3.1 and 9.11, `security.md` section 11; `Tests/AppCoreTests/`, `Tests/AppUITests/`.
- **Depends on**: M9-T04.
- **Read first**: `security.md` sections 11.2 and 11.4; `ui.md` section 9.11.
- **Acceptance criteria**:
  - [ ] A test shows that Create GitHub Issue opens `https://github.com/crusell/cleanerfiles/issues/new` in the browser with the title and the text filled in, correctly escaped, and that a text too long for an address is copied instead of being cut without a word. The user sends the issue there with an account of their own: the app holds no GitHub token, and sends nothing by itself.
  - [ ] Send by Email Instead opens a new message to `cleanerfiles-support@crusell.net` in the user's mail app, with the same title and text and the picture attached if the user has included it. The user sends it. Without a mail app that is set up, the sheet shows the address to copy.
  - [ ] The sheet says, before the button, that the issue and the picture are public. It shows everything that is passed on: the text, the versions of the app and of macOS, and the picture. No server name, path, user name or log line is added by itself.
  - [ ] The picture is off by default, has only the windows of CleanerFiles, is taken before the sheet opens, and asks for no Screen Recording permission. A sheet that asks for a password is never in it. Areas that the user blacks out are gone from the pixels, which a test reads back.
  - [ ] GitHub takes no picture through an address: the picture is put on the clipboard, only after the user has chosen to include it, and the sheet says to paste it into the issue.
  - [ ] Manual check: an issue with a picture is made from the release build, and glass, sidebar and both panes look right in the picture.
- **Decided by the product owner (2027-01-02)**: the function is wanted for the beta, with a picture of the app only, and makes a GitHub issue. The public address for email is `cleanerfiles-support@crusell.net`.
- **Out of scope**: A server of our own that takes feedback; crash reports that are sent automatically; pictures of other apps or of the whole screen.

## 5. Deferred (not in v1)

Nothing in this section is built by any task. An implementer who finds that a task seems to need one of these items stops and reports it (section 1.1, step 6). Each group names the document that makes the decision.

**Product and distribution** (`architecture.md` sections 1 and 11; ADR 0004; ADR 0015)

- Mounting remote locations in Finder (FSKit or File Provider), Finder badges and sync status icons.
- A launch agent that keeps transfers running after the app quits; transfers that outlive the app.
- Licensing, trial and purchase UI. The `AppCore.Entitlements` seam exists with one always-allowed implementation.
- A Mac App Store build, the App Sandbox for the main app, and an Intel build.
- For the updater (ADR 0019): delta updates, beta channels, phased roll-outs and a custom update interface. Automatic updates themselves are in v1 (`M9-T11`, `M9-T12`).
- Additional languages. v1 ships British English only.
- More backends: Google Drive, Azure Blob, Backblaze B2 native API. B2 is reachable through its S3-compatible endpoint.

**SSH, SFTP and SCP** (`protocols.md` sections 3.8, 4.8 and 5.7; `security.md` section 8)

- PuTTY PPK keys.
- A library SSH implementation (libssh or libssh2). It is the documented fallback only if spike S1 or S2 fails (ADR 0005).
- SOCKS5 and HTTP CONNECT proxy fields, port forwarding, agent forwarding controls, and cipher or key-exchange choices in the editor (users set these in `~/.ssh/config`).
- SFTP versions 4 to 6, hard-link creation, checksums over SFTP, owner-name resolution.
- For legacy SCP: resume, servers without a POSIX `sh`, a `cat` fallback for servers without `scp`, server-side copy.

**FTP and FTPS** (`protocols.md` section 6.10)

- FXP (server-to-server transfers), ASCII mode, `CCC` and `PROT C`, client certificates, `ACCT`, proxies, an external address for active mode.
- Listing parsers for VMS, MVS, OS/400, OS/2 and NetWare.

**S3** (`protocols.md` section 7.8; `security.md` section 18, question 8)

- Reading `~/.aws` profiles, SSO and IAM Identity Center.
- Presigned URLs, bucket creation and deletion, versioning, storage classes, ACL and policy editing, server-side encryption settings, object metadata editing, checksums, objects larger than 625 GiB.

**WebDAV** (`protocols.md` section 8.8)

- `LOCK` and `UNLOCK`, `PROPPATCH`, upload resume on any profile, ownCloud chunking and TUS, Kerberos, client certificates, `Depth: infinity`.

**HTTP proxies** (`protocols.md` section 2.5)

- A per-connection proxy for S3 and WebDAV, proxy authentication settings and any proxy field in the editor: v1 follows the system proxy settings for S3 and WebDAV; FTP uses no proxy; SSH uses only what `~/.ssh/config` and the jump host field provide.

**Archives** (`architecture.md` section 1; `protocols.md` section 9.5; `ui.md` section 14, D6)

- Creating archives in any format (including zip), writing into archives, nested archives, other formats, encrypted 7z, encrypted RAR.
- Running the archive parser in a sandboxed helper (`security.md` section 18, question 6).

**Transfers and sync** (`transfers.md` section 22)

- Scheduled, continuous or background sync; sync that remembers earlier runs.
- Delta transfer, compression in transit, splitting one file over several connections, bandwidth schedules.
- Pausing single items, reordering items inside a job.
- Undo for copies, permanent deletes, sync runs and anything with a remote end.
- Conditional writes and locks for remote editing; text diff for conflicts.
- AppleDouble encoding of extended attributes for remote destinations.
- Privileged (root) local operations.

**Local files** (`local-files.md` sections 8 and 14)

- Operations that need administrator rights; editing ACLs, owner or group; applying permissions to enclosed items.
- Content search, "This Mac" scope, attribute searches, saved searches; recursive search on remote servers.
- Emptying or browsing the Trash, secure erase, force eject, mounting disk images from the app, NFS and AFP shares, finding servers with Bonjour, Time Machine and snapshot browsing, localised folder names, automatic folder sizes in the list.

**User interface** (`ui.md` section 16 and section 13, questions 4, 5 and 9)

- Remote thumbnails (type icons are shown; Quick Look fetches on demand).
- A local shell in the terminal; showing transfers and terminal side by side.
- Tree expansion in list view, Group By, a Commander cursor-and-marks selection mode.
- Native window tabs, reopening a closed tab, pasting remote files into Finder, dropping promised files on the sidebar.
- An upload interface inside the Share extension; sharing items that are not files.

**Security options** (`security.md` section 18)

- A Touch ID gate before stored secrets are used; import from ForkLift, Transmit or FileZilla; a custom `UserKnownHostsFile` from the user's SSH configuration as a third trust source. All three were decided as "not in v1" on 2026-12-28 (section 6, Q7).

**iCloud sync** (`security.md` section 12.1)

- Syncing favourite folders on local volumes, sync presets between two local folders, settings, shortcuts and known hosts.
- Merging two edits of one record field by field (v1 keeps the later record as a whole), and sharing connections with other people.

## 6. Questions for the product owner: decided and still open

The product owner answered these questions on 2026-12-28. Q12 was added after spike S3, Q13 to Q15 at the product owner's request. All are decided. Q3, Q4 and Q9 were revised later the same day, when the product owner chose to follow the sibling apps CleanerBar and CleanerSnapTool. The question numbers are kept because tasks and other documents cite them.

### 6.1 Decided

| # | Question | Decision | Date | Where it is recorded; tasks it affects |
|---|---|---|---|---|
| Q1 | Base language: British or US English? | British English (`en-GB`). | 2026-12-28 | `architecture.md` section 1; `ui.md` sections 11.2 and 13 (question 12). `M1-T01` (default localisation), `M9-T03`. |
| Q2 | Automatic updates in v1? | Yes: Sparkle 2 with EdDSA-signed updates. | 2026-12-28 | ADR 0019; `security.md` sections 4.7, 12, 14 and 18 (item 1); `ui.md` sections 9.9 and 9.10. New tasks `M9-T11` and `M9-T12`; `M9-T08` and `M9-T10` refer to them. The appcast host is not chosen yet (ADR 0019, "Open items"); that does not block any task. |
| Q3 | Should CI be set up, and on GitHub Actions? | Yes, GitHub Actions, for tests only. `ci.yml` is added first, in the siblings' one-job shape (`M1-T02`), and extended by `M9-T09`; `nightly.yml` and `cloud-weekly.yml` follow when it is green. There is no release workflow. (The first answer of the day was "GitHub Actions for tests and for releases"; the release half was reversed, see Q9.) | 2026-12-28 | `testing.md` sections 2 and 19; ADR 0014. `M1-T02`, `M9-T09`. |
| Q4 | App name, bundle identifier, team ID, CloudKit container identifier and app group identifier. | Name `CleanerFiles`; bundle identifier `org.crusell.cleanerfiles` (deliberately not the siblings' `org.cleaner<thing>.Cleaner<Thing>` pattern); team `W6GD3S4634`; container `iCloud.org.crusell.cleanerfiles`; app group `group.org.crusell.cleanerfiles` (spike S7 settles whether the team-prefixed form is needed); URL scheme `cleanerfiles`; engine `org.crusell.cleanerfiles.Engine`; public repository `crusell/cleanerfiles`, MIT licence. Build setup like the siblings: SwiftPM and `scripts/bundle.sh`, an Xcode project only for the extensions. (The first answer of the day kept placeholders.) | 2026-12-28 | `architecture.md` sections 1.1 and 3; ADR 0004 (decision 8); ADR 0016 (decision 4); ADR 0015 (decision 6). `M0-S6`, `M0-S7`, `M1-T01`, `M1-T02`, `M8-T04`, `M8-T08`, `M9-T08` are unblocked. |
| Q5 | The sixteen design decisions in `ui.md` section 13. | All sixteen accepted as written. | 2026-12-28 | `ui.md` section 13. No task changes. |
| Q6 | Is the app icon commissioned? | No. The app uses a placeholder icon for now, and there is no icon design task. | 2026-12-28 | `ui.md` section 13 (question 16). `M9-T10` checks the placeholder icon. |
| Q7 | The security open items in `security.md` section 18, items 2 to 11. | Each follows its own recommendation: items 4, 6, 8 and 11 are not in v1; item 3 stays as designed; item 9 stays as designed in `security.md` section 12.1; items 2, 5, 7 and 10 are carried out or recorded during `M9-T07`. | 2026-12-28 | `security.md` section 18. `M8-T03`, `M9-T07`. |
| Q8 | Who provides the test accounts and hardware? | The product owner provides all of them: a second Mac on the same Apple Account; an AWS test bucket (one bucket with a 1-day lifecycle rule); a Cloudflare R2 account, a Backblaze B2 account or both; a FIDO key; 1Password and Secretive. The product owner's development Mac is the reference Mac for the performance baselines. | 2026-12-28 | `testing.md` sections 14 and 16. Second Mac: `M0-S6`, milestone 8, `M9-T10`. AWS bucket: `M0-S10`, `M6-T07`, `M9-T09`, `M9-T10`. R2 and B2: `M0-S10`, `M9-T10`. FIDO key: `M0-S1`, `M9-T10`. 1Password and Secretive: `M0-S2`, `M9-T10`. Reference Mac: `M1-T19`, `M9-T05`. |
| Q9 | Where do the Developer ID certificate and the notarisation credentials live, and who runs the release? | In the product owner's login keychain, together with the EdDSA private key for updates (account `cleanerfiles`). The product owner runs `scripts/release.sh` locally and attaches the results to the GitHub release, as for the sibling apps. No signing key is in CI. (The first answer of the day was "only in the CI secret store, releases only by a workflow"; it was reversed.) | 2026-12-28 | `security.md` sections 4.7 and 14; `testing.md` sections 18 and 19; ADR 0004 (decisions 6 and 9); ADR 0019. `M9-T08`, `M9-T12`. |
| Q10 | The "Decisions made while writing" lists in `protocols.md` section 14, `transfers.md` section 24, `local-files.md` section 16, `ui.md` section 17, `security.md` section 19 and `testing.md` section 21. | Approved as written. | 2026-12-28 | Each list carries the approval line. All milestones implement them. |
| Q11 | Three product choices made while filling the gaps of section 9. | (a) "Sync with iCloud" is off by default and is a switch on each connection. (b) Favourite folders on local volumes and sync presets between two local folders do not sync. (c) The Activity log is a separate window. | 2026-12-28 | `security.md` section 12.1; `ui.md` sections 7 and 9.11. `M8-T01`, `M8-T02`, `M8-T04`, `M9-T04`. |
| Q12 | May a second public repository be created for the fork of swift-nio-ssl (Apache-2.0) with our session patch (ADR 0007)? | Yes: `crusell/swift-nio-ssl`. | 2026-12-28 | ADR 0007. `M0-S3`, `M5-T01`. |
| Q13 | Is SMB in v1? | Yes, as a saved connection type that macOS mounts; no SMB code of our own. | 2026-12-28 | ADR 0020; `local-files.md` section 12.1. New tasks `M3-T26` and `M3-T27`. |
| Q14 | Can transfers to many folders be prepared, started together and saved for later? | Yes, in v1. | 2026-12-28 | `transfers.md` section 5.1; DS 12.2. New tasks `M2-T25` and `M2-T26`. |
| Q15 | Can RAR archives, `.r00` volumes, split 7z, ISO and CAB be opened? | Yes, read-only, in v1. Not encrypted RAR or 7z: libarchive cannot read them. | 2026-12-28 | ADR 0010; `protocols.md` sections 9.1 and 9.2. New task `M7-T12`. |
| Q17 | Are iCloud sync and the Finder and Share extensions in the first release? | No, they come in release 2. Saved passwords stay in release 1. "Open in CleanerFiles" in Finder's Services menu (`M2-T29`) stays as well. | 2027-01-02 | Milestone 8; `architecture.md` section 1; ADR 0012; ADR 0015. New task `M8-T10`. |

### 6.2 Still open

None.

## 7. Risk register

Likelihood and impact are High, Medium or Low. "Retired by" names the spike or task after which the risk is known to be gone or the fallback is in place.

| # | Risk | Likelihood | Impact | Retired by | Fallback |
|---|---|---|---|---|---|
| R1 | `/usr/bin/ssh` and `cfm-askpass` do not work from the hardened XPC engine, or prompts cannot be classified reliably. | Medium | High: SFTP, SCP and the terminal all depend on it. | `M0-S1`, then `M3-T05`, `M3-T06` | A library SSH implementation behind `SSHChannelProvider` (ADR 0005); milestone 3 is re-planned. **State:** S1 passed with a development signature; prompts can be classified. Developer ID untested. |
| R2 | The engine cannot reach the user's agent socket (1Password, Secretive, launchd agent) under macOS 27 container protection. | Medium | Medium: agent users must use key files. | `M0-S2`, `M3-T18` | The editor and help explain the required grant and the "agent unreachable" error links to it; if no grant works, third-party agents are documented as unsupported except through a symbolic link on the system socket path. **State:** open; the engine can list the 1Password agent's identities, signing not shown. |
| R3 | FTPS data connections are refused because TLS session reuse cannot be achieved with swift-nio-ssl. | Medium | High for FTPS users: many servers require reuse. | `M0-S3`, `M5-T01`, `M5-T08` | FTPS transfers use libcurl with OpenSSL (ADR 0007); `M5-T01` and `M5-T08` are rewritten. Maintaining the fork is itself a standing cost (R17). **State:** S3 passed on all three servers with a patched copy; the fork exists. |
| R4 | The hand-written SFTP codec is too slow or mis-handles a server's packets. | Low | Medium | `M0-S4`, `M3-T12` to `M3-T17`, `M3-T22` | Tune request size and window, move pipe I/O off actors; several channels per file; as a last resort the libssh fallback of ADR 0005. |
| R5 | TCC attributes the engine's file access unexpectedly, so a Full Disk Access grant to the app does not cover the engine; "Put Back" from the Trash does not work. | Medium | Medium: protected folders fail in copy jobs; onboarding text is wrong. | `M0-S5`, `M2-T07`, `M9-T01` | Onboarding directs the user to a grant that covers the engine, or local mutations move into the app process, which reopens ADR 0001 before `M2-T06`; "Put Back" stays without a guarantee (ADR 0018). **State:** attribution goes to the app; the effect of a grant is open (`M0-S5`, manual steps). |
| R6 | CloudKit, `CKSyncEngine` or synchronizable Keychain items are unavailable to a Developer ID build. | Medium | Medium: iCloud sync is cut or reduced. | `M0-S6`, `M8-T01`, `M8-T03` | The operation-based CloudKit API if only `CKSyncEngine` fails; metadata-only sync with local secrets, or export and import only (`security.md` section 17, S6). Milestone 8 shrinks to T05 to T07. |
| R7 | Finder Sync extensions do not load reliably on macOS 27. | High | Low: one convenience entry point. | `M0-S7`, `M8-T07` | A Services menu item declared by the app (`ui.md` section 15, S7). |
| R8 | The portable modules do not build or test on Linux arm64, or the compose stack is unreliable on the Mac container runtime. | Medium | Medium: integration and fault tiers cannot run where planned. | `M0-S8`, `M3-T01`, `M3-T02` | A failing feature becomes macOS-only behind `#if`; if both building blocks fail the Linux tier is dropped and integration runs on macOS against the native servers, with `testing.md` sections 6 and 18 amended. **State:** S8 passed with changes; the Linux tier stays and some HTTP suites are macOS-only. The modules that were placeholders and a real runner are still untested. |
| R9 | libarchive cannot be built, signed and notarised as a static XCFramework, or large streaming archives index too slowly or use too much memory. | Low | Medium | `M0-S9`, `M7-T01`, `M7-T02` | A SQLite-backed index; a pinned third-party XCFramework if our build fails; encrypted zip documented as unsupported if AES is unavailable (ADR 0010). **State:** build, formats and index confirmed by S9; notarisation open. |
| R10 | S3-compatible providers and WebDAV servers differ from the documented behaviour (addressing, multipart limits, date formats, chunking). | High | Low to Medium per provider | `M0-S10`, `M0-S11`, `M6-T07`, `M6-T11`, `M6-T12`, `M9-T10` (real providers) | Provider presets and quirk profiles absorb differences; spooled uploads if a server refuses streamed bodies with `Content-Length`; Soto by a new ADR if the signer proves a lasting burden. **State:** S10 passed on SeaweedFS and Garage; no real provider was contacted. |
| R11 | SwiftTerm on a pty over the ControlMaster does not behave acceptably (resize, performance, escape handling). | Low | Medium | `M0-S1` (terminal part, recorded in ADR 0011), `M7-T06` | The terminal runs its own `ssh` process with its own authentication through `cfm-askpass`, and ADR 0011 is revised. **State:** pty, resize and end confirmed by S1; SwiftTerm itself not tried. |
| R12 | Legacy SCP shell commands can be injected through hostile file names, or `ls` output cannot be parsed on common systems. | Medium | High if wrong (remote command execution on the user's server) | `M0-S12`, `M7-T08` to `M7-T10` | Narrow the mode to servers whose probe passes, or move legacy SCP out of v1 (`M7-T08` to `M7-T11` move to section 5). **State:** S12 found an injection through fish and closed it with a second quoting rule; no injection since on the tested servers. |
| R13 | XPC throughput or the low-level session API cannot carry 100,000-entry listings and progress events without stalling the main actor. | Low | High: the process model depends on it. | `M0-S13`, `M2-T02`, `M2-T03`, `M9-T05` | A second reverse session through an anonymous endpoint; a lower event rate; `NSXPCConnection` carrying the same messages as encoded data. **State:** retired by S13 for throughput; new limit: up to about 11 s until a young engine is back. |
| R14 | An AppKit table inside the SwiftUI shell cannot meet the listing and scrolling budgets; API or symbol names taken from the design spec do not exist in the macOS 27 SDK. | Medium | High: every pane depends on it. | `M0-S14`, `M1-T13`, `M1-T19` | An AppKit window controller with SwiftUI only inside sidebar, inspector and sheets (`ui.md` section 15, S14; ADR 0003 amended). **State:** S14 missed the 8 ms batch budget, which is relaxed; symbols and API names exist. Window resizing is still too slow. |
| R15 | Data loss through a transfer-engine fault: a partial file published under its final name, a wrong resume offset, a lost journal entry, or a wrong overwrite during sync. | Low | High | `M2-T10`, `M2-T13`, `M2-T14`, `M2-T18`, `M3-T22`, `M3-T25`, `M4-T02` | None is acceptable; the fault and property tests gate each milestone's exit. |
| R16 | A secret reaches a log, an error message, the journal or a diagnostics export. | Low | High | `M1-T03`, `M9-T04`, `M9-T06` | The `Secret` and `LogValue` types make it a compile-time or test-time failure; a finding blocks release. |
| R17 | Third-party dependencies (the swift-nio-ssl fork, SwiftTerm, libarchive and its compression libraries, Sparkle) need security updates, and users must receive them. | Medium | Medium | `M9-T11`, `M9-T12` (the update channel of ADR 0019); `M9-T10` records versions | If the updater cannot ship with the first release, manual releases with plain statements of security fixes. |
| R21 | The update channel itself fails or is abused: Sparkle without its XPC services does not install on macOS 27, Sparkle's helpers fail notarisation, the EdDSA private key is lost or leaked, or Sparkle does not accept the signed feed through the redirect of `releases/latest/download/appcast.xml`. The key, the Developer ID certificate and the notarisation profile are all in one login keychain on one Mac. | Low | High: a broken channel strands users on an old version; an abused one installs hostile code. | `M9-T11`, `M9-T12`, manual checklist item "Automatic update" in `M9-T10` | Keep the XPC services and sign them, as the siblings do; rotate the key as ADR 0019 describes, from the offline backup if the keychain is lost; if the redirect fails, host `appcast.xml` at a fixed address (for example GitHub Pages of the same repository) and change `SUFeedURL` before the first release tag, because the address is built into the app. |
| R22 | The sibling-style build setup does not carry this app: a script-assembled bundle of SwiftPM executables fails to host the XPC service, the helper-based XPC test tier cannot reach the service, compiled String Catalogs or resource bundles are not found, script-embedded extensions do not load, or an embedded provisioning profile is not honoured. | Medium | Medium: the build setup of ADR 0016 changes, not the product. | `M0-S13` (service, helper, resources, XCUITest launch), `M0-S7` (extensions), `M0-S6` (provisioning profile), then `M1-T02`, `M8-T04`, `M8-T08` | The probe becomes a mode of the app executable; the engine or the extensions get a minimal Xcode host target; in the worst case ADR 0016 returns to a thin Xcode project for the bundle targets and `M1-T02` is rewritten. **State:** service, resources and Sparkle confirmed by S13; the probe had to move to `Contents/MacOS/`; XCUITest launch, extensions and profile open. |
| R23 | A release depends on one Mac and one person: the login keychain with the three keys is lost, or the Mac is unavailable when a security fix must ship. | Low | Medium: updates are delayed; with a lost EdDSA key by up to 20 days (ADR 0019). | `M9-T08`, `M9-T12` (`docs/RELEASING.md` with the one-time setup; the offline key backup) | Re-create the certificate and the notarisation profile on another Mac from the Apple developer account; restore the EdDSA key from the backup, or rotate it. |
| R24 | Mounting through NetFS behaves differently from its header: the sign-in window is lost behind the app, macOS asks at every mount, or the Local Network permission blocks it. | Medium | Low: SMB is awkward, nothing else is affected. | `M3-T26` | Our own password sheet and Keychain item, passed to NetFS (ADR 0020). |
| R25 | A resume publishes a file with a gap: the engine process ended between a refused or unanswered SFTP `WRITE` and the retry, so the record of damaged partial files is gone. | Low | High: a corrupt file that a size check does not find. | `M2-T18`, `M3-T22` | Built in `M2-T18`: after an unclean end, a remote temporary file that was being written is marked in the journal and never continued. If the Mac has restarted since, or its boot time is not known, every unfinished item is marked. An upload whose offset the server states is still trusted. Since `M3-T22` the sink reports a known gap, so the mark outlives an orderly quit too. Open: a quit while replies are missing (issue 29). |
| R18 | The other design documents are still being edited while tasks are implemented, so a "Read first" reference no longer says what the task assumed. | Medium | Low | Each task's first step (section 1.1) | The implementer follows `architecture.md`, then the owning document, and records the mismatch in section 9. |
| R19 | Fault-tier tests are flaky (toxiproxy timing, FTP passive ports shared between suites). | Medium | Low: slows work, hides real failures. | `M3-T02`, `M3-T22`, `M5-T12` | The flakiness policy of `testing.md` section 17: serialised suites, one rerun, flaky tests reported and fixed within the milestone. |
| R20 | Small facts that the documents mark as unverified and that are too small for a spike turn out to be wrong: (a) the argument order of the SFTP symbolic-link request on servers other than OpenSSH (the OpenSSH order agrees with the capture of spike S4) (`protocols.md` section 4.3); (b) that `swift test --no-parallel` serialises Swift Testing suites (`testing.md` section 8.1); (c) that XCUITest drives the AppKit panes of the script-built app reliably enough for the ten smoke tests on the hosted `xcode-27` image, and that drag and drop, context menus and extensions cannot be automated (`testing.md` section 13). | Medium | Low: each has a stated fallback and is found by the first task that relies on it. | (a) `M3-T17`, conformance check C42 on every SFTP server; (b) `M3-T02`; (c) `M8-T09` | (a) Closed by `M3-T17`: OpenSSH takes the target first, SFTPGo refuses the request. (b) Nest all `Fault_` suites under one `.serialized` parent and correct `testing.md` section 8.1. (c) A smoke test that cannot be made stable keeps the `Unit_App_` suite and the manual step it had before milestone 8, and `testing.md` section 13 is corrected. |

## 8. Traceability

Every v1 backend and feature of `architecture.md` section 1, and the supporting capabilities the other documents require, with the tasks that build and verify them.

| Feature or backend | Built by | Conformance, fault and other verification |
|---|---|---|
| Local file system | `M1-T08`, `M1-T09`, `M2-T06`, `M2-T07` | `M2-T08` (conformance and edge cases), `M1-T19` (listing benchmark) |
| SFTP | `M3-T03` to `M3-T07`, `M3-T12` to `M3-T16` | `M3-T17` (conformance), `M3-T18` (authentication matrix), `M3-T22` (fault) |
| SCP (legacy mode) | `M7-T08`, `M7-T09`, `M7-T10` | `M7-T10` (conformance, shell injection), `M7-T11` (fault) |
| FTP | `M5-T03` to `M5-T06`, `M5-T09`, `M5-T13` | `M5-T11` (conformance, dialects), `M5-T12` (fault) |
| FTPS explicit and implicit | `M5-T01`, `M5-T04`, `M5-T08`, `M5-T10` | `M5-T08` (session reuse), `M5-T11`, `M5-T12` |
| S3 and compatibles | `M6-T01`, `M6-T03` to `M6-T06`, `M6-T14` | `M6-T07` (conformance, real AWS), `M6-T08` (fault) |
| WebDAV | `M6-T01`, `M6-T09`, `M6-T10`, `M6-T11`, `M6-T14` | `M6-T12` (conformance), `M6-T13` (fault) |
| SMB (mounted by macOS) | `M3-T26`, `M3-T27` | `M3-T26` (`Integration_Local_SMBMount`), `M9-T10` (manual checklist item "SMB share") |
| Archives (read-only) and archive browsing | `M7-T01`, `M7-T02`, `M7-T03`, `M7-T05`, `M7-T12` | `M7-T04` (conformance, hostile archives), `M7-T11` (damaged archives), `M7-T12` |
| Dual-pane browsing, tabs, navigation, sidebar, window restoration | `M1-T10` to `M1-T18`, `M4-T08`, `M4-T09` | `M1-T16`, `M1-T19` (unit suites and manual journey steps), `M8-T09` (smoke tests 1, 2 and 8), `M9-T02` |
| Engine process and XPC protocol | `M2-T01` to `M2-T05` | `M0-S13`, `M2-T02` to `M2-T05` (`XPC_` suites through `EngineProbe`), `M3-T20` (journey 10), `M8-T09` (smoke test 10) |
| Prepared transfers and saved transfer lists | `M2-T25`, `M2-T26` | The same tasks |
| Transfer queue | `M2-T09` to `M2-T20`, `M3-T21`, `M3-T25` | `M2-T14`, `M2-T18` (resume, recovery), `M3-T22` (fault), `M9-T05` (targets P1 to P11) |
| File operations: copy, move, trash, delete, rename, new folder, new file, attributes, undo | `M2-T06`, `M2-T07`, `M2-T22`, `M2-T24`, `M4-T10` | `M2-T08`, `M2-T22`, `M2-T24` |
| Conflict handling | `M2-T15`, `M2-T21` | `M2-T15` |
| Drag and drop, pasteboard, file promises | `M2-T23`, `M3-T24` | `M2-T23`, `M3-T24`, `M9-T10` (manual checklist) |
| Connection manager, editor, quick connect | `M3-T09`, `M3-T19`, `M3-T20`, `M3-T27`, `M5-T13`, `M6-T14` | `M3-T19`, `M3-T20`, `M3-T27` |
| Connection pool, keep-alive, reconnection | `M3-T10`, `M5-T13` | `M3-T10`, `M3-T22`, `M5-T12`, `M6-T08` |
| Credentials in the Keychain; credential prompts | `M3-T08`, `M3-T11`, `M6-T14`, `M8-T10`, `M8-T03` (release 2) | `M3-T08`, `M3-T11`, `M9-T06` |
| Host-key trust and certificate trust | `M3-T07`, `M3-T11`, `M5-T10` | `M3-T07`, `M3-T22` (F14), `M5-T12` and `M6-T13` (F13) |
| Folder sync | `M4-T01` to `M4-T04` | `M4-T02` (properties), `M4-T03` (integration), `M9-T05` (P12) |
| Remote editing | `M4-T05` | `M4-T05` |
| Batch rename | `M4-T06`, `M4-T07` | `M4-T06` |
| Built-in SSH terminal | `M7-T06`, `M7-T07` | `M7-T06`, `M7-T07` |
| Quick Look | `M1-T19` (local), `M3-T23` (remote) | `M1-T19`, `M3-T23` |
| Inspector, command palette, settings, shortcut presets, search, menus | `M4-T10` to `M4-T16` | The same tasks |
| Finder Sync and Share extensions (release 2) | `M8-T05`, `M8-T06`, `M8-T07`, `M8-T08` | `M0-S7`, `M8-T06`, `M8-T07`, `M8-T08`, `M9-T10` |
| iCloud sync of connections (release 2) | `M8-T01` to `M8-T04` | `M0-S6`, `M8-T02`, `M9-T10` |
| Onboarding and Full Disk Access guide | `M9-T01` | `M0-S5`, `M9-T01` |
| Accessibility and localisation | `M9-T02`, `M9-T03` | The same tasks |
| Logging, redaction, error presentation, diagnostics | `M1-T03`, `M9-T04` | `M9-T06` |
| Test infrastructure | `M1-T05`, `M1-T06`, `M1-T07`, `M3-T01`, `M3-T02`, `M5-T02`, `M5-T07`, `M6-T02`, `M7-T08`, `M8-T09` | `M9-T05`, `M9-T09` |
| Build setup: package, bundle script, entitlements, extensions' project | `M1-T01`, `M1-T02`, `M8-T08` | `M0-S13`, `M1-T02` (`XPC_Engine_BundleLayout`, `scripts/check-entitlements`), `M8-T08` |
| Automatic updates (ADR 0019) | `M9-T11`, `M9-T12` | `M9-T11` (`Unit_App_UpdateInstallGate`), `M9-T12` and `M9-T10` (manual checklist item "Automatic update") |
| Send Feedback | `M9-T13` | `M9-T13` |
| Continuous integration (tests only) and the local release | `M1-T02`, `M9-T09`, `M9-T08`, `M9-T12` | The same tasks |
| Security review and release | `M9-T06`, `M9-T07`, `M9-T08`, `M9-T10`, `M9-T12` | The same tasks |

## 9. Gaps found while slicing

This section records places where the documents were silent or contradicted each other when the roadmap was written. Every gap found so far is resolved in the owning document, as the table states; tasks read that document and no longer need this table. A gap found later is added below the table with the status "open", the document and section that should define the missing piece, the simplest reading the task uses meanwhile, and the task (section 1.1, step 6).

| # | Gap | Status |
|---|---|---|
| 1 | The suite naming scheme had no area for the app-side modules. | Resolved: `testing.md` section 3.2 defines the area `App` and says which modules every area covers. |
| 2 | The engine message table did not name the requests for `makeName`, the known-hosts list and the engine's recent log lines. | Resolved: `architecture.md` section 5 names `makeName(FileSystemID, String)`, `listKnownHosts`, `forgetKnownHost(entry)` and `recentLog(limit)`; `transfers.md` section 23.1, `security.md` sections 6.3 and 11.2 and `ui.md` section 9.11 use those names. |
| 3 | iCloud sync had no record layout, zone design or conflict rule. | Resolved: `security.md` section 12.1 and ADR 0012 (decision 10). `CKSyncEngine` is unverified and was added to spike S6. |
| 4 | `ConnectionSpec` had no field for the editor's "Local Folder", group, favourite star or iCloud switch. | Resolved: `protocols.md` section 2.1 (app-only fields and the mapping from the editor fields of DS 10.2); `ui.md` section 14, D14 and D15, for the two editor fields that are not built. |
| 5 | The Activity log, "Export Diagnostics…" and "Manage Known Hosts…" had no place in the UI. | Resolved: `ui.md` sections 1.2 and 9.11 (Window › Activity, Help › Export Diagnostics…, Settings › Connections › Manage Known Hosts…); `security.md` sections 6.3, 11.2 and 11.4 agree. |
| 6 | The entitlement check, the release script and the string lint had no fixed names. | Resolved: `scripts/check-entitlements` with `scripts/Entitlements/allowlist.json`, `scripts/release.sh` and `scripts/lint-strings`, listed in `testing.md` section 18 and used in `security.md` sections 13 and 14 and root `CLAUDE.md`. |
| 7 | `local-files.md` printed section 17 before section 16; `testing.md` section 13 caps the UI smoke tier at ten tests, so later UI features have no automated UI test. | Resolved: the sections of `local-files.md` print in numeric order with unchanged numbers; `testing.md` section 13 states that later UI features are verified by a `Unit_App_` suite of the `AppCore` model plus a precisely described manual step, and every UI task of milestones 4 to 9 has both. |
| 8 | `M6-T01` and `M6-T14` planned a per-connection proxy override for S3 and WebDAV, which `architecture.md` section 3 and `protocols.md` section 2.5 rule out for v1. | Resolved in this roadmap: both tasks and section 5 now follow `architecture.md`. |
| 9 | The documents assumed a thin Xcode project for the app (`App/`), Xcode test plans for the XPC and UI smoke tiers, a release workflow in CI and placeholder identifiers; the sibling apps use none of these. | Resolved on 2026-12-28 by the product owner's decisions: `architecture.md` sections 1.1 and 3, ADR 0016 (decision 4), ADR 0004 (decisions 6, 8, 9), ADR 0019 and `testing.md` sections 12, 13, 18 and 19 were revised; in this roadmap `M1-T01`, `M1-T02`, `M9-T08` and `M9-T12` were rewritten under their old numbers, `M8-T08` and `M8-T09` were added, and every criterion that named a smoke test before milestone 8 now names a unit suite and a manual step. |
| 10 | A UI smoke tier cannot exist before the only Xcode project does, so milestones 1 to 7 have no automated end-to-end UI check. | Accepted: `testing.md` section 13 and the "Journey n" notation at the top of this file; `M8-T09` automates all ten journeys; risk R22 covers the build setup. |
| 11 | Resizing a window with 100,000 rows loaded blocks the main thread for 115 to 134 ms (S14), above the limit of 100 ms in `testing.md` section 14. | Resolved: the real view takes 4.5 ms (median) and at most 38 ms per resize step (`M1-T13`, 50 steps, window outside the screen). The limit stays. A live resize of a visible window has not been measured. |
| 12 | An ad hoc release bundle cannot talk to its engine, so a rehearsal without a certificate cannot exercise it (`security.md` section 13.1). | Accepted: engine tests use the ad hoc debug bundle, and engine measurements a bundle with a real identity. |
| 13 | The state diagrams of `transfers.md` sections 2.4 and 2.5 lack transitions that other sections need. Jobs: `queued > paused` and `waitingForConnection > paused` (section 5, Pause All; section 14.3 step 2), `running > queued` and `waitingForConnection > queued` (section 14.3 step 2). Items: `pending > failed` (section 3 step 9, a directory that cannot be listed; section 20, an item blocked by an earlier failure); `needsDecision`, `awaitingChildren`, `verifying`, `paused`, `waitingForConnection` and `retryWait > cancelled` (section 5, Cancel job); `running > pending` and `verifying > pending` (section 14.3 step 1). To be decided: `waitingForConnection > retryWait` and `pending > waitingForConnection` (section 8), `verifying > paused` (section 5), and `running > needsDecision` for `partialExists` and `remoteChanged` (sections 7.2 and 19), unless those checks run while the item is still `pending`. | Partly closed: `M2-T12` added `queued > paused`, `waitingForConnection > paused`, `running > pending` and the six `> cancelled` arrows to the diagrams, the model and its tests; `pending > failed` was there already. `M2-T18` settled `running > queued`, `waitingForConnection > queued` and `verifying > pending`: recovery rewrites the stored rows, and they are no live transitions. Open: those listed as to be decided. |
| 14 | `URLSession` decompresses files sent with `Content-Encoding: gzip` and fails ranged reads of them (S10). For S3 the fallback reads from 0 and discards the bytes before the offset, which for a large offset can outlast the stall watchdog of 120 s (`transfers.md` section 8). WebDAV has no way to prevent the decoding. | Open: until then S3 follows `protocols.md` section 7.3. `M6-T05` found that the watchdog does run during `openRead`, which reads and discards the bytes before the offset: a fallback that needs more than 120 s for them ends as `timedOut`, and each retry ends the same way. It concerns only a resumed download of such an object, on a server that ignores the parameter for ranges. `M6-T10` measured WebDAV with Apache 2.4.72 on macOS and Linux: with `Accept-Encoding: identity` nothing is compressed on the way (`mod_deflate`), and whole and ranged reads are exact. A file stored with a coding (`AddEncoding`) keeps its header: read whole, 51,844 bytes came as the 448,890 decoded ones, and a range from byte 5 failed; only macOS left a file of type `application/x-tar` alone. The choice for WebDAV: `identity` on every request, and a response with a content coding is refused with a clear error. `M6-T07` checks AWS. If the fallback is not good enough, downloads need an HTTP client that does not decode, which changes the `HTTPTransport` row in `architecture.md` section 3 and ADRs 0008 and 0009. |
| 15 | The ControlMaster carries an `sftp` or `cat` channel instead of `-N` (S8). A server without SFTP, or one that refuses `cat`, ends that channel and with it the master. `protocols.md` section 4.2 then starts a second master, which means a second login, and a second one-time code where the server asks for one. A server with `MaxSessions 1` has no session left for the engine. | Settled in `M7-T10`. Measured on `sshd-nosftp` and `dropbear`: the server refuses the master's `sftp` channel and the master ends (status 255 with `subsystem request failed on channel 1` from OpenSSH, 127 with `sftp-server: not found` from Dropbear); the master with `cat` stays, and an sftp channel on it ends before `VERSION`. The refusal can come after the login has ended, because `ssh` creates the control socket before it asks for the channel: nearby, `connect` fails; with a round trip of 200 ms it succeeds and the master ends afterwards, so the engine opens the first session during `connect` (`Fault_SCP_Fallback`). Decision: accept the second login on the first fallback, remember the fallback per connection for the life of the engine (forgotten when the login settings change), and tell the user to switch the connection to SCP, whose master carries `cat` from the start and logs in once (Help page 56). The second login cannot be avoided without knowing in advance that a server has no SFTP; `-N`, `ControlPersist` and always starting with `cat` are rejected. `Integration_SCP_Fallback` counts two password questions for the first connection and one for the next. What a server with `MaxSessions 1` shows is in `protocols.md` section 5.2. |
| 16 | Name order is the English one in every system language (`M1-T11`): Swedish and Danish letters sort with a and o instead of after z, and typographic punctuation, þ and other scripts come after z by their UTF-8 bytes, unlike in Finder. `localizedStandardCompare` alone is too slow (about 1.1 s for 100,000 names), and mixing it with precomputed keys does not give a consistent order. | Open: the product owner accepts this or asks for keys per language. |
| 17 | Changes are refused in a folder that was entered through a symbolic link (`M2-T06`, ADR 0018): a provider's link in the home folder such as `~/Dropbox`, or `/Volumes/<startup disk>`. | Open: the product owner decides. Recommended: the folder that the user opens is resolved once, and the strict rule applies below it. |
| 18 | On a Swedish keyboard, Back, Forward and Show Terminal have no key of their own. In the real menu bar AppKit moves them to ⌘Ö, ⌘Ä and ⌃< and shows them there (`M1-T16`; `ui.md` section 3.2). | Open: checked with synthetic events only. The product owner presses them once and decides whether the defaults change. |
| 19 | Select All on 100,000 rows takes 65 ms (median) and up to 130 ms, above the budget of 50 ms in `ui.md` section 2.7 (`M1-T13`). Building the set of names alone costs about 30 ms. | Open: the product owner accepts a higher budget, or the selection gets another representation. |
| 20 | The Kind column shows the type description of the system as it is, in lower case ("folder", "text"), unlike Finder (`M1-T13`). | Open: product owner. |
| 21 | No task supplies the data of the Tags column, or remembers columns per location type and offers columns for backend extras (`ui.md` section 2.4). | Open: assign them when `M4` is planned in detail. |
| 22 | `M3-T12` asks for packets captured from `sshd-main`; the fixtures were captured in spike S4 from OpenSSH 10.0p2 (Debian 13) and SFTPGo 2.7.6. | Open: `testing.md` section 5. Capture again from `sshd-main` only if its packets differ. |
| 23 | `LocalFS.stat` returns the spelling that it was asked for, not the stored one, so after Replace on a volume that ignores case the old spelling stays (`transfers.md` section 9.5), and the conflict sheet would show the wrong one. | Closed in `M2-T28`: `stat` returns the stored letter case. |
| 24 | After an interruption, a moved symbolic link asks about its own copy, or with keep both makes a second one (`M2-T18`). Where a rename is a copy and a delete (S3), one that ended between the two does the same. Nothing proves whose it is, so both sides stay. | Settled for `finish` and for a copy by the server: the content proves the object. Open: the two cases on the left. |
| 25 | A journal row that only `restore()` finds unreadable makes the queue unavailable at every start; the file is not set aside. If a damaged journal was set aside but no new one could be made, a later start does not report the old path (`M2-T18`). | Closed in `M2-T19`: the file is set aside, and its path is sent before the new journal is opened. Left: an unreadable row of an ended job that `restore()` does not read makes `listJobs` fail as a whole; since `M2-T20` the app shows a banner with Try Again, but the list stays hidden until a listing skips the row (no task yet); an unreadable `pending_dirs` row, which only the lister reads, still halts the queue at every start (no task yet). |
| 26 | After an orderly quit, partial files on this Mac are trusted, also if the power fails shortly afterwards, before their data has reached the disk (`transfers.md` section 7.2, check 4). Since `M2-T19` the engine marks such a quit. An ordinary local copy is not affected: the file system makes it, and it starts from zero. A local copy with the policy or answer `resume` is: it is streamed to the end of the file with its final name (section 9.1), and the next engine goes on there. | Closed in `M2-T21`: `abort` of a local sink that has tried to write syncs the file (`F_FULLFSYNC`, else `fsync`) before it closes it, and sets `leavesGap` if that fails. Downloads use the same sink, so nothing is left for `M3-T21`. |
| 27 | If somebody else takes the destination of a cancelled item before its clean-up has run, its `.cfmmark` folder can stay, because the clean-up becomes void as a whole (`M2-T18`). | Open: a clean-up of the marker alone. |
| 28 | Uploads of 20,000 files of 4 KiB over SFTP without delay take 2.3 to 3.3 times as long as `put -r` of `/usr/bin/sftp`; target P3 allows 1.2 (`M3-T16`). With 20 ms of added round trip the engine is as fast or faster. | Open: `M9-T05` profiles it, or the product owner accepts another target. |
| 29 | An orderly quit while the replies of an aborted SFTP upload are still on their way: the record of it ends with the engine, and the journal has no mark, so the next engine trusts the length of the partial file (`M3-T22`, `protocols.md` section 4.3). It does harm only if a later `WRITE` was carried out and an earlier one was not. | Open: at an orderly quit the queue marks the items whose upload is still unsettled. After `M4-T03`, which changes the same files. |
