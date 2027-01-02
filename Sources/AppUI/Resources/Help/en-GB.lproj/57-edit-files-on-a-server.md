# Edit files on a server

You can edit a file on a server in an app on this Mac. CleanerFiles downloads it, opens it, and uploads it each time you save.

1. Select the file and choose **File › Edit in External Editor**, or press F4. The file opens in the app that edits files of its kind, or else in TextEdit. To always use an app of your choice, choose **CleanerFiles › Settings…** and then the **Editing** tab.
2. Change the file and save it in that app. The upload starts by itself, and the Transfers panel shows it.
3. When you have finished, click **Stop Editing** above the file list, or quit the app. Closing the document alone does not end editing, because CleanerFiles cannot see that.

A pencil in the list marks a file that you are editing.

## If the file has changed on the server

CleanerFiles does not replace a file that somebody else has changed since you opened it. The bar above the list asks what to do:

- **Overwrite** puts your file in the place of the one on the server.
- **Discard Mine** downloads the file from the server again. The changes that you have not uploaded are lost. If the document is still open in your app, open it again there to see the new file.

## If an upload fails

Your changes stay on this Mac, and the bar says why the upload failed. It is tried again when the connection is back, or when you click **Retry Now**. **Show Local Copy** shows the file in Finder.

If you stop editing, disconnect or quit before everything is uploaded, CleanerFiles asks whether to upload or discard the changes. If it ended unexpectedly, it asks the next time you open it.
