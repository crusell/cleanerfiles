# Synchronise folders

A sync compares two folders and shows you what it would copy and delete. Nothing changes until you have reviewed that and started it. The two folders can be on this Mac or on a server.

## Set up and compare

1. Show one folder in each pane.
2. Choose **Server › Synchronise Folders…** or press ⌃⌘Y. The toolbar has a button for it too. A window opens with the folder of the first pane, left or top, as the left side, and that of the second as the right side.
3. Click a folder in the window to choose another one on this Mac, or drag a folder onto it from a pane or the Finder. A folder in an archive cannot be synchronised.
4. Choose the mode and the options, and press **Compare…**.

A server that is not connected is connected first. Its questions, for example for a password, show in the main window. **Stop** ends a comparison.

## The three modes

- **One-Way** copies new and changed items from one side to the other, in the direction that you choose. A file that is newer at the destination is left alone. Nothing is deleted.
- **Two-Way** copies new and changed items in both directions. When a file differs, the newer one replaces the older one without a question. If neither is known to be newer, the row is a conflict that you decide. Nothing is deleted.
- **Mirror** makes one folder the same as the other. The source wins, even over newer files, and what is only at the destination is deleted.

The dates come from the computers that hold the files. A wrong clock can make an older file win, but it never makes a sync delete one.

## Compare and skip

- **Compare by** is size and modification date, size only, or checksum. Checksum is slower, and needs two folders that are connected and can make the same kind of checksum.
- **Skip** holds names that the sync leaves alone, with commas between them. An asterisk stands for any characters.
- **Include hidden items**, **Move deleted items to Trash where possible** and **Preserve modification dates** are boxes that you can clear.

## Review the preview

Each row shows the item on both sides, what will be done and why. The list starts with **Changes**. **All** also shows the files that are the same, and **Conflicts** only the rows that you have to decide. You can filter by name too.

- Choose another action for a row from its menu: **Copy →**, **Copy ←**, **Delete Left**, **Delete Right** or **Skip**. Only actions that are possible and safe are there.
- Clear the box of a row to skip it. A conflict starts cleared and is not synchronised until you give it an action.
- An action on a folder applies to what is in it too, except rows that you have changed yourself. Copy leaves out files that are the same on both sides. Delete does not: it deletes those too, even when the list does not show them. A folder that both sides have stays, without the files.
- If Mirror keeps a folder that only the destination has, you can copy back the whole folder, but not single items in it.
- With the keyboard, the Up and Down Arrow keys move, Left and Right close and open a folder, Space checks or clears a row, and Return offers the actions.

A banner says that the folders may have changed if the comparison is more than 10 minutes old, or a connection was lost. Press **Compare Again** to be sure. **Back** returns to the options. The button at the bottom right starts the sync. It says how many items it will copy and replace, or, if something is deleted, how many it will delete. The numbers below the list say the rest.

## Deletions and the Trash

What is deleted on this Mac goes to the Trash if **Move deleted items to Trash where possible** is ticked and the disk has one. What is deleted on a server is gone for good.

If another disk without a Trash is mounted inside the folder, what is on it is not deleted. To delete it for good, clear the box and compare again.

Before a sync deletes something for good, and before every Mirror that deletes, CleanerFiles asks. It says how many items are deleted on which side. **Review Deletions** shows only those rows. Return and Esc cancel.

**An empty source folder makes Mirror delete everything at the destination that is not skipped.** The question says so, with the number of items. Check that you chose the right folders and direction, and that the disk is connected.

## Folders that stay

A folder that exists only at the destination stays if it holds something that the sync skips, for example a .DS_Store file that the Finder made. The row says why.

## While it runs

The sync is one group in the transfer panel, where you can pause and cancel it. You can close its window. **Show in Transfers** opens the panel.

CleanerFiles looks at each item again just before it acts. An item can be skipped with a reason in the transfer panel:

- It has changed, appeared or disappeared since the folders were compared.
- A folder now contains an item that the sync leaves alone.
- The action that you chose is not possible, or could lose something.
- Its disk has no Trash.

Compare again to deal with what was skipped.

## Presets

A preset keeps the two folders and the options. To save one, press **Save as Preset…** in the preview and type a name. Later, choose the name in **Server › Sync Presets**. It compares first and shows you the preview, so nothing changes without you.

To delete a preset, open it, stop the comparison or press **Back**, and press **Delete Preset…**. A preset cannot be renamed. Save it under the new name and delete the old one.
