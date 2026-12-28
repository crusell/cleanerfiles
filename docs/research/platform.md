# Platform research: native dual-pane file manager, macOS 27

Checked 2026-12-27. Evidence levels:

- **[DOC]** Apple page fetched today (URL given).
- **[SDK]** Read from the local macOS 27 SDK in Xcode 27.1 (build 27A9275) on macOS 27.2.1 (26B131). Paths are relative to `MacOSX.sdk`.
- **[LOCAL]** Observed on this Mac (macOS 27.2.1).
- **[SEARCH]** Web-search snippet only. Apple Developer Forums pages are behind a bot check and could not be opened, so forum claims are second-hand.
- **[UNVERIFIED]** Not confirmed; from memory or a single secondary source.

---

## 1. macOS 27 basics

| Fact | Evidence |
|---|---|
| Name: **macOS 27 Golden Gate**. | [DOC] title of https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes |
| Released 14 Sep 2026; current here is 27.2.1. | [SEARCH] https://www.macworld.com/article/3139330/macos-27-golden-gate-has-arrived-heres-what-s-new-on-your-mac.html ; [LOCAL] `sw_vers` |
| **Apple silicon only**; Intel Macs dropped (M1 from late 2020 is oldest). | [SEARCH] https://9to5mac.com/2026/06/08/macos-golden-gate-heres-the-list-of-macs-compatible-with-the-update/ , https://tidbits.com/2026/07/20/the-real-system-requirements-for-os-27/ |
| Rosetta still exists in 27 but is not restored on upgrade; Intel software stops running in macOS 28 (except legacy games). | [DOC] macOS 27 release notes, Rosetta + Deprecation sections |
| **Xcode 27 includes Swift 6.4**, requires macOS Tahoe 26.6+, runs only on Apple silicon. | [DOC] https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes ; [LOCAL] `swift --version` = 6.4 |
| With deployment target >= macOS 27.0, `ARCHS_STANDARD` no longer includes x86_64 (arm64-only by default). | [DOC] Xcode 27 release notes, Intel Deprecation |
| Build settings `SWIFT_APPROACHABLE_CONCURRENCY` (enables DisableOutwardActorInference, GlobalActorIsolatedTypesUsability, InferIsolatedConformances, InferSendableFromCaptures, NonisolatedNonsendingByDefault) and `SWIFT_DEFAULT_ACTOR_ISOLATION` (`MainActor` or nonisolated) exist. | [DOC] https://developer.apple.com/documentation/xcode/build-settings-reference |
| Feature origin: Swift 6.2 "approachable concurrency" (main-actor-by-default option, `nonisolated(nonsending)` async default). | [DOC] https://www.swift.org/blog/swift-6.2-released/ |
| New-app templates set MainActor default isolation + approachable concurrency = YES (Xcode 26, kept in 27); Swift language mode in templates still 5. | [UNVERIFIED] one blog + forum snippets ([SEARCH] https://www.donnywals.com/setting-default-actor-isolation-in-xcode-26/ , https://developer.apple.com/forums/thread/818436). Xcode 27 release notes say nothing about template defaults. Check by creating a project. |
| Xcode 27 release notes list no concurrency-default changes in Swift 6.4. | [DOC] Xcode 27 release notes, Swift Compiler section (only dependency scanner + SE-0508 source break) |

Design note: set isolation per target explicitly. MainActor default suits the app target; the XPC helper and protocol-engine packages should stay `nonisolated` by default.

Other macOS 27 release-note items that matter here ([DOC], same release-notes URL):

- **TCC:** "Apps can no longer access the local TCC database directly." (see 3.9)
- **SIP:** access to other teams' app data containers and app group containers "no longer prompts the user"; it is **denied by default**, user-manageable in Privacy & Security. XProtect may also restrict access to commonly targeted app data. A file manager will see silent EPERM inside `~/Library/Containers/*` and `~/Library/Group Containers/*` unless the user grants access or Full Disk Access.
- **AppKit:** `NSFilePromiseReceiver.receivePromisedFiles(atDestination:...)` now asserts it is called during `prepareForDragOperation`/`performDragOperation`/`concludeDragOperation`; calling it at other times throws and terminates.
- **AppKit:** menu item symbol images hidden by default (apps linked on 26+); use `NSMenuItem.preferredImageVisibility`. Linked on 27, non-symbol images are hidden too.
- **AppKit:** `NSRefreshController`, `NSSegmentedControl.role = .tabs`, `NSToolbarItemGroup.role`, gesture-recognizer exclusivity changes, `NSControl.Events`, `NSView.beginDraggingSession(items:gesture:source:)`.
- **System:** swift-system gains `Stat`, `FilePath.stat()`, `FileDescriptor.stat()`.
- **launchd:** will not load plists carrying the quarantine xattr.
- **SwiftUI:** `@State` is now a macro; `Document`/`ReadableDocument`/`WritableDocument`; `TabsPickerStyle`; `GeometryProxy.concentricCornerRadii`.

---

## 2. Liquid Glass

APIs (all introduced macOS 26.0 unless noted):

| API | Notes | Evidence |
|---|---|---|
| `NSGlassEffectView` | `contentView`, `cornerRadius`, `tintColor`, `style` (`.regular`, `.clear`). **`effectIsInteractive` is new in macOS 27.0.** | [SDK] `AppKit.framework/Headers/NSGlassEffectView.h`; [DOC] https://developer.apple.com/documentation/appkit/nsglasseffectview |
| `NSGlassEffectContainerView` | `contentView`, `spacing`; merges nearby glass views, fewer render passes. | [DOC] https://developer.apple.com/documentation/appkit/nsglasseffectcontainerview |
| `NSBackgroundExtensionView` | Extends content under titlebar/sidebar/inspector; `automaticallyPlacesContentView`. | [DOC] https://developer.apple.com/documentation/appkit/nsbackgroundextensionview |
| `NSButton.BezelStyle.glass`, `NSToolbarItem.style = .prominent`, `backgroundTintColor`, `NSItemBadge` | | [SDK] NSToolbarItem.h, NSButtonCell.h; [DOC] https://developer.apple.com/documentation/updates/appkit |
| `NSSplitViewItem` top/bottom accessory view controllers, `automaticallyAdjustsSafeAreaInsets` | For bars above/below a pane with scroll edge effect. | [SDK] NSSplitViewItem.h |
| `NSView.prefersCompactControlSizeMetrics`, `ControlSize.extraLarge` | | [DOC] updates/appkit |
| macOS 27: `NSView.cornerConfiguration`, `effectiveCornerRadii`, `viewDidChangeEffectiveCornerRadii` | Concentric corners for custom views. | [SDK] NSView.h |
| macOS 27: `NSTitlebarAccessoryViewController` may draw outside bounds (shadows, interactive glass). | | [DOC] macOS 27 release notes |
| SwiftUI `glassEffect(_:in:)` (`Glass.regular`/`.clear`, default Capsule), `GlassEffectContainer(spacing:)`, `.buttonStyle(.glass)`, `ToolbarSpacer`, `backgroundExtensionEffect()`, `scrollEdgeEffectStyle`, `safeAreaBar` | | [DOC] https://developer.apple.com/documentation/swiftui/view/glasseffect(_:in:) , https://developer.apple.com/documentation/swiftui/glasseffectcontainer , https://developer.apple.com/documentation/swiftui/view/backgroundextensioneffect() , https://developer.apple.com/documentation/updates/swiftui |
| **`UIDesignRequiresCompatibility` is ignored when building for macOS 27+.** No opt-out of the new design. | | [DOC] https://developer.apple.com/documentation/bundleresources/information-property-list/uidesignrequirescompatibility |

Guidance ([DOC] https://developer.apple.com/design/human-interface-guidelines/materials and https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass):

- Glass is a functional layer for controls and navigation (toolbars, sidebars) floating above content.
- **"Don't use Liquid Glass in the content layer."** File lists, pane backgrounds, path bars inside content: use standard materials or opaque backgrounds.
- Use glass effects on custom controls sparingly; limit to the most important functional elements.
- `.clear` only over visually rich media; `.regular` for anything text-heavy (sidebars, popovers).
- Remove custom backgrounds from `NSToolbar`, `NSSplitView`, sidebars; let the system draw.
- Avoid stacking glass on glass; keep standard spacing.
- Use `NSSplitViewController` + `NSSplitViewItem(inspectorWithViewController:)` for sidebar/inspector layouts; audit safe areas.
- Test with Reduce Transparency, Increase Contrast, and the user's preferred Liquid Glass look.

macOS 27 user-side change: a system Liquid Glass transparency slider; glass diffuses content more; uniform tighter window corner radius. [SEARCH] https://9to5mac.com/2026/06/08/apple-announces-macos-golden-gate-27/ , https://developer.apple.com/videos/play/wwdc2026/102/ (not opened). **[UNVERIFIED]** no WWDC26 AppKit session page was read; AppKit changes above come from the SDK and release notes.

Design implication: dual file panes are content, so no glass there. Glass belongs to the SwiftUI shell (toolbar, sidebar, inspector). A per-pane path/status bar should be a split-view accessory or `safeAreaBar` so it gets the scroll edge effect.

---

## 3. Local file operations

### 3.1 copyfile(3) — [LOCAL] `man copyfile`, [SDK] `usr/include/copyfile.h`

- `COPYFILE_CLONE` (1<<24): best effort; falls back to copy. Implies `COPYFILE_EXCL | STAT | XATTR | DATA | NOFOLLOW_SRC`. On a directory without `CLONE_FORCE` it copies; with `COPYFILE_RECURSIVE` it clones each entry.
- `COPYFILE_CLONE_FORCE` (1<<25): error if clone fails. Not supported by `fcopyfile()`.
- Both imply `COPYFILE_EXCL` (destination must not exist) and do not follow source symlinks. setuid/setgid bits are not preserved on clone.
- **If the clone succeeds, progress callbacks are not invoked** and `COPYFILE_STATE_COPIED` is 0. Check `COPYFILE_STATE_WAS_CLONED`.
- Progress: `copyfile_state_set(s, COPYFILE_STATE_STATUS_CB, cb)`. Callback gets `what` = `COPYFILE_RECURSE_FILE/DIR/DIR_CLEANUP/ERROR` or `COPYFILE_COPY_DATA`, `stage` = `COPYFILE_START/FINISH/ERR/PROGRESS`; return `COPYFILE_CONTINUE/SKIP/QUIT`. Read bytes with `copyfile_state_get(COPYFILE_STATE_COPIED)`.
- `COPYFILE_DATA_SPARSE` exists for sparse files.
- Clones only work within one APFS volume.

### 3.2 Trash — [DOC] https://developer.apple.com/documentation/foundation/filemanager/trashitem(at:resultingitemurl:)

`FileManager.trashItem(at:resultingItemURL:)` returns the new URL (name may change). No "Put Back" metadata guarantee documented; **[UNVERIFIED]** whether Put Back works (historically only `NSWorkspace.recycle` / Finder scripting recorded it).

### 3.3 NSFileCoordinator — [DOC] https://developer.apple.com/documentation/foundation/nsfilecoordinator

Coordinates with file presenters across processes. Needed for iCloud Drive / File Provider locations and open documents; pointless overhead for plain local bulk copies. Recommendation: coordinate only when the URL is ubiquitous or inside a File Provider domain. (Judgement, not an Apple statement.)

### 3.4 FSEvents vs DispatchSource — [SDK] `FSEvents.framework/Headers/FSEvents.h`

- FSEvents not deprecated. `FSEventStreamScheduleWithRunLoop` deprecated since macOS 13; use `FSEventStreamSetDispatchQueue`.
- `kFSEventStreamCreateFlagFileEvents` gives per-file events; `kFSEventStreamEventFlagItemCloned` exists.
- `DispatchSource.makeFileSystemObjectSource` needs one open fd per watched item; fine for the two visible directories, not for trees. Recommendation: FSEvents per visible directory. (Judgement.)

### 3.5 Finder tags — [SDK] Foundation

- `NSURLTagNamesKey` macOS 10.9+.
- Swift `URLResourceValues.tagNames`: **setter available from macOS 26.0** (`Foundation.swiftinterface` line ~12542). On 27 you can set tags through `URL.setResourceValues` without dropping to `NSURL`.

### 3.6 Quick Look — [SDK] `QuickLookUI.framework/Headers/QLPreviewItem.h`, [DOC] https://developer.apple.com/documentation/quicklookui/qlpreviewitem

`QLPreviewItem.previewItemURL` is the only content source. Remote items must be downloaded to a local temp file first. **[UNVERIFIED]** whether non-file URLs work at all; assume they do not.

### 3.7 File promises — [DOC] https://developer.apple.com/documentation/appkit/nsfilepromiseprovider

- One `NSFilePromiseProvider` per promised file; set `fileType` (UTI conforming to data or directory) and `delegate` before writing to the pasteboard. The delegate writes the file into the destination directory; this is the supported route for dragging remote files to Finder.
- macOS 27 tightened the receiver side (see section 1).

### 3.8 App Sandbox and security-scoped bookmarks

- Developer ID distribution does not require App Sandbox; notarization requires hardened runtime. App Sandbox is listed as a Developer ID capability. [DOC] https://developer.apple.com/help/account/reference/supported-capabilities-macos
- `.withSecurityScope` is documented "For use in an app that adopts App Sandbox". A non-sandboxed app gains nothing from security scope; use plain bookmarks for favourites (they still survive renames/moves). [DOC] https://developer.apple.com/documentation/foundation/nsurl/bookmarkcreationoptions/withsecurityscope
- A non-sandboxed app is still subject to TCC (Desktop/Documents/Downloads, removable and network volumes prompts) and to the macOS 27 container denial.
- Recommendation: stay non-sandboxed for the app and XPC helper (a dual-pane manager needs arbitrary paths); extensions must be sandboxed anyway (section 6).

### 3.9 Full Disk Access detection

- No public API. [UNVERIFIED but consistent across sources]
- The usual probe (try to read `~/Library/Application Support/com.apple.TCC/TCC.db`) **breaks on macOS 27**: release notes say apps can no longer access the TCC database directly; a forum thread reports access denied even with FDA granted. [DOC] macOS 27 release notes (TCC); [SEARCH] https://developer.apple.com/forums/thread/841091
- Alternative probe: attempt a read of another FDA-gated location (for example `~/Library/Safari`, `~/Library/Mail`) and treat EPERM as "not granted". **[UNVERIFIED]** on macOS 27. Needs a test on a real 27 install before design depends on it.
- TCC attributes access to the responsible process; whether the XPC helper inherits the app's FDA grant is **[UNVERIFIED]**, test early.

---

## 4. XPC

API surface — [SDK] `usr/lib/swift/XPC.swiftmodule/arm64e-apple-macos.swiftinterface`:

- `XPCSession` and `XPCListener`: macOS 14+. `XPCPeerHandler` protocol macOS 14+.
- **Codable:** `send<Message: Encodable>(_:)`, `sendSync` returning `Decodable`, `send(_:replyHandler:)`, `XPCReceivedMessage.decode(as:)` and `.reply(_:)`.
- `XPCPeerRequirement` (macOS 26+): `.isFromSameTeam(andMatchesSigningIdentifier:)`, `.hasEntitlement`, `.entitlement(_:matches:)`; passed to `XPCSession(xpcService:requirement:)` and `XPCListener(service:requirement:)`.
- `XPCEndpoint` macOS 15+ (anonymous listeners, hand a session to another process).
- **macOS 27 additions:** `System.FileDescriptor` subscripts on `XPCDictionary` and `XPCArray`, plus `XPCLiteralValue`. File descriptors can be passed in the Swift API without C `xpc_fd_create`.
- **No `async`/`AsyncSequence` API** in the module. Replies are completion handlers; bridge with continuations.
- Docs sample: [DOC] https://developer.apple.com/documentation/xpc/creating-xpc-services (uses `XPCListener(service:)` + `XPCSession(xpcService:)`).
- Apple still describes `NSXPCConnection` as the high-level Foundation option; it is not deprecated. [DOC] https://developer.apple.com/documentation/xpc

Recommendation: `XPCSession`/`XPCListener` with Codable messages and `XPCPeerRequirement.isFromSameTeam`. Whether file descriptors can be embedded inside a Codable message (rather than an `XPCDictionary`) is **[UNVERIFIED]**; plan on `XPCDictionary` for fd-carrying messages.

Streaming/progress: sessions are bidirectional. The helper calls `session.send(progressMessage)`; the app receives through its `incomingMessageHandler`. One request id per transfer, progress events throttled in the helper. (Pattern inferred from the API; no Apple sample found.)

Lifetime:

- Bundled XPC service: one process per client; launchd terminates it when the client exits. The system may kill it when idle; the client sees an interruption and the next message relaunches it. [SEARCH] https://developer.apple.com/forums/thread/847615 , https://developer.apple.com/forums/thread/845944 (Quinn)
- So: transfers continue with the main window closed **as long as the app process is alive** and the helper is busy (keep `applicationShouldTerminateAfterLastWindowClosed` false). They do **not** survive app quit.
- To outlive the app: `SMAppService.agent(plistName:)` (macOS 13+) registers a LaunchAgent bundled in the app; connect with `XPCSession(machService:)`. [DOC] https://developer.apple.com/documentation/servicemanagement/smappservice
- `xpcservice.plist`: `ServiceType` default `Application`; **`JoinExistingSession` default false** (service gets its own audit session). [LOCAL] `man xpcservice.plist`. Set it to true if the helper needs the user's GUI/keychain session. **[UNVERIFIED]** whether the data protection keychain works without it.
- Exact idle-kill rules and transaction APIs for the Swift API: **[UNVERIFIED]**.

Launch constraints — [DOC] https://developer.apple.com/documentation/security/applying-launch-environment-and-library-constraints

- Self, parent, and responsible constraints, embedded at signing via Xcode build settings (Launch Constraint Process/Parent Process/Responsible Process Plist).
- For an XPC service, the app that initiates the connection is the responsible process, so use a **responsible-process constraint** on the helper (team ID + app signing identifier).

---

## 5. FSKit and File Provider

FSKit — [SDK] `FSKit.framework/Headers`, [DOC] https://developer.apple.com/documentation/fskit

- V1 = macOS 15.4, V2 = 26.0, V2.4 = 26.4, V3 = 27.0 (`FSKitDefines.h`).
- "The current version of FSKit supports only `FSUnaryFileSystem`"; `FSFileSystem` is marked unavailable.
- `FSGenericURLResource` and `FSPathURLResource`: macOS 26.0. Generic URL resource is "completely abstract", example given is "some sort of network address for a remote file system"; declare schemes in `FSSupportedSchemes`. [DOC] https://developer.apple.com/documentation/fskit/fsgenericurlresource
- macOS 27 (V3): new `FSVolume*Handler` protocol family with `FS…Result` types (xattr, open/close, read/write, access check, rename, preallocate, item deactivation, seek region), and `FSVolumeDataCacheHandler` with kernel cache coherency modes and actions, including an action for "another client deleted the item, as detected via server notification". Clearly aimed at network/shared file systems.
- Delivered as an app extension; "FSKit Module" capability is available to Developer ID. [DOC] supported-capabilities page.
- Readiness: Apple DTS engineer, per search snippet: FSKit "isn't currently at a place where it can properly support a network file system... closer this year than it was last year, but it's not really 'there' yet." Developers report gaps on 27: byte-range locks and ACL operations not reaching the module, no server-side copy. [SEARCH] https://developer.apple.com/forums/thread/831417 , https://developer.apple.com/forums/thread/842736 . Thread pages not opened (bot check); date and author of the quote **[UNVERIFIED]**.

Conclusion: do not build v1 on FSKit. Keep the protocol engine behind an interface an FSKit module could call later.

File Provider — [SDK] `FileProvider.framework`: `NSFileProviderReplicatedExtension` available on macOS (11+). Gives Finder sidebar locations with on-demand files; it is a sync model (local replica), a poor fit for raw SFTP/FTP browsing but the supported route to Finder integration today. Extension must be sandboxed (section 6). "FileProvider Testing Mode" is available to Developer ID.

---

## 6. Finder Sync and Share extensions

- `FIFinderSync` / `FIFinderSyncController` carry **no deprecation attributes in the macOS 27 SDK**. [SDK] `FinderSync.framework/Headers`
- Apple's doc scopes Finder Sync to "synchronize the contents of a local folder with a remote data source" (badges, context menu, toolbar button for monitored folders). [DOC] https://developer.apple.com/documentation/findersync
- DTS (macOS 15 era): Finder Sync not deprecated, fully supported; sync products are steered to File Provider. [SEARCH] https://developer.apple.com/forums/thread/756711
- Reliability reports on macOS 26.1 to 26.3 of Finder Sync extensions failing to load. [SEARCH] https://developer.apple.com/forums/thread/806607 , https://developer.apple.com/forums/thread/819937 . Status on 27 **[UNVERIFIED]**.
- **All macOS app extensions must be sandboxed, even in a non-sandboxed host** ("plug-ins must be sandboxed" rejection otherwise). [SEARCH] https://developer.apple.com/forums/thread/798886 , https://developer.apple.com/forums/thread/776568 , https://developer.apple.com/forums/thread/738407 . No Apple doc page stating this was found today.
- Do not sign with `--deep`; it breaks extension entitlements. [SEARCH] same threads.
- App groups: available to Developer ID. A sandboxed extension reaches the non-sandboxed app/helper via an app group container or a mach service name prefixed with the group id. [DOC] supported-capabilities page; mach-name detail **[UNVERIFIED]** today.
- A "Open in Cleaner File Manager" Finder context item for arbitrary folders means registering `/` (or volumes) as monitored directories; common practice, **[UNVERIFIED]** as Apple-endorsed.

---

## 7. CloudKit and Keychain under Developer ID

Capabilities table — [DOC] https://developer.apple.com/help/account/reference/supported-capabilities-macos (Developer ID column):

| Capability | Developer ID |
|---|---|
| iCloud: CloudKit | yes |
| iCloud: key-value storage | yes |
| iCloud: iCloud documents | yes |
| Push notifications (CloudKit subscriptions) | yes |
| Keychain sharing | yes |
| App groups | yes |
| App Sandbox, Hardened runtime | yes |
| FSKit Module, FileProvider Testing Mode, Network extensions | yes |
| Sign in with Apple | no |

- CloudKit entitlements are restricted, so the app needs an embedded **Developer ID provisioning profile** authorizing `com.apple.developer.icloud-services`, `icloud-container-identifiers`, and the production `icloud-container-environment`. Older forum posts claiming iCloud is unavailable to Developer ID are outdated. [SEARCH] https://developer.apple.com/forums/thread/44140 ; exact entitlement list from memory, **[UNVERIFIED]** today.
- Keychain — [DOC] https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains , https://developer.apple.com/documentation/security/ksecattrsynchronizable , https://developer.apple.com/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps
  - `kSecAttrSynchronizable = true` (or `kSecUseDataProtectionKeychain`) targets the data protection keychain; such an item "behaves like an iOS keychain item" and is shared by access groups, not ACLs.
  - Access groups come from entitlements (`keychain-access-groups`, application identifier, app groups) which "must be authorized by a provisioning profile"; the program needs an app-like bundle to embed it.
  - Data protection keychain works only in a user login context (not daemons). File-based keychain is "on the road to deprecation".
- Sharing between app and XPC service: give both the same `keychain-access-groups` entry (`$(TeamID).group`), each with its own profile. An `.xpc` bundle is app-like, so it can embed one. **[UNVERIFIED]** in practice; prototype first. Fallback: only the app reads the keychain and passes secrets to the helper per session.
- Syncing passwords via iCloud Keychain and metadata via CloudKit are independent; both need the user signed in to iCloud.

---

## 8. Network.framework

[SDK] `Network.framework/Modules/Network.swiftmodule/arm64e-apple-macos.swiftinterface`, `Security.framework/Headers/SecProtocolOptions.h`

- **Swift-concurrency API exists since macOS 26:** `NetworkConnection<ApplicationProtocol>`, `NetworkListener`, `NetworkBrowser`, declarative stacks `TLS { TCP() }`, `QUIC`, `TLV`, `Coder<Sending, Receiving, CoderType>`. macOS 27 adds `DTLS` and a few extensions.
- `TLS` builder options: `localIdentity`, `certificateValidator` (async), `peerAuthentication`, `applicationProtocols`, `cipherSuites`, `earlyDataEnabled`, `ticketsEnabled`, `version(min:max:)`.
- `sec_protocol_options_*` (for `NWProtocolTLS.Options`): min/max version, cipher suites, ALPN, verify block, challenge block, local identity, PSK, `set_tls_resumption_enabled`, `set_tls_tickets_enabled`, server name, ECH.
- **TLS session reuse across two connections cannot be controlled.** No API exports or injects a session, and there is no equivalent of Secure Transport's `SSLSetPeerID`. Resumption is an on/off hint handled by an internal cache. Developers report FTPS servers (vsftpd, ProFTPD, Pure-FTPd with session-reuse required) answering "425 ... TLS session resumption required" with Network.framework. [SDK]; [SEARCH] https://developer.apple.com/forums/thread/773401 , https://developer.apple.com/forums/thread/759316
  - Consequence: FTPS needs a third-party TLS stack (OpenSSL/BoringSSL/wolfSSL or libcurl) in the helper. OpenSSL (Apache-2.0) and curl (MIT-style) fit "permissive plus LGPL".
- Proxies: `ProxyConfiguration` (macOS 14+) with `init(socksv5Proxy:)`, `init(httpCONNECTProxy:tlsOptions:)`, `init(relayHops:)`, `init(obliviousHTTP...)`; applied through `NWParameters.PrivacyContext.proxyConfigurations` and `URLSessionConfiguration.proxyConfigurations`. C: `nw_proxy_config_create_socksv5`. Proxy authentication details not checked, **[UNVERIFIED]**.
- macOS 27 "stricter TLS" note applies to system management processes only, not apps. [DOC] macOS 27 release notes, Network Security

---

## 9. SSH agent

- launchd exports `SSH_AUTH_SOCK` to the GUI session, so a Finder-launched app inherits it. On macOS 27.2.1 the value is `/var/run/com.apple.launchd.<random>/Listeners` (older releases used `/private/tmp/com.apple.launchd.<random>/Listeners`). [LOCAL] `launchctl getenv SSH_AUTH_SOCK`
- That socket is Apple's `com.openssh.ssh-agent`, started on demand. A shell-rc override of `SSH_AUTH_SOCK` is **not** visible to GUI apps.
- The XPC helper's environment may differ from the app's; read the variable in the app and pass the path over XPC. **[UNVERIFIED]** whether a bundled XPC service inherits it.
- 1Password: `~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock`; 1Password suggests `open -a` from a shell or a LaunchAgent that symlinks its socket onto `$SSH_AUTH_SOCK`. [DOC] https://developer.1password.com/docs/ssh/agent/compatibility/
- Secretive: relies on `SSH_AUTH_SOCK`; agent container is `~/Library/Containers/com.maxgoedjen.Secretive.SecretAgent` (socket conventionally `.../Data/socket.ssh`, exact file name **[UNVERIFIED]**). [DOC] https://github.com/maxgoedjen/secretive/blob/main/FAQ.md
- **Risk:** both sockets live in another team's container or group container, which macOS 27 denies by default without a prompt (section 1). Whether `connect()` to a Unix socket there is blocked is **[UNVERIFIED]**; test on 27. Mitigations: honour `IdentityAgent` from `~/.ssh/config`, offer a per-connection agent socket path, and document granting access in Privacy & Security.

---

## Unverified list (collected)

1. Xcode 27 app-template defaults for actor isolation and language mode.
2. WWDC 2026 session content on Liquid Glass/AppKit (no session page read).
3. Forum quotes (FSKit readiness, XPC lifetime, extension sandbox rule, FTPS reports): search snippets only.
4. A working Full Disk Access probe on macOS 27, and whether the XPC helper inherits the app's TCC grants.
5. Whether macOS 27 container protection blocks connecting to the 1Password/Secretive agent sockets.
6. Data protection keychain access from a bundled XPC service (profile embedding, `JoinExistingSession`).
7. Exact CloudKit entitlement keys in a Developer ID profile.
8. Finder Sync reliability on macOS 27; monitoring `/` for a global context-menu item.
9. `trashItem` and Finder "Put Back".
10. Quick Look with non-file URLs.
11. File descriptors inside Codable XPC messages; XPC idle-exit rules.
12. `ProxyConfiguration` authentication options.
