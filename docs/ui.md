# CleanerFiles: UI construction and behaviour

Status: approved design, 2026-12-28. No production code exists yet.
Audience: an engineer or agent implementing `AppCore`, `PaneUI`, `AppUI` and `TerminalUI` who has seen no other project material. Read [architecture.md](architecture.md) first.

How to read this with its neighbours:

- [architecture.md](architecture.md) is the contract for the process model, module names, the `FileSystem` protocol and `Capabilities`. This document never redefines them.
- [design/design-spec.md](design/design-spec.md) (called "the design spec" below, cited as DS n) is the source of truth for how things look: colour, type, spacing, glass, motion and copy. This document links to it and does not repeat visual values. Mockups are in [design/mockups/](design/mockups/).
- This document is the source of truth for how the UI is built and how it behaves. Where the design spec and architecture.md disagree on behaviour, architecture.md wins; every such case is listed in section 14.
- Mechanics of transfers, sync and local file operations are in [transfers.md](transfers.md) and [local-files.md](local-files.md); connection options are in [protocols.md](protocols.md); trust and secret policy is in [security.md](security.md). Engine messages are named as in architecture.md section 5; `JobSpec` operations are named as in transfers.md section 2.1, which holds the complete list.

Terms used throughout:

- **Shell**: the SwiftUI part of a window (toolbar, sidebar, inspector, sheets), in module `AppUI`.
- **Pane**: one file browser with its own tabs. A main window has two panes, called `first` and `second` (left and right when side by side).
- **File view**: the AppKit view inside a pane that shows entries (list, column or icon mode).
- **Active pane**: the pane that receives commands (section 3.4).
- **Slot**: a place in an AppKit view hierarchy that is filled with a view controller supplied from outside the module.
- **Chord**: one key plus its modifier keys, for example ⇧⌘N.
- **Engine**, **job**, **connection**, **session**, **location**: as defined in the architecture.md glossary.

## 1. UI architecture

### 1.1 Which framework draws what

| Part | Framework | Module | Hosting |
|---|---|---|---|
| App, scenes, menu bar | SwiftUI (`App`, `WindowGroup`, `Window`, `Settings`, `Commands`) | `AppUI` | Root. |
| Toolbar, sidebar, inspector | SwiftUI (`.toolbar`, `NavigationSplitView`, `.inspector`) | `AppUI` | Native SwiftUI. |
| Content area (two panes plus bottom panel) | AppKit `NSSplitViewController` (`ContentSplitViewController`) | `PaneUI` | SwiftUI hosts AppKit: one `NSViewControllerRepresentable` (`ContentAreaRepresentable`, in `AppUI`) is the detail view of the split view. |
| Pane: tab strip, path bar, file view, status bar | AppKit | `PaneUI` | Children of `PaneViewController`. |
| Pane banner, pane state view (empty, error, offline and so on) | SwiftUI | `AppUI` | AppKit hosts SwiftUI: `NSHostingController` placed in a slot of `PaneViewController`. |
| Bottom panel (header, Transfers table) | SwiftUI | `AppUI` | AppKit hosts SwiftUI: `NSHostingController` in the bottom slot of `ContentSplitViewController`. |
| Terminal view | AppKit (SwiftTerm) | `TerminalUI` | SwiftUI hosts AppKit: `NSViewRepresentable` inside the bottom panel's Terminal tab. |
| Sheets, alerts, popovers, Connections window, sync window, Settings, onboarding | SwiftUI; `NSAlert` where the default button must be certain (quit, file commands) | `AppUI` | Native presentation. |
| Command palette | AppKit `NSPanel` with `NSGlassEffectView`, SwiftUI content | `AppUI` | AppKit hosts SwiftUI: `NSHostingView` is the glass view's `contentView`. |
| Quick Look | System `QLPreviewPanel` | controlled from `PaneUI` | Responder chain (section 6). |

Rules:

1. `PaneUI` imports AppKit only, as architecture.md section 3 requires. It never imports SwiftUI. SwiftUI content inside a pane arrives through slots: `PaneUI` declares the protocol `PaneChromeProvider` (methods that return an `NSViewController` for the banner, the state view and the bottom panel, given the relevant `AppCore` model), and `AppUI` implements it with `NSHostingController`s. The method for the bottom panel comes with the panel (`M2-T20`).
2. Hosting controllers in slots set `sizingOptions` to `[.intrinsicContentSize]` for banners (height follows content) and to `[]` for the state view and bottom panel (the slot sets the size). This prevents layout feedback between the two frameworks.
3. Hosting is at most three levels deep (SwiftUI shell, AppKit content area, SwiftUI bottom panel, AppKit terminal). Nothing else nests. Spike S14 measured no cost of the hosting itself (25.6 against 25.7 ms for the same batch in a plain AppKit window).
4. No view or controller does file or network I/O. Views read `AppCore` models and send `Command` values.

### 1.2 Scenes and windows

| Scene | SwiftUI declaration | Notes |
|---|---|---|
| Main window | `WindowGroup(id: "main", for: WindowID.self)` | `WindowID` is a UUID. Default and minimum sizes are in DS 2. Several main windows may be open. |
| Connections | `Window("Connections", id: "connections")` | Single instance (section 7). |
| Folder sync | `WindowGroup(id: "sync", for: SyncSessionID.self)` | One window per sync session (section 9.3). Opened through `MainWindows.onOpenSync`, never at launch and never restored. Closing it ends the session. |
| Settings | `Settings` | DS 18.1. |
| Onboarding | `Window("Welcome", id: "onboarding")` | Opened on first launch and from Help. |
| Help | `Window("CleanerFiles Help", id: "help")` | Single instance, opened from the Help menu (section 9.12). |
| Activity | `Window("Activity", id: "activity")` | Single instance, opened with Window › Activity (section 9.11). |
| Command palette | Not a scene: a child `NSPanel` of the main window that opened it. | Section 9.10. |

An `NSApplicationDelegate` adaptor handles what SwiftUI scenes cannot: `applicationShouldTerminateAfterLastWindowClosed` returns false; `applicationShouldTerminate` returns `.terminateLater` while the quit confirmation for active transfers or pending remote-edit uploads is open (architecture.md section 2 rule 5); URL-scheme events from the extensions (section 12); the Dock progress indicator; and a click on the Dock icon while the windows are hidden until the transfers finish. It also owns `AppEngine`.

### 1.3 View and controller hierarchy

```mermaid
flowchart TD
  App["CleanerApp (SwiftUI App)"] --> Cmds["AppCommands (SwiftUI Commands: menu bar)"]
  App --> MW["MainWindowView (SwiftUI, one per WindowModel)"]
  MW --> TB["Toolbar (SwiftUI .toolbar)"]
  MW --> SB["SidebarView (SwiftUI List, sidebar style)"]
  MW --> INS["InspectorView (SwiftUI .inspector)"]
  MW --> SH["Sheets and alerts (SwiftUI)"]
  MW --> CAR["ContentAreaRepresentable (NSViewControllerRepresentable)"]
  CAR --> CSV["ContentSplitViewController (AppKit, vertical NSSplitViewController)"]
  CSV --> PAV["PaneAreaViewController (AppKit NSSplitViewController, 2 items)"]
  CSV --> BP["Bottom panel slot: NSHostingController of BottomPanelView (SwiftUI)"]
  BP --> TRT["TransfersTableRepresentable -> TransfersTableController (NSTableView, PaneUI)"]
  BP --> TERM["TerminalRepresentable -> SwiftTerm view (AppKit, TerminalUI)"]
  PAV --> P1["PaneViewController first"]
  PAV --> P2["PaneViewController second"]
  P1 --> TS["TabStripView (AppKit)"]
  P1 --> PB["PathBarViewController (AppKit NSPathControl + badge button)"]
  P1 --> BN["Banner slot: NSHostingController (SwiftUI)"]
  P1 --> FV["File view container"]
  P1 --> ST["StatusBarView (AppKit text field)"]
  FV --> LV["ListViewController (NSTableView)"]
  FV --> CV["ColumnViewController (one NSTableView per column)"]
  FV --> IV["IconViewController (NSCollectionView)"]
  FV --> SV["State view slot: NSHostingController (SwiftUI)"]
  MW -. "child panel" .-> PAL["PalettePanel (NSPanel + NSGlassEffectView + NSHostingView)"]
```

Only one of the three file view controllers exists per pane at a time. Each brings its own scroll view, and changing the view mode removes the old controller with its scroll view as a whole, adds the new one, and re-applies selection and scroll anchor from the model. **The `documentView` of a populated table is never replaced**: in spike S14 that call twice did not return and grew to 9.4 GB. The trigger is unknown; a memory-capped regression test guards the switch (roadmap task `M4-T08`).

The bottom panel is made when first shown and keeps its height while hidden. In a window too low for both, the panel gives way so that the panes keep 160 pt (321 pt stacked), by a non-required constraint: `minimumThickness` on the pane area item made AppKit loop in layout.

### 1.4 State ownership

All UI state lives in `@MainActor @Observable` classes in `AppCore`. Views and controllers hold no state that must survive their own destruction. Type sketch (not production code; a comment that starts with a roadmap task marks what that task still has to build):

```swift
@MainActor @Observable final class WindowModel {       // one per main window
    let id: WindowID
    let panes: (first: PaneModel, second: PaneModel)
    var activePane: PaneSide                           // .first or .second
    var layout: PaneLayout                             // .sideBySide (default), .stacked, .single
    var onCloseRequest: (() -> Void)?                  // asks the window to close, which it may refuse
    var visiblePanes: [PaneSide] { get }
    func switchPane()
    func closeTab(at index: Int, in side: PaneSide)
    func moveTabToOtherPane(at index: Int, from side: PaneSide)
    var showsHiddenFiles: Bool                         // kept in the arrangement of every tab's listing
    var showsTabBar: Bool                              // Show Tab Bar, also with one tab
    var density: Density                               // .compact, .regular (default), .comfortable (DS 8.4)
    var listTextSize: Int                              // points, default 13; a value outside 10...18 (DS 5) is clamped
    var bottomPanel: BottomPanelState                  // M2-T20: hidden, or .transfers / .terminal, plus height
    var sidebarVisible: Bool                           // M1-T16
    var hasRoomForSidebar: Bool                        // set by the shell; hidden regions are skipped
    var hasRoomForInspector: Bool                      // set by the shell
    var sidebarHasFocus: Bool                          // follows the focus, and setting it moves the focus
    var hasSheet: Bool                                 // a sheet or an alert hangs on the window (section 3.3)
    let recentFolders: RecentFolders                   // shared by all windows, the last 10, not stored
    var inspectorVisible: Bool                         // M4-T10
    func perform(_ command: Command)
    func state(of command: Command) -> CommandState
}
@MainActor @Observable final class PaneModel {
    private(set) var tabs: [TabModel]                  // never empty
    private(set) var selectedTab: Int
    func addTab(_ tab: TabModel)                       // at the end, and selects it
    func selectTab(at index: Int)
    func moveTab(from source: Int, to destination: Int)
}
@MainActor @Observable final class PaneFolder {        // one per pane: lists its visible tab, watches and refreshes it
    private(set) var summary: PaneSummary              // state, counts, selected size, free space, note: for the status bar
    var isAppActive: Bool
    func windowBecameKey()
    func path(typed text: String) async throws -> VFSPath
}
@MainActor @Observable final class TabModel {
    private(set) var location: Location                // from VFS
    private(set) var history: NavigationHistory        // back and forward stacks, 100 entries each
    private(set) var visit: Int                        // raised by every navigation, also one to the same place
    var viewMode: ViewMode                             // .list (default), .columns, .icons
    var sort: SortDescriptor; var columns: [ColumnSpec]
    var foldersFirst: Bool
    var filter: String?                                // Filter in Pane text
    let listing: ListingModel
    var selection: Selection
    var scrollAnchor: FileName?                        // name of the top visible row
    var capabilities: Capabilities?                    // set by whoever lists the folder; nil after a change of location
    func navigate(to location: Location)
    func goBack(); func goForward(); func goToEnclosingFolder()
}
struct Selection { var names: Set<FileName>; var anchor: FileName?; var focusRow: FileName? }
struct HistoryEntry { var location: Location; var scrollAnchor: FileName?; var selection: Selection }
@MainActor final class ListingModel {                  // not @Observable: see below
    private(set) var state: ListingState
    private(set) var isRefreshing: Bool
    var rows: ListingRows { get }
    var entries: [Entry] { get }                       // storage, arrival order
    var order: [Int32] { get }                         // display order after sort and filter
    var arrangement: ListingArrangement
    var changes: AsyncStream<ListingUpdate> { get }    // a new stream on every read
    func list(_ directory: VFSPath, on fileSystem: any FileSystem)
    func refresh(); func reload(); func stop()             // reload: the user's own request, also lists a lost server again
    func connectionStateChanged(_ state: ConnectionState)
}
enum ListingState { case idle, loading, partial(count: Int), loaded, error(VFSError), disconnected(DisconnectReason) }
enum ListingChange {
    case reset, inserted(IndexSet), refreshed(removed: IndexSet, inserted: IndexSet, updated: IndexSet), stateChanged
}
// A change with the rows it leads to: a consumer can be behind the model.
struct ListingUpdate { let change: ListingChange; let rows: ListingRows; let state: ListingState; let isRefreshing: Bool }
struct ListingRows { let entries: [Entry]; let order: [Int32]; let indexByName: [FileName: Int32] }
struct ListingArrangement { var sort: SortDescriptor; var foldersFirst: Bool; var showsHiddenFiles: Bool; var filter: String? }
struct PaneCondition { var paneState: PaneState { get } }  // its fields are the inputs listed in section 2.2
enum PaneState {
    case notConnected, connecting, loading, loadingMore(count: Int), content, refreshing, emptyFolder, noResults
    case accessNeeded, error(VFSError), reconnecting(attempt: Int?), waitingForService, offline, disconnected
}
```

```mermaid
classDiagram
  class WindowModel {
    id
    activePane
    layout
    paneSplit
    sidebarVisible
    inspectorVisible
    keyFocus
    bottomPanel
  }
  class PaneModel {
    tabs
    selectedTab
  }
  class TabModel {
    viewMode
    sort
    columns
    filter
    scrollAnchor
  }
  class NavigationHistory {
    back
    forward
  }
  class HistoryEntry {
    location
    scrollAnchor
    selection
  }
  class Location {
    fileSystem
    path
  }
  class ListingModel {
    entries
    order
    changes
  }
  class ListingState {
    <<enumeration>>
    idle
    loading
    partial
    loaded
    error
    disconnected
  }
  class Selection {
    names
    anchor
    focusRow
  }
  WindowModel "1" *-- "2" PaneModel
  PaneModel "1" *-- "1..*" TabModel
  TabModel "1" --> "1" Location : current
  TabModel "1" *-- "1" NavigationHistory
  NavigationHistory "1" *-- "*" HistoryEntry
  HistoryEntry "1" --> "1" Location
  TabModel "1" *-- "1" ListingModel
  ListingModel "1" --> "1" ListingState
  TabModel "1" *-- "1" Selection
```

App-wide models, also in `AppCore`, one instance each: `TransferQueueModel`, `PreparedTransfersModel`, `PromptCoordinator`, `ConnectionListModel`, `RemoteEditRegistry`, `QuickLookCache`, `SettingsModel`, `KeyBindingTable`, `ErrorPresenter`, `SyncSessions` (the open sync windows, each a `SyncSessionModel`; `MainWindows` creates it when there is an engine). `AppEngine` owns the engine client, the queue model and the router and asks for the queue at launch; `QuitGate` and `EjectModel` follow the queue model. One `EngineEventRouter` receives every event from `EngineClient` and forwards it to the model that owns that state. Connection states, connection notices and the state of the engine itself are in `ConnectionStates`, from which the panes also learn that they wait for the background service. The router tells the listings of a connection when its state changes. When the engine has gone, it disconnects every open connection and its listings. Listings on the Mac keep their rows; one that failed with the engine is read again when the engine is back.

How views observe: SwiftUI views read `@Observable` models directly. AppKit controllers use `withObservationTracking` for low-volume properties (view mode, sort, density). Listing changes do not go through observation, because the data source needs each insert exactly once and in order: the file view controller consumes `ListingModel.changes` in a task that it owns, that does not keep it alive and that ends with it.

### 1.5 Command flow

Every user action that is not plain text editing is one value of the `Command` enum in `AppCore`. The menu bar, toolbar, shortcuts, context menus, command palette, VoiceOver custom actions and the URL scheme all produce a `Command`; none of them calls a model method directly.

```swift
enum Command: Hashable, Sendable {
    case newWindow, newTab, newFolder, newFile, open, quickLook, copyToOtherPane, moveToOtherPane
    case rename, batchRename, duplicate, getInfo, trashOrDelete, deleteImmediately, switchPane, reload   // ... one case per item of section 3.1
    case setViewMode(ViewMode), sortBy(SortKey), setLayout(PaneLayout)
    case go(Location), connect(ConnectionID), runSyncPreset(SyncPresetID)
    var id: String { get }                 // stable identifier, e.g. "file.copyToOtherPane"; used for bindings
}
struct CommandState { var disabledReason: DisabledReason?; var isChecked: Bool; var isEnabled: Bool { get } }
```

Dispatch:

1. The source resolves the target window. Menu items and the toolbar read the key main window's `WindowModel` through a SwiftUI focused value; file views and the palette already know their window.
2. `WindowModel.perform(_:)` handles window-level commands (layout, panels, new tab) and forwards the rest to the active pane's selected tab. Commands that need the other pane (Copy to Other Pane) read it from the window. Synchronise Folders… takes the folder of the first pane as the left side and that of the second as the right side, whichever is active; it and a sync preset begin a session in `SyncSessions`, which the UI shows through `MainWindows.onOpenSync`.
3. The standard Edit actions (`cut:`, `copy:`, `paste:`, `selectAll:`, `delete:`, undo and redo) stay ordinary responder-chain actions so that they keep working in text fields. File views implement them by translating to the matching `Command`. This is the only use of the responder chain for commands.
4. `WindowModel.state(of:)` is the single source for enabling, check marks and the "why disabled" text. It reads `Capabilities`, the connection state and the selection; it never looks at the backend type (architecture.md section 4.4). Items that do not apply are disabled, not hidden. `MenuBar` in `AppCore` says which command is in which menu. `perform` does nothing for a disabled command. A command that no task has wired yet is disabled as `notAvailableYet`. The reason is a case, not a text: the view that shows it takes the text from its String Catalog.
5. A command that changes files builds a `JobSpec` and submits it through `EngineClient` (section 9). A command never mutates the file system in the app process. The file commands are in `FileCommandsModel`, one per window: it fixes the items when the command starts, submits one job, and holds the open rename and the prompts. A delete is submitted only after its confirmation: always for Delete Immediately, for Move to Trash or Delete where the file system has no Trash, and for the items of a trash job that failed because their volume has none. Without known capabilities, and for results of a search, the command submits `trash`. A failed submit gives an alert and opens the transfer panel. The file commands are disabled while a name is edited; New Folder, New File, Duplicate and Rename also while results of a search show.

Undo: each main window has one `UndoManager` (20 levels, not persisted). When an undoable job completes, `AppCore` registers one undo action that submits the reverse job. Which operations are undoable (in v1, on the local file system only: move, rename and batch rename, move to Trash, new folder, new file, new symbolic link and attribute changes) and how the reverse job is built are decided in transfers.md section 17. Undo is disabled, not hidden, when there is no step or when the next one is not possible now; a step whose items are gone for good makes way for the next; `state(of:)` has the reason. A job that cannot be undone adds no step and leaves those before it; the move of promised files out of their staging folder (section 4.3) is one, because they would go back to a hidden folder. `UndoModel` holds the `UndoManager`, apart from that of the `NSWindow`, which the text fields and the rename editor use. The file view gives the two menu items their titles when AppKit validates them ("Undo Move of 3 Items"). With the focus outside a file view the items belong to the window and its texts.

### 1.6 State restoration

- Each main window's `WindowID` is the scene value. SwiftUI's own scene restoration is off: it brings back the frames but not the scene values (macOS 27.2.1). `AppCore` stores and restores the windows, whatever System Settings says about closing windows when quitting.
- `AppCore` writes a Codable `WindowSnapshot` per window to `UserDefaults` under `window.<WindowID>`, 1 s after a change, together with all changes in that second: the frame, layout, active pane, split position, density, text size, tab bar, hidden files and sidebar visibility, and for each tab its `Location` with a bookmark, view mode, sort, columns, the last 20 history entries of each direction, the scroll anchor (name of the top visible row) and up to 1,000 selected names over all its history entries. The windows open in the order in which they were last used, so that the same one is in front. The bottom panel's tab and height are stored too (optional, so that older snapshots open); the inspector follows with the task that adds it.
- A snapshot is deleted when its window is closed by the user. It is kept on quit, which also writes the last changes.
- On launch `AppCore` opens one window per stored snapshot, or a new one when there is none. With "Two home folders" in the setting "New windows open with" it forgets the snapshots at launch and opens one new window. When launch arguments name the folders, the app opens one window with them, and restores and stores nothing.
- A restored tab is looked at only when it is first shown: until then its folder is neither read nor searched for. If the folder is gone, local-files.md section 10 says where the tab goes, and the status bar says why.
- Remote tabs restore in the Not connected state and connect only when the tab is first shown and the connection has "Reconnect automatically" on (DS 9.2). Restoring never raises a prompt sheet by itself (section 8). Until then the tab sends nothing to the engine, also when another tab has connected its server. Only the first show of a visit connects. Going to another folder of a server that is not connected connects it as the user's own request, so its questions come to the window.
- Not restored: sheets, the palette, Quick Look, filter text, terminal scrollback, in-progress inline rename. The transfer queue is restored by the engine from its journal, not by the UI.

## 2. Pane model

### 2.1 Layout, active pane, tabs, history

- Layouts: side by side (default), stacked (first pane above second), and single (only the active pane is visible; the other keeps its state). View › Pane Layout has the three items; Single Pane has a shortcut (section 3.1). In single layout, Switch Pane shows the hidden pane instead.
- Divider behaviour, minimum widths and the collapse order at narrow widths are in DS 2 and DS 21. In stacked layout the minimum pane height is 160 pt.
- Active versus inactive: visual treatment is DS 7. The active pane is defined in section 3.4.
- Each pane has one or more tabs. A tab owns its location, history, view mode, sort, columns, filter, listing and selection. The tab strip is hidden while a pane has one tab unless View › Show Tab Bar is on. Closing the only tab of a pane asks the window to close and keeps the tab, because the window may refuse. After another tab is closed or moved away, the selected tab stays selected; if it was the one removed, the tab that takes its place is selected, or the last tab. A tab moved to the other pane is added at the end and selected there, and the active pane does not change. A pane's only tab cannot be moved to the other pane. Tabs can be reordered, moved to the other pane, and dragged out to a new window (DS 6.2).
- History: `navigate(to:)` cancels any listing in flight, pushes the current location with its scroll anchor and selection onto the back stack and clears the forward stack. Back and Forward restore location, scroll anchor and selection. Going to the enclosing folder selects the folder just left. Each stack is capped at 100 entries. At the root of a file system, Enclosing Folder does nothing. Navigating to the current location also adds an entry.

### 2.2 Listing lifecycle

`ListingState` values and what moves between them:

| State | Meaning | Leaves when |
|---|---|---|
| `idle` | No listing requested yet (new or restored tab). | The tab becomes visible: `list` is called. |
| `loading` | `list` called, no batch received. | First batch (`partial`), end of stream (`loaded`), failure (`error`), connection loss (`disconnected`). |
| `partial(count)` | At least one batch applied, stream still open. | End of stream, failure, connection loss. |
| `loaded` | Stream finished. A refresh keeps this state and sets `isRefreshing`. | Navigation, failure of a refresh, connection loss. |
| `error(VFSError)` | The listing failed. | Try Again, navigation. |
| `disconnected(reason)` | The connection is not usable: the pool says so, or the listing failed with `connectionLost`, `hostNotFound` or `connectionRefused`, whichever comes first. `entries` keeps the last listing. | `connectionStateChanged` to `connected`: the pane re-lists. `list`, which Reconnect, Connect and Reload call. A refresh does nothing for a server; a local folder, which is disconnected only when the engine has ended, is listed again. |

A failure or a connection loss keeps the rows that are shown. Batches that were read but not applied yet (at most about 50 ms of them) are dropped, because the folder is listed again anyway.

`TabModel.sort`, `foldersFirst` and `filter` are the source and are copied into `ListingModel.arrangement`; other code writes only `arrangement.showsHiddenFiles`. A change of location clears the filter and leaves the listing idle and without rows; whoever shows the tab then calls `list`.

The designed pane state (DS 9.2, mockup [03-pane-states.html](design/mockups/03-pane-states.html)) is a pure function (`PaneCondition.paneState` in `AppCore`) of `ListingState`, `isRefreshing`, the location's file system, the pool's connection state (architecture.md section 6), the entry count, the visible count, whether a filter is set, whether macOS privacy protection blocks the folder, and whether the engine has not answered for 1 s:

| Designed state | Condition |
|---|---|
| Not connected (restored tab) | `idle` and the tab's connection has no session: it was not connected in this run, or it ended by a user disconnect or the idle timeout. |
| Connecting | `idle`, `loading` or `disconnected`, and connection state `connecting`; or an SMB share is being mounted for this pane (section 7). |
| Loading | `loading` and the connection is `connected` or the location is local. Skeleton rows appear after 150 ms. |
| Content, with "Loading… N items so far" in the status bar | `partial(count)`. The count is of every entry read so far, hidden ones and those that a filter leaves out included, so the number of items after the end can be lower. Rows are usable: selection, type-select and commands work. |
| Content | `loaded`, visible entry count above 0. |
| Refreshing | `loaded` with `isRefreshing`. |
| Empty folder | `loaded`, 0 visible entries and no filter or search, or 0 entries at all. A folder with only hidden files counts as empty. |
| No results | `loaded`, entries exist but the filter or search matches none. |
| Access needed | `error(.permissionDenied)` on a local location that LocalFS reports as blocked by macOS privacy protection (detection is in local-files.md). |
| Error (folder) | Any other `error`, and `idle` or `disconnected` with any other `failed` reason of the connection, for example a rejected password, host key or certificate. Cancel in the host-key sheet counts as a rejected key. |
| Reconnecting | `idle` or `disconnected`, and connection state `reconnecting(attempt)`. Also shown for remote panes after an engine crash until the engine is relaunched by the next request (architecture.md section 2 rule 6). |
| Waiting for the background service | A request or `hello` has had no answer for 1 s after the app start or an engine crash. The relaunch can take up to about 11 s when the engine ended soon after its start (architecture.md section 5.1). The pane keeps its rows and shows a spinner with this text in the status bar; it is not an error before the 15 s `hello` timeout. Only for a pane on a server. |
| Offline | `idle` or `disconnected`, and the reason is `failed` with a lost connection or an unreachable server: `connectionLost`, `timedOut`, `serverBusy`, `hostNotFound` or `connectionRefused`. The last rows stay, dimmed. Without any, as after a first connect, the pane shows the view of Not connected under the banner. |
| Disconnected | `disconnected` and the reason is a user disconnect or the idle timeout; or `idle` or `disconnected` and the attempt, or its question for a secret, was cancelled (`failed(cancelled)`). |

Refresh triggers are those of architecture.md section 7.1: after any job that touched the folder, on Reload, and when a pane becomes active after 30 s as inactive. Local folders also refresh from FSEvents through `LocalFS`. Esc or ⌘. while a folder is read, also when a part of it is shown, or during Connecting cancels the stream and returns to the previous location, back or forward in the history (`TabModel.cancelLoading`). A second one right after it does not return to the cancelled folder. Esc first closes an open filter, then ends a search, then cancels a loading (`TabModel.cancel`). With nothing to cancel, the key goes on to the next responder.

What a connection state is called is decided in one place, `ConnectionState.paneState` in `AppCore`, which the pane, the badge, the sidebar and the banner use. A pane asks nothing about a folder on a server that is not connected: no listing, capabilities, free space or typed path, and no refresh after 30 s. When the connection is there, the pane reads a folder that was never read or that had an error, and the router starts again what was interrupted. Reload then connects first. Esc while connecting returns to the previous folder and disconnects, unless another open tab is on that connection, and never connects an earlier folder on another closed server, which shows Not Connected; Back and Forward do connect. With no earlier folder, or with rows from before, the tab stays and is disconnected. While a server is not connected, New Folder, New File, Rename, Duplicate, Move to Trash and Delete Immediately are disabled. Not Connected and Disconnected share one view: why there is no connection, Connect (prominent, without a key, so that Return stays with the field or file view that has the focus) and the ⌘K hint; without Connect for a connection that is not saved. Connecting has a spinner, the name and Cancel; the current step is not shown, as the engine does not report it.

### 2.3 View modes

| Mode | AppKit class | Notes |
|---|---|---|
| List (default) | View-based `NSTableView` with self-drawn cells, flat, in its own `NSScrollView` | `usesAutomaticRowHeights` off; one fixed `rowHeight` from density and text size (DS 8.4). Columns do not resize with the window; a wider set scrolls horizontally. No disclosure triangles in v1. `NSOutlineView` is reserved for tree expansion in a later version. |
| Columns | A horizontal `NSScrollView` holding one single-column `NSTableView` per folder level, plus a preview column | Each column has its own `ListingModel`, so each loads and fails independently (DS 9.1). `NSBrowser` is not used (section 14, D2). See "Column view" below. |
| Icons | `NSCollectionView` with `NSCollectionViewFlowLayout` and a fixed `itemSize`, in its own `NSScrollView`. A layout with computed frames was no faster in S14. | Local items show Quick Look thumbnails generated for visible items only; remote items show type icons (section 6). |

All three share one data source object per listing (`ListingDataSource`), the selection model, drag and drop, the context menu, type-select, inline rename, Quick Look and the pane states.

The context menu (DS 9.1; its commands are `MenuBar.contextGroups`) opens with a right click, Control-click, ⌃↩ and VoiceOver's show-menu action. It first makes the pane active and, in column view, its column. On a row that is not selected it selects that row, on a selected one it keeps the selection, and on empty space it clears it and shows the menu of the folder, also over the state view of an empty folder. On a scroller or on the preview of a file it does nothing. On the row ".." only Open is enabled. Items show no key equivalents, and disabled ones stay in the menu.

Column view:

- The columns follow from the tab (`TabModel.folderColumns`): one for each folder from the root of the file system to `location`, and one for the selected item when that is a single folder. A single selected file has the preview column instead, with its thumbnail (for a server the icon of its type), name, kind, size and dates.
- `location`, `listing` and `selection` of the tab are those of one column, the active one, so every command, the path bar and the status bar work as in list view. The table of that column has the focus. In a column before it the folder of the next one is selected.
- Moving to another column, with → and ← or a click in it, is a navigation with an entry in the history. It takes over the listing that the column has, so no rows are read before they show. → selects the first item of a column in which nothing is selected, when the whole folder has been read; in an empty folder it selects nothing, also when an item appears there later. A column before that of the tab's folder scrolls to its selected folder while it is read for the first time, until the user scrolls it.
- `PaneFolder` lists the active column as it does the folder of any tab, and `ColumnListings` the others: each has a watcher of its own while the pane shows, unless the volume has to be polled. The sort order, hidden files and Reload are for every column, and the filter for the active one.
- A column shows its own spinner and its own error text, below the rows that were read before the error. A folder is read only when it has been selected for 100 ms, and a thumbnail made only then too, so that an arrow key that is held down does not start one for every row. The state views of the pane, with their buttons, are for the other view modes, except those of the connection itself (section 5).
- A column is 190 pt wide at first and at least 100 pt. After a change of the columns the view scrolls to the last one; after a click only when the time for a double-click has passed, and never while a divider is dragged, so that what is under the mouse stays there.

Icon view:

- The icons are 48, 64 (default), 96 or 128 pt. Bigger and Smaller step through these sizes in icon view, and through the text sizes in the other views. The size belongs to the window and is stored with it. The name has two lines and keeps its end; its text is 1 pt smaller than that of the list.
- ← and → move by one item, also from line to line, and ↑ and ↓ by a line (`TabModel.lineLength`). ↓ goes to the last item when there is none right below. ⇧ and ⌥ work as in the list, with all four arrows.
- A click on an item follows the rules of `Selection`, because `NSCollectionView` has others for ⇧. A drag from an empty place is left to AppKit.
- Thumbnails are made for the visible local files, eight at a time, once scrolling has settled. Until then, and for folders and files without one, the item shows its icon. A file whose content is only in iCloud has none, because making it would download the file.
- When another width or size changes the number of items in a line, the item that was at the top stays in the top line.

Parent folder row (View › Show Parent Folder Row, off by default): list and icon view then begin with a row "..", unless the tab is at the root of its file system or shows results of a search in Subfolders or of a tag. A search in This Folder and a filter keep it. It is no entry of the listing. `WindowModel.hasParentRow` decides whether it is there, and only `ListingDataSource` knows that a row is then one more than the place in `order`. A state view begins below it. A change of the setting reloads the rows, lists nothing, and keeps the selection and the scroll position. The row is never a scroll anchor.

### 2.4 Columns, sorting, grouping, hidden files, folder sizes

- Columns: the set, order and widths in DS 9.1. They are stored per tab and the last-used set is remembered per location type (local, and each connection protocol) in `UserDefaults` as the default for new tabs. Backend extras come from `Entry.backendSpecific`; a column is offered only when the first batch contains its key. `nameIsUncertain` (legacy SCP) is not offered as a column.
- Sorting: keys are Name, Date Modified, Date Created, Size and Kind, ascending or descending. Name order is the natural order of local-files.md section 3 (numbers by value, case and diacritics ignored first), which is the English order in every system language. Ties fall back to name and then to `FileName.raw` bytes, so the order is total and stable. Missing sizes and dates sort after present ones when ascending. Sort keys are computed once per entry, and all sorting runs off the main actor. `localizedStandardCompare` in the comparison is too slow (about 1 s for 100,000 names, against 0.17 s with precomputed keys).
- Grouping: the only grouping in v1 is "folders first" (default on, Settings › General). There is no Group By.
- Hidden files: a per-window toggle (default off). Hidden entries stay in `entries` and are left out of `order`, so toggling does not re-list.
- Folder sizes: the Size column shows a dash for folders. A size is calculated only on request (context menu Calculate Size, or the inspector's Calculate link), shown when ready, kept for the session and dropped when the folder is refreshed. The size comes from the engine request `measureTree(Location)` (architecture.md section 5; transfers.md section 23.1), which streams running totals and then the final size and item count; the cell and the inspector show the running total with a spinner until the final value arrives. Calculate Size is enabled for any folder on a connected file system, local or remote, and works on several selected folders by sending one request each, at most 2 at a time per connection. Navigating away, Esc or deselecting cancels the request. Calculate Size opens the inspector, which has the total; the Size column does not show it yet. The sizes are those of all windows (`FolderSizes`), and a walk stops when no window waits for it. A size is also dropped when a job has changed something in the folder. After a change during the walk the total is shown, but it can be calculated again. On a server, a folder that was opened through a symlink cannot be measured, because the engine would measure the link. A total that includes unreadable folders is shown with "at least".

- Cell texts: sizes use `ByteCountFormatStyle` in file style, with a dash (—) for every folder, packages included, and for an unknown size. Dates of today and yesterday, in the user's time zone, read "Today at 14:05" and "Yesterday at 14:05"; other dates use the abbreviated date and the short time; a date known only to the day is the day in the server's zone (for servers from UTC-10 to UTC+13), whatever the user's zone is, and shows no time; a missing date is a dash. Permissions read as `rwxr-xr-x`. A missing owner or backend value is a dash.

### 2.5 Selection, type-select, inline rename

- Selection is Finder-style (section 13, question 2; visuals in DS 8.1): the selection is the cursor. The model stores selected names, not row indexes, so selection survives sorting, batches and refresh. The table view owns interaction with the mouse; the controller copies the table's selection into `Selection.names` in `tableViewSelectionDidChange`, and re-applies names to row indexes after `.reset`. Names that are not in the rows stay selected while they can still arrive: the folder just left is selected when its row comes in a later batch. They are dropped with the first update, or baseline, whose state is `loaded` and that is not refreshing.
- Focus row: a separate keyboard position that moves without changing the selection, for non-contiguous keyboard selection (keys in section 3.1). It is drawn only in the active pane after it has been used.
- Model rules (`Selection`): selecting a row makes it the anchor. Toggling a row on, by ⌘-click or through the focus row, makes it the anchor; toggling a row off moves the anchor to the next selected row in display order, else to the one before it, and with nothing left selected there is no anchor. Toggling leaves the focus row where it is. Extend replaces the run of selected rows that holds the anchor with the run from the anchor to the target in display order and keeps the other selected runs; names that are not listed are dropped. Without a selected anchor it starts at the last selected row, and with no row selected at the first row, and that row becomes the anchor. Selecting and extending clear the focus row, in the table too. An unused or no longer listed focus row starts one row beyond the edge of the selection in the direction of movement, or at the first row (down) or last row (up) when no selected row is listed. It stops at both ends of the list. Mouse selection belongs to the table view, whose result is copied into `Selection.names`; the controller derives the anchor by the same rules. ⇧-click and ⇧-drag are the exception: the controller answers `tableView(_:selectionIndexesForProposedSelection:)` with the result of Extend, because the table keeps its own anchor as a row number, which is another row after a batch, a re-sort or a selection set by code.
- Arrow keys (`Selection.move` and `extend`): ↑ and ↓ select, and ⇧↑ and ⇧↓ extend to, the row one step from the end of the run that holds the anchor; the end that is not the anchor, because it moved last. With no row selected it is the first row (down) or the last row (up). They are not left to the table, which goes on from the row that it has itself selected last. Select All makes the first row the anchor. A key that chooses a row or moves the focus row ends the wait for a scroll position from the history. Toggling a focus row that is no longer listed does nothing.
- Parent folder row: it is never in `Selection`. `TabModel.isAtParentRow` says that the keyboard is there; the selection is then empty and the row has the ring of the focus row. ↑ from the first item reaches it, in icon view also ↑ from the item right below it and ←, and in an empty folder either arrow. ↓ leaves it for the item right below; ⇧ and ⌥ with an arrow never reach it. A click does the same as the arrow, and with ⌘ or ⇧ it does nothing. A double-click, or Return or ⌘↓ at the row, does what Enclosing Folder does. Every second click of a quick series goes up one folder, and the clicks in between do nothing, so that the folder that was left stays selected.
- Type-select is implemented by `PaneUI`, not by `NSTableView`'s built-in type select. Typed characters collect in a buffer that resets after 1 s without a key. The first entry in display order whose folded name (case and diacritics removed, computed with the sort keys) starts with the buffer becomes the selection and is scrolled into view; without such an entry nothing changes. The time is that of the key events. A space typed within that second belongs to the text; otherwise Space is its shortcut. A navigation, a click and every other key that does something empty the buffer. The comparison is by code points, so a Thai or Hindi letter finds a name in which a vowel sign follows it. It works in every view mode and during `partial`.
- Inline rename: Rename on one selected item starts editing in the name cell with the name without its extension selected. Return commits, Esc cancels, and clicking elsewhere commits. Before submitting, `AppCore` rejects an empty name, a name containing `/` or NUL, and a name that already exists in the listing (compared using `Capabilities.caseSensitive`), and then calls `makeName` on the pane's file system (architecture.md section 4.3) to turn the typed text into a `FileName`; if that throws `nameInvalid` the name is rejected too. In each case the field stays in edit mode with an inline message. Every other place where the user types a name uses the same checks and `makeName`. New Folder and New File take the first free name (`untitled folder`, `untitled folder 2`). When the job has succeeded and the row is listed, the new item is selected, and a new folder starts the inline rename, unless the tab has navigated, its pane is not active or another rename is open. The editor is one view that lies over the name; it follows the item through every change of the rows and ends without a job on Esc, another tab, folder or view mode, or when the row is filtered out or no longer listed. Return during the composition of an input method does not commit. A click elsewhere commits first; after a refused name a click into another column does nothing. Commit submits a `JobSpec` with the `renameBatch` operation and one pair. The row keeps the old name with a spinner accessory (a still symbol with Reduce Motion) until the job finishes or is no longer in the queue; on success the selection follows the new name; on failure the error is presented (section 11.3). Changing the extension is not confirmed. The name is compared with every entry of the listing, also hidden and filtered ones, by canonical Unicode form, and without regard to case unless `caseSensitive` is true. A change of only the case of the same item is allowed. An unchanged name closes the editor without a job. A name committed before a navigation is still submitted.

### 2.6 Data source strategy for 100,000 entries

A manual data source is used, not `NSTableViewDiffableDataSource`: building and hashing a 100,000-identifier snapshot for every batch costs more than the whole frame budget.

- Storage: `entries` in arrival order; `order` is a permutation of indexes after sort and filter; `indexByName` maps `FileName` to storage index. All three are built off the main actor and handed over complete; growing `indexByName` on the main actor alone cost up to 19 ms.
- Cells draw their text and icon themselves in one view per cell, without `NSTextField` or `NSImageView` subviews. A batch is applied with `insertRows`, which leaves the cells of the other rows as they are; in S14 this was as fast as rewriting the visible cells. Cells are rewritten in place, in every row view that exists, for the `updated` rows of a refresh, after a change of density or text size, and when a local icon arrives.
- Row and cell reuse: cells come from `makeView(withIdentifier:owner:)`, one identifier per column. Configuring a cell reads only the `Entry` and caches; it never touches the disk. Icons come from a cache keyed by content type; real local file icons and thumbnails load asynchronously for visible rows and are applied if the row still shows the same name. The first lookup for a content type (its description and its icon) happens on the main actor; after that the caches answer. Types that the system does not know, packages excepted, share the icon of plain data, which looks the same. A local file's icon is drawn once off the main thread, at the size, scale and appearance of the list, before it is shown: the system decodes an icon at its first draw, and without this a folder of apps blocked the main thread for 165 ms. The image itself stays the system's, because icons differ between light and dark.
- Appending a batch: (1) off the main actor, compute sort keys for the batch, sort it, and merge it into a copy of `order` (a linear merge of two sorted runs), producing the new `order` and the `IndexSet` of inserted display rows; (2) on the main actor, replace `order` and emit `.inserted(indexSet)`; (3) the controller calls `insertRows(at:withAnimation: [])` inside `beginUpdates`/`endUpdates`. `reloadData` is never called for a batch. If a variant reports growth with `noteNumberOfRowsChanged` instead, it must call the scroll view's `tile()` afterwards, or the document height stays old.
- Coalescing: the first batch is applied as soon as it arrives. Later batches are merged together and applied at most once every 50 ms.
- Selection across batches: `NSTableView` shifts its selected row indexes on `insertRows`; the model's names are unaffected.
- Scroll position across batches: if the scroll view is at the top it stays at the top. Otherwise the controller records the name and on-screen offset of the top visible row before the update and scrolls to restore that offset after it, so rows inserted above the viewport do not move what the user is looking at. The table's header overlays the clip view: the top of the list is at y = −28, not 0. If the top row is gone, the next visible row that is left keeps its offset. A scroll anchor from the history is scrolled to when its row has arrived and can be the top row, unless the user has scrolled first.
- Re-sort or filter change: compute the new `order` off the main actor, emit `.reset`, call `reloadData`, re-apply selection by name, and scroll the first selected row (or the previous top row if nothing is selected) back into view.
- Refresh: the new listing accumulates in a shadow buffer. On completion a name-keyed diff is computed off the main actor and applied as one `removeRows`/`insertRows` group, after which the updated rows are rewritten in place. If more than 5,000 rows change, `.reset` is used instead.
- Navigation: the controller takes the rows, the state and a new `changes` stream in one step, reloads once and then applies every update of that stream in order. Each navigation changes `TabModel.history`, also one to the same location. That makes the baseline stale at once: updates of the old folder that are still queued are dropped, nothing is written to the selection or the scroll anchor, and a new baseline is taken.
- `FileViewController` does all this for the list, for each column and for the icon view. Its `FileContentView` is the table or the grid.
- Icon view uses `insertItems(at:)` in `performBatchUpdates` for a change of at most 100 items only, which takes 1.3 ms in a folder of 100,000. A larger one is a `reloadData`, after which the selection is applied again: inserting the 14,000 items that a fast disk delivers at a time took up to 259 ms, and a reload takes at most 16 ms (`M4-T09`, M3). **Select All misses its budget** here too (section 2.7): 107 to 116 ms (median) on 100,000 items, against 65 ms in the list.

### 2.7 Performance targets

From architecture.md section 9: a 100,000-entry local folder shows its first rows within 100 ms and finishes within 2 s on an internal SSD; sorting happens off the main actor; nothing on the main actor performs I/O. UI budgets added here:

| Budget | Target | Spike S14 (M1, 16 GB, 85 Hz) |
|---|---|---|
| One listing batch of 1,000 rows on the main actor, list scrolled away from the top | p95 at most 33 ms, no single batch above 50 ms | p95 about 28 ms, maximum 40 ms (self-drawn cells) |
| One update of the transfers table | 8 ms | 5.9 to 7.4 ms with 7 visible rows; the margin is thin. The real view (`M2-T20`, shared Mac under load): 8 rows median 4.1 ms, 16 rows median 7.4 ms, p95 above 8 ms |
| Scrolling 100,000 rows | at most 1% of frames missed | none at 60 pt per frame, up to 6% at 600 pt |
| Re-sort of 100,000 entries | 300 ms | 95 to 168 ms |
| Select All on 100,000 rows | 50 ms | 36 to 38 ms |

The batch budget was 8 ms at first. **It is relaxed because no variant met it**; at 33 ms a batch costs about two frames at 60 Hz. With standard cells, single batches took up to 79 ms. Resizing the window with 100,000 rows loaded blocked the spike for 115 to 134 ms, above the 100 ms limit of [testing.md](testing.md) section 14.

The real view (`M1-T13`, off-screen window, same Mac): a batch takes p95 17 ms and at most 19 ms; a resize step 4.5 ms (median) and at most 38 ms; the longest block while loading or scrolling is 49 ms; releasing the old rows takes 4 ms after a batch and 16 ms for a new listing. **Select All misses its budget**: 65 ms (median) and up to 130 ms (roadmap section 9, gap 19). Under load from other builds single blocks rose above 100 ms, mostly waiting for the window server.

 Not measured: 60 and 120 Hz, a Retina display, a Mac with 8 GB, and the accessibility settings of section 10.

## 3. Keyboard model

### 3.1 Default shortcuts

This table is the complete default set ("CleanerFiles" preset). It is taken from DS 19.1, DS 8.1, DS 12.2 and DS 16.2, with the collisions in section 3.2 fixed. Where this table and DS 19.1 differ, this table is authoritative.

| Menu | Command | Default |
|---|---|---|
| App | Settings… / Hide / Hide Others / Quit | ⌘, / ⌘H / ⌥⌘H / ⌘Q |
| File | New Window / New Tab / New Folder / New File | ⌘N / ⌘T / ⇧⌘N and F7 / ⌃⌘N |
| File | Open / Edit in External Editor / Quick Look | ⌘↓ / F4 / Space, ⌘Y and F3 |
| File | Copy to Other Pane / Move to Other Pane | F5 / F6 |
| File | Prepare Copy to Other Pane / Prepare Move to Other Pane | ⇧F5 / ⇧F6 |
| File | Rename / Rename Items… / Duplicate | ↩ and F2 / ⌃⌘R / ⌘D |
| File | Extract Here / Extract to Other Pane / Open With / Share… | none |
| File | Get Info / Calculate Size / Move to Trash or Delete… | ⌘I / none / ⌘⌫ and F8 |
| File | Delete Immediately… | ⌥⌘⌫ |
| File | Close Tab / Close Window | ⌘W / ⇧⌘W |
| Edit | Undo / Redo | ⌘Z / ⇧⌘Z |
| Edit | Cut / Copy / Paste / Move Item Here | ⌘X / ⌘C / ⌘V / ⌥⌘V |
| Edit | Copy Path / Copy URL | ⌥⌘C / none |
| Edit | Select All / Select by Pattern… / Invert Selection / Deselect All | ⌘A / ⌃⌘A / ⇧⌘I / ⌥⌘A |
| Edit | Move Focus Row Up / Down / Toggle Focus Row | ⌥↑ / ⌥↓ / ⌥↩ |
| Edit | Toggle Focus Row and Move Down | none |
| Edit | Find / Filter in Pane | ⌘F / ⌥⌘F |
| View | as Icons / as List / as Columns | ⌘1 / ⌘2 / ⌘3 |
| View | Show Hidden Files / Bigger / Smaller | ⇧⌘. / ⌘+ (also ⌘=) / ⌘− |
| View | Show Parent Folder Row | none |
| View | Sort By items / Density items / Pane Layout: Side by Side, Stacked | none |
| View | Show Sidebar / Inspector / Transfers / Terminal / Tab Bar | ⌃⌘S / ⌥⌘I / ⇧⌘J / ⌃` / ⇧⌘T |
| View | Single Pane / Swap Panes / Equalise Panes | ⌃⌘P / ⌘U / none |
| View | Command Palette… / Customise Toolbar… / Enter Full Screen | ⇧⌘P / none / fn F (system) |
| Go | Back / Forward / Enclosing Folder | ⌘[ / ⌘] / ⌘↑ |
| Go | Switch Pane / Same Folder in Other Pane | ⇥ / ⌥⌘O |
| Go | Focus Next Region / Focus Previous Region | ⌥⇥ / ⌥⇧⇥ |
| Go | Home / Desktop / Documents / Downloads | ⇧⌘H / ⇧⌘D / ⇧⌘O / ⌥⌘L |
| Go | Go to Folder… / Recent Folders / Reload | ⇧⌘G / none / ⌘R |
| Server | Connect to Server… / Connections… / Disconnect | ⌘K / ⇧⌘K / ⌥⌘K |
| Server | Reconnect / Open Terminal Here / Favourite Servers / Sync Presets | none |
| Server | Synchronise Folders… | ⌃⌘Y |
| Server | Start Prepared Transfers / Transfer Lists | none |
| Server | Pause All Transfers / Resume All Transfers / Clear Completed | none |
| Window | Minimise / Zoom and tiling items | ⌘M / system |
| Window | Show Previous Tab / Show Next Tab | ⌃⇧⇥ / ⌃⇥ |
| Window | Move Tab to Other Pane / Move Tab to New Window | ⇧⌘M / none |
| Help | CleanerFiles Help / Keyboard Shortcuts | ⇧⌘? (system) / none |
| (context) | Open context menu for the selection | ⌃↩ |
| (context) | Cancel loading or a long operation | Esc and ⌘. |

Keys that depend on focus, not in the table above: in the Transfers table, Space pauses or resumes, ⌫ cancels or removes, ↩ reveals the destination, and → and ← expand and collapse a job. Copy to Other Pane, Move to Other Pane and the two Prepare commands work between folders on the Mac and on servers (else read-only, "Not connected" for either pane, or nothing selected; "not available yet" in an archive). They go through the same decision as a drop (section 4.4). So when the other pane shows a folder that is selected, or one inside it, an alert refuses the whole selection before anything is copied. Move works on one volume or inside one connection only: otherwise an alert says so and nothing is submitted, because folders would lose their extended attributes, tags, ACL and creation date. The other file commands are not limited to local folders; they follow `Capabilities` alone. Where `Capabilities.trash` is false, Move to Trash is called Delete… in the File menu and the context menu and asks first. In results of a search it is always Move to Trash, because they can be on other volumes. Pause All, Resume All and Clear Completed are disabled when there is no job for them. Open With lists the apps that open every selected item, the default one first and the rest by name. The system is asked once for each type of file, and again after the app was in the background. With more than 100 items, or none that all have in common, the submenu is empty. Open With and Share… take only items of this Mac. Copy URL gives one line for each selected item, or for the folder when nothing is selected: `file://` on this Mac, and on a server an address that Connect to Server reads, with the user and a port that is not the default one, but never a password. Implicit FTPS on a port other than 990 has no such address, so Copy URL is disabled there. Select by Pattern… opens a sheet with one field, where `*` stands for any text and `?` for one character; it compares whole names without regard to case, counts the matches as you type and as items arrive, and replaces the selection. Swap Panes exchanges the tabs of the panes, and the active side stays. A tab that moves keeps its history and selection, and a pane's only tab cannot move. Dragging a tab onto the other pane moves it there, and dropping it outside the window opens it in a new one. In the terminal, ⌘K clears scrollback, ⌘F finds in scrollback and ⌃⇥ cycles sessions. In the palette, ↑ ↓ move, ↩ runs, ⌘↩ runs in the other pane, ⌘1 to ⌘9 pick by position. F-keys need fn held when the keyboard is set to use them as media keys.

⇧⌘? is the system's own shortcut for opening the Help menu, so CleanerFiles Help has no key of its own.

### 3.2 Collisions with system shortcuts, and the fixes

The design spec's defaults were checked against the macOS default system shortcuts (Apple's published list of Mac keyboard shortcuts and the defaults in System Settings › Keyboard › Keyboard Shortcuts). Spike S14 compared the table with the system shortcuts, the symbolic hot keys and the Services menu of a Mac on macOS 27.2.1 and confirmed the fixes below. It used a US keyboard layout only. A fresh account was not checked.

`M1-T12` checked the menu shortcuts on the Swedish layout (macOS 27.2.1) by giving a test menu every combination of key and modifiers: each of them can be typed. macOS has a hidden shortcut of its own on ⌃⌘S (Show Sidebar); Finder uses the same keys for its sidebar.

Three characters have no key of their own on that layout. In the real menu bar (`M1-T16`) AppKit moves those shortcuts to the key in the same place and shows them there:

| Command | US layout | Swedish layout |
|---|---|---|
| Back | ⌘[ | ⌘Ö |
| Forward | ⌘] | ⌘Ä |
| Show Terminal | ⌃` | ⌃< |

**Open:** the events were synthetic, so nobody has pressed the keys, and Esc was left out.

| Design-spec default | Collides with | Fix |
|---|---|---|
| ⌃↑ / ⌃↓ move the focus row | Mission Control and Application Windows | ⌥↑ / ⌥↓ |
| ⌃Space toggles the focus row | Select previous input source | ⌥↩ |
| ⌃⌘D Single Pane | Look up the word under the pointer | ⌃⌘P |
| ⌥⌘M Move Tab to Other Pane | Minimise all windows of the front app | ⇧⌘M |
| ⌃F6 / ⌃⇧F6 said to cycle the window's focus regions | System ⌃F6 moves focus to a floating window; it does not cycle regions inside a window | New commands Focus Next Region ⌥⇥ and Focus Previous Region ⌥⇧⇥ |

Two more findings of S14:

- ⇧⌘M also belongs to the system service "Open man Page in Terminal", which is offered only while the focused view provides plain text to Services. The shortcut stays; **file views never offer plain text to Services** (`validRequestor(forSendType:returnType:)` returns nil for text types and for the old pasteboard names of text, such as `NSStringPboardType`).
- SwiftUI's `TextEditingCommands` and `InspectorCommands` are not adopted, because their menu items bring shortcuts of their own.

Contextual reuse that is intended and not a collision: ⌘K (Connect to Server, or clear scrollback when the terminal has focus), ⌘F (search, or find in scrollback), ⌃⇥ (next tab, or next terminal session).

### 3.3 Presets and customisation

Three presets are selectable in Settings › Shortcuts:

- **CleanerFiles** (default): section 3.1.
- **Finder-like**: the Cleaner preset without the bare function keys F2 to F8.
- **Commander-like**: the Cleaner preset with these changes.

| Command | Commander-like binding |
|---|---|
| Copy / Move / New Folder / Delete | F5 / F6 / F7 / F8 (unchanged from default) |
| Switch Pane | ⇥ (unchanged) |
| Toggle Focus Row and Move Down | Space and Insert (the Help/Insert key on extended keyboards) |
| Quick Look | F3 and ⌘Y (Space is no longer Quick Look) |
| Open | ↩ as well as ⌘↓ |
| Rename | F2 only |
| Enclosing Folder | ⌫ as well as ⌘↑ |

The selection model is the same in every preset (section 13, question 2). In the Commander-like preset Space marks the row at the focus row and moves the focus row down, so repeated Space marks consecutive rows and ⌥↓ skips one. Before the focus row has been used, the first Space starts at the last selected row, which stays selected, or marks the first row when nothing is selected. At the last row the focus row stays. A plain arrow key still replaces the selection, as in Finder. A cursor-and-marks mode is out of scope.

Storage: `UserDefaults` key `shortcuts.preset` holds `cleaner`, `finder` or `commander`; key `shortcuts.overrides` holds a dictionary from `Command.id` to an array of chord strings (for example `"ctrl+cmd+p"`; an empty array means unbound). The effective table is the preset overlaid with the overrides, built by `KeyBindingTable` in `AppCore` and held as `SettingsModel.shortcuts`, which the menus, the file views, Quick Look and the Help read. A menu item has only the first chord of its command. The file view finds the others and calls `WindowModel.perform`, as the menu does; that hands New Window, Connections, Settings and the two Help commands to the app through `onAppCommand`. An override takes its chords from the commands that have them in the preset. The overrides stay when the preset changes. What is stored and does not fit is left out. Restore Defaults deletes the overrides and goes back to the CleanerFiles preset. `ShortcutsModel` records: a chord that is already used shows the conflict inline (DS 18.1) and replaces on confirmation.

These cannot be recorded: chords reserved by the system (section 3.2, left column, plus ⌘Tab, ⌘Space, ⌘Q, ⌘H and ⇧⌘? of the Help menu), the keys of items that macOS puts into the menus (⌥⌘T, ⌃⌘F, ⌃⌘Space, ⌥⌘W and ⌥⇧⌘V), characters without ⌘ or ⌃ or that cannot be stored as text, and arrow keys alone or with ⇧. These commands keep their shortcuts, and no other command can take them: Hide, Hide Others, Quit, Undo, Redo, Cut, Copy, Paste, Select All and Minimise, whose menu items macOS provides, and Cancel. Text fields and sheets use the same keys. On a layout such as the Russian one, the Latin character that the key types with ⌘ is recorded. A key that is held down is recorded once, and its repeats do nothing. Another preset ends the recording.

**Open:** a conflict with a key that AppKit has moved (section 3.2), such as ⌘Ö for Back on a Swedish layout, is not found, because no API tells the moved key. Both menu items then show it. Of ⇧ and a sign, the sign without ⇧ is recorded, as in the table above, and the other reading (⌘+ for ⇧⌘= on a US keyboard) is looked up for conflicts too.

How bindings reach commands: chords with ⌘ or ⌃, and function keys, are installed as menu key equivalents. Bare keys (⇥, Space, ↩, ⌫, arrows, Insert) and ⌥-arrow chords are looked up in `KeyBindingTable` by the focused file view's `keyDown` (`FileTable`), which also performs any other chord that no menu has taken. Their menu items show the key for discoverability and are enabled only while a file view is first responder, so they can never fire while a text field has focus. ⌘ with an arrow or ⌫ also edits text, so those items are disabled while text is edited, and so are those with ⌃ and a letter. `WindowModel.menuState(of:)` applies both rules, from `keyFocus`, which the panes keep up to date.

While a sheet or an alert hangs on a main window, no command of that window can be given: the file view behind it still counts as focused, and ⌘⌫ in a password field would move files to the Trash. `WindowModel.hasSheet` comes from the window itself (`willBeginSheetNotification`, `didEndSheetNotification`), so it holds for every sheet. `menuState(of:)` then leaves only New Window, Connections… and the two Help items enabled, which open other windows, and those only with a key that no text field needs (`SettingsModel.menuStateElsewhere(of:)`). The Edit actions (Cut, Copy, Paste, Delete, Select All, Undo, Redo) are not commands of the menu: the text field of the sheet takes them, and a file view refuses them, because AppKit also looks for their target in the main window when the sheet has none. When another scene of the app has the keyboard, such as Help or the Connections window, there is no focused main window and the commands are disabled. Those that work without one follow the same rule as behind a sheet.

SwiftUI brings a menu in line with the app only when the menu opens, but AppKit compares a key with the items as they are. The application delegate therefore refreshes the menus before every key that an item can have, which leaves out letters and arrow keys by themselves.

### 3.4 Focus rules

- Focus regions of a main window, in cycle order: sidebar, first pane, second pane, bottom panel, inspector. Focus Next Region and Focus Previous Region move between visible regions. When the inspector is hidden, by the user or because the window is too narrow, the focus goes to the active pane. Their keys are left to a text field.
- Active pane: the pane whose file view is first responder, or was the last file view to be first responder while focus is in another region. Commands apply to the active pane. A left click anywhere in a pane, or ⇥ from a file view, makes it active. `PaneViewController` sees the click through a local event monitor before the clicked view does, so it also counts when the view keeps the click to itself (table header, SwiftUI state view) or when the file view has the focus already.
- When the active pane changes while a file view has the focus, the focus moves to the file view of the new one. A focus elsewhere, such as in a text field, stays.
- ⇥ switches panes only while a file view has focus, including with Full Keyboard Access on. Everywhere else ⇥ moves between controls as usual.
- Path bar: Go to Folder… replaces the breadcrumb with a text field. Return navigates and returns focus to the file view; Esc cancels and returns focus. Crumbs, tabs and the connection badge are in the key view loop only when Full Keyboard Access is on.
- Sidebar: arrows move, Return opens in the active pane, ⌘Return in a new tab, ⌥Return in the other pane. After opening, focus moves to the active pane's file view. When nothing is selected as the sidebar gets the focus, its first row is, because the arrow keys do not start from an empty selection.
- Search and Filter fields: Esc clears, closes and returns focus to the file view. ↓ from the field moves focus to the file view and keeps the filter.
- Terminal: while focused it receives every key except ⌃`, ⌃⇥, ⌃⇧⇥ and menu key equivalents that include ⌘. ⇥ goes to the shell.
- Transfer panel: the table takes focus when the panel is opened by shortcut; pressing the shortcut again hides the panel and returns focus to the active pane.
- Sheets and the palette return focus to the previous first responder when they close.
- `autorecalculatesKeyViewLoop` is on for every window.

Full keyboard accessibility: every command is in the menu bar and in the palette, every command can be bound, and drag and drop always has a keyboard equivalent (Copy and Paste, Copy to Other Pane, Move to Other Pane, Move Item Here). Details are in DS 23.2.

## 4. Drag and drop and the pasteboard

Visual feedback (highlight, badges, status bar text) is in DS 8.3. Dragging uses the pasteboard-writer data source methods and `NSView.beginDraggingSession(items:gesture:source:)`, not `mouseDown` overrides. In icon view, which takes its clicks itself, a click that would take items out of the selection acts when the mouse goes up, so that all selected items can be dragged.

### 4.1 What a drag carries

One `NSPasteboardItem` (or writer) per dragged entry:

| Dragged entry | Types written |
|---|---|
| Any entry | Private type `org.crusell.cleanerfiles.location`: the Codable `Location`, plus the drag's source `WindowID`. |
| Local file or folder | Also `public.file-url`. |
| Remote entry or archive member | Also an `NSFilePromiseProvider` whose `fileType` is the content type from the file extension, or `public.folder` for a directory. An extension whose type is not data gives `public.data`. |

Source operation masks: local entries allow copy, move and link; remote entries allow copy only when dragged to another application, so a remote source is never deleted by an external drop. The mask is that of the folder in which the drag began, also when spring-loading opens another one in the same tab. Dropping on the Dock's Trash is not supported.

### 4.2 Dragging remote files out: `NSFilePromiseProvider`

`PromisedItemWriter` in `PaneUI` is the provider and its own delegate; `AppCore` runs the job (`FileCommandsModel.fulfilPromise`):

- `filePromiseProvider(_:fileNameForType:)` returns the entry's display name.
- `filePromiseProvider(_:writePromiseTo:)` submits a copy `JobSpec` whose source is the entry's `Location` and whose destination is the local folder and file name of the URL the system passed. Its conflict policy is Ask, its origin is the window of the drag, and it has `destinationIsHeld` (local-files.md section 5.1). The engine fetches the file, and the promise ends with the job. A folder promise copies the whole tree.
- `operationQueue(for:)` returns a dedicated background `OperationQueue`, never the main queue, so the receiving application is not blocked on our main thread. A running job does not hold the queue.

The other application is told that the file is there only when the job has completed and the item was not skipped. A job that was cancelled, or whose item was skipped in a question, ends the promise with `CocoaError.userCancelled`, one that Keep Both has given another name with `CocoaError.fileWriteFileExists`, because the other application would take the old file; every other end with `CocoaError.fileWriteUnknown`, without the text of a server. The job goes to the folder itself when the URL names it through a symbolic link. A dragged link arrives as a link, as in any other copy. When the engine takes none of the jobs of a drag, one alert says so. What a folder that failed halfway has written stays, as for any other copy.

There is one job per promised top-level item. The jobs appear in the Transfers panel like any other transfer.

The system writes a promise for every item when the drag begins: about 0.08 s for 1,000 items and 8 s for 100,000 (Apple M3, 2027-01-01), against 0.7 s for 100,000 local ones.

### 4.3 Receiving drops, including promises: `NSFilePromiseReceiver`

Every AppKit drop target in `PaneUI` (file views, folder rows, tabs, path bar crumbs, the pane background) registers for the private type, `public.file-url` and `NSFilePromiseReceiver.readableDraggedTypes`. On drop, the first available representation wins, in that order:

1. Private type: the drop is between our own panes or windows. Source `Location`s are used directly; both ends are in the engine and no promise is involved, even for remote sources.
2. File URLs: local sources from Finder or another app.
3. Promise receivers: the dragging application will write files.

For case 3, macOS 27 terminates the application if `receivePromisedFiles(atDestination:options:operationQueue:reader:)` is called outside the drag-operation callbacks ([research/platform.md](research/platform.md) section 1, macOS 27 release notes). The call site is therefore fixed: **synchronously inside `performDragOperation(_:)`**, which for a table view means inside `tableView(_:acceptDrop:row:dropOperation:)` and for a collection view inside `collectionView(_:acceptDrop:indexPath:dropOperation:)`, before that method returns. It must not be called from a `Task`, after an `await`, from a spring-loading timer, or from the completion of a confirmation sheet. Anything that needs the user's answer happens after the files have been received.

Promised files are received into a staging folder `~/Library/Caches/org.crusell.cleanerfiles/Drops/<UUID>/`. When every receiver has reported, `AppCore` submits one move `JobSpec` from the staged files to the drop target `Location`. This makes promised drops behave like every other drop: one job, engine conflict handling, and local or remote targets alike. The engine must be known to have taken no job before a folder is deleted, so the app writes an empty file `Drops/<UUID>.job` before it submits. At launch it deletes only folders in `Drops` that have a UUID as their name and no such file. When the job ends, the folder and the file are deleted if the job has moved everything; otherwise both stay. Each `Drops/<UUID>/` is made while the drag hovers, because there is no time for it in the drop; a drop before it is ready is refused. Only direct children of the folder are taken, whatever path the other app reports. If some files do not arrive, the others are moved and an alert says so.

SwiftUI drop targets (sidebar favourites and servers) accept the private type and file URLs only. Promised files cannot be dropped on the sidebar in v1.

### 4.4 From drop to job

Every accepted drop becomes exactly one `JobSpec` submitted to the engine (architecture.md section 7.2); the UI never copies or moves a file itself.

- Operation: move when source and target are on the same file system (same `FileSystemID`, and for local the same volume), otherwise copy. ⌥ forces copy, ⌘ forces move. A forced move between two volumes or file systems is refused with the alert of Move to Other Pane, also for Paste after Cut and for Move Item Here, and never becomes a copy. While the drag hovers, the operation comes from the mount points, without I/O; the drop decides again from the device numbers. Where the mount points already show two volumes, the status bar says so, and the drop still gives the alert. ⌃⌥ makes symbolic links: it is offered when source and target are on the same file system and the target's `Capabilities.symlinks` is true (in practice local to local, and within one SFTP connection), and submits one `createSymlink` job (transfers.md section 2.1) with one link per dragged item, named like the item and with the item's absolute path as the target text. Where the condition does not hold, ⌃⌥ is ignored and the drop is an ordinary copy or move. For drags from other applications the choice is intersected with the source's operation mask; if nothing remains the drop is refused.
- Conflict policy: the Transfers setting "when a file exists" (default Ask).
- Validity: a target is refused when `Capabilities.readOnly` is true for the target path (the app asks `capabilities(at:)` once for each folder in a drag, forgets the answers when the drag ends or a volume comes or goes, and asks again at the drop), when its connection is not `connected`, or when it is one of the dragged items or inside one. A folder that one of the items is in already is refused too; Paste after Copy makes a second copy there instead, and Paste after Cut leaves such an item out. No other pre-check is made in the UI, because the contract has no per-directory writability hint (architecture.md section 4.4). A destination that cannot accept the operation is refused by the engine's pre-flight check before any bytes move (transfers.md section 6.4) and appears as a failed job; any later refusal by the server appears as failed items (section 14, D9).
- Targets: a folder row (into that folder), the pane background or a file row (into the pane's current folder), a tab (into that tab's location), a path bar crumb (into that folder), a sidebar favourite folder (into it) and a sidebar server (into its initial folder, connecting first if needed).

### 4.5 Spring-loading

While a drag hovers over the same folder row, crumb, tab or sidebar item for the spring-loading delay (default 0.6 s, Settings › Panes, can be turned off), the target opens, unless it is one of the dragged items or is inside one: a tab is selected and stays selected; a folder row, crumb or sidebar item navigates the pane to that folder. When the drag ends, by drop or by cancel, a pane that was navigated by spring-loading returns to the folder it showed when the drag began. The timer never calls promise APIs (section 4.3).

### 4.6 Copy and paste of files

- All of them work on servers too. Copy writes the same representations as a drag, except that remote entries write the private type and their names as plain text, and no promise. Remote files can therefore be pasted between Cleaner panes and windows but not into Finder; dragging is the way out to other apps.
- Cut writes the same as Copy and records the pasteboard's `changeCount`. Cut rows are dimmed (DS 8.2). Esc, or any other change to the pasteboard, clears the cut.
- Paste into the active pane's current folder submits a copy `JobSpec`, or a move `JobSpec` if the pasteboard still has the recorded cut `changeCount`. Move Item Here always moves. Copy Path puts the paths of the selected items on the pasteboard as text, one on each line.
- Paste accepts the private type and file URLs. Other pasteboard content (text, image data) leaves Paste disabled.

## 5. Sidebar, toolbar and path bar

- Sidebar (DS 2.2): a SwiftUI `List` in sidebar style over `SidebarModel`, which merges favourites and favourite servers from `ConnectionStore`, mounted volumes from `LocalFS`, and Finder tags. One model serves all windows. `MainWindow.open` finds the folder of an item and navigates to it; a server opens through `MainWindow.open(_:isSaved:in:saves:)`, which connects if it has to and knows the Command and Option targets; `Command.connect` belongs to Favourite Servers. A connected server that the active tab shows already keeps its folder. The Servers section lists the favourite connections in the order of the Connections window; its row is highlighted anywhere on that connection, unless a favourite folder matches exactly; its context menu has Connect or Disconnect. Favourites are reordered by drag or with Move Up and Move Down in the context menu. The active pane's folder is added with the context menu, and any folder by dragging it between the favourites.
- Default favourites, when none were ever stored: the home folder, Desktop, Documents and Downloads. They have no bookmark until they are first opened, so that the app touches no protected folder by itself.
- Tags: the system's labels with their colours. Choosing one shows the items with that tag as results in the active pane, in a new tab with ⌘ or in the other pane with ⌥; a pane on a server goes to the home folder first. Tags that the user has made up are not listed, because macOS has no public list of them.
- Recent Folders: the folders that panes of any window have listed, newest first, each once. Not stored between launches.
- Toolbar (DS 2.1): SwiftUI `.toolbar(id:)` so it is user-customisable. It is on the detail part of the split view: on the split view itself, opening a second window ends the app, because SwiftUI adds its sidebar button twice (macOS 27.2.1). Every item sends a `Command` and takes its enabled state from `WindowModel.state(of:)`. The title and subtitle follow the active pane. The search field is a button in a narrow window until it has the focus or a text.
- Path bar (DS 2.3): `NSPathControl` built from the tab's `Location`: a crumb for the root and one for each component of the path. The first is the name of the root volume for a local folder, the connection's name for a folder on a server, and "/" when that is not known or for any other file system. Go to Folder has no path completion yet. The connection badge is a button with a menu (Disconnect, Reconnect, Open Terminal Here, Copy URL) at the trailing end of the bar, shown only for a folder on a server and hidden while the Go to Folder field is open. Its mark and text mirror the pool's connection state: "Not connected", "Connected", "Connecting", "Reconnecting", "Offline" for a lost or failed connection, and "Disconnected". While reconnecting or offline the file view keeps the last listing at half opacity. In column view the states Not connected, Connecting, Disconnected and an error of the connection show their state view over all columns; an error of one folder stays in its column. On a plain FTP connection the path bar also shows "Not encrypted" with an open lock. It is not a button, nothing closes it, a long path gives way to it, and VoiceOver reads it as text. `PaneChromeProvider.isUnencrypted` answers from the connection that the app asked the engine to connect. On a connection in legacy SCP mode (`Capabilities.limited`, protocols.md section 5), whether of type SCP or an SFTP connection that fell back, the path bar shows "Limited" with an `info.circle` symbol in the same way, before the "Not encrypted" place; its help tag explains what the mode lacks. It follows the capabilities of the tab, which the pane asks for on each visit and again when the connection is back after a reconnect (which may bring another mode, for example after the protocol was changed to SCP), keeping the old ones until the answer and ignoring the answer of an older question; so a fallback shows without any setting; while a navigation on the same file system waits for them, the mark keeps its last state instead of blinking.
- Search (DS 9.1): in a local pane the toolbar search field starts the name search of local-files.md section 8, which runs in the app (Spotlight, with an enumeration fallback) and needs no engine request; its results replace the listing. Recursive search of remote trees and inside archives is deferred (architecture.md section 4.4): in a remote or archive pane Find and the search field are disabled, and the tooltip of the field points to Filter in Pane. When the user has taken the field out of the toolbar, Find opens Filter in Pane instead. The search starts 200 ms after the last key, or at once with Return. The scope bar offers This Folder and Subfolders; This Folder only filters the listing. Results are always a list: icons and columns are disabled meanwhile and come back when the search ends. A search ends with every navigation, with Done and with Esc. Filter in Pane needs no request: it only filters `order` locally.

## 6. Quick Look

Design and states: DS 17, mockup [10-quick-look.html](design/mockups/10-quick-look.html).

- `PaneViewController` implements `acceptsPreviewPanelControl(_:)`, `beginPreviewPanelControl(_:)` and `endPreviewPanelControl(_:)`, so the active pane controls the shared `QLPreviewPanel` through the responder chain. Its data source returns one `QLPreviewItem` per selected entry in display order; with nothing selected, one item for the current folder. The items follow the selection, the order of the list and the tab; there are none while the folder is read and the selected items are still to come. Quick Look asks an item for its title and its URL on any thread, so an item never belongs to the main actor; for a file of a server it reads the URL from a value behind a lock, which the main actor sets when the file is here.
- Keys: the panel is the key window while it is open. ↑ and ↓ go to the file view and select there; Space, ⌘Y and F3 close the panel; in icon view ← and → go there too while one item is selected; it handles the others itself, such as ← and → for several items. It closes with the window of its pane.
- Local files: `previewItemURL` is the file's URL. No engine involvement. In an archive the command is disabled until `M7-T05`; the engine already fetches a member to the cache.
- Remote files and archive members: `QLPreviewItem.previewItemURL` is the only content source ([research/platform.md](research/platform.md) section 3.6; whether non-file URLs work is unverified there and is assumed not to). The item's URL is nil until the file is in the engine cache. `QuickLookCache` in `AppCore` sends `fetchToCache(Location, purpose)` with the preview purpose (transfers.md section 2.1; the job has `showInQueue` false); the engine downloads into the cache directory of architecture.md section 7.4 and returns the local URL; the controller then calls `refreshCurrentPreviewItem()`. Only the item that the panel shows is fetched. A folder is never fetched: it shows its icon and name.
- Size threshold: default 50 MB (Settings › General). An entry larger than the threshold, or of unknown size, is not fetched until the user chooses Download and Preview. The size of a symbolic link counts as unknown.
- Progress: while a fetch runs, the panel shows the placeholder with a determinate bar driven by that job's `jobProgress` events, after a 200 ms delay. The job has the request's id as its `JobID`, so the events can be matched before the reply arrives.
- Cancellation: a fetch starts 150 ms after the selection settles. Changing the selection, closing the panel or pressing Cancel sends `cancelRequest(requestID)` for the fetch in flight, not `cancel(JobID)`. After Cancel the placeholder offers Download and Preview. While the connection is being restored the fetch waits; when it is closed the fetch is cancelled and starts again after the next connect. A file that the engine has evicted for another one is fetched again when the panel goes back to it.
- Cache: a fetched preview is reused while the panel stays open and the entry's size and modification time are unchanged. Preview files are quarantined and are deleted with `removeFromCache(Location)` when the panel closes ([security.md](security.md) section 4) and at quit (transfers.md section 15). Fetch jobs never appear in the Transfers panel.
- Placeholder: the loading, large-file, error and offline states are an AppKit view (`PreviewPlaceholderView`) that `PaneUI` installs over the panel's content view while the current item has no URL. Adding a view to `QLPreviewPanel` is not a documented use. In spike S14 the view stayed installed and on top; how it looks and whether it gets events is **unverified**. Return (handled in `previewPanel(_:handle:)`) therefore does what the button does, except Cancel. If the view does not work, the fallback is a static placeholder image used as `previewItemURL`.
- Thumbnails: there are no automatic thumbnails for remote items in v1, in any view mode (section 13, question 5).

## 7. Connection manager and editor

Design: DS 10, mockup [04-connections.html](design/mockups/04-connections.html). Models: `ConnectionListModel` (the saved connections and groups from `ConnectionStore`) and `ConnectionEditorModel` (a draft `ConnectionSpec` for the selected connection).

- List: a SwiftUI `List` with one section per user-defined group, a search field that filters by name, host and user, drag to reorder and regroup, and a star toggle that marks a connection as a favourite (favourites appear in the sidebar's Servers section). Double-click or Return connects in the active pane of the frontmost main window; Connect is disabled when no main window is open. Connect selects its connection, and only the editor of that connection shows why it failed. Delete asks first and says that the saved password is deleted too. The section without a group is not shown when it is empty, and empty groups are hidden while filtering. A group is renamed, moved and deleted from the menu of its header.
- Editor fields: the field list is not defined here. [protocols.md](protocols.md) contains the common `ConnectionSpec` fields (its section 2.1) and, per protocol, a table of connection options with name, type and default (indexed in its section 12); the editor renders those tables. Mapping from option type to control: text to a text field, integer to a text field whose range is in its help and is checked on commit (a number formatter would drop an invalid text, which has to stay), boolean to a toggle, enumeration to a pop-up, secret to a secure field, file to a path field with a chooser, remote path to a monospaced text field.
- Layout: a SwiftUI grouped `Form` with sections in this order: Identity (Name, Protocol, Group), Server, Authentication, Folders (Initial Folder, Local Folder), Options (collapsed by default; every option not in an earlier section), iCloud. Which `ConnectionSpec` field or option each field of DS 10.2 edits, and which two fields of DS 10.2 are not built, is in protocols.md section 2.1. Local Folder is a path field with a chooser; when the connection is opened, the other pane of that window navigates to it (`ConnectionSpec.localFolder`). Protocol-specific warnings (DS 10.2) are banners at the top of the form. Changing Protocol swaps the field set and keeps values whose option name exists in both.
- Validation: on commit of a field (focus leaves or Return), never while typing. An invalid value is not saved; the field shows the message below it and keeps the text. While a field has the focus, Return commits it and does not press Connect, which is the default button otherwise. Valid edits save automatically; a new connection is saved once all its values are valid, and takes the name of its host if it has none. ⌘Z undoes one change at a time of the connection that is shown, but never back to values that cannot be saved, and never a secret. A change of group is a step of its own. The undo steps end when another connection is selected, so that undo never changes what is not shown. Test Connection and Connect are disabled while the connection, with the text typed so far, is not valid.
- Secrets: typed secrets go straight to `Credentials` and are never held in the draft after commit, never shown again and never exported ([security.md](security.md)).
- Test Connection: sends `connect` with a temporary ad-hoc `ConnectionID` built from the draft, then `stat` of the initial folder (or the root if empty), then `disconnect`. Trust and credential prompts raised by the test attach to the Connections window. The test is cancellable, is cancelled by any edit, and fails after 30 s. The limit stops while a question of the test waits for the user, and a full 30 s begins when none is left. A test always asks for the password or passphrase. The initial folder must be a folder. However the test ends, its open questions are cancelled and later ones refused, and then `disconnect` is sent. The result is shown inline, with the time of the connect unless the user was asked something; the name of the error case is behind Show Details. It never navigates a pane. Testing a new connection that is complete also saves it. The button is there only for protocols that have a form (`ConnectionProtocol.hasForm`): SFTP, SCP, FTP, FTPS, S3 and WebDAV. For plain FTP, and for S3 or WebDAV whose endpoint or URL begins with `http://`, the editor shows a banner that cannot be closed and "Not encrypted" with an open lock beside Protocol; a test of such a connection that is not anonymous shows the warning of security.md section 7.4 every time.
- S3 and WebDAV: the form has no Server and Port; `host` and `port` are derived from the endpoint or URL when it is committed, and a new connection is named after that host. S3 edits `user` as Access Key ID and the password as Secret Key, so choosing a protocol to or from S3 clears the user. The Provider pop-up applies a preset of `S3Presets` (protocols.md section 7.2): endpoint template, default region, addressing and ACL headers; it keeps the bucket and the session-token setting. For Amazon S3 the endpoint is empty, derived from the region (`S3Options.effectiveEndpoint`) and shown read-only; for the other presets a change of region rewrites an endpoint that still follows the template. Test Connection and Connect are also disabled while a WebDAV connection has no URL or user, or an S3 connection no access key ID, region or endpoint (`lacksValue`). When a test or connect of S3 fails with `permissionDenied`, the editor's reason names the keys, because some servers refuse a wrong key that way (protocols.md section 7.5); the error state of a pane does not yet.
- Duplicate: creates a new connection with a new `ConnectionID`, the name suffixed " copy" and the same non-secret fields. Secrets are not copied; the duplicate asks on first connect.
- Import and export: Export writes the selected connections, or all, to a JSON file with the extension `.cfmconnections` in the format `ConnectionStore` persists, without secrets and in the order of the list, which an import keeps. Import reads that format, or hosts from `~/.ssh/config`. The host list comes from the `ssh_config` discovery in `SSHTransport`, which `AppCore` cannot import; the app gets it with the engine request `listSSHConfigHosts` (architecture.md section 5; what it returns is in protocols.md). The Import sheet lists the host aliases with check boxes, and the same list completes the Host field of an SFTP or SCP connection as the user types. Imported connections with a name that already exists get a numeric suffix. A file without a list of connections is refused as not an export. A record with an unknown protocol, a malformed record or an invalid field is skipped and listed in the sheet with its reason. An imported connection gets a new identity, goes last in its group and has "Sync with iCloud" off; its star and its Local Folder are kept from the file, so the sheet shows them. A group is matched by name or created.
- iCloud sync (release 2): one "Sync with iCloud" toggle per connection in the iCloud section (architecture.md section 8). It is off for a new connection, and there is no application-wide switch (decided by the product owner on 2026-12-28). Favourite folders on local volumes and sync presets between two local folders have no such toggle and never sync (same decision; security.md section 12.1). It is disabled with an explanation when `ConnectionStore` reports an iCloud account state other than `available`. What syncs, the conflict rule and what happens when the account changes are in [security.md](security.md) section 12.1.
- Quick connect: the Connect to Server sheet has one field. Text that parses as a URL (`scheme://user@host:port/path`, for example `sftp://deploy@example.com:2222/var/www`) becomes an ad-hoc `ConnectionSpec`; the scheme-to-protocol mapping and defaults are in protocols.md. Other text filters saved connections. Return connects in the active pane. A password inside a typed URL is removed from the field and discarded, and the normal credential prompt follows. The rest of a password that has another "@" goes too, and when what looks like the port is no number and an "@" comes later, it is taken for a password with a "/" in it. "Save to Connections" stores the ad-hoc connection after it first connects; the box is shown only for a URL and is off at first, and the ad-hoc attempt never offers to remember a secret. The list below the field has all saved connections for an empty field and the matching ones for a search; Up and Down move the selection while the field has the focus. The field is an AppKit field without undo, so that a removed password cannot return. The sheet closes before the connection is opened, because its questions come as sheets of the same window.
- SMB ([ADR 0020](adr/0020-smb-system-mount.md); mechanics in [local-files.md](local-files.md) section 12.1): Connect mounts the share and the pane then shows a local folder. The path bar therefore has no connection badge, and the volume also appears in Locations. macOS shows its own sign-in window and share picker, so none of the sheets of section 8 is used. The editor hides Authentication, Password, "Reconnect automatically", the session count and Test Connection, because a test would mount the share. The row in the Servers section and the Connections window shows Connected while a matching volume is mounted, Connecting during the mount and Disconnected otherwise. Disconnect, on that row or in a pane that shows the share, is Eject.

## 8. Trust and credential prompts

Design: DS 11, mockup [05-trust-and-credentials.html](design/mockups/05-trust-and-credentials.html). Policy (what may be trusted, what is stored, defaults, redaction): [security.md](security.md). This section specifies only the UI mechanics.

Prompts are driven by the engine-initiated requests of architecture.md section 5. `PromptCoordinator` in `AppCore` receives them and must reply to each.

| Request | UI | Reply |
|---|---|---|
| `needCredential(kind, fileSystem, prompt)` | First a Keychain lookup through `Credentials`. If nothing is stored, or the stored secret was rejected, the credential sheet for that kind: password, key passphrase, one-time code, S3 keys, archive password. The S3 sheet shows the access key ID and asks for the secret key; when the connection has "Ask for a session token" on (`CredentialQuestion.asksSessionToken`) it has a second secure field for the token, which is never remembered. The coordinator answers the `s3SessionToken` request that follows from the token typed with the key, once per attempt; if none was typed there, a code-style sheet asks for it. A question that comes while the connection is connected (a WebDAV server that wants a login only for changes, protocols.md section 8.2) offers no Remember, because a secret is stored only when it has led to a connection. An archive password belongs to an archive, not to a connection, so its sheet attaches to the window that opened the archive. | The secret, or cancel. |
| `confirmHostKey(fingerprint, state)` | The first-use sheet when the state is unknown, the changed-key sheet when the state is changed. | The decision defined in security.md, or cancel. |
| `confirmCertificate(chain summary)` | The certificate sheet, unless the user has already accepted this certificate in the same session, for example before an idle disconnect (security.md section 7.2). Its second step, for a changed certificate, starts the input guard again. | The decision defined in security.md, or cancel. |

- "Remember in Keychain" (the label in DS 11.4): shown on password, passphrase and S3-key sheets, never on one-time codes. When ticked, the app stores the secret through `Credentials` only after the connection reports `connected`, so a wrong secret is never saved. Its default (on for saved connections) and the cases where it is hidden (ad-hoc connections, "Ask Each Time") are set in security.md section 5.
- security.md adds further sheets that use this same queue and attachment rule, for example the warning before sending a password over an unencrypted protocol, and an input guard that keeps the buttons of trust sheets inactive for a short time after they appear. This document does not restate them. The warning about an unencrypted password is `UnencryptedSheet`: Return and Esc cancel, no key accepts, and it shows the host as the name of a connection without one.
- The banner has one further row for the connection itself (reconnecting, restarted engine, offline with its reason, stopped engine) with Retry Now and Disconnect, Reconnect, Reconnect and Show Transfers, or Try Again. The Transfers popover names each connection that needs attention and has Review.
- Which window: each `connect` records its origin. A foreground origin is an explicit `connect` of the app from a window (Connect, Test Connection or Review) and attaches the sheet to that window. It holds only for that attempt, until the connection is connected; every later attempt is a background one, also when the user navigates after an idle disconnect. A background origin (restored tab, automatic reconnect, queued transfer) never raises a sheet: every pane showing that connection gets the "needs your attention" banner with a Review button, and the Transfers toolbar item gets its attention dot. Review presents the sheet on that window; if no question waits any more, it connects again. The banner is one view per pane on a connection. With nothing to say it has no height and no accessibility element. It shows, in this order, each that applies: the state of the connection, needs your attention (with Review), the lost question, the notice. If the origin window has closed, the request is treated as background. Test Connection has a window of its own in the queue, which only the Connections window shows, and a question that comes after its connection is connected goes there too. Of the requests, the Connections window shows only the credential and host-key ones of its test.
- Queueing: one sheet per window at a time. Requests wait in arrival order per window. Requests for the same connection are always shown in the order received. A request identical to one already shown or waiting is not shown twice; both receive the same answer. Credential requests are identical when the connection or archive and the kind are the same, whatever the prompt text says. Trust requests (host key, certificate) are identical only when the whole request is equal, so that an answer about one key or certificate never counts for another. A foreground request that equals a waiting background one brings that prompt to its window. Conflict sheets (section 9.2) share this queue and wait behind trust and credential prompts, but a conflict sheet that is already open stays open when such a prompt arrives.
- Server-supplied prompt text is displayed as plain quoted text and never interpreted.
- Cancel: the Cancel button replies cancel; the connection attempt ends and the pane returns to its previous location or shows Disconnected.
- Cancellation by the engine: when a pending request becomes void (the connection dropped, or the attempt timed out), the engine sends the event `requestCancelled(requestID)` (architecture.md section 5). `EngineClient` then cancels the task in which it asked the coordinator, and does the same when the engine has gone. The coordinator closes the sheet of that request if it is open or removes it from the queue if it is waiting, removes the banner if no other request for that connection remains, and what it still returns is ignored, because the request no longer exists. A sheet that closes this way leaves a one-line status text in the pane ("The connection was lost before you answered."), so the user is not left wondering why it disappeared. It stays until the next attempt, and does not appear when the user disconnected. The next attempt raises a fresh request with fresh data. `connectionStateChanged` alone never closes a prompt; the end of the task is the only signal, and `EngineClient` does not pass `requestCancelled` on.
- Notices: the event `connectionNotice` (for example "Touch your security key") needs no reply and raises no sheet. Its text is shown, escaped, cut and in quotation marks, in the connection banner of every pane on that connection until the connection state next changes; the same state reported again is no change. A host key that could not be saved (`hostKeyNotSaved`) has a sentence of the app instead.
- Timeouts: a sheet in front of the user has no app-side timeout, because nothing may auto-dismiss a decision (DS 23.4). A background request that is not reviewed within 2 minutes is answered with cancel; the banner stays, and Review then starts a new foreground connection attempt. If the window of a request closes, the request becomes a background one with a full 2 minutes from then. A conflict has no limit, and the queue never answers it. On quit, every outstanding request is answered with cancel, conflicts get no answer and stay in the journal, and no window shows a prompt any more.
- A `connect` from another window while the connection is connecting takes over its later questions; a sheet that is already open stays where it is.
- After `renewSession` the app sends `connect` again, with a background origin, for each connection that is not disconnected, and a remote listing that ended with the old session starts again at `connected`. After a crash it sends nothing.
- The terminal never prompts: it reuses the engine's ControlMaster (architecture.md section 7.5).

## 9. Feature surfaces

Each surface below gives its behaviour contract, the `AppCore` model behind it, and what it sends to the engine. Message and `JobSpec` field names beyond those in architecture.md section 5 are defined in the referenced document.

| Surface | Model | Engine messages and jobs | Mechanics | Design |
|---|---|---|---|---|
| Transfer panel, popover, toolbar item | `TransferQueueModel` | `listJobs`, `jobItems(JobID, page)`, `pause`, `resume`, `cancel(JobID)`, `retryFailed(JobID)`, `reorder(JobID, before:)`, `removeJobs([JobID])`, `submit(JobSpec)`; events `jobProgress`, `jobStateChanged`, `conflictRaised`, `queueProblem` | transfers.md | DS 12.1, 12.2 |
| Prepared transfers and saved lists | `PreparedTransfersModel` | `submit(JobSpec)`, one per operation and destination, at Go | transfers.md section 5.1 | DS 12.2 |
| Conflict and resume sheets | `ConflictModel` | event `conflictRaised`; reply `resolveConflict` | transfers.md | DS 12.3, 12.4 |
| Folder sync | `SyncSessionModel` | `syncCompare(SyncSpec)`, `cancelRequest(requestID)`, `syncPlanPage(PlanID, page)`, `discardSyncPlan(PlanID)`; event `syncCompareProgress`; `submit(JobSpec)` with the `syncExecution` operation for the reviewed plan | transfers.md section 18 | DS 13 |
| Batch rename | `BatchRenameModel` | one `renameBatch` job | transfers.md section 20 | DS 14 |
| Archive browsing | `TabModel` with an archive `Location` | `list`, `fetchToCache`, copy `JobSpec` | local-files.md | DS 15 |
| Remote editing | `RemoteEditRegistry`, `RemoteEditSession` | `fetchToCache`, `removeFromCache`, `uploadEditedFile` job | transfers.md section 19 | DS 16.1 |
| Terminal | `TerminalSessionModel` | `openTerminalInfo(ConnectionID)`, `terminalOpened(ConnectionID)`, `terminalClosed(ConnectionID)` | ADR 0011 | DS 16.2 |
| Inspector | `InspectorModel` | `stat`, `measureTree(Location)`; a `setAttributes` job for changes | local-files.md sections 6 and 7; transfers.md section 6.7 | DS 2.4 |
| Settings | `SettingsModel` | `updateSettings(EngineSettings)` | section 9.9 | DS 18.1 |
| Updates | `UpdateControlling`, `UpdateInstallGate` | `prepareShutdown`, only when the user chooses to install at once while transfers run | section 9.9; [ADR 0019](adr/0019-auto-update-sparkle.md) | none (section 14, D18) |
| Onboarding | `OnboardingModel` | `probeFullDiskAccess` | local-files.md section 11.2 | DS 18.2 |
| Quit | `AppCore` | `prepareShutdown` | transfers.md section 16 | n/a |
| Command palette | `PaletteModel` | `list` (path mode only) | n/a | DS 19.2 |
| Menu bar | `AppCommands` over `WindowModel` | n/a | n/a | DS 19.1 |
| Activity log | `ActivityLogModel` | event `logLine`; request `recentLog(limit)` | section 9.11; security.md section 11.2 | none (section 14, D16) |
| Export Diagnostics… | `DiagnosticsExportModel` | `recentLog(limit)` | section 9.11; security.md section 11.4 | none (section 14, D16) |
| Manage Known Hosts… | `KnownHostsModel` | `listKnownHosts`, `forgetKnownHost(entry)` | section 9.11; security.md sections 6.1 and 6.3 | DS 18.1 (Connections tab) |

An earlier draft of this document listed commands that had no engine operation and showed them permanently disabled. The contract now provides the operations (architecture.md sections 4.3, 4.4 and 5), and the `JobSpec` operations in transfers.md section 2.1 are copy, move, delete, trash, rename batch, make directory, create file, create symbolic link, set attributes, sync execution, fetch to cache and upload edited file. Each command below is therefore built and is enabled from `Capabilities` like every other command:

| Command | Operation | Enabled when |
|---|---|---|
| New File | Resolved: a `createFile` job (transfers.md section 6.7; architecture.md section 4.4). The flow is that of New Folder: the same name checks (section 2.5), then the job; the new row is selected when the job finishes, and a failure is shown as an alert (section 11.3). | The active pane's connection is connected and `Capabilities.readOnly` is false for the current folder. |
| Permission changes in the inspector | Resolved: a `setAttributes` job (transfers.md section 6.7; architecture.md section 4.3). Section 9.8. | `Capabilities.posixPermissions` is true and `readOnly` is false. |
| Link by drag (⌃⌥) | Resolved: a `createSymlink` job (architecture.md section 4.3, `createSymlink`). Section 4.4. | Source and target are on one file system whose `Capabilities.symlinks` is true. |
| Calculate Size for a folder | Resolved: the request `measureTree(Location)` (architecture.md section 5). Section 2.4. | The folder's connection is connected. |
| ssh config host list in the connection editor | Resolved: the request `listSSHConfigHosts` (architecture.md section 5). Section 7. | Always. |
| Recursive search of remote trees | Still deferred (architecture.md section 4.4). Section 5 says what the search field does in a remote pane. | Not in v1. |

### 9.1 Transfer UI

`TransferQueueModel` is app-wide and mirrors the engine's queue: it is filled from the reply to `listJobs` at launch and after an engine restart, kept up to date only from `jobStateChanged` and `jobProgress` events, and never guesses state. An event whose `revision` is not higher than that of the row is ignored; a job that a reply lacks is dropped unless an event of it came after the request. Events do not repeat a `listJobs` that failed. When the engine goes, rows keep their state and lose their progress. Failed includes jobs completed with errors, Done includes cancelled ones, a paused job is only in All. Every main window's panel and popover show the same queue. Row actions send `pause`, `resume` or `cancel` for the `JobID`; Retry sends `retryFailed(JobID)`; "Resolve…", on a row that needs a decision, has a known question, is neither paused nor waiting for its connection, and while the engine is there, sends nothing itself and opens the question (`onResolve`); dragging a waiting job sends `reorder(JobID, before:)`; Clear Completed sends `removeJobs` with every terminal job, and removing one finished row sends it with that job (transfers.md section 5). The items beneath a job row are fetched with `jobItems(JobID, page)`. Progress views update at the rate the engine sends (10 per second per job; architecture.md section 9). The totals in the toolbar ring, the Dock icon and the panel header have no event of their own: the model adds up the `jobProgress` of each job. Fetch-to-cache jobs for Quick Look are filtered out. The table is an `NSTableView` in `PaneUI` (`TransfersTableController`), wrapped by `AppUI` for the bottom panel, with one expandable row per job and its items beneath, loaded when the row is expanded (section 14, D3). A progress event updates the visible cells in place and never reloads a row; the events that arrive before the next layout are written in one pass; budget in section 2.7. Copy to Other Pane opens the panel only if the engine does not take the job; the banners of the panel say why, and an alert says that the command has failed, as for every file command. `FileCommandAlerts` shows the prompts of `FileCommandsModel` one at a time, each an `NSAlert` as a sheet of its window. In a delete confirmation Cancel comes first and has Return and Esc; Delete is marked destructive and has no key. AppKit takes Return from the other buttons when an alert with a destructive button is presented, so `FileCommandAlerts` sets it again after that. The title names the item or the number of items, and the text lists up to five names and says that it cannot be undone. A problem of the queue also gives the toolbar item its dot, and the popover names it. The tooltip of a failed row and Show Details give the technical name of the error (the case, or domain and code); it is an identifier and is not in the String Catalog. Active and finished rows show "From → To" before the state. Reveal opens the folder that the job or item went to. A waiting row can be dragged among the waiting rows. Item rows are read on expanding and when the job ends. The number of simultaneous transfers is a per-connection option with default 4 and range 1 to 8 (architecture.md section 6); Settings › Transfers sets the default for new connections (section 14, D4).

Quitting with active jobs asks first and offers Quit When Transfers Finish, Quit Now and Cancel (architecture.md section 2 rule 5; `QuitGate`). The alert does not block the main actor. A job that waits for a decision counts as active. Once the quit can no longer be cancelled, open prompts are withdrawn (`QuitGate.onEnding`); conflicts get no answer and stay in the journal. While the app waits to quit, its windows are ordered out, not closed, and a click on the Dock icon shows them, as do a needed decision and a queue that has halted or cannot be read. What each choice does, and the `prepareShutdown` request the app sends before it exits, are in transfers.md section 16.

If the queue cannot be read, also because the engine cannot be started or does not answer `hello`, the panel shows a banner with Try Again, which asks again and so launches the engine. An engine that crashes before the first reply is asked again at once, until the rule of three crashes stops it.

### 9.2 Conflict dialog

On `conflictRaised`, `ConflictModel` queues the conflict for the window that submitted the job, or the frontmost main window if that one is closed; with no main window open, the toolbar attention dot is used, the app asks for attention once in the Dock, and the sheet appears when a window opens (a system notification is not built yet). The event can come before the reply to `submit`, so a question of a job whose window is not yet known is held back while a submit is under way. All questions of one job go to one window and stay there until that window closes. A job can have thousands of open questions, so the model looks at one of each job per event and never goes through them all. Esc answers nothing: the questions of the job are put aside until Resolve… in its row, which brings them to that window, or until a new session of the engine raises them again. A job that is paused or waits for its connection shows no question until it goes on. The sheet is a panel on the window (`PromptSheetPresenter`), so the quit alert and the hiding of windows do not take it for a window. It opens only while the window shows, has no other sheet, and is the key window or no window of the app is key; until then the toolbar dot and Resolve… are the only signs. It never activates the app. It closes when its window is ordered out and comes back with it. When the app quits, no window shows one any more and none is answered. The sheet replies with `resolveConflict` carrying the chosen resolution and whether it applies to all further conflicts of that kind in the job, those that are waiting and those that come later. The job keeps running its other items while the sheet waits. If the connection drops, the sheet closes while the job waits for it, and the row says "Waiting for connection". If the engine is lost, the sheet closes without an answer and the engine raises the conflict again from the journal. Resolutions offered and their defaults are in DS 12.3 and 12.4; their effects are in transfers.md. Return takes the default, which never destroys data and which a remotely edited file does not have; Esc (Decide Later) answers nothing. Control characters, bidirectional controls and line separators in names are shown as `\u{XX}`, names inside a sentence are isolated, and long names are cut in the middle with the full name in the tool tip.

### 9.3 Sync UI

A sync window has three steps, held in `SyncSessionModel`: Setup (build a `SyncSpec` from two `Location`s and the options in DS 13.1), Compare (send `syncCompare`; show the `syncCompareProgress` events; Stop sends `cancelRequest`), Preview (the returned plan as a tree; per-row overrides and exclusions are kept in the model as changes against the engine's plan). All pages are fetched with `syncPlanPage(PlanID, page)` before anything shows, because the tree, the filters and the numbers need every entry; Run is not possible before that. Every number, also in the buttons and the confirmation of a deletion, is one of items as `SyncPlan.Counts` has them: a folder that exists on one side only counts with everything in it. Only the labels of the filters count entries. What Changes shows follows the plan and not the user's changes, so that no row vanishes when its action changes. The action of a folder that both sides have applies to what is in it, except rows that the user has changed, and only where the engine allows it; Copy leaves out identical files, Delete does not. Closing the window without running sends `discardSyncPlan(PlanID)`. Run submits the reviewed plan as one `syncExecution` job carrying the overrides, which then appears in the Transfers panel as one group. Sync never runs without the preview. A preview older than 10 minutes, one whose comparison had to reconnect, or one after which a connection of either side was lost, shows the "may have changed" banner; Run stays possible. Presets are stored through `ConnectionStore`; running a preset starts at Compare. A window opened by Synchronise Folders… starts at Setup. A window that was opened from a preset or has saved one offers Delete Preset… in the setup. A server that is not connected is connected first; its questions come to the main window that opened the sync window, or to the front main window if that one has closed, and the sync window comes back afterwards. A question that is cancelled leads back to the setup. Without a main window it connects in the background and the error shows in the sync window. A pane that shows an archive does not disable the commands. Names of presets are compared as those of transfer lists are, and replacing a preset keeps its id. A folder is chosen by a click on its card (on this Mac) or by dropping one item from a pane or Finder; a folder in an archive, and one that is the other folder or inside it, is refused in the setup step. Checksum is disabled, with a reason, until both sides are known to have one in common. Run asks first when something is deleted for good, and before every Mirror run that deletes (`SyncRunConfirmation`): how many items on which side, what goes to the Trash, what is gone for good, and that an empty source folder makes Mirror delete everything that is not skipped. Return and Esc cancel; Review Deletions shows only those rows. A preset is replaced or deleted only after a question. After Run the window shows the progress of the job and can be closed; Show in Transfers opens the panel in a main window. Sheets of a sync window never set `hasSheet` of a main window. The preview table is an `NSTableView` in `PaneUI` (`SyncPreviewTableController`, section 14, D3), wrapped by `SyncPreviewTable` in `AppUI`. ↑ and ↓ move, ← and → close and open a folder or go to it, Space checks or unchecks the selected rows, and ↩, a click on the action or the context menu offers the actions that the engine allows. An action or the checkbox works for all selected rows when the row is one of them. A folder that both sides have has the pop-up "Contents", and its checkbox shows what is in it. A copy that replaces an item of another kind reads "Replace".

### 9.4 Batch rename UI

`BatchRenameModel` holds the ordered rules and the selected entries. New names are computed in `AppCore` as a pure function of the rules and the pane's current sort order; rows visible in the preview are computed first and the rest off the main actor, to meet the 10,000-item target in DS 14. Problems (duplicate, exists in folder, invalid character, too long) are detected against the pane's listing using `Capabilities.caseSensitive` and disable the default button. Apply submits one `renameBatch` job containing every (old name, new name) pair, with the window's id (`submit(spec, from:)`) so that Undo offers it; ordering and name swaps are the engine's concern (transfers.md section 20). Progress, partial failure and Retry are driven by that job's events: while it runs the button reads "Renaming 3 of 6…" and Cancel becomes Stop, which cancels the job; a job that completes without failures closes the sheet. After a failure or a Stop the sheet stays open and each row takes its state from the job's items, read again on every later change of the job, because a cancel can give files of a swap their old names back just after the job has ended. "Retry N Failed" retries the same job with `retryFailed`; no second job is submitted, and the sheet shows the job as running only once the queue says so. A stopped job has no Retry, because the engine ignores it. Cancel works also while the new names are made and the job is submitted, which can wait for a server. Failed rows show a reason made from the `VFSError` case. The sheet follows the folder's listing while it is open and computes the problems again when it changes. Names shown in the sheet are escaped and isolated (`VisibleName`, security.md section 4.2). The entries are File › Rename Items… (⌃⌘R) and the context menu; Return on several items stays Open.

### 9.5 Archive browsing

Opening an archive navigates the tab to `Location(fileSystem: .archive(container: <the archive's Location>), path: /)`. Everything else is ordinary pane behaviour: the archive file system reports `Capabilities.readOnly`, which disables writing commands and refuses drops; copying out is a copy `JobSpec` with archive sources. For an archive on a remote connection larger than 100 MB (the size comes from the entry in the listing), the UI asks before the first `list`. An encrypted archive raises `needCredential` with the archive-password kind. Creating archives is not in v1 (section 14, D6).

### 9.6 Remote editing indicator

`RemoteEditRegistry` holds one `RemoteEditSession` per file being edited: remote `Location`, cached local URL, the remote size and modification time at download, the editor, and a state (downloading, watching, uploading, conflict, failed). The flow is specified in transfers.md section 19 and is only summarised here: `fetchToCache` with the edit purpose; open the cached file in the chosen editor; watch the cached file's folder; after a save, submit a job with the `uploadEditedFile` operation. The engine, not the UI, compares the remote file with the baseline; if it changed, the job asks for a decision and the session shows the conflict banner with Overwrite and Discard Mine. No sheet opens by itself for it: `ConflictModel` shows the question only after Resolve… in the Transfers panel, whose badge counts it. The indicators in DS 16.1 (row accessory, pane banner, status bar text) are all views of this registry. The banner covers all files of the pane's server, so that a question is seen in any of its folders. Every alert about an edit comes from `RemoteEditRegistry.prompt`, one at a time. A session ends on Stop Editing, when the editor application quits, on disconnect, or at app quit; if changes are not uploaded the app asks Upload, Discard or Cancel first, except when the editor quits: then they are uploaded. `QuitGate` asks about them before it looks at the transfers. There is no 24-hour retention of local copies (section 14, D5).

### 9.7 Terminal panel

`TerminalUI` hosts SwiftTerm. Open Terminal Here is enabled only when the active pane's connection uses an SSH protocol, read from its `ConnectionSpec` (architecture.md section 7.5). Opening a session calls `openTerminalInfo(ConnectionID)` and runs its argument list (protocols.md section 3.5) on a pty. The app adds one argument, so that the shell starts in the pane's current folder: ``exec sh -c 'cd <folder>; exec "${SHELL:-sh}" -l'``, quoted for `sh` and again for the login shell, and given to `sh` in parts of less than 1,000 bytes, because the csh of BSD takes no longer word (by its source; not tried). If that shell is bash, `sh` first exports a `PROMPT_COMMAND` for it. bash runs it once, before its first prompt and so after its login files: it goes to the folder again, because a login file can have left it, puts the marks for "Follow active pane" below into `PS1` and, from bash 4.4, `PS0`, and takes itself away. Nothing is written on the server, and what the login files set stays. The function `__cfm_prompt` stays defined, and in `PROMPT_COMMAND` if a login file has put something else there, which could set `PS1` anew; such a prompt has the marks from the second one on. A `PS1` with a mark `A` of its own is left alone. A login file that replaces `PROMPT_COMMAND`, instead of adding to it, takes all this away, and bash then starts as any other shell does: where its login files leave it, without marks. The new value also goes to the programs that this bash starts, because bash keeps in the environment what came from there. One that sets `PROMPT_COMMAND` only if it is empty does not set it. One that the server has in the environment stays there and runs; if it sets `PS1`, there are no marks. If the folder is not there for the shell, which can see other paths than SFTP does, it says so and starts where a login does. It starts there without a word when a name in the path has a control character, because such a path is not handed to a shell (security.md section 4.2), and on Windows, where the path begins with a drive and the shell has no `exec`. On a server without `sh` a session ends at once. `BatchMode` and strict host-key checking mean that if the ControlMaster is gone the command fails instead of authenticating or asking about a host key in the terminal (architecture.md section 7.5). The app sends `terminalOpened(ConnectionID)` when the first session for a connection starts and `terminalClosed(ConnectionID)` when its last session ends, so the engine does not disconnect an idle connection that has a terminal open. `TerminalSessionModel` has the sessions of all windows. Each belongs to one connection and to one window, and ends with the window. Open Terminal Here always opens another session; Show Terminal shows the one of the server in the active pane, and opens it if there is none. A pop-up in the header lists them when there are several. When the connection is lost the session ends, the scrollback is kept read-only, and Reconnect starts a new session in the same folder beside it, and connects first if it has to. The same banner shows when the shell has ended. While the terminal has the focus it gets every key without ⌘ except the chords of Show Terminal and of Show Next Tab and Show Previous Tab (⌃⇥, ⌃⇧⇥), which go round the sessions of the window; ⌘K clears the scrollback and ⌘F opens SwiftTerm's find bar, which searches it. Only `http` and `https` links open, with ⌘-click, because a path in the output is one on the server. A server can never read the clipboard, and writes text to it (OSC 52, OSC 5522) only with the setting for it. Inline images are off. Pasting text with the end of a line in it asks first, unless the setting is off; the terminal removes control characters from any paste. Not built yet: the choice of a server in the empty state, the line "Connecting to host as user…", dimming after the end and a palette of our own; the header shows where the shell started, not where it is now. There is no local shell. "Follow active pane" needs to know that the remote shell is idle; it is enabled only when the shell reports its prompt through shell-integration escape sequences, and is otherwise disabled with an explanation (section 15). These are the marks of OSC 133: `A` begins a prompt, `C` and `D` are the start and the end of a command. bash gets them from the app, as above; fish 4 has its own; zsh and others need a line in a start-up file, because they take no start-up code from the environment. When the active pane goes to another folder of the session's connection while the shell is at its prompt and nothing has been typed, the app enters `cd '<folder>'`, as a bracketed paste if the shell has that on. A prompt that the shell draws again under a half-typed line, as zsh and tcsh do after ^D, does not count: a line has ended after ^C, after ^D or Return with nothing before it, and after Return when the shell reports the command (`C`), or does not report commands. After a line that runs nothing, such as a comment, one more Return is needed. While a command runs, or a line is half typed, also one typed ahead, the session stays where it is and does not catch up; only folders that the pane visits during such a `cd` count, the last of them. The same paths as above are not handed to the shell, nor is one with a byte outside ASCII to a shell without bracketed paste (bash before 5.1): in the C locale its line editor takes such bytes for commands. zsh turns bracketed paste on only after it has drawn the prompt, so such a folder waits for that at the same prompt. Switching it on types nothing. Any program can print the marks, so one that does can get such a line as its input; it learns the folder of the pane, which its server has just listed.

### 9.8 Inspector

`InspectorModel` derives from the active pane's selection: no selection shows the current folder, one item shows its details, several show a summary. Values already in the `Entry` are shown at once; values that need a round trip use `stat` and fill in when ready. Permission controls are enabled when `Capabilities.posixPermissions` is true, `Capabilities.readOnly` is false and the connection is connected; a change submits a `setAttributes` job (transfers.md section 6.7) whose `AttributeChanges` carries only the changed field, and reverts the control with an inline reason if the job fails. The Modified date is editable when `Capabilities.setModified` is true. The Locked checkbox and the Tags field are shown for local items only and use the same job (`AttributeChanges.locked`, `AttributeChanges.tags`); which local changes are allowed is in local-files.md sections 6 and 7. Owner and group are read-only in v1. With several items selected, one job carries all of them as targets; while their permissions differ, these cannot be changed, because a mode is set as a whole. A pop-up changes the right to read and write of one of the three and leaves the rights to execute as they are. One field takes one change at a time. The permissions of a symlink on a server cannot be changed, because the server can change its target. With nothing selected in a folder that was opened through a symlink, the inspector shows and changes the folder that it leads to. In a window without room for the inspector its commands are disabled; it makes way before the sidebar does. For several search results the values are read from the file system, because nothing refreshes the rows of results. Changing the Modified date is not built yet. The folder size line uses `measureTree` (section 2.4).

### 9.9 Settings and onboarding

Settings are `UserDefaults` values behind `SettingsModel`; every change applies immediately. There is one `SettingsModel` for all windows. `SettingKey` holds the name, default and range of each; a stored value that does not fit counts as not set. When a setting that the engine applies changes, `AppEngine` sends all of `EngineSettings` again with `updateSettings`, one request at a time; `hello` carries them at the start of a session (architecture.md section 5). Tabs and contents are in DS 18.1, with the differences in section 14.

The window shows only settings that something reads. These of DS 18.1 have no reader yet and come with the feature that reads them: home and the last server as new windows, "confirm before", the double-click on remote files, how archives open; the appearance (Auto, Light, Dark), the accent colour line, the sidebar icon size, alternating rows, extensions, relative dates, dimmed icons; default columns and sort, the path bar style, where a new tab opens, the single click in column view; notifications; the Updates and iCloud groups below; the overrides of the editor for a type of file, how long local copies are kept; and, in the tab Terminal, all but the question before a paste and the clipboard of section 9.7. "Store passwords in Keychain" is no setting: each prompt asks (security.md section 15).

- Density, text size, tab bar and hidden files belong to a window. The setting is for new windows, and a change is applied to the open ones too; the View menu changes one window. A restored window keeps its own. "Folders first" is the same for every tab. The view mode is for new tabs.
- "When a file exists" is for copies and moves that a command, a paste or a drop starts without a policy of its own. Duplicate, undo, prepared transfers and drags out of the app are not changed by it. Files that another app promises always ask, because a skipped one would stay in the staging folder, where nobody sees it.
- The number of transfers at once on a connection is the default for new ones (D4): of the Connections window, Connect to Server and the hosts of `~/.ssh/config`.
- Without the warning before an unencrypted password nothing is stored as acknowledged, so it comes again when it is turned on. The Connections tab has two things beyond plain settings: the button Manage Known Hosts…, which opens the sheet of section 9.11, and an iCloud group that shows the account state and the sync state that `ConnectionStore` publishes (security.md section 12.1) as two read-only lines; the switch itself is per connection, in the connection editor (section 7).
- The Editing tab has one setting, the app for Edit in External Editor (transfers.md section 19). Its identifier and name are stored, not its path, so the choice outlives an update or a move. An app that is gone is named in an orange warning, and the default one is used.

The General tab has one group beyond DS 18.1, **Updates** ([ADR 0019](adr/0019-auto-update-sparkle.md)), with two controls: the switch "Check for updates automatically" and the button "Check Now". The switch reads and writes the updater's own setting through the `UpdateControlling` protocol of `AppCore`; it is not a `SettingsModel` key, because Sparkle stores it. Until the user has answered Sparkle's question on the second launch the switch is off, and turning it on counts as the answer. "Check Now" does the same as the menu item of section 9.10 and is disabled while a check is running. The windows that offer, download and install an update are Sparkle's standard ones and are not redesigned. One rule is ours: an update is never installed while transfers are running. When the user chooses to install and `UpdateInstallGate` finds an active job or a remote edit with changes that are not uploaded, the app shows the quit confirmation of section 9.1 with the update wording: Install When Transfers Finish (default), Install Now and Cancel. Install Now sends `prepareShutdown` exactly as Quit Now does (transfers.md section 16).

Onboarding is three skippable steps (DS 18.2). Its Full Disk Access guide opens the Privacy & Security pane of System Settings and re-checks access each time the app becomes active. macOS has no public API to detect Full Disk Access, the probe that used to work fails on macOS 27, and the replacement probe is confirmed only for "not granted" ([research/platform.md](research/platform.md) section 3.9; spike S5). The green check is therefore shown only when the probe defined in local-files.md section 11.2 succeeds in both processes (the app runs it itself and asks the engine with `probeFullDiskAccess`), and nothing else in the app depends on it. Skipping leads to the Access needed pane state later.

### 9.10 Command palette and menu bar

The palette is a borderless `NSPanel` that can become key, attached as a child window to the main window that opened it. `PaletteModel` ranks three sources: every `Command` with its title, binding and `CommandState` (disabled commands are listed with their reason); saved connections; and favourites, recent folders and open tabs. Typing `/` or `~` switches to path mode, which completes against the active pane's file system by calling `list` on the parent folder 150 ms after the last keystroke and cancelling the previous call. Running a result sends the same `Command` a menu item would, so confirmations still apply.

- **Results.** Every word that is typed has to be in the name. The same name comes first, then the start of a word, the inside of one, and letters in their order. Of equals, what can run comes before what cannot, and the commands of macOS, such as Hide, come last. Servers are also found by user and host. Recent Commands are those run from a palette; like Recent Folders they are kept until the app quits.
- **The other pane.** ⌘↩ opens a folder or server there and leaves the active pane. Any other command makes the other pane active, as all commands are for the active pane; if the command is disabled there, nothing changes. Undo, Redo, Cut, Copy, Paste and Select All go to the text field when the window has the keyboard in one, as their menu items do.
- **Paths.** Only folders are offered, hidden ones after a typed `.` or while hidden files show. ⇥ goes on in the selected folder. The name that is typed in full comes first. A link is offered only when its whole name is typed and it leads to a folder. Return before the list has come runs as soon as it is there, and with nothing to choose it goes to the typed folder if that exists. On a server that is not connected nothing is asked.
- **Keys.** `WindowModel.hasPalette` works as `hasSheet` does (section 3.3), so no key of the palette reaches the files behind it, also not the repeats of the key that closed it; only Command Palette… stays enabled, which closes it. An input method gets its keys first. The palette closes when it is no longer the key window or when a sheet begins on its window, and is not restored. The window keeps its first responder, so the focus returns there.

The menu bar is declared once in `AppCommands` (SwiftUI `Commands`) following DS 19.1 with the shortcuts of section 3.1. Dynamic submenus (Open With, Recent Folders, Favourite Servers, Sync Presets, Sort By) are built from the models. Menu items show no images, which matches the macOS 27 default of hiding menu item images ([research/platform.md](research/platform.md) section 1). Three items are added to the menus of DS 19.1: CleanerFiles › Check for Updates…, placed after About CleanerFiles (section 9.9; it is disabled while a check is running); Window › Activity, placed after Connections; and Help › Export Diagnostics…, placed after Release Notes (section 9.11). None has a default shortcut.

### 9.11 Activity log, diagnostics export and known hosts

These three surfaces are required by [security.md](security.md) (sections 6.1, 6.3, 11.2 and 11.4), which also fixes their content and redaction rules. This section fixes where they are and how they are built.

- **Activity log.** The Activity log is a separate window, not a panel or a tab of the main window (decided by the product owner on 2026-12-28). Window › Activity opens the single-instance Activity window (section 1.2). It shows `ActivityLogModel`, an app-wide model in `AppCore` that holds at most 2,000 lines in memory: the app's own warnings and errors and the engine's `logLine` events, newest last. After launch and after an engine restart the model sends `recentLog(2000)` and merges the warnings and errors of the reply by time, so nothing is missing from before the app was listening. The window is a SwiftUI `Table` with the columns Time, Level, Source (module) and Message, a search field that filters by text, a level filter (Warnings and Errors, or Errors only), and the buttons Clear (empties the model, not the engine's buffer) and Export Diagnostics…. Lines are rendered with the "In-app Activity log" column of security.md section 11.2. Nothing is written to disk.
- **Export Diagnostics….** Help › Export Diagnostics… (and the button in the Activity window) opens a sheet on the frontmost window, driven by `DiagnosticsExportModel`: the options "Include server names" and "Include crash reports from the last 7 days", both off; a scrolling preview of the complete text that will be written; Cancel and Save… (default), which opens a save panel. The model asks the engine for `recentLog(2000)`, renders every line with the "Diagnostics export" column, and writes one zip archive with exactly the contents listed in security.md section 11.4. If the engine is not running, the export contains the app's lines only and says so in its first line.
- **Manage Known Hosts….** A button in the Connections tab of Settings opens a sheet with a SwiftUI `Table` of the app-owned known-hosts file: Host, Key Type, Fingerprint (SHA-256, monospaced), Date Trusted. `KnownHostsModel` fills it with `listKnownHosts` each time the sheet opens. A failed request shows a line below the table. Forget (enabled with a selection; ⌫) asks for confirmation, sends `forgetKnownHost(entry)` for each selected row and reloads. The empty state is the "No Known Hosts" text of DS 18.1. The Host Key line of the SFTP connection editor (DS 10.2) shows the entry for that connection's host from the same request, and its Forget button sends the same message.

### 9.12 Help

Help › CleanerFiles Help opens a single-instance Help window: a list of topics on the left with a search field, the topic on the right (decided 2026-12-28). It works offline and sends nothing.

- **Content.** One Markdown file per topic in `Sources/AppUI/Resources/Help/en-GB.lproj/`. A topic uses only one title (level 1), headings (level 2), paragraphs, flat lists, bold, italic and code, which the window renders itself, so no web view and no dependency is needed. Links, images, tables and nested lists are refused, and a test reads every page. A translation is another `.lproj` folder with the same file names.
- **Shortcuts.** The Keyboard Shortcuts topic is a short page followed by every row of `KeyBindingTable`, by menu, also the rows of commands that come later. It is never typed by hand. It follows the shortcuts that count now (section 3.3), also while the window is open. Help › Keyboard Shortcuts opens it. It shows the keys of the table; on layouts where AppKit moves a key (section 3.2) the page sends the reader to the menu.
- **Search.** A topic is found when each word of the search is in its title or text, case and diacritics aside.
- **Upkeep.** A change that a user would notice updates its topic in the same change (roadmap.md section 1.2). Help describes only what the app can do now.

To add a page:

1. Add a file such as `45-quick-look.md`. The number only gives its place in the list; the rest is the topic's identifier, which must not change. The first line is `# ` and the title.
2. Name a menu item by its full path in bold, for example `**Go › Go to Folder…**`, not by its shortcut, which the user may change. `Unit_App_Help` fails when there is no such item or it does not work yet. Keys that are not in section 3.1, such as the arrow keys, are written out.
3. Add the identifier to the list in `Unit_App_Help`.

## 10. Liquid Glass

The rule (DS 3; Apple's guidance quoted in [research/platform.md](research/platform.md) section 2): glass belongs to the navigation and control layer only, that is the toolbar, sidebar, inspector, floating panels, popovers, sheets and menus. It is never used in the content layer. File lists in every view mode, tab strips, path bars, status bars, banners, the transfer table and the terminal are opaque.

| Surface | API | Notes |
|---|---|---|
| Sidebar | `NavigationSplitView` sidebar column | Glass is automatic. No custom background. |
| Inspector | `.inspector(isPresented:)` | Automatic. |
| Toolbar | `.toolbar`; item groups share a capsule | Automatic. No tinted items. |
| Sheets, alerts, popovers, menus | SwiftUI and AppKit standard presentation | Automatic. Only a sheet's default button is tinted. |
| Command palette | `NSGlassEffectView` (`style` `.regular`, `cornerRadius` from DS 6.1) as the panel's content view | The app's only custom glass surface. `NSGlassEffectView` and its properties were read from the macOS 27 SDK. |
| Content area and everything in it | Opaque system colours (DS 4.1) | `NSBackgroundExtensionView`, `backgroundExtensionEffect()` and `glassEffect` are not used anywhere in `PaneUI`. |

Further rules: no glass on glass; no clear variant; no hard-coded radius where a view must be concentric with its container, override `NSView.cornerConfiguration`, which is read-only, and return `.uniformCorners(radius: .containerConcentric)` (type `NSViewCornerConfiguration`, radius type `NSViewCornerRadius`; checked against the SDK in S14). `UIDesignRequiresCompatibility` is ignored on macOS 27, so there is no opt-out to rely on. The platform notes suggest making per-pane bars split-view accessories to get the scroll edge effect; the design spec chose opaque bars instead, and this document follows the design spec.

Accessibility settings:

- Reduce Transparency: system surfaces become opaque by themselves. The palette reads `NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency`, observes `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`, and swaps the glass view for an opaque fill with a border (DS 21).
- Increase Contrast: read from `accessibilityDisplayShouldIncreaseContrast` in AppKit and `colorSchemeContrast` in SwiftUI. The additions in DS 21 (accent rule on the active pane, banner and tab borders, stronger skeleton rows, outlined status marks) are switched on by it.
- Differentiate Without Colour and Reduce Motion: read from the matching `NSWorkspace` properties and SwiftUI environment values; effects in DS 21 and DS 22.
- The system glass tint slider needs no code; the palette, sidebar and toolbar are tested at both ends.

Custom-drawn elements (every row of DS 20) and how each is built:

| Element | Approach | Module |
|---|---|---|
| Per-pane tab strip | AppKit `NSView` with one button per tab; reordering and tear-off with gesture recognisers; it is a drop target | `PaneUI` |
| Name-cell trailing accessory | `NSTableCellView` subclass with a small progress view and label | `PaneUI` |
| Banners | SwiftUI view in the banner slot | `AppUI` |
| Empty, error and offline state views | SwiftUI `ContentUnavailableView` in the state slot | `AppUI` |
| Pane active-state chrome | Properties on `PathBarViewController` driven by `WindowModel.activePane` and the window's key state | `PaneUI` |
| Connection badge | `NSButton` with a menu in the path bar | `PaneUI` |
| Skeleton loading rows | Plain row views drawn by the list view controller while `loading` | `PaneUI` |
| Sync preview table with per-row action pop-ups | SwiftUI `Table` with a `Picker` cell | `AppUI` |
| Batch rename rule stack | SwiftUI list of rule rows | `AppUI` |
| Conflict sheet comparison cards | SwiftUI | `AppUI` |
| Host-key sheets | SwiftUI sheet content | `AppUI` |
| Quick Look placeholder | AppKit view over the panel content, or the static fallback (section 6) | `PaneUI` |
| Command palette | `NSPanel`, `NSGlassEffectView`, SwiftUI content | `AppUI` |
| Terminal emulator | SwiftTerm (architecture.md section 3) | `TerminalUI` |
| Toolbar transfers item with ring | SwiftUI custom toolbar item with a popover | `AppUI` |

## 11. Accessibility, localisation and errors

### 11.1 Accessibility

Requirements are in DS 23; this is how they are met.

- File views use the standard table and collection accessibility of AppKit. Row state words (uploading, being edited, cut, hidden, no access) are added to the row's accessibility value. Row custom actions (DS 23.1) are `accessibilityCustomActions` that send a `Command`.
- The tab strip exposes the tab-group role with radio-button children. Each pane container is a group labelled with position, folder, location kind, connection state and "active".
- Announcements use `NSAccessibility.post(element:notification:userInfo:)` with the announcement notification and the priorities in DS 23.1. They are produced by `AppCore` from model changes (folder loaded, pane switched, transfer finished, connection lost or restored, conflict raised), so each is announced once whatever view is on screen. Listing batches are not announced one by one; only the final count is.
- Sizes and dates are spoken in full words by giving formatters' spoken variants as accessibility labels.
- Full keyboard operation is section 3. No pointer-only interaction exists.
- Every icon-only control has an accessibility label equal to its tooltip and its menu title.

### 11.2 Localisation

- All user-visible strings are in String Catalogs (`.xcstrings`), one catalogue per module that has strings (`AppCore`, `PaneUI`, `AppUI`, `TerminalUI`, and each extension), loaded from that module's bundle.
- The base and only language in v1 is British English (`en-GB`), set as the package's default localisation and the app's development region (architecture.md section 1).
- Keys are stable symbolic identifiers of the form `area.element.purpose` (for example `pane.state.empty.title`), each with a translator comment.
- No string concatenation and no sentence assembled from fragments. A sentence with variable parts is one catalogue entry with placeholders, and names, counts and hosts are passed as arguments.
- Plurals use the catalogue's plural variations ("%lld items"); nothing tests for a count of one in code.
- Numbers, byte sizes, dates, durations and lists use Foundation format styles in the user's locale. Protocol names (SFTP, SCP, FTP, FTPS, S3, WebDAV, SMB) and file names are never localised.
- Layouts must not depend on English string lengths.

### 11.3 Error presentation

- Every message shown to the user is built by `ErrorPresenter` in `AppCore` from the `VFSError` case plus context (the operation, the item name, the host). It returns a title, one explanation sentence, recovery actions and optional details. Raw server text is never placed in a title, explanation, status bar, banner, notification or accessibility announcement. `ErrorPresenter` does not exist yet: until `M9-T04`, the alerts of the file commands take their sentence from `VFSError.transferReason`.
- Raw server text appears only inside a Show Details disclosure, after the redaction specified in [security.md](security.md), and is selectable and copyable.
- The status bar's technical detail (DS 9.2) is built from the case name and, for `.other`, the numeric `domain` and `code`, never from the server's message.
- Where an error appears: a failed listing is a pane state; a lost connection is a banner; a failed job is a transfer row (and a row accessory in the pane); a failed field or inspector change is inline under the control; a failed prompt answer is inline in the sheet. An alert is used only when a direct command fails and has no such place (for example New Folder), and for confirmations of destructive actions.
- `VFSError.cancelled` is never shown as an error.

| `VFSError` case | The message must say | Offered action |
|---|---|---|
| `notFound`, `notADirectory`, `isADirectory` | The item no longer exists or is not the expected kind | Go Back, Reload |
| `alreadyExists` | An item with that name exists | Rename, or the conflict flow |
| `permissionDenied`, `readOnly` | The account or the location does not allow it | Go Back |
| `directoryNotEmpty` | The folder still has contents | none |
| `insufficientSpace`, `quotaExceeded` | The destination is full or over quota | none |
| `nameInvalid` | Which character or rule the name breaks | Edit the name |
| `unsupported` | This server or location cannot do the operation | none |
| `authenticationFailed` | The credentials were not accepted | Try Again (prompts again) |
| `hostKeyRejected`, `certificateRejected` | The connection was stopped because the server's identity was not trusted | Review (reopens the trust sheet) |
| `connectionLost`, `timedOut`, `serverBusy` | The connection dropped or the server did not answer; whether a retry is running | Retry Now |
| `hostNotFound` | The server name could not be found; the name is shown | Edit Connection, Try Again |
| `connectionRefused` | The server refused the connection on that port; host and port are shown | Edit Connection, Try Again |
| `protocolViolation`, `other` | Something unexpected came back from the server | Try Again, Show Details |

Copy for each message follows DS 24.

## 12. Finder Sync and Share extensions

Release 2 (product owner, 2027-01-02). Nothing in this section is in release 1.

The v1 scope is deliberately small (decision record: [ADR 0015](adr/0015-finder-mounting-deferred-extensions-scope.md)).

- **Share extension, "Send to CleanerFiles"**: appears in the system share sheet for file URLs. It has no connection list and no remote browser. It writes the shared files' absolute paths to a handoff file in the app group container (`group.org.crusell.cleanerfiles`), opens `cleanerfiles://send?id=<UUID>`, and finishes. The app reads and deletes the handoff file, brings a main window forward (opening one if needed) and presents the Send sheet (`SendSheetModel`): the items as the source, a list of the sidebar's favourite folders and favourite servers as the destination (a server means its Initial Folder), and the buttons Cancel and Send (default). Send submits one copy `JobSpec`. Items that are not file URLs are not accepted in v1.
- **Finder Sync extension, "Open in CleanerFiles"**: one Finder toolbar item and one context-menu item with that title. It opens `cleanerfiles://open?path=<percent-encoded path>` for the selected folder, the folder containing the selected file, or the window's folder when nothing is selected. The app handles it as `Command.go` in the active pane of the frontmost main window, or in a new window. There are no badges and no other menu items.
- **Services entry, "Open in CleanerFiles"** (`M2-T29`): declared by the app itself through `NSServices` in `scripts/Info.plist` for files and folders, so that a right click in Finder offers it, under Services or Quick Actions as macOS decides, before the extensions exist. It needs no extension, no entitlement and no provisioning profile. Of several items the first folder is shown, and without a folder the one that the first item is in; a package counts as a file. Items that are not there any more change nothing. The folder opens in the active pane of the frontmost main window, which comes forward also from the Dock. Without a window a new one opens. An app that is just being launched gets one second to open its window by itself, because it is not documented whether SwiftUI does so in an app that is launched for a service. The title is in the base language only, like the other texts of `Info.plist`; a translation goes into `ServicesMenu.strings`.
- Sandbox: both extensions are sandboxed although the host app is not. The rule that every macOS app extension must be sandboxed comes from developer-forum reports, not from an Apple documentation page; it is **unverified** ([research/platform.md](research/platform.md) section 6).
- Communication: only the `cleanerfiles` URL scheme and the app group container `group.org.crusell.cleanerfiles` (whether macOS wants the team-prefixed form `W6GD3S4634.org.crusell.cleanerfiles` instead is settled by spike S7). The extensions never open an XPC connection to the engine, never read the Keychain or `ConnectionStore`, and contain no module other than a small shared handoff type. Handoff files older than 1 hour are deleted at app launch.
- Build: the two extensions are the only targets of `Extensions/CleanerFilesExtensions.xcodeproj` besides the UI smoke test bundle; `scripts/bundle.sh` copies the built extensions into `Contents/PlugIns/` and signs them (architecture.md section 3, ADR 0015). Their bundle identifiers are `org.crusell.cleanerfiles.ShareExtension` and `org.crusell.cleanerfiles.FinderSync`.
- Showing a context item for arbitrary folders means registering `/` and mounted volumes as monitored directories, which is common practice but unverified as Apple-endorsed (same source).
- Risk: Finder Sync extensions have been reported failing to load on macOS 26.1 to 26.3, and their status on macOS 27 is unverified. The Finder Sync extension therefore ships only if spike S7 passes. It can be cut without touching anything else: the URL scheme handler and the Share extension do not depend on it.

## 13. Decisions on the design open questions

The recommendation in [design/open-questions.md](design/open-questions.md) is adopted for every question unless noted. **The product owner approved all sixteen decisions as written on 2026-12-28** ([roadmap.md](roadmap.md) section 6, Q5); for the icon in number 16 see also Q6 there.

| # | Question | Decision (approved 2026-12-28) |
|---|---|---|
| 1 | Accent colour | Follow the system accent colour; system blue is only the asset-catalogue fallback. |
| 2 | Selection model | Finder-style selection is the only model. F5 to F8 work by default. Shortcut presets CleanerFiles, Finder-like and Commander-like (section 3.3). |
| 3 | Active pane emphasis | "Standard" by default; "Strong" is a setting and is always on under Increase Contrast. Inactive-pane content is not dimmed. |
| 4 | Tree expansion in list view | Not in v1. The list is flat; column view covers hierarchy. |
| 5 | Remote thumbnails | Not fetched automatically in v1. Type icons, and fetch on Quick Look. |
| 6 | Transfer queue placement | Bottom panel shared with the terminal, plus the toolbar popover and Dock progress. |
| 7 | Sync presets | Yes, minimal: save from the preview, run through Compare and Preview, no scheduling. |
| 8 | Archives | Read-only; zip, the tar family, and 7z and RAR without encryption open as folders, volumes included, and so do ISO images and CAB files (the format list is in protocols.md section 9.1 and ADR 0010); copying out extracts; encrypted zips prompt for a password; encrypted 7z and encrypted RAR are not in v1. The recommendation's "File › Compress" is not adopted (section 14, D6). |
| 9 | Local shell | Not in v1. SSH sessions only. |
| 10 | Command palette | Ship it (⇧⌘P). |
| 11 | Path bar and tab strip | Path bar at the top of each pane; tab strip hidden with one tab, with "Always show tab bar" as a setting. |
| 12 | Base language | British English (`en-GB`) is the base language, as architecture.md section 1 fixes. This is the recommendation's "if not" branch (section 14, D8). |
| 13 | Default button on the first-time host-key prompt | Decided in [security.md](security.md) section 6 and [ADR 0017](adr/0017-host-key-and-certificate-trust.md), and implemented as stated there: "Trust and Connect" is the default on first contact; on a changed key Return and Esc disconnect; on the certificate sheet Cancel is the default; every trust sheet keeps its buttons inactive for 0.75 s after it appears. |
| 14 | Full Disk Access | Recommended during onboarding, never required. |
| 15 | Extensions | Both in release 2 (changed 2027-01-02), Finder Sync subject to spike S7. Scope is section 12, which is narrower than the recommendation (section 14, D7). |
| 16 | Name and icon | The app is named "CleanerFiles", one word, everywhere: in the menu bar (the application menu is "CleanerFiles", with "About CleanerFiles", "Hide CleanerFiles" and "Quit CleanerFiles"), in the Dock, in in-app copy and outside its own windows (the Finder item "Open in CleanerFiles" and the share-sheet item "Send to CleanerFiles"). There is no separate short name: "Cleaner" alone and the earlier three-word working name are not used in any string. The default shortcut preset is named "CleanerFiles". The app ships with a placeholder icon for now; no icon design task is part of v1. |

The "smaller items" at the end of open-questions.md are adopted as written.

## 14. Deviations from the design spec

Each item states what the design spec says, what is built instead, and why. D1 to D9 follow from architecture.md or from the scope given for this document; D10 to D13 follow from platform facts; D14 to D17 follow from protocols.md and security.md; D18 follows from ADR 0019; D19 follows from the product owner's naming decision of 2026-12-28.

| ID | Design spec | Built instead | Reason |
|---|---|---|---|
| D1 | DS 2: window is an `NSSplitViewController` with `NSToolbar`, an `NSOutlineView` sidebar and `NSWindowRestoration` | SwiftUI `NavigationSplitView`, `.inspector` and `.toolbar`, and the window snapshots of section 1.6; only the content area is AppKit | architecture.md sections 1 and 3: SwiftUI shell, `AppUI` owns toolbar, sidebar and inspector. |
| D2 | DS 9.1: column view is `NSBrowser` | One `NSTableView` per column in a horizontal scroll view | architecture.md section 1 names the pane classes; it also gives each column the shared data source and independent loading. |
| D3 | DS 12.2 and 13.2: transfers and sync preview tables are `NSOutlineView` | Transfers: `NSTableView` with expandable rows in `PaneUI`. Sync preview: `NSTableView` in `PaneUI` | S14: a SwiftUI `Table` took 17 to 22 ms per progress update, against a budget of 8 ms. `M4-T04`, sync preview with 10,000 rows: a SwiftUI `Table` blocked for 520 ms while scrolling and 250 ms or more per changed action, and passed 1.5 GB while scrolling. |
| D4 | DS 12.2 and 18.1: simultaneous transfers per server, default 3, global setting | Per-connection option, default 4, range 1 to 8; the global setting is the default for new connections | architecture.md section 6. |
| D5 | DS 16.1 and 18.1: edited files live in a private temporary folder and are kept for a retention period (default 24 hours); DS 17: previews are cached for the session | Files live in the engine cache directory. An edit copy is deleted when its session ends, unless it holds changes not yet uploaded. A preview copy is deleted when the Quick Look panel closes. The "keep local copies for" setting is removed | architecture.md sections 7.4 and 8; transfers.md sections 15 and 19; security.md section 4. |
| D6 | DS 9.1, 19.1, OQ-8: File › Compress creates archives | No Compress command in v1 | architecture.md sections 1 and 3: archives are read-only and `ArchiveBackend` has no writer. |
| D7 | DS 18.3: Finder items "Open in Cleaner" and "Upload with Cleaner…", no toolbar item; Share extension with a connection list and remote folder browser | Section 12: one Finder item (toolbar and context menu), Share hands off to the app | Extensions must not talk to the engine (ADR 0015); a browser inside the extension would need to. |
| D8 | OQ-12 recommends American English as the development language | British English base | architecture.md section 1. |
| D9 | DS 8.3: invalid drop targets include "no permission" and the S3 bucket-list root, refused before the drop | Pre-validation uses `Capabilities.readOnly` and connection state only; other refusals are failed jobs (the engine's pre-flight check refuses the S3 root before any bytes move) | architecture.md section 4.4: the UI decides from capabilities, never from the backend type, and there is no per-directory writability hint in v1. |
| D10 | DS 19.1 and 8.1 shortcuts | Five shortcuts changed, two commands added (section 3.2) | Collisions with system shortcuts, confirmed in S14 with a US layout. |
| D11 | DS 17: a custom preview item view is supplied to the Quick Look panel | A view installed over the panel content, with a static-image fallback | `previewItemURL` is the only content source (platform notes section 3.6). |
| D12 | DS 9.2: the status bar shows detail such as "Permission denied (SFTP status 3)" | Detail is built from the `VFSError` case and numeric code only | architecture.md section 4.5: no raw server text outside Details. |
| D13 | DS 16.2: terminal empty state offers "Open Local Shell"; Follow active pane is always available | No local shell; Follow active pane only with shell integration | architecture.md section 1 (out of scope); idle detection is not otherwise possible over ssh. |
| D14 | DS 10.2: the SFTP editor has a checkbox "Open built-in terminal in the same folder" | No checkbox. Open Terminal Here always starts in the pane's current folder (section 9.7) | protocols.md section 2.1 has no such option; one behaviour needs no setting. |
| D15 | DS 10.2: the FTPS editor has an Encryption choice "Require TLS 1.2 or later / Allow older" | No choice. TLS 1.2 is the fixed minimum | security.md sections 4.1 and 15; protocols.md section 6.9. |
| D16 | DS 19.1: the Window and Help menus have no Activity or Export Diagnostics… item, and no Activity window is designed | Window › Activity opens an Activity window; Help › Export Diagnostics… opens the export sheet (section 9.11), both built from standard controls with no new visual design | security.md sections 11.2 and 11.4 require both surfaces. |
| D17 | DS 18.1: the Connections tab of Settings has no iCloud group, and DS 10.2 lists no "Sync with iCloud" field | An iCloud group with two status lines in the Connections tab (section 9.9), and the "Sync with iCloud" switch in the editor's iCloud section (section 7) | architecture.md section 1 (iCloud sync of connections); security.md section 12.1. |
| D18 | DS 18.1 and 19.1: the General tab has no update settings and the application menu has no Check for Updates… item | An Updates group in the General tab (section 9.9) and CleanerFiles › Check for Updates… (section 9.10); the update windows are Sparkle's standard ones, with no new visual design | [ADR 0019](adr/0019-auto-update-sparkle.md); the product owner approved automatic updates on 2026-12-28. |
| D19 | DS and all mockups under `docs/design/mockups/`: the app carries the earlier three-word working name, shortened to "Cleaner" in menus, window titles, the Finder items and the default shortcut preset | The name is "CleanerFiles" in every string (section 13, question 16); the URL scheme is `cleanerfiles` | The product owner fixed the name on 2026-12-28. The mockups and the design spec are not redrawn; read "CleanerFiles" wherever they show the old name. |

## 15. Spikes

Spike IDs are fixed by [roadmap.md](roadmap.md) milestone 0.

### S7: Finder Sync reliability on macOS 27, and the extension sandbox requirement

- **Questions**: (1) Does a Finder Sync extension that monitors `/` and mounted volumes load reliably on macOS 27.2 and show its toolbar and context items for arbitrary folders? (2) Must extensions inside a non-sandboxed Developer ID app be sandboxed, and what happens if they are not? (3) Can a sandboxed extension hand off to the non-sandboxed app through the `cleanerfiles` URL scheme and the app group container without a privacy prompt under the macOS 27 group-container protection, and must the group be written `group.org.crusell.cleanerfiles` or in the team-prefixed form `W6GD3S4634.org.crusell.cleanerfiles`? (4) Does an extension built by `xcodebuild` from `Extensions/CleanerFilesExtensions.xcodeproj`, copied into `Contents/PlugIns/` of the app that `scripts/bundle.sh` assembled and signed by that script, register with `pluginkit` and load?
- **Method**: build a minimal app with both extensions, signed with Developer ID (no `--deep`), notarised, and installed on a clean macOS 27.2 user account. Enable the extension, then run 20 logins and 20 Finder relaunches and record whether the items appear within 10 s. Repeat the build with the sandbox entitlement removed from the extensions and record what signing, notarisation, `pluginkit` and Finder do. Exercise both handoffs with paths on the boot volume, an external volume and inside Desktop.
- **Pass criteria**: items appear in 40 of 40 trials; the sandboxed build notarises and loads; both handoffs succeed with no prompt and no denial in the log.
- **Fallback**: if (1) fails, cut the Finder Sync extension and add a Finder Services item "Open in CleanerFiles" declared by the main app (`NSServices`), which needs no extension. If (3) fails for the app group, pass the percent-encoded paths in the URL itself. If (4) fails, the extensions' project gets a thin host target that embeds the script-built app's contents, or the Services item replaces Finder Sync and the Share extension is cut (ADR 0015). The answer to (2) is recorded in ADR 0015 either way.

### S14: AppKit table performance inside the SwiftUI shell, and system verification

- **Questions**: (1) Does a view-based `NSTableView` hosted through `NSViewControllerRepresentable` in a `NavigationSplitView` with glass toolbar, sidebar and inspector meet the targets of section 2.7 at 100,000 rows? (2) Do the icon view and the SwiftUI transfer `Table` hold up (100,000 items; 5,000 transfer rows updating at 10 per second)? (3) Do the SF Symbol names in DS 6.3 and the API names and metrics the design spec marks as unverified exist in the macOS 27 SDK? (4) Are the shortcuts of section 3.1 free of system collisions on macOS 27? (5) Can a view be installed over `QLPreviewPanel` content?
- **Method**: a prototype with the real hierarchy of section 1.3, a synthetic stream of 100,000 entries in batches of 1,000 and a real 100,000-file folder on the internal SSD. Measure with signposts and Instruments (Time Profiler, Hitches) on the slowest supported Mac (M1, 8 GB), at 60 Hz and 120 Hz, during batch arrival, scrolling, window resize, sidebar and inspector toggling, re-sort, Select All and type-select; repeat with Reduce Transparency, Increase Contrast and both ends of the glass slider. For (3), a script resolves every symbol name with `NSImage(systemSymbolName:)` and checks `NSViewCornerConfiguration`, `.containerConcentric`, `appearsActive`, toolbar height, default row height and window corner radius against the SDK. For (4), compare against System Settings on a fresh macOS 27 account. For (5), try it.
- **Pass criteria**: every target in section 2.7 is met in every configuration; no SwiftUI layout pass is triggered by a listing batch; the transfer table stays under 8 ms per update on the main actor; every symbol resolves or has a recorded substitute; no shortcut collides.
- **Fallback**: for (1), first simplify cells (fewer subviews, drawn text); if hosting itself is the cost, make the main window an AppKit `NSWindowController` with `NSSplitViewController` and `NSToolbar`, keep SwiftUI for the content of the sidebar, inspector and sheets through `NSHostingController`, and amend ADR 0003. For icon view, replace the flow layout with a grid layout that computes frames arithmetically. For the transfer and sync tables, move them to `NSOutlineView` in `PaneUI` behind the same models. For (3) and (4), record substitutes in this document. For (5), use the static placeholder of section 6.
- **Result (2026-12-28)**: failed against these criteria; the design continues with the changes in sections 1.3, 2.3, 2.6, 2.7 and 9.1. The numbers and open points are in [ADR 0003](adr/0003-ui-stack-appkit-panes-swiftui-shell.md), "Spike result".

## 16. Out of scope for v1

- Tree expansion (disclosure triangles) in list view; Group By.
- Automatic thumbnails for remote items.
- A Commander cursor-and-marks selection mode.
- A local shell in the terminal; splitting the bottom panel to show transfers and terminal together.
- Creating or modifying archives; encrypted 7z and encrypted RAR.
- Text diff in the conflict sheet and in remote-edit conflicts.
- Finder mounting, Finder badges, an upload interface inside the Share extension, sharing non-file items.
- Pasting remote files into Finder; dropping promised files on the sidebar; dragging to the Dock's Trash.
- Native window tabs (panes have their own tabs); reopening a closed tab.
- Sync scheduling and background sync.
- Licensing or trial UI; any language other than British English.
- A custom update interface, beta channels and a commissioned app icon.

## 17. Decisions made while writing

Approved by the product owner on 2026-12-28.

Nothing in the inputs settled these; the simplest option was chosen.

1. Pane chrome that is SwiftUI (banner, state view, bottom panel) is injected into `PaneUI` through the `PaneChromeProvider` protocol, so `PaneUI` stays AppKit-only. The tab strip, path bar and status bar are AppKit.
2. Manual table data source with an index permutation; batches applied at most every 50 ms; listing changes delivered through an `AsyncStream`, not observation.
3. Window state is a Codable snapshot in `UserDefaults` keyed by the scene's `WindowID`; history is capped at 100 entries and 20 are persisted.
4. Stacked layout is a View › Pane Layout item with no default shortcut; closing a pane's only tab asks the window to close (section 2.1).
5. Shortcut fixes and the two focus-region commands of section 3.2; preset contents of section 3.3; bindings stored as preset plus overrides.
6. Type-select is implemented by `PaneUI` with a 1 s buffer; inline rename is not optimistic and does not confirm extension changes.
7. Promised drops are staged in the cache and moved by one job; remote entries are not promised on the general pasteboard; the sidebar does not accept promised files; ⌃⌥-drag makes a symbolic link, not an alias, where the file system has symbolic links.
8. A spring-loaded pane returns to its original folder when the drag ends.
9. Quick Look fetch starts 150 ms after the selection settles; unknown size counts as above the threshold.
10. Test Connection uses `connect`, `stat`, `disconnect` with a 30 s limit; Duplicate does not copy secrets; a password in a quick-connect URL is discarded; exports use the `.cfmconnections` extension.
11. Prompt queue: one sheet per window, arrival order, identical requests share one answer, background requests are cancelled after 2 minutes, and a request is dismissed without the user only when its task is cancelled, which `EngineClient` does on `requestCancelled` and when the engine has gone. A conflict is never answered by the queue and has no limit: its sheet closes when the question is put aside or gone, when its window is ordered out or when the app quits (sections 8 and 9.2).
12. Folder sizes are computed only on request with `measureTree`, at most 2 requests at a time per connection, and kept for the session.
13. String Catalogs use symbolic keys.
14. The URL scheme is `cleanerfiles`; handoff files live in the app group container `group.org.crusell.cleanerfiles` (form confirmed by S7) and expire after 1 hour.
15. "Follow active pane" in the terminal requires shell integration.
16. The Quick Look placeholder check was added to spike S14 instead of creating a new spike.
17. Commands that once had no engine operation (New File, permission changes, link by drag, Calculate Size, the ssh config host list) are built and enabled from `Capabilities` (section 9). In a remote pane the search field is disabled, because recursive remote search is deferred; Filter in Pane filters the current folder.
18. The Activity log is its own window (Window › Activity), Export Diagnostics… is in the Help menu and in that window, and Manage Known Hosts… is a sheet opened from the Connections tab of Settings (section 9.11). The iCloud account and sync states are shown in the Connections tab of Settings.
