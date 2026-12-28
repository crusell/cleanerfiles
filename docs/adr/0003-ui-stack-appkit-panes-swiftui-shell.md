# 0003: AppKit panes inside a SwiftUI shell

## Status

Accepted, 2026-12-28. Pending spike S14 (AppKit table performance at 100,000 rows inside the SwiftUI shell with Liquid Glass chrome; SF Symbol and system metric verification against the macOS 27 SDK).

## Context

CleanerFiles is a dual-pane file manager for macOS 27. Its window has two very different kinds of interface.

The **file panes** show folders that can hold 100,000 entries. [architecture.md](../architecture.md) section 9 requires the first rows within 100 ms and the full listing within 2 s, with entries arriving in batches that must not disturb selection or scroll position. Panes also need precise control of things a file manager lives on: first-responder and key handling (Tab switches panes, bare keys such as Space and Return are commands, type-to-select), inline rename with a field editor, multi-item drag and drop with file promises in both directions, spring-loaded folders, and control of the shared Quick Look panel through the responder chain.

The **shell** is everything around the panes: toolbar, sidebar, inspector, sheets, the Connections window, the sync window, Settings and onboarding. It is mostly forms, lists and standard navigation, and on macOS 27 it must carry Liquid Glass correctly in every accessibility setting.

Platform facts that bear on the choice (from [research/platform.md](../research/platform.md) and section 0 of [design/design-spec.md](../design/design-spec.md)):

- Standard AppKit and SwiftUI components adopt Liquid Glass automatically; apps are told to remove custom backgrounds from toolbars, split views and sidebars. There is no opt-out on macOS 27 (`UIDesignRequiresCompatibility` is ignored).
- Apple's guidance is that glass belongs to the navigation and control layer and must not be used in the content layer. File lists are content.
- On macOS 27, `NSFilePromiseReceiver.receivePromisedFiles` terminates the app unless it is called during the drag-operation callbacks (`prepareForDragOperation`, `performDragOperation`, `concludeDragOperation`). Only AppKit's `NSDraggingDestination` gives direct access to those callbacks.
- `QLPreviewPanel` is controlled through `NSResponder` methods.

The product owner fixed the UI stack as "AppKit file panes inside a SwiftUI shell" (architecture.md section 1). This record explains the decision, draws the boundary exactly and names what could overturn it.

## Decision

1. The shell is SwiftUI, in module `AppUI`: the `App`, all scenes, the menu bar (`Commands`), the toolbar, the sidebar (`NavigationSplitView`), the inspector (`.inspector`), every sheet, alert and popover, the Connections window, the sync window, Settings and onboarding.
2. The content area is AppKit, in module `PaneUI`: one `NSSplitViewController` holding the two panes and the bottom-panel slot. Each pane's tab strip, path bar, status bar and file views are AppKit. List view is a view-based `NSTableView`; column view is one `NSTableView` per column; icon view is an `NSCollectionView`. `NSOutlineView` is reserved for tree expansion in a later version.
3. The boundary is crossed in two fixed ways. SwiftUI hosts the content area through one `NSViewControllerRepresentable`. AppKit hosts small SwiftUI views (pane banner, pane state view, bottom panel) in slots filled with `NSHostingController`s that `AppUI` supplies through a protocol declared in `PaneUI`. `PaneUI` itself never imports SwiftUI.
4. The terminal is an AppKit view from `TerminalUI`, hosted in the SwiftUI bottom panel through `NSViewRepresentable`. The command palette is an `NSPanel` with one `NSGlassEffectView` and SwiftUI content.
5. All state lives in `@MainActor` observable models in `AppCore`. Neither framework's views own state, so a view on either side of the boundary can be rebuilt or moved without loss.
6. Every action is a value of one `Command` enum in `AppCore`. Menus, toolbar, shortcuts, palette and context menus dispatch the same value; only the standard Edit actions travel the responder chain.
7. Glass appears only on shell surfaces, where the system draws it. Nothing in `PaneUI` uses glass, vibrancy or background extension.

The full specification is [ui.md](../ui.md).

## Alternatives rejected

**SwiftUI throughout.** Rejected for the panes, for these reasons:

- Performance and control at 100,000 rows. A file pane needs fixed row heights, cell reuse, row insertion at arbitrary indexes without a full diff, and scroll anchoring while batches arrive. `NSTableView` gives each of these directly. SwiftUI `List` and `Table` decide diffing and layout themselves, and nothing in the research notes shows they meet the 100 ms and 2 s targets with incremental batches.
- File promises. The macOS 27 rule above needs code to run synchronously inside `performDragOperation`. SwiftUI's drop API hands over item providers, not the dragging callbacks.
- Keyboard model. Bare-key commands, Tab as a pane switch, type-to-select and a separate focus row need `keyDown` and first-responder control.
- Inline rename with a field editor that selects the name without its extension, and Quick Look panel control, are responder-chain features.

**AppKit throughout.** Rejected for the shell, for these reasons:

- The shell is dominated by forms and lists: one connection editor form per protocol, eight Settings tabs, the trust and credential sheets, the conflict sheet, the batch rename rule stack, sync setup and onboarding. In SwiftUI these are short declarative views bound to the `AppCore` models; in AppKit each needs a view controller, layout code and manual binding.
- Standard SwiftUI containers adopt Liquid Glass, the scroll edge effect and the accessibility variants without code.
- It would contradict a fixed product decision without a measured reason. It remains the fallback if spike S14 fails (see Spikes).

**AppKit window and split views with SwiftUI only as leaf content** (the structure sketched in design-spec section 2: `NSSplitViewController`, `NSToolbar`, an `NSOutlineView` sidebar). Rejected as the starting point because architecture.md places the toolbar, sidebar and inspector in the SwiftUI module `AppUI`. It is the fallback, not a separate architecture: the models, the `Command` enum and `PaneUI` are unchanged by it.

## Consequences

- Two UI frameworks are in play. The rules of ui.md section 1.1 keep the mixing to named seams, and hosting is at most three levels deep.
- `AppUI` must use a small amount of AppKit for hosting glue (`NSViewControllerRepresentable`, `NSHostingController`, the palette's `NSPanel`, an application delegate). The module table in architecture.md lists only SwiftUI under "may import" for `AppUI`; that table needs AppKit added for this glue.
- The design spec's "build with" suggestions for the window structure, the sidebar, column view and the transfers and sync tables are replaced; ui.md section 14 lists each difference (D1 to D3).
- The transfers and sync preview tables are SwiftUI `Table`s because they live in `AppUI`. They are smaller than file listings but update often; S14 measures them and names the fallback.
- Focus must be managed across the boundary: the active pane is tracked in `AppCore`, not inferred from either framework's focus system.
- Because state and commands sit in `AppCore`, the framework behind any single view can be changed later without touching models or other views.
- `PaneUI` and `AppCore` can be tested without launching SwiftUI scenes; see [testing.md](../testing.md).

## Spikes

**S14** (ui.md section 15). Question: does a view-based `NSTableView` hosted through `NSViewControllerRepresentable` inside a `NavigationSplitView` with glass toolbar, sidebar and inspector meet the 100,000-row targets, and do the symbol names, API names and metrics the design relies on exist in the macOS 27 SDK? Pass: all targets of ui.md section 2.7 in every accessibility configuration, and no SwiftUI layout pass caused by a listing batch. Fallback: simplify cells first; if the hosting itself is the cost, make the main window an AppKit `NSWindowController` with `NSSplitViewController` and `NSToolbar` and keep SwiftUI for sidebar, inspector and sheet content. In that case this ADR is amended, not replaced: decisions 2, 5, 6 and 7 stand.

## Sources

Checked 2026-12-27 unless stated. Further detail in [../research/platform.md](../research/platform.md) sections 1 to 3 and [../design/design-spec.md](../design/design-spec.md) section 0.

- macOS 27 SDK (Xcode 27.1, build 27A9275): `AppKit.framework/Headers/NSGlassEffectView.h`, `NSSplitViewItem.h`, `NSView.h` (`cornerConfiguration`); `QuickLookUI.framework/Headers/QLPreviewItem.h`.
- macOS 27 release notes, AppKit section (`NSFilePromiseReceiver` assertion; menu item images hidden by default): https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes
- Human Interface Guidelines, Materials ("Don't use Liquid Glass in the content layer"): https://developer.apple.com/design/human-interface-guidelines/materials
- Adopting Liquid Glass: https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass
- AppKit updates: https://developer.apple.com/documentation/updates/appkit
- SwiftUI updates: https://developer.apple.com/documentation/updates/swiftui
- `UIDesignRequiresCompatibility`: https://developer.apple.com/documentation/bundleresources/information-property-list/uidesignrequirescompatibility
- `NSFilePromiseProvider`: https://developer.apple.com/documentation/appkit/nsfilepromiseprovider
- `QLPreviewItem`: https://developer.apple.com/documentation/quicklookui/qlpreviewitem
- WWDC26 session 289, "Modernize your AppKit app" (cited by the design spec, checked there 2026-12-27; the platform research did not read any WWDC26 AppKit session page, so API names taken from it are **unverified** until S14): https://developer.apple.com/videos/play/wwdc2026/289/
- WWDC26 session 269 third-party summaries (`appearsActive`, toolbar overflow APIs; **unverified**, the design spec itself says to check the names against Apple's documentation): https://wwdc.ai/2026/269
- The statement that SwiftUI `List` and `Table` do not meet the pane targets is a judgement, not a measurement. No source was found for it; S14 measures the AppKit side only.
