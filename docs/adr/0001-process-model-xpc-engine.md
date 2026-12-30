# 0001: Engine in a bundled XPC service; lifetime tied to the app

## Status

Accepted, 2026-12-28. Amended the same day after spike S13 (passed with changes: decisions 2, 5, 6 and 8 below) and the measured part of spike S5. S5 is open for its manual steps (Full Disk Access with a grant).

## Context

CleanerFiles talks to remote servers over SFTP, legacy SCP, FTP/FTPS, S3 and WebDAV, parses archive files, and runs long transfers. This code handles untrusted input from the network, links a C library (libarchive) and a forked TLS library, and spawns `/usr/bin/ssh` child processes. A crash or hang there must not take down the window the user is working in.

The product owner chose to run the protocol engine in a separate helper process from the first milestone rather than in-process with a seam for later.

Facts checked (see Sources):

- The Swift `XPCSession`/`XPCListener` API (macOS 14+) supports Codable messages and replies. It has completion handlers, no async functions.
- `XPCPeerRequirement.isFromSameTeam` (macOS 26+) lets a listener or session reject peers not signed by our team.
- A bundled XPC service is launched on demand, one instance per client app, and is terminated when the client exits. The next message after an interruption needs a new session, which relaunches it. The system may also stop an idle service; spike S13 saw no idle stop in 11 minutes, with or without an open transaction. Behaviour under memory pressure is **unverified**.
- To outlive the app, a helper must be a launch agent registered with `SMAppService.agent(plistName:)` and reached with `XPCSession(machService:)`.
- `xpcservice.plist` key `JoinExistingSession` defaults to false, which gives the service its own audit session. Agent sockets work with both values (spikes S1 and S13).
- A bundled XPC service inherits the app's environment, `SSH_AUTH_SOCK` included (spikes S1 and S13).
- TCC attributes file access to the responsible process, which for an XPC service is the app that connected. Spike S5 confirmed the attribution on macOS 27.2.1. That the engine shares a Full Disk Access **grant** is inferred, not shown.

## Decision

1. The protocol engine, transfer queue and sync engine run in `CleanerFilesEngine.xpc` (identifier `org.crusell.cleanerfiles.Engine`), an XPC service bundled inside the app at `Contents/XPCServices/`. The service is the SwiftPM executable target `CleanerFilesEngine`, packaged as an XPC service bundle by `scripts/bundle.sh` with `scripts/Engine-Info.plist`; there is no Xcode target for it ([architecture.md](../architecture.md) section 3, [ADR 0016](0016-toolchain-and-dependency-policy.md)).
2. The app and engine communicate with `XPCSession`/`XPCListener` and Codable messages defined in the `EngineProtocol` module. Both sides require `XPCPeerRequirement.isFromSameTeam`; the engine sets it on the listener and on each accepted session, which does not inherit it. An ad hoc debug bundle is built without the requirement, because it refuses ad hoc peers ([security.md](../security.md) section 13.1).
3. The engine owns all network I/O and all mutating file operations, local ones included. Transfer bytes never cross XPC.
4. The app owns UI, Keychain and CloudKit. The engine obtains secrets and trust decisions through engine-initiated requests to the app.
5. The engine's lifetime is tied to the app. The app keeps one `XPCSession` open for as long as it runs and makes a new one only after an interruption. No heartbeat is sent and no transaction is held: no idle stop was seen, and an open transaction only made the engine outlive the app by 4 to 5 s. The engine exits when its last session has been gone for 2 seconds and the transfer queue has nothing to do (the second condition since `M2-T19`), not at once, because launchd holds a relaunch for up to 10 s after an early exit. One owner type in each process cancels every session before releasing it. On quit with active transfers the app asks the user: quit and pause, or quit when transfers finish. Paused jobs resume from the journal at next launch.
6. `JoinExistingSession` stays at its default (false). This record first set it to true, against [security.md](../security.md) section 13; spikes S1 and S13 passed with both values, so the default is kept.
7. The app reads `SSH_AUTH_SOCK` from its own environment and sends it to the engine in the first message (`hello`), together with the cache and support directory paths. The engine does inherit the environment, but does not rely on it, so that a launch-agent host would behave the same.
8. Recovery takes at most 2 s for an engine that ran for at least 10 s, otherwise about 11 s ("Spike result"). If the session is interrupted (engine crash), `EngineClient` marks all connections `disconnected(.engineRestarted)`, makes a new session on the next request, replays `hello` (timeout 15 s, with a waiting state in the UI), and asks the engine to reload the journal. Jobs that were not finished are shown as "Waiting" while the engine is away; the relaunched engine recovers each interrupted item from the journal and the jobs continue automatically once their connection is re-established ([transfers.md](../transfers.md) sections 14.3 and 16, which own the job states).
9. `EngineService` is written so that it does not depend on being hosted by an XPC service bundle: the listener is created by the `main` of the `CleanerFilesEngine` executable target, not inside the module. A later launch-agent host can reuse the module unchanged.

## Alternatives rejected

- **In-process engine with a module boundary.** Simplest, and my original recommendation, but rejected by the product owner: no crash isolation, and moving to a helper later means retrofitting the message layer.
- **Launch agent via `SMAppService` from day one.** Transfers would survive quit, but it adds registration UI, a login-item entry the user must approve, upgrade and uninstall handling for a process that outlives the app, and version skew between a running agent and a newly installed app. Deferred; see roadmap "Deferred".
- **`NSXPCConnection` with `@objc` protocols.** Still supported, but needs Objective-C compatible types and `NSSecureCoding`; Codable messages fit our Swift value types and the Linux-portable `EngineProtocol` module better.
- **One helper per connection.** Stronger isolation between servers, but transfers between two remotes would need bytes to cross processes, and the transfer queue could no longer own both ends.
- **Unix socket or gRPC between app and helper.** Loses launchd lifecycle management and code-signing peer checks for no gain.

## Consequences

Good:

- A backend crash or hang cannot freeze or crash the UI; the engine can be killed and restarted.
- The UI process never parses network input.
- The message contract forces the `FileSystem` abstraction to be serialisable, which also serves future extension processes (Finder integration).

Bad:

- Every engine feature needs a message type, a client wrapper and a test across the process boundary.
- Transfers stop when the app quits. The quit prompt mitigates this; a launch agent would solve it.
- Debugging spans two processes. `CLAUDE.md` documents how to attach to both.
- An engine that ends less than 10 s after its start leaves the app waiting for up to 11 s, because launchd holds the relaunch. No setting for this was found.
- Two behaviours are still unproven: that a Full Disk Access grant covers the engine (S5) and everything under a Developer ID signature.

## Spikes

- **S13**: build a throwaway app plus XPC service. Verify bidirectional requests on one `XPCSession` (engine asks, app replies), measure event throughput (target: 5,000 small Codable events per second without main-thread stalls), kill the service mid-stream and confirm the client sees the interruption and can reconnect, and confirm the idle-stop behaviour with and without an open transaction. Fallback if engine-initiated requests are not possible on one session: the app passes an anonymous `XPCEndpoint` (macOS 15+) for a second, reverse session. Since 2026-12-28 the spike also covers the build setup: the throwaway app is assembled by a script from SwiftPM executables, not by Xcode, and the spike checks that such a bundle launches its XPC service, that the service can be reached from a helper executable in `Contents/Helpers/` (which the XPC test tier needs, [testing.md](../testing.md) section 12), and that resource bundles and compiled String Catalogs are found. All three are **unverified** until the spike has run. Fallbacks: if the helper cannot resolve the service, the probe becomes a debug-only mode of the app's own executable (`CleanerFiles --engine-probe`); if a SwiftPM executable cannot be hosted as an XPC service at all, the engine alone moves into a minimal Xcode project and this record and ADR 0016 are amended.
- **S5**: from the engine, list `~/Library/Mail` and `~/Desktop` with and without Full Disk Access granted to the app; record which process the prompt and the grant are attributed to; test `FileManager.trashItem` from the engine and whether Finder shows "Put Back". Fallback if the engine does not share the app's grants: local mutating operations move to an in-app `LocalFS` executor while remote work stays in the engine (the `TransferEngine` module is process-agnostic, so this is a hosting change).

## Spike result

**S13, 2026-12-28: passed with changes.** macOS 27.2.1, Apple M1, development signature with hardened runtime, app assembled by script from SwiftPM products. Report: `spikes/S13-xpc-session/RESULT.md`.

| Question | Result |
|---|---|
| Engine asks, app replies, on one session | 1,000 requests each way, interleaved and nested, all correct; about 0.11 ms per nested request. The reverse `XPCEndpoint` works too and is not needed. |
| 100,000 entries in batches of 1,000, limit 1 s | 375 to 668 ms with plain Codable. The reply to `list` overtook the last batch in up to 5 of 5 runs, so it now carries the batch count. |
| Events | 20 and 50 jobs at 10 per second for 60 s, and 5,000 per second for 10 s: none lost, order kept, main-thread stalls at most 67 ms. |
| Backpressure | None: 200,000 unpaced events took the engine's memory up to 105 MB. The engine coalesces before sending. |
| Engine killed after at least 10.5 s | 20 of 20 recovered: interruption seen within 33 ms, new session answered in 58 to 223 ms with a cut-down journal of 100,000 items. The real journal still needs its own test (`M2-T18`). |
| Engine ended earlier | After `SIGKILL` or `exit(0)` the relaunch waits until 10 s after the start: ended at 0.3 s, answered after 10.0 s; at 5 s, after 5 s; at 9 s, after 1 s. After `abort()` the first two relaunches took 12 to 59 ms and later ones about 10 s. The request is held, not failed. |
| Interrupted session | Dead for good; a new `XPCSession` is needed. |
| Releasing an active session without `cancel` | Ends the process (trap, exit status 133). |
| Helper executable reaches the service | Not from `Contents/Helpers/` ("No such process"); works from `Contents/MacOS/`. `EngineProbe` moves there, in debug bundles only. |
| `isFromSameTeam` | Team-signed peers accepted; ad hoc peers refused in every combination. |
| Engine exit in the cancellation handler | Immediate, but four sessions opened in a row then took 31.6 s instead of 1.4 s; hence the 2 s grace. |
| Child processes | A child of a killed engine lives on; a ControlMaster started with `-N` had to be stopped with `ssh -O exit` (S1). Since spike S8 the master carries a channel on an engine pipe and normally ends with the engine ([ADR 0005](0005-ssh-system-openssh-own-sftp-codec.md)). |
| `SIGTERM` | Did not stop the engine within 5 s. |
| Bundle | Launches directly and through LaunchServices; resource bundle, String Catalog and Sparkle framework load. |

Seen in `M2-T02`: XPC releases the handler of a session after its cancellation, so a handler may hold its session; launchd kills the engine as soon as its only client quits, so the 2 s exit applies only while the client lives; a session ends only when its outstanding replies have arrived.

Seen in `M2-T03`: a session can be cancelled and released inside its own handler without a trap (20 of 20 runs); `XPCSession` throws `XPCRichError` at once when the service is not found.

Open: Developer ID and notarised launch; launch by XCUITest through the bundle identifier; a client signed by another team; idle stop under memory pressure; whether the listener's requirement alone would do; real `ssh` children; a CI machine.

**S5, 2026-12-28: open for its manual steps.** The engine and its child processes are attributed to the app, so the condition for keeping local changes in the engine holds as far as it could be measured. "Local changes run in the engine" stays the working assumption; moving them into an in-app `LocalFS` executor stays the documented fallback if the grant turns out not to cover the engine. Details in [ADR 0018](0018-local-file-operations.md); the manual steps are in roadmap task `M0-S5`.

## Sources

All checked 2026-12-27; details and further links in [../research/platform.md](../research/platform.md) section 4.

- macOS 27 SDK, `usr/lib/swift/XPC.swiftmodule/arm64e-apple-macos.swiftinterface` (Xcode 27.1): `XPCSession`, `XPCListener`, Codable send/reply, `XPCPeerRequirement`, `XPCEndpoint`, `FileDescriptor` in `XPCDictionary`.
- https://developer.apple.com/documentation/xpc/creating-xpc-services
- https://developer.apple.com/documentation/xpc
- https://developer.apple.com/documentation/servicemanagement/smappservice
- `man xpcservice.plist` on macOS 27.2.1 (`JoinExistingSession`, `ServiceType`).
- https://developer.apple.com/forums/thread/847615 (XPC service lifetime; search snippet only; the parts this record relies on were measured in S13).
