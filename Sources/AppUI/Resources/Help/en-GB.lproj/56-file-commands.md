# Copy, move, rename and delete

The commands on this page act on what is selected in the active pane. They are also in the menu that opens when you Control-click an item or press ⌃Return. They work on this Mac, on connected disks and on servers that are connected.

## Copy or move to the other pane

1. Show the folder to copy or move to in the other pane.
2. Select the files and folders in the active pane.
3. Choose **File › Copy to Other Pane** or press F5. To move them, choose **File › Move to Other Pane** or press F6.

Move works only within one volume or one server for now. Elsewhere, for example from this Mac to a server, CleanerFiles says so and changes nothing. Copy works between all of them. A copied folder does not take its tags, its access control list and its creation date along.

## Drag and drop

Drag the selected items onto a folder, onto an empty place or a file in a pane, onto a tab, a folder in the path bar or a favourite in the sidebar, or into another window. You can also drag between CleanerFiles and other apps. The status bar of the pane under the pointer says what will happen.

- On the same volume a drag moves the items. To another volume it copies them.
- Hold Option to copy.
- Hold Command to move. Between two volumes CleanerFiles refuses this and changes nothing.
- Hold Control and Option to make symbolic links, where the folder allows links. Elsewhere the two keys change nothing.

Items on a server can be dragged to another app, such as the Finder. They are always copied, and each item is one transfer in the Transfers panel. They cannot be dragged to the Trash in the Dock.

Hold the items over a folder, a tab, a folder in the path bar or a favourite, and it opens. When the drag ends, a pane that opened a folder in this way goes back to where it was.

Items that you drop where they already are stay as they are, and a folder cannot be dropped into itself.

## Copy, cut and paste

Select items and choose **Edit › Copy** or **Edit › Cut**. Show the folder that they go into and choose **Edit › Paste**.

- After Copy, Paste copies. After Cut, Paste moves. The rows of cut items are dimmed.
- Items that you copy on a server can be pasted in CleanerFiles, but not in the Finder. Drag them there instead.
- **Edit › Move Item Here** always moves what is on the pasteboard.
- **Edit › Copy Path** puts the paths of the selected items on the pasteboard as text.
- **Edit › Copy URL** does the same with their addresses. The address of an item on a server works in **Server › Connect to Server…** and never holds a password. Of S3 stores only Amazon S3 has such addresses, and only inside a bucket.
- Press Esc to end a cut. Anything else that is copied, in any app, ends it too.

Cut, Paste and Move Item Here work in folders on a server too. A move between two volumes, two servers, or this Mac and a server is refused, because CleanerFiles would have to copy and then delete, and folders would lose their tags, extended attributes, access control lists and creation dates on the way.

Everything that dragging does can be done from the keyboard, with Copy, Cut and Paste and the commands on this page.

## Rename

1. Select one item.
2. Choose **File › Rename**, or press Return or F2.
3. Type the new name.

Press Return to rename, or Esc to leave the name as it was. A click elsewhere also renames.

A name is refused if it is empty, if it contains a slash or a null character, if another item in the folder already has it, or if the disk does not allow it. The field then stays open and says why. On a disk that does not tell capital and small letters apart you can still change the case of a name.

## Rename several items

1. Select two or more items in one folder.
2. Choose **File › Rename Items…** or press ⌃⌘R. The command is also in the menu that opens when you Control-click the items.
3. Build the new names from rules: Replace Text, Add Text, Number, Change Case, Date and Remove Characters. Each rule changes the name that the rule above it gave. Drag a rule to change the order, and use the plus and minus buttons to add and remove rules.
4. Check the preview, then click **Rename**.

The extension of a file stays as it is, unless a Change Case rule is set to change it. Numbers follow the order in which the pane sorts the items.

The preview shows the current and the new name of every item and says what is wrong. **Rename** is off while two items would get the same name, while a new name is already used in the folder, also by a hidden item, or while a new name is empty, too long or has a slash in it. It is also off for a name with characters that cannot be read, shown as �, until a rule replaces them. A Replace Text rule that finds nothing in a name says so in the row.

While the items are being renamed, **Stop** ends the rename; items that already have their new names keep them. If some items cannot be renamed, the sheet stays open and marks them. **Retry Failed** tries them again, unless you stopped the rename. In a folder on this Mac, **Edit › Undo** gives all the items their old names back in one step. A rename on a server cannot be undone.

## Open with another app and share

- Choose an app in **File › Open With** to open the selected items in it. The menu lists the apps that can open all of them, with the usual one first.
- Choose **File › Share…** to send them with AirDrop, Mail or another service.

Both are for items on this Mac.

## New folder and new file

Choose **File › New Folder** or **File › New File**. A new folder is called "untitled folder" and a new file "untitled file", with a number if that name is taken. The name of a new folder opens for editing as soon as the folder is listed.

## Duplicate

Choose **File › Duplicate** to make a copy beside the original. The copy is called "name 2", or has the next free number.

## Move to Trash and delete

- Choose **File › Move to Trash**, or press ⌘⌫ or F8, to put the selected items into the Trash.
- Choose **File › Delete Immediately…** or press ⌥⌘⌫ to delete them for good. CleanerFiles asks first. **Cancel** is the default, so Return and Esc delete nothing.

Some volumes have no Trash. There the command is called Delete…, and it asks before it deletes for good. If a volume turns out to have no Trash only while the items are being moved there, CleanerFiles asks whether to delete those items immediately.

## Undo and redo

Choose **Edit › Undo**, or press ⌘Z, to take back the last move, rename or Move to Trash on this Mac. The menu says what it is, for example "Undo Move of 3 Items". **Edit › Redo**, or ⇧⌘Z, does it again. Click in a pane first if the focus is elsewhere: in a text field the same commands undo what you have typed.

Each window remembers its own last 20 steps until you close it. Copies, new folders, new files, anything that was deleted for good, and files that an app such as Mail or Photos makes only when you drop them cannot be undone.

Undo is dimmed while the last undo is still running, when the folder that the items came from no longer exists, when the disk that the items are on is not connected, and when the items would have to move to another volume.

When the items themselves are gone, for example because you emptied the Trash, CleanerFiles forgets that step and offers the one before it. A file that only has the same name as the one that was moved stays where it is. Some apps replace a file when they save it. CleanerFiles then sees a new file, and does not take back the move of the old one.

If some items cannot be put back, CleanerFiles says which ones, and you can choose Undo again for them. A folder that was merged into another one is not taken back.

## What does not work yet

These commands are dimmed in a location that is read-only.
