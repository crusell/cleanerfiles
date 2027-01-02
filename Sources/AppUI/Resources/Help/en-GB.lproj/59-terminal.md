# Use a terminal on a server

You can type commands on a server that is connected with SFTP or SCP. The terminal uses the connection that is open, so you do not sign in again.

1. Show a folder of the server in the active pane.
2. Choose **Server › Open Terminal Here**. The terminal opens below the panes, in that folder.

**View › Show Terminal** (⌃`) shows and hides the panel. The tabs at its left change between transfers and the terminal.

- To open another session, click **+**. Choose between sessions in the menu beside it, or press ⌃⇥ and ⌃⇧⇥ in the terminal. The bin ends the session that shows.
- ⌘C copies the selected text and ⌘V pastes. ⌘K clears what has scrolled out of view.
- ⌘F finds text, also in what has scrolled out of view. Esc ends the search.
- While you type in the terminal it gets all keys without ⌘, also F5 and Tab. Press ⌃` to leave it.
- Hold ⌘ and click a web address to open it.

Before you paste text of more than one line, CleanerFiles asks, because the shell can run each line as a command at once. You can turn the question off in **CleanerFiles › Settings…**, under **Terminal**.

Programs on the server can never read the clipboard of your Mac. They can put text on it only if you turn on **Allow servers to write to the clipboard** in the same place.

## Follow the active pane

With **Follow active pane**, the shell goes to each folder of its server that you open in the active pane. It does so only while it waits for a command and you have not begun to type one.

The checkbox is available when the shell reports its prompts (shell integration, OSC 133). CleanerFiles sets this up for bash when it opens the session, without changing a file on the server. fish 4 does it by itself. Others, such as zsh, need a line in their start-up file on the server.

If a start-up file of bash replaces `PROMPT_COMMAND`, the checkbox stays unavailable. Let the file add to it instead: `PROMPT_COMMAND="my_command; $PROMPT_COMMAND"`.

In bash before version 5.1 the shell does not follow into a folder whose path has letters such as å or é.

## When a session ends

A session ends when its shell does, when the connection is lost, and when you close the window. The text stays, and you can still copy from it. **Reconnect** opens a new session in the same folder; programs that were running do not come back.

S3, WebDAV and FTP servers have no terminal. There is none for this Mac either.
