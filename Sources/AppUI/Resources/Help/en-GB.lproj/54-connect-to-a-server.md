# Connect to a server

Choose **Server › Connect to Server…** (⌘K) to open a server. The sheet has one field. Type in it to find a saved connection, or type an address.

## Saved connections

The list below the field shows your saved connections. What you type narrows it by name, server or user. Move the selection with the Up and Down arrow keys and press Return, or choose **Connect**.

A connection that has its star on is also in the sidebar and in **Server › Favourite Servers**.

## Addresses

An address starts with a scheme, followed by the server. It can also name a user, a port and a folder, as in `sftp://user@host.example:2222/var/www`.

- `sftp://` is SFTP.
- `scp://` is SCP.
- `ftp://` is FTP, and `ftpes://` or `ftps://` is FTPS. With port 990, `ftps://` is implicit FTPS. Without a user the login is anonymous.
- `s3://` is S3 on Amazon Web Services. The server part is the bucket, and the path a folder in it. Put your access key ID where the user goes, as in `s3://AKIAEXAMPLE@my-bucket/photos`: you are asked for the secret key. For another provider, or another region than `us-east-1`, add the connection in the Connections window.
- `https://`, `http://`, `davs://` and `dav://` are WebDAV. The address is the server's WebDAV URL, with its path. `davs://` is the same as `https://`, and `dav://` as `http://`.
- `smb://` is a share on a Windows PC, a NAS or another Mac, as in `smb://nas.local/Public/Reports`. The part after the server is the share, and the rest a folder in it. Without a share, macOS shows the shares of the server. See the topic Connections.

Leave the password out of an address: you are asked for it when the server wants it. CleanerFiles removes a password from an address as you type, and never uses or saves it. It cannot recognise every password that holds a slash, so look at the address before you connect.

**Save to Connections** appears for an address. It is off at first. With it on, the connection is saved once it has connected. A connection that is not saved cannot be connected again after you have quit CleanerFiles, and CleanerFiles never offers to remember its password.

## The state of a connection

The badge at the end of the path bar says how the connection is. Click it to choose Disconnect or Reconnect. **Server › Disconnect** and **Server › Reconnect** do the same. **Copy URL** in that menu copies the address of the selected items, or of the folder.

- **Not Connected**: there is no connection. **Connect** opens it. The pane says whether you disconnected, the server was idle, or the tab was restored.
- **Connecting**: a spinner with **Cancel**, or press Esc. Questions about host keys and passwords appear as sheets.
- **Reconnecting**: the connection dropped and CleanerFiles is trying again. The last listing stays, dimmed, and may be out of date. **Retry Now** tries at once, **Disconnect** gives up.
- **Restarted**: the background service was restarted. **Reconnect** reads the folder again.
- **Offline**: the server cannot be reached. The banner says why and has **Reconnect** and **Show Transfers**. If the folder was never read, the pane also has **Connect**.
- **Stopped**: the background service has stopped. **Try Again** starts it and connects.
- A sign-in, host key or certificate that is not accepted shows an error with **Try Again** and **Go Back**.

When a question waits for you in the background, the banner has **Review**. So has the Transfers summary in the toolbar.

## Restored tabs

A tab on a server that is restored when CleanerFiles opens does not connect until it is shown. It then connects if **Reconnect automatically** is on for the connection, and asks nothing on its own. Otherwise choose **Connect**.
