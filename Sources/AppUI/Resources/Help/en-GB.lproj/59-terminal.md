# Use a terminal on a server

You can type commands on a server that is connected with SFTP or SCP. The terminal uses the connection that is open, so you do not sign in again.

1. Show a folder of the server in the active pane.
2. Choose **Server › Open Terminal Here**. The terminal opens below the panes, in that folder.

**View › Show Terminal** (⌃`) shows and hides the panel. The tabs at its left change between transfers and the terminal.

- To open another session, click **+**. Choose between sessions in the menu beside it. The bin ends the session that shows.
- ⌘C copies the selected text and ⌘V pastes. ⌘K clears what has scrolled out of view.
- While you type in the terminal it gets all keys without ⌘, also F5 and Tab. Press ⌃` to leave it.
- Hold ⌘ and click a web address to open it.

Programs on the server cannot read or change the clipboard of your Mac.

## When a session ends

A session ends when its shell does, when the connection is lost, and when you close the window. The text stays, and you can still copy from it. **Reconnect** opens a new session in the same folder; programs that were running do not come back.

S3, WebDAV and FTP servers have no terminal. There is none for this Mac either.
