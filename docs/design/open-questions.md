# Cleaner File Manager design: open questions for the product owner

Each item is a decision the design depends on. The spec ([design-spec.md](design-spec.md)) is written on the assumption that every recommendation below is accepted; the "If not" line says what changes otherwise.

| # | Question | Recommendation |
|---|---|---|
| 1 | Accent colour: follow the system or own a brand colour? | Follow the system accent |
| 2 | Selection model: Finder-style or Commander-style? | Finder-style, with a Commander shortcut preset |
| 3 | How strongly to mark the active pane? | Subtle by default, "Strong" as a setting |
| 4 | Expandable folders (tree) in list view? | Not in v1 |
| 5 | Thumbnails for remote images in icon view? | Not automatically in v1 |
| 6 | Where does the transfer queue live? | Bottom panel plus toolbar popover |
| 7 | Saved sync presets in v1? | Yes, minimal |
| 8 | Archives: read-only? Open as folder by default? | Read-only; open as folder |
| 9 | Local shell in the terminal panel? | Not in v1 |
| 10 | Ship a command palette? | Yes |
| 11 | Path bar at the top of each pane, tab strip hidden with one tab? | Yes to both |
| 12 | Base language and spelling? | Decide now; British or American English |
| 13 | Default button on the first-time host-key prompt? | Trust and Connect |
| 14 | Recommend Full Disk Access during onboarding? | Yes, optional |
| 15 | Finder and Share extensions in the first release? | Share yes; Finder extension only "Open in Cleaner" |
| 16 | Product name in the UI, and app icon? | Confirm "Cleaner"; commission the icon separately |

## 1. Accent colour

**Recommendation:** follow the user's system accent colour everywhere (selection, default buttons, sidebar icons, progress). Ship system blue as the asset-catalogue fallback only.
**Why:** it is what the HIG asks for sidebar icons and selection, it costs nothing, and a file manager is a utility people keep open all day next to Finder.
**If not:** pick one brand colour; it replaces `controlAccentColor` for default buttons, links and progress, while selection should still follow the system. Needs contrast checks in four appearances.

## 2. Selection model and keyboard heritage

Finder users expect selection to be the cursor and Space to mean Quick Look. Commander users (ForkLift's and Captain's Deck's heritage) expect a moving cursor, Space or Insert to mark files, and F-keys.
**Recommendation:** Finder-style selection as the only model in v1, with F5–F8 working out of the box and ⌃-arrows plus ⌃Space for non-contiguous keyboard selection. Offer shortcut presets (Cleaner, Finder-like, Commander-like) in Settings › Shortcuts.
**Why:** one selection model keeps `NSTableView` standard and VoiceOver correct. A true cursor-and-marks mode is custom selection drawing and a second interaction model to test.
**If not:** add a "Commander mode" setting later; it needs its own row states and is a medium-size custom job.

## 3. Active pane emphasis

**Recommendation:** default "Standard": emphasised selection, bold current-folder crumb, no extra colour. Setting "Strong" adds a 2 pt accent rule on the active pane's path bar (always on under Increase Contrast). Do not dim file names or icons in the inactive pane by default.
**Why:** content should stay fully legible in both panes; Finder's two-window behaviour is the precedent. Risk: with nothing selected, the cue is subtle.
**If not:** make "Strong" the default. Worth a quick hallway test with five users before deciding.

## 4. Tree expansion in list view

**Recommendation:** flat list in v1 (entering a folder replaces the listing). Column view covers hierarchical browsing.
**Why:** disclosure triangles on remote folders mean extra round-trips, partial-failure states per subtree, and harder sorting and selection. `NSOutlineView` can be adopted later without visual change.
**If not:** use `NSOutlineView` now; each expanded folder needs its own loading and error rows (design exists in outline: inline spinner row, inline "Couldn't load" row with Retry).

## 5. Remote thumbnails

**Recommendation:** no automatic thumbnails for remote images in v1; show type icons, and fetch on Quick Look.
**Why:** thumbnailing downloads every image in the folder; on S3 that costs the user money and on slow links it hurts browsing.
**If not:** add a per-connection "Load thumbnails" toggle with a size cap (for example under 2 MB each), off by default.

## 6. Transfer queue placement

**Recommendation:** bottom panel shared with the terminal (Transfers | Terminal tabs), plus a toolbar popover for a glance, plus Dock progress.
**Why:** transfers relate to both panes, so they belong below both; a separate window gets lost; a popover alone is too small for conflict and failure handling.
**If not:** a separate Transfers window (as in Transmit) is the alternative; the panel design moves into it unchanged. Sharing the panel means transfers and terminal are not visible at the same time; if that matters, allow the panel to split side by side later.

## 7. Sync presets

**Recommendation:** yes, minimal: "Save as Preset…" in the preview, presets listed under Server › Sync Presets and in the palette; running a preset always goes through Compare and Preview. No scheduling, no background sync.
**Why:** people sync the same pair repeatedly (site folder to server); re-entering options each time is the main friction. Always previewing keeps it safe.
**If not:** remove the button and the menu; nothing else changes.

## 8. Archives

**Recommendation:** zip and tar family open as read-only folders; Return or double-click enters them; copying out extracts; "Extract All…" in the banner. Creating archives via File › Compress. No editing inside archives in v1.
**Why:** writing into archives means rewriting the file, with failure and partial-state problems, for a rare need. Opening as a folder is the feature the scope asks for.
**If not (double-click should open Archive Utility):** make "archives open as" default to the system app and keep ⌘↓ for browsing. Also decide: encrypted zips (recommended: supported, password prompt) and other formats such as 7z and rar (recommended: not in v1; the product owner has since chosen both for v1).

## 9. Local shell

**Recommendation:** SSH sessions only in v1.
**Why:** scope says "built-in SSH terminal"; a local shell invites comparison with Terminal and iTerm and widens the emulator's requirements.
**If not:** add "Open Local Shell" to the terminal's empty state; it follows the active local pane's folder the same way.

## 10. Command palette

**Recommendation:** ship it (⇧⌘P): commands, servers, folders, and path mode.
**Why:** it is the cheapest way to make a keyboard-first app discoverable, and it doubles as "go to server" and "go to folder". It is the app's only custom glass surface and a medium-size build.
**If not:** drop it; Help menu search covers commands, ⌘K covers servers, ⇧⌘G covers paths.

## 11. Path bar position and tab strip visibility

**Recommendation:** path bar at the top of each pane (under the tab strip), because in a dual-pane layout the location is each pane's title. Tab strip hidden when a pane has a single tab (Finder behaviour), with "Always show tab bar" as a setting.
**Why:** saves 28 pt of height per pane in the common case.
**If not:** Finder-style path bar at the bottom would merge with the status bar; always-visible tabs cost height but avoid the layout shift when a second tab opens.

## 12. Language

**Recommendation:** decide the base language now. The mockups use British spelling ("Favourites", "Synchronise", "Customise"); macOS itself ships both. Suggest American English as the development language with British English as the first localisation, since macOS falls back to the base language for unlisted locales.
**If not:** keep British as base; no design impact.

## 13. First-time host-key prompt default

**Recommendation:** "Trust and Connect" is the default button; "Connect Once" and "Cancel" are alternatives. For a changed key, the default is "Disconnect" and replacing the key needs a second confirmation.
**Why:** trust-on-first-use is how SSH works in practice; saving the key is what makes a later change detectable, so the default should save it. A stricter default trains people to click through.
**If not:** make Cancel the default on first connection; expect more friction for every new server. Security review (docs/security.md, owned by the architecture session) should confirm either way.

## 14. Full Disk Access

**Recommendation:** onboarding recommends Full Disk Access but never requires it; skipping falls back to per-folder prompts and a clear "access needed" state.
**Why:** a file manager without it shows confusing empty or blocked folders; but demanding it on first launch feels heavy.
**If not:** remove step 2 from onboarding and rely on the in-pane state only.

## 15. Extensions

**Recommendation:** Share extension in the first release (upload to a saved server from any app). Finder extension limited to "Open in Cleaner" and "Upload with Cleaner…" in the context menu; no badges or toolbar button.
**Why:** the Share extension is the high-value path; Finder Sync extensions are fragile and add support load.
**If not:** defer both to a point release; no change to the main app's design.

## 16. Name and icon

**Recommendation:** confirm the name shown in the menu bar and Dock ("Cleaner" is used throughout this spec; the working name is "Cleaner File Manager"). Note that "Cleaner" suggests a disk-cleaning utility, which may mislead. Commission the app icon separately with Icon Composer (layered, Liquid Glass-ready, with light, dark, clear and tinted variants).
**If not:** a rename touches only copy, not layout.

## Smaller items (recommendation applied unless you object)

- Remote delete always confirms; local delete goes to Trash without confirmation (Finder behaviour).
- ⌘K means Connect to Server, except inside the terminal where it clears scrollback.
- Tab switches panes whenever a file view has focus, including with Full Keyboard Access on.
- No coach marks or feature tour after onboarding.
- No hover highlight on list rows.
- Sidebar never shows a remote folder tree (two levels at most, per the HIG).
- Text diff for conflicts and remote-edit conflicts is out of scope; "Compare…" uses Quick Look side by side.
