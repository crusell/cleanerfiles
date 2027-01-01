# Copy, move, rename and delete

The commands on this page act on what is selected in the active pane. They are also in the menu that opens when you Control-click an item or press ⌃Return. For now they work on this Mac, which includes connected disks.

## Copy or move to the other pane

1. Show the folder to copy or move to in the other pane.
2. Select the files and folders in the active pane.
3. Choose **File › Copy to Other Pane** or press F5. To move them, choose **File › Move to Other Pane** or press F6.

Move works only within one volume for now. Between two volumes CleanerFiles says so and changes nothing. Copy works between volumes. A copied folder does not take its tags, its access control list and its creation date along.

## Rename

1. Select one item.
2. Choose **File › Rename**, or press Return or F2.
3. Type the new name.

Press Return to rename, or Esc to leave the name as it was. A click elsewhere also renames.

A name is refused if it is empty, if it contains a slash or a null character, if another item in the folder already has it, or if the disk does not allow it. The field then stays open and says why. On a disk that does not tell capital and small letters apart you can still change the case of a name.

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

Each window remembers its own last 20 steps until you close it. Copies, new folders, new files and anything that was deleted for good cannot be undone.

Undo is dimmed while the last undo is still running, when the folder that the items came from no longer exists, when the disk that the items are on is not connected, and when the items would have to move to another volume.

When the items themselves are gone, for example because you emptied the Trash, CleanerFiles forgets that step and offers the one before it. A file that only has the same name as the one that was moved stays where it is. Some apps replace a file when they save it. CleanerFiles then sees a new file, and does not take back the move of the old one.

If some items cannot be put back, CleanerFiles says which ones, and you can choose Undo again for them. A folder that was merged into another one is not taken back.

## What does not work yet

These commands are dimmed in a location that is read-only.
