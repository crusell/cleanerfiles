# 0015: Finder mounting deferred; scope of Finder Sync and Share extensions

## Status

Accepted, 2026-12-28. The Finder Sync part is pending spike S7 (Finder Sync reliability on macOS 27 and the extension sandbox requirement).

Amended 2027-01-02 (product owner): both extensions, and the URL scheme that serves them, come in release 2. Their scope does not change. Release 1 offers "Open in CleanerFiles" as a Finder service of the main app (roadmap task `M2-T29`).

## Context

Two related questions needed an answer for v1.

**Should remote connections appear as volumes in Finder?** Competing products offer it, and macOS has two supported routes. The facts, with their evidence level from [research/platform.md](../research/platform.md) section 5:

- FSKit lets an app extension implement a file system in user space. The macOS 27 SDK states that the current version supports only `FSUnaryFileSystem` (a file system with one resource and one volume); `FSFileSystem` is marked unavailable. (Read from the SDK.)
- FSKit gained URL resources in macOS 26 (`FSGenericURLResource`, `FSPathURLResource`), whose documentation gives "some sort of network address for a remote file system" as the example. (Apple documentation.)
- FSKit version 3 in macOS 27 adds a family of volume handler protocols and `FSVolumeDataCacheHandler` with kernel cache-coherency modes, including an action for an item deleted by another client. These are clearly aimed at network and shared file systems. (Read from the SDK.)
- An Apple engineer is reported to have written that FSKit "isn't currently at a place where it can properly support a network file system", and developers report gaps on macOS 27 (byte-range locks and ACL operations not reaching the module, no server-side copy). These come from search snippets of forum threads that could not be opened; the author and date are **unverified**.
- File Provider (`NSFileProviderReplicatedExtension`) is the supported way to put a location in Finder's sidebar today. It is a sync model: the system keeps a local replica and asks the extension to reconcile it. The extension must be sandboxed. (SDK and forum reports.)

**What should the Finder Sync and Share extensions do?** Both are in the v1 feature list (architecture.md section 1). The facts, from research/platform.md section 6:

- `FIFinderSync` carries no deprecation attributes in the macOS 27 SDK, but Apple's documentation scopes it to synchronising a local folder with a remote source. (SDK and Apple documentation.)
- Finder Sync extensions are reported failing to load on macOS 26.1 to 26.3. Status on macOS 27 is **unverified**.
- All macOS app extensions are reported to need the App Sandbox even when the host app is not sandboxed. This comes from forum threads; no Apple documentation page stating it was found. **Unverified.**
- A context-menu item for arbitrary folders requires registering `/` or volumes as monitored directories. Common practice; **unverified** as endorsed by Apple.
- App groups are available to Developer ID apps. (Apple documentation.)

The main app is not sandboxed and the protocol engine is an XPC service bundled inside it ([ADR 0001](0001-process-model-xpc-engine.md)). The app is the only process allowed to touch the Keychain.

## Decision

1. **No Finder mounting in v1.** Neither an FSKit module nor a File Provider extension is built.
2. **The seam is kept.** Everything a mounting extension would need already sits behind interfaces with no UI dependency: the `FileSystem` protocol in `VFS`, the backends, and `EngineService`, which does not depend on being hosted as a bundled XPC service (architecture.md section 11). A later extension would talk to an engine hosted as a launch agent with a Mach service; that hosting change is the same one already foreseen for transfers that outlive the app. No v1 code may make `VFS`, a backend, `TransferEngine` or `EngineService` depend on AppKit, SwiftUI or the app process.
3. **Extension scope in v1 is deliberately small.**
   - Share extension "Send to CleanerFiles": accepts file URLs, hands them to the app, and ends. The app shows the items as the source of a copy to a favourite the user picks.
   - Finder Sync extension "Open in CleanerFiles": one toolbar item and one context-menu item that open the folder in the app. No badges, no upload item, no sync semantics.
4. **Extensions are sandboxed and isolated.** They communicate with the app only through the `cleanerfiles` URL scheme and a file in the app group container `group.org.crusell.cleanerfiles`. They never connect to the engine, never read the Keychain or the connection store, and contain no backend code. Their bundle identifiers are `org.crusell.cleanerfiles.ShareExtension` and `org.crusell.cleanerfiles.FinderSync`.
5. **The Finder Sync extension ships only if spike S7 passes.** It can be removed without changing the app: nothing else depends on it.
6. **The extensions are the only Xcode targets (decided 2026-12-28).** SwiftPM cannot build app extensions, and the app itself has no Xcode project ([ADR 0016](0016-toolchain-and-dependency-policy.md)). A minimal project, `Extensions/CleanerFilesExtensions.xcodeproj`, is introduced in roadmap milestone 8 and holds only the Share extension, the Finder Sync extension and the UI smoke test bundle `UISmokeTests`. `scripts/bundle.sh` builds the two extensions with `xcodebuild`, copies them into `Contents/PlugIns/` and signs them with their entitlements files. That an extension built this way loads from a script-assembled app, and whether the app group must be written in the team-prefixed form `W6GD3S4634.org.crusell.cleanerfiles`, are **unverified** and belong to spike S7.

Behaviour is specified in [ui.md](../ui.md) section 12.

## Alternatives rejected

- **FSKit module in v1.** Rejected: only unary file systems are supported, the network-oriented handlers arrived in the current OS release, and the available reports say it is not ready for network file systems. Building on it now would tie the release to an interface that is still moving, for a feature outside the product's core (the dual-pane window).
- **File Provider extension in v1.** Rejected: its replica model fits cloud drives, not raw SFTP or FTP browsing, where servers give no change notifications and listing a large tree to keep a replica current is slow and, on S3, costs money. It would also need the engine and credentials to be reachable from a sandboxed extension, which the v1 process model does not provide.
- **A third-party user-space file system layer.** Not evaluated in the research notes. Rejected for v1 because it would add a system component the user must install separately, and architecture.md section 3 fixes the complete list of third-party dependencies for v1.
- **A full Share extension** with the connection list and a remote folder browser inside the extension, as sketched in design-spec section 18.3. Rejected: it needs listings from the engine and secrets from the Keychain inside a sandboxed extension process, which breaks the rule that the app is the sole Keychain owner ([ADR 0012](0012-credentials-keychain-icloud-sync.md)) and would require a second route to the engine.
- **Finder Sync with badges or "Upload with Cleaner…"**. Rejected: badges mean monitoring folders, which is the sync use the app does not have; the upload item duplicates the Share extension; and every added feature rests on an extension point with reported loading failures.
- **No extensions in v1.** Rejected: the Share extension is cheap with this scope, and the feature list includes both.

## Consequences

- Users cannot open remote files directly from other apps through Finder. Remote editing (download, watch, upload on save) covers the common case.
- The seam costs nothing extra in v1, because the engine is already a separate process with a UI-free interface. Honouring it is a review rule, not code.
- Mounting later is a sizeable project on its own: an extension target, an engine hosted outside the app bundle, a credential path that does not need the app's UI, and a decision between FSKit and File Provider at that time. It needs a new ADR.
- Both extensions depend on the app being installed and able to launch; they do nothing on their own.
- The Share flow costs the user one extra step (choosing the destination in the app, not in the share sheet). In return no secret or connection data ever enters an extension process.
- The app needs an app group entitlement and a registered URL scheme. Handoff files hold file paths only.
- If S7 fails, v1 ships without the Finder Sync extension, and "Open in CleanerFiles" is offered as a Finder Services item declared by the main app.

## Spikes

**S7** (ui.md section 15). Questions: does a Finder Sync extension that monitors `/` load reliably on macOS 27.2 and show its items for arbitrary folders; must extensions in a non-sandboxed Developer ID app be sandboxed; can a sandboxed extension hand off to the app through the URL scheme and the app group container without prompts under the macOS 27 group-container protection? Pass: the items appear in 40 of 40 login and Finder-relaunch trials, the sandboxed build notarises and loads, and both handoffs work with no prompt or denial. Fallback: cut the Finder Sync extension and use a Services item; pass paths in the URL if the app group fails. The measured answer to the sandbox question replaces the "unverified" marks in this record. Since 2026-12-28 S7 also answers two build questions: does an extension built by `xcodebuild` and copied into `Contents/PlugIns/` of a script-assembled, script-signed app register with `pluginkit` and load; and which app group identifier form works for a Developer ID app, `group.org.crusell.cleanerfiles` or `W6GD3S4634.org.crusell.cleanerfiles`. Fallback for the first: the extensions' project also gets a thin host target that embeds the script-built app's contents, or the Services item replaces Finder Sync and the Share extension is cut.

No spike is planned for FSKit or File Provider, because nothing in v1 depends on them.

## Sources

Checked 2026-12-27. Further detail in [../research/platform.md](../research/platform.md) sections 3.8, 5 and 6.

- macOS 27 SDK (Xcode 27.1, build 27A9275): `FSKit.framework/Headers` including `FSKitDefines.h` (V1 = macOS 15.4, V2 = 26.0, V2.4 = 26.4, V3 = 27.0); `FileProvider.framework`; `FinderSync.framework/Headers`.
- FSKit: https://developer.apple.com/documentation/fskit
- `FSGenericURLResource` (macOS 26.0): https://developer.apple.com/documentation/fskit/fsgenericurlresource
- Finder Sync: https://developer.apple.com/documentation/findersync
- Capabilities available to Developer ID (FSKit Module, FileProvider Testing Mode, App groups, App Sandbox): https://developer.apple.com/help/account/reference/supported-capabilities-macos
- macOS 27 release notes (denial by default of other teams' app group containers): https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes
- FSKit readiness for network file systems and reported gaps on macOS 27 (search snippets only; quote author and date **unverified**): https://developer.apple.com/forums/thread/831417 , https://developer.apple.com/forums/thread/842736
- Finder Sync not deprecated, sync products steered to File Provider (search snippet, macOS 15 era; **unverified**): https://developer.apple.com/forums/thread/756711
- Finder Sync loading failures on macOS 26.1 to 26.3 (search snippets; status on macOS 27 **unverified**): https://developer.apple.com/forums/thread/806607 , https://developer.apple.com/forums/thread/819937
- Extensions must be sandboxed in a non-sandboxed host; do not sign with `--deep` (search snippets; **unverified**): https://developer.apple.com/forums/thread/798886 , https://developer.apple.com/forums/thread/776568 , https://developer.apple.com/forums/thread/738407
- Reaching the app from a sandboxed extension through a Mach service named with the group identifier: **unverified** in the research notes and not relied on here.

**Addition, 2027-01-01:** the Services entry "Open in CleanerFiles", named above only as the fallback for Finder Sync, is built first in any case (`M2-T29`): the product owner asked for the command in the context menu of Finder, and it does not have to wait for spike S7 or a provisioning profile. Whether both stay is decided when the extension ships.
