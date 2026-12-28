# 0001: Engine in a bundled XPC service; lifetime tied to the app

## Status

Accepted, 2026-12-28. Pending spikes S5 (TCC attribution for the engine) and S13 (XPCSession bidirectional requests, event throughput, crash recovery).

## Context

CleanerFiles talks to remote servers over SFTP, legacy SCP, FTP/FTPS, S3 and WebDAV, parses archive files, and runs long transfers. This code handles untrusted input from the network, links a C library (libarchive) and a forked TLS library, and spawns `/usr/bin/ssh` child processes. A crash or hang there must not take down the window the user is working in.

The product owner chose to run the protocol engine in a separate helper process from the first milestone rather than in-process with a seam for later.

Facts checked (see Sources):

- The Swift `XPCSession`/`XPCListener` API (macOS 14+) supports Codable messages and replies. It has completion handlers, no async functions.
- `XPCPeerRequirement.isFromSameTeam` (macOS 26+) lets a listener or session reject peers not signed by our team.
- A bundled XPC service is launched on demand, one instance per client app, and is terminated when the client exits. The system may also stop it when idle; the next message relaunches it. This comes from Apple Developer Forums search snippets and is **unverified** against primary documentation.
- To outlive the app, a helper must be a launch agent registered with `SMAppService.agent(plistName:)` and reached with `XPCSession(machService:)`.
- `xpcservice.plist` key `JoinExistingSession` defaults to false, which gives the service its own audit session. Whether that affects access to the user's ssh-agent socket is **unverified**.
- Whether a bundled XPC service inherits the app's environment (notably `SSH_AUTH_SOCK`) is **unverified**.
- TCC attributes file access to the responsible process, which for an XPC service is the app that connected. Whether the engine therefore shares the app's Full Disk Access grant on macOS 27 is **unverified** (spike S5).

## Decision

1. The protocol engine, transfer queue and sync engine run in `CleanerFilesEngine.xpc` (identifier `org.crusell.cleanerfiles.Engine`), an XPC service bundled inside the app at `Contents/XPCServices/`. The service is the SwiftPM executable target `CleanerFilesEngine`, packaged as an XPC service bundle by `scripts/bundle.sh` with `scripts/Engine-Info.plist`; there is no Xcode target for it ([architecture.md](../architecture.md) section 3, [ADR 0016](0016-toolchain-and-dependency-policy.md)).
2. The app and engine communicate with `XPCSession`/`XPCListener` and Codable messages defined in the `EngineProtocol` module. Both sides require `XPCPeerRequirement.isFromSameTeam`.
3. The engine owns all network I/O and all mutating file operations, local ones included. Transfer bytes never cross XPC.
4. The app owns UI, Keychain and CloudKit. The engine obtains secrets and trust decisions through engine-initiated requests to the app.
5. The engine's lifetime is tied to the app. The app keeps the session open for as long as it runs, and holds an XPC transaction (or sends a heartbeat every 10 s) while any connection or job is live so the system does not idle-stop the engine. On quit with active transfers the app asks the user: quit and pause, or quit when transfers finish. Paused jobs resume from the journal at next launch.
6. `JoinExistingSession` is set to true in the service's `Info.plist` so the engine runs in the user's login session.
7. The app reads `SSH_AUTH_SOCK` from its own environment and sends it to the engine in the first message (`hello`), together with the cache and support directory paths. The engine does not rely on its own environment.
8. If the session is interrupted (engine crash), `EngineClient` marks all connections `disconnected(.engineRestarted)`, reconnects on the next request, replays `hello`, and asks the engine to reload the journal. Jobs that were not finished are shown as "Waiting" while the engine is away; the relaunched engine recovers each interrupted item from the journal and the jobs continue automatically once their connection is re-established ([transfers.md](../transfers.md) sections 14.3 and 16, which own the job states).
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
- Several behaviours rest on unverified platform facts (idle stop, TCC attribution, environment), hence spikes S5 and S13 before milestone 2.

## Spikes

- **S13**: build a throwaway app plus XPC service. Verify bidirectional requests on one `XPCSession` (engine asks, app replies), measure event throughput (target: 5,000 small Codable events per second without main-thread stalls), kill the service mid-stream and confirm the client sees the interruption and can reconnect, and confirm the idle-stop behaviour with and without an open transaction. Fallback if engine-initiated requests are not possible on one session: the app passes an anonymous `XPCEndpoint` (macOS 15+) for a second, reverse session. Since 2026-12-28 the spike also covers the build setup: the throwaway app is assembled by a script from SwiftPM executables, not by Xcode, and the spike checks that such a bundle launches its XPC service, that the service can be reached from a helper executable in `Contents/Helpers/` (which the XPC test tier needs, [testing.md](../testing.md) section 12), and that resource bundles and compiled String Catalogs are found. All three are **unverified** until the spike has run. Fallbacks: if the helper cannot resolve the service, the probe becomes a debug-only mode of the app's own executable (`CleanerFiles --engine-probe`); if a SwiftPM executable cannot be hosted as an XPC service at all, the engine alone moves into a minimal Xcode project and this record and ADR 0016 are amended.
- **S5**: from the engine, list `~/Library/Mail` and `~/Desktop` with and without Full Disk Access granted to the app; record which process the prompt and the grant are attributed to; test `FileManager.trashItem` from the engine and whether Finder shows "Put Back". Fallback if the engine does not share the app's grants: local mutating operations move to an in-app `LocalFS` executor while remote work stays in the engine (the `TransferEngine` module is process-agnostic, so this is a hosting change).

## Sources

All checked 2026-12-27; details and further links in [../research/platform.md](../research/platform.md) section 4.

- macOS 27 SDK, `usr/lib/swift/XPC.swiftmodule/arm64e-apple-macos.swiftinterface` (Xcode 27.1): `XPCSession`, `XPCListener`, Codable send/reply, `XPCPeerRequirement`, `XPCEndpoint`, `FileDescriptor` in `XPCDictionary`.
- https://developer.apple.com/documentation/xpc/creating-xpc-services
- https://developer.apple.com/documentation/xpc
- https://developer.apple.com/documentation/servicemanagement/smappservice
- `man xpcservice.plist` on macOS 27.2.1 (`JoinExistingSession`, `ServiceType`).
- https://developer.apple.com/forums/thread/847615 (XPC service lifetime; search snippet only, **unverified**).
