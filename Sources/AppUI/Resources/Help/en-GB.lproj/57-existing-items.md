# When an item already exists

If something with the same name is already at the destination, CleanerFiles asks what to do. The question appears as a sheet on the window that started the transfer. It shows both items, with their sizes and dates where they are known. The other items of the transfer go on while you decide. To be asked no longer, choose what happens in **CleanerFiles › Settings…**, under **When a file exists**.

On a disk that does not tell capital and small letters apart, the item that is there can be spelled differently from the name in the sheet. After **Replace** it has the spelling of your item.

## Your choices

- **Skip** leaves the item out. What is at the destination stays as it is.
- **Keep Both** copies the item under a new name, such as "name 2", beside the one that is there.
- **Replace** puts your item in the place of the one that is there. A file or link that another file or link replaces is deleted for good. It does not go to the Trash. If a file takes the place of a folder, or a folder the place of a file, what was there goes to the Trash where the disk has one, and is deleted for good otherwise.
- **Merge**, for two folders, keeps the folder that is there and everything in it, and copies your folder into it. If an item inside exists on both sides, CleanerFiles asks about it too.
- **Replace Folder…**, in the **Options** menu, removes the folder that is there and everything in it, and then copies yours. The folder goes to the Trash where the disk has one, and is deleted for good otherwise. CleanerFiles asks you to confirm: choose **Replace Folder**, or **Go Back**.
- **Stop** cancels the whole transfer.

**Return** chooses the highlighted button, which never deletes anything.

## A partial copy

If a copy of a file was interrupted and part of it is at the destination, you may be asked how to go on.

- **Resume** continues from the end of the partial copy. The button is dimmed if the transfer cannot go on from it, for example because the original has changed.
- **Start Over** discards the partial copy and copies the file from the beginning.
- **Skip** leaves the item out. It removes a partial copy that this transfer made, but never another file.

## A leftover older file

A file can be left over under the name that a replaced file gets for a moment, which ends in ".cfmold". It may be an older version of your file, so CleanerFiles never removes it without asking. **Skip** leaves it where it is. **Delete That File…** asks once more, and then **Delete File** moves it to the Trash where the disk has one, and deletes it for good otherwise.

## Apply to all

When more questions of the same kind can follow, the sheet has the box **Apply to all further conflicts of this kind**. It also says how many are waiting now, if there are any. Tick it to give the same answer to every other question of this kind in this transfer: those that are waiting and those that would come later. With **Replace**, every later file of this transfer that already exists is then replaced without a question. If you choose **Replace** where one side is a file and the other a folder, CleanerFiles first asks you to confirm, because a later file can then replace a whole folder. It does not answer questions of another kind, such as those about folders when you have answered about files, or those of another transfer. **Stop** and a leftover older file are never applied to all. If you choose **Resume** for all, items that cannot be continued still ask.

## Decide later

Press **Esc** or choose **Decide Later** to close the sheet without an answer. Nothing is changed. The row of the transfer in the transfer panel still says that it needs a decision. Choose **Resolve…** in that row to see the question again.

A paused transfer shows no question until you resume it. A question that you have not answered is kept when you quit, and is asked again the next time you open CleanerFiles.
