# Settings

Choose **CleanerFiles › Settings…**. A change counts at once.

## General

- **New windows open with** decides what you see when you open the app: the windows of the last session, or one window with your home folder in both panes. With the second choice, the windows of the last session are forgotten when the app starts.
- **View of new tabs** is for tabs you open from now on.
- **Show folders first** is for every tab.
- **Show hidden files** is for all windows. Afterwards you can still change one window in the View menu.
- **Preview files on servers up to** is the size up to which Quick Look fetches a file from a server by itself. For a larger one it asks first.

## Appearance

- **Density** and **Text size** are for all windows. Afterwards you can still change one window in the View menu. Windows that come back after a restart keep their own.
- **Show parent folder row** adds a row `..` that leads to the enclosing folder.
- **Emphasise the active pane**: **Strong** draws a coloured line above the pane that you are working in. The line always shows when **Increase Contrast** is on in macOS.

## Panes

- **Always show tab bar** shows the tab bar also with one tab, in all windows.
- **Folders open under a drag after** is how long you hold files over a folder, a tab or a place in the sidebar before it opens.

## Transfers

- **When a file exists** is described below.
- **Preserve permissions** is for copies to and from servers. Copies on your Mac always keep them, and their dates too.
- **Verify after upload** compares checksums where the server has them. The size is compared in any case.
- **Quarantine downloaded files** marks files from servers as macOS does for files from the internet, so that a downloaded app is checked before it first opens. Leave it on unless you have a reason.
- **Files transferred at the same time** counts all transfers together. A connection can have a lower number of its own, in the Connections window. **Files at the same time on a new connection** is the number that a new connection starts with.
- **Limit speed** is for all transfers with servers together.
- **Resume interrupted transfers automatically** continues transfers that had not ended when the app closed. Without it they wait until you resume them.
- **Remove completed transfers** clears the list of transfers by itself. Transfers that failed stay.
- **Space for previews of files on servers** is how much room the copies on your Mac may take. The oldest are removed first.

## When a file exists

This is for files that you copy, move, paste or drop in CleanerFiles.

- **Ask** shows a sheet each time.
- **Skip** leaves the item out. A folder that exists is left out with everything in it, also the files that are new.
- **Replace** and **Replace if newer** delete the file that is there for good, without a question. Folders are merged. You are still asked when a file would replace a folder or a folder a file.
- **Keep both** copies the item under a new name, also a whole folder.

Prepared transfers have a choice of their own. Files that you drag to another app, and some that you drag from one, always ask.

## Connections

- **Unknown host keys**: CleanerFiles always asks. This cannot be changed.
- **Manage Known Hosts…** lists the servers whose key you trust. Select one or more and choose **Forget**. CleanerFiles then asks about the key again at the next connection. Keys in your own `~/.ssh/known_hosts` are not in the list and are not changed.
- **Warn before a password goes unencrypted** is the sheet that comes before the first password over plain FTP. Without it the password is sent without a question. The warning sign in the path bar always shows.
- **Disconnect when idle for** closes a connection that nothing uses. It opens again when you need it.
- **Attempts to reconnect** is how often CleanerFiles tries again when a connection is lost.
- **Keep-alive interval** is how often a connection that is waiting sends a sign of life. A change counts for new connections.

## Editing

- **Edit files with** is the app that **Edit in External Editor** opens files on servers in, whatever their kind. Click **Choose…** to pick one. **Use Default** goes back to the app that edits files of each kind. A file that is open stays in its app. Terminal and apps like it cannot be chosen, because they would run a script instead of showing it.

## Terminal

- **Ask before pasting several lines** is a question before you paste text of more than one line into the terminal, where each line can run as a command at once.
- **Allow servers to write to the clipboard** lets programs in the terminal replace what you have copied. Without it they cannot. They can never read it.

## Shortcuts

- **Preset** chooses a set of shortcuts. **Finder-like** has no function keys F2 to F8 by themselves. **Commander-like** is for those who know such file managers: **Space** and **Insert** mark the row and go to the next, **F3** is Quick Look, **Return** opens, **F2** renames, and **Delete** goes to the enclosing folder.
- Click a shortcut and press the new one. Esc ends this without a change. The plus button adds one more shortcut, and the cross beside a shortcut removes it. A menu shows the first one. The others work while the keyboard is in the list of files.
- If another command has the shortcut, CleanerFiles says which. **Replace** takes it from that command.
- Some shortcuts cannot be used: those that macOS needs, letters without **Command** or **Control**, and the arrow keys by themselves. Shortcuts that macOS gives every app, such as the one of Copy, cannot be changed here.
- This Help names the shortcuts of the preset **CleanerFiles**. Those that count now are in **Help › Keyboard Shortcuts**.
- **Restore Defaults** brings back the preset **CleanerFiles** and removes all your changes.
