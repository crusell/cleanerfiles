# Transfers

Every copy is a *transfer*. Transfers run one beside another or wait their turn, and you can go on working while they do.

## Copy to the other pane

1. Show the folder to copy to in the other pane.
2. Select the files and folders in the active pane.
3. Choose **File › Copy to Other Pane** or press F5.

This works between folders on this Mac, connected disks and servers, also from one server to another. A server has to be connected.

If an item with the same name is already at the destination, CleanerFiles does not replace it without asking. A sheet asks what to do, and the rest of the transfer goes on meanwhile. If you close the sheet without an answer, the row of the transfer says that it needs a decision, and **Resolve…** in that row brings the question back. The page "When an item already exists" explains the choices.

To make two folders alike instead of copying chosen items, see the page "Synchronise folders".

## Prepare transfers to several folders

You can collect files for several folders first and start everything together.

1. Show the folder to copy to in the other pane, and select the files.
2. Choose **File › Prepare Copy to Other Pane** or press ⇧F5. To move them, choose **File › Prepare Move to Other Pane** or press ⇧F6. Nothing is copied yet. The transfer panel opens and lists the items under "Prepared".
3. Do the same for other files and folders.
4. Press **Go** in the panel, or choose **Server › Start Prepared Transfers**. The button in the toolbar has Go too.

Before you press Go, you can change a group from Copy to Move and back, choose another folder with **Change Destination…**, or select items and press ⌫ to take them off the list. That does not touch the files. **If a file exists** says what to do with an item whose name is taken. It goes back to Ask when the list is empty.

Each file is copied as it is when you press Go. An item that cannot be started stays in the list and says why, for example "Not found". The others start.

Some items have to wait for another one. If you copy an item and also move it, the copy starts first and the move stays in the list. Press Go again when the copy is done. With Replace and Replace if Newer, two items with the same name for the same folder both stay, because one would replace the other. Remove one of them, or make another choice. What is prepared is still there after you quit and open CleanerFiles again.

This works with servers too, as long as they are connected when you press Go. A move works only within one volume or one server. You can undo a move on this Mac that Go has started, one folder at a time. **Change Destination…** chooses folders on this Mac only.

## Save a list to send the same files again

If you often copy the same files to the same folders, save them as a list.

1. Prepare the copies and choose what happens **If a file exists**, for example Replace.
2. Choose **Server › Transfer Lists › Save as List…** and type a name. If a list has that name already, CleanerFiles asks before it replaces it.
3. Later, choose the name in the same menu. Its items are added to "Prepared", and the choice for files that exist is that of the list, also for what you had prepared before. Press **Go** when you have looked at them.

The list keeps where the files are, not the files themselves, so Go copies them as they are then. A list holds copies only. Opening it does not change it.

To rename or delete a list, choose **Server › Transfer Lists › Manage Lists…**. Deleting a list does not touch the files. While something is prepared, the button **Lists** in the transfer panel has the same menu.

## Watch the transfers

- Choose **View › Show Transfers** or press ⇧⌘J to show the transfer panel below the panes. The same again hides it and gives the focus back to the pane.
- Use **All**, **Active**, **Failed** and **Done** to choose which transfers the panel lists. A paused transfer is only under **All**. **Done** also has the cancelled ones.
- The button in the toolbar shows how far the active transfers are and how many there are. An orange dot means that a transfer has failed or needs a decision, or that there is a problem with the list of transfers itself. Click the button for a short list, and **Show All** for the panel.
- The icon in the Dock has a bar while transfers are active.

## In the transfer panel

- Press Space to pause the selected transfers, and Space again to resume them.
- Press ⌫ to cancel the selected transfers. CleanerFiles asks first. Files that have already been copied stay where they are. For a finished transfer, ⌫ removes it from the list.
- Press Return to show the destination folder in the active pane.
- Press the Right Arrow key to see the items of a transfer, and the Left Arrow key to hide them.
- Drag a waiting transfer among the other waiting ones to change their order.

## All transfers at once

- Choose **Server › Pause All Transfers** or **Server › Resume All Transfers**. The panel has the buttons **Pause All** and **Resume All**.
- Choose **Server › Clear Completed** to remove every finished transfer from the list, failed ones too. This does not remove the files that were copied.

## When something goes wrong

If the connection drops, the other side does not answer in time or is too busy, CleanerFiles tries the file again by itself. It makes up to 5 attempts, and waits about 1, 2, 4 and 8 seconds between them. An attempt that got at least 8 MiB further starts the count again. Other errors, such as a missing permission, fail at once.

CleanerFiles checks the size of every copy. If the original ends before the size that its server or disk reported, the item fails, and a file that it was to replace stays as it was. A file that grows while it is copied, such as a log, is no error.

A failed item does not stop the rest of the transfer. When it has ended, press **Retry** at the end of its row to try only the items that failed.

If the connection drops or the transfer service stops while a question is open, the sheet closes without an answer. The question comes back when the transfer can go on.

A full disk pauses the whole transfer, and its row says that the destination is full. Make room, then resume the transfer. The file that it was on is copied again from the start.

If CleanerFiles cannot start a copy, it says so and the transfer panel opens. If the panel says that the list of transfers could not be read, that the transfer queue is not available, or that the transfer service has stopped, choose **Try Again** in the panel.

## Quit while transfers are active

When you quit while a transfer is running, waiting its turn or waiting for your decision, CleanerFiles asks what to do:

- **Quit When Transfers Finish** hides the windows and quits when nothing is active any more. Click the icon in the Dock to see the windows again. A transfer that waits for your decision is not finished. The windows come back when a transfer needs a decision, or when there is a problem with the list of transfers. If you quit again while CleanerFiles waits, it asks again.
- **Quit Now** pauses the running transfers and quits. A file that was half copied may start again from the beginning. A question that you have not answered is asked again the next time.
- **Cancel** keeps CleanerFiles open and the transfers running.

Paused and failed transfers do not hold up the quit, and there is no question for them.

The next time you open CleanerFiles, the transfers are still in the list. Those that were running go on by themselves. Those that you had paused stay paused.

## Eject a disk that is in use

If you eject a volume while a transfer uses it, also a paused one, CleanerFiles asks first. **Cancel Transfers and Eject** cancels those transfers, moves the panes and tabs on the volume to your home folder and ejects it. **Cancel** leaves everything as it is.

If something else is still using the volume, CleanerFiles says so. Close the files on it and choose **Try Again**.

Ejecting a volume ejects the whole disk. If the disk has other volumes, make sure first that no transfer uses them.
