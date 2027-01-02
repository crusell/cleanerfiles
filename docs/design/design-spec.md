# Cleaner File Manager: visual and interaction design spec

Status: design proposal, v1 scope. Target: macOS 27, Developer ID distribution. Audience: an implementer who has seen none of the planning conversation.

Cleaner File Manager ("Cleaner"; name: OQ-16) is a dual-pane file manager for local files and remote servers (SFTP, SCP, FTP, FTPS explicit and implicit, S3, WebDAV, SMB). File panes are AppKit (`NSTableView`, `NSOutlineView`, `NSBrowser`, `NSCollectionView`) hosted in a SwiftUI shell. This document defines how it looks and behaves. It contains no production code. Decisions still open are in [open-questions.md](open-questions.md); where this spec depends on one, it says "OQ-n" and states the assumed answer.

Conventions: sizes are in points. "Glass" means Liquid Glass, regular variant, unless stated. "Custom" marks anything that needs more than a standard control with light configuration; section 20 collects them all.

## 0. Sources checked

Checked on 27 December 2026. Apple documentation was read from developer.apple.com (the HIG and framework pages via their JSON data endpoints); WWDC26 material from Apple's session page and two third-party session summaries.

| Source | What this spec takes from it |
|---|---|
| HIG, [Materials](https://developer.apple.com/design/human-interface-guidelines/materials) | Glass is a functional layer for controls and navigation that floats above content. "Don't use Liquid Glass in the content layer." Use it sparingly on custom controls. Regular variant for text-heavy surfaces (sidebars, alerts, popovers); clear only over visually rich media. Standard materials for structure inside the content layer. |
| HIG, [Color](https://developer.apple.com/design/human-interface-guidelines/color) | Glass has no inherent colour; tint only to emphasise a primary action. Symbols and text on glass are monochrome by default. Prefer system colours. |
| HIG, [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) | Leading / centre / trailing areas; group by function and frequency; trailing items stay visible; system-managed overflow; allow customisation. |
| HIG, [Sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars) | Sidebar floats in the glass layer; at most two hierarchy levels; sidebar icons follow the user's accent colour; View menu Show/Hide Sidebar. |
| HIG, [Layout](https://developer.apple.com/design/human-interface-guidelines/layout) | Scroll edge effect instead of a solid bar background; extend content under sidebars and inspectors. |
| HIG, [Typography](https://developer.apple.com/design/human-interface-guidelines/typography) | SF Pro is the macOS system font. "macOS doesn't support Dynamic Type." Use the macOS text styles. |
| HIG, [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility), [Motion](https://developer.apple.com/design/human-interface-guidelines/motion) | Honour Increase Contrast, Reduce Transparency, Reduce Motion; prefer system colours; no colour-only meaning. |
| HIG, [Lists and tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables), [Sheets](https://developer.apple.com/design/human-interface-guidelines/sheets), [Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts), [The menu bar](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar), [Windows](https://developer.apple.com/design/human-interface-guidelines/windows), [Split views](https://developer.apple.com/design/human-interface-guidelines/split-views), [Panels](https://developer.apple.com/design/human-interface-guidelines/panels), [Search fields](https://developer.apple.com/design/human-interface-guidelines/search-fields), [Tab views](https://developer.apple.com/design/human-interface-guidelines/tab-views), [Icons](https://developer.apple.com/design/human-interface-guidelines/icons) | Alternating rows for large tables; column heading style; sheet and alert button order and wording; menu order and naming. |
| Developer docs, [Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/liquid-glass) and [Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass) | Standard AppKit and SwiftUI components adopt glass automatically. Remove custom backgrounds from toolbars, split views and sidebars. Use concentric corner shapes. Background extension under sidebars and inspectors. |
| Developer docs, [AppKit updates](https://developer.apple.com/documentation/updates/appkit) | `NSGlassEffectView`, `NSGlassEffectContainerView`, `NSButton.BezelStyle.glass`, `NSBackgroundExtensionView`, split-view accessory view controllers, prominent tinted toolbar items, `prefersCompactControlSizeMetrics`. |
| WWDC26 session 289, [Modernize your AppKit app](https://developer.apple.com/videos/play/wwdc2026/289/) | macOS 27 refines sidebars, scroll edge effects and toolbar items automatically; new interactive glass response on click; `NSViewCornerConfiguration` with `.containerConcentric`; gesture recognisers and view-based APIs replace `mouseDown` overrides; `autorecalculatesKeyViewLoop`; state restoration. |
| WWDC26 session 269 summaries ([wwdc.ai](https://wwdc.ai/2026/269), [field notes](https://wwdc-field-notes.losjet.com/posts/swiftui-macos)) | Apps built with the 2027 SDK get the refreshed glass automatically; glass follows the system tint slider (clear to tinted); `appearsActive` environment value for inactive-window dimming; toolbar visibility priority and overflow APIs. Third-party summaries: verify exact API names against Apple's docs before coding. |

Measured on macOS 27.2.1 in spike S14: toolbar 52 pt, window corner radius 16 pt, default table row 24 pt with 17 pt horizontal cell spacing, table header 28 pt, sidebar rows 32 pt, list content starting at x = 16 pt. The values in this spec are design targets; where the system supplies a metric, the system wins.

## 1. Design principles

1. **Content first.** File lists get the most pixels and the most contrast. Chrome is quiet, monochrome and gets out of the way.
2. **Glass is for navigation and controls, never for files.** Glass floats above the content layer. File lists, path bars, status bars, the transfer table and the terminal are opaque.
3. **System before custom.** Use a standard control unless it cannot do the job. The system keeps standard controls correct across appearances, accessibility settings and future OS releases.
4. **Keyboard first.** Every action has a menu item; every menu item can have a shortcut; every shortcut can be changed. The pointer is never required.
5. **One accent, used sparingly.** Colour means something: selection, the default action, or a state (success, warning, error). State is never colour alone.
6. **Local and remote feel the same.** A remote folder is a folder. Differences (latency, disconnection, permissions) appear as states of the same views, not as different screens.
7. **Safe by default.** Destructive or trust-changing actions are explicit, previewed where possible, and never the default button.
8. **Honest progress.** Anything that takes time shows what it is doing, how far it is, and how to stop it.

## 2. Window anatomy

Mockup: [01-main-window.html](mockups/01-main-window.html). With inspector: [02-views-and-inspector.html](mockups/02-views-and-inspector.html). With bottom panel: [06-transfers.html](mockups/06-transfers.html), [09-terminal-archive-remote-edit.html](mockups/09-terminal-archive-remote-edit.html).

```
┌──────────┬───────────────────────────────────────────────────┬───────────┐
│          │ Toolbar (glass groups over content, no bar fill)  │           │
│ Sidebar  ├─────────────────────────┬─────────────────────────┤ Inspector │
│ (glass,  │ Tab strip (≥2 tabs)     │ Tab strip               │ (glass,   │
│ floating)│ Path bar                │ Path bar                │ optional) │
│          │ [Banner, when needed]   │ [Banner]                │           │
│          │ File view (opaque)      │ File view (opaque)      │           │
│          │ Status bar              │ Status bar              │           │
│          ├─────────────────────────┴─────────────────────────┤           │
│          │ Bottom panel: Transfers | Terminal (optional)     │           │
└──────────┴───────────────────────────────────────────────────┴───────────┘
```

Structure: one `NSSplitViewController` with three items (sidebar, content, inspector). The content item holds a vertical split: the pane area on top (a horizontal `NSSplitView` with two panes) and the bottom panel below.

| Region | Size | Build with | Material |
|---|---|---|---|
| Window | Default 1280 × 780, minimum 760 × 480. Full-size content view, unified toolbar. Restores size, panes, tabs, paths and panel state on launch (`NSWindowRestoration`). | `NSWindow` | n/a |
| Sidebar | Default 204, min 160, max 320. Collapsible (⌃⌘S). Inset 8 from window edges, floating. | `NSSplitViewItem(sidebarWithViewController:)` hosting a source-list `NSOutlineView` | Glass (automatic) |
| Toolbar | System height (target 52). | `NSToolbar`, unified style | Glass item groups; no bar background; scroll edge effect under it |
| Pane | Min width 280 each. Divider 1 pt, 9 pt hit area, double-click equalises. | Custom container view per pane | Opaque |
| Tab strip | 28 high. Shown when the pane has two or more tabs, or always if View › Show Tab Bar is on. | **Custom** (section 6.2) | Opaque, `windowBackgroundColor` |
| Path bar | 30 high. | `NSPathControl` (standard style) plus trailing accessory | Opaque, `windowBackgroundColor` |
| Banner | 30 min height, grows to two lines. Only when there is something to say. | Plain view above the scroll view | Opaque tinted fill (section 4) |
| File view | Fills the pane. | `NSTableView` / `NSBrowser` / `NSCollectionView` in `NSScrollView` | Opaque, `textBackgroundColor` |
| Status bar | 22 high. | Plain view with one text field | Opaque, `windowBackgroundColor` |
| Inspector | Default 252, min 220, max 360. Hidden by default (⌥⌘I). | `NSSplitViewItem(inspectorWithViewController:)`, SwiftUI content | Glass (automatic) |
| Bottom panel | Default 240, min 120, max 60% of window height. Hidden by default. Spans both panes. | `NSSplitView` item with a 34 pt header | Opaque |

### 2.1 Toolbar

Left to right. Items in one group share one glass capsule. Default set; the toolbar is user-customisable (View › Customise Toolbar…).

| Group | Items | Notes |
|---|---|---|
| Navigation (leading) | Back, Forward | Act on the active pane. Long-press shows history. |
| Title | Active pane's folder name (title) and location (subtitle) | Subtitle: volume and free space for local; `host — PROTOCOL` for remote. |
| View (centre) | Icons, List, Columns | Segmented, selects the active pane's view mode. |
| Actions (centre) | New Folder, Synchronise, Share, More (…) | More holds: New File, Rename Items…, Compress, Edit in External Editor, Get Info. First to overflow. |
| Connect (centre) | Connect | Label and icon. Opens the Connect to Server sheet. |
| Panels (trailing) | Transfers, Terminal | Terminal toggles the bottom panel on its Terminal tab. Transfers shows a progress ring and active count while transfers run. Clicking Transfers opens the popover summary (section 12.1) when the panel is hidden, and hides the panel when it is showing the Transfers tab; the popover's Show All link and ⇧⌘J open the panel. |
| Search (trailing) | Search field | Collapses to a button when the window is narrow. Scope: active pane's folder, recursive. |
| Inspector (trailing) | Inspector toggle | Always visible. |

No toolbar item is tinted by default. The toolbar never shows destructive actions.

### 2.2 Sidebar

Sections, in order: **Favourites** (user folders, reorderable, drop a folder to add), **Locations** (volumes, with eject), **Servers** (saved connections marked as favourite, with a status mark, section 4.3), **Tags** (Finder tags). Sections collapse. Two levels at most: a server row never expands into a folder tree.

Behaviour: click or Return opens the item in the active pane. ⌘-click or ⌘Return opens it in a new tab of the active pane. ⌥-click opens it in the other pane. Clicking a disconnected server connects it. Rows are drop targets and spring-load. The selected row reflects the active pane's location when it matches a sidebar item; otherwise nothing is selected.

### 2.3 Pane

A pane is one location shown in one view mode, with its own tabs, history, sort order, column set and selection. Exactly one pane is active at a time (section 7). Single-pane mode (⌃⌘D) hides the inactive pane; its state is kept.

Path bar (position and tab-strip visibility: OQ-11): breadcrumb of the current location. The first crumb is the root (home, volume, or server). Click a crumb to go there; drag a crumb as a file reference; drop onto a crumb to copy or move there. ⇧⌘G replaces the bar with an editable text path with completion (Return goes, Esc cancels). Trailing accessory on remote panes: a connection badge (status mark, protocol or state text); clicking it shows a menu with Disconnect, Reconnect, Open Terminal Here, Copy URL.

Status bar text, one line, centred, secondary colour: `N items, M selected (size) · free space` for local; `N items · host` for remote. During loading and errors it carries the state text (section 9).

### 2.4 Inspector

Shows details of the active pane's selection; with nothing selected, of the current folder; with several items, a summary (count, total size). Sections: preview and name; General (kind, size, where, dates, tags); Permissions (owner, group, everyone as pop-ups, plus octal; editable on local and SFTP); More Info by backend (S3: storage class, ETag, object URL, public or private; WebDAV: ETag, lock; archive member: packed size, ratio); Remote counterpart when the item is being transferred or edited. Changing a remote permission applies immediately and shows inline progress and inline errors under the changed row.

Inspector states: **empty** (no location, for example a disconnected pane: "No Selection"); **loading** (values that need a round-trip, such as folder size or S3 metadata, show a small spinner in place of the value and fill in when ready; folder sizes are calculated only on request via a "Calculate" link); **error** (a value that could not be read shows an em dash with a tooltip giving the reason; a failed change reverts the control and shows the reason beneath it); **offline** (values from the last listing are shown, editable controls are disabled, and a footnote reads "Offline. Showing details from 14:02.").

### 2.5 Bottom panel

One panel, two tabs: **Transfers** (section 12) and **Terminal** (section 16). Header (34 pt): tab segmented control at the leading edge, then tab-specific controls, then a close button. It is content, so it is opaque. Placement of the queue is OQ-6. Show Transfers is ⇧⌘J; Show Terminal is ⌃`. Pressing the shortcut for the visible tab hides the panel.

## 3. Liquid Glass: where it is used and where it is not

Rule: glass only on the navigation and control layer. Never apply glass, vibrancy or translucency inside a file view.

| Glass (regular variant) | Why |
|---|---|
| Sidebar, inspector | System split-view items; automatic. |
| Toolbar item groups | System; automatic. Uses the macOS 27 interactive response on click. |
| Sheets, alerts, popovers, menus, context menus | System; automatic. |
| Command palette panel | **Custom**: `NSPanel` whose content is an `NSGlassEffectView`. The only custom glass surface in the app. |
| Drag image count badge, Quick Look panel chrome | System. |

| Deliberately not glass | Treatment |
|---|---|
| File lists in every view mode | Opaque `textBackgroundColor`. Alternating rows use the system alternating colours. |
| Tab strip, path bar, status bar, banners | Opaque `windowBackgroundColor` (banners: opaque tinted fill). They belong to the pane's content, scroll with nothing, and must stay legible over nothing. |
| Bottom panel (transfer table, terminal) | Opaque. The terminal uses its own background colours. |
| Sync preview table, batch rename preview, connection editor form, settings forms | Opaque content. Group boxes use the standard grouped-form fill. |
| Onboarding window background | Standard window material; no custom glass. |

Other rules:

- No glass on glass. Controls inside the sidebar, inspector, sheets and palette are plain (no glass bezel).
- No clear variant anywhere. The app has no media-rich backdrop that would justify it.
- Tint: only the default button of a sheet or alert (system prominent style, accent colour). No tinted toolbar items, no tinted sidebar.
- No custom backgrounds, borders or shadows on the toolbar, sidebar or inspector. Let the system draw them.
- Content under the toolbar uses the scroll edge effect (system) so the toolbar has no hard bottom line; the first pane element under it (tab strip or path bar) is opaque, so file rows never scroll under toolbar glass.
- The sidebar and inspector float over the window background, not over file content. Do not extend file lists under them: a list scrolling under the sidebar would hurt legibility and gain nothing. `NSBackgroundExtensionView` is not used.
- Corners: custom views near container corners override `cornerConfiguration` and return `.uniformCorners(radius: .containerConcentric)` (bottom panel corners, palette rows, banners in sheets). Never hard-code a radius that must match a container.
- The system glass tint slider (clear to tinted) and Reduce Transparency are honoured automatically by system surfaces. The palette must be tested at both ends of the slider.

## 4. Colour

Use system semantic colours only. No hard-coded hex values in the app. The mockups approximate these colours for illustration.

### 4.1 Roles

| Role | Token (`NSColor`) |
|---|---|
| Primary text, file names | `labelColor` |
| Secondary text (dates, sizes, status bar, crumbs) | `secondaryLabelColor` |
| Tertiary (placeholders, disabled, chevrons) | `tertiaryLabelColor` |
| Content background | `textBackgroundColor`; rows: `alternatingContentBackgroundColors` |
| Pane chrome background (tabs, path, status) | `windowBackgroundColor` |
| Separators | `separatorColor` |
| Selection, active pane | `selectedContentBackgroundColor`, text `alternateSelectedControlTextColor` |
| Selection, inactive pane or inactive window | `unemphasizedSelectedContentBackgroundColor`, text `labelColor` |
| Accent (default button, links, progress, drop targets, sidebar icons) | `controlAccentColor` |
| Focus ring | `keyboardFocusIndicatorColor` |
| Success / connected | `systemGreen` |
| Warning / reconnecting / needs decision | `systemOrange` |
| Error / offline / destructive | `systemRed` |

Accent: the app follows the user's system accent colour (OQ-1). The asset catalogue's `AccentColor` is system blue as fallback.

### 4.2 Banner fills

Banners are opaque: the content background mixed with 12% of the state colour (orange for warning, red for error); neutral banners use the alternating-row fill. Text stays `labelColor`. The leading symbol carries the state colour.

### 4.3 State is never colour alone

| State | Colour | Symbol / shape | Text |
|---|---|---|---|
| Connected | green | filled circle | "Connected" or protocol name |
| Reconnecting | orange | filled circle, pulsing (static under Reduce Motion) | "Reconnecting" |
| Offline (lost) | red | filled circle; with Differentiate Without Colour: `exclamationmark.circle.fill` | "Offline" |
| Disconnected (idle) | none | hollow circle | "Disconnected" |
| Sync: copy | green | arrow in direction of copy | "Copy" |
| Sync: update | accent | arrow in direction | "Update" |
| Sync: delete | red | `trash` | "Delete" |
| Sync: conflict | orange | `exclamationmark.triangle` | "Conflict" |
| Sync: same | tertiary | `equal` | "Same" |

### 4.4 File icons

Use real system icons (`NSWorkspace.icon(for:)` by content type for remote and archive members; actual file icons and Quick Look thumbnails for local files). Never draw custom file-type icons. Tag colours use the system tag colours.

## 5. Typography

SF Pro via system text styles; SF Mono for paths in edit mode, fingerprints, octal permissions, rename patterns and the terminal. Never set a font by name.

| Use | Style (macOS) | Size / weight |
|---|---|---|
| Window title | system toolbar title | 13–15 semibold (system) |
| Toolbar subtitle, column headers, status bar, badges, hints | Subheadline / Footnote | 11 regular (headers 11 semibold) |
| File name in lists | Body | 13 regular (12 in Compact) |
| Secondary list columns (date, size, kind) | Callout | 12 regular, `monospacedDigit` |
| Path bar, tab titles, banners, transfer rows | Callout | 12 regular; current-folder crumb 12 semibold in the active pane |
| Form labels and values | Body | 13 |
| Sheet title | Headline | 13 bold (alerts) / 15 semibold (sheets, Title 3) |
| Empty-state title | Title 3 | 15 semibold |
| Onboarding title | Title 1 | 22 bold |
| Terminal | SF Mono | 12 default, user-adjustable 9–24 |

Numbers in columns and progress use tabular (monospaced) digits. Sizes use `ByteCountFormatStyle` (file style); dates use relative formatting for today and yesterday, otherwise abbreviated date and time, in the user's locale. File names truncate in the middle; other text at the tail. Text in the UI uses sentence case for body and labels, title case for menu items, buttons and titles, following the HIG. The mockups use British spelling ("Favourites", "Synchronise"); that is a localisation choice (OQ-12).

Text size: macOS has no Dynamic Type. Cleaner provides its own list text size setting, 10–18 pt, default 13 (Settings › Appearance; View › Bigger ⌘+ / Smaller ⌘−; per window, remembered). Row height and icon size scale with it (section 8). Chrome text follows the system.

## 6. Spacing, shape, iconography

### 6.1 Spacing and shape

4 pt grid. Common values: 4 (icon to label), 8 (between controls, sidebar insets), 12 (toolbar edge inset, group padding), 16–20 (sheet padding), 24 (form side margins).

List rows are inset 4 pt from the pane edges with a 6 pt selection corner radius (the system inset table style). Adjacent selected rows join into one shape (system behaviour). Custom corner radii: tabs 6, banners inside sheets 8, group boxes 10, palette 20 (concentric with its rows at 8). Buttons use system shapes (capsule at regular size on macOS 26 and later); do not set `prefersCompactControlSizeMetrics`.

### 6.2 Per-pane tab strip (custom)

Native window tabs cannot serve two panes in one window, so each pane has its own strip. It should look like a quieter, smaller cousin of Finder's tab bar.

- Tabs share the pane width equally, max 200 each, min 90; beyond that the strip scrolls horizontally and shows a trailing overflow menu.
- Tab content: 13 pt location icon, title (folder name, or server name at a server root), close button on hover at the leading edge. Remote tabs with a lost connection show the orange or red status mark in place of the icon.
- Selected tab: content-background fill with a hairline stroke; others: no fill, secondary text. A "+" button at the trailing end.
- Interactions: click selects; drag reorders; drag to the other pane moves the tab; drag out of the window opens a new window; middle-click or the close button closes; double-click on empty strip space opens a new tab; dragging files over a tab for 0.6 s selects it (spring-loading).
- Build as a SwiftUI view or an `NSView` with one button per tab. Accessibility role: tab group, each tab a radio button (section 23.1).

### 6.3 SF Symbols

Monochrome rendering, regular weight, medium scale in the toolbar and sidebar; hierarchical rendering only for the large empty-state symbols. Verify every name in the SF Symbols app for the macOS 27 SDK before use; substitute the nearest equivalent if a name is unavailable.

| Purpose | Symbol |
|---|---|
| Back / Forward | `chevron.left` / `chevron.right` |
| View: icons / list / columns | `square.grid.2x2` / `list.bullet` / `rectangle.split.3x1` |
| New Folder / New Tab | `folder.badge.plus` / `plus` |
| Synchronise | `arrow.triangle.2.circlepath` |
| Share / More | `square.and.arrow.up` / `ellipsis` |
| Connect, server (SFTP, SCP, FTP, FTPS, SMB) | `server.rack` |
| S3 / WebDAV | `cloud` / `globe` |
| Transfers / upload / download | `arrow.up.arrow.down` / `arrow.up` / `arrow.down` |
| Terminal | `apple.terminal` |
| Sidebar / Inspector toggles | `sidebar.leading` / `sidebar.trailing` |
| Search | `magnifyingglass` |
| Home, Desktop, Documents, Downloads, volume | `house`, `menubar.dock.rectangle`, `doc`, `arrow.down.circle`, `externaldrive` |
| Encrypted / not encrypted | `lock` / `lock.open` |
| Host key, SSH key | `key` |
| Warning / error | `exclamationmark.triangle` (orange) / `exclamationmark.triangle.fill` (red) |
| Offline | `wifi.slash` |
| Remote editing | `pencil` (row accessory), `pencil.circle` (banner) |
| Archive | `doc.zipper` |
| Pause / resume / stop / retry | `pause.fill` / `play.fill` / `xmark` / `arrow.clockwise` |
| Reveal | `magnifyingglass.circle` |
| Sync actions | `arrow.right`, `arrow.left`, `trash`, `exclamationmark.triangle`, `equal` |
| Quick Look, Get Info | `eye`, `info.circle` |
| Tag dot | `circle.fill` in the tag colour |

The mockups use hand-drawn stand-ins for these symbols; do not copy their shapes.

## 7. Active and inactive pane

Exactly one pane is active: the one whose file view is first responder, or was last first responder while focus is in the sidebar, toolbar, inspector or bottom panel. Commands (toolbar, menus, sidebar clicks, F5/F6 source) apply to the active pane. Tab switches panes; clicking a pane activates it (the click also selects, as in Finder).

| Element | Active pane | Inactive pane |
|---|---|---|
| Selection | Emphasised: accent fill, white text | Unemphasised: grey fill, normal text |
| Current-folder crumb | `labelColor`, semibold | `secondaryLabelColor`, regular |
| Other crumbs, tab titles, status bar | unchanged | unchanged |
| File names and icons | full contrast | full contrast (never dimmed by default; OQ-3) |
| Keyboard focus row (section 8) | visible | hidden |
| Increase Contrast only | 2 pt accent rule along the top edge of the path bar | none |

Both treatments are what `NSTableView` does for first-responder state, so the list part needs no custom drawing. When the window is inactive, both panes use the unemphasised selection and the crumb weight stays (so the user sees which pane will receive input on return). Use `appearsActive` (SwiftUI) or `NSWindow.isKeyWindow` for custom chrome.

## 8. Selection, focus, drag targets, density

Mockup: [14-appearances-and-states.html](mockups/14-appearances-and-states.html).

### 8.1 Selection and keyboard focus

Finder model (OQ-2): the selection is the cursor. Arrow keys move the selection; ⇧-arrows extend; ⌘-click toggles; ⇧-click extends; ⌘A selects all; type-to-select jumps by prefix. ⌥↑ / ⌥↓ move a keyboard focus row without changing the selection, and ⌥↩ toggles the focused row, so non-contiguous selection works from the keyboard. The focus row is drawn as a 2 pt inner ring in the focus colour, only in the active pane and only after the focus row has been used. The parent folder row ".." (off by default) is never selected; when the keyboard is there it has the same ring.

Rename in place: Return on one selected item edits its name (name without extension pre-selected). With several items selected, Return opens Batch Rename (section 14). Esc cancels.

### 8.2 Row states

| State | Treatment |
|---|---|
| Rest | Alternating row fill (can be turned off in Settings). |
| Hover | None in lists (matches Finder). Tabs, crumbs and toolbar items show system hover. |
| Selected | Section 7. |
| Cut / pending move | Icon and name at 50% opacity until pasted or cancelled. |
| Hidden file (when shown) | Icon and name at 50% opacity. |
| Parent folder row (when shown) | Folder icon and "..", at full opacity; the other columns are empty. VoiceOver reads "Enclosing folder" and the name of that folder. |
| Transferring | Trailing accessory in the name cell: 14 pt determinate progress ring and percentage (11 pt, secondary). The Size column shows the final size. |
| Being edited remotely | Trailing accessory: `pencil` and "Editing". While uploading after a save: progress ring. On failure: `exclamationmark.triangle` in red. |
| Unreadable / no permission | `lock` badge on the icon; opening shows the error state (section 9). |
| Stale (cached listing while offline) | All rows at 50% opacity; banner explains (section 9). |

The trailing accessory is a small view in the name cell (`NSTableCellView` subclass, **custom** but simple). In icon view the same information is a badge on the icon's bottom-trailing corner; in column view it replaces the chevron.

### 8.3 Drag and drop

- Drag sources: rows, icons, crumbs, tabs, sidebar items, transfer rows (to re-target is not supported; dragging a completed transfer drags the destination file).
- Drag image: the dragged icons stacked, with the system count badge.
- Drop on a folder row, crumb, tab or sidebar item: the target gets a 2 pt accent ring and a 14% accent fill (the standard `NSTableView` drop highlight); spring-loads after 0.6 s.
- Drop between rows in a pane (into the current folder): 2 pt accent ring inset around the whole file view.
- Default operation follows Finder: same volume or same server moves; different volume or server copies. ⌥ forces copy (green plus badge), ⌘ forces move, ⌃⌥ makes an alias or symlink (local only). The status bar of the target pane shows the pending action while dragging: `Copy 3 items to "assets" on web01`. For ⌘ over another volume it says `Items can’t be moved to another volume yet`.
- Invalid target (read-only archive, no permission, S3 bucket list root): no highlight, the cursor shows the system "not allowed" badge, and the status bar says why.
- Drops from other apps and from Finder are accepted everywhere a pane drop is. Drags to Finder and other apps from remote panes use file promises; a transfer row appears.
- Use the pasteboard-writer delegate methods and gesture-based dragging, not `mouseDown` overrides.

### 8.4 Density

| Density | Row height | Name text | Icon | Notes |
|---|---|---|---|---|
| Compact | 20 | 12 | 16 | For large listings and small displays. |
| Regular (default) | 24 | 13 | 16 | |
| Comfortable | 28 | 13 | 18 | Easier pointer targets. |

Density is a per-window setting with an app default (Settings › Appearance; View › Density). The list text size setting (section 5) scales on top: row height = text line height + 8 (Compact + 4, Comfortable + 12), minimum as in the table. Icon view sizes: 48, 64 (default), 96, 128. Column view uses the same row metrics as list view. The transfer table uses 30 pt rows at every density.

## 9. Pane content and states

Mockups: [03-pane-states.html](mockups/03-pane-states.html), views in [02-views-and-inspector.html](mockups/02-views-and-inspector.html).

### 9.1 View modes

| Mode | Build with | Details |
|---|---|---|
| List (⌘2, default) | `NSTableView` (flat) | Columns: Name (always), Date Modified, Size, Kind; optional: Date Created, Permissions, Owner, Tags; remote extras by backend (S3 Storage Class). Sortable by clicking headers; folders sort first by default (setting). Column set, order and widths are per pane and remembered per location type (local, each backend). Header context menu toggles columns. Disclosure triangles are off in v1 (flat list; navigating into a folder replaces the listing), which keeps remote listings cheap (OQ-4). |
| Columns (⌘3) | `NSBrowser` | Standard Miller columns with a final preview column (thumbnail, name, kind, size, key dates). Column width 190 default, resizable. On remote backends each column loads independently with its own inline spinner. |
| Icons (⌘1) | `NSCollectionView`, flow layout | Grid with system file icons or thumbnails; name below, two lines max, middle truncation. Remote thumbnails are not fetched automatically; images show the type icon until Quick Look is used (OQ-5). |

All modes share selection, drag and drop, context menu, type-to-select, rename, Quick Look and the states below.

Context menu (same items as the File and Edit menus, in this order): Open, Open With ▸, Edit in External Editor (remote), Quick Look; Copy to Other Pane, Move to Other Pane; Rename, Rename Items…, Compress or Extract, Duplicate; Copy, Copy Path, Copy URL (remote); Get Info, Calculate Size, Tags…; Share…; Move to Trash (local) or Delete… (remote). On empty space: New Folder, New File, Paste, View options, Open Terminal Here.

Search (⌘F) focuses the toolbar field and searches the active pane's folder recursively; results replace the listing with a "Searching 'x' in Folder" scope bar (banner slot) offering This Folder / Subfolders / This Mac (local) and a Done button. Filter in Pane (⌥⌘F) shows a small field in the banner slot that filters the current listing by name as you type; Esc clears and closes.

### 9.2 States

Every pane is always in exactly one of these states. Loading and error states never block the other pane or the window.

| State | Trigger | What the user sees | Actions |
|---|---|---|---|
| Content | Listing loaded | The file view. | n/a |
| Empty folder | Listing has no items | Centred: `folder` symbol, "Folder Is Empty", hint "Drop files here, or press ⇧⌘N to create a folder." Still a drop target. | n/a |
| Loading | Listing requested, nothing to show yet | After 150 ms: skeleton rows (grey bars) under the real column header. Status bar: spinner and "Loading… N items so far". Never a blocking overlay. Listings stream in when the backend supports it; rows appear sorted as they arrive, and the skeleton goes once the first batch lands. | Esc or ⌘. stops and returns to the previous folder. |
| Connecting | Opening a server location before the first listing | Centred spinner, "Connecting to host…", the current step in secondary text ("Verifying host key", "Authenticating"). Badge: orange, "Connecting". Trust and credential sheets (section 11) appear from this state. | Cancel (Esc) returns to the previous location. |
| Refreshing | Reload of a visible listing | Existing rows stay. Status bar: spinner and "Updating…". | n/a |
| Error (folder) | Listing failed: permission denied, not found, timeout | Centred: `exclamationmark.triangle`, title "Can't Open "name"", one sentence saying why in plain words, buttons Go Back and Try Again. Status bar carries the technical detail (for example "Permission denied (SFTP status 3)"). | Go Back (default), Try Again |
| Reconnecting | Connection dropped, automatic retry running | Last listing stays, rows at 50% opacity, not editable. Orange banner: "Reconnecting to host… Attempt 2 of 5, next try in 4 s. Listing shown may be out of date." Badge: orange, "Reconnecting". | Retry Now, Disconnect |
| Offline | Retries exhausted, or network unreachable | Cached listing at 50%. Red banner: "Connection lost. host is unreachable (reason). N transfers paused." Badge: red, "Offline". Reconnects automatically when the network returns. Without a cached listing, as after a first connect: the centred view of Disconnected under the banner. | Reconnect, Show Transfers |
| Disconnected | User disconnected, or idle timeout | Centred: `server.rack`, "Not Connected", one line saying why, default button Connect, hint about ⌘K. Badge: hollow, "Disconnected". | Connect |
| Access needed | macOS privacy protection blocks a local folder | Centred: `lock`, "Cleaner Needs Access to "Desktop"", explanation, button Open System Settings. | Open System Settings |
| No results | Search or filter matched nothing | Centred: `magnifyingglass`, "No Results for "query"", scope line, link to widen the scope. | Widen scope |
| Not connected (new tab on a server) | Tab restored from a previous session | Same as Disconnected; connects on first activation of the tab if "Reconnect automatically" is on for that connection. | Connect |

Rules for all states: titles in title case, one explanatory sentence, at most two buttons, the safe action is the default. Empty and error views are plain views placed over the scroll view; the pane's tab strip, path bar and status bar stay in place so the user keeps their bearings. Operations queued while offline (transfers, uploads of edited files) pause and resume automatically; destructive operations (delete, rename, permission change) are refused while offline with a status bar message.

## 10. Connection manager and connection editor

Mockup: [04-connections.html](mockups/04-connections.html).

Two entry points:

- **Connect to Server sheet (⌘K)**: for speed. One text field that accepts a URL (`sftp://user@host:port/path`, `s3://bucket`, `smb://host/share`, `https://…` for WebDAV) or filters saved connections by name as you type; results list below; Return connects in the active pane. A "Save to Connections" checkbox applies to typed URLs. If the URL lacks what the protocol needs, the credential prompt follows (section 11).
- **Connections window (⇧⌘K)**: for management. A standard window (900 × 640, resizable), not a sheet, so it can stay open beside the main window.

### 10.1 Connections window

Left: searchable source list of saved connections, grouped (user-defined groups, collapsible, drag to reorder and regroup). Each row: protocol symbol, name, secondary line `PROTOCOL · user`, status mark. Footer buttons: add (+, with a protocol menu), more (duplicate, delete, export, import from `~/.ssh/config`). Right: the editor form for the selected connection. Changes save automatically on field commit (no Save button); ⌘Z undoes field edits until another connection is selected. Double-click a row or press Return to connect in the active pane of the frontmost main window.

Editor footer: **Test Connection** (leading), **Duplicate**, **Connect** (default, trailing). The test result appears as an inline banner above the footer: neutral with a green check on success ("Connection succeeded." with "Connected in 0.4 s." below it; the server version is not shown), red with the reason and a detail link on failure. While testing, the button shows a spinner and reads "Testing…"; it can be cancelled.

### 10.2 Fields by protocol

Common to all: Name, Protocol (pop-up; changing it swaps the field set and keeps compatible values), Group, Initial Folder (remote path), Local Folder (opened in the other pane on connect, optional), "Reconnect automatically".

| Protocol | Fields | Notes |
|---|---|---|
| SFTP | Server, Port (22), User, Authentication (Password / SSH Key / Agent / Ask Each Time), Private Key (file chooser) and Passphrase when SSH Key, "Use ~/.ssh/config for this host", "Open built-in terminal in the same folder", Host Key (read-only fingerprint with Show… and Forget) | Lock symbol and "Encrypted" beside Protocol. |
| SCP | Server, Port (22), User, Authentication (Password / SSH Key / Agent) | Info banner: "SCP can't list folders on its own. Browsing uses the SSH shell; resume is unavailable." |
| FTP | Server, Port (21), User (or Anonymous checkbox), Password, Mode (Passive / Active), Encoding (UTF-8 default) | Orange banner, always visible for this protocol: "Plain FTP sends passwords unencrypted." |
| FTPS | As FTP, plus Protocol variant (Explicit TLS, port 21 / Implicit TLS, port 990) and Encryption (Require TLS 1.2 or later / Allow older) | Explicit and implicit are separate entries in the Protocol pop-up; choosing one sets the default port. Certificate problems appear at connect time (section 11.3). |
| S3 | Provider (Amazon S3 / S3-compatible), Endpoint, Region, Access Key ID, Secret Key, Bucket (optional; empty lists all buckets), "Path-style addressing" | For Amazon S3, Endpoint is derived from Region and read-only. |
| WebDAV | URL (https or http), User, Password, Authentication (Automatic / Basic / Digest) | `http://` shows the same unencrypted warning as FTP. |
| SMB | Server, Port (445), Share (optional; empty shows the shares of the server), User (optional) | No password field and no Test Connection. Neutral info banner: "macOS connects to the server and asks for the password." No encryption symbol, because the app cannot tell. Not drawn in the mockup. |

Field rules: validation on commit, never while typing. An invalid field gets the standard red focus ring replacement (a red hairline) and an 11 pt message below it ("Port must be between 1 and 65535"). Secrets are stored in the Keychain and shown as bullets with "Stored in Keychain" beside them; they are never revealed, only replaced. Paths use SF Mono.

### 10.3 States

| State | Treatment |
|---|---|
| Empty (no saved connections) | List shows a centred hint: "No Connections", "Add a server, or import hosts from ~/.ssh/config.", buttons Add Connection and Import…. The editor area is empty. |
| Loading (testing or connecting) | Inline spinner in the footer button; the row's status mark pulses orange. The form stays editable; editing cancels the test. |
| Error (test or connect failed) | Red inline banner with the reason in plain words and a "Show Details" link (the name of the error case, selectable; never server text). Field-specific failures also mark the field (wrong port, unknown host). |
| Offline (no network) | Neutral banner at the top of the list: "No network connection. Saved connections can be edited; connecting will resume when the network returns." Connect stays enabled and fails fast with the same message. |

## 11. Trust and credential prompts

Mockup: [05-trust-and-credentials.html](mockups/05-trust-and-credentials.html). All are sheets on the window whose pane started the connection, built as custom sheet content (SwiftUI) with standard controls. Sheets are modal to their own window only; other windows stay usable. If the connection was started in the background (a restored tab, a queued transfer), the pane shows a banner "host needs your attention" with a Review button instead of raising a sheet unprompted.

### 11.1 First connection: unknown host key

Title: "Verify the Identity of "host"". Body: first time connecting; compare the fingerprint with one from the administrator. Details: address and port, key type, SHA-256 fingerprint in SF Mono, selectable, with a Copy Fingerprint button. Buttons: **Cancel** (Esc), **Connect Once** (connects, saves nothing), **Trust and Connect** (default; saves the key). Trusting is the default here because it is the expected path and saving the key is what makes later changes detectable (OQ-13).

### 11.2 Changed host key

Title: "The Host Key for "host" Has Changed", red warning symbol. Body states that CleanerFiles did not connect, the two possible causes, and what to do. Shows the trusted key (with the date it was trusted) and the offered key (in red, with its type), both selectable. The type of the trusted key is not shown, because the request does not contain it. Heading, type and fingerprint are separate elements for VoiceOver: a combined element leaves out selectable text. Buttons: **Disconnect** (default, Return and Esc), **Copy Details**, and **Replace Trusted Key…** at the leading edge in destructive style. Replace opens a second confirmation alert: "Replace the trusted key for "host"?", "The old key will be forgotten. You can't undo this.", buttons **Cancel** (default) and **Replace and Connect** (destructive). There is no "Connect Once" for a changed key. Queued transfers to that host stay paused until resolved.

States for 11.1 and 11.2: the sheet appears only once the server's key is known, so it has no loading or empty state; until then the pane shows Connecting (section 9.2). **Error** (the key cannot be read, or the server offers only algorithms Cleaner refuses): no trust sheet; the pane shows the folder error state with the reason. **Offline** (connection drops while the sheet is open): the sheet closes and the pane shows Reconnecting; the prompt returns, with the key fetched again, when the server answers.

### 11.3 TLS certificate problems (FTPS, WebDAV, S3-compatible)

Same pattern as 11.2, in a sheet of the app: the request holds summaries only, so the system certificate trust sheet (`SFCertificateTrustPanel`) cannot be used. Shows the reason (untrusted issuer, name mismatch, expired or not yet valid), address and port, and the SHA-256, name, issuer and dates of validity of the server's certificate; names are quoted. Buttons: **Cancel** (default, Return and Esc), **Show Certificate** / **Hide Certificate** (the details of every certificate that the server sent, in the sheet) and **Continue** (no key equivalent) for each of these reasons, as security.md section 7.2 decides. A changed pinned certificate has its own title and a warning symbol, and **Continue…** opens a second step whose default is **Cancel**.

### 11.4 Credential prompts

One sheet layout with variants:

| Variant | Title | Fields |
|---|---|---|
| Password | "Enter the Password for "user"" | User (editable only if not fixed by the connection), Password, "Remember in Keychain" (on by default) |
| Key passphrase | "Enter the Passphrase for "id_ed25519"" | Passphrase, "Remember in Keychain" |
| Keyboard-interactive / one-time code | "Verification Code" with the server's prompt text quoted | One field (secure or plain as the server requests); never remembered |
| S3 keys | "Enter the Access Keys for "name"" | Access Key ID, Secret Key, "Remember in Keychain" |

Subtitle on all: `host · PROTOCOL`. Buttons: Cancel, Connect (default; "Continue" for one-time codes). Server-supplied prompt text is shown as quoted plain text and never rendered as markup.

States: **loading** (after submit: fields disabled, default button shows a spinner and "Connecting…", Cancel stays enabled); **error** (wrong credentials: red inline banner "That password wasn't accepted. 2 attempts left.", field cleared and focused; after the server's limit: sheet closes and the pane shows the error state); **offline** (banner "No network connection" and Connect disabled until it returns). There is no empty state. In the first version the sheet closes on submit, so it has no loading or offline state, and it shows no number of attempts. The user name is shown read-only, and a one-time code is always typed into a secure field.

## 12. Transfer queue and conflict resolution

Mockup: [06-transfers.html](mockups/06-transfers.html).

### 12.1 Where transfers show up

1. **Toolbar item**: idle shows `arrow.up.arrow.down`; active shows a determinate ring of overall progress and the active count; a failed or waiting-for-decision transfer, a problem of the queue itself, or a connection that needs your attention, adds an orange dot. Click: popover summary. The Dock icon shows the same overall progress bar.
2. **Popover summary** (glass, 320 wide): up to five most relevant rows (needs decision first, then active, then failed), each with name, direction, thin progress bar and speed or time left; above them the title of each banner that the panel shows; a "Show All" link opens the panel.
3. **Bottom panel, Transfers tab**: the full queue.
4. **Row accessories** in panes (section 8.2).
5. **Notification** when a batch finishes or needs a decision while Cleaner is in the background (setting).

### 12.2 Transfers panel

Header: tab control; filter segmented control (All, Active, Failed, Done, each with a count); total speed and time left; Pause All / Resume All; Clear Completed; close.

Table (`NSTableView` with expandable rows, 30 pt rows, opaque): columns direction icon, Name, From → To (or the state text), Progress (bar and percentage), Speed, Time Left, row actions. A multi-item operation is one group row (bold, disclosure triangle, aggregate progress) with its files beneath. Rows are selectable; Space pauses or resumes; ⌫ removes or cancels (with confirmation if active); Return reveals the destination.

| Row state | Progress bar | State text (in From → To column, secondary unless noted) | Row action |
|---|---|---|---|
| Waiting | none | "Waiting" | cancel |
| Active | accent, determinate | "From → To · 2.0 of 3.2 MB" | pause |
| Paused (user) | grey | "Paused" | resume |
| Paused (destination full, or after a restart) | grey | "Paused: the destination is full", "Paused after a restart" | resume |
| Paused (offline) | grey | "Waiting for connection" | none (resumes itself) |
| Needs decision | none | orange "Needs decision: file exists" | "Resolve…" |
| Failed | red at the reached fraction | red "Failed: reason" | "Retry" |
| Done | green, full; fades to no bar after 3 s | "done 14:01" | reveal |
| Verifying (if enabled) | accent, indeterminate | "Verifying…" | none |

Panel states: **empty** (centred: "No Transfers", "Copy files to the other pane with F5, or drag them across.", with the first shortcut that the command has now, or without one; the panel itself is not a drop target); **loading** (restoring a saved queue at launch: rows appear as "Waiting" at once; no spinner screen); **error** (individual rows fail; if the queue itself cannot be restored, a red banner in the panel offers Discard Queue and Show Details); **offline** (orange banner under the header: "No connection to web01. 2 transfers will resume automatically."; affected rows show "Waiting for connection").

Reorder by drag to change priority within the Waiting rows. Concurrency per server is a setting (default 3).

**Prepared section.** Transfers that the user has collected but not started (transfers.md section 5.1) stand above the queue, in a section headed "Prepared" with the number of items. It is hidden while it is empty. Items are grouped by operation and destination ("Copy to web01:/var/www"), each with name and source; a group's pop-up changes Copy to Move or back, and "Change Destination…" picks another folder. ⌫ removes the selected items without asking, because no file is touched. While the list has the focus, Move to Trash and Delete Immediately are disabled, so that ⌘⌫ does not act on the files in the pane. The section's header has the pop-up "If a file exists" (Ask, Skip, Replace, Replace if newer, Keep both), a Lists menu (Save as List…, the saved lists, Manage Lists…) and the prominent button **Go**. Return is not its key, because it belongs to the panes and to the table below. The list takes up to 120 pt, so that the queue stays visible in a panel of the default height, and scrolls. While items are prepared, the toolbar popover shows "N prepared" with Go.

An item that cannot be started shows a warning sign and an orange "Not found" or "Connection was deleted" (also "Destination not found", "Items can’t be moved to another volume yet", "Another item here has this name", "Waits for another item here", or the reason of the engine) and stays when the rest starts. The same space above the queue has a banner when the file of the prepared items is damaged, cannot be read or cannot be saved; the toolbar item then has its dot. Manage Lists… is a small sheet with the saved lists, each with its number of items and its choice for files that exist: Rename and Delete, which asks. The Lists menu is also Server › Transfer Lists, because the section is hidden while it is empty. A disabled item says why in its help tag. While one of these sheets is open, no menu item takes a key from it.

### 12.3 Conflict resolution sheet

Appears when the policy is "Ask" (default) and a destination item exists. It attaches to the main window; the queue continues with non-conflicting items while it is open.

Title: ""name" already exists in "folder"". Subtitle: the operation and destination. Two cards side by side, source left, destination right, each with icon or thumbnail, name, exact size, modification date; the newer one is labelled "newer", and "larger" is labelled when sizes differ. A "Compare…" link that opens both in Quick Look side by side is not built yet: the Quick Look panel cannot show two items side by side, and remote files need a fetch (text diff is out of scope for v1).

Buttons: **Stop** (leading; cancels the rest of the operation), **Skip**, **Keep Both** (renames the incoming item "name 2.ext"; default), **Replace**, and **Decide Later** (Esc), which closes the sheet without an answer. A button that destroys data is never the default. For folders, Replace becomes **Merge** (default) with **Replace Folder…** behind the options menu, because replacing a folder deletes its other contents. Replace Folder, and Replace where the destination is a folder, first show a confirmation step inside the same sheet: everything in the folder goes to the Trash where the destination has one and is deleted for good otherwise. Replace for an item of another type shows it also when the answer is for all, even if this one replaces a file, because a later one can replace a folder. Return and Esc go back. Checkbox: "Apply to all further conflicts of this kind", followed by "(N waiting now)" when others are waiting. A number alone would look like a limit, but the answer also counts for conflicts that come later. When source and destination are identical in size and date, the default is Skip and the text says "The files appear identical".

States: the sheet opens with what the question carries, so it has no loading state, and details that are not known are named as such; **error / offline** (connection lost while the sheet is open: the sheet closes, the row returns to "Waiting for connection", and the question is asked again after reconnecting). There is no empty state.

### 12.4 Resume sheet

When a partial file from an interrupted transfer exists: "Resume "name"?" with what exists and whether the source changed since. Buttons: **Skip**, **Start Over**, **Resume** (default). If the transfer cannot go on, Resume is disabled, the default is Skip, and the sheet says that the original may have changed or that the location cannot continue a file. A file in the way under the name that a replaced file gets for a moment (`.cfmold`) has a question of its own, which says that it may be an older version of the user's file: **Skip** (default) and **Delete That File…**, which asks once more, without a checkbox. With "Resume interrupted transfers automatically" on (default), this sheet appears only when the source changed or the backend cannot resume (SCP, some FTP servers); then the row says why.

## 13. Folder sync

Mockup: [07-folder-sync.html](mockups/07-folder-sync.html). Entry: toolbar Synchronise, Server › Synchronise Folders… (⌃⌘Y). Opens a dedicated window (not a sheet) because comparing can take long and the preview needs room. The main window stays usable.

### 13.1 Setup

Left and Right folder cards, pre-filled from the left and right panes' current folders; each card is a drop target and has a Choose… affordance (click the card). Between them an arrow shows the direction for the chosen mode.

- **Mode** (segmented): **One-Way** (copy new and changed items from source to destination; delete nothing), **Two-Way** (copy newer items in both directions; delete nothing; items changed on both sides become conflicts), **Mirror** (make the destination identical to the source, deleting extra items there). A one-sentence description under the control changes with the mode and always states whether anything is deleted.
- **Direction** (One-Way and Mirror): Left to right / Right to left.
- **Compare by**: Size and modification date (default) / Size only / Checksum (slower; only where the backend supports it).
- **Skip**: comma-separated glob patterns, pre-filled `.DS_Store, .git, node_modules, *.tmp`.
- Checkboxes: Include hidden items; Move deleted items to Trash where possible (local side); Preserve modification dates.

Footer: reassurance text "Nothing changes until you review the preview.", **Cancel**, **Compare…** (default). Sync never runs without the preview step.

### 13.2 Preview (diff)

Toolbar row: title with the pair and mode; filter segmented control (All, Changes, Conflicts, with counts; default Changes); name filter field.

Table (`NSOutlineView`, folders expandable): checkbox, Left item (icon, name, size, date), **Action** (pop-up per row), Right item, Reason. The Action pop-up shows symbol, word and colour as in section 4.3 and lets the user override per row: Copy →, Copy ←, Delete left, Delete right, Skip. Overridden rows show the action in bold. Unchecking a row skips it. Conflicts are unchecked by default and must be given an action to be included. A folder row summarises its contents ("14 items, 8.1 MB") and its action applies to all children unless they are overridden; Copy leaves out identical files.

Footer: summary chips (copy count and size, update count, delete count, conflict count), "N identical", then **Back**, **Save as Preset…** (OQ-7), and the default button, which states exactly what will happen: "Synchronise 4 Items". If any deletions are included the button reads "Synchronise and Delete N Items" and a Mirror run with deletions first shows a confirmation: "Mirror will delete 38 items on the right", explanation that remote deletions cannot be undone, link "Review Deletions" (filters the table), buttons **Cancel** (default) and **Mirror and Delete 38 Items** (destructive).

Running the sync enqueues ordinary transfers and deletions as one group in the Transfers panel; the sync window shows overall progress with a Show in Transfers link and can be closed.

### 13.3 States

| State | Treatment |
|---|---|
| Empty (in sync) | Centred green check, "Folders Are in Sync", "214 items compared. Nothing to copy or delete.", button Done. |
| Loading (comparing) | Centred spinner, "Comparing Folders…", live count and the path being read, button Stop. Results are not shown until complete, so the plan cannot be acted on half-built. |
| Error | Setup: inline red text under the offending card ("Can't read /var/www: permission denied"). During compare: centred error with the reason, buttons Back and Try Again. Per-item errors found during compare appear as rows with action "Skip" and the reason in red. |
| Offline / reconnecting | Compare pauses: "Comparison Paused", "Lost connection to web01 after 1,932 items. Reconnecting, attempt 2…", buttons Stop and Retry Now. It resumes where it stopped. A preview older than 10 minutes, or made before a reconnect, shows an orange banner "The folders may have changed since this comparison" with Compare Again; the default button stays enabled. |

## 14. Batch rename

Mockup: [08-batch-rename.html](mockups/08-batch-rename.html). Entry: File › Rename Items… (⌃⌘R) or the context menu. A sheet (720 wide) on the main window. Return with several items selected opens them, as it does everywhere else in the file list, so it does not open this sheet.

Title "Rename N Items", subtitle with the folder. A stack of **rules**, applied top to bottom; each rule row has a drag handle, a type pop-up, the type's fields, and add / remove buttons. Types:

| Rule | Fields |
|---|---|
| Replace Text | Find, Replace with, Regex checkbox (ICU; capture groups `$1`), case-sensitive option in the rule's menu |
| Add Text | Text, Before name / After name |
| Number | Start at, Digits (zero padding), position (Before name / After name / Replace name), Separator; numbering follows the pane's current sort order |
| Change Case | lowercase / UPPERCASE / Title Case; Apply to name / extension / both |
| Date | Source (modified / created), format, position |
| Remove Characters | From start / end, count |

The extension is preserved unless a rule targets it explicitly.

**Preview**: a table (Current Name → New Name, note column) that updates live with every keystroke, showing all selected items (scrolls; performance target: 10,000 items without lag by computing visible rows first). Unchanged items are dimmed with the note "No match for rule 1". Problems are red with a note: "Duplicate name", "Name already exists in folder", "Invalid character '/'", "Name too long".

Footer: status at the leading edge (green check "No name conflicts · ⌘Z undoes the rename" in a local folder and "No name conflicts" on a server, where Undo does not reach, or red warning naming the problem and a suggested fix), **Cancel**, **Rename N Items** (default; disabled while any problem exists).

States: **empty** (no rules yet: one empty Replace Text rule is shown; preview lists names unchanged, button disabled, hint "Add a rule to change names"); **loading** (applying on a remote: the sheet stays, the button shows a spinner and "Renaming 3 of 6…", Cancel becomes Stop; items already renamed stay renamed); **error** (regex invalid: red hairline on the field and message "Unmatched parenthesis"; a failed rename on apply: the sheet stays open, failed rows are marked red with a reason made from the kind of error, never the server's own text, and the button becomes "Retry N Failed", which retries the same job); **offline** (remote folder: banner "web01 is offline. Renaming is unavailable until it reconnects." and the button disabled).

Undo: one ⌘Z undoes the whole batch in a local folder (partial undo failures are reported in an alert listing the items). A batch rename on a server is not undoable in v1 (transfers.md section 17).

## 15. Archive browsing

Mockup: [09-terminal-archive-remote-edit.html](mockups/09-terminal-archive-remote-edit.html) (left pane).

Zip, 7z, RAR, ISO, CAB and tar archives (including `.tar.gz`, `.tgz`, `.tar.bz2`, `.tar.xz`, and sets of volumes such as `.part1.rar`, `.r00` or `.7z.001`) open as folders: Return or double-click enters the archive in the same pane; ⌘↓ does the same; ⌥-double-click or Open With opens it in the default app instead (OQ-8 covers which is the default).

Inside an archive:

- The path bar shows the archive as a crumb with the `doc.zipper` symbol, followed by the folders inside it. Tabs show the archive name with the same symbol.
- A neutral banner under the path bar: "Browsing archive **name** · read-only · N items, packed size (unpacked size)" with **Extract All…**.
- Archives are read-only in v1 (OQ-8). Copying out (F5, drag, copy and paste) extracts just those items as a normal transfer. Quick Look works on members. Drops into the archive are refused as an invalid target (section 8.3) with the status bar text "Archives are read-only".
- The status bar says "inside name.zip".
- Archives on remote servers: entering one downloads it to a temporary location first, with the loading state reading "Downloading archive… x of y" and a Stop button; above a size threshold (default 100 MB) a confirmation asks first.

States: **empty** ("Archive Is Empty"); **loading** (reading the index: skeleton rows, "Reading archive…"; large tars show a count); **error** ("Can't Open "name.zip"", "The archive is damaged or uses an unsupported format." or "This archive is encrypted." with a password prompt sheet for encrypted zips; buttons Go Back and Open with Archive Utility); **offline** (remote archive not yet downloaded: the pane's offline state; already downloaded: browsing continues from the local copy with the neutral banner adding "from a copy downloaded at 14:02").

## 16. Remote editing and the terminal panel

Mockup: [09-terminal-archive-remote-edit.html](mockups/09-terminal-archive-remote-edit.html).

### 16.1 Remote editing

Edit in External Editor (F4) downloads the file to a private temporary folder, opens it in the app chosen in Settings, or the editor of its type or else TextEdit, and watches it. A double-click does not edit. Each save uploads automatically.

Indicators, from most local to most global:

1. **Row accessory** in every pane showing that file: `pencil` and "Editing"; progress ring while uploading; red warning triangle on failure.
2. **Pane banner** (neutral, accent `pencil.circle`): "**name** is open in *Editor*. Saved changes upload automatically · last upload 14:02:11" with **Upload Now** and **Stop Editing**. With several files: "3 files are being edited" and **Show**, which adds a line for each. A file with a conflict or an error always has its own line.
3. **Status bar**: "… · 1 file being edited".
4. **Transfers panel**: each upload is a normal row; a "Remote Edits" group lists watched files with editor name, last upload time and a Stop Editing action.
5. **Notification** on upload failure when Cleaner is in the background.

States:

| State | Treatment |
|---|---|
| Loading (downloading to open) | Row accessory ring; status bar "Opening name…". No sheet. |
| Uploading after save | Neutral banner with ring: "Uploading **name**… 2 KB of 3 KB". Typically visible for under a second. |
| Uploaded | Banner returns to the watching text with the new time; the row's date and size update. |
| Conflict (server copy changed since download) | Orange banner: "**name** changed on the server since you opened it (time, by user if known). Your saved changes aren't uploaded yet." Actions: **Overwrite**, **Discard Mine**. Nothing uploads until the user chooses. |
| Error (upload failed) | Red banner: "**Upload of name failed**: reason. Your edits are safe in the local copy. Will retry when reconnected." Actions: **Retry Now**, **Show Local Copy**. |
| Offline | As error, with reason "connection lost"; uploads queue and run on reconnect, then the conflict check applies. |
| Empty | No banner, no accessory. |

Stop Editing with unsaved-to-server changes asks: "Upload your latest changes to "name" before closing?" (Upload, Discard, Cancel). Quitting Cleaner with pending uploads asks the same for all, and termination waits for the uploads. Closing the file in the editor is not detectable in general, so editing ends when the user chooses Stop Editing, the editor quits, or the user disconnects or quits Cleaner.

### 16.2 Terminal panel

The Terminal tab of the bottom panel hosts an SSH terminal. **Custom**: the terminal emulator view itself (third-party component or custom `NSView`; an architecture decision, not a design one).

- Sessions are tied to connections: opening the Terminal tab while the active pane is on an SFTP or SCP server opens (or shows) that server's session, starting in the pane's current folder. Header: status badge `user@host`, current remote path in SF Mono, **Follow active pane** checkbox (when on, navigating the pane sends `cd` to an idle shell prompt; never while a command is running), new session (+), close session.
- Several sessions: a pop-up in the header lists them; ⌃⇥ cycles while the terminal has focus.
- Appearance: opaque. Background `textBackgroundColor`, text `labelColor`, ANSI colours from a built-in light and dark palette that follows the app appearance (user themes: Settings › Terminal). SF Mono 12, line height 1.5×, 12 pt horizontal and 8 pt vertical padding. Block cursor, blinking unless Reduce Motion is on.
- Keyboard: the terminal captures all keys while focused, except the app's panel shortcuts (⌃` to leave and hide, ⇥ is sent to the shell). ⌘C / ⌘V copy and paste; ⌘K clears scrollback when the terminal has focus (Connect to Server is then reached from the menu or by leaving the terminal). ⌘F finds in scrollback.
- The terminal authenticates with the same credentials and host-key trust as the file connection; it never shows its own trust prompt for a host already trusted in this session.

States:

| State | Treatment |
|---|---|
| Empty (panel open, active pane local or no session) | Centred `apple.terminal`, "No Terminal Session", "Connect to an SSH server, or choose one below.", pop-up of connected SSH servers, and "Open Local Shell" if OQ-9 is accepted. |
| Unavailable (S3, WebDAV, FTP, FTPS) | Centred: "No Terminal for "name"", "The built-in terminal needs an SSH connection. S3, WebDAV and FTP servers don't offer a shell." |
| Loading (connecting) | Badge orange "Connecting"; the terminal shows one dim line "Connecting to host as user…". |
| Error (authentication or channel refused) | Red banner above the terminal with the reason; Retry. |
| Offline / disconnected | Badge red "Disconnected"; red banner "Session ended: connection to host was lost. Scrollback is kept." with **Reconnect**; the scrollback is dimmed and read-only. A reconnect starts a new shell below a divider line; it does not pretend to resume the old one. |

## 17. Quick Look

Mockup: [10-quick-look.html](mockups/10-quick-look.html). Space or ⌘Y toggles the system `QLPreviewPanel` for the active pane's selection; arrow keys change the selection behind it and the preview follows; with several items selected the panel's own index sheet and arrows work as in Finder. The panel is system UI: do not restyle it.

Remote files and archive members are previewed from a temporary local copy. While it is being fetched, the panel shows a **custom preview item view** (a plain view supplied to the panel; it lives inside the standard panel chrome):

| State | Treatment |
|---|---|
| Loaded | The system preview. The panel's "Open with App" button opens the temporary copy read-only for remote files and offers "Edit in External Editor" for editable types. |
| Loading | Type icon, name, "Fetching preview from host… 2.0 of 3.2 MB", determinate bar, Cancel link. Shown only if fetching takes longer than 200 ms. Changing selection cancels the fetch. |
| Large file | Above the threshold (setting, default 50 MB): type icon, name, kind, size, "Previewing downloads the whole file.", button **Download and Preview**. Nothing is fetched until asked. |
| Error | "Preview Unavailable" with the reason (permission denied, unsupported type shows the generic system preview instead). |
| Offline | "Preview Unavailable", "host is offline. The file's details are shown from the last listing.", size and date, button **Reconnect**. Already-fetched previews stay viewable. |
| Empty (nothing selected) | The panel shows the current folder's icon and summary, as Finder does. |

Fetched previews are cached for the session and reused; they are not treated as downloads and do not appear in the Transfers panel.

## 18. Settings, onboarding

### 18.1 Settings

Mockup: [11-settings.html](mockups/11-settings.html). A standard SwiftUI `Settings` scene with toolbar-style tabs and grouped forms. Changes apply immediately; no Apply or OK button.

| Tab | Contents |
|---|---|
| General | New windows open with (last session / home + last server / two home panes); default view mode; folders first; confirm before (deleting remote items, moving to Trash, quitting with active transfers); default file handler for double-click on remote files (edit / download and open / Quick Look); archives open as (folders / in default app) |
| Appearance | Appearance (Auto, Light, Dark); accent colour (read-only: follows System Settings); sidebar icon size; density; list text size; alternating rows; show extensions; show hidden files; show parent folder row ("..", off by default); relative dates; emphasise the active pane (Standard / Strong: Strong adds the 2 pt accent rule always); dim file icons in the inactive pane |
| Panes | Default columns per location type; sort defaults; path bar style (breadcrumb / full path text); always show tab bar; new tab opens (same folder / home); spring-loading delay; single-click opens in column view |
| Transfers | Simultaneous transfers per server; when a file exists (Ask / Skip / Replace if newer / Replace / Keep both); resume automatically; verify after upload; speed limit; notifications; remove completed transfers (manually / on quit / after 1 hour); preserve modification dates; preserve permissions |
| Connections | Unknown host keys (Always ask is the only option in v1, shown for transparency); warn before unencrypted FTP and HTTP; store passwords in Keychain; Manage Known Hosts… (sheet with a table: host, key type, fingerprint, date trusted, Forget); idle disconnect; reconnect attempts; keep-alive interval |
| Editing | External editor (app chooser, per file-type overrides); upload on save; ask before overwriting newer server copies (always on in v1, shown read-only); keep local copies for |
| Terminal | Font and size; theme (light and dark palettes); cursor style; scrollback lines; follow active pane by default; option key as Meta |
| Shortcuts | Searchable table of every command with its shortcut; click to record; conflicts flagged inline; Restore Defaults; presets (Cleaner default, Finder-like, Commander-like; OQ-2) |

States: Settings are local, so there are no loading or offline states. **Empty**: Known Hosts and per-type editor tables show "No Known Hosts" / "No Overrides" with a one-line hint. **Error**: a shortcut conflict shows inline ("Already used by Reload. Replace?"); an editor app that has been removed shows an orange warning beside its row with Choose….

### 18.2 Onboarding and first run

Mockup: [12-onboarding.html](mockups/12-onboarding.html). One window, 560 × 470, three steps, skippable at every step, never shown again (Help › Welcome to Cleaner reopens it). No account, no sign-in, no analytics prompt.

1. **Welcome to Cleaner**: three rows stating what matters: two panes (Tab switches, F5 copies), local and remote alike (protocol list), everything has a shortcut (⇧⌘P). Button Continue.
2. **Let Cleaner See Your Files**: explains macOS file protection in two sentences. Two options: Full Disk Access (recommended; button Open System Settings, and the row shows a green check once granted, detected on return to the app) or Ask per folder. Buttons Not Now, Continue (OQ-14). Nothing here blocks: skipping leads to the per-folder Access needed state (section 9.2) later.
3. **Bring Your Servers**: lists hosts found in `~/.ssh/config` with checkboxes (host, user, port, key). Text: "Passwords and keys stay where they are." Buttons Skip, "Import N and Finish". If no config file exists this step shows "No SSH Hosts Found" with a single "Add a Server…" button and Finish.

States: **loading** (step 3 reads the config: instant in practice; no spinner unless over 300 ms); **error** (config unreadable or malformed: "Couldn't read ~/.ssh/config" with the line number, and Finish remains available); **empty** (as above); **offline** does not apply (nothing here uses the network).

First-run main window: left pane Home, active; right pane shows the **Connect to a Server** empty state ("Pick one of your N imported servers from the sidebar, or press ⌘K", default button Connect to Server…, hint to browse a local folder with ⇧⌘G). No coach marks, tooltips tour or sample data.

### 18.3 Finder and Share extensions

In v1 scope but small; no mockup. Both use only system-provided UI containers.

- **Finder extension** (Finder Sync): adds to Finder's context menu "Open in Cleaner" (opens the folder in the active pane of the frontmost window, or a new window) and "Upload with Cleaner…" (opens the destination chooser below). No badges, no toolbar item.
- **Share extension**: appears in the system share sheet for files and folders. Its view (standard share-extension sheet, about 420 × 360): a searchable list of saved connections; choosing one shows its Initial Folder as the destination with a Choose… button (a simple remote folder browser in list view); buttons Cancel and Upload (default). Upload hands the items to the main app's transfer queue and closes; progress is shown in Cleaner, and a notification reports completion.
- States: **empty** (no saved connections: "No Servers", button Open Cleaner to Add One); **loading** (listing the remote folder: spinner in the list); **error** and **offline** (inline red or neutral text under the list with Try Again; Upload disabled).

Whether both extensions ship in the first release is OQ-15.

## 19. Menu bar, shortcuts, command palette

Mockup: [13-command-palette-and-menus.html](mockups/13-command-palette-and-menus.html).

### 19.1 Menu bar

Menus: **Cleaner**, **File**, **Edit**, **View**, **Go**, **Server**, **Window**, **Help**. Every command in the app appears here; context menus and the toolbar only repeat menu commands. Menu items do not show icons except where the system adds them. Items that open a dialog end in an ellipsis. Items that do not apply are disabled, not hidden.

| Menu | Items (default shortcut) |
|---|---|
| Cleaner | About Cleaner · Settings… (⌘,) · Services ▸ · Hide Cleaner (⌘H) · Hide Others (⌥⌘H) · Show All · Quit Cleaner (⌘Q) |
| File | New Window (⌘N) · New Tab (⌘T) · New Folder (⇧⌘N) · New File (⌃⌘N) — Open (⌘↓) · Open With ▸ · Edit in External Editor (F4) · Quick Look (Space, ⌘Y) — Copy to Other Pane (F5) · Move to Other Pane (F6) · Prepare Copy to Other Pane (⇧F5) · Prepare Move to Other Pane (⇧F6) · Rename (↩) · Rename Items… (⌃⌘R) · Duplicate (⌘D) · Compress · Extract Here · Extract to Other Pane — Get Info (⌘I) · Calculate Size · Share… · Move to Trash / Delete… (⌘⌫) — Close Tab (⌘W) · Close Window (⇧⌘W) |
| Edit | Undo (⌘Z) · Redo (⇧⌘Z) — Cut (⌘X) · Copy (⌘C) · Paste (⌘V) · Move Item Here (⌥⌘V) · Copy Path (⌥⌘C) · Copy URL — Select All (⌘A) · Select by Pattern… (⌃⌘A) · Invert Selection (⇧⌘I) · Deselect All (⌥⌘A) — Find (⌘F) · Filter in Pane (⌥⌘F) |
| View | as Icons (⌘1) · as List (⌘2) · as Columns (⌘3) — Sort By ▸ · Show Hidden Files (⇧⌘.) · Show Parent Folder Row · Density ▸ · Bigger (⌘+) · Smaller (⌘−) — Show Sidebar (⌃⌘S) · Show Inspector (⌥⌘I) · Show Transfers (⇧⌘J) · Show Terminal (⌃`) · Show Tab Bar (⇧⌘T) — Single Pane (⌃⌘D) · Swap Panes (⌘U) · Equalise Panes — Command Palette… (⇧⌘P) · Customise Toolbar… · Enter Full Screen (fn F) |
| Go | Back (⌘[) · Forward (⌘]) · Enclosing Folder (⌘↑) · Switch Pane (⇥) · Same Folder in Other Pane (⌥⌘O) — Home (⇧⌘H) · Desktop (⇧⌘D) · Documents (⇧⌘O) · Downloads (⌥⌘L) · Go to Folder… (⇧⌘G) · Recent Folders ▸ — Reload (⌘R) |
| Server | Connect to Server… (⌘K) · Connections… (⇧⌘K) · Favourite Servers ▸ — Disconnect (⌥⌘K) · Reconnect · Open Terminal Here — Synchronise Folders… (⌃⌘Y) · Sync Presets ▸ — Start Prepared Transfers · Transfer Lists ▸ · Pause All Transfers · Resume All Transfers · Clear Completed |
| Window | Minimise (⌘M) · Zoom · Fill / tiling items (system) — Show Previous Tab (⌃⇧⇥) · Show Next Tab (⌃⇥) · Move Tab to Other Pane (⇧⌘M) · Move Tab to New Window — Connections · Bring All to Front · window list |
| Help | Search · Cleaner Help · Keyboard Shortcuts · Welcome to Cleaner · Release Notes |

Function keys follow the dual-pane convention and also work with fn held on keyboards where F-keys are media keys: F2 Rename, F3 Quick Look, F4 Edit, F5 Copy, F6 Move, F7 New Folder, F8 Trash or Delete. Each has a ⌘-based equivalent or a menu item, so F-keys are never the only way.

Tab moves between panes only when a file view has focus; inside sheets, forms and the sidebar's search field Tab moves between controls as usual. With Full Keyboard Access on, Tab still switches panes from a file view, and ⌃F6 / ⌃⇧F6 (system) cycle the window's focus regions: sidebar, left pane, right pane, bottom panel, inspector.

All shortcuts are defaults; Settings › Shortcuts changes them (section 18.1).

### 19.2 Command palette

Recommended (OQ-10). ⇧⌘P opens a floating panel, 600 wide, top edge 110 pt below the window's top, centred on the window. **Custom**: borderless `NSPanel` (non-activating is wrong here; it becomes key) with `NSGlassEffectView` content, a text field and a table. Corner radius 20; row radius concentric.

- One field. Results as you type, fuzzy-matched, grouped: **Commands** (every menu command, with its shortcut shown at the trailing edge), **Servers** (saved connections), **Folders** (favourites, recents, open tabs). Up to five per group; the best match overall is selected. Inline completion in tertiary colour.
- Typing `/` or `~` switches to path mode: completes paths in the active pane's file system, Return goes there.
- Return runs or opens in the active pane; ⌘Return in the other pane; Esc or clicking outside closes. ↑↓ move; ⌘1–9 pick by position.
- Disabled commands are listed dimmed with the reason at the trailing edge ("No selection"), so the palette also teaches why something is unavailable.
- The palette never contains destructive commands without their usual confirmation.

States: **empty** (no query: shows Recent Commands and Recent Folders); **no matches** ("No Matches", hint about `/` for paths); **loading** (remote path completion: a small spinner at the field's trailing edge; local results show at once); **error / offline** (path mode on an offline server: one dimmed row "web01 is offline" and no completion).

## 20. Buildability and custom work

Everything not listed here is a standard AppKit or SwiftUI control with configuration only.

| Item | Why custom | Suggested build | Size |
|---|---|---|---|
| Per-pane tab strip (6.2) | Window tabs cannot be scoped to a pane | SwiftUI view or `NSView` with buttons; drag reordering via gesture recognisers | Medium |
| Name-cell trailing accessory (8.2) | Progress ring, "Editing" label | `NSTableCellView` subclass with a small progress view | Small |
| Banners (9.2, 15, 16) | No standard in-pane banner | SwiftUI view in a slot above the scroll view; could use `NSSplitViewItemAccessoryViewController` if it fits per-pane | Small |
| Empty, error and offline state views (9.2) | Layout only | SwiftUI `ContentUnavailableView` or equivalent | Small |
| Pane active-state chrome (7) | Crumb weight, optional accent rule | Property on the pane header driven by first-responder changes | Small |
| Connection badge (2.3) | Status mark and text | Button with a menu | Small |
| Skeleton loading rows (9.2) | Placeholder drawing | Simple row view | Small |
| Sync preview table with per-row action pop-ups (13.2) | Standard `NSOutlineView`, custom cells | Cell views with `NSPopUpButton` | Medium |
| Batch rename rule stack (14) | Dynamic form | SwiftUI list of rule rows | Medium |
| Conflict sheet comparison cards (12.3) | Layout only | SwiftUI | Small |
| Host-key sheets (11) | More than `NSAlert` can show | SwiftUI sheet content | Small |
| Quick Look placeholder item (17) | Loading, large-file and offline states | Custom `QLPreviewItem` view | Small |
| Command palette (19.2) | No system component | `NSPanel` + `NSGlassEffectView` + table | Medium |
| Terminal emulator (16.2) | No system component | Third-party or custom `NSView`; architecture decision | Large |
| Toolbar transfers item with ring (12.1) | Custom view toolbar item | `NSToolbarItem` with a small view | Small |

Nothing requires custom window chrome, custom scrollers, custom selection drawing in lists, or custom materials other than the palette's single glass view.

## 21. Appearances

Mockup: [14-appearances-and-states.html](mockups/14-appearances-and-states.html) (four appearances side by side).

- **Light and dark**: both first-class. All colours are semantic, so no per-appearance assets are needed except the app icon and the terminal palettes. File icons and thumbnails are never inverted or tinted. The Appearance setting (Auto, Light, Dark) sets `NSApp.appearance`; Auto follows the system.
- **Increase Contrast**: system colours and glass adapt automatically (stronger separators, visible control borders). Cleaner's additions: the active pane gets the 2 pt accent rule; banner fills gain a 1 pt border in the state colour; the tab strip's selected tab gets a 1 pt `labelColor` border; skeleton rows use `separatorColor` at full strength; status marks gain a 1 pt outline.
- **Reduce Transparency**: system glass surfaces become opaque automatically. The command palette must check `NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency` and, when set, use an opaque `windowBackgroundColor` fill with a 1 pt separator border. Nothing else in the app is translucent.
- **System glass tint slider** (macOS 27): no app work; test the palette, sidebar and toolbar at both extremes for legibility of sidebar text and toolbar symbols.
- **Differentiate Without Colour**: status marks switch to distinct symbols (section 4.3); sync actions already carry symbol and word; transfer bars add a trailing state symbol (check, pause, warning).
- **Inactive window**: system dimming of toolbar and sidebar; selections unemphasised; custom chrome follows `appearsActive`.
- **Full screen and tiling**: no changes; the sidebar still floats. Minimum pane width rules apply; below 760 pt total width the window cannot shrink further, and at widths where two panes cannot each have 280 pt the inspector collapses first, then the sidebar.

## 22. Motion

Use system animations wherever a system component provides one. Custom motion is functional, short, and never loops except for indeterminate progress.

| Event | Motion | Duration |
|---|---|---|
| Sidebar, inspector show and hide | System split-view animation | system |
| Bottom panel show and hide | Height slide, ease-in-out | 0.25 s |
| Toolbar item press | System interactive glass response (macOS 27) | system |
| Pane switch (Tab) | None. Selection emphasis changes instantly. | 0 |
| Navigate into / out of a folder | None in list and icon view (content swaps); system column animation in column view | 0 / system |
| Rows arriving while loading | No per-row animation; skeleton cross-fades to content | 0.15 s |
| Tab select | Instant; tab reorder follows the pointer | 0 |
| Banner appear and disappear | Height slide with fade | 0.2 s |
| Transfer progress | Linear width change, updated at most 10 times a second | n/a |
| Transfer done | Bar turns green, fades out after 3 s | 0.3 s fade |
| Drop accepted | System drop animation (items fly to target row) | system |
| Sheet, alert, popover, palette | System presentation; palette fades and scales from 0.97 | 0.15 s |
| Reconnecting status mark | Opacity pulse 1.0 to 0.4 | 1.2 s period |

**Reduce Motion**: slides become cross-fades of the same duration; the palette only fades; the status mark does not pulse; the terminal cursor does not blink; drop animations are disabled. No animation in the app conveys information that is not also shown statically.

## 23. Accessibility

### 23.1 VoiceOver

- Window structure, in navigation order: toolbar; sidebar ("Sidebar", outline); left pane group; right pane group; bottom panel group ("Transfers" or "Terminal"); inspector ("Inspector").
- Pane group label: "Left pane, Documents, local" / "Right pane, example.com on web01, SFTP, connected". The active pane adds "active". Children in order: tab group ("Tabs", each tab a radio button "Documents, tab 1 of 2, selected"); path ("Path", each crumb a button); banner if any (announced when it appears, as a status); file view; status text.
- File rows (standard table accessibility with these values): name; kind; then visible columns as "modified today at 13:55", "3.2 megabytes"; then states: "selected", "uploading, 62 percent", "being edited", "cut", "hidden", "no access". Sizes and dates are spoken in full words, not abbreviations.
- Custom actions on rows (rotor): Copy to Other Pane, Move to Other Pane, Quick Look, Rename, Get Info, Edit in External Editor.
- Announcements (`NSAccessibility.post` announcement, polite priority unless stated): folder loaded ("Documents, 12 items"); pane switched ("Right pane, example.com"); transfer batch finished or failed; connection lost and restored (high priority); conflict needs a decision (high priority); sync comparison finished with the summary; remote edit uploaded.
- Transfers table rows: "hero.jpg, upload to web01, 62 percent, 2.4 megabytes per second, about 1 second left"; row actions as custom actions (Pause, Resume, Retry, Cancel, Reveal).
- Sync preview rows: "index.html, update, left to right, left is newer"; the action pop-up is the row's adjustable value.
- Batch rename preview rows: "IMG 4410 dot JPG, becomes, launch 4410 001 dot jpg"; problems are part of the row label.
- Host-key sheets: fingerprints are read character by character on demand (they are static text with the "spell out" attribute), and the sheet's first focus is the explanatory text, not a button.
- Terminal: exposed as a text area; new output is announced at polite priority when the terminal has focus; the emulator must implement the accessibility text protocols (a requirement on the component chosen).
- Empty and error views are a single group with title and message as its label, followed by their buttons.
- Progress rings and bars expose value and label; indeterminate ones say "in progress".
- Images: thumbnails are labelled with the file name only; decorative symbols in empty states are hidden from accessibility.

### 23.2 Keyboard

- Every function is reachable without a pointer: via the menu bar, shortcuts, the command palette and standard control navigation.
- Focus order inside a pane: file view first. Tabs, path crumbs and the connection badge are reachable with Full Keyboard Access (⇧⇥ from the file view when Full Keyboard Access is on) and always via commands (⌃⇥, ⌘↑, ⇧⌘G).
- Focus rings: system focus ring on every focusable control; file views show the system first-responder ring only when Full Keyboard Access is on (selection emphasis is the normal indicator).
- Enable `autorecalculatesKeyViewLoop` on all windows so the Tab order stays correct as panels show and hide.
- Sheets: first field focused; Return triggers the default button; Esc cancels; ⌘. cancels long operations; destructive buttons are never the default and have no single-key shortcut.
- Drag and drop always has a keyboard equivalent (copy and paste, F5/F6, Move Item Here).
- Type-to-select works in all views, including while a listing is still loading.
- Context menus open with ⌃Return or the system shortcut on the selection.

### 23.3 Vision

- Contrast: all text meets at least 4.5:1 against its background in every appearance by using system label colours on system backgrounds; secondary text is never used for essential information alone. Dimmed (50%) rows are for stale, cut or hidden items, which are also described in text (banner, status bar, VoiceOver).
- Text size: the list text size setting (section 5) is the macOS equivalent of Dynamic Type for content; range 10–18 pt; everything in the row scales; columns keep their proportions; the minimum row height keeps pointer targets at least 20 pt. Chrome uses system sizes and respects the system's text settings where they apply. Layouts must not clip at any supported size; truncation with tooltips showing the full text is the fallback.
- Pointer targets: at least 24 × 24 for buttons in custom chrome (tab close, banner links use text buttons with 4 pt padding), larger targets in Comfortable density.
- Zoom and Hover Text: all text is real text (no text in images), so they work without extra effort.
- Colour: never the only signal (section 4.3). Tag colours are accompanied by the tag name in the inspector and in VoiceOver.

### 23.4 Hearing, motor, cognitive

- No information is conveyed by sound alone; the optional completion sound duplicates a notification.
- No timed interactions: reconnect countdowns need no response; spring-loading delay is adjustable and can be turned off; nothing auto-dismisses a decision.
- Destructive actions are confirmed in plain language that names the count and the place ("Delete 38 items on web01?") and say when they cannot be undone.
- Wording is consistent: the same action has the same name in the menu, toolbar tooltip, context menu, palette and VoiceOver.
- Voice Control: every button has a visible or accessible name matching its tooltip; no unlabeled icon buttons.

## 24. Copy and naming rules

- Buttons are verbs that say what happens: "Trust and Connect", "Replace", "Synchronise 4 Items". Never "OK" or "Yes".
- Titles name the thing in question in curly quotes: "The Host Key for "web01" Has Changed".
- Errors say what happened, then why in plain words, then what to do. Technical detail (status codes, raw server text) goes behind Show Details or in the status bar.
- No exclamation marks. No blame ("That password wasn't accepted", not "You entered a wrong password").
- Local items "Move to Trash"; remote items "Delete…" (remote deletion is permanent, so it always confirms).
- Protocol names are written SFTP, SCP, FTP, FTPS, S3, WebDAV, SMB everywhere.
- Counts are always exact and use the locale's number formatting.

## 25. Mockup index

All mockups are self-contained HTML files (no network access needed), each showing the screen in light and dark. They are generated by [mockups/_src/build.py](mockups/_src/build.py) from shared components in [mockups/_src/lib.py](mockups/_src/lib.py); edit those and re-run `python3 docs/design/mockups/_src/build.py` rather than editing the HTML. The generator is a design tool and not part of the app. Mockups illustrate layout, hierarchy and states; where a mockup and this spec disagree, the spec wins. System components (sheets, menus, glass, Quick Look chrome) are approximations of what the system draws.

| File | Shows | Spec sections |
|---|---|---|
| [01-main-window.html](mockups/01-main-window.html) | Main dual-pane window with tabs, list views, local and SFTP panes | 2, 7 |
| [02-views-and-inspector.html](mockups/02-views-and-inspector.html) | Column view, icon view, inspector | 2.4, 9.1 |
| [03-pane-states.html](mockups/03-pane-states.html) | Empty, loading, error, reconnecting, disconnected, offline, access needed, no results | 9.2 |
| [04-connections.html](mockups/04-connections.html) | Connections window, SFTP editor, field sets for FTP/FTPS, S3, WebDAV, SCP, Connect to Server sheet | 10 |
| [05-trust-and-credentials.html](mockups/05-trust-and-credentials.html) | First-time host key, changed host key and its confirmation, password prompt with error, one-time code | 11 |
| [06-transfers.html](mockups/06-transfers.html) | Transfers panel with all row states, conflict sheet, resume sheet, toolbar popover | 12 |
| [07-folder-sync.html](mockups/07-folder-sync.html) | Sync setup, preview/diff, comparing, in sync, paused, mirror confirmation | 13 |
| [08-batch-rename.html](mockups/08-batch-rename.html) | Rule stack with preview; conflict state | 14 |
| [09-terminal-archive-remote-edit.html](mockups/09-terminal-archive-remote-edit.html) | Archive browsing, remote-editing indicators and banners, terminal panel and its states | 15, 16 |
| [10-quick-look.html](mockups/10-quick-look.html) | Quick Look loaded, fetching, large file, offline | 17 |
| [11-settings.html](mockups/11-settings.html) | Settings: Appearance, Transfers, Connections | 18.1 |
| [12-onboarding.html](mockups/12-onboarding.html) | Three onboarding steps and the first-run window | 18.2 |
| [13-command-palette-and-menus.html](mockups/13-command-palette-and-menus.html) | Command palette, no-match state, menu structure | 19 |
| [14-appearances-and-states.html](mockups/14-appearances-and-states.html) | Light, dark, and both with Increase Contrast + Reduce Transparency; row states; densities; status marks; controls | 4.3, 8, 21 |

Known mockup simplifications: symbols are stand-ins for SF Symbols; file icons are generic glyphs instead of system file icons; the sidebar glass is drawn over a flat window background; the menu mockup omits the Cleaner and Help menus and a few items listed in section 19.1 (the table there is authoritative); settings tabs General, Panes, Editing, Terminal and Shortcuts are specified in section 18.1 but not drawn.
