# 0003: AppKit panes inside a SwiftUI shell

## Status

Accepted, 2026-12-28. Amended the same day after spike S14: the shell and the AppKit panes stand; the budget for a listing batch is relaxed and the transfers table is an `NSTableView` ("Spike result").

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
2. The content area is AppKit, in module `PaneUI`: one `NSSplitViewController` holding the two panes and the bottom-panel slot. Each pane's tab strip, path bar, status bar and file views are AppKit. List view is a view-based `NSTableView`; column view is one `NSTableView` per column; icon view is an `NSCollectionView` with the flow layout. Each view mode has its own scroll view, which is added and removed as a whole; the `documentView` of a populated table is never replaced. `NSOutlineView` is reserved for tree expansion in a later version.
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
- The transfers table is an `NSTableView` in `PaneUI`, shown in the bottom panel; its visible cells are updated in place. A SwiftUI `Table` took 17 to 22 ms per update in S14 and missed the 8 ms budget. The sync preview table stays a SwiftUI `Table`: it does not update many times a second. It was not measured.
- Focus must be managed across the boundary: the active pane is tracked in `AppCore`, not inferred from either framework's focus system.
- Because state and commands sit in `AppCore`, the framework behind any single view can be changed later without touching models or other views.
- `PaneUI` and `AppCore` can be tested without launching SwiftUI scenes; see [testing.md](../testing.md).

## Spikes

**S14** (ui.md section 15). Question: does a view-based `NSTableView` hosted through `NSViewControllerRepresentable` inside a `NavigationSplitView` with glass toolbar, sidebar and inspector meet the 100,000-row targets, and do the symbol names, API names and metrics the design relies on exist in the macOS 27 SDK? Pass: all targets of ui.md section 2.7 in every accessibility configuration, and no SwiftUI layout pass caused by a listing batch. Fallback: simplify cells first; if the hosting itself is the cost, make the main window an AppKit `NSWindowController` with `NSSplitViewController` and `NSToolbar` and keep SwiftUI for sidebar, inspector and sheet content. In that case this ADR is amended, not replaced: decisions 2, 5, 6 and 7 stand.

## Spike result

**S14, 2026-12-28: failed against the written criteria; the design continues with changes.** Apple M1, 16 GB, macOS 27.2.1, one 85 Hz display at scale 1.0, ad hoc signature. Report: `spikes/S14-table-performance/RESULT.md`.

| Target | Measured | Result |
|---|---|---|
| First rows within 100 ms, 100,000 entries within 2 s | 41 to 78 ms; 338 to 928 ms | met |
| One batch of 1,000 rows within 8 ms | best variant, scrolled: median 23 to 24 ms, p95 about 28 ms, maximum 40 ms; standard cells up to 79 ms | **not met by any variant** |
| No main-thread block above 100 ms | 95 to 125 ms in some variants; window resize 115 to 134 ms, repeatably | not met for resizing |
| Selection and scroll position kept; no SwiftUI body or update call caused by a batch | yes (SwiftUI layout passes were not counted) | met |
| Re-sort within 300 ms, Select All within 50 ms | 95 to 168 ms with precomputed sort keys (about 1 s with `localizedStandardCompare`); 36 to 38 ms | met |
| Scrolling at 60 pt per frame | no missed frame at 85 Hz; 0 to 6% at 600 pt per frame | met at 85 Hz |
| Transfers table, 8 ms per update | SwiftUI `Table` 17 to 22 ms; `NSTableView` in place 5.9 to 7.4 ms with 7 visible rows | `NSTableView` only, thin margin |

Consequences:

- **The 8 ms budget for a listing batch is replaced by p95 at most 33 ms and no single batch above 50 ms**, measured with 1,000 rows per batch while scrolled. This is a relaxation of the original target, made because no variant met it. It needs self-drawn cells, updated in place, and `indexByName` built off the main actor ([ui.md](../ui.md) section 2.7).
- Hosting in SwiftUI is not the cost (25.6 against 25.7 ms in a plain AppKit window), so the fallback of an AppKit window would not help and is dropped as an answer to performance.
- Replacing the `documentView` of a populated table twice did not return and grew to 9.4 GB. The trigger is unknown, and it did not happen with 2,000 rows. Hence one scroll view per view mode, and a memory-capped regression test.
- Icon view: flow and own grid layout are equal within the noise, so the flow layout stays. Inserting 1,000 scattered items takes 38 to 139 ms.
- All 47 symbol names resolve. `NSView.cornerConfiguration` is read-only and is overridden; the concentric radius is `.uniformCorners(radius: .containerConcentric)`.

Open: Reduce Transparency, Increase Contrast and the glass slider; 60 and 120 Hz and Retina displays; an 8 GB Mac; hitches in Instruments; type-select; a fresh account; a Swedish keyboard layout; the look and events of the Quick Look overlay.

`M1-T13` confirmed this with the real view in an off-screen window: batches are applied with `insertRows`, and cells draw themselves and are rewritten in place only for refreshes, settings and icons. A batch takes p95 17 ms and at most 19 ms, a resize step with 100,000 rows at most 38 ms. Select All misses its budget (roadmap section 9, gap 19). The decision is unchanged.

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
- WWDC26 session 289, "Modernize your AppKit app" (cited by the design spec, checked there 2026-12-27; the platform research did not read any WWDC26 AppKit session page, so API names taken from it were checked against the SDK by S14): https://developer.apple.com/videos/play/wwdc2026/289/
- WWDC26 session 269 third-party summaries (`appearsActive`, `visibilityPriority`, `ToolbarOverflowMenu`; S14 found all three in the SDK): https://wwdc.ai/2026/269
- The statement that SwiftUI `List` and `Table` do not meet the pane targets is a judgement, not a measurement. S14 measured the AppKit side only, plus a SwiftUI `Table` for transfers, which was too slow.
