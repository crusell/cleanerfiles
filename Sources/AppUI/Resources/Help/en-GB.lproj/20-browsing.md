# Browse Folders

## Open folders and files

- Double-click a folder to open it in the same pane. Double-click a file to open it in its default app.
- You can also select an item and choose **File › Open**.
- Click a folder in the path bar above the list to go up to it.
- Choose **Go › Back**, **Go › Forward** or **Go › Enclosing Folder** to move between folders.
- The **Go** menu also has your home folder, Desktop, Documents and Downloads. **Go › Recent Folders** has the folders you opened last, until you quit CleanerFiles.

## Open a folder from Finder

Right-click a folder in Finder and choose **Open in CleanerFiles**. It can be in the **Services** or **Quick Actions** submenu. The folder opens in the active pane, and CleanerFiles starts if it is not running.

- For a file, CleanerFiles shows the folder that the file is in.
- If the command is missing, open CleanerFiles once. You can switch it on and off in System Settings, in the list of services under the keyboard shortcuts.

## Show the enclosing folder as a row

Choose **View › Show Parent Folder Row** to put a row named `..` at the top of every pane, in all windows. Choose it again to take the row away.

- Double-click the row to go to the enclosing folder.
- Or press the up arrow key from the first item, and then Return.

The row is not there at the top of the startup disk or of a server, in column view, or in the results of a search in **Subfolders** or of a click on a tag. At the top of another disk it leads to the folder that has all disks, as **Go › Enclosing Folder** does.

## Go to a folder by its path

1. Choose **Go › Go to Folder…** and the path bar becomes a text field.
2. Type a path. `~` stands for your home folder and `..` for the enclosing folder. A path that does not start with `/` or `~` starts at the folder you are in.
3. Press Return to go there, or Esc to cancel.

## Select items

- Press the up and down arrow keys to move the selection. Hold Shift to extend it.
- Type the first letters of a name to select it.
- Hold Command and click to add an item to the selection or take it out. Hold Shift and click to select a range.
- Choose **Edit › Move Focus Row Up** or **Edit › Move Focus Row Down** to move without changing the selection, and **Edit › Toggle Focus Row** to select the row you are at or take it out.

## When a folder changes

Local folders update by themselves. Folders on network volumes are checked every 10 seconds while CleanerFiles is active, and once more when you return to the app. Choose **Go › Reload** to read a folder again yourself.
